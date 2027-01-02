#!/usr/bin/perl

# Shared helpers for Weather4Lox grabbers
#
# Intended usage in a grabber:
#   require "$lbpbindir/grabber_utils.pl";

# Copyright 2026 Jan Wachsmuth, janw@email.de
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#

use strict;
use warnings;
use Scalar::Util qw(looks_like_number);
use File::Copy;
use JSON::PP;
use Encode qw(encode_utf8);
use POSIX qw(strftime tzset);
use Time::Piece;
my $userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36";
# Seconds without an answer before an API call fails (LWP default: 180)
our $apiTimeout = 30;
# Seconds to wait before the 2nd and 3rd attempt of an API call with "retry"
our @apiRetryDelays = (5, 15);

##########################################################################
# Special Modules (with error handling in case of missing modules)
# 
# These modules should have been installed during installation of plugin
# by commands in /dpkg/apt

sub requireOrLogdie {
    my ($module) = @_;

    eval "require $module; 1;" or do {
        my $err = $@ || "Unknown error while loading $module";
        chomp $err;

        LOGCRIT "Missing Perl module $module - cannot continue. You may reinstall the plugin or manually try to install the missing module via 'cpanm $module' as root.";
        LOGCRIT $err;
        warn "CRIT: $err\n";   # falls fetch.pl STDERR mitsammelt

        exit 2;
    };

    return 1;
}


##########################################################################
# mask of key in URL (used for logging to keep keys secret)

sub sanitizeUrl {
    my ($url, $keyparam) = @_;
    return $url if !defined $url;

    $keyparam ||= 'key';
    my $kp = quotemeta($keyparam);

    # Mask only the requested query parameter name
    $url =~ s/([?&]$kp=)[^&\s]*/$1***MASKED***/gi;
    return $url;
}


##########################################################################
# mask of key in API response (used for logging to keep keys secret)

sub sanitizeDump {
    my ($text, $apikey, $keyparam) = @_;
    return $text if !defined $text;

    $keyparam ||= 'key';
    my $kp = quotemeta($keyparam);

    # Mask keyparam=... in URLs/strings
    $text =~ s/([?&]$kp=)[^&\s]*/$1***MASKED***/gi;

    # Mask literal key value if it appears elsewhere
    if (defined $apikey && length $apikey) {
        my $q = quotemeta($apikey);
        $text =~ s/$q/***MASKED***/g;
    }

    return $text;
}


##########################################################################
# Make an API call with error handling, Logging incl. masking of keys,
# return matched part only, and do JSON decoding

sub apiCall {
    my (%p) = @_;

    my $url      = $p{url}       // '';
    my $maskkeys  = $p{maskkeys} // 1;           # optional, default: 1 (mask keyparam in URLs and literal key value in dumps)
    my $keyparam = $p{keyparam}  // 'key';       # optional, default: 'key' (the query parameter name to mask in URLs, e.g. 'appid' for OpenWeatherMap)
    my $apikey   = $p{apikey}    // '';          # optional, used to mask the key if it appears in the URL path or the response 
    my $info     = $p{info}      // 'API call';  # optional, used for logging message to specify what data is being fetched (e.g. "current weather", "daily forecast", etc.)
    my $match    = $p{match}     // '';          # optional, return matched part of response only
    my $altmatch = $p{altmatch} // '';           # optional, alternative match pattern if the primary match fails
    my $retry    = $p{retry}     // 0;           # optional, default: 0; if set, try again if the service is overloaded (HTTP 502, 503 or 504)
    my $failok   = $p{failok}    // 0;           # optional, default: 0 (exit on errors); if set, log a warning and return undef on errors instead

    # mask key in URL to avoid leaking it in the dump if requested by the grabber (default)
    my $urlmasked;
    if ($maskkeys) {
        # Mask keyparam in URL, e.g. ?key=abc123 -> ?key=***MASKED***
        $urlmasked = sanitizeUrl($url, $keyparam);
        # Mask literal key value (if provided!) in case the key appears elsewhere in the URL (e.g. in path segments)
        $urlmasked = sanitizeDump($urlmasked, $apikey, $keyparam);
    } else {
        $urlmasked = $url;
    }
    LOGINF "Fetching  weather data $info";
    LOGDEB("URL for API call: $urlmasked");

    # Perform the API call. LWP waits 180 s by default before it gives up on a
    # server that accepts the connection but does not answer; fetch.pl runs the
    # grabbers one after another, so one hanging service would delay all of them.
    my $ua  = LWP::UserAgent->new( agent => $userAgent, timeout => $apiTimeout );
    my $res = $ua->get($url);

    # Free services reject requests with 503 when many clients ask at the same time,
    # e.g. on the hour. The random part keeps the clients from coming back together.
    for my $delay ($retry ? @apiRetryDelays : ()) {
        last if $res->status_line !~ /^50[234]\b/;
        my $wait = $delay + int(rand(5));
        LOGINF "Status: " . $res->status_line . ". Trying again in $wait seconds.";
        sleep $wait;
        $res = $ua->get($url);
    }
    my $content = $res->content();

    # Check status of request
    my $urlstatus = $res->status_line;
    my $urlstatuscode = substr($urlstatus,0,3);
    $urlstatus = sanitizeDump($urlstatus, $apikey, $keyparam) if $maskkeys;

    if ($urlstatuscode ne "200") {
        if ($failok) {
            LOGWARN "Failed to fetch data for $info! Status: $urlstatus.";
            return undef;
        }
        LOGCRIT "Failed to fetch data for $info!";
        LOGCRIT "Status: $urlstatus. Please check your API key and the service availability!";
        exit 2;
    } else {
        LOGOK "Data fetched successfully.";
    }

    # do regular expression match (if match is defined) and return matched part only, used e.g. by WetterOnline to retrieve API keys, station ID and geo coordinates
    if (defined $match && length $match) {
        my $matched_text;
        
        # Match primary pattern first
        if ($content =~ $match) {
            $matched_text = $1;
            LOGDEB("Extracted data using primary match pattern: $match");
        } 
        # Try alternative pattern if provided and primary match failed
        elsif (defined $altmatch && length $altmatch) {
            LOGDEB("Primary match pattern failed. Trying alternative pattern: $altmatch");
            if ($content =~ $altmatch) {
                $matched_text = $1;
                LOGDEB("Extracted data using alternative match pattern: $altmatch");
            }
        }

        # Evaluate whether one of the two patterns was successful
        if (defined $matched_text) {
            $content = $matched_text; # return only the matched part of the response
            return $content;
        } else {
            # Kombinierte Fehlermeldung für das Logging erzeugen
            my $errPattern = $match;
            $errPattern .= " or $altmatch" if (defined $altmatch && length $altmatch);
            
            if ($failok) {
                LOGWARN "Failed to extract data for $info using match pattern: $errPattern.";
                return undef;
            }
            LOGCRIT "Failed to extract data for $info using match pattern: $errPattern. Check Station name.";
            LOGCRIT "Turn on debug level to see the full response content and send the full log file to plugin developer!";
            LOGDEB("Response content was:\n" . $content);
            LOGDEB("-" x 80);
            die "Quit fetching data.";
        }
    }
    # JSON response is expected, so check if it can be decoded
    # decoded_content() returned a Perl character string —> encode to raw UTF-8 bytes -> decode_json()
    my $decodedJson;
    if ($failok) {
        $decodedJson = eval { decode_json($content) };
        if (!defined $decodedJson) {
            my $err = $@ || 'empty response';
            chomp $err;
            LOGWARN "Failed to decode JSON response for $info: $err";
            return undef;
        }
    } else {
        $decodedJson = eval { decode_json($content) };
        die sanitizeDump($@, $apikey, $keyparam) if $@;
    }

    my $body    = '';
    # my $json_obj = JSON->new->pretty->canonical;
    my $jsonObj = JSON->new->canonical;
    $body = $jsonObj->encode($decodedJson);

    my $respEntry = '';
    $respEntry = "HTTP body (JSON):\n$body" if $body ne '';
    $respEntry = sanitizeDump($respEntry, $apikey, $keyparam) if $respEntry ne '';
    $respEntry = encode_utf8($respEntry) if $respEntry ne '';
    LOGDEB($respEntry) if $respEntry ne '';
    LOGDEB("-" x 80);

    return $decodedJson;
}


##########################################################################
# Keep the last API response of a grabber that adds its values to the files of the weather service.
# The weather service rewrites these files, so the values have to be added again if it is fetched
# more often. With the kept response this needs no additional API call.
# Parameters:
#   $filepath - directory for file
#   $name     - name of the file (without .json)
#   $source   - what was requested (e.g. URL or station ID), a response for something else is not used
#   $res      - decoded response
#   $maxAge   - maximum age in minutes
# loadResponse() returns (response, epoch of the API call) or an empty list

sub saveResponse {
    my ($filepath, $name, $source, $res) = @_;
    writeJsonFile($filepath, $name, { fetchedAt => time(), source => $source, response => $res });
    return;
}

sub loadResponse {
    my ($filepath, $name, $source, $maxAge) = @_;
    return unless -f "$filepath/$name.json";
    my $kept = readJsonFile($filepath, $name);
    return unless ref $kept eq 'HASH' && $kept->{response} && ($kept->{source} // '') eq $source;
    my $age = time() - ($kept->{fetchedAt} // 0);
    return if $age < 0 || $age > $maxAge * 60;
    return ($kept->{response}, $kept->{fetchedAt});
}


##########################################################################
# Helpers to retrieve values from object structure including arrays 
# these function are used to extracts values from API responses (decoded JSONs)
##########################################################################

##########################################################################
# Get a value (string or number from decoded JSON, returns undef if any path 
# segment is missing or invalid.
# Parameters:
#   $root  - root data structure
#   @path  - path elements (tree and param to retrieve)
# Returns:
#   value or undef if missing/invalid
# Note: If the current node is an ARRAYref, only numeric indices are accepted.

sub getValue {
    my ($root, @path) = @_;
    my $cur = $root;

    for my $p (@path) {
        return undef unless defined $cur;

        if (ref $cur eq 'ARRAY') {
            # only accept numeric indices for arrays
            return undef unless defined $p && looks_like_number($p);
            my $idx = int($p);
            return undef if $idx < 0 || $idx > $#$cur;    # out of bounds
            $cur = $cur->[$idx];
        }
        elsif (ref $cur eq 'HASH') {
            return undef unless exists $cur->{$p};
            $cur = $cur->{$p};
        }
        else {
            return undef;
        }
    }
    return $cur;
}


##########################################################################
# Get a formatted value (numbers only) from decoded JSON, used for rounding
# Parameters:
#   $fmt   - sprintf format, e.g. '%.2f', round to two decimal places
#   $root  - root data structure
#   @path  - path elements passed to getValue
# Returns:
#   rounded numeric value (e.g. 4.1) or undef if value missing/invalid

sub getFormatted {
    my ($fmt, $root, @path) = @_;

    my $v = getValue($root, @path);
    return undef unless defined $v;
  
    # Trim leading/trailing whitespace (only scalar strings)
    if (!ref $v) {
        $v =~ s/^\s+|\s+$//g;
    }
    # Only accept numerical values
    return undef unless looks_like_number($v);
    return undef if $v =~ /^(?:nan|inf|infinity)$/i;  # just in case

    my $s = sprintf($fmt, $v) + 0; # numeric result of sprintf
    return $s;
}

##########################################################################
# Get a formatted value (numbers only) from decoded JSON, used for rounding
# Parameters:
#   $fmt   - sprintf format, e.g. '%.2f', round to two decimal places
#   $multiplier - multiplier to apply to the value after formatting, e.g. 100 for percentages
#   $root  - root data structure
#   @path  - path elements passed to getValue
# Returns:
#   rounded numeric value (e.g. 4.1) or undef if value missing/invalid

sub getFormattedMultiplied {
    my ($fmt, $multiplier, $root, @path) = @_;

    my $v = getValue($root, @path);
    return undef unless defined $v;
  
    # Trim leading/trailing whitespace (only scalar strings)
    if (!ref $v) {
        $v =~ s/^\s+|\s+$//g;
    }
    # Only accept numerical values
    return undef unless looks_like_number($v);
    return undef if $v =~ /^(?:nan|inf|infinity)$/i;  # just in case

    my $s = sprintf($fmt, $v * $multiplier) + 0; # numeric result of sprintf
    return $s;
}

##########################################################################
# Get a formatted time value (numbers only) from decoded JSON, used for rounding
# Parameters:
#   $fmt      - sprintf format, e.g. '%H:%M'
#   $root     - root data structure
#   @path     - path elements passed to getValue
# Returns:
#   time information (e.g. 23:10) or undef if value missing/invalid

sub getTimeFormatted {
    my ($fmt, $timezone, $root, @path) = @_;

    # Get value and verify if it is not empty
    my $iso_time = getValue($root, @path);
    return undef unless defined $iso_time && $iso_time ne '';

    $fmt = '%H:%M' if !defined($fmt) || $fmt eq '';

    # If value is already a plain time string (HH:MM or HH:MM:SS), return/format it directly
    if ($iso_time =~ /^\d{2}:\d{2}(:\d{2})?$/) {
        # parse to normalise with requested format
        my $t = eval { Time::Piece->strptime($iso_time, length($iso_time) > 5 ? '%H:%M:%S' : '%H:%M') };
        return undef unless $t;
        return $t->strftime($fmt);
    }

    # Otherwise expect ISO 8601 string (possibly with timezone offset)
    my $epoch = _parseIso8601($iso_time);
    return undef unless defined $epoch;

    # Convert epoch to local time in the requested timezone
    $timezone = 'UTC' if !defined $timezone || $timezone eq '';
    return _strftimeInTz($fmt, $epoch, $timezone);
}

##########################################################################
# Get a formatted time value (numbers only) from decoded JSON, used for rounding
# Parameters:
#   $fmt      - sprintf format, e.g. '%H:%M'
#   $root     - root data structure
#   @path     - path elements passed to getValue
# Returns:
#   time information (e.g. 23:10) or undef if value missing/invalid

sub getTimeFromEpochFormatted {
    my ($fmt, $timezone, $root, @path) = @_;

    # Get value and verify if it is not empty
    my $epoch_time = getValue($root, @path);
    return undef unless defined $epoch_time && $epoch_time ne '';

    # all times are local times
    $timezone = 'UTC' if !defined $timezone || $timezone eq '';

    $fmt = '%H:%M' if !defined($fmt) || $fmt eq '';
    return _strftimeInTz($fmt, $epoch_time, $timezone);
}

##########################################################################
# Get a percentage from a fraction (0..1). The value is multiplied by 100 first
# and rounded afterwards, otherwise '%.1f' would turn 0.87 into 90.
# Parameters:
#   $fmt   - sprintf format for the percentage, e.g. '%.1f'
#   $root  - root data structure
#   @path  - path elements passed to getValue
# Returns:
#   numeric percentage (e.g. 46) or undef if value missing/invalid

sub getPercentage {
    my ($fmt, $root, @path) = @_;

    return getFormattedMultiplied($fmt, 100, $root, @path);
}

##########################################################################
# Get the dew point (Magnus formula) for services that do not provide it
# Parameters:
#   $temp      - air temperature in °C
#   $humidity  - relative humidity in %
# Returns:
#   dew point in °C, rounded to one decimal, or undef if a value is missing

sub getDewpoint {
    my ($temp, $humidity) = @_;
    return undef unless defined $temp && defined $humidity && $humidity > 0;

    my $gamma = log($humidity / 100) + 17.62 * $temp / (243.12 + $temp);
    return sprintf('%.1f', 243.12 * $gamma / (17.62 - $gamma)) + 0;
}

##########################################################################
# Get label for a wind direction in cardinal directions (N, NE, E, SE, S, SW, W, NW)
# Parameters:
#   $deg  - wind direction in degrees (number from 0 to 360 expected)
# Return:
#   N NE E SE S SW W NW or undef on invalid input

sub getWindDirCardinal {
    my ($deg) = @_;

    # validate/normalize input
    return undef unless defined $deg;
    $deg =~ s/^\s+|\s+$//g if !ref $deg;
    return undef unless $deg =~ /^-?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?$/;

    $deg += 0;                              # numericify
    $deg = ($deg % 360 + 360) % 360;        # 0..359.999...

    # wind direction labels for eight‑point compass rose
    my @dirs = qw(N NE E SE S SW W NW);

    # calculate section on eight‑point compass rose
    my $wdir = $dirs[int((($deg + 22.5) / 45)) % 8];

    return $wdir;
}


sub getWindDirectionLabel {
    my ($deg, $Lref) = @_;

    # calculate section on eight‑point compass rose
    my $wdir = getWindDirCardinal($deg);

    if (!defined $wdir) {
        return undef;
    }

    # take localized labels (either from provided hashref or from global %L)
    my $L = $Lref // \%main::L;
    $L = {} unless defined $L && ref $L eq 'HASH';
    
    my %dirLabels = (
        N  => $L->{'GRABBER.LABEL_N'}  // 'North',
        NE => $L->{'GRABBER.LABEL_NE'} // 'North-East',
        E  => $L->{'GRABBER.LABEL_E'}  // 'East',
        SE => $L->{'GRABBER.LABEL_SE'} // 'South-East',
        S  => $L->{'GRABBER.LABEL_S'}  // 'South',
        SW => $L->{'GRABBER.LABEL_SW'} // 'South-West',
        W  => $L->{'GRABBER.LABEL_W'}  // 'West',
        NW => $L->{'GRABBER.LABEL_NW'} // 'North-West',
    );

    # cur_w_dirdes, wind direction description, e.g. "South",
    my $label = $dirLabels{$wdir};
    $label = defined $label ? Encode::decode("UTF-8", $label) : undef;

    return $label;
}

##########################################################################
# Calculate short name for wind direction from long name
sub getWindDirectionShort {
    my ($windDescr) = @_;
    
    # calculate short name from description
    return undef unless defined $windDescr;
    
    my $short = join('', $windDescr =~ /([A-Z]+)/g);

    return $short;
}

##########################################################################
# Get short and full label for a wind direction in degrees
# Parameters:
#   $deg  - wind direction in degrees (number from 0 to 360 expected)
#   $Lref - optional hashref to localization hash (e.g. \%L)
# Return:
#   ($label, $short) or (undef, undef) on invalid input

sub getWindDirectionInfo {
    my ($deg, $Lref) = @_;

    my $label = getWindDirectionLabel($deg, $Lref);
    my $short = getWindDirectionShort($label);

    return ($label, $short);
}

##########################################################################
# getCoverage($w4l_code) -> returns estimated sky cover percentage (0..100) or undef
# getMetarCode($w4l_code) -> returns METAR cloud code ('SKC','FEW','SCT','OVC') or undef
#
# Both functions normalize the icon name (trim, lowercase) and strip intensity suffixes
# like "_1", "_2", "_3" before lookup. If the icon is not found in the compact mapping,
# a small pattern-based fallback is applied.

my %W4L_COVERAGE_MAP = (
    clear                      => [  0, 'SKC' ],
    fair                       => [ 10, 'FEW' ],
    partly_cloudy              => [ 40, 'SCT' ],
    cloudy                     => [ 70, 'BKN' ],
    overcast                   => [100, 'OVC' ],

    cloudy_shower              => [ 70, 'BKN' ],
    overcast_shower            => [100, 'OVC' ],

    cloudy_rain                => [ 75, 'BKN' ],
    overcast_rain              => [100, 'OVC' ],

    cloudy_sleet               => [ 75, 'BKN' ],
    overcast_sleet             => [100, 'OVC' ],

    cloudy_snow                => [ 75, 'BKN' ],
    overcast_snow              => [100, 'OVC' ],

    cloudy_freezingrain        => [ 80, 'BKN' ],
    overcast_freezingrain      => [100, 'OVC' ],

    cloudy_thunderstorm        => [ 85, 'OVC' ],
    overcast_thunderstorm      => [100, 'OVC' ],

    cloudy_snowthunderstorm    => [ 85, 'OVC' ],
    overcast_snowthunderstorm  => [100, 'OVC' ],

    cloudy_fog                 => [ 90, 'OVC' ],
    overcast_fog               => [100, 'OVC' ],

    overcast_hail              => [100, 'OVC' ],

    no_data                    => [ undef, undef ],
);

sub _normalizeIcon {
    my ($w4l_code) = @_;
    return undef unless defined $w4l_code;
    $w4l_code =~ s/^\s+|\s+$//g;
    $w4l_code = lc $w4l_code;
    $w4l_code =~ s/_[1-3]$//;    # strip intensity suffix like _1, _2, _3
    return $w4l_code;
}

sub _fallbackMap {
    my ($w4l_code) = @_;
    return (100, 'OVC') if $w4l_code =~ /overcast|ovc|overcast_/;
    return (90,  'OVC') if $w4l_code =~ /thunder|storm/;
    return (90,  'OVC') if $w4l_code =~ /fog|mist|smog|haze/;
    return (80,  'BKN') if $w4l_code =~ /snow|sleet|graupel/;
    return (85,  'OVC') if $w4l_code =~ /freezingrain|freezing/;
    return (75,  'BKN') if $w4l_code =~ /rain|shower|drizzle/;
    return (40,  'SCT') if $w4l_code =~ /partly|partly_cloudy/;
    return (70,  'BKN') if $w4l_code =~ /cloudy|cloud/;
    return (10,  'FEW') if $w4l_code =~ /fair/;
    return (0,   'SKC') if $w4l_code =~ /clear|sun/;
    return (undef, undef);
}

##########################################################################
# Public: returns sky cover percentage (0..100) or undef
sub getCoverage {
    my ($w4l_code) = @_;
    my $w4l_short_code = _normalizeIcon($w4l_code);
    return undef unless defined $w4l_short_code;

    if (exists $W4L_COVERAGE_MAP{$w4l_short_code}) {
        return $W4L_COVERAGE_MAP{$w4l_short_code}[0];
    }

    my ($pct, $metar) = _fallbackMap($w4l_short_code);
    return $pct;
}

##########################################################################
# Public: returns METAR cloud code (SKC, FEW, SCT, BKN, OVC) or undef
sub getMetarCode {
    my ($w4l_code) = @_;
    my $w4l_short_code = _normalizeIcon($w4l_code);
    return undef unless defined $w4l_short_code;

    if (exists $W4L_COVERAGE_MAP{$w4l_short_code}) {
        return $W4L_COVERAGE_MAP{$w4l_short_code}[1];
    }

    my ($pct, $metar) = _fallbackMap($w4l_short_code);
    return $metar;
}

# Example usage:
# my $cover = getCoverage('cloudy_rain_1');   # -> e.g. 75
# my $metar = getMetarCode('cloudy_rain_1'); # -> e.g. 'BKN'

##########################################################################
# Returns the moon waxing/waning state
sub getMoonDirection {
    my $age = shift;                 # moon age in days (0..29.53)
    my $synodicMonth = 29.53;

    $age = $age % $synodicMonth; # normalize age

    # Determine direction: waxing (<full moon), waning (>full moon)
    if ($age < ($synodicMonth / 2)) {
        return 'waxing';
    } else {
        return 'waning';
    }
}

##########################################################################
# Returns the moon phase part, either quarter (0q, 1q, 2q, 3q, 4q) or half (0h, 1h, 2h)
# Parameters:
#   $age:         moon age in days (0..29.53)
#   $resolution:  5 for 'quarter' or 3 for 'half' (default: 'quarter')

sub getMoonPhasePart {
    my ($age, $resolution) = @_;
    my $synodicMonth = 29.53;

    # normalize age to 0..29.53
    $age = $age % $synodicMonth;

    # full moon is at half of the synodic month
    my $fullSize = $synodicMonth / 2;
    
    # For the second half (full to new), the quarter is proportional to the remaining time.
    $age = $synodicMonth - $age if ($age > $fullSize);

    return int($age / $fullSize * ($resolution - 1) + 0.5); # round to nearest integer
}

##########################################################################
# Converts time to seconds since midnight
# Parameter:
#   time:      time to convert (e.g. "01:30" or "01:30:45")

sub timeToSec {
    my ($time) = @_;

    return undef unless defined $time;
    my ($hour, $minute, $second) = split /:/, $time;
    $second //= 0;  # Setze $second auf 0, falls nicht vorhanden
    $hour   = 0 + ($hour   // 0);
    $minute = 0 + ($minute // 0);
    $second = 0 + ($second // 0);
    my $seconds = $hour * 3600 + $minute * 60 + $second;
    return $seconds;
}

##########################################################################
# Get the wind chill (JAG/TI formula of the US and Canadian weather services, 2001)
# Parameters:
#   $temp   - air temperature in °C
#   $speed  - wind speed in km/h
# Returns:
#   wind chill in °C, rounded to one decimal. It is the air temperature from 10 °C on and if there is hardly any
#   wind (up to 4.8 km/h). undef if a value for the calculation is missing.

sub getWindChill {
    my ($temp, $speed) = @_;
    return undef unless defined $temp;
    return $temp if $temp >= 10;
    return undef unless defined $speed;
    return $temp if $speed <= 4.8;

    my $factor = $speed ** 0.16;
    return sprintf('%.1f', 13.12 + 0.6215 * $temp - 11.37 * $factor + 0.3965 * $temp * $factor) + 0;
}

##########################################################################
# Get the heat index (Rothfusz formula of the US weather service)
# Parameters:
#   $temp      - air temperature in °C
#   $humidity  - relative humidity in %
# Returns:
#   heat index in °C, rounded to one decimal. It is the air temperature below 26.7 °C (80 °F) and below 40 %
#   humidity. undef if a value for the calculation is missing.

sub getHeatIndex {
    my ($temp, $humidity) = @_;
    return undef unless defined $temp;
    return $temp if $temp < 26.7;
    return undef unless defined $humidity;
    return $temp if $humidity < 40;

    my ($t, $r) = ($temp * 1.8 + 32, $humidity);   # The formula needs °F
    my $index = -42.379 + 2.04901523 * $t + 10.14333127 * $r - 0.22475541 * $t * $r - 6.83783e-3 * $t ** 2
        - 5.481717e-2 * $r ** 2 + 1.22874e-3 * $t ** 2 * $r + 8.5282e-4 * $t * $r ** 2 - 1.99e-6 * $t ** 2 * $r ** 2;
    $index = sprintf('%.1f', ($index - 32) / 1.8) + 0;
    return $index > $temp ? $index : $temp;        # slightly below the air temperature at 26.7 °C and 40 %
}

##########################################################################
# Feels-like temperature, wind chill and heat index in degrees Celsius. Many services do not deliver all of them.
# Missing values are calculated, wind chill and heat index with the common formulas.
# Parameter:
#   entry: current weather or an entry of the hourly forecast
# Returns undef if a value for the calculation is missing.
sub windChill {
    my ($entry) = @_;
    return $entry->{temperature}{windChill} // getWindChill($entry->{temperature}{air}, $entry->{wind}{speed});
}

sub heatIndex {
    my ($entry) = @_;
    return $entry->{temperature}{heatIndex} // getHeatIndex($entry->{temperature}{air}, $entry->{humidity});
}

# There is no common formula for the feels-like temperature. Without a value of the service this is the wind chill
# if it is cold, the heat index if it is hot, and the air temperature in between.
sub feelsLike {
    my ($entry) = @_;
    my $air = $entry->{temperature}{air};
    return $entry->{temperature}{feelsLike} // (defined $air && $air < 10 ? windChill($entry) : heatIndex($entry));
}

##########################################################################
# Take over the temperatures of a weather station into the current weather
# Parameters:
#   $cur     - current weather with the values of the weather service
#   %values  - air, feelsLike, windChill and heatIndex in °C, undef if the station does not deliver them
#
# Wind chill and heat index belong to an air temperature. If the station replaces the air temperature without
# delivering them, the values for the old temperature are removed. datatoloxone.pl then calculates new ones.

sub setStationTemperatures {
    my ($cur, %values) = @_;
    if (defined $values{air}) {
        $cur->{temperature}{$_} = undef for qw(windChill heatIndex);
    }
    for my $name (grep { defined $values{$_} } qw(air feelsLike windChill heatIndex)) {
        LOGDEB("Adding/overwriting temperature/$name with $values{$name} degC.");
        $cur->{temperature}{$name} = $values{$name};
    }
    return;
}

##########################################################################
# Converts time from Unix epoch to Loxone epoch time (seconds since 01.01.2009)
# Parameter:
#   time:      numeric unix epoch timestamp

sub toLoxEpoch {
    my ($dtInput) = @_;

    # All call sites pass numeric epoch values
    return undef unless defined $dtInput && $dtInput =~ /^\d+$/;

    # see below for discussion about Loxone epoch "zero point"

    my $loxone_ref = 1230764400 - 3600;
    return $dtInput - $loxone_ref;
}

##########################################################################
# Converts time from Loxone epoch to Unix epoch time (seconds since 01.01.1970)
# Parameter:
#   time:      numeric Loxone epoch timestamp

sub toUnixEpoch {
    my ($loxInput) = @_;

    # All call sites pass numeric epoch values
    return undef unless defined $loxInput && $loxInput =~ /^\d+$/;

    # see https://www.loxforum.com/forum/german/software-konfiguration-programm-und-visualisierung/451911-arbeitsweise-der-neueren-zähler?p=452490#post452490
    # for discussion about Loxone epoch "zero point"
    # Base: January 1, 2009, 00:00:00 UTC
    # time reference is Kollerschlag time (MEZ/UTC+1) according to findings, not UTC!

    # constant needs to be investigagted futher. Testing was don in July (daylight saving time) with Loxone Miniserver in CET (UTC+1) timezone.
    # The following sources were used to determine the correct offset:
    #  - time stamps in statistic files, see Loxone forum discussion (link above)
    #  - time stamps in Loxone log messages to Loxone debug monitor (UDP port 7777), see GitHub
    #  - time stamps from Loxone Miniserver (pico c - getcurrenttime(); )
    #
    # I also found code with constant 1230768000

    my $loxone_ref = 1230764400 - 3600; 
    return $loxInput + $loxone_ref;
}

##########################################################################
# Get timezone offset in seconds from tz_offset (perl or ISO), e.g. "+0100" => 3600,
# "-02:30" => -9000, "2026-03-16T20:00:04+02:00" => 7200
# Note: The tz_offset string can be in the format "+HHMM" or "-HHMM", 
#       optionally preceded by a datetime string, e.g. "2026-03-16T20:00:04+0200"

sub tzOffsetSeconds {
    my ($dtInput) = @_;

    my $tzseconds = 0;
    if (defined($dtInput) && $dtInput =~ /([+-])(\d{2}):?(\d{2})$/) {
        my $sign = ($1 eq '+') ? 1 : -1;
        $tzseconds = $sign * ($2 * 3600 + $3 * 60);
    }
    return $tzseconds;
}

##########################################################################
# Parse an ISO 8601 datetime string (with optional timezone offset) and
# return the corresponding Unix epoch timestamp.
# Accepts formats like "2026-03-13T23:00:00+00:00", "2026-03-13T23:00:00Z",
# or "2026-03-13T23:00:00+0100" (without colon in offset).
# Returns undef if parsing fails.

sub _parseIso8601 {
    my ($iso) = @_;
    return undef unless defined $iso && $iso ne '';

    # Normalise "+HH:MM" offset to "+HHMM" for %z
    $iso =~ s/([+-]\d{2}):(\d{2})$/$1$2/;
    # Replace trailing Z with +0000
    $iso =~ s/Z$//;
    # If no offset present, assume UTC
    unless ($iso =~ /[+-]\d{4}$/) {
        $iso .= '+0000';
    }

    my $t = eval { Time::Piece->strptime($iso, "%Y-%m-%dT%H:%M:%S%z") };
    return undef unless $t;
    return $t->epoch;
}

##########################################################################
# Convert a Unix epoch timestamp to a Time::Piece object representing
# local time in the given IANA timezone (e.g. "Europe/Berlin").
# Uses a temporary $ENV{TZ} override so that the system locale is unaffected.

sub _epochToTimePiece {
    my ($epoch, $tz) = @_;
    return undef unless defined $epoch;
    $tz //= 'UTC';
    my $t;
    {
        local $ENV{TZ} = $tz;
        POSIX::tzset();
        $t = localtime($epoch);
    }
    POSIX::tzset();
    return $t;
}

##########################################################################
# Convert a local date and time without UTC offset ("2026-03-13", "09:00") in
# the given IANA timezone to a Unix epoch timestamp.

sub _localToEpoch {
    my ($date, $time, $tz) = @_;
    my ($year, $month, $day) = ($date // '') =~ /^(\d{4})-(\d{2})-(\d{2})$/ or return undef;
    my ($hour, $minute) = ($time // '') =~ /^(\d{1,2}):(\d{2})$/ or return undef;
    my $epoch;
    {
        local $ENV{TZ} = $tz // 'UTC';
        POSIX::tzset();
        # -1: let mktime find out whether daylight saving time applies
        $epoch = POSIX::mktime(0, $minute, $hour, $day, $month - 1, $year - 1900, 0, 0, -1);
    }
    POSIX::tzset();
    return $epoch;
}

##########################################################################
# Run POSIX::strftime for a given epoch in the specified IANA timezone.
# Equivalent to strftime($fmt, localtime_in_tz($epoch, $tz)).

sub _strftimeInTz {
    my ($fmt, $epoch, $tz) = @_;
    $tz //= 'UTC';
    my $result;
    {
        local $ENV{TZ} = $tz;
        POSIX::tzset();
        $result = strftime($fmt, localtime($epoch));
    }
    POSIX::tzset();
    return $result;
}

##########################################################################
# Get timezone offset in seconds from a strftime offset string, e.g. "+01:00"

sub isoTzOffset {
    my ($dt) = @_;

    my $tz = $dt->strftime('%z');
    # add colon to get ISO format, e.g. "+0100" -> "+01:00"
    return substr($tz,0,3) . ":" . substr($tz,3);
}

##########################################################################
# Calculate average / mean of a list of numbers

sub mean {
  my (@data) = @_;

  my $sum = 0;
  foreach (@data) {
    $sum += $_;
  }
  if (@data == 0) {
    return undef; # Avoid division by zero
  }
  return ( $sum / @data );
}

##########################################################################
# TODO: cleanup - private helper name conversions
sub _readDatLines {
    my ($datFile) = @_;
    my @lines;
    open my $fh, '<:encoding(UTF-8)', $datFile or do {
        LOGWARN "Cannot open $datFile for JSON conversion: $!";
        return ();
    };
    while (my $line = <$fh>) {
        chomp $line;
        next if $line =~ /^\s*#/ || $line =~ /^\s*$/;
        $line =~ s/\|$//;
        push @lines, $line;
    }
    close $fh;
    return @lines;
}

sub _val {
    my ($v) = @_;
    return undef if !defined $v || $v eq '';
    $v =~ s/^\s+|\s+$//g;  # trim whitespace
    return undef if $v eq '';
    return $v + 0 if $v =~ /^-?\d+(?:\.\d+)?$/;
    return $v;
}

# Build a raw key=>value hash from one pipe-delimited line
sub _lineToHash {
    my ($line, $fieldsRef) = @_;
    my @vals = split /\|/, $line, -1;
    my %h;
    for my $i (0 .. $#$fieldsRef) {
        $h{ $fieldsRef->[$i] } = $vals[$i] // '';
    }
    return %h;
}

# epoch -> ISO 8601 with timezone from tz_long (or UTC fallback)
sub _epochToIso {
    my ($epoch, $tzLong) = @_;
    return undef unless defined $epoch && $epoch =~ /^\d+$/;

    # Try POSIX localtime with TZ override
    if (defined $tzLong && $tzLong ne '') {
        local $ENV{TZ} = $tzLong;
        POSIX::tzset();
        my $iso = strftime("%Y-%m-%dT%H:%M:%S%z", localtime($epoch));
        # Insert colon in offset: +0200 -> +02:00
        $iso =~ s/(\d{2})(\d{2})$/$1:$2/;
        POSIX::tzset();   # restore
        return $iso;
    }
    # Fallback: UTC
    return strftime("%Y-%m-%dT%H:%M:%SZ", gmtime($epoch));
}

# epoch -> ISO 8601 with timezone from tz_long (or UTC fallback)
sub _epochToIsoDate {
    my ($epoch, $tzLong) = @_;
    return undef unless defined $epoch && $epoch =~ /^\d+$/;

    # Try POSIX localtime with TZ override
    if (defined $tzLong && $tzLong ne '') {
        local $ENV{TZ} = $tzLong;
        POSIX::tzset();
        my $iso = strftime("%Y-%m-%d", localtime($epoch));
        # Insert colon in offset: +0200 -> +02:00
        $iso =~ s/(\d{2})(\d{2})$/$1:$2/;
        POSIX::tzset();   # restore
        return $iso;
    }
    # Fallback: UTC
    return strftime("%Y-%m-%d", gmtime($epoch));
}

# Read system timezone once
my $_systemTz;
sub _systemTimezone {
    return $_systemTz if defined $_systemTz;

    # Check environment variable first
    if ($ENV{TZ}) {
        $_systemTz = $ENV{TZ};
        return $_systemTz;
    }

    # Trixie+: /etc/timezone no longer exists — read timezone from /etc/localtime symlink
    if (-l '/etc/localtime') {
        my $link = readlink '/etc/localtime';
        # Extract timezone name from path, e.g. /usr/share/zoneinfo/Europe/Berlin → Europe/Berlin
        my ($tz) = $link =~ m{zoneinfo/(.+)$};
        $_systemTz = $tz if $tz && -f "/usr/share/zoneinfo/$tz";
    }

    # Legacy fallback: Debian < Trixie used /etc/timezone as plain text file
    if (!$_systemTz && open my $fh, '<', '/etc/timezone') {
        $_systemTz = <$fh>;
        chomp $_systemTz if defined $_systemTz;
        close $fh;
    }

    # Final fallback to UTC
    $_systemTz //= 'UTC';
    return $_systemTz;
}

# "HH|MM" -> "HH:MM" (from two separate fields)
sub _hhmm {
    my ($h, $m) = @_;
    return undef if !defined $h || $h eq '' || $h eq '-9999';
    return sprintf("%02d:%02d", $h, $m // 0);
}


##########################################################################
# Convert Weather4Lox icon code to old-style weather_code for backward 
# compatibility with cur_we_code, dfc<X>_we_code, and hfc<X>_we_code and 
# existing consumers that rely on the old codes.
#
# see https://wiki.loxberry.de/plugins/weather4loxone/start#wetter-codes
#
# Parameter:
#   weather4loxCode:           Weather4Lox code, e.g. "cloudy_rain_1"
# Returns:
#   old-style weather_code, e.g. 2

my %w4L_TO_OLDW4LCODE = (
    # Clear / cloudy
    'clear'           => 1,  # clear, sunny
    'fair'            => 2,  # mostly sunny
    'partly_cloudy'   => 3,  # partly sunny
    'cloudy'          => 4,  # cloudy, overcast
    'overcast'        => 4,  # cloudy, overcast

    # Showers (rain showers)
    'cloudy_shower_1'    => 10, # chance of showers
    'cloudy_shower_2'    => 11, # showers
    'overcast_shower_1'  => 10, # chance of showers
    'overcast_shower_2'  => 11, # showers
    'overcast_shower_3'  => 11, # showers

    # Rain
    'cloudy_rain_1'      => 12, # chance of rain
    'cloudy_rain_2'      => 13, # rain
    'overcast_rain_1'    => 12, # chance of rain
    'overcast_rain_2'    => 13, # rain
    'overcast_rain_3'    => 13, # rain (no dedicated "heavy rain" code in this table)

    # Sleet (snow-rain mix)
    'cloudy_sleet_1'     => 19, # sleet
    'cloudy_sleet_2'     => 19, # sleet
    'overcast_sleet_1'   => 19, # sleet
    'overcast_sleet_2'   => 19, # sleet
    'overcast_sleet_3'   => 19, # sleet

    # Snow
    'cloudy_snow_1'      => 18, # chance of flurries
    'cloudy_snow_2'      => 16, # flurry
    'overcast_snow_1'    => 20, # chance of snow
    'overcast_snow_2'    => 21, # snow
    'overcast_snow_3'    => 21, # snow (no "heavy snow" code in this table)

    # Freezing rain (Eisregen)
    'cloudy_freezingrain_1'     => 28, # best-fit to light rain and snow (no explicit freezing rain code)
    'cloudy_freezingrain_2'     => 29, # best-fit to rain and snow (no explicit freezing rain code)
    'overcast_freezingrain_1'   => 28, # best-fit to light rain and snow (no explicit freezing rain code)
    'overcast_freezingrain_2'   => 29, # best-fit to rain and snow (no explicit freezing rain code)
    'overcast_freezingrain_3'   => 29, # best-fit to rain and snow (no explicit heavy freezing rain code)

    # Thunderstorm
    'cloudy_thunderstorm_1'     => 14, # chance of thunderstorms
    'cloudy_thunderstorm_2'     => 15, # thunderstorms
    'overcast_thunderstorm_1'   => 14, # chance of thunderstorms
    'overcast_thunderstorm_2'   => 15, # thunderstorms
    'overcast_thunderstorm_3'   => 15, # thunderstorms

    # Thunderstorm with snow
    # no "snow thunderstorm" code; best-fit to thunderstorms (15) / chance (14)
    'cloudy_snowthunderstorm_1'    => 14, # chance of thunderstorms (best-fit)
    'cloudy_snowthunderstorm_2'    => 15, # thunderstorms (best-fit)
    'overcast_snowthunderstorm_1'  => 14, # chance of thunderstorms (best-fit)
    'overcast_snowthunderstorm_2'  => 15, # thunderstorms (best-fit)
    'overcast_snowthunderstorm_3'  => 15, # thunderstorms (best-fit)

    # Ice pellets / graupel / hail
    'overcast_icepellets' => 16, # flurry (best-fit, no explicit ice pellets code)
    'overcast_graupel'    => 16, # flurry (best-fit, no explicit graupel code)
    'overcast_hail_1'     => 16, # flurry (best-fit, no explicit hail code)
    'overcast_hail_2'     => 16, # flurry (best-fit, no explicit hail code)

    # Atmospheric conditions
    'mist'         => 6,  # fog (best-fit)
    'smoke'        => 5,  # hazy (best-fit)
    'haze'         => 5,  # hazy
    'dust_whirls'  => 5,  # hazy (best-fit)
    'fog'          => 6,  # fog
    'sand'         => 5,  # hazy (best-fit)
    'dust'         => 5,  # hazy (best-fit)

    # Wind / severe
    'wind'         => 22, # windy

    # NOTE: no explicit codes for "severe weather" like volcanic ash / squalls / tornado.
    # Best-fit: keep them as windy (22)
    'volcanic_ash' => 22, # windy (best-fit, no explicit volcanic ash code)
    'squalls'      => 22, # windy (best-fit, no explicit squalls code)
    'tornado'      => 22, # windy (best-fit, no explicit tornado code)

    # Fallback
    # table has no explicit "no data" code; choose unused code.
    'no_data'      => 17,  # fallback to unused code
);

sub w4l_to_oldW4lCode {
    my ($weather4loxCode) = @_;
    return $weather4loxCode unless defined $weather4loxCode;

    my $oldW4lCode = $w4L_TO_OLDW4LCODE{ $weather4loxCode } // 7; # fallback to 7 (very hot) if not found

    return $oldW4lCode;
}

##########################################################################
# Convert old-style weather4lox (we_code) weather code to new Weather4Lox code.
#
# Only used with Loxone MS grabber for backward compatibility with existing consumers that are using cur_we_code
#
# Parameter:
#   oldW4lCode: old-style weather_code, e.g. 2
# Returns:
#   Weather4Lox icon code, e.g. "fair"

my %OLDW4LCODE_TO_W4L = (
    1  => 'clear',                    # clear, sunny
    2  => 'fair',                     # mostly sunny
    3  => 'partly_cloudy',            # partly sunny
    4  => 'cloudy',                   # cloudy, overcast
    5  => 'haze',                     # hazy
    6  => 'fog',                      # fog
    7 => 'no_data',                   # fallback / no data
    8 => 'no_data',                   # fallback / no data
    9 => 'no_data',                   # fallback / no data
    10 => 'cloudy_shower_1',          # chance of showers
    11 => 'cloudy_shower_2',          # showers
    12 => 'cloudy_rain_1',            # chance of rain
    13 => 'cloudy_rain_2',            # rain
    14 => 'cloudy_thunderstorm_1',    # chance of thunderstorms
    15 => 'cloudy_thunderstorm_2',    # thunderstorms
    16 => 'cloudy_snow_2',            # flurry
    17 => 'no_data',                  # fallback / no data
    18 => 'cloudy_snow_1',            # chance of flurries
    19 => 'cloudy_sleet_1',           # sleet
    20 => 'overcast_snow_1',          # chance of snow
    21 => 'overcast_snow_2',          # snow
    22 => 'wind',                     # windy
    23 => 'no_data',                   # fallback / no data
    24 => 'no_data',                   # fallback / no data
    25 => 'no_data',                   # fallback / no data
    26 => 'no_data',                   # fallback / no data
    27 => 'no_data',                   # fallback / no data
    28 => 'cloudy_freezingrain_1',    # light freezing rain (best-fit)
    29 => 'cloudy_freezingrain_2',    # freezing rain (best-fit)
);

sub oldW4lCode_to_w4l {
    my ($oldW4lCode) = @_;
    return $oldW4lCode unless defined $oldW4lCode;

    # Return canonical W4L code, fallback to 'no_data' if old code is unknown
    return $OLDW4LCODE_TO_W4L{ $oldW4lCode } // 'no_data';
}

##########################################################################
# Convert old-style weather4lox (we_code) weather code to the Loxone weather code.
#
# Only used with Loxone MS grabber, together with oldW4lCode_to_w4l(). The Loxone
# codes match those the other grabbers use for the same Weather4Lox code.
#
# Parameter:
#   oldW4lCode: old-style weather_code, e.g. 2
# Returns:
#   Loxone weather code, e.g. 2 (see %loxToEmu in datatoloxone.pl)

my %OLDW4LCODE_TO_LOX = (
    1  => 1,                          # clear, sunny
    2  => 2,                          # mostly sunny
    3  => 3,                          # partly sunny
    4  => 4,                          # cloudy, overcast
    5  => 7,                          # hazy -> high fog
    6  => 6,                          # fog
    10 => 16,                         # chance of showers -> light rain shower
    11 => 17,                         # showers -> heavy rain shower
    12 => 16,                         # chance of rain -> light rain shower
    13 => 11,                         # rain
    14 => 18,                         # chance of thunderstorms -> thunderstorm
    15 => 18,                         # thunderstorms
    16 => 24,                         # flurry -> heavy snow shower
    18 => 23,                         # chance of flurries -> light snow shower
    19 => 26,                         # sleet
    20 => 20,                         # chance of snow -> light snow
    21 => 21,                         # snow
    22 => 5,                          # windy -> overcast (no better match)
    28 => 14,                         # light freezing rain
    29 => 15,                         # freezing rain
);

sub oldW4lCode_to_lox {
    my ($oldW4lCode) = @_;
    return $oldW4lCode unless defined $oldW4lCode;

    # Fallback 5 for 'no_data', like the other grabbers
    return $OLDW4LCODE_TO_LOX{ $oldW4lCode } // 5;
}

##########################################################################
# Generalized JSON file writer for any weather type (current, daily, hourly).
# Parameter:
#   filepath:           directory for file
#   filename:           e.g. 'current' | 'dailyforecast' | 'hourlyforecast'
#   jsonData:           hashref or arrayref

sub writeJsonFile {
    my ($filepath, $filename, $jsonData) = @_;

    $filepath    = $filepath // '.';
    my $out      = "$filepath/$filename.json";
    my $tmp      = "$out.tmp";

    LOGINF "Saving $filename weather data as JSON to $out ...";
 
    my $jsonObj = JSON::PP->new->pretty->canonical->utf8;

    eval {
       open my $fh, '>:raw', $tmp or die "Cannot open $tmp: $!";
        print $fh $jsonObj->encode($jsonData);
        close $fh;
        File::Copy::move($tmp, $out) or die "Cannot rename $tmp to $out: $!";
    };
    if ($@) {
        LOGWARN "JSON write failed for $out: $@";
        return;
    };
    LOGOK "Saved $filename weather data as JSON finished.";
}

##########################################################################
# Generalized JSON file reader for any weather type (current, daily, hourly).
# Parameter:
#   weatherKey:        'current' | 'dailyforecast' | 'hourlyforecast'
#   filepath:           directory for file
#   decoder:            optional configured JSON decoder (defaults to JSON::PP)

sub readJsonFile {
    my ($filepath, $weatherKey, $decoder) = @_;

    my $filename = "$filepath/$weatherKey.json";

    # Existenz prüfen
    unless (-f $filename) {
        LOGWARN "File not found: $filename";
        return undef;
    }

    # Datei lesen und parsen
    my $jsonText;
    eval {
        open my $fh, '<:raw', $filename or die "Cannot open $filename: $!";
        local $/;
        flock($fh, 1);  # LOCK_SH — shared read lock
        $jsonText = <$fh>;
        flock($fh, 8);  # LOCK_UN
        close $fh;
    };
    if ($@) {
        LOGWARN "Failed to read $filename: $@";
        return undef;
    }

    # JSON-Deserialisierung    
    my $data;
    eval {
        $data = ($decoder // JSON::PP->new->utf8)->decode($jsonText);
    };
    if ($@) {
        LOGWARN "Failed to decode JSON from $filename: $@";
        return undef;
    }
    LOGOK "Read $filename weather data as JSON finished.";

    return $data;
}

##########################################################################
# Maps the plugin's language code (ISO 639-1) to language code.
# The plugin uses the non-standard code 'cz' for Czech; the ISO 639-1 code
# is 'cs'. All other internal codes are assumed to already be valid ISO 639-1.
# Parameter:
#   ISO 639-1 language code string (e.g. 'cs', 'de', 'en')
# Returns:
#   $country:  country code (e.g. 'cz', 'de', 'en')

sub isoToCountry {
    my ($isoCode) = @_;
    return 'en' unless defined $isoCode && $isoCode ne '';

    my %map = (
        'cs' => 'cz',   # Czech: plugin uses 'cs', OpenWeather 'cz'
    );

    return $map{$isoCode} // $isoCode;
}

##########################################################################
# Maps the plugin's internal language code to a BCP 47 locale string
# suitable for use in service API requests (e.g. 'de-DE', 'cs-CZ').
# Parameter:
#   $lang:  ISO 639-1 language code (e.g. 'cs', 'de', 'en')
# Returns:
#   BCP 47 locale string (e.g. 'cs-CZ', 'de-DE', 'en-US')

sub langToLocale {
    my ($lang) = @_;
    return 'en-US' unless defined $lang && $lang ne '';

    my %map = (
        'cs' => 'cs-CZ',
        'da' => 'da-DK',
        'de' => 'de-DE',
        'el' => 'el-GR',
        'en' => 'en-US',
        'es' => 'es-ES',
        'fa' => 'fa-IR',
        'fr' => 'fr-FR',
        'hi' => 'hi-IN',
        'hu' => 'hu-HU',
        'id' => 'id-ID',
        'it' => 'it-IT',
        'lt' => 'lt-LT',
        'nl' => 'nl-NL',
        'pl' => 'pl-PL',
        'ro' => 'ro-RO',
        'ru' => 'ru-RU',
        'th' => 'th-TH',
        'tr' => 'tr-TR',
        'uk' => 'uk-UA',
        'vi' => 'vi-VN',
    );

    if (exists $map{$lang}) {
        return $map{$lang};
    }
    my $iso = langToISO639_1($lang);
    return $iso . '-' . uc($iso);
}


1; # end of module