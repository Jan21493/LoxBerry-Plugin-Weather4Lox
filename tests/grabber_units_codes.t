#!/usr/bin/perl
# 1. Every weather code in the mapping tables of the grabbers must be known to
#    the language files and to all icon sets. Otherwise the themes show no icon
#    and datatoloxone.pl sends "-" as description.
# 2. Runs grabber_weatherflow.pl and grabber_visualcrossing.pl with stubbed
#    LoxBerry modules and API answers and checks the units. No network access.
use strict;
use warnings;
use utf8;
use Test::More;
use Config::Simple;
use File::Basename qw(basename dirname);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP qw(encode_json decode_json);

my $root = "$FindBin::Bin/..";

sub slurp {
    open my $fh, '<:raw', $_[0] or die "$_[0]: $!";
    local $/;
    return <$fh>;
}

# --- 1. weather codes ---------------------------------------------------------
my $descriptions = decode_json(slurp("$root/webfrontend/html/lang-en.json"))->{weather_descriptions};
my %icons = map { basename(dirname($_)) => decode_json(slurp($_))->{icons} }
    glob("$root/webfrontend/html/icons/*/icon_mapping.json");
cmp_ok(scalar keys %icons, '>=', 10, 'icon sets found');

for my $service (qw(openweather visualcrossing weatherflow wetteronline wttrin)) {
    my %codes = map { $_ => 1 }
        slurp("$root/bin/grabber_$service.pl") =~ /=>\s*\[\s*"?\d+"?\s*,\s*["'](\w+)["']/g;
    cmp_ok(scalar keys %codes, '>=', 10, "$service: weather codes found");
    is_deeply([grep { !exists $descriptions->{$_} } sort keys %codes], [], "$service: all codes have a description");
    for my $set (sort keys %icons) {
        is_deeply([grep { !exists $icons{$set}{$_} } sort keys %codes], [], "$service: all codes have an icon in set $set");
    }
}

# --- 2. units -----------------------------------------------------------------
my $dir = tempdir(CLEANUP => 1);
make_path("$dir/sdk/$_") for qw(LoxBerry LWP Astro);
make_path("$dir/bin");
symlink("$root/bin/grabber_utils.pl", "$dir/bin/grabber_utils.pl") or die $!;

sub fixture {
    my ($path, $contents) = @_;
    open my $fh, '>:raw', "$dir/$path" or die "$path: $!";
    print {$fh} $contents;
    close $fh or die "$path: $!";
}

fixture('sdk/LoxBerry/System.pm', <<'PERL');
package LoxBerry::System;
use Config::Simple;
use JSON;
use Exporter 'import';
our @EXPORT = qw($lbpconfigdir $lbplogdir $lbpbindir);
our $lbpconfigdir = our $lbplogdir = $ENV{UNITS_TEST_HOME};
our $lbpbindir = "$ENV{UNITS_TEST_HOME}/bin";
sub pluginversion { 'test' }
sub readlanguage { () }
1;
PERL
fixture('sdk/LoxBerry/Log.pm', <<'PERL');
package LoxBerry::Log;
use Exporter 'import';
our @EXPORT = qw(LOGOK LOGINF LOGDEB LOGWARN LOGERR LOGCRIT);
sub LOGOK {} sub LOGINF {} sub LOGDEB {} sub LOGWARN {}
sub LOGERR { print STDERR "ERR @_\n" } sub LOGCRIT { print STDERR "CRIT @_\n" }
1;
PERL
fixture('sdk/Astro/MoonPhase.pm', <<'PERL');
package Astro::MoonPhase;
sub phase { return (0.5, 1, 14.8, 384400, 0.5, 149600000, 0.5) }
1;
PERL
# better_forecast converts the wind like the real API: m/s unless units_wind=kph is given
# (https://apidocs.tempestwx.com/reference/get_better-forecast-1)
fixture('sdk/LWP/UserAgent.pm', <<'PERL');
package LWP::UserAgent;
use JSON::PP ();
sub new { bless {}, shift }
sub get {
    my ($self, $url) = @_;
    my ($file) = $url =~ m{/better_forecast\?} ? 'forecast'
        : $url =~ m{/observations/stn/1\?units_temp=c&units_wind=kph&units_pressure=mb&units_distance=km&units_precip=mm&api_key=test$} ? 'observation'
        : $url =~ m{/timeline/} ? 'timeline' : die "unexpected URL $url";
    open my $fh, '<:raw', "$ENV{UNITS_TEST_HOME}/$file.json" or die $!;
    my $data = JSON::PP->new->utf8->decode(do { local $/; <$fh> });
    if ($file eq 'forecast' && $url =~ /[?&]units_wind=kph(?:&|$)/) {
        for my $hour (@{ $data->{forecast}{hourly} }) { $_ *= 3.6 for @$hour{qw(wind_avg wind_gust)} }
    }
    return bless { content => JSON::PP->new->utf8->encode($data) }, 'LWP::TestResponse';
}
package LWP::TestResponse;
sub content { $_[0]{content} }
sub status_line { '200 OK' }
1;
PERL
fixture('bin/weather4lox_log.pl', 'sub startWeatherLog { 1 } 1;');
fixture('weather4lox.cfg', <<'CFG');
[WEATHERFLOW]
APIKEY=test
STATIONID=1
[VISUALCROSSING]
APIKEY=test
[SERVER]
LANG=de
COORDLAT=46.6
COORDLONG=13.8
CITY=Villach
COUNTRY=Austria
CRON=60
MASKKEYS=1
CFG

my $now = time();
fixture('forecast.json', encode_json({
    latitude => 46.6, longitude => 13.8, timezone => 'UTC', station => { elevation => 29.98 },
    current_conditions => { time => $now, icon => 'clear-day', feels_like => 6.7, dew_point => 6.6 },
    forecast => { daily => [], hourly => [map { {
        time => $now + $_ * 3600, icon => 'clear-day', air_temperature => 3, wind_avg => 5, wind_gust => 10, wind_direction => 90,
        sea_level_pressure => 1021.3,   # the hourly forecast has no station_pressure
    } } 1 .. 3] },
}));
# Deliberately reorder ob_fields to ensure values are matched by field name.
fixture('observation.json', encode_json({
    station_id => 1, timezone => 'UTC', type => 'obs_station',
    ob_fields => [qw(air_temp wind_dir timestamp rh wind_gust wind_avg station_pressure sea_level_pressure
        solar_radiation uv precip_type report_interval precip_accumulation
        nc_local_day_precip_accumulation local_day_precip_accumulation)],
    obs => [[8.5, 0, $now - 60, 87, 20.1, 16.9, 988, 991.9, 9, 0.02, 1, 1, 0.2, 1.079475, 1.094602]],
    units => { units_temp => 'c', units_wind => 'kph', units_distance => 'km', units_precip => 'mm', units_pressure => 'mb' },
}));
# Visual Crossing, unitGroup=metric: precip in mm, snow in cm
# (https://www.visualcrossing.com/resources/documentation/weather-api/unit-groups-and-measurement-units/)
my %snow = (icon => 'snow', cloudcover => 100, temp => -2, feelslike => -7, precip => 1.2, snow => 1.5, preciptype => ['snow']);
fixture('timeline.json', encode_json({
    latitude => 46.6, longitude => 13.8, timezone => 'UTC',
    currentConditions => { %snow, datetimeEpoch => $now, sunriseEpoch => $now - 3600, sunsetEpoch => $now + 3600 },
    days => [{ %snow, datetimeEpoch => $now, sunriseEpoch => $now - 3600, sunsetEpoch => $now + 3600, snow => 6,
        hours => [(map { { %snow, source => 'obs', datetimeEpoch => $now - $_ * 3600 } } 1, 2),
                  (map { { %snow, source => 'fcst', datetimeEpoch => $now + $_ * 3600 } } 1, 2)] }],
}));

sub run_grabber {
    my ($service, @args) = @_;
    local $ENV{UNITS_TEST_HOME} = $dir;
    is(system($^X, "-I$dir/sdk", "$root/bin/grabber_$service.pl", @args), 0, "$service: grabber runs");
}

run_grabber('weatherflow', '--current', '--hourly');
my $weatherflow = decode_json(slurp("$dir/current.json"));
my $current = $weatherflow->{current};
is($current->{time}{epoch}, $now - 60, 'weatherflow: current time is the observation timestamp');
is($weatherflow->{location}{elevation}, 29.98, 'weatherflow: elevation from forecast station metadata');
is_deeply($current->{temperature}, { air => 8.5, feelsLike => 6.7, windChill => undef, heatIndex => undef },
    'weatherflow: observed air temperature and available derived temperatures in Celsius');
is($current->{humidity}, 87, 'weatherflow: observed relative humidity in percent');
is($current->{pressure}, 992, 'weatherflow: observed pressure at sea level in mb, not the station pressure');
is($current->{dewpoint}, 6.6, 'weatherflow: dew point from forecast current conditions');
is($current->{solarRadiation}, 9, 'weatherflow: observed solar radiation in W/m2');
is($current->{uvIndex}, 0, 'weatherflow: observed UV index rounded to an integer');
is_deeply($current->{wind}, { direction => 0, cardinal => 'N', speed => 16.9, gust => 20.1 },
    'weatherflow: current wind and gusts already in km/h, with zero-degree direction preserved');
is($current->{precipitation}{rainToday}, 1.09, 'weatherflow: observed daily rain already in mm');
is($current->{precipitation}{rain1hr}, undef, 'weatherflow: one-minute rain is not a one-hour total');
is($current->{precipitation}{type}, 'rain', 'weatherflow: observation precipitation code 1 means rain');
my $hfc = decode_json(slurp("$dir/hourlyforecast.json"))->{hourlyforecast};
is($hfc->[0]{wind}{speed}, 18, 'weatherflow: hourly wind of 5 m/s is 18 km/h');
is($hfc->[0]{wind}{gust}, 36, 'weatherflow: hourly gusts of 10 m/s are 36 km/h');
is($hfc->[0]{pressure}, 1021, 'weatherflow: hourly pressure at sea level in mb');

run_grabber('visualcrossing', '--current', '--daily', '--hourly');
my $cur = decode_json(slurp("$dir/current.json"))->{current};
is_deeply($cur->{temperature}, { air => -2, feelsLike => -7, windChill => undef, heatIndex => undef },
    'visualcrossing: feels-like temperature is not used as wind chill');
$cur = $cur->{precipitation};
my $dfc = decode_json(slurp("$dir/dailyforecast.json"))->{dailyforecast}[0]{precipitation};
$hfc = decode_json(slurp("$dir/hourlyforecast.json"))->{hourlyforecast}[0]{precipitation};
is($cur->{snow1hr}, 1.5, 'visualcrossing: current snow in cm');
is($cur->{snowToday}, 3, 'visualcrossing: snow of today is the sum of the observed hours in cm');
is($dfc->{snowHigh}, 6, 'visualcrossing: daily snow in cm');
is($hfc->{snowHigh}, 1.5, 'visualcrossing: hourly snow in cm, same unit as the daily value');
is($hfc->{rainHigh}, 1.2, 'visualcrossing: precipitation in mm');

done_testing;
