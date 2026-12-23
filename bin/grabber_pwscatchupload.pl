#!/usr/bin/perl

# Grabber for overwriting data by PWSCatchUpload data

# Copyright 2016-2023 Michael Schlenstedt, michael@loxberry.de
#                     Christian Fenzl, christian@loxberry.de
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
use JSON::PP;
use File::Basename qw(basename);
use utf8;
use Encode qw(encode_utf8);
use Getopt::Long;
use Time::Piece;

require "$lbpbindir/grabber_utils.pl";
require "$lbpbindir/weather4lox_log.pl";

##########################################################################
# Read Settings
##########################################################################

# Version of this script
my $version = LoxBerry::System::pluginversion();

# params from config
my $pcfg = new Config::Simple("$lbpconfigdir/weather4lox.cfg");

my $file = "/dev/shm/pwscatchupload_w4l.json";

# The PWSCatchUpload plugin writes the file with every upload of the station. If the station stops
# sending, the file just stays there. Same limit as for the stale flag of own weather stations.
my $maxAge = 10 * 60; # seconds

# names for JSON
my $grabberFile     = basename(__FILE__);
my $grabberLabel    = "WU PWS Upload Catcher";
my $grabberKey      = "pwscatchupload";
my $refresh         = 60;

# Read language phrases
my %L = LoxBerry::System::readlanguage("language.ini");

# Create a logging object
my %logOptions = (
	package => 'weather4lox',
	name => "$grabberLabel",
	logdir => "$lbplogdir",
);

# Commandline options
my $verbose = '';

GetOptions ('verbose' => \$verbose,
            'interval=i' => \$refresh,
            'quiet'   => sub { $verbose = 0 });

my $log = startWeatherLog(%logOptions, verbose => $verbose,
    message => "GRABBER process to catch weather data from WU PWS upload");
if ($verbose) {
	$log->stdout(1);
	$log->loglevel(7);
}

LOGOK "-------------------- START OF: $0, Version $version --------------------";

# all values in current, daily, and hourly JSONs are in local time, so proper time zone information is important
my $timezone = _systemTimezone();
LOGDEB "Using timezone: $timezone, current local system time is " . _epochToIso(time(), $timezone);

LOGINF "Reading data from $file";
my $json = LoxBerry::System::read_file("$file");
if (!$json) {
  LOGCRIT "Failed to read data from $file";
  exit 2;
} else {
  LOGOK "Data read successfully.";
}

# Decode JSON response
my $resCurrent = JSON::PP->new->utf8->decode($json);

# Do not overwrite the data of the weather service with old values if the station does not send anymore
my $currentEpoch = getFormatted('%.0f', $resCurrent, 'cur_date') // 0;
my $dtCurrent = _epochToIso($currentEpoch, $timezone);
if (time() - $currentEpoch > $maxAge) {
    LOGCRIT "The last upload of the weather station was at $dtCurrent. The data is too old and will not be used.";
    exit 2;
}

# Returns undef if the station does not deliver the value. PWSCatchUpload omits missing values. Stations may
# also upload -9999 for a missing value, which PWSCatchUpload converts like a real one (e.g. to -5572.78 C).
sub stationValue {
    my ($fmt, $key, $min) = @_;
    my $value = getFormatted($fmt, $resCurrent, $key);
    return defined $value && $value >= $min ? $value : undef;
}

# Read existing current.json envelope
my $weatherKey = "current";
my $envelope = readJsonFile($lbplogdir, $weatherKey);
my $cur = $envelope->{$weatherKey} // {};

LOGDEB "Adding $grabberLabel data to $weatherKey weather data (existing values for same keys will be overwritten).";

LOGINF "Local observation time was $dtCurrent (epoch: $currentEpoch)";

# time
$cur->{time}{datetime}   = $dtCurrent;                                       # cur_date_des - is always in local time of Loxberry
$cur->{time}{epoch}      = $currentEpoch;                                    # cur_date     - is always in UNIX epoch time

# All values are only set if defined, otherwise we might overwrite existing valid data with undefined values

# Temperature
my $temp = stationValue('%.1f', 'cur_tt', -100);
$cur->{temperature}{air} = $temp if defined $temp;                           # cur_tt - air temperature (C)

# Wind chill is only relevant if it differs significantly from the actual temperature
my $windChill = stationValue('%.1f', 'cur_w_ch', -100);
if (defined $windChill && (defined $temp && abs($windChill - $temp) > 0.1 || !defined $cur->{temperature}{windChill})) {
    $cur->{temperature}{windChill} = $windChill;                             # cur_w_ch - wind chill (C)
}

# Wind data
my $windDir = stationValue('%.0f', 'cur_w_dir', 0);
if (defined $windDir) {
    $cur->{wind}{direction} = $windDir;                                      # cur_w_dir - wind direction (degree)
    $cur->{wind}{cardinal}  = getWindDirCardinal($windDir);                  # to calculate cur_w_dirdes - wind direction description
}
my $windSpeed = stationValue('%.2f', 'cur_w_sp', 0);
$cur->{wind}{speed} = $windSpeed if defined $windSpeed;                      # cur_w_sp - wind speed (km/h)
my $windGust = stationValue('%.2f', 'cur_w_gu', 0);
$cur->{wind}{gust} = $windGust if defined $windGust;                         # cur_w_gu - wind gust (km/h)

# Other weather data
my $humidity = stationValue('%.1f', 'cur_hu', 0);
$cur->{humidity} = $humidity if defined $humidity;                           # cur_hu - humidity (%)
my $pressure = stationValue('%.0f', 'cur_pr', 1);
$cur->{pressure} = $pressure if defined $pressure;                           # cur_pr - air pressure (hPa)
my $dewpoint = stationValue('%.1f', 'cur_dp', -100);
$cur->{dewpoint} = $dewpoint if defined $dewpoint;                           # cur_dp - dew point (C)
my $solarRadiation = stationValue('%.0f', 'cur_sr', 0);
$cur->{solarRadiation} = $solarRadiation if defined $solarRadiation;         # cur_sr - solar radiation (W/m2)

# Add grabber metadata
my $generatedAt = _epochToIso(time(), $timezone);
$envelope->{$grabberKey} = {
    filename        => "$lbplogdir/$weatherKey.json",
    generatedAt     => $generatedAt,
    grabberLabel    => $grabberLabel,
    grabberScript   => $grabberFile,
    role            => "localStation",
    schemaVersion   => "v1.0",
};
$envelope->{$weatherKey} = $cur;

if ($refresh < $envelope->{refresh}) {
    LOGINF "Reducing refresh interval for $weatherKey weather data from $envelope->{refresh} to $refresh minutes.";
    $envelope->{refresh} = $refresh;
}
$envelope->{generatedAt} = $generatedAt;

# Write JSON back to file
writeJsonFile($lbplogdir, $weatherKey, $envelope);

# Give OK status to client.
LOGOK "Current Data saved successfully.";

# Exit
exit;

END
{
	LOGOK "END OF: $0. We are done. Good bye." if $log;
}
