#!/usr/bin/perl
# Runs fetch.pl like the cron job, with the real air quality and Wunderground grabbers.
# The weather service is fetched more often than both of them and rewrites its files each
# time. LoxBerry modules, the weather service and API answers are stubbed, no network access.
use strict;
use warnings;
use Test::More;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP qw(encode_json decode_json);
use POSIX qw(strftime);

my $root = "$FindBin::Bin/..";
my $dir  = tempdir(CLEANUP => 1);
make_path("$dir/sdk/$_") for qw(LoxBerry LWP Astro);
make_path("$dir/bin");
symlink("$root/bin/$_", "$dir/bin/$_") or die $! for qw(grabber_utils.pl lib);

sub fixture {
    my ($path, $contents) = @_;
    open my $fh, '>:raw', "$dir/$path" or die "$path: $!";
    print {$fh} $contents;
    close $fh or die "$path: $!";
}

sub contents {
    open my $fh, '<:raw', "$dir/$_[0]" or return '';
    local $/;
    return <$fh>;
}

fixture('sdk/LoxBerry/System.pm', <<'PERL');
package LoxBerry::System;
use Config::Simple;
use JSON;
use Exporter 'import';
our @EXPORT = qw($lbhomedir $lbpconfigdir $lbplogdir $lbpbindir $lbphtmldir);
our $lbhomedir = our $lbpconfigdir = our $lbplogdir = our $lbphtmldir = $ENV{KEEP_TEST_HOME};
our $lbpbindir = "$ENV{KEEP_TEST_HOME}/bin";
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
fixture('sdk/Astro/MoonPhase.pm', "package Astro::MoonPhase;\nsub phase { (0.5, 1, 14.8, 384400, 0.5, 149600000, 0.5) }\n1;\n");
fixture('sdk/LWP/UserAgent.pm', <<'PERL');
package LWP::UserAgent;
sub new { bless {}, shift }
sub get {
    my ($self, $url) = @_;
    my ($api) = $url =~ m{^https://(air-quality-api|api\.weather)\.} or die "unexpected URL $url";
    open my $calls, '>>', "$ENV{KEEP_TEST_HOME}/calls" or die $!;
    print {$calls} "$api\n";
    open my $fh, '<:raw', "$ENV{KEEP_TEST_HOME}/$api.json" or die $!;
    local $/;
    return bless { content => <$fh> }, 'LWP::TestResponse';
}
package LWP::TestResponse;
sub content { $_[0]{content} }
sub status_line { '200 OK' }
1;
PERL
fixture('bin/weather4lox_log.pl', <<'PERL');
package TestLog; sub close {} sub open {}
package main; sub startWeatherLog { bless {}, 'TestLog' } 1;
PERL

# Every API answer has other values, so the test sees which one is used
my @now   = localtime;
my @times = map { strftime('%Y-%m-%dT%H:00', 0, 0, $_ % 24, $now[3] + int($_ / 24), $now[4], $now[5]) } 0 .. 119;
sub answers {
    my ($ozone, $temp) = @_;
    fixture('air-quality-api.json', encode_json({ hourly => {
        time => \@times, ozone => [($ozone) x 120], birch_pollen => [(40) x 120],
        uv_index => [(5) x 120], european_aqi => [(30) x 120],
    } }));
    fixture('api.weather.json', encode_json({ observations => [{ stationID => 'ITEST1', epoch => time(),
        neighborhood => 'Test Station', obsTimeLocal => '2026-01-01 12:00:00', humidity => 71, metric => { temp => $temp } }] }));
}

# The weather service writes new files without the values of the other grabbers
fixture('service.json', encode_json(\@times));
fixture('bin/grabber_service.pl', <<'PERL');
#!/usr/bin/perl
use strict; use warnings; use JSON::PP;
my $dir = $ENV{KEEP_TEST_HOME};
open my $in, '<', "$dir/service.json" or die $!;
my $times = decode_json(<$in>);
my %data = (
    '--current' => [current => { temperature => { air => 10 }, humidity => 50, uvIndex => 2 }],
    '--hourly'  => [hourlyforecast => [map { { time => { datetime => "$_:00" }, uvIndex => 2 } } @$times]],
    '--daily'   => [dailyforecast => [map { { time => { datetime => "$times->[$_ * 24]:00" } } } 0 .. 4]],
);
for my $arg (grep { $data{$_} } @ARGV) {
    my ($key, $value) = @{ $data{$arg} };
    open my $out, '>', "$dir/$key.json" or die $!;
    print {$out} encode_json({ refresh => 15, generatedAt => 'service', $key => $value,
        service => { role => 'primary', generatedAt => 'service' } });
}
PERL
fixture('bin/datatoloxone.pl', "#!/bin/sh\nexit 0\n");
for my $script (qw(fetch.pl grabber_openmeteo_airquality.pl grabber_wu_pws.pl)) {
    symlink("$root/bin/$script", "$dir/bin/$script") or die $!;
}
chmod 0755, "$dir/bin/grabber_service.pl", "$dir/bin/datatoloxone.pl" or die $!;

local $ENV{KEEP_TEST_HOME} = $dir;
local $ENV{PERL5LIB} = "$dir/sdk";

my %config = (WEATHERSERVICE => 'service', CRON => 15, CRON_AIRQUALITY => 60, CRON_LOCAL => 60,
    OPENMETEOAIRQUALITYGRABBER => 1, WUGRABBER => 1, COORDLAT => 46.6, COORDLONG => 13.8);
sub configure {
    my ($station, %changes) = @_;
    my %server = (%config, %changes);
    fixture('weather4lox.cfg', join '', "[SERVER]\n", (map { "$_=$server{$_}\n" } sort keys %server),
        "[WUNDERGROUND]\nSTATIONID=$station\nAPIKEY=testkey\n");
}

# Returns the three files and the API calls of this run
sub fetch {
    my ($name, @options) = @_;
    unlink "$dir/calls";
    is(system($^X, "$dir/bin/fetch.pl", '--cronjob', @options), 0, "$name: fetch.pl runs");
    my %files = map { $_ => decode_json(contents("$_.json")) } qw(current hourlyforecast dailyforecast);
    return (\%files, join ' ', sort split /\n/, contents('calls'));
}

# Let the kept answers look older
sub age {
    my ($minutes) = @_;
    for my $name (qw(airquality_response wunderground_response)) {
        my $kept = eval { decode_json(contents("$name.json")) } or next;
        $kept->{fetchedAt} = time() - $minutes * 60;
        fixture("$name.json", encode_json($kept));
    }
}

sub check_kept {
    my ($name, $files, $ozone, $temp) = @_;
    my $cur = $files->{current}{current};
    is($cur->{airQuality}{ozone}, $ozone, "$name: air quality, current");
    is($cur->{pollen}{birch}, defined $ozone ? 4 : undef, "$name: pollen, current");
    is($cur->{uvIndex}, defined $ozone ? 5 : 2, "$name: UV index, current");
    is($files->{hourlyforecast}{hourlyforecast}[30]{airQuality}{ozone}, $ozone, "$name: air quality, hourly");
    is($files->{dailyforecast}{dailyforecast}[1]{airQuality}{max}{ozone}, $ozone, "$name: air quality, daily");
    is($cur->{temperature}{air}, $temp // 10, "$name: temperature");
    is($cur->{humidity}, defined $temp ? 71 : 50, "$name: humidity");
    is($files->{current}{wunderground}{stationName}, defined $temp ? 'Test Station' : undef, "$name: station name");
}

my $both = 'air-quality-api api.weather';
my ($files, $calls);

configure('ITEST1');
answers(80, 7);
($files, $calls) = fetch('all intervals reached', qw(--default --airquality --local));
check_kept('all intervals reached', $files, 80, 7);
is($calls, $both, 'one API call per grabber');

age(15);
answers(90, 8);
($files, $calls) = fetch('15 minutes later', '--default');
check_kept('15 minutes later', $files, 80, 7);
is($calls, '', '15 minutes later: no additional API call');
is($files->{current}{generatedAt}, 'service', 'the time of the weather service stays');
my $expected = strftime('%Y-%m-%dT%H:%M', localtime(time() - 15 * 60));
like($files->{current}{openmeteoAq}{generatedAt} // '', qr/^\Q$expected/, 'air quality keeps the time of its API call');
like($files->{current}{wunderground}{generatedAt} // '', qr/^\Q$expected/, 'the station keeps the time of its API call');

($files, $calls) = fetch('forecast of another service', '--alternate');
is($files->{hourlyforecast}{hourlyforecast}[30]{airQuality}{ozone}, 80, 'forecast of another service: air quality stays');
is($calls, '', 'forecast of another service: no additional API call');

($files, $calls) = fetch('next interval', qw(--default --airquality --local));
check_kept('next interval', $files, 90, 8);
is($calls, $both, 'next interval: new values are fetched');

age(181);
($files, $calls) = fetch('grabbers fail for more than 3 intervals', '--default');
check_kept('grabbers fail for more than 3 intervals', $files, undef, undef);

($files) = fetch('fetched again', qw(--default --airquality --local));
configure('ITEST2', COORDLAT => 48.2);
($files) = fetch('other station and place', '--default');
check_kept('other station and place', $files, undef, undef);

configure('ITEST1');
configure('ITEST1', OPENMETEOAIRQUALITYGRABBER => 0, WUGRABBER => 0);
($files) = fetch('both switched off', '--default');
check_kept('both switched off', $files, undef, undef);

done_testing;
