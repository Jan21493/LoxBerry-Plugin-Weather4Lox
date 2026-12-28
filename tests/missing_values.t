#!/usr/bin/perl

# Not every weather service delivers every value. Such a value must not reach Loxone as 0, because 0 °C, 0 hPa or
# 0 km/h look like real measurements. This test runs the complete datatoloxone.pl with stubbed LoxBerry modules and
# checks what is sent via MQTT and UDP and what is written to weatherdata.html.

use strict;
use warnings;
use Test::More;
use Config::Simple;
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IO::Select;
use IO::Socket::INET;
use JSON::PP qw(encode_json decode_json);

my $root = "$FindBin::Bin/..";
my $dir = tempdir(CLEANUP => 1);
make_path("$dir/sdk/LoxBerry", "$dir/sdk/Net/MQTT", "$dir/bin", "$dir/webfrontend/html/plugins", "$dir/templates/themes/en");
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
our $lbptemplatedir = "$lbhomedir/templates";
sub lblanguage { 'en' }
sub pluginversion { 'test' }
sub readlanguage { () }
sub get_miniservers { (1 => { IPAddress => '127.0.0.1', Name => 'Test' }) }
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
fixture("$dir/sdk/LoxBerry/IO.pm",
    "package LoxBerry::IO;\nsub mqtt_connectiondetails { { brokerhost => 'test.invalid', brokerport => 1883 } }\n1;\n");
fixture("$dir/sdk/Net/MQTT/Simple.pm", <<'PERL');
package Net::MQTT::Simple;
use JSON::PP qw(encode_json);
sub new { bless {}, shift }
sub tick { 1 }
sub retain {
    my (undef, $topic, $value) = @_;
    open(my $fh, '>>:raw', "$ENV{W4L_TEST_HOME}/mqtt.jsonl") or die $!;
    print {$fh} encode_json([$topic, $value]), "\n";
    close($fh);
}
1;
PERL
fixture("$dir/bin/weather4lox_log.pl", "sub startWeatherLog { 1 }\n1;\n");
fixture("$dir/templates/themes/en/test.$_.html", 'Dew point <!--$cur_dp-->, sunrise <!--$cur_sun_r-->')
    for qw(main map dfc hfc);

local $ENV{W4L_TEST_HOME} = $dir;
local $ENV{PERL5LIB} = "$dir/sdk";
local $ENV{TZ} = 'UTC';

my $receiver = IO::Socket::INET->new(Proto => 'udp', LocalAddr => '127.0.0.1', LocalPort => 0) or die "No UDP socket: $!";
my $now = time();
my %common = (
    time => { epoch => $now, datetime => 'test' }, weatherCode => { weather4lox => 'clear', loxone => 1 },
    moon => { age => 10, percent => 70, phase => 30, direction => 1 },
);

# Returns the values by name for each way of sending
sub run_script {
    my ($metric, $current, $daily, $hourly) = @_;
    copy("$root/config/weather4lox.cfg", "$dir/weather4lox.cfg") or die $!;
    my $cfg = Config::Simple->new("$dir/weather4lox.cfg");
    my %settings = (METRIC => $metric, EMU => 1, SENDUDP => 1, UDPPORT => $receiver->sockport, MSNO => 1,
        SENDDFC => '1', SENDHFC => '1', SENDNXH => '4', MQTTSTRUCTURED => 0, TOPIC => 'w4l');
    $cfg->param("SERVER.$_", $settings{$_}) for keys %settings;
    $cfg->param('WEB.THEME', 'test');
    $cfg->param('WEB.LANG', 'en');
    $cfg->write() or die $cfg->error;

    unlink(map { "$dir/$_" } qw(mqtt.jsonl weatherdata.html index.txt webpage.html));
    fixture("$dir/current.json", encode_json({ location => {}, current => { %common, %$current } }));
    fixture("$dir/dailyforecast.json", encode_json({ dailyforecast => [map { +{ %common, day => 0, %$_ } } @$daily] }));
    my $hour = 0;
    fixture("$dir/hourlyforecast.json", encode_json({ hourlyforecast => [map { +{ %common, hour => ++$hour, %$_ } } @$hourly] }));

    my $output = `"$^X" "$root/bin/datatoloxone.pl" 2>&1`;
    is($?, 0, 'datatoloxone.pl runs') or diag($output);
    unlike($output, qr/uninitialized value.* in (?:addition|multiplication|sprintf|numeric)/, 'no calculation with a missing value') or diag($output);
    my %mqtt = map { my ($topic, $value) = @{ decode_json($_) }; $topic =~ s{^w4l/}{}; ($topic => $value) }
        split /\n/, contents("$dir/mqtt.jsonl");
    my %html = contents("$dir/weatherdata.html") =~ /^(?:<body>)?(\w+)\@(.*)<br>$/mg;
    my ($select, $udp) = (IO::Select->new($receiver), '');
    while ($select->can_read(0.3)) {
        defined $receiver->recv(my $packet, 65535) or die "recv: $!";
        $udp .= $packet;
    }
    return { mqtt => \%mqtt, html => \%html, udp => { $udp =~ /(\w+)\@(.*?); /g } };
}

sub is_missing {
    my ($sent, @names) = @_;
    for my $name (@names) {
        is($sent->{mqtt}{$name}, '', "$name: old value is removed from the MQTT broker");
        ok(!exists $sent->{udp}{$name}, "$name: not sent via UDP") or diag("value $sent->{udp}{$name}");
        ok(!exists $sent->{html}{$name}, "$name: not on the web page") or diag("value $sent->{html}{$name}");
    }
}

sub is_sent {
    my ($sent, %expected) = @_;
    for my $name (sort keys %expected) {
        my @got = map { $sent->{$_}{$name} } qw(mqtt udp html);
        is(scalar(grep { defined && length && abs($_ - $expected{$name}) < 0.006 } @got), 3, "$name is $expected{$name}")
            or diag(join(', ', map { $_ // 'missing' } @got));
    }
}

# Names of all numeric values that a service can leave out
my @current = map { "cur_$_" } qw(tt tt_fl hu w_dir w_sp w_gu w_ch pr dp vis sr hi uvi pop prec_rate sun_r sun_s ozone sky);
my @daily = map { "dfc0_$_" } qw(tt_h tt_l pop w_sp_h w_gu_h w_dir_h w_sp_a w_gu_a w_dir_a hu_a hu_h hu_l ozone dp pr uvi vis sun_r sun_s);
my @hourly = map { "hfc1_$_" } qw(tt tt_fl pop w_sp w_gu w_ch w_dir hu ozone dp pr uvi vis sr hi sky);
my @next = map { "nxh4_$_" } qw(sr ttmin ttmax ttmean popmin popmax);

for my $metric (1, 0) {
    subtest 'nothing is delivered, ' . ($metric ? 'metric' : 'imperial') => sub {
        my $sent = run_script($metric, {}, [{}], [{}]);
        is_missing($sent, @current, @daily, @hourly, @next);
        # Some services leave out rain and snow in dry weather
        is_sent($sent, map { $_ => 0 } qw(cur_prec_today cur_prec_1hr cur_snow dfc0_prec dfc0_snow hfc1_prec hfc1_snow nxh4_prec nxh4_snow));
        is($sent->{mqtt}{cur_w_dirdes}, '-', 'wind direction as text is still "-"');
        ok(-s "$dir/index.txt", 'emulator file is written');
        is(contents("$dir/webpage.html"), 'Dew point --, sunrise --', 'classic themes show -- like the other themes');
    };
}

subtest '0 is a value' => sub {
    my %zero = (humidity => 0, pressure => 0, dewpoint => 0, visibility => 0, solarRadiation => 0, uvIndex => 0, cloudCover => 0,
        airQuality => { ozone => 0 }, precipitation => { probability => 0, rainRate => 0 }, wind => { speed => 0, gust => 0, direction => 0 });
    my $sent = run_script(1, { %zero, temperature => { air => 0, feelsLike => 0 }, sunrise => '00:00' }, [],
        [{ %zero, temperature => { air => 0, feelsLike => 0 } }]);
    is_sent($sent, map { $_ => 0 } grep { !/sun_/ } @current, @hourly, @next);
    cmp_ok($sent->{mqtt}{cur_sun_r}, '>', 0, 'sunrise at midnight is a time');
};

subtest 'ozone' => sub {
    # The daily air quality values have a mean and a maximum, see grabber_openmeteo_airquality.pl
    my $sent = run_script(1, { airQuality => { ozone => 61 } }, [{ airQuality => { avg => { ozone => 72 }, max => { ozone => 93 } } }],
        [{ airQuality => { ozone => 54 } }]);
    is_sent($sent, cur_ozone => 61, dfc0_ozone => 93, hfc1_ozone => 54);
};

subtest 'imperial units' => sub {
    my $sent = run_script(0, { temperature => { air => 20 }, dewpoint => 0, wind => { speed => 100 }, pressure => 1000,
        precipitation => { rainToday => 25.4, rainRate => 50.8 } }, [], [{ temperature => { air => 10 } }, { temperature => { air => 20 } }]);
    is_sent($sent, cur_tt => 68, cur_dp => 32, cur_w_sp => 62.14, cur_pr => 29.53, cur_prec_today => 1, cur_prec_rate => 2,
        nxh4_ttmin => 50, nxh4_ttmax => 68, nxh4_ttmean => 59);
    is_missing($sent, 'cur_vis', 'cur_w_gu');
};

subtest 'some hours have no values' => sub {
    my $sent = run_script(1, {}, [], [{}, { temperature => { air => 12 }, solarRadiation => 100, precipitation => { probability => 30 } },
        { temperature => { air => 14 }, solarRadiation => 200, precipitation => { probability => 50, rainHigh => 1.5 } }]);
    is_sent($sent, nxh4_ttmin => 12, nxh4_ttmax => 14, nxh4_ttmean => 13, nxh4_sr => 300, nxh4_popmin => 30, nxh4_popmax => 50, nxh4_prec => 1.5);
};

subtest 'no hourly forecast at all' => sub {
    my $sent = run_script(1, {}, [], []);
    is_missing($sent, @next, 'nxh4_prec', 'nxh4_snow');
    ok(!exists $sent->{mqtt}{nxh8_prec}, 'a period that is not selected is not touched');
};

done_testing();
