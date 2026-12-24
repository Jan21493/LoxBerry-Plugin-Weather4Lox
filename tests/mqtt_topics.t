#!/usr/bin/perl

# All values are retained in the MQTT broker. Topics that are no longer used after a change of the settings must be
# deleted there (issue #119), but nothing else. The first part checks the comparison of the topics, the second part
# runs the complete datatoloxone.pl with stubbed LoxBerry modules and a file that takes the place of the broker.

use strict;
use warnings;
use Test::More;
use Config::Simple;
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP qw(encode_json decode_json);
use lib "$FindBin::Bin/../bin/lib";
use Weather4Lox::MqttTopics qw(update_topics);

subtest 'comparison of the topics' => sub {
    my %selected = (dfc => { 0 => 1 }, hfc => { 1 => 1, 12 => 1 }, nxh => {});
    my @sent = qw(w4l/cur/tt w4l/dfc0/tt_h w4l/hfc1/tt w4l/hfc12/tt);
    my ($obsolete, $state, $changed) = update_topics({}, 'w4l', '/', \@sent, \%selected);
    is_deeply([$obsolete, $changed], [[], 1], 'first run: nothing to delete, list is saved');
    is_deeply($state->{topics}, [sort @sent], 'all topics are remembered');

    ($obsolete, undef, $changed) = update_topics($state, 'w4l', '/', [reverse @sent], \%selected);
    is_deeply([$obsolete, $changed ? 1 : 0], [[], 0], 'no change: the file is not written again');

    ($obsolete, my $kept) = update_topics($state, 'w4l', '/', ['w4l/cur/tt'], \%selected);
    is_deeply($obsolete, [], 'missing data is no reason to delete selected periods');
    is_deeply($kept->{topics}, $state->{topics}, 'they are still remembered');

    ($obsolete, $kept) = update_topics($state, 'w4l', '/', ['w4l/cur/tt', 'w4l/dfc0/tt_h', 'w4l/hfc1/tt'], { %selected, hfc => { 1 => 1 } });
    is_deeply($obsolete, ['w4l/hfc12/tt'], 'hfc12 is deleted, hfc1 is not');
    is_deeply($kept->{topics}, [qw(w4l/cur/tt w4l/dfc0/tt_h w4l/hfc1/tt)], 'and no longer remembered');

    ($obsolete) = update_topics($state, 'w4l', '/', ['w4l/cur/tt'], { %selected, dfc => {}, hfc => {} });
    is_deeply($obsolete, [qw(w4l/dfc0/tt_h w4l/hfc1/tt w4l/hfc12/tt)], 'deselected periods are deleted without new data as well');

    ($obsolete) = update_topics($state, 'garden', '/', ['garden/cur/tt'], \%selected);
    is_deeply($obsolete, [sort @sent], 'other top-level topic: all old topics are deleted');

    ($obsolete) = update_topics($state, 'w4l', '_', ['w4l/cur_tt', 'w4l/plugin/x'], \%selected);
    is_deeply($obsolete, [sort @sent], 'other structure: all old topics are deleted');

    ($obsolete) = update_topics({ topic => 'a.c', separator => '_', topics => ['a.c/hfc2_tt', 'a.c/hfcx_tt', 'abc/hfc2_tt'] },
        'a.c', '_', [], \%selected);
    is_deeply($obsolete, ['a.c/hfc2_tt'], 'names are compared literally');

    for my $broken ({ topics => 'x' }, { topics => [undef, '', {}] }, { topic => 'w4l' }) {
        ($obsolete) = update_topics($broken, 'w4l', '/', ['w4l/cur/tt'], \%selected);
        is_deeply($obsolete, [], 'broken file: nothing is deleted');
    }
};

my $root = "$FindBin::Bin/..";
my $dir = tempdir(CLEANUP => 1);
make_path("$dir/sdk/LoxBerry", "$dir/sdk/Net/MQTT", "$dir/bin", "$dir/data", "$dir/webfrontend/html/plugins", "$dir/templates/themes/en");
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
our $lbhomedir = our $lbpconfigdir = our $lbplogdir = $ENV{W4L_TEST_HOME};
our $lbpdatadir = "$lbhomedir/data";
our $lbpbindir = "$lbhomedir/bin";
our $lbpplugindir = 'weather4lox';
our $lbphtmldir = "$lbhomedir/webfrontend/html/plugins/weather4lox";
our $lbptemplatedir = "$lbhomedir/templates";
sub lblanguage { 'en' }
sub pluginversion { 'test' }
sub readlanguage { () }
1;
PERL
fixture("$dir/sdk/LoxBerry/Log.pm", <<'PERL');
package LoxBerry::Log;
use Exporter 'import';
our @EXPORT = qw(LOGOK LOGINF LOGDEB LOGWARN LOGERR LOGCRIT);
sub LOGOK ($) {}
sub LOGINF ($) {}
sub LOGDEB ($) {}
sub LOGWARN ($) { print STDERR "$_[0]\n" }
sub LOGERR ($) { print STDERR "$_[0]\n" }
sub LOGCRIT ($) { print STDERR "$_[0]\n" }
1;
PERL
fixture("$dir/sdk/LoxBerry/IO.pm",
    "package LoxBerry::IO;\nsub mqtt_connectiondetails { { brokerhost => 'test.invalid', brokerport => 1883 } }\n1;\n");
# Like the real module, it drops the messages silently without a connection
fixture("$dir/sdk/Net/MQTT/Simple.pm", <<'PERL');
package Net::MQTT::Simple;
use JSON::PP qw(encode_json);
sub new { bless {}, shift }
sub tick { !$ENV{W4L_TEST_OFFLINE} }
sub retain {
    my (undef, $topic, $value) = @_;
    return if $ENV{W4L_TEST_OFFLINE};
    open(my $fh, '>>:raw', "$ENV{W4L_TEST_HOME}/mqtt.jsonl") or die $!;
    print {$fh} encode_json([$topic, "$value"]), "\n";
    close($fh);
}
1;
PERL
fixture("$dir/bin/weather4lox_log.pl", "sub startWeatherLog { 1 }\n1;\n");
fixture("$dir/templates/themes/en/test.$_.html", '<!--$cur_tt-->') for qw(main map dfc hfc);

local $ENV{W4L_TEST_HOME} = $dir;
local $ENV{PERL5LIB} = "$dir/sdk";
local $ENV{TZ} = 'UTC';

my %common = (
    time => { epoch => time(), datetime => 'test' }, weatherCode => { weather4lox => 'clear', loxone => 1 },
    moon => { age => 10, percent => 70, phase => 30, direction => 1 }, temperature => { air => 12 },
);
# Values of others, one of them below the same top-level topic
my %foreign = ('w4l/other' => 1, 'garden/pump' => 1);
my %broker = %foreign;
my %settings = (TOPIC => 'w4l', MQTTSTRUCTURED => 1, SENDDFC => '1;2', SENDHFC => '1;2;12', SENDNXH => '4;8',
    USEWEATHEROBS => 1, SENDLXH => '1;4', SENDLXD => '1;3');

# Recorded hours and days with 1 mm of rain each
sub recorded {
    my ($unit, @numbers) = @_;
    return [map { +{ $unit => $_, source => 'measured', hours => 24, modelHours => 0, precipitation => { rainHigh => 1 },
        temperature => $unit eq 'day' ? { avg => 5, min => { air => 1 }, max => { air => 9 } } : { air => 5, min => 1, max => 9 },
    } } @numbers];
}

# Run the script with changed settings and return the topics that the broker has afterwards
sub run_script {
    my ($changes, $forecast, $hours) = @_;
    $hours //= [0 .. 4];
    %settings = (%settings, %$changes);
    copy("$root/config/weather4lox.cfg", "$dir/weather4lox.cfg") or die $!;
    my $cfg = Config::Simple->new("$dir/weather4lox.cfg");
    $cfg->param("SERVER.$_", $settings{$_}) for keys %settings;
    $cfg->param('SERVER.SENDUDP', 0);
    $cfg->param('SERVER.EMU', 0);
    $cfg->param('WEB.THEME', 'test');
    $cfg->param('WEB.LANG', 'en');
    $cfg->write() or die $cfg->error;

    unlink("$dir/mqtt.jsonl");
    fixture("$dir/current.json", encode_json({ location => {}, current => \%common }));
    fixture("$dir/dailyforecast.json", encode_json({ dailyforecast => [map { +{ %common, day => $_ } } $forecast ? (0 .. 3) : ()] }));
    fixture("$dir/hourlyforecast.json", encode_json({ hourlyforecast => [map { +{ %common, hour => $_ } } $forecast ? (1 .. 14) : ()] }));
    fixture("$dir/hourlyobservations.json", encode_json({ hourlyobservations => recorded(hour => @$hours) }));
    fixture("$dir/dailyobservations.json", encode_json({ dailyobservations => recorded(day => 0 .. 3) }));

    my $output = `"$^X" "$root/bin/datatoloxone.pl" 2>&1`;
    is($?, 0, 'datatoloxone.pl runs') or diag($output);
    for (split /\n/, contents("$dir/mqtt.jsonl")) {
        my ($topic, $value) = @{ decode_json($_) };
        if (length $value) { $broker{$topic} = $value } else { delete $broker{$topic} }
    }
    return $output;
}

# First part below the top-level topic, e.g. "dfc0"
sub groups {
    my ($topic, $sep) = @_;
    my %groups = map { m{^\Q$topic\E/([a-z]+\d*)\Q$sep\E} ? ($1 => 1) : () } grep { !$foreign{$_} } keys %broker;
    return join(' ', sort keys %groups);
}

run_script({}, 1);
is(groups('w4l', '/'), 'any aq cur dfc dfc0 dfc1 hfc hfc1 hfc12 hfc2 lxd1 lxd3 lxh1 lxh4 nxh4 nxh8 plugin', 'first run')
    || diag(join(' ', sort keys %broker));
my $file = "$dir/data/mqtt_topics.json";
my $list = contents($file);
is(decode_json($list || '{}')->{separator}, '/', 'topics are saved in the data directory');

utime(1, 1, $file);
run_script({}, 1);
is((stat($file))[9], 1, 'without a change the file is not written again');

run_script({}, 0);
ok(exists $broker{'w4l/dfc1/date'}, 'forecast is missing: the last values stay in the broker');

is_deeply([@broker{qw(w4l/lxh1/prec w4l/lxh1/hours w4l/lxd3/prec w4l/lxh4/ttmean)}], ['2.00', 2, '3.00', '5.0'], 'recorded values are sent');
run_script({}, 1, [4]);
is_deeply([map { $broker{"w4l/lxh1/$_"} } qw(prec ttmin ttmax ttmean hours)], [undef, undef, undef, undef, 0],
    'nothing recorded in the last hour: no old values and no 0 mm, only the number of hours');
is($broker{'w4l/lxh4/prec'}, '1.00', 'a longer period still has data');

run_script({ SENDDFC => '2', SENDHFC => '1', SENDNXH => '', SENDLXH => '4', SENDLXD => '3' }, 1);
is(groups('w4l', '/'), 'any aq cur dfc dfc1 hfc hfc1 lxd3 lxh4 plugin', 'deselected periods are deleted');
run_script({ USEWEATHEROBS => 0 }, 1);
is(groups('w4l', '/'), 'any aq cur dfc dfc1 hfc hfc1 plugin', 'recording switched off: recorded values are deleted');

{
    local $ENV{W4L_TEST_OFFLINE} = 1;
    my $output = run_script({ TOPIC => 'garden' }, 1);
    like($output, qr/no connection to the MQTT broker/, 'broker is offline: warning in the log');
}
run_script({}, 1);
is(groups('w4l', '/'), '', 'other top-level topic: old topics are deleted as soon as the broker is available again');
is(groups('garden', '/'), 'any aq cur dfc dfc1 hfc hfc1 plugin', 'and the new ones are there');

run_script({ MQTTSTRUCTURED => 0 }, 1);
is(scalar(grep { m{^garden/(?:cur|dfc1|hfc1)/} } keys %broker), 0, 'other structure: old topics are deleted');
is(groups('garden', '_'), 'any aq cur dfc dfc1 hfc hfc1', 'and the new ones are there');
ok(exists $broker{'garden/plugin/lastupdate_epoche'}, 'the status of the plugin does not depend on the structure');

is_deeply({ map { $_ => $broker{$_} } keys %foreign }, \%foreign, 'topics of others are never touched');

done_testing();
