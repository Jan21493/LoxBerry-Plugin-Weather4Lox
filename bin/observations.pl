#!/usr/bin/perl

# observations.pl
# Records the current weather values and creates hourlyobservations.json and
# dailyobservations.json for the last hours and days. Called by fetch.pl after
# the grabbers, so it does not depend on the weather services and intervals.
#
# The rules are in lib/Weather4Lox/Observations.pm.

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
use JSON ();          # apiCall() in grabber_utils.pl needs it
use JSON::PP;
use File::Copy;
use Getopt::Long;
use Time::Piece;
use Config::Simple;
use Fcntl qw(:flock);
use lib "$lbpbindir/lib";
use Weather4Lox::Observations qw(add_sample running_hour open_db store_hours load_hours missing_hours backfill_due
    history_url model_hours hourly_observations daily_observations);
use Weather4Lox::OpenMeteo qw(wmo_to_w4l);

require "$lbpbindir/grabber_utils.pl";
require "$lbpbindir/weather4lox_log.pl";

##########################################################################
# Read Settings
##########################################################################

# Version of this script
my $version = LoxBerry::System::pluginversion();

my $pcfg     = new Config::Simple("$lbpconfigdir/weather4lox.cfg");
# 0: "calculate from current data only", otherwise missing hours are filled
my $backfill = ($pcfg->param("SERVER.CRON_OBS") // '') ne '0';

my $label = "Observations";
my $hourlyMax = 72;                       # hours in hourlyobservations.json

# Commandline options
my $verbose = '';
my $fillNow = '';                         # fill missing hours now, no matter when the last query was
GetOptions ('verbose' => \$verbose,
            'quiet'   => sub { $verbose = 0 },
            'fill'    => \$fillNow,
            );

# Create a logging object
my %logOptions = (
    package => 'weather4lox',
    name => $label,
    logdir => "$lbplogdir",
);
my $log = startWeatherLog(%logOptions, verbose => $verbose,
    message => "Process to record the current weather values for the last hours and days");
if ($verbose) {
    $log->stdout(1);
    $log->loglevel(7);
}

LOGOK "-------------------- START OF: $0, Version $version --------------------";

# Only one process at a time, fetch.pl can also be started manually
open(my $lock, '>>', "$lbplogdir/observations.lock") or do {
    LOGCRIT "Cannot open $lbplogdir/observations.lock: $!";
    exit 1;
};
flock($lock, LOCK_EX);

##########################################################################
# Record
##########################################################################

my $envelope = readJsonFile($lbplogdir, "current");
if (!$envelope) {
    LOGERR "There are no current weather data, nothing to record.";
    exit 1;
}

# The database is written once per hour, the running hour is kept on the RAM disk
my $file = "$lbpdatadir/observations.db";
my ($db, $rows);
eval { $db = open_db($file); $rows = load_hours($db); 1 } or do {
    my $error = $@;
    LOGERR "Cannot read $file: $error";
    # A file that is locked or on a full disk is not damaged
    exit 1 unless $error =~ /malformed|not a database/;
    LOGERR "The file is damaged. It is kept as observations.db.damaged and a new one is created.";
    undef $db;
    move($file, "$file.damaged");
    $db = open_db($file);
    $rows = [];
};

my $now = time();
my $stateName = "observations_state";
my $state = -e "$lbplogdir/$stateName.json" ? readJsonFile($lbplogdir, $stateName) // {} : {};
my ($previous) = grep { !$_->{model} } @$rows;
my $finished = add_sample($state, $envelope, $now, $previous);
if ($finished) {
    store_hours($db, $now, $finished);
    LOGOK "Stored the hour " . _epochToIso($finished->{hour}, _systemTimezone()) . " with $finished->{samples} samples.";
}

##########################################################################
# Fill hours without a measurement with values of a weather model
##########################################################################

# Position for the weather model, sunrise and sunset
my ($latitude, $longitude) = @{ $envelope->{location} // {} }{qw(latitude longitude)};
($latitude, $longitude) = map { scalar $pcfg->param("SERVER.$_") } qw(COORDLAT COORDLONG)
    unless defined $latitude && defined $longitude;
my $located = !grep { !defined || !/^-?\d+(?:\.\d+)?$/ } $latitude, $longitude;

my @missing = missing_hours($finished ? [@$rows, $finished] : $rows, $now);
my $missing = @missing;
my $asked   = ref $state->{backfill} eq 'HASH' ? $state->{backfill} : {};
if ($missing && ($fillNow || ($backfill && backfill_due($asked, $now, @missing)))) {
    if (!$located) {
        LOGWARN "$missing hours are missing, but there are no coordinates to get them from Open-Meteo.";
    } else {
        # Saved first: if something fails here, the next run must not ask again
        $state->{backfill} = { time => $now, ok => 0 };
        writeJsonFile($lbplogdir, $stateName, $state);
        my $response = apiCall(
            url      => history_url($latitude, $longitude),
            maskkeys => 0,
            failok   => 1,
            info     => "$missing hours without a measurement",
        );
        my @model = model_hours($response, $now, sub { (wmo_to_w4l(@_))[1] });
        if (@model) {
            store_hours($db, $now, @model);
            $state->{backfill}{ok} = 1;
            LOGOK "Added values of the weather model for hours without a measurement.";
        }
    }
}
writeJsonFile($lbplogdir, $stateName, $state);

##########################################################################
# Create the JSON files
##########################################################################

$rows = load_hours($db);
$db->disconnect;
my $running = running_hour($state);
unshift @$rows, $running if $running;

my $generatedAt = _epochToIso($now, _systemTimezone());
# Language-specific weather descriptions, as character strings: writeJsonFile() encodes them
my $lang = $pcfg->param("SERVER.LANG") || 'en';
my $langData = readJsonFile("$lbhomedir/webfrontend/html/plugins/$lbpplugindir", "lang-$lang")
    // readJsonFile("$lbhomedir/webfrontend/html/plugins/$lbpplugindir", "lang-en")
    // {};
my $location = $located ? { latitude => $latitude, longitude => $longitude } : undef;
my %data = (
    hourlyobservations => hourly_observations($rows, $now, $hourlyMax, $location),
    dailyobservations  => daily_observations($rows, $now, $location,
        descriptions => $langData->{weather_descriptions}, metar => \&getMetarCode),
);
for my $weatherKey (sort keys %data) {
    writeJsonFile($lbplogdir, $weatherKey, {
        refresh     => $envelope->{refresh},
        generatedAt => $generatedAt,
        location    => $envelope->{location},
        recorder    => {
            filename      => "$lbplogdir/$weatherKey.json",
            generatedAt   => $generatedAt,
            grabberLabel  => $label,
            grabberScript => "observations.pl",
            schemaVersion => "v1.0",
        },
        $weatherKey => $data{$weatherKey},
    });
}

LOGOK "Recorded values saved successfully.";

exit;

END
{
    LOGOK "END OF: $0. We are done. Good bye." if $log;
}
