#!/usr/bin/perl

# 0 is a value: grabber_wttrin.pl must not treat 0 % chance of rain or a dew point of 0 °C as missing in the daily
# forecast. The feels-like temperature is not the wind chill. Runs the grabber with stubbed LoxBerry modules and API answer. No network access.

use strict;
use warnings;
use Test::More;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP qw(encode_json decode_json);

my $root = "$FindBin::Bin/..";
my $dir = tempdir(CLEANUP => 1);
make_path(map { "$dir/$_" } qw(sdk/LoxBerry sdk/LWP sdk/Astro sdk/Math/Function/Interpolator bin));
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
fixture('sdk/Math/Function/Interpolator.pm', "package Math::Function::Interpolator;\n1;\n");
fixture('sdk/Math/Function/Interpolator/Linear.pm', "package Math::Function::Interpolator::Linear;\n1;\n");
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

sub daily {
    my (@hours) = @_;
    my @hourly = map { +{ weatherCode => '113', weatherDesc => [{ value => 'Clear' }], %$_ } } @hours;
    fixture('answer.json', encode_json({
        current_condition => [{ localObsDateTime => '2026-12-23 01:00 PM' }],
        nearest_area => [{ latitude => '46.6', longitude => '13.8', areaName => [{ value => 'Villach' }], country => [{ value => 'Austria' }] }],
        weather => [{ date => '2026-12-23', maxtempC => '4', mintempC => '-4', uvIndex => '0', hourly => \@hourly,
            astronomy => [{ sunrise => '07:45 AM', sunset => '04:20 PM', moonrise => '01:00 PM', moonset => '05:00 AM' }] }],
    }));
    unlink("$dir/dailyforecast.json");
    local $ENV{WTTR_TEST_HOME} = $dir;
    is(system($^X, "-I$dir/sdk", "$root/bin/grabber_wttrin.pl", '--daily'), 0, 'grabber runs');
    open(my $fh, '<:raw', "$dir/dailyforecast.json") or die $!;
    return decode_json(do { local $/; <$fh> })->{dailyforecast}[0];
}

my %calm = (chanceofrain => '0', WindGustKmph => '0', windspeedKmph => '0', winddirDegree => '0', humidity => '80', pressure => '1020',
    DewPointC => '0', visibility => '0');
my $day = daily(map { { %calm } } 1 .. 8);
is($day->{precipitation}{probability}, 0, 'dry day: chance of rain is 0 %, not missing');
is($day->{dewpoint}, 0, 'dew point 0 degrees');
is($day->{wind}{avg}{speed}, 0, 'no wind');
is($day->{wind}{max}{speed}, 0, 'no gusts');
is($day->{visibility}, 0, 'fog: visibility 0 km');

$day = daily((map { { %calm, DewPointC => '-4', windspeedKmph => '8' } } 1 .. 4), (map { { %calm } } 1 .. 4));
is($day->{dewpoint}, -2, 'hours with 0 degrees count for the average dew point');
is($day->{wind}{avg}{speed}, 4, 'calm hours count for the average wind speed');

$day = daily(map { {} } 1 .. 8);
is($day->{precipitation}{probability}, undef, 'chance of rain is missing if it is not delivered');
is($day->{humidity}{max}, undef, 'so is the humidity');

fixture('answer.json', encode_json({
    current_condition => [{ localObsDateTime => '2026-07-23 01:00 PM', temp_C => '28', FeelsLikeC => '30', humidity => '60',
        windspeedKmph => '10', weatherCode => '113', weatherDesc => [{ value => 'Sunny' }] }],
    nearest_area => [{ latitude => '46.6', longitude => '13.8', areaName => [{ value => 'Villach' }], country => [{ value => 'Austria' }] }],
    weather => [{ date => '2026-07-23', hourly => [], astronomy => [{ sunrise => '05:30 AM', sunset => '08:50 PM' }] }],
}));
{
    local $ENV{WTTR_TEST_HOME} = $dir;
    is(system($^X, "-I$dir/sdk", "$root/bin/grabber_wttrin.pl", '--current'), 0, 'grabber runs');
    open(my $fh, '<:raw', "$dir/current.json") or die $!;
    is_deeply(decode_json(do { local $/; <$fh> })->{current}{temperature},
        { air => 28, feelsLike => 30, windChill => undef, heatIndex => undef }, 'no wind chill of 30 degrees in summer');
}

done_testing();
