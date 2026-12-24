#!/usr/bin/perl
# Runs grabber_wu.pl and grabber_wu_pws.pl with stubbed LoxBerry modules and
# API answers and checks air temperature, wind chill and heat index. The values
# of the weather service belong to another air temperature. No network access.
use strict;
use warnings;
use Test::More;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP qw(encode_json decode_json);

my $root = "$FindBin::Bin/..";
my $dir  = tempdir(CLEANUP => 1);
make_path("$dir/sdk/$_") for qw(LoxBerry LWP);
make_path("$dir/bin");
symlink("$root/bin/grabber_utils.pl", "$dir/bin/grabber_utils.pl") or die $!;

sub fixture {
    my ($path, $contents) = @_;
    open my $fh, '>:raw', "$dir/$path" or die "$path: $!";
    print {$fh} $contents;
    close $fh or die "$path: $!";
}

sub contents {
    open my $fh, '<:raw', "$dir/$_[0]" or die "$_[0]: $!";
    local $/;
    return <$fh>;
}

fixture('sdk/LoxBerry/System.pm', <<'PERL');
package LoxBerry::System;
use Config::Simple;
use JSON;
use Exporter 'import';
our @EXPORT = qw($lbpconfigdir $lbplogdir $lbpbindir);
our $lbpconfigdir = our $lbplogdir = $ENV{WU_TEST_HOME};
our $lbpbindir = "$ENV{WU_TEST_HOME}/bin";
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
fixture('sdk/LWP/UserAgent.pm', <<'PERL');
package LWP::UserAgent;
sub new { bless {}, shift }
sub get {
    my ($self, $url) = @_;
    return bless { content => '<a href="https://example.invalid/?apiKey=0123abc&x=1">' }, 'LWP::TestResponse'
        if $url eq 'https://www.wunderground.com/dashboard/pws/ITEST1';
    die "unexpected URL $url" unless $url =~ m{^https://api\.weather\.com/v2/pws/observations/current\?apiKey=0123abc&stationId=ITEST1&};
    open my $fh, '<:raw', "$ENV{WU_TEST_HOME}/answer.json" or die $!;
    local $/;
    return bless { content => <$fh> }, 'LWP::TestResponse';
}
package LWP::TestResponse;
sub content { $_[0]{content} }
sub status_line { '200 OK' }
1;
PERL
fixture('bin/weather4lox_log.pl', 'sub startWeatherLog { 1 } 1;');

local $ENV{WU_TEST_HOME} = $dir;
local $ENV{PERL5LIB} = "$dir/sdk";
local $ENV{TZ} = 'UTC';

for my $script (qw(grabber_wu.pl grabber_wu_pws.pl)) {
    my $grab = sub {
        my (%metric) = @_;
        fixture('weather4lox.cfg', "[WUNDERGROUND]\nSTATIONID=ITEST1\n");
        fixture('current.json', encode_json({ refresh => 60, current => {
            temperature => { air => 15, feelsLike => 13, windChill => 14, heatIndex => 16 }, wind => {}, precipitation => {},
        } }));
        fixture('answer.json', encode_json({ observations => [{ epoch => time(), metric => \%metric }] }));
        my $output = `"$^X" "$root/bin/$script" 2>&1`;
        is($?, 0, "$script runs") or diag($output);
        unlike($output, qr/uninitialized/, 'no warning about missing values') or diag($output);
        return decode_json(contents('current.json'))->{current}{temperature};
    };
    is_deeply($grab->(temp => 1.2, windChill => -2.5, heatIndex => 1.2),
        { air => 1.2, feelsLike => 13, windChill => -2.5, heatIndex => 1.2 }, "$script: cold and windy");
    is_deeply($grab->(temp => 12, windChill => 12, heatIndex => 12),
        { air => 12, feelsLike => 13, windChill => 12, heatIndex => 12 }, "$script: values are used if they equal the air temperature");
    is_deeply($grab->(temp => 3),
        { air => 3, feelsLike => 13, windChill => undef, heatIndex => undef }, "$script: values of another air temperature are removed");
    is_deeply($grab->(windChill => undef),
        { air => 15, feelsLike => 13, windChill => 14, heatIndex => 16 }, "$script: station without thermometer");
}

done_testing();
