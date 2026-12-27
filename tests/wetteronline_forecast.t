#!/usr/bin/perl

# WetterOnline delivers about 32 hourly values, the hours after that are calculated from the parts of the day (05, 11, 17 and
# 23 o'clock). Weather symbol and wind direction are not interpolated, they change with the first hour of the next part.
# Also checks the language of the descriptions.
# Runs grabber_wetteronline.pl with stubbed LoxBerry modules and API answers. No network access.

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
symlink("$root/bin/grabber_utils.pl", "$dir/bin/grabber_utils.pl") or die $!;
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

fixture('sdk/LoxBerry/System.pm', <<'PERL');
package LoxBerry::System;
use Config::Simple;
use JSON;
use Exporter 'import';
our @EXPORT = qw($lbhomedir $lbpconfigdir $lbplogdir $lbpbindir $lbpplugindir);
our $lbhomedir = our $lbpconfigdir = our $lbplogdir = $ENV{WO_TEST_HOME};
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
sub LOGOK {} sub LOGINF {} sub LOGDEB {} sub LOGWARN { print STDERR "WARN @_\n" }
sub LOGERR { print STDERR "ERR @_\n" } sub LOGCRIT { print STDERR "CRIT @_\n" }
1;
PERL
fixture('sdk/Astro/MoonPhase.pm', "package Astro::MoonPhase;\nsub phase { return (0.5, 1, 14.8) }\n1;\n");
fixture('sdk/LWP/UserAgent.pm', <<'PERL');
package LWP::UserAgent;
sub new { bless {}, shift }
sub get {
    my $name = $_[1] =~ /(nowcast|forecast|hourcast)/ ? $1 : 'geo';
    print STDOUT "API language $1\n" if $_[1] =~ /[?&]language=([^&]*)/;
    open(my $fh, '<:raw', "$ENV{WO_TEST_HOME}/$name") or die "$name: $!";
    return bless { content => do { local $/; <$fh> } }, 'LWP::TestResponse';
}
package LWP::TestResponse;
sub content { $_[0]{content} }
sub status_line { '200 OK' }
1;
PERL
fixture('bin/weather4lox_log.pl', 'sub startWeatherLog { 1 } 1;');
sub language { fixture('weather4lox.cfg', "[WETTERONLINE]\nSTATIONID=villach\n[SERVER]\nLANG=$_[0]\nCRON=60\nMASKKEYS=1\n") }
language('en');
fixture('geo', 'WO.geo = {"gid":"1","lat":"46.6","lon":"13.8","alt":"500","locationname":"Test"};');

my $tz = 'Europe/Vienna';
local @ENV{qw(WO_TEST_HOME TZ)} = ($dir, $tz);
tzset();

sub epoch {
    my ($date, $day, $hour) = @_;
    my ($y, $m, $d) = split(/-/, $date);
    return mktime(0, 0, $hour, $d + $day, $m - 1, $y - 1900, 0, 0, -1);
}

sub iso { return strftime('%Y-%m-%dT%H:%M:%S+00:00', gmtime($_[0])) }

sub values_at {
    my ($epoch, $symbol, $direction, $temperature) = @_;
    return (
        date => iso($epoch), symbol => $symbol, humidity => '0.8',
        temperature => { air => $temperature, apparent => $temperature },
        wind => { direction => $direction, speed => { kilometer_per_hour => { value => 10, max_gust => 20 } } },
        air_pressure => { hpa => 1015 }, dew_point => { celsius => 1 },
        precipitation => { probability => '0.1' },
    );
}

# symbol => what the grabber makes of it
my %icon = (so____ => 'clear', wb____ => 'partly_cloudy', bw____ => 'cloudy', bd____ => 'overcast', bdr2__ => 'overcast_rain_2');
my %cover = (so____ => 0, wb____ => 33, bw____ => 66, bd____ => 100, bdr2__ => 100);
my @symbols = sort keys %icon;    # 5 symbols for 4 parts, so that the same hour differs from day to day

for my $case (
    ['2026-01-14', 8, 'winter'],
    ['2026-07-14', 8, 'summer'],
    ['2026-03-27', 8, 'summer time starts'],
    ['2026-10-23', 8, 'summer time ends'],
    ['2026-01-14', 4, 'only 4 days'],
) {
    my ($date, $days, $name) = @$case;
    my $first = epoch($date, 0, 7);
    my (@daily, @parts);
    for my $day (0 .. $days - 1) {
        my @dayparts;
        for my $hour (5, 11, 17, 23) {
            my $number = @parts;
            my $part = {
                epoch => epoch($date, $day, $hour), symbol => $symbols[$number % 5], direction => ($number * 50) % 360,
            };
            push(@parts, $part);
            # the temperature rises by 0.1 degrees per hour
            push(@dayparts, { values_at(@$part{qw(epoch symbol direction)}, ($part->{epoch} - $first) / 36000) });
        }
        push(@daily, {
            date => iso(epoch($date, $day, 0)), symbol => 'so____', dayparts => \@dayparts,
            sun => { rise => iso(epoch($date, $day, 7)), set => iso(epoch($date, $day, 18)) },
        });
    }
    fixture('forecast', encode_json(\@daily));
    fixture('hourcast', encode_json({ hours => [map { +{ values_at($first + $_ * 3600, 'nb____', 1, $_ / 10) } } 0 .. 31] }));
    fixture('nowcast', encode_json({ current => { date => iso($first), symbol => 'mo____', weather_condition_image => 'clear_night' } }));

    unlink("$dir/hourlyforecast.json");
    is(system($^X, "-I$dir/sdk", "-I$root/bin/lib", "$root/bin/grabber_wetteronline.pl", '--hourly'), 0, "$name: grabber runs");
    open(my $fh, '<:raw', "$dir/hourlyforecast.json") or die "hourlyforecast: $!";
    my $hourly = decode_json(do { local $/; <$fh> })->{hourlyforecast};

    my $last = $days == 8 ? $first + 119 * 3600 : $parts[-1]{epoch};
    is_deeply([map { $_->{time}{epoch} } @$hourly], [map { $first + $_ * 3600 } 0 .. ($last - $first) / 3600],
        "$name: one entry per hour, up to the last part of a day or 120 hours");
    is(scalar(grep { $_->{weatherCode}{weather4lox} eq 'fog' } @$hourly), 32, "$name: the hourly values of WetterOnline are kept");

    my (@got, @expected);
    for my $entry (@$hourly[32 .. $#$hourly]) {
        my ($part) = grep { $_->{epoch} <= $entry->{time}{epoch} } reverse @parts;
        push(@got, join(' ', $entry->{time}{datetime}, $entry->{weatherCode}{weather4lox}, $entry->{cloudCover}, $entry->{wind}{direction}));
        push(@expected, join(' ', $entry->{time}{datetime}, $icon{$part->{symbol}}, $cover{$part->{symbol}}, $part->{direction}));
    }
    is_deeply(\@got, \@expected, "$name: symbol, clouds and wind direction change with the first hour of a part");
    is_deeply([map { $_->{temperature}{air} } @$hourly], [map { sprintf('%.1f', $_ / 10) + 0 } 0 .. $#$hourly],
        "$name: the temperature is interpolated");
}

# The descriptions are German texts of the grabber or come from lang-<language>.json (English if there is no such file).
# Uses the answers of the last case.
sub descriptions {
    my ($language) = @_;
    language($language);
    unlink(map { "$dir/$_.json" } qw(current dailyforecast hourlyforecast));
    my $output = join('', map { `$^X -I$dir/sdk -I$root/bin/lib $root/bin/grabber_wetteronline.pl --$_` } qw(current daily hourly));
    my @data = map {
        open(my $fh, '<:raw', "$dir/$_.json") or die "$_: $!";
        decode_json(do { local $/; <$fh> })->{$_};
    } qw(current dailyforecast hourlyforecast);
    my %hourly;
    # clear entries: with the information whether it is night
    for my $entry (@{$data[2]}) {
        my $code = $entry->{weatherCode}{weather4lox};
        $code .= $entry->{isNight} ? '_night' : '_day' if $code eq 'clear';
        $hourly{$code}{ $entry->{weatherCode}{description} } = 1;
    }
    my ($locale) = $output =~ /API language (\S+)/;
    return ($locale, $data[0]{weatherCode}{description}, $data[1][0]{weatherCode}{description},
        { map { $_ => join('|', sort keys %{$hourly{$_}}) } keys %hourly });
}

my @codes = qw(clear_day clear_night partly_cloudy cloudy overcast overcast_rain_2 fog);
for my $case (['en', 'en-US', 'en'], ['cs', 'cs-CZ', 'cs'], ['pl', 'pl-PL', 'pl'], ['da', 'da-DK', 'en'], ['', 'en-US', 'en']) {
    my ($language, $locale, $file) = @$case;
    open(my $fh, '<:raw', "$root/webfrontend/html/lang-$file.json") or die $!;
    my $texts = decode_json(do { local $/; <$fh> })->{weather_descriptions};
    my ($api, $current, $daily, $hourly) = descriptions($language);
    $language = "LANG=$language";
    is($api, $locale, "$language: the API gets a locale");
    is($current, $texts->{clear_night}, "$language: current description");
    is($daily, $texts->{clear_day}, "$language: daily description");
    is_deeply($hourly, { map { $_ => $texts->{$_} } @codes }, "$language: hourly descriptions, delivered and calculated");
}

my ($api, $current, $daily, $hourly) = descriptions('de');
is($api, 'de-DE', 'LANG=de: the API gets a locale');
is($current, 'Klar', 'LANG=de: current description');
is($daily, 'Sonnig', 'LANG=de: daily description');
delete(@$hourly{qw(clear_day clear_night)});    # taken from the symbol of the part, not from sunrise and sunset
is_deeply($hourly, {
    partly_cloudy => "Teilweise bew\x{f6}lkt", cloudy => "Bew\x{f6}lkt", overcast => 'Bedeckt',
    overcast_rain_2 => 'Bedeckt mit Regen', fog => 'Nebelig',
}, 'LANG=de: hourly descriptions, delivered and calculated');

done_testing();
