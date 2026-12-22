#!/usr/bin/perl
# Runs grabber_openweather.pl --hourly with stubbed LoxBerry modules and stubbed
# API answers. After the 48 hours of the OneCall API the grabber continues with
# the 5 day / 3 hour forecast, whose JSON is structured differently
# (https://openweathermap.org/forecast5). No network access.
use strict;
use warnings;
use utf8;
use Test::More;
use Config::Simple;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP qw(encode_json decode_json);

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
our @EXPORT = qw($lbpconfigdir $lbplogdir $lbpbindir);
our $lbpconfigdir = our $lbplogdir = $ENV{OW_TEST_HOME};
our $lbpbindir = "$ENV{OW_TEST_HOME}/bin";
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
fixture('sdk/LWP/UserAgent.pm', <<'PERL');
package LWP::UserAgent;
sub new { bless {}, shift }
sub get {
    my ($self, $url) = @_;
    my $file = $url =~ m{/onecall\?} ? 'onecall.json' : $url =~ m{/forecast\?} ? 'forecast.json' : die "unexpected URL $url";
    open my $fh, '<:raw', "$ENV{OW_TEST_HOME}/$file" or die $!;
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
[OPENWEATHER]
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

# All values change steadily, so that every interpolated hour is known exactly
my $t0 = int(1_798_000_000 / 10800) * 10800;
my @weather = (weather => [{ id => 500, main => 'Rain', description => 'leichter Regen' }]);
sub temp { 10 + $_[0] / 10 }

my @hourly = map { {
    dt => $t0 + $_ * 3600, temp => temp($_), feels_like => temp($_) - 2, pressure => 1000, humidity => 40,
    dew_point => 5, uvi => 1.5, clouds => 20, visibility => 10000, wind_speed => 5, wind_gust => 10,
    wind_deg => 350, pop => 0.37, rain => { '1h' => 0.8 }, snow => { '1h' => 4 }, @weather,
} } 0 .. 47;
my @list = map { {
    dt => $t0 + $_ * 3600,
    main => { temp => temp($_), feels_like => temp($_) - 2, pressure => 1020, humidity => 70 },
    clouds => { all => 80 }, wind => { speed => 10, deg => 10, gust => 20 }, visibility => 5000,
    pop => 0.64, rain => { '3h' => 1.5 }, snow => { '3h' => 6 }, @weather,
} } map { 3 * $_ } 1 .. 40;
# A dry interval: the API leaves out rain and snow
delete @{ $list[19] }{qw(rain snow)};

fixture('onecall.json', encode_json({
    lat => 46.6, lon => 13.8, timezone => 'UTC', hourly => \@hourly,
    current => { dt => $t0, sunrise => $t0, sunset => $t0 + 8 * 3600, temp => 10, @weather },
    daily => [map { { dt => $t0 + $_ * 86400, sunrise => $t0 + $_ * 86400, sunset => $t0 + $_ * 86400 + 28800 } } 0 .. 7],
}));
fixture('forecast.json', encode_json({ cnt => scalar @list, list => \@list }));

{
    local $ENV{OW_TEST_HOME} = $dir;
    is(system($^X, "-I$dir/sdk", "$root/bin/grabber_openweather.pl", '--hourly'), 0, 'grabber runs');
}
open my $fh, '<:raw', "$dir/hourlyforecast.json" or die "hourlyforecast.json: $!";
my $hfc = decode_json(do { local $/; <$fh> })->{hourlyforecast};
my %at = map { (($_->{time}{epoch} - $t0) / 3600) => $_ } @$hfc;

is_deeply([map { ($_->{time}{epoch} - $t0) / 3600 } @$hfc], [1 .. 120], 'one entry for every hour, 120 hours');
is_deeply([map { $_->{hour} } @$hfc], [1 .. 120], 'hours are numbered consecutively');

# 1. OneCall hours
is($at{10}{precipitation}{probability}, 37, 'probability is not rounded to steps of 10 %');
is($at{10}{precipitation}{rainHigh}, 0.8, 'rain of the OneCall API');
is($at{10}{precipitation}{snowHigh}, 0.4, 'snow of the OneCall API in cm');

# 2. hours from the 3-hourly forecast
is_deeply([map { $at{$_}{temperature}{air} } 49 .. 120], [map { sprintf('%.1f', temp($_)) + 0 } 49 .. 120],
    'air temperature follows the forecast');
is_deeply([map { $at{$_}{temperature}{feelsLike} } 49 .. 120], [map { sprintf('%.1f', temp($_) - 2) + 0 } 49 .. 120],
    'feels-like temperature follows the forecast');
my $h = $at{100};
is($h->{wind}{speed}, 36, 'wind speed in km/h');
is($h->{wind}{gust}, 72, 'wind gust in km/h');
is($h->{wind}{direction}, 10, 'wind direction');
is($h->{humidity}, 70, 'humidity');
is($h->{pressure}, 1020, 'pressure');
is($h->{cloudCover}, 80, 'cloud cover');
is($h->{visibility}, 5, 'visibility');
is($h->{precipitation}{probability}, 64, 'probability');
is($h->{precipitation}{rainHigh}, 0.5, 'rain: a third of the sum of 3 hours');
is($h->{precipitation}{snowHigh}, 0.2, 'snow: a third of the sum of 3 hours in cm');
is($at{59}{precipitation}{rainHigh}, undef, 'no rain in a dry interval');
is($at{59}{precipitation}{snowHigh}, undef, 'no snow in a dry interval');
is($h->{uvIndex}, undef, 'no UV index instead of the frozen last one');
# 20.0 °C and 70 % relative humidity
is($h->{temperature}{air}, 20, 'temperature for the dew point');
cmp_ok(abs(($h->{dewpoint} // 99) - 14.4), '<=', 0.1, 'dew point calculated from temperature and humidity');

# The step from the last OneCall hour (47) is one hour, all others are three
is($at{48}{humidity}, 70, 'first entry after the OneCall hours');
# 350 -> 10 degrees runs over north
is($at{47}{wind}{direction}, 350, 'last OneCall wind direction');

done_testing;
