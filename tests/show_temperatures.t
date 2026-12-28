#!/usr/bin/perl
# Runs show.cgi (preview of the classic themes) with stubbed LoxBerry modules
# and a small theme. It has to show the same feels-like temperature, wind chill
# and heat index as datatoloxone.pl sends to Loxone. The same applies to ozone and
# the direction of the moon.
use strict;
use warnings;
use Test::More;
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP qw(encode_json);

my $root = "$FindBin::Bin/..";
my $dir  = tempdir(CLEANUP => 1);
my $html = "$dir/webfrontend/html/plugins/weather4lox";
my $cgi  = "$dir/webfrontend/htmlauth/plugins/weather4lox";
make_path("$dir/sdk/LoxBerry", "$dir/config/system", "$dir/config/plugins/weather4lox",
    "$dir/templates/plugins/weather4lox/themes/en", "$html/icons/color", $cgi);
copy("$root/webfrontend/htmlauth/show.cgi", "$cgi/show.cgi") or die $!;

sub fixture {
    my ($path, $contents) = @_;
    open(my $fh, '>:raw', $path) or die "$path: $!";
    print {$fh} $contents;
    close($fh) or die "$path: $!";
}

fixture("$dir/sdk/LoxBerry/System.pm", <<'PERL');
package LoxBerry::System;
use Exporter 'import';
our @EXPORT = qw($lbpbindir);
our $lbpbindir = $ENV{W4L_TEST_BIN};
sub readlanguage { () }
1;
PERL
fixture("$dir/sdk/LoxBerry/Log.pm", <<'PERL');
package LoxBerry::Log;
use Exporter 'import';
our @EXPORT = qw(LOGOK LOGINF LOGDEB LOGWARN LOGERR LOGCRIT);
sub LOGOK {} sub LOGINF {} sub LOGDEB {} sub LOGWARN {} sub LOGERR {} sub LOGCRIT {}
1;
PERL
fixture("$dir/config/system/general.cfg", "[BASE]\nINSTALLFOLDER=$dir\nLANG=en\n");
fixture("$html/lang-en.json", '{}');
fixture("$html/icons/color/icon_mapping.json", '{"format":"png"}');

sub theme {
    fixture("$dir/templates/plugins/weather4lox/themes/en/test.main.html", join('', map { "$_=<!--\$$_-->\n" } @_));
}
theme(map { my $group = $_; map { "${group}_$_" } qw(tt tt_fl w_ch hi) } qw(cur hfc1 hfc2));
my @days;

sub show {
    my ($metric, $current, @hours) = @_;
    fixture("$dir/config/plugins/weather4lox/weather4lox.cfg",
        "[SERVER]\nMETRIC=$metric\n[WEB]\nTHEME=test\nICONSET=color\nLANG=en\n");
    my $now = time();
    my %location = (location => { timezone => 'UTC' });
    my $n = 0;
    fixture("$html/current.json", encode_json({ %location, current => { time => { epoch => $now }, %$current } }));
    fixture("$html/dailyforecast.json", encode_json({ %location, dailyforecast => \@days }));
    fixture("$html/hourlyforecast.json", encode_json({ %location,
        hourlyforecast => [map { $n++; { hour => $n, time => { epoch => $now + 3600 * $n }, %$_ } } @hours] }));
    local $ENV{HOME} = $dir;
    local $ENV{W4L_TEST_BIN} = "$root/bin";
    local $ENV{QUERY_STRING} = '';
    local $ENV{REQUEST_URI} = '/admin/plugins/weather4lox/show.cgi';
    my $output = `"$^X" "-I$dir/sdk" "$cgi/show.cgi" 2>"$dir/stderr"`;
    is($?, 0, 'show.cgi runs') or diag($output);
    my %values = $output =~ /^(\w+)=(.*)$/mg;
    $values{$_} = sprintf('%.1f', $values{$_}) for grep { $values{$_} =~ /^-?[\d.]+$/ } keys %values;
    return \%values;
}

my %cold = (temperature => { air => 2, feelsLike => -3.5 }, wind => { speed => 20 }, humidity => 80);
my %hot  = (temperature => { air => 30 }, wind => { speed => 20 }, humidity => 70);
my %station = (temperature => { air => 3, feelsLike => 1, windChill => -1, heatIndex => 3.3 }, wind => { speed => 20 }, humidity => 80);

is_deeply(show(1, \%cold, \%hot, \%station), {
    cur_tt  => '2.0',  cur_tt_fl  => '-3.5', cur_w_ch  => '-2.7', cur_hi  => '2.0',
    hfc1_tt => '30.0', hfc1_tt_fl => '35.0', hfc1_w_ch => '30.0', hfc1_hi => '35.0',
    hfc2_tt => '3.0',  hfc2_tt_fl => '1.0',  hfc2_w_ch => '-1.0', hfc2_hi => '3.3',
}, 'metric');
is_deeply(show(0, \%cold, \%hot, \%station), {
    cur_tt  => '35.6', cur_tt_fl  => '25.7', cur_w_ch  => '27.1', cur_hi  => '35.6',
    hfc1_tt => '86.0', hfc1_tt_fl => '95.0', hfc1_w_ch => '86.0', hfc1_hi => '95.0',
    hfc2_tt => '37.4', hfc2_tt_fl => '33.8', hfc2_w_ch => '30.2', hfc2_hi => '37.9',
}, 'Fahrenheit');

theme(qw(cur_ozone cur_moon_h dfc0_ozone hfc1_ozone));
@days = ({ day => 0, time => { epoch => time() }, airQuality => { avg => { ozone => 72 }, max => { ozone => 93 } } });
is_deeply(show(1, { %cold, airQuality => { ozone => 61 }, moon => { direction => 'waxing' } }, { %hot, airQuality => { ozone => 54 } }),
    { cur_ozone => '61.0', cur_moon_h => 'waxing', dfc0_ozone => '93.0', hfc1_ozone => '54.0' }, 'ozone and moon');

done_testing();
