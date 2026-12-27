#!/usr/bin/perl
# Runs grabber_openmeteo_airquality.pl with stubbed LoxBerry modules and stubbed
# API answers. Checks the personal pollen mix (0-7) and the hours at the end of the
# forecast, for which Open-Meteo returns null. No network access.
use strict;
use warnings;
use utf8;
use Test::More;
use Config::Simple;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP qw(encode_json decode_json);
use POSIX qw(strftime);

my $root = "$FindBin::Bin/..";
my $dir  = tempdir(CLEANUP => 1);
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
our @EXPORT = qw($lbpconfigdir $lbplogdir $lbpbindir $lbphtmldir);
our $lbpconfigdir = our $lbplogdir = our $lbphtmldir = $ENV{AQ_TEST_HOME};
our $lbpbindir = "$ENV{AQ_TEST_HOME}/bin";
sub pluginversion { 'test' }
sub readlanguage { () }
1;
PERL
fixture('sdk/LoxBerry/Log.pm', <<'PERL');
package LoxBerry::Log;
use Exporter 'import';
our @EXPORT = qw(LOGOK LOGINF LOGDEB LOGWARN LOGERR LOGCRIT);
sub LOGOK {} sub LOGINF {} sub LOGDEB {}
sub LOGWARN { print STDERR "WARN @_\n" }
sub LOGERR { print STDERR "ERR @_\n" } sub LOGCRIT { print STDERR "CRIT @_\n" }
1;
PERL
fixture('sdk/Astro/MoonPhase.pm', <<'PERL');
package Astro::MoonPhase;
sub phase { return (0.5, 1, 14.8, 384400, 0.5, 149600000, 0.5) }
1;
PERL
fixture('sdk/LWP/UserAgent.pm', <<'PERL');
package LWP::UserAgent;
sub new { bless {}, shift }
sub get {
    my ($self, $url) = @_;
    die "unexpected URL $url" unless $url =~ m{^https://air-quality-api\.open-meteo\.com/v1/air-quality\?};
    open my $fh, '<:raw', "$ENV{AQ_TEST_HOME}/api.json" or die $!;
    local $/;
    return bless { content => <$fh> }, 'LWP::TestResponse';
}
package LWP::TestResponse;
sub content { $_[0]{content} }
sub status_line { '200 OK' }
1;
PERL
fixture('bin/weather4lox_log.pl', 'sub startWeatherLog { 1 } 1;');
fixture('weather4lox.cfg', <<'CFG');
[SERVER]
COORDLAT=46.6
COORDLONG=13.8
CRON=60
CFG

my @types = qw(alder birch grass mugwort olive ragweed);

# Five days from today 00:00 local time, like the API with forecast_days=5
my @now   = localtime;
my @times = map { strftime('%Y-%m-%dT%H:00', 0, 0, $_ % 24, $now[3] + int($_ / 24), $now[4], $now[5]) } 0 .. 119;

# Values until the hour where the forecast ends, then null
sub series {
    my ($value, $hours) = @_;
    return [map { $_ < $hours ? $value : undef } 0 .. 119];
}

# pollen: grains/m3 per type, sensitivity: 0-7 per type, ends: hours with pollen, methane and everything else
sub run_grabber {
    my (%p) = @_;
    my ($pollen_end, $methane_end, $end) = @{ $p{ends} // [74, 100, 110] };
    fixture('w4l-settings.json', encode_json({ pollen => { (map { $_ => 0 } @types), %{ $p{sensitivity} // {} } } }));
    fixture('api.json', encode_json({ hourly => {
        time => \@times,
        (map { ("${_}_pollen" => series($p{pollen}{$_} // 0, $pollen_end)) } @types),
        methane => series(1400, $methane_end),
        (map { $_ => series(20, $end) } qw(pm2_5 pm10 dust carbon_monoxide carbon_dioxide ozone ammonia
            sulphur_dioxide nitrogen_dioxide european_aqi european_aqi_pm2_5 european_aqi_pm10
            european_aqi_ozone european_aqi_nitrogen_dioxide european_aqi_sulphur_dioxide)),
        aerosol_optical_depth => series(0.12, $end),
        uv_index => series(0.4, $end), uv_index_clear_sky => series(0.5, $end),
    } }));
    # The weather service has already delivered a UV index of 2
    fixture('current.json', encode_json({ refresh => 60, current => { uvIndex => 2 } }));
    fixture('hourlyforecast.json', encode_json({ refresh => 60,
        hourlyforecast => [map { { time => { datetime => "$_:00" }, uvIndex => 2 } } @times] }));
    fixture('dailyforecast.json', encode_json({ refresh => 60,
        dailyforecast => [map { { time => { datetime => $times[$_ * 24] . ':00' } } } 0 .. 4] }));

    local $ENV{AQ_TEST_HOME} = $dir;
    is(system($^X, "-I$dir/sdk", "$root/bin/grabber_openmeteo_airquality.pl"), 0, "$p{name}: grabber runs");
    return map {
        open my $fh, '<:raw', "$dir/$_.json" or die "$_.json: $!";
        decode_json(do { local $/; <$fh> })->{$_};
    } qw(current hourlyforecast dailyforecast);
}

# --- 1. personal mix, scale 0-7 -------------------------------------------------
# birch 40 grains/m3 = level 4, 1000 grains/m3 = level 7, grass 1 grain/m3 = level 1
for my $case (
    ['one allergy, level 4',                { birch => 40 },                    { birch => 7 },             4],
    ['a low sensitivity alone, same level', { birch => 40 },                    { birch => 2 },             4],
    ['everything at the maximum',           { map { $_ => 1000 } @types },      { map { $_ => 7 } @types }, 7],
    ['high levels count more',              { birch => 1000, grass => 1 },      { birch => 7, grass => 7 }, 5],
    ['the sensitivity is the weight',       { birch => 1000, grass => 1 },      { birch => 1, grass => 7 }, 3],
    ['other pollen are ignored',            { birch => 1000 },                  { grass => 7 },             0],
    ['no sensitivity configured',           { birch => 1000 },                  {},                         0],
) {
    my ($name, $pollen, $sensitivity, $mix) = @$case;
    my ($cur, $hfc, $dfc) = run_grabber(name => $name, pollen => $pollen, sensitivity => $sensitivity);
    is($cur->{pollen}{personalMix}, $mix, "$name: current");
    is($hfc->[30]{pollen}{personalMix}, $mix, "$name: hourly");
    is($dfc->[1]{pollen}{avg}{personalMix}, $mix, "$name: daily average");
    is($dfc->[1]{pollen}{max}{personalMix}, $mix, "$name: daily maximum");
}

# --- 2. end of the forecast -----------------------------------------------------
my ($cur, $hfc, $dfc) = run_grabber(name => 'forecast ends', pollen => { birch => 40 }, sensitivity => { birch => 7 });
is($cur->{pollen}{birch}, 4, 'current pollen level');
is($cur->{pollen}{grass}, 0, 'a delivered 0 stays 0');
is($cur->{uvIndex}, 0.4, 'current UV index');
is($cur->{airQuality}{methane}, 1400, 'current air quality');
is($hfc->[73]{pollen}{birch}, 4, 'last hour with pollen');
is($hfc->[74]{pollen}, undef, 'no pollen after the end of the pollen forecast');
is($hfc->[99]{airQuality}{methane}, 1400, 'last hour with methane');
ok(!exists $hfc->[100]{airQuality}{methane}, 'methane is left out after its last hour');
is($hfc->[100]{airQuality}{pm25}, 20, 'other values of the same hour are kept');
ok(!exists $hfc->[100]{airQuality}{uvIndex}, 'the UV index is not part of the air quality');
is($hfc->[109]{europeanAqi}{maximum}, 20, 'last hour with an air quality index');
is($hfc->[110]{europeanAqi}, undef, 'no air quality index after its last hour');
is($hfc->[110]{airQuality}, undef, 'no air quality after its last hour');
is($hfc->[109]{uvIndex}, 0.4, 'last hour with a UV index');
is($hfc->[110]{uvIndex}, 2, 'then the UV index of the weather service is kept');
is($dfc->[1]{airQuality}{avg}{aerosolOpticalDepth}, 0.12, 'daily average of the aerosol optical depth');
is($dfc->[1]{airQuality}{avg}{pm25}, 20, 'other daily averages are integers as before');
is($dfc->[4]{pollen}, undef, 'no pollen for the last day');

# --- 3. no values at all ----------------------------------------------------------
($cur, $hfc, $dfc) = run_grabber(name => 'no values', ends => [0, 0, 0]);
is($cur->{uvIndex}, 2, 'current UV index of the weather service is kept');
is($cur->{$_}, undef, "current: no $_") for qw(pollen airQuality europeanAqi);

done_testing;
