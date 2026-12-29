#!/usr/bin/perl

# grabber for fetching data from brightsky.dev
# fetches weather data (current, hourly and daily forecast) from Bright Sky, a free JSON API for the
# open weather data of Deutscher Wetterdienst (DWD). No API key required.
# API documentation: https://brightsky.dev/docs/

# Copyright 2016-2023 Michael Schlenstedt, michael@loxberry.de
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

use strict;
use warnings;

##########################################################################
# Modules
##########################################################################

use LoxBerry::System;
use LoxBerry::Log;
use LWP::UserAgent;
use JSON::PP;
use JSON::XS ();
use File::Copy;
use Getopt::Long;
use Time::Piece;
use Time::Local qw(timegm);
use POSIX ();

require "$lbpbindir/grabber_utils.pl";
require "$lbpbindir/weather4lox_log.pl";

##########################################################################
# Read Settings
##########################################################################

# Version of this script
my $version = LoxBerry::System::pluginversion();

my $pcfg         = new Config::Simple("$lbpconfigdir/weather4lox.cfg");
my $url          = "https://api.brightsky.dev";
my $lat          = $pcfg->param("SERVER.COORDLAT");
my $lon          = $pcfg->param("SERVER.COORDLONG");
my $lang         = $pcfg->param("SERVER.LANG") || 'en';
my $city         = $pcfg->param("SERVER.CITY");
my $country      = $pcfg->param("SERVER.COUNTRY");
my $maskKeys     = $pcfg->param("SERVER.MASKKEYS");

# Grabber metadata for JSON envelope
my $grabberKey   = "brightsky";
my $grabberLabel = "Bright Sky";
my $grabberFile  = "grabber_brightsky.pl";
my $refresh      = $pcfg->param("SERVER.CRON") // 60;

# Create a logging object
my %logOptions = (
	package => 'weather4lox',
	name => 'Bright Sky',
	logdir => "$lbplogdir",
);

# Commandline options
my $verbose = '';
my $current = '';
my $daily = '';
my $hourly = '';

GetOptions ('verbose' => \$verbose,
            'interval=i' => \$refresh,
            'quiet'   => sub { $verbose = 0 },
            'current' => \$current,
            'daily' => \$daily,
            'hourly' => \$hourly,
            'maskkeys' => \$maskKeys,
            );

my $log = startWeatherLog(%logOptions, verbose => $verbose,
    message => "GRABBER process to retrieve weather data from Bright Sky");
if ($verbose) {
	$log->stdout(1);
	$log->loglevel(7);
}

LOGOK "-------------------- START OF: $0, Version $version --------------------";

requireOrLogdie('Astro::MoonPhase');

# all values in current, daily, and hourly JSONs are in local time, so proper time zone information is important
my $timezone = _systemTimezone();
LOGDEB "Using timezone: $timezone, current local system time is " . localtime->datetime;

# Weather descriptions in the selected language. These are character strings, writeJsonFile() encodes them to UTF-8.
my $jsonDecoder = JSON::XS->new->utf8->boolean_values(JSON::PP::false, JSON::PP::true);
my $langData = readJsonFile("$lbhomedir/webfrontend/html/plugins/$lbpplugindir", "lang-$lang", $jsonDecoder)
            // readJsonFile("$lbhomedir/webfrontend/html/plugins/$lbpplugindir", "lang-en", $jsonDecoder)
            // {};
my %descriptions = %{ $langData->{weather_descriptions} // {} };

# Number of days (including today) requested for the forecast, Bright Sky provides up to 10 days
my $forecastDays = 10;

# Units "dwd": °C, km/h, hPa, mm, visibility in m, sunshine in minutes, solar radiation in kWh/m² per hour
my $units = "dwd";

##########################################################################
# Helper functions
##########################################################################

# Convert Bright Sky condition, cloud cover and precipitation into Loxone picto-code and Weather4Lox icon name
# Bright Sky conditions: dry, fog, rain, sleet, snow, hail, thunderstorm (or null)
# Loxone weather codes: https://www.loxone.com/enen/kb/weather-service/
# Weather4lox mapping: https://wiki.loxberry.de/plugins/weather4loxone/start#wetter-codes
# Parameters:
#   condition:  Bright Sky condition (may be undef)
#   cloudCover: cloud cover in percent (may be undef)
#   precip:     precipitation in mm per hour (may be undef), used to determine intensity
#   icon:       Bright Sky icon name, only used if cloud cover is missing (may be undef)
#   isCurrent:  for current weather, precipitation symbols are always shown with overcast sky
sub bs_to_lox {
    my ($condition, $cloudCover, $precip, $icon, $isCurrent) = @_;

    $condition = 'dry' unless defined $condition && $condition ne '';

    # The forecast reports rain, sleet and snow for many hours with 0.0 mm (small probability only): show the sky.
    # For current weather the condition is an observation and is kept.
    $condition = 'dry' if !$isCurrent && $condition =~ /^(?:rain|sleet|snow)$/ && defined $precip && $precip <= 0;

    # intensity 1 = light, 2 = moderate, 3 = heavy (DWD classes: < 2.5 mm/h, < 7.6 mm/h, above)
    my $intensity = 2;
    if (defined $precip) {
        $intensity = $precip < 2.5 ? 1 : ($precip < 7.6 ? 2 : 3);
    }

    # cloudy sky symbols exist for light and moderate precipitation only
    my $sky = (!$isCurrent && defined $cloudCover && $cloudCover <= 85 && $intensity < 3) ? 'cloudy' : 'overcast';

    my %loxRain  = (1 => 10, 2 => 11, 3 => 12);
    my %loxSnow  = (1 => 20, 2 => 21, 3 => 22);
    my %loxSleet = (1 => 25, 2 => 26, 3 => 27);

    return ($loxRain{$intensity},  "${sky}_rain_$intensity")  if $condition eq 'rain';
    return ($loxSnow{$intensity},  "${sky}_snow_$intensity")  if $condition eq 'snow';
    return ($loxSleet{$intensity}, "${sky}_sleet_$intensity") if $condition eq 'sleet';
    return ($intensity < 3 ? 18 : 19, "overcast_thunderstorm_$intensity") if $condition eq 'thunderstorm';
    return (17, $intensity < 3 ? "overcast_hail_1" : "overcast_hail_2")   if $condition eq 'hail';
    return (6,  "fog")                                        if $condition eq 'fog';

    # dry: five grades of cloudiness
    if (!defined $cloudCover) {
        my $i = defined $icon ? $icon : '';
        return (1, "clear")         if $i =~ /^clear/;
        return (3, "partly_cloudy") if $i =~ /^partly-cloudy/;
        return (4, "cloudy")        if $i eq 'cloudy';
        return (undef, "no_data");
    }
    return (1, "clear")         if $cloudCover <= 10;
    return (2, "fair")          if $cloudCover <= 25;
    return (3, "partly_cloudy") if $cloudCover <= 50;
    return (4, "cloudy")        if $cloudCover <= 86;
    return (5, "overcast");
}

# Sunrise and sunset as epoch for a local date (YYYY-MM-DD) and a position (sunrise equation, accuracy of a few minutes).
# Returns (undef, undef) during polar night or midnight sun.
my %sunTimesCache;
sub sunTimes {
    my ($date, $latitude, $longitude) = @_;
    return @{$sunTimesCache{$date}} if exists $sunTimesCache{$date};
    my @result = (undef, undef);

    if (defined $date && $date =~ /^(\d{4})-(\d{2})-(\d{2})$/ && defined $latitude && defined $longitude) {
        my $rad = atan2(1, 1) / 45;
        my $jd  = timegm(0, 0, 12, $3, $2 - 1, $1) / 86400 + 2440587.5;
        my $n   = POSIX::floor($jd - 2451545.0 + 0.5);
        my $js  = $n - $longitude / 360;
        my $m   = fmod360(357.5291 + 0.98560028 * $js);
        my $c   = 1.9148 * sin($m * $rad) + 0.02 * sin(2 * $m * $rad) + 0.0003 * sin(3 * $m * $rad);
        my $l   = fmod360($m + $c + 180 + 102.9372);
        my $jt  = 2451545.0 + $js + 0.0053 * sin($m * $rad) - 0.0069 * sin(2 * $l * $rad);
        my $dec = asin(sin($l * $rad) * sin(23.4397 * $rad));
        my $cosw = (sin(-0.833 * $rad) - sin($latitude * $rad) * sin($dec)) / (cos($latitude * $rad) * cos($dec));
        if ($cosw >= -1 && $cosw <= 1) {
            my $w = atan2(sqrt(1 - $cosw * $cosw), $cosw) / $rad;
            @result = map { int((($_ - 2440587.5) * 86400) + 0.5) } ($jt - $w / 360, $jt + $w / 360);
        }
    }
    $sunTimesCache{$date} = \@result;
    return @result;
}

sub fmod360 {
    my ($x) = @_;
    return $x - 360 * POSIX::floor($x / 360);
}

sub asin {
    my ($x) = @_;
    return atan2($x, sqrt(1 - $x * $x));
}

# Determine if it's nighttime based on time, sunrise and sunset (all epoch times), undef if unknown or daytime
sub isNighttime {
    my ($time, $sunrise, $sunset, $icon) = @_;
    if (defined $sunrise && defined $sunset) {
        return ($time < $sunrise || $time > $sunset) ? 1 : undef;
    }
    return (defined $icon && $icon =~ /-night$/) ? 1 : undef;
}

# Return the first defined value of the given keys, e.g. for 10, 30 or 60 minute averages
sub firstValue {
    my ($root, @keys) = @_;
    for my $key (@keys) {
        my $v = getValue($root, $key);
        return $v if defined $v;
    }
    return undef;
}

# Relative humidity in percent, calculated from air temperature and dew point (Magnus formula) if it is missing.
# The DWD forecast (MOSMIX) only delivers the dew point.
sub humidity {
    my ($rec) = @_;
    my $humidity = getValue($rec, 'relative_humidity');
    return $humidity if defined $humidity;
    my ($t, $td) = (getValue($rec, 'temperature'), getValue($rec, 'dew_point'));
    return undef unless defined $t && defined $td;
    $humidity = 100 * exp(17.62 * $td / (243.12 + $td) - 17.62 * $t / (243.12 + $t));
    return $humidity > 100 ? 100 : $humidity;
}

# Feels-like temperature is not provided by Bright Sky: wind chill, heat index or air temperature, see feelsLike() in
# grabber_utils.pl. windChill and heatIndex stay empty in the JSON, datatoloxone.pl calculates them.
sub apparentTemperature {
    my ($air, $humidity, $windSpeed) = @_;
    return feelsLike({ temperature => { air => $air }, humidity => $humidity, wind => { speed => $windSpeed } });
}

# Precipitation type as in data/json-schema.md: none, rain, snow or mixed
sub precipType {
    my ($condition, $precip) = @_;
    return 'none' unless defined $condition && defined $precip && $precip > 0;
    return 'snow'  if $condition eq 'snow';
    return 'mixed' if $condition =~ /^(?:sleet|hail)$/;
    return 'rain';
}

# Description of a Weather4Lox code in the selected language
sub description {
    my ($w4lCode, $isNight) = @_;
    my $key = $w4lCode eq 'clear' ? ($isNight ? 'clear_night' : 'clear_day') : $w4lCode;
    return $descriptions{$key} // $w4lCode;
}

sub sum {
    my $s = 0;
    $s += $_ for @_;
    return $s;
}

# Average wind direction in degrees (vector mean) of wind speed weighted values
sub averageDirection {
    my @pairs = grep { defined $_->[0] && defined $_->[1] } @_;   # [direction, speed]
    return undef unless @pairs;
    my ($x, $y) = (0, 0);
    my $rad = atan2(1, 1) / 45;
    for my $p (@pairs) {
        my $w = $p->[1] > 0 ? $p->[1] : 0.01;
        $x += $w * sin($p->[0] * $rad);
        $y += $w * cos($p->[0] * $rad);
    }
    return undef if $x == 0 && $y == 0;
    my $deg = atan2($x, $y) / $rad;
    $deg += 360 if $deg < 0;
    return sprintf("%.0f", $deg) % 360;
}

sub moonData {
    my ($epoch, $decimals) = @_;
    my ($moonphase, $moonillum, $moonage) = (defined $epoch ? Astro::MoonPhase::phase($epoch) : Astro::MoonPhase::phase())[0,1,2];
    return {
        age       => sprintf("%.${decimals}f", $moonage) + 0,                                  # moon age in days
        percent   => sprintf("%.${decimals}f", $moonillum * 100) + 0,                          # moon illumination in percent
        phase     => sprintf("%.${decimals}f", $moonphase * 100) + 0,                          # moon phase in percent (0% = new moon, 50% = half moon, 100% = full moon)
        direction => getMoonDirection($moonage),                                               # waxing, waning
    };
}

##########################################################################
# Get data from api.brightsky.dev
##########################################################################

my $nowEpoch = time();
my $today    = _epochToIsoDate($nowEpoch, $timezone);
my $lastDate = _epochToIsoDate($nowEpoch + $forecastDays * 86400, $timezone);        # only 00:00 of this day is returned
my $position = "lat=$lat&lon=$lon&tz=$timezone&units=$units";

my ($currentResults, $weatherResults);

if ($current) {
    $currentResults = apiCall(
        url => "$url/current_weather?$position",
        maskkeys => $maskKeys,
        failok => 1,
        info => "for location $lat,$lon (current weather)",
    );
}

# hourly values are the basis for current precipitation sums, hourly and daily forecasts
$weatherResults = apiCall(
    url => "$url/weather?$position&date=$today&last_date=$lastDate",
    maskkeys => $maskKeys,
    info => "for location $lat,$lon (hourly weather data from $today to $lastDate)",
);

# Hourly records with epoch time and local date, sorted by time
my @records;
for my $rec ( @{ $weatherResults->{weather} // [] } ) {
    my $epoch = _parseIso8601(getValue($rec, 'timestamp'));
    next unless defined $epoch;
    $rec->{_epoch} = $epoch;
    $rec->{_date}  = _epochToIsoDate($epoch, $timezone);
    $rec->{_hour}  = _strftimeInTz('%H', $epoch, $timezone) + 0;
    push @records, $rec;
}
@records = sort { $a->{_epoch} <=> $b->{_epoch} } @records;
if (!@records) {
    LOGCRIT "Bright Sky did not return any weather data for location $lat,$lon.";
    exit 2;
}

# Current weather is only available near the stations of DWD, i.e. not in most places outside Germany (HTTP status 404).
# The hourly data is available there as well, so use the last hour.
if ($current && !$currentResults) {
    my ($last) = grep { $_->{_epoch} <= $nowEpoch } reverse @records;
    if (!$last) {
        LOGCRIT "Bright Sky did not return any current weather data for location $lat,$lon.";
        exit 2;
    }
    LOGINF "No current weather for this location, using the hourly data of $last->{timestamp}.";
    my %cur = map { $_ => $last->{$_} } qw(timestamp source_id cloud_cover condition dew_point icon pressure_msl
                                           relative_humidity temperature visibility);
    $cur{"${_}_60"} = $last->{$_} for qw(precipitation solar wind_direction wind_speed wind_gust_speed);
    $currentResults = { weather => \%cur };
}

# Find the DWD station (or MOSMIX grid point) providing the data
my %sources = map { $_->{id} => $_ } @{ $weatherResults->{sources} // [] };
if ($currentResults) {
    %sources = (%sources, map { $_->{id} => $_ } @{ $currentResults->{sources} // [] });
}
my $mainSourceId = $current ? getValue($currentResults, 'weather', 'source_id') : getValue($records[0], 'source_id');
my $mainSource   = defined $mainSourceId ? $sources{$mainSourceId} : undef;
if ($mainSource) {
    LOGINF "Data source: " . ($mainSource->{station_name} // $mainSource->{observation_type} // $mainSourceId)
         . (defined $mainSource->{distance} ? ", distance " . sprintf("%.1f", $mainSource->{distance} / 1000) . " km" : "");
}

##########################################################################
# Common data
##########################################################################

my $weatherKey;
my $envelope;

# Use local time for generatedAt timestamp
my $generatedAt = localtime->datetime;

# Timezone short and offset via POSIX
my ($tzShort, $tzOffset);
{
    local $ENV{TZ} = $timezone;
    POSIX::tzset();
    $tzShort  = POSIX::strftime('%Z', localtime($nowEpoch));
    $tzOffset = POSIX::strftime('%z', localtime($nowEpoch));
}
POSIX::tzset();

$city    = Encode::decode("UTF-8", $city)    if defined $city;
$country = Encode::decode("UTF-8", $country) if defined $country;

my $location = {
    city        => $city,
    country     => $country,
    countryCode => undef,                 # not available from Bright Sky API
    elevation   => defined getValue($mainSource, 'height') ? getValue($mainSource, 'height') + 0 : undef,    # height of the DWD station
    latitude    => defined $lat ? $lat + 0 : undef,
    longitude   => defined $lon ? $lon + 0 : undef,
    timezone    => $timezone,
    tzOffset    => $tzOffset,
    tzShort     => $tzShort,
};

##########################################################################
# Fetch current data
##########################################################################

if ( $current ) {

    my $cur = $currentResults->{weather};

    my $currentEpoch = _parseIso8601(getValue($cur, 'timestamp')) // $nowEpoch;
    my $dtCurrent = _epochToIso($currentEpoch, $timezone);
    LOGINF "Reading current weather data from API response into W4L structure. Observation time was $dtCurrent.";

    # time
    my %time;
    $time{datetime}  = $dtCurrent;                                                                 # cur_date_des - is always in local time of Loxberry
    $time{epoch}     = $currentEpoch;                                                              # cur_date     - is always in UNIX epoch time

    # sunrise / sunset are not provided by Bright Sky and calculated from the position
    my ($sunriseEpoch, $sunsetEpoch) = sunTimes(_epochToIsoDate($currentEpoch, $timezone), $lat, $lon);

    # wind, 10 minute average is the most current value, fall back to 30 or 60 minute averages
    my $windSpeed = firstValue($cur, 'wind_speed_10', 'wind_speed_30', 'wind_speed_60');
    my $windDir   = firstValue($cur, 'wind_direction_10', 'wind_direction_30', 'wind_direction_60');
    my $windGust  = firstValue($cur, 'wind_gust_speed_10', 'wind_gust_speed_30', 'wind_gust_speed_60');
    my %wind;
    $wind{direction} = defined $windDir ? sprintf("%.0f", $windDir) + 0 : undef;                   # cur_w_dir   - wind direction in degrees
    $wind{cardinal}  = getWindDirCardinal($wind{direction});                                       #             - cardinal and intercardinal directions
    $wind{speed}     = defined $windSpeed ? sprintf("%.1f", $windSpeed) + 0 : undef;               # cur_w_sp    - wind speed in km/h
    $wind{gust}      = defined $windGust ? sprintf("%.1f", $windGust) + 0 : undef;                 # cur_w_gu    - gust speed in km/h

    # temperature, feels like is not provided by Bright Sky and calculated
    my $humidity = humidity($cur);
    my %temperature;
    $temperature{air} = getFormatted('%.1f', $cur, 'temperature');                                 # cur_tt      - air temperature in °C
    $temperature{feelsLike} = apparentTemperature($temperature{air}, $humidity, $wind{speed});     # cur_tt_fl
    $temperature{windChill} = undef;                                                               # cur_w_ch
    $temperature{heatIndex} = undef;                                                               # cur_hi

    # precipitation
    my $rain1hr = getValue($cur, 'precipitation_60');
    my $condition = getValue($cur, 'condition');
    my %precipitation;
    $precipitation{rain1hr}     = defined $rain1hr ? sprintf("%.1f", $rain1hr) + 0 : undef;       # cur_prec_1h, 1-hour precipitation in mm
    $precipitation{probability} = undef;                                                           # cur_pop, not available for current weather
    $precipitation{type}        = precipType($condition, $rain1hr);
    $precipitation{snow1hr}     = undef;                                                           # cur_snow_1h, not available from Bright Sky

    # solar radiation: kWh/m² during the last 10, 30 or 60 minutes => average in W/m²
    my $solarRadiation = getFormattedMultiplied('%.1f', 6000, $cur, 'solar_10')
                      // getFormattedMultiplied('%.1f', 2000, $cur, 'solar_30')
                      // getFormattedMultiplied('%.1f', 1000, $cur, 'solar_60');

    # precipitation today (past hours of today) from hourly data
    $precipitation{rainToday} = 0;                                                                 # cur_prec_today
    $precipitation{rainBeforeMidnight} = undef;                                                    # 23:00-24:00 of yesterday, complete after midnight only
    $precipitation{snowToday} = undef;                                                             # cur_snow_today, not available from Bright Sky
    for my $rec (@records) {
        next if $rec->{_epoch} > $currentEpoch;
        # values of a record cover the preceding hour, so 00:00 belongs to the previous day
        if (_epochToIsoDate($rec->{_epoch} - 1, $timezone) eq $today) {
            $precipitation{rainToday} += getFormatted('%.1f', $rec, 'precipitation') // 0;
        } elsif ($rec->{_date} eq $today) {
            $precipitation{rainBeforeMidnight} = getFormatted('%.1f', $rec, 'precipitation');
        }
    }
    $precipitation{rainToday} = sprintf("%.1f", $precipitation{rainToday}) + 0;

    my $isNight = isNighttime($currentEpoch, $sunriseEpoch, $sunsetEpoch, getValue($cur, 'icon'));

    # weather codes
    my $cloudCover = getFormatted('%.0f', $cur, 'cloud_cover');
    my %weatherCode;
    my ($loxoneCode, $w4lCode) = bs_to_lox($condition, $cloudCover, $rain1hr, getValue($cur, 'icon'), 1);
    $weatherCode{loxone}      = $loxoneCode;                                                       # cur_code
    $weatherCode{weather4lox} = $w4lCode;                                                          # cur_icon
    $weatherCode{description} = description($w4lCode, $isNight);                                   # cur_des
    $weatherCode{image}       = getValue($cur, 'icon');                                            # future use, e.g. as background image
    $weatherCode{metar}       = getMetarCode($w4lCode);                                            # future use, e.g. scientific theme

    # visibility in m from API, JSON uses km
    my $visibility = getFormattedMultiplied('%.2f', 0.001, $cur, 'visibility');

    my %currentData = (
        time           => \%time,
        sunrise        => defined $sunriseEpoch ? getTimeFromEpochFormatted('%H:%M', $timezone, { t => $sunriseEpoch }, 't') : undef,   # cur_sun_r
        sunset         => defined $sunsetEpoch  ? getTimeFromEpochFormatted('%H:%M', $timezone, { t => $sunsetEpoch },  't') : undef,   # cur_sun_s
        temperature    => \%temperature,
        humidity       => getFormatted('%.0f', { h => $humidity }, 'h'),                           # cur_hu, in percentage
        wind           => \%wind,
        pressure       => getFormatted('%.0f', $cur, 'pressure_msl'),                              # cur_pr, air pressure in hPa
        dewpoint       => getFormatted('%.1f', $cur, 'dew_point'),                                 # cur_dp, dew point in °C
        visibility     => $visibility,                                                             # cur_vis, visibility in km
        solarRadiation => $solarRadiation,                                                         # cur_sr, solar radiation in W/m²
        uvIndex        => undef,                                                                   # cur_uvi, not available from Bright Sky
        precipitation  => \%precipitation,
        weatherCode    => \%weatherCode,
                                                                                                   # cur_oz, ozone in DU, not available from Bright Sky
        cloudCover     => $cloudCover,                                                             # cloud cover in percentage
        moon           => moonData(undef, 2),
        isNight        => $isNight,                                                                # to use day or night icon for icon sets that have this feature
    );

    # Build envelope and write JSON to file
    $weatherKey = "current";
    $envelope = {
        refresh     => $refresh,
        generatedAt => $generatedAt,
        location    => $location,
        $grabberKey => {
            filename      => "$lbplogdir/$weatherKey.json",
            generatedAt   => $generatedAt,
            grabberLabel  => $grabberLabel,
            grabberScript => $grabberFile,
            role          => "primary",
            schemaVersion => "v1.0",
        },
        $weatherKey => \%currentData,
    };
    writeJsonFile($lbplogdir, $weatherKey, $envelope);

} # End current

##########################################################################
# Fetch daily data
##########################################################################

if ( $daily ) {

    LOGINF "Reading daily weather data from API response into W4L structure.";

    # Bright Sky provides hourly data only, daily values are aggregated from the hours of each local day
    # sums (precipitation, solar) cover the preceding hour, so 00:00 counts for the previous day
    my (@dates, %hoursOfDay, %sumHoursOfDay);
    for my $rec (@records) {
        push @{ $sumHoursOfDay{ _epochToIsoDate($rec->{_epoch} - 1, $timezone) } }, $rec;
        push @dates, $rec->{_date} unless exists $hoursOfDay{ $rec->{_date} };
        push @{ $hoursOfDay{ $rec->{_date} } }, $rec;
    }

    my @dailyData;
    my $day = 0;               # used for days, starts with 0 for current day, 1 for next day, etc.

    for my $date (@dates) {
        my @hours = @{ $hoursOfDay{$date} };

        # the last day is often incomplete, skip it to avoid misleading minimum and maximum values
        next if @hours < 12 && $date ne $today;

        my $dayEpoch = $hours[0]->{_epoch};
        my $dtDay    = _epochToIso($dayEpoch, $timezone);

        if ($day < 3) {
            LOGDEB "Adding daily forecast (dfc${day}_...) for $dtDay (epoch: $dayEpoch).";
        }

        my %time;
        $time{datetime} = $dtDay;
        $time{epoch}    = $dayEpoch;

        my ($sunriseEpoch, $sunsetEpoch) = sunTimes($date, $lat, $lon);

        my @temp     = grep { defined } map { getValue($_, 'temperature') } @hours;
        my @humidity = grep { defined } map { humidity($_) } @hours;
        my @speed    = grep { defined } map { getValue($_, 'wind_speed') } @hours;
        my @cloud    = grep { defined } map { getValue($_, 'cloud_cover') } @hours;
        my @sumHours = @{ $sumHoursOfDay{$date} // [] };
        my @gust     = grep { defined } map { getValue($_, 'wind_gust_speed') } @sumHours;
        my @precip   = map { getValue($_, 'precipitation') // 0 } @sumHours;
        my @prob     = grep { defined } map { getValue($_, 'precipitation_probability') } @sumHours;

        # temperature, feels-like temperatures are calculated from the hours with the extreme temperatures
        my ($hourMax) = sort { (getValue($b, 'temperature') // -999) <=> (getValue($a, 'temperature') // -999) } @hours;
        my ($hourMin) = sort { (getValue($a, 'temperature') //  999) <=> (getValue($b, 'temperature') //  999) } @hours;
        my %tempMax;
        $tempMax{air} = @temp ? sprintf("%.1f", (sort { $b <=> $a } @temp)[0]) + 0 : undef;        # dfc<X>_tt_h      - daily max temperature (°C)
        $tempMax{feelsLike} = apparentTemperature($tempMax{air}, humidity($hourMax), getValue($hourMax, 'wind_speed'));   # dfc<X>_tt_fl_h
        $tempMax{heatIndex} = undef;                                                                # dfc<X>_hi_h
        my %tempMin;
        $tempMin{air} = @temp ? sprintf("%.1f", (sort { $a <=> $b } @temp)[0]) + 0 : undef;        # dfc<X>_tt_l      - daily min temperature (°C)
        $tempMin{feelsLike} = apparentTemperature($tempMin{air}, humidity($hourMin), getValue($hourMin, 'wind_speed'));   # dfc<X>_tt_fl_l
        $tempMin{windChill} = undef;                                                                # dfc<X>_w_ch_l

        # wind
        my ($hourWind) = sort { (getValue($b, 'wind_speed') // -1) <=> (getValue($a, 'wind_speed') // -1) } @hours;
        my $avgDir     = averageDirection(map { [ getValue($_, 'wind_direction'), getValue($_, 'wind_speed') ] } @hours);
        my $avgSpeed   = mean(@speed);
        my $maxDir     = getValue($hourWind, 'wind_direction');
        my %windAvg;
        $windAvg{direction} = $avgDir;                                                              # dfc<X>_w_dir_a   - wind direction (degree)
        $windAvg{cardinal}  = getWindDirCardinal($avgDir);                                          #                  - cardinal and intercardinal directions
        $windAvg{speed}     = defined $avgSpeed ? sprintf("%.1f", $avgSpeed) + 0 : undef;           # dfc<X>_w_sp_a    - average wind speed in km/h
        $windAvg{gust}      = @gust ? sprintf("%.1f", mean(@gust)) + 0 : undef;                  # dfc<X>_w_gu_a    - average gust speed in km/h
        my %windMax;
        $windMax{direction} = defined $maxDir ? sprintf("%.0f", $maxDir) + 0 : undef;               # dfc<X>_w_dir_h   - wind direction at maximum wind speed
        $windMax{cardinal}  = getWindDirCardinal($windMax{direction});
        $windMax{speed}     = getFormatted('%.1f', $hourWind, 'wind_speed');                        # dfc<X>_w_sp_h    - maximum wind speed in km/h
        $windMax{gust}      = @gust ? sprintf("%.1f", (sort { $b <=> $a } @gust)[0]) + 0 : undef;   # dfc<X>_w_gu_h    - maximum gust speed in km/h

        # humidity
        my %humidity;
        $humidity{avg} = @humidity ? sprintf("%.1f", mean(@humidity)) + 0 : undef;               # dfc<X>_hu_a      - average humidity
        $humidity{max} = @humidity ? sprintf("%.1f", (sort { $b <=> $a } @humidity)[0]) + 0 : undef;   # dfc<X>_hu_h      - maximum humidity
        $humidity{min} = @humidity ? sprintf("%.1f", (sort { $a <=> $b } @humidity)[0]) + 0 : undef;   # dfc<X>_hu_l      - minimum humidity

        # most severe condition during the day (06:00 - 22:00) determines weather symbol, rain, sleet and snow only
        # with an amount. Condition and precipitation of a record belong to the preceding hour.
        my %severity = (thunderstorm => 6, hail => 5, snow => 4, sleet => 3, rain => 2, fog => 1, dry => 0);
        my @dayHours = grep { $_->{_hour} > 6 && $_->{_hour} <= 22 } @sumHours;
        @dayHours = @hours unless @dayHours;
        my $severityOf = sub {
            my $c = getValue($_[0], 'condition') // 'dry';
            return 0 if $c =~ /^(?:rain|sleet|snow)$/ && (getValue($_[0], 'precipitation') // 1) <= 0;
            return $severity{$c} // 0;
        };
        my ($worst) = sort { $severityOf->($b) <=> $severityOf->($a)
                             || (getValue($b, 'precipitation') // 0) <=> (getValue($a, 'precipitation') // 0) } @dayHours;
        my $condition  = getValue($worst, 'condition');
        my @dayCloud   = grep { defined } map { getValue($_, 'cloud_cover') } @dayHours;
        my $cloudCover = @dayCloud ? sprintf("%.0f", mean(@dayCloud)) + 0 : undef;

        # precipitation
        my $precipSum = sum(@precip);
        my %precipitation;
        $precipitation{probability} = @prob ? (sort { $b <=> $a } @prob)[0] + 0 : undef;            # dfc<X>_pop       - probability of precipitation (%)
        $precipitation{rainHigh}    = sprintf("%.1f", $precipSum) + 0;                              # dfc<X>_prec      - precipitation (mm)
        $precipitation{snowHigh}    = undef;                                                        # dfc<X>_snow      - not available from Bright Sky
        $precipitation{duration}    = scalar(grep { $_ > 0 } @precip);                              #                  - hours with precipitation
        $precipitation{type}        = precipType($condition, getValue($worst, 'precipitation'));   #                  - precipitation type

        # weather codes
        my %weatherCode;
        my ($loxoneCode, $w4lCode) = bs_to_lox($condition, $cloudCover, getValue($worst, 'precipitation'), undef, 0);
        $weatherCode{loxone}      = $loxoneCode;                                                    # dfc<X>_we_code   - Loxone code
        $weatherCode{weather4lox} = $w4lCode;                                                       # dfc<X>_we_icon   - Weather4Lox icon code
        $weatherCode{description} = description($w4lCode);                                          # dfc<X>_we_des
        $weatherCode{image}       = undef;                                                          #                  - future use, e.g. as background image
        $weatherCode{metar}       = getMetarCode($w4lCode);                                         #                  - METAR code

        # moon
        my $moon = moonData($dayEpoch, 1);
        $moon->{rise} = undef;                                                                      #                  - not available from Bright Sky
        $moon->{set}  = undef;

        my @pressure = grep { defined } map { getValue($_, 'pressure_msl') } @hours;
        my @dew      = grep { defined } map { getValue($_, 'dew_point') } @hours;
        my @vis      = grep { defined } map { getValue($_, 'visibility') } @hours;
        my @solar    = grep { defined } map { getValue($_, 'solar') } @sumHours;

        push @dailyData, {
            day            => $day,
            time           => \%time,
            sunrise        => defined $sunriseEpoch ? getTimeFromEpochFormatted('%H:%M', $timezone, { t => $sunriseEpoch }, 't') : undef,   # dfc<X>_sun_r
            sunset         => defined $sunsetEpoch  ? getTimeFromEpochFormatted('%H:%M', $timezone, { t => $sunsetEpoch },  't') : undef,   # dfc<X>_sun_s
            temperature    => { max => \%tempMax, min => \%tempMin },
            wind           => { avg => \%windAvg, max => \%windMax },
            humidity       => \%humidity,
            pressure       => @pressure ? sprintf("%.0f", mean(@pressure)) + 0 : undef,         # dfc<X>_pr        - air pressure (hPa)
            dewpoint       => @dew ? sprintf("%.1f", mean(@dew)) + 0 : undef,                   # dfc<X>_dp        - average dew point (°C)
            precipitation  => \%precipitation,
            weatherCode    => \%weatherCode,
            moon           => $moon,
            uvIndex        => undef,                                                               # dfc<X>_uvi       - not available from Bright Sky
            visibility     => @vis ? sprintf("%.2f", mean(@vis) / 1000) + 0 : undef,            # dfc<X>_vis       - average visibility in km
            solarEnergy    => @solar ? sprintf("%.2f", sum(@solar)) + 0 : undef,                   #                  - solar energy in kWh/m²
            cloudCover     => $cloudCover,                                                         # cloud cover in percentage
        };
        $day++;
    }

    LOGDEB "Adding additional daily forecasts without detailed logging ... " . $day . " daily forecasts were added.";

    # Build envelope and write JSON to file
    $weatherKey = "dailyforecast";
    $envelope = {
        refresh     => $refresh,
        generatedAt => $generatedAt,
        location    => $location,
        $grabberKey => {
            filename      => "$lbplogdir/$weatherKey.json",
            generatedAt   => $generatedAt,
            grabberLabel  => $grabberLabel,
            grabberScript => $grabberFile,
            role          => "primary",
            schemaVersion => "v1.0",
        },
        $weatherKey => \@dailyData,
    };
    writeJsonFile($lbplogdir, $weatherKey, $envelope);

} # End daily

##########################################################################
# Fetch hourly data
##########################################################################

if ( $hourly ) {

    my @hourlyData;
    my $hour = 1;               # used for hours, starts with 1 for first forecasted hour, 2 for next hour, etc.

    LOGINF "Reading hourly weather data from API response into W4L structure. Starting from current time " . _epochToIso($nowEpoch, $timezone) . " (epoch: $nowEpoch).";

    for my $i (0 .. $#records) {
        my $resHour = $records[$i];

        # In Weather4Lox hour H means H..H+1. Precipitation, its probability, condition, gusts and solar radiation of a
        # record belong to the PRECEDING hour, so these come from the next record. Temperature, wind, cloud cover etc.
        # stay at H (same as grabber_openmeteo.pl). The last record only completes the hour before.
        my $next = $records[$i + 1] // last;

        # Skip past hours (based on epoch time of the forecast hour and current epoch time)
        my $hourEpoch = $resHour->{_epoch};
        next if $hourEpoch <= $nowEpoch;
        my $dtHour = _epochToIso($hourEpoch, $timezone);

        if ($hour < 10) {
            LOGDEB "Adding hourly forecast (hfc${hour}_...) for $dtHour (epoch: $hourEpoch).";
        }

        my ($sunriseEpoch, $sunsetEpoch) = sunTimes($resHour->{_date}, $lat, $lon);

        # time
        my %time;
        $time{datetime} = $dtHour;
        $time{epoch}    = $hourEpoch;

        # temperature, feels-like temperature is not provided by Bright Sky and calculated
        my $windSpeed = getValue($resHour, 'wind_speed');
        my %temperature;
        $temperature{air} = getFormatted('%.1f', $resHour, 'temperature');                         # hfc<X>_tt        - air temperature (°C)
        $temperature{feelsLike} = apparentTemperature($temperature{air}, humidity($resHour), $windSpeed);   # hfc<X>_tt_fl
        $temperature{windChill} = undef;                                                           # hfc<X>_w_ch
        $temperature{heatIndex} = undef;                                                           # hfc<X>_hi

        # wind
        my %wind;
        my $windDir = getFormatted('%.0f', $resHour, 'wind_direction');
        $wind{direction} = $windDir;                                                               # hfc<X>_w_dir     - wind direction (degree)
        $wind{cardinal}  = getWindDirCardinal($windDir);                                           #                  - cardinal and intercardinal directions
        $wind{speed}     = getFormatted('%.1f', $resHour, 'wind_speed');                           # hfc<X>_w_sp      - wind speed (km/h)
        $wind{gust}      = getFormatted('%.1f', $next, 'wind_gust_speed');                         #                  - wind gust (km/h)

        # precipitation
        my $condition = getValue($next, 'condition');
        my %precipitation;
        $precipitation{probability} = getFormatted('%.0f', $next, 'precipitation_probability');    # hfc<X>_pop       - probability of precipitation (%)
        $precipitation{rainHigh}    = getFormatted('%.1f', $next, 'precipitation');                # hfc<X>_prec      - precipitation (mm)
        $precipitation{snowHigh}    = undef;                                                       # hfc<X>_snow      - not available from Bright Sky
        $precipitation{duration}    = undef;
        $precipitation{type}        = precipType($condition, getValue($next, 'precipitation'));   #                  - precipitation type

        # weather codes
        my $cloudCover = getFormatted('%.0f', $resHour, 'cloud_cover');
        my $isNight    = isNighttime($hourEpoch, $sunriseEpoch, $sunsetEpoch, getValue($resHour, 'icon'));
        my %weatherCode;
        my ($loxoneCode, $w4lCode) = bs_to_lox($condition, $cloudCover, getValue($next, 'precipitation'), getValue($resHour, 'icon'), 0);
        $weatherCode{loxone}      = $loxoneCode;                                                   # hfc<X>_we_code   - Loxone code
        $weatherCode{weather4lox} = $w4lCode;                                                      # hfc<X>_we_icon   - Weather4Lox icon code
        $weatherCode{description} = description($w4lCode, $isNight);                               # hfc<X>_we_des
        $weatherCode{metar}       = getMetarCode($w4lCode);                                        #                  - METAR code

        push @hourlyData, {
            hour           => $hour,
            time           => \%time,
            temperature    => \%temperature,
            humidity       => getFormatted('%.1f', { h => humidity($resHour) }, 'h'),              # hfc<X>_hu        - humidity in percentage
            wind           => \%wind,
            pressure       => getFormatted('%.0f', $resHour, 'pressure_msl'),                      # hfc<X>_pr        - air pressure (hPa)
            dewpoint       => getFormatted('%.1f', $resHour, 'dew_point'),                         # hfc<X>_dp        - dew point (°C)
            visibility     => getFormattedMultiplied('%.2f', 0.001, $resHour, 'visibility'),       # hfc<X>_vis       - visibility (km)
            solarRadiation => getFormattedMultiplied('%.1f', 1000, $next, 'solar'),                # hfc<X>_sr        - solar radiation in W/m² (average of the hour)
            uvIndex        => undef,                                                               # hfc<X>_uvi       - not available from Bright Sky
            precipitation  => \%precipitation,
            weatherCode    => \%weatherCode,
                                                                                                   # hfc<X>_oz        - ozone in DU, not available from Bright Sky
            cloudCover     => $cloudCover,                                                         # hfc<X>_sky       - cloud/sky cover (percentage from 0 to 100)
            moon           => moonData($hourEpoch, 2),
            isNight        => $isNight,                                                            # to use day or night icon for icon sets that have this feature
        };
        $hour++;
    }
    $hour--;
    LOGDEB "Adding additional hourly forecasts without detailed logging ... $hour hourly forecasts were added.";

    # Build envelope and write JSON to file
    $weatherKey = "hourlyforecast";
    $envelope = {
        refresh     => $refresh,
        generatedAt => $generatedAt,
        location    => $location,
        $grabberKey => {
            filename      => "$lbplogdir/$weatherKey.json",
            generatedAt   => $generatedAt,
            grabberLabel  => $grabberLabel,
            grabberScript => $grabberFile,
            role          => "primary",
            schemaVersion => "v1.0",
        },
        $weatherKey => \@hourlyData,
    };
    writeJsonFile($lbplogdir, $weatherKey, $envelope);

} # End hourly

LOGOK "Current data and forecasts saved successfully.";

# Exit
exit;

END
{
	LOGOK "END OF: $0. We are done. Good bye." if $log;
}
