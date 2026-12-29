#!/usr/bin/perl

# grabber for fetching current conditions, daily and hourly forecasts from the
# Open-Meteo forecast API (https://open-meteo.com), no API key required.
# The conversion of the API response is in bin/lib/Weather4Lox/OpenMeteo.pm.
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
use Encode qw(encode_utf8);
use lib "$lbpbindir/lib";
use Weather4Lox::OpenMeteo qw(@MODELS forecast_url is_empty_response fill_missing current_data daily_data hourly_data);

require "$lbpbindir/grabber_utils.pl";
require "$lbpbindir/weather4lox_log.pl";

##########################################################################
# Read Settings
##########################################################################

# Version of this script
my $version = LoxBerry::System::pluginversion();

my $pcfg     = new Config::Simple("$lbpconfigdir/weather4lox.cfg");
my $lat      = $pcfg->param("SERVER.COORDLAT");
my $lon      = $pcfg->param("SERVER.COORDLONG");
my $lang     = $pcfg->param("SERVER.LANG") || 'en';
my $city     = $pcfg->param("SERVER.CITY");
my $country  = $pcfg->param("SERVER.COUNTRY");
my $model    = $pcfg->param("OPENMETEO.MODEL") || 'best_match';

# Grabber metadata for JSON envelope
my $grabberKey   = "openmeteo";
my $grabberLabel = "Open-Meteo";
my $grabberFile  = "grabber_openmeteo.pl";
my $refresh      = $pcfg->param("SERVER.CRON") // 60;

# Create a logging object
my %logOptions = (
	package => 'weather4lox',
	name => $grabberLabel,
	logdir => "$lbplogdir",
);

# Commandline options
my $verbose = '';
my $current = '';
my $daily = '';
my $hourly = '';
my $maskKeys = '';

GetOptions ('verbose' => \$verbose,
            'interval=i' => \$refresh,
            'quiet'   => sub { $verbose = 0 },
            'current' => \$current,
            'daily' => \$daily,
            'hourly' => \$hourly,
            'maskkeys' => \$maskKeys,     # accepted for compatibility with fetch.pl, Open-Meteo has no API key
            );

my $log = startWeatherLog(%logOptions, verbose => $verbose,
    message => "GRABBER process to retrieve weather data from Open-Meteo");
if ($verbose) {
	$log->stdout(1);
	$log->loglevel(7);
}

LOGOK "-------------------- START OF: $0, Version $version --------------------";

requireOrLogdie('Astro::MoonPhase');

# all values in current, daily, and hourly JSONs are in local time, so proper time zone information is important
my $timezone = _systemTimezone();
LOGDEB "Using timezone: $timezone, current local system time is " . localtime->datetime;

if ( !defined $lat || $lat !~ /^-?\d+(?:\.\d+)?$/ || !defined $lon || $lon !~ /^-?\d+(?:\.\d+)?$/ ) {
	LOGCRIT "No valid coordinates configured. Please set the location in the plugin settings.";
	exit 1;
}
if ( !grep { $_ eq $model } @MODELS ) {
	LOGWARN "Unknown Open-Meteo model '$model' in configuration, using best_match instead.";
	$model = 'best_match';
}

# Read language-specific weather descriptions
my $jsonDecoder = JSON::XS->new->utf8->boolean_values(JSON::PP::false, JSON::PP::true);
my $langData = readJsonFile("$lbhomedir/webfrontend/html/plugins/$lbpplugindir", "lang-$lang", $jsonDecoder)
            // readJsonFile("$lbhomedir/webfrontend/html/plugins/$lbpplugindir", "lang-en", $jsonDecoder)
            // {};
# Character strings: writeJsonFile() encodes to UTF-8 itself, an encode_utf8()
# here would encode them twice (umlauts garbled in the themes)
my %descriptions = %{ $langData->{weather_descriptions} // {} };

##########################################################################
# Fetch data
##########################################################################

my $results = apiCall(
	url      => forecast_url(latitude => $lat, longitude => $lon, timezone => $timezone, model => $model),
	maskkeys => 0,
	retry    => 1,
	info     => "for lat=$lat lon=$lon with model $model (current, daily, and hourly weather data)",
);

# Short-range models leave later hours and days empty, models outside their area
# return only nulls. Fill missing values from best_match in both cases.
if ($model ne 'best_match') {
	my $empty = is_empty_response($results);
	my $fallback = apiCall(
		url      => forecast_url(latitude => $lat, longitude => $lon, timezone => $timezone, model => 'best_match'),
		maskkeys => 0,
		failok   => 1,
		retry    => 1,
		info     => "for lat=$lat lon=$lon with model best_match (to fill values missing in $model)",
	);
	if ($fallback) {
		my $filled = fill_missing($results, $fallback);
		if ($empty) {
			LOGWARN "Model $model returned no weather codes for this location. Using best_match instead. Please choose another model in the plugin settings.";
		} elsif ($filled) {
			LOGINF "Model $model does not cover the whole forecast period, $filled values were filled from best_match.";
		}
	} elsif ($empty) {
		LOGCRIT "Model $model returned no data for this location and best_match could not be fetched.";
		exit 2;
	} else {
		LOGWARN "best_match could not be fetched, values missing in model $model (later hours and days) stay empty.";
	}
}

my %convertOptions = (
	timezone     => $timezone,
	now          => time(),
	descriptions => \%descriptions,
	cardinal     => \&getWindDirCardinal,
	metar        => \&getMetarCode,
);

##########################################################################
# Common data
##########################################################################

# The API is queried with the system timezone, so all times match the LoxBerry
# (as expected by datatoloxone.pl)
my $timezoneFromApi = $results->{timezone} // $timezone;

my $generatedAt = localtime->datetime;
my $nowEpoch = time();
my ($tzShort, $tzOffset);
{
	local $ENV{TZ} = $timezoneFromApi;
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
	countryCode => undef,
	elevation   => defined $results->{elevation} ? $results->{elevation} + 0 : undef,
	latitude    => defined $results->{latitude}  ? $results->{latitude} + 0  : undef,
	longitude   => defined $results->{longitude} ? $results->{longitude} + 0 : undef,
	timezone    => $timezoneFromApi,
	tzOffset    => $tzOffset,
	tzShort     => $tzShort,
};

# moon data for the given epoch time
sub moonData {
	my ($epoch, $digits) = @_;
	my ($moonphase, $moonillum, $moonage) = (Astro::MoonPhase::phase($epoch))[0,1,2];
	my $fmt = "%.${digits}f";
	return {
		age       => sprintf($fmt, $moonage) + 0,
		percent   => sprintf($fmt, $moonillum * 100) + 0,
		phase     => sprintf($fmt, $moonphase * 100) + 0,
		direction => getMoonDirection($moonage),
	};
}

sub writeEnvelope {
	my ($weatherKey, $data) = @_;
	my $envelope = {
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
		$weatherKey => $data,
	};
	writeJsonFile($lbplogdir, $weatherKey, $envelope);
}

##########################################################################
# Current data
##########################################################################

if ( $current ) {
	LOGINF "Reading current weather data from API response into W4L structure.";
	my $currentData = current_data($results, %convertOptions);
	$currentData->{moon} = moonData($currentData->{time}{epoch} // $nowEpoch, 2);
	writeEnvelope("current", $currentData);
}

##########################################################################
# Daily forecast
##########################################################################

if ( $daily ) {
	LOGINF "Reading daily weather data from API response into W4L structure.";
	my $dailyData = daily_data($results, %convertOptions);
	for my $day (@$dailyData) {
		my $moon = moonData($day->{time}{epoch} // $nowEpoch, 1);
		$moon->{rise} = undef;          # not available from Open-Meteo
		$moon->{set}  = undef;
		$day->{moon} = $moon;
	}
	LOGDEB scalar(@$dailyData) . " daily forecasts were added.";
	writeEnvelope("dailyforecast", $dailyData);
}

##########################################################################
# Hourly forecast
##########################################################################

if ( $hourly ) {
	LOGINF "Reading hourly weather data from API response into W4L structure.";
	my $hourlyData = hourly_data($results, %convertOptions);
	$_->{moon} = moonData($_->{time}{epoch}, 2) for @$hourlyData;
	LOGDEB scalar(@$hourlyData) . " hourly forecasts were added.";
	writeEnvelope("hourlyforecast", $hourlyData);
}

LOGOK "Current data and forecasts saved successfully.";

exit;

END
{
	LOGOK "END OF: $0. We are done. Good bye." if $log;
}
