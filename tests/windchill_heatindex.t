#!/usr/bin/perl

# Most weather services do not deliver wind chill and heat index, or only one of them at a time. This test runs the
# complete datatoloxone.pl with stubbed LoxBerry modules and checks the values for Loxone and the Cloud Emulator.

use strict;
use warnings;
use Test::More;
use Config::Simple;
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP qw(encode_json);

my $root = "$FindBin::Bin/..";
my $dir = tempdir(CLEANUP => 1);
make_path("$dir/sdk/LoxBerry", "$dir/sdk/Net/MQTT", "$dir/bin", "$dir/webfrontend/html/plugins");
symlink("$root/bin/lib", "$dir/bin/lib") or die $!;
symlink("$root/bin/grabber_utils.pl", "$dir/bin/grabber_utils.pl") or die $!;
symlink("$root/webfrontend/html", "$dir/webfrontend/html/plugins/weather4lox") or die $!;

sub fixture {
    my ($path, $contents) = @_;
    open(my $fh, '>:raw', $path) or die "$path: $!";
    print {$fh} $contents;
    close($fh) or die "$path: $!";
}

sub contents {
    open(my $fh, '<:raw', $_[0]) or return '';
    local $/;
    return <$fh>;
}

fixture("$dir/sdk/LoxBerry/System.pm", <<'PERL');
package LoxBerry::System;
use Exporter 'import';
our @EXPORT = qw($lbhomedir $lbpconfigdir $lbphtmldir $lbplogdir $lbpdatadir $lbpbindir $lbpplugindir $lbptemplatedir lblanguage);
our $lbhomedir = our $lbpconfigdir = our $lbplogdir = our $lbpdatadir = $ENV{W4L_TEST_HOME};
our $lbpbindir = "$lbhomedir/bin";
our $lbpplugindir = 'weather4lox';
our $lbphtmldir = "$lbhomedir/webfrontend/html/plugins/weather4lox";
our $lbptemplatedir = $ENV{W4L_TEST_TEMPLATES};
sub lblanguage { 'en' }
sub pluginversion { 'test' }
sub readlanguage { () }
sub get_miniservers { () }
1;
PERL
fixture("$dir/sdk/LoxBerry/Log.pm", <<'PERL');
package LoxBerry::Log;
use Exporter 'import';
our @EXPORT = qw(LOGOK LOGINF LOGDEB LOGWARN LOGERR LOGCRIT);
sub LOGOK ($) {}
sub LOGINF ($) {}
sub LOGDEB ($) {}
sub LOGWARN ($) {}
sub LOGERR ($) { print STDERR "$_[0]\n" }
sub LOGCRIT ($) { print STDERR "$_[0]\n" }
1;
PERL
fixture("$dir/sdk/LoxBerry/IO.pm", "package LoxBerry::IO;\nsub mqtt_connectiondetails { {} }\n1;\n");
fixture("$dir/sdk/Net/MQTT/Simple.pm", "package Net::MQTT::Simple;\n1;\n");
fixture("$dir/bin/weather4lox_log.pl", "sub startWeatherLog { 1 }\n1;\n");

local $ENV{W4L_TEST_HOME} = $dir;
local $ENV{W4L_TEST_TEMPLATES} = "$root/templates";
local $ENV{PERL5LIB} = "$dir/sdk";
local $ENV{TZ} = 'UTC';

my $now = time();
sub entry {
    my ($epoch, $temperature, $wind) = @_;
    return {
        time => { epoch => $epoch, datetime => 'test' }, temperature => $temperature,
        wind => { direction => 90, %{ $wind // {} } },
        weatherCode => { weather4lox => 'clear', loxone => 1 },
        sunrise => '06:00', sunset => '18:00', moon => { age => 10, percent => 70, phase => 30, direction => 1 },
    };
}

# Returns the values of weatherdata.html and the data lines of the emulator file
sub run_script {
    my ($metric, $current, @hours) = @_;
    copy("$root/config/weather4lox.cfg", "$dir/weather4lox.cfg") or die $!;
    my $cfg = Config::Simple->new("$dir/weather4lox.cfg");
    $cfg->param('SERVER.METRIC', $metric);
    $cfg->param('SERVER.EMU', 1);
    $cfg->write() or die $cfg->error;

    unlink("$dir/weatherdata.html", "$dir/index.txt");
    my $hour = 0;
    my @hourly = map { $hour++; +{ %{ entry($now + 3600 * $hour, @$_) }, hour => $hour } } @hours;
    fixture("$dir/current.json", encode_json({ location => {}, current => entry($now, @$current) }));
    fixture("$dir/dailyforecast.json", encode_json({ dailyforecast => [] }));
    fixture("$dir/hourlyforecast.json", encode_json({ hourlyforecast => \@hourly }));

    my $output = `"$^X" "$root/bin/datatoloxone.pl" 2>&1`;
    is($?, 0, 'datatoloxone.pl runs') or diag($output);
    my %values = contents("$dir/weatherdata.html") =~ /^(?:<body>)?(\w+)\@(.*)<br>$/mg;
    my @emulator = map { [split /;\s*/] } grep { /^\d\d\.\d\d\.\d{4};/ } split /\n/, contents("$dir/index.txt");
    return (\%values, \@emulator);
}

sub is_value {
    my ($got, $expected, $name) = @_;
    ok(defined $got && abs($got - $expected) < 0.001, $name)
        or diag('got ' . ($got // 'nothing') . ", expected $expected");
}

subtest 'service without wind chill and heat index' => sub {
    my ($values, $emulator) = run_script(1,
        [{ air => 25.4, feelsLike => 26.1, windChill => undef, heatIndex => undef }, { speed => 10, gust => 15 }],
        [{ air => 2, feelsLike => -3.5 }, { speed => 20 }],
        [{ air => 30 }, { speed => 20, gust => 45 }]);
    is_value($values->{cur_hi}, 26.1, 'warmer than the air: heat index is the feels-like temperature');
    is_value($values->{cur_w_ch}, 25.4, 'warmer than the air: wind chill is the air temperature');
    is_value($values->{hfc1_w_ch}, -3.5, 'colder than the air: wind chill is the feels-like temperature');
    is_value($values->{hfc1_hi}, 2, 'colder than the air: heat index is the air temperature');
    is_value($values->{hfc2_w_ch}, 30, 'no feels-like temperature: wind chill is the air temperature');
    is_value($values->{hfc2_hi}, 30, 'no feels-like temperature: heat index is the air temperature');

    is(scalar(@$emulator), 3, 'emulator file has the current values and two hours') or return;
    is_value($emulator->[1][4], -3.5, 'emulator: feels-like temperature');
    is_value($emulator->[1][7], 20, 'emulator: gusts are not lower than the wind if the service has no gusts');
    is_value($emulator->[2][4], 30, 'emulator: air temperature if the feels-like temperature is missing');
    is_value($emulator->[2][7], 45, 'emulator: delivered gusts are kept');
};

subtest 'delivered values are not changed' => sub {
    my ($values) = run_script(1,
        [{ air => 3, feelsLike => 1, windChill => 0, heatIndex => 3.3 }, { speed => 10 }],
        [{ air => 28, feelsLike => 29, windChill => 27.9, heatIndex => 31 }, { speed => 10 }]);
    is_value($values->{cur_w_ch}, 0, 'wind chill 0 degrees is a value');
    is_value($values->{cur_hi}, 3.3, 'heat index');
    is_value($values->{hfc1_w_ch}, 27.9, 'hourly wind chill');
    is_value($values->{hfc1_hi}, 31, 'hourly heat index');
};

subtest 'Fahrenheit' => sub {
    my ($values) = run_script(0, [{ air => 25, feelsLike => 30 }, { speed => 10 }], [{ air => 5, feelsLike => 0 }, { speed => 10 }]);
    is_value($values->{cur_w_ch}, 77, 'wind chill');
    is_value($values->{cur_hi}, 86, 'heat index');
    is_value($values->{hfc1_w_ch}, 32, 'hourly wind chill');
    is_value($values->{hfc1_hi}, 41, 'hourly heat index');
};

subtest 'no temperature at all' => sub {
    my ($values) = run_script(1, [{}, { speed => 10 }], [{ air => 5 }, { speed => 10 }]);
    is($values->{cur_w_ch}, undef, 'no wind chill is sent');
    is($values->{cur_hi}, undef, 'no heat index is sent');
};

done_testing();
