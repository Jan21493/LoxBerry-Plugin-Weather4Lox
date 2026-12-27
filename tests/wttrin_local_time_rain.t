#!/usr/bin/perl

# wttr.in delivers local times without a UTC offset, and precipMM is the amount per hour although there is only one entry
# for 3 hours. Checks the times of the current, hourly and daily data and the daily amount of rain in several time zones.
# Runs grabber_wttrin.pl with stubbed LoxBerry modules, API answer and clock. No network access.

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
make_path(map { "$dir/$_" } qw(sdk/LoxBerry sdk/LWP sdk/Astro bin));
symlink("$root/bin/grabber_utils.pl", "$dir/bin/grabber_utils.pl") or die $!;

sub fixture {
    my ($path, $contents) = @_;
    open(my $fh, '>:raw', "$dir/$path") or die "$path: $!";
    print {$fh} $contents;
    close($fh) or die "$path: $!";
}

fixture('sdk/LoxBerry/System.pm', <<'PERL');
package LoxBerry::System;
use Config::Simple;
use JSON;
use Exporter 'import';
our @EXPORT = qw($lbhomedir $lbpconfigdir $lbplogdir $lbpbindir $lbpplugindir);
our $lbhomedir = our $lbpconfigdir = our $lbplogdir = $ENV{WTTR_TEST_HOME};
our $lbpbindir = "$lbhomedir/bin";
our $lbpplugindir = 'weather4lox';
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
fixture('sdk/Astro/MoonPhase.pm', "package Astro::MoonPhase;\nsub phase { return (0.5, 1, 14.8) }\n1;\n");
fixture('sdk/FakeClock.pm', 'package FakeClock;
BEGIN { *CORE::GLOBAL::time = sub () { $ENV{WTTR_TEST_NOW} } }
1;');
fixture('sdk/LWP/UserAgent.pm', <<'PERL');
package LWP::UserAgent;
sub new { bless {}, shift }
sub get {
    open(my $fh, '<:raw', "$ENV{WTTR_TEST_HOME}/answer.json") or die $!;
    return bless { content => do { local $/; <$fh> } }, 'LWP::TestResponse';
}
package LWP::TestResponse;
sub content { $_[0]{content} }
sub status_line { '200 OK' }
1;
PERL
fixture('bin/weather4lox_log.pl', 'sub startWeatherLog { 1 } 1;');
fixture('weather4lox.cfg', "[WTTRIN]\nSTATIONID=Villach\n[SERVER]\nLANG=en\nCRON=60\nMASKKEYS=1\n");

# Local time in a time zone -> Unix epoch
sub epoch {
    my ($tz, $date, $hour, $minute) = @_;
    my ($y, $m, $d) = split(/-/, $date);
    local $ENV{TZ} = $tz;
    tzset();
    return mktime(0, $minute, $hour, $d, $m - 1, $y - 1900, 0, 0, -1);
}

sub run_grabber {
    my ($tz, $now, $dates, $condition) = @_;
    # the temperature is the local hour of the entry, it rains 0.5 mm per hour on the second day
    my @weather;
    for my $i (0 .. $#$dates) {
        push(@weather, {
            date => $dates->[$i], maxtempC => '21', mintempC => '0', uvIndex => '1',
            astronomy => [{ sunrise => '07:00 AM', sunset => '07:00 PM', moonrise => '01:00 PM', moonset => '05:00 AM' }],
            hourly => [map { +{
                time => $_ * 100, tempC => $_, FeelsLikeC => $_, precipMM => $i == 1 ? '0.5' : '0.0', chanceofrain => '50',
                humidity => '80', winddirDegree => '180', windspeedKmph => '10', WindGustKmph => '20', pressure => '1015',
                DewPointC => '1', cloudcover => '50', uvIndex => '1', HeatIndexC => $_, visibility => '10',
                weatherCode => '116', weatherDesc => [{ value => 'Partly cloudy' }],
            } } map { $_ * 3 } 0 .. 7],
        });
    }
    fixture('answer.json', encode_json({
        current_condition => [{ temp_C => '5', weatherCode => '116', weatherDesc => [{ value => 'Partly cloudy' }], %$condition }],
        nearest_area => [{ latitude => '1', longitude => '1', areaName => [{ value => 'Test' }], country => [{ value => 'Test' }] }],
        weather => \@weather,
    }));
    unlink(map { "$dir/$_.json" } qw(current dailyforecast hourlyforecast));
    local @ENV{qw(WTTR_TEST_HOME WTTR_TEST_NOW TZ)} = ($dir, $now, $tz);
    is(system($^X, "-I$dir/sdk", "-I$root/bin/lib", '-MFakeClock', "$root/bin/grabber_wttrin.pl", qw(--current --daily --hourly)), 0, "$tz: grabber runs");
    return map {
        open(my $fh, '<:raw', "$dir/$_.json") or die "$_: $!";
        decode_json(do { local $/; <$fh> })->{$_};
    } qw(current dailyforecast hourlyforecast);
}

for my $case (
    ['Europe/Vienna',    'winter',                   [qw(2026-01-14 2026-01-15 2026-01-16)], '+01:00'],
    ['Europe/Vienna',    'summer',                   [qw(2026-07-14 2026-07-15 2026-07-16)], '+02:00'],
    ['Europe/Vienna',    'summer time starts',       [qw(2026-03-27 2026-03-28 2026-03-29)], '+01:00'],
    ['Europe/Vienna',    'summer time ends',         [qw(2026-10-23 2026-10-24 2026-10-25)], '+02:00'],
    ['America/New_York', 'west of Greenwich',        [qw(2026-01-14 2026-01-15 2026-01-16)], '-05:00'],
    ['Asia/Kolkata',     'offset with half an hour', [qw(2026-01-14 2026-01-15 2026-01-16)], '+05:30'],
    ['UTC',              'no offset',                [qw(2026-01-14 2026-01-15 2026-01-16)], '+00:00'],
) {
    my ($tz, $name, $dates, $offset) = @$case;
    $name = "$tz, $name";
    my $now = epoch($tz, $dates->[0], 6, 30);
    my ($cur, $daily, $hourly) = run_grabber($tz, $now, $dates, { observation_time => strftime('%I:%M %p', gmtime($now - 600)) });

    is($cur->{time}{epoch}, $now - 600, "$name: current data was observed 10 minutes ago");

    is_deeply([map { substr($_->{time}{datetime}, 0, 19) } @$daily], [map { "${_}T00:00:00" } @$dates], "$name: days start at midnight");
    is($daily->[0]{time}{epoch}, epoch($tz, $dates->[0], 0, 0), "$name: epoch of the first day");

    is($hourly->[0]{time}{datetime}, "$dates->[0]T07:00:00$offset", "$name: forecast starts with the next full hour");
    my @entries = grep { substr($_->{time}{datetime}, 11, 2) % 3 == 0 } @$hourly;
    is_deeply([map { $_->{temperature}{air} } @entries], [map { substr($_->{time}{datetime}, 11, 2) + 0 } @entries],
        "$name: every value belongs to its local time");
    is($hourly->[-1]{time}{epoch}, epoch($tz, $dates->[2], 21, 0), "$name: forecast ends with the last entry");

    is($daily->[1]{precipitation}{rainHigh}, 12, "$name: 0.5 mm per hour are 12 mm per day");
    is($daily->[0]{precipitation}{rainHigh}, undef, "$name: no rain on the first day");
    my @rain = map { $_->{precipitation}{rainHigh} } grep { $_->{time}{datetime} =~ /^$dates->[1]T(?:0|1|20|21)/ } @$hourly;
    is_deeply(\@rain, [(0.5) x 22], "$name: the hourly amount stays 0.5 mm");
}

# observation_time is UTC, but the date of the first day is the local one
for my $case (
    ['Europe/Vienna',    'winter, after midnight',      '2026-01-15', 0, 30],
    ['Europe/Vienna',    'summer, after midnight',      '2026-07-15', 1, 45],
    ['Europe/Vienna',    'before midnight',             '2026-07-15', 23, 45],
    ['America/New_York', 'evening',                     '2026-01-15', 20, 30],
    ['Pacific/Auckland', 'morning',                     '2026-01-15', 9, 0],
) {
    my ($tz, $name, $date, $hour, $minute) = @$case;
    my $now = epoch($tz, $date, $hour, $minute);
    my ($cur) = run_grabber($tz, $now, [$date], { observation_time => strftime('%I:%M %p', gmtime($now - 1200)) });
    is($cur->{time}{epoch}, $now - 1200, "$tz, $name: current data was observed 20 minutes ago");
}

my $now = epoch('Europe/Vienna', '2026-07-15', 13, 10);
my ($cur) = run_grabber('Europe/Vienna', $now, ['2026-07-15'], { localObsDateTime => '2026-07-15 01:00 PM' });
is($cur->{time}{datetime}, '2026-07-15T13:00:00+02:00', 'localObsDateTime is a local time');

done_testing();
