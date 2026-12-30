#!/usr/bin/perl

# Bright Sky grabber: values the DWD forecast does not deliver (humidity), hours with "rain" but 0.0 mm, precipitation of
# the preceding hour, places without current weather (HTTP status 404) and descriptions in the selected language.
# Runs grabber_brightsky.pl with stubbed LoxBerry modules, API answers and time. No network access.

use strict;
use warnings;
use Test::More;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP qw(encode_json decode_json);
use POSIX qw(mktime strftime tzset);

my $root = "$FindBin::Bin/..";
my $dir = tempdir(CLEANUP => 1);
make_path(map { "$dir/$_" } qw(sdk/LoxBerry sdk/LWP sdk/Astro bin webfrontend/html/plugins/weather4lox));
symlink("$root/bin/$_", "$dir/bin/$_") or die $! for qw(grabber_utils.pl lib);
for my $file (glob("$root/webfrontend/html/lang-*.json")) {
    my ($name) = $file =~ m{([^/]+)\z};
    symlink($file, "$dir/webfrontend/html/plugins/weather4lox/$name") or die $!;
}

sub fixture {
    my ($path, $contents) = @_;
    open(my $fh, '>:raw', "$dir/$path") or die "$path: $!";
    print {$fh} $contents;
    close($fh) or die "$path: $!";
}

fixture('sdk/LoxBerry/System.pm', <<'PERL2');
package LoxBerry::System;
BEGIN { *CORE::GLOBAL::time = sub { $ENV{BS_TEST_NOW} } }
use Config::Simple;
use JSON;
use Exporter 'import';
our @EXPORT = qw($lbhomedir $lbpconfigdir $lbplogdir $lbpbindir $lbpplugindir);
our $lbhomedir = our $lbpconfigdir = our $lbplogdir = $ENV{BS_TEST_HOME};
our $lbpbindir = "$lbhomedir/bin";
our $lbpplugindir = 'weather4lox';
sub pluginversion { 'test' }
sub readlanguage { () }
1;
PERL2
fixture('sdk/LoxBerry/Log.pm', <<'PERL2');
package LoxBerry::Log;
use Exporter 'import';
our @EXPORT = qw(LOGOK LOGINF LOGDEB LOGWARN LOGERR LOGCRIT);
sub LOGOK {} sub LOGINF {} sub LOGDEB {} sub LOGWARN { print STDERR "WARN @_\n" }
sub LOGERR { print STDERR "ERR @_\n" } sub LOGCRIT { print STDERR "CRIT @_\n" }
1;
PERL2
fixture('sdk/Astro/MoonPhase.pm', "package Astro::MoonPhase;\nsub phase { return (0.5, 1, 14.8) }\n1;\n");
fixture('sdk/LWP/UserAgent.pm', <<'PERL2');
package LWP::UserAgent;
sub new { bless {}, shift }
sub get {
    my ($name) = $_[1] =~ m{brightsky\.dev/(\w+)\?} or die "URL $_[1]";
    open(my $fh, '<:raw', "$ENV{BS_TEST_HOME}/$name") or return bless { status => '404 Not Found', content => '{}' }, 'LWP::TestResponse';
    return bless { status => '200 OK', content => do { local $/; <$fh> } }, 'LWP::TestResponse';
}
package LWP::TestResponse;
sub content { $_[0]{content} }
sub status_line { $_[0]{status} }
1;
PERL2
fixture('bin/weather4lox_log.pl', 'sub startWeatherLog { 1 } 1;');
fixture('weather4lox.cfg', "[SERVER]\nCOORDLAT=52.52\nCOORDLONG=13.41\nLANG=de\nCRON=60\nMASKKEYS=1\n");

my $tz = 'Europe/Berlin';
local @ENV{qw(BS_TEST_HOME TZ)} = ($dir, $tz);
tzset();

# 2026-07-14 10:20 local time
my $midnight = mktime(0, 0, 0, 14, 6, 126, 0, 0, -1);
my $now = $midnight + 10 * 3600 + 1200;
sub iso { return strftime('%Y-%m-%dT%H:%M:%S+00:00', gmtime($_[0])) }

# Record $h hours after midnight. Like the real API: measured hours have the humidity, forecast hours only the dew point.
my %change;
sub record {
    my ($h) = @_;
    return {
        timestamp => iso($midnight + $h * 3600), source_id => 1, temperature => 20, dew_point => 10,
        relative_humidity => $h <= 10 ? 53 : undef, precipitation => 0, precipitation_probability => 5,
        condition => 'dry', icon => 'cloudy', cloud_cover => 60, visibility => 20000, pressure_msl => 1013.2,
        wind_speed => 10, wind_direction => 270, wind_gust_speed => 20, solar => 0.1, sunshine => 30,
        %{ $change{$h} // {} },
    };
}

my %sources = (sources => [ { id => 1, station_name => 'Test', height => 50, distance => 1000 } ]);
sub run {
    my ($current) = @_;
    unlink(map { "$dir/$_" } qw(current.json dailyforecast.json hourlyforecast.json current_weather));
    fixture('weather', encode_json({ weather => [ map { record($_) } 0 .. 72 ], %sources }));
    fixture('current_weather', encode_json({ weather => $current, %sources })) if $current;
    local $ENV{BS_TEST_NOW} = $now;
    my $out = qx("$^X" -I"$dir/sdk" "$root/bin/grabber_brightsky.pl" --current --daily --hourly 2>&1);
    is($? >> 8, 0, 'grabber succeeds') or diag($out);
    return ($out, map {
        my $file = "$dir/$_.json";
        -e $file ? decode_json(do { open(my $fh, '<:raw', $file) or die $!; local $/; <$fh> })->{$_} : undef;
    } qw(current dailyforecast hourlyforecast));
}

%change = (
    0  => { precipitation => 0.7, condition => 'rain' },     # 23:00-24:00 of the previous day
    3  => { precipitation => 0.4, condition => 'rain' },
    12 => { precipitation => 1.2, condition => 'rain', precipitation_probability => 80, wind_gust_speed => 55, solar => 0.3 },
    13 => { precipitation => 0, condition => 'rain' },
    14 => { precipitation => 0, condition => 'dry', cloud_cover => 5 },
    15 => { precipitation => 0, condition => 'dry', cloud_cover => 5 },
    16 => { precipitation => 3, condition => 'sleet' },
    17 => { precipitation => 9, condition => 'thunderstorm' },
    18 => { precipitation => 1, condition => 'hail' },
    19 => { precipitation => 0, condition => 'thunderstorm' },
    22 => { cloud_cover => 5 },
    (map { $_ => { precipitation => 0, condition => 'rain' } } 24 .. 48),
    54 => { precipitation => 8, condition => 'snow' },        # 05:00-06:00 on day 2, before the hours of the symbol
    72 => { precipitation => 2, condition => 'rain' },        # 23:00-24:00 on day 2
);

subtest 'with current weather' => sub {
    my ($out, $cur, $days, $hours) = run({
        timestamp => iso($midnight + 10 * 3600), source_id => 1, temperature => 5, dew_point => 1, relative_humidity => 76,
        condition => 'dry', icon => 'clear-day', cloud_cover => 5, visibility => 37147, pressure_msl => 1007.2,
        precipitation_10 => 0, precipitation_30 => 0, precipitation_60 => 0, solar_10 => 0.05, solar_30 => 0.1, solar_60 => 0.12,
        wind_speed_10 => 30, wind_direction_10 => 290, wind_gust_speed_10 => 44,
    });
    unlike($out, qr/WARN|ERR|CRIT|line \d+/, 'no warnings');

    is($cur->{temperature}{feelsLike}, 0.1, 'current: feels-like temperature is the wind chill');
    is($cur->{temperature}{windChill}, undef, 'current: wind chill is not delivered');
    is($cur->{humidity}, 76, 'current: humidity');
    is($cur->{solarRadiation}, 300, 'current: solar radiation of the last 10 minutes in W/m2');
    is($cur->{precipitation}{rainToday}, 0.4, 'current: rain of today');
    is($cur->{precipitation}{rainBeforeMidnight}, 0.7, 'current: rain of the hour before midnight');
    is($cur->{precipitation}{type}, 'none', 'current: precipitation type');
    is($cur->{weatherCode}{description}, 'Sonnig', 'current: description in the selected language');
    like($cur->{sunrise}, qr/^0(?:4:5|5:0)\d$/, 'current: sunrise');
    is($cur->{isNight}, undef, 'current: day');

    my %hour = map { ($_->{time}{epoch} - $midnight) / 3600 => $_ } @$hours;
    is($hours->[0]{time}{epoch}, $midnight + 11 * 3600, 'hourly: starts with the next full hour');
    is($hour{11}{precipitation}{rainHigh}, 1.2, 'hourly: 11:00 has the rain of 11:00-12:00');
    is($hour{11}{precipitation}{probability}, 80, 'hourly: and its probability');
    is($hour{11}{precipitation}{type}, 'rain', 'hourly: and its type');
    is($hour{11}{wind}{gust}, 55, 'hourly: and its gusts');
    is($hour{11}{solarRadiation}, 300, 'hourly: and its solar radiation');
    is($hour{11}{weatherCode}{weather4lox}, 'cloudy_rain_1', 'hourly: and its symbol');
    is($hour{11}{weatherCode}{description}, "Bew\x{f6}lkt, leichter Regen", 'hourly: and its description');
    is($hour{12}{precipitation}{rainHigh}, 0, 'hourly: no rain from 12:00 on');
    is($hour{12}{weatherCode}{weather4lox}, 'cloudy', 'hourly: "rain" with 0.0 mm shows the sky');
    is($hour{12}{weatherCode}{loxone}, 4, 'hourly: also for Loxone');
    is($hour{12}{precipitation}{type}, 'none', 'hourly: "rain" with 0.0 mm is no rain');
    is($hour{14}{weatherCode}{weather4lox}, 'clear', 'hourly: clear');
    is($hour{14}{weatherCode}{description}, 'Sonnig', 'hourly: clear at day');
    is($hour{22}{weatherCode}{description}, 'Wolkenlos', 'hourly: clear at night');
    is($hour{22}{isNight}, 1, 'hourly: night');
    is_deeply([ @{ $hour{15}{weatherCode} }{qw(weather4lox loxone)}, $hour{15}{precipitation}{type} ],
        [ 'cloudy_sleet_2', 26, 'mixed' ], 'hourly: moderate sleet');
    is_deeply([ @{ $hour{16}{weatherCode} }{qw(weather4lox loxone)} ], [ 'overcast_thunderstorm_3', 19 ], 'hourly: heavy thunderstorm');
    is_deeply([ @{ $hour{17}{weatherCode} }{qw(weather4lox loxone)} ], [ 'overcast_hail_1', 17 ], 'hourly: hail');
    is($hour{18}{weatherCode}{weather4lox}, 'overcast_thunderstorm_1', 'hourly: thunderstorm without rain stays');
    is($hour{20}{humidity}, 52.6, 'hourly: humidity from temperature and dew point');
    is(scalar(grep { !defined $_->{humidity} || !defined $_->{precipitation}{rainHigh} } @$hours), 0, 'hourly: every hour is complete');

    my $langData = decode_json(do { open(my $fh, '<:raw', "$root/webfrontend/html/lang-de.json") or die $!; local $/; <$fh> });
    is_deeply([ grep { !exists $langData->{weather_descriptions}{$_} } map { $_->{weatherCode}{weather4lox} } @$hours, @$days ], [],
        'all symbols are known');

    is(scalar @$days, 3, 'daily: the incomplete last day is skipped');
    is($days->[1]{humidity}{avg}, 52.6, 'daily: humidity');
    is($days->[1]{weatherCode}{weather4lox}, 'cloudy', 'daily: a day with 0.0 mm is not rainy');
    is($days->[1]{precipitation}{type}, 'none', 'daily: and has no precipitation type');
    is($days->[0]{wind}{max}{gust}, 55, 'daily: maximum gust');
    is($days->[2]{precipitation}{rainHigh}, 10, 'daily: the hour before midnight belongs to the day');
    is($days->[2]{weatherCode}{weather4lox}, 'cloudy', 'daily: precipitation at night does not change the symbol');
};

subtest 'no current weather outside Germany' => sub {
    $change{10} = { precipitation => 0.6, condition => 'rain', temperature => 21.5, solar => 0.2, wind_speed => 12 };
    my ($out, $cur, $days, $hours) = run(undef);
    unlike($out, qr/ERR|CRIT|line \d+/, 'no error');
    is($cur->{time}{epoch}, $midnight + 10 * 3600, 'values of the last full hour');
    is($cur->{temperature}{air}, 21.5, 'temperature');
    is($cur->{wind}{speed}, 12, 'wind');
    is($cur->{precipitation}{rain1hr}, 0.6, 'rain of the last hour');
    is($cur->{precipitation}{type}, 'rain', 'precipitation type');
    is($cur->{solarRadiation}, 200, 'solar radiation');
    is($cur->{weatherCode}{weather4lox}, 'overcast_rain_1', 'symbol');
    ok(@$days && @$hours, 'forecasts are written as well');
};

subtest 'shortly after midnight' => sub {
    $now = $midnight + 300;
    my ($out, $cur) = run({ timestamp => iso($midnight - 1800), source_id => 1, temperature => 5, condition => 'dry', icon => 'clear-night' });
    is($cur->{precipitation}{rainToday}, 0, 'rain of today');
    is($cur->{precipitation}{rainBeforeMidnight}, undef, 'the hour before midnight is not complete yet');
    $now = $midnight + 2100;
    ($out, $cur) = run({ timestamp => iso($midnight), source_id => 1, temperature => 5, condition => 'dry', icon => 'clear-night' });
    is($cur->{precipitation}{rainToday}, 0, 'rain of today without the hour before midnight');
    is($cur->{precipitation}{rainBeforeMidnight}, 0.7, 'the hour before midnight');
};

done_testing();
