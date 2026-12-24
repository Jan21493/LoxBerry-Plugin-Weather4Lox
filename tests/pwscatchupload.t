#!/usr/bin/perl
# Runs grabber_pwscatchupload.pl with stubbed LoxBerry modules and the JSON file
# of the PWSCatchUpload plugin, which omits all values the station does not send.
use strict;
use warnings;
use Test::More;
use Config::Simple;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP qw(encode_json decode_json);

my $root = "$FindBin::Bin/..";
my $dir  = tempdir(CLEANUP => 1);
make_path("$dir/sdk/LoxBerry", "$dir/bin");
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
use Exporter 'import';
our @EXPORT = qw($lbpconfigdir $lbplogdir $lbpbindir);
our $lbpconfigdir = our $lbplogdir = $ENV{PWS_TEST_HOME};
our $lbpbindir = "$ENV{PWS_TEST_HOME}/bin";
sub pluginversion { 'test' }
sub readlanguage { () }
sub read_file {
    $_[0] eq '/dev/shm/pwscatchupload_w4l.json' or die "unexpected file $_[0]";
    open my $fh, '<:raw', "$ENV{PWS_TEST_HOME}/upload.json" or return undef;
    local $/;
    return <$fh>;
}
1;
PERL
fixture('sdk/LoxBerry/Log.pm', <<'PERL');
package LoxBerry::Log;
use Exporter 'import';
our @EXPORT = qw(LOGOK LOGINF LOGDEB LOGWARN LOGERR LOGCRIT);
sub LOGOK {} sub LOGINF {} sub LOGDEB {} sub LOGWARN {} sub LOGERR {} sub LOGCRIT {}
1;
PERL
fixture('bin/weather4lox_log.pl', 'sub startWeatherLog { 1 } 1;');
fixture('weather4lox.cfg', "[SERVER]\nCRON=60\n");

local $ENV{PWS_TEST_HOME} = $dir;
local $ENV{PERL5LIB} = "$dir/sdk";

my $now = time();
my %service = (
    time           => { datetime => '2026-12-23T08:00:00+01:00', epoch => $now - 3000 },
    temperature    => { air => 15, windChill => 14, heatIndex => 16 },
    wind           => { direction => 90, cardinal => 'E', speed => 10, gust => 20 },
    humidity       => 40,
    pressure       => 1013,
    dewpoint       => 5,
    solarRadiation => 120,
    uvIndex        => 2,
);
my $before = encode_json({ current => \%service, refresh => 60, generatedAt => '2026-12-23T08:00:00+01:00' });

# Returns the current weather after a run, the whole envelope and the exit code
sub grab {
    my (%upload) = @_;
    fixture('current.json', $before);
    fixture('upload.json', encode_json({ stationid => 'TEST', cur_date => $now, %upload }));
    system($^X, "$root/bin/grabber_pwscatchupload.pl");
    my $envelope = decode_json(contents('current.json'));
    return ($envelope->{current}, $envelope, $? >> 8);
}

# What is left of the weather service, apart from the time of the observation
sub is_kept {
    my ($got, $changed, $name) = @_;
    my %want = (%{ decode_json($before)->{current} }, %$changed);
    my %have = %$got;
    delete $_->{time} for \%want, \%have;
    is_deeply(\%have, \%want, $name);
}

subtest 'station with all sensors' => sub {
    my ($cur, $envelope, $rc) = grab(cur_tt => 1.24, cur_w_ch => -2.5, cur_w_dir => 0, cur_w_sp => 0,
        cur_w_gu => 3.6, cur_hu => 81, cur_pr => 1002.4, cur_dp => -1.7, cur_sr => 0);
    is($rc, 0, 'exit code');
    is_kept($cur, {
        temperature => { air => 1.2, windChill => -2.5, heatIndex => undef },
        wind => { direction => 0, cardinal => 'N', speed => 0, gust => 3.6 },
        humidity => 81, pressure => 1002, dewpoint => -1.7, solarRadiation => 0,
    }, 'all values are taken over, also 0');
    is($cur->{time}{epoch}, $now, 'time of the upload');
    isnt($cur->{time}{datetime}, $service{time}{datetime}, 'date of the upload');
    is($envelope->{pwscatchupload}{role}, 'localStation', 'metadata of the station');
    is($envelope->{refresh}, 60, 'refresh is not raised');
};

subtest 'station with a thermometer only' => sub {
    my ($cur, undef, $rc) = grab(cur_tt => 3);
    is($rc, 0, 'exit code');
    is_kept($cur, { temperature => { air => 3, windChill => undef, heatIndex => undef } },
        'only the temperature is changed, wind chill and heat index of the old temperature are removed');
};

subtest 'station without wind vane' => sub {
    my ($cur) = grab(cur_tt => 3, cur_w_sp => 7.5);
    is_kept($cur, {
        temperature => { air => 3, windChill => undef, heatIndex => undef },
        wind => { direction => 90, cardinal => 'E', speed => 7.5, gust => 20 },
    }, 'the speed is used, direction and gust stay');
};

subtest 'station without anemometer' => sub {
    my ($cur) = grab(cur_w_dir => 180);
    is_kept($cur, { wind => { direction => 180, cardinal => 'S', speed => 10, gust => 20 } },
        'the direction is used, speed and gust stay');
};

subtest 'station uploads -9999 for missing values' => sub {
    # -9999 F, mph and inHg after the conversion of PWSCatchUpload
    my ($cur) = grab(cur_tt => -5572.78, cur_w_ch => -5572.78, cur_dp => -5572.78, cur_w_dir => -9999,
        cur_w_sp => -16091.83, cur_w_gu => -16091.83, cur_hu => -9999, cur_pr => -338606.44, cur_sr => -9999);
    is_kept($cur, {}, 'values of the weather service stay');
};

subtest 'station does not send anymore' => sub {
    my (undef, undef, $rc) = grab(cur_tt => 3, cur_hu => 81, cur_date => $now - 3600);
    is($rc, 2, 'exit code tells fetch.pl');
    is(contents('current.json'), $before, 'an hour old upload leaves the current weather untouched');
    (my $cur, undef, $rc) = grab(cur_tt => 3, cur_date => $now - 300);
    is($rc, 0, 'five minutes are fine');
    is($cur->{temperature}{air}, 3, 'value is used');
};

done_testing();
