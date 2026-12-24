#!/usr/bin/perl
# Runs grabber_foshk.pl and grabber_foshk2.pl with stubbed LoxBerry modules and
# stubbed answers of the FOSHKplugin. It answers with null (WU format) or leaves
# out the key (NATIVE format) if a sensor does not deliver, e.g. because its
# battery is empty, and until the first upload after a restart. No network access.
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
our @EXPORT = qw($lbpconfigdir $lbplogdir $lbpbindir lox2epoch);
our $lbpconfigdir = our $lbplogdir = $ENV{FOSHK_TEST_HOME};
our $lbpbindir = "$ENV{FOSHK_TEST_HOME}/bin";
sub pluginversion { 'test' }
sub readlanguage { () }
sub lox2epoch { $_[0] + 1230768000 }   # the test runs in UTC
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
    my $file = $url =~ m{^http://foshk:8080/observations/current/json/units=m$} ? 'wu.json'
        : $url =~ m{^http://foshk:8080/JSON\?units=m&} ? 'native.json' : die "unexpected URL $url";
    open my $fh, '<:raw', "$ENV{FOSHK_TEST_HOME}/$file" or die $!;
    local $/;
    return bless { content => <$fh> }, 'LWP::TestResponse';
}
package LWP::TestResponse;
sub content { $_[0]{content} }
sub status_line { '200 OK' }
1;
PERL
fixture('bin/weather4lox_log.pl', 'sub startWeatherLog { 1 } 1;');
fixture('weather4lox.cfg', "[FOSHK]\nSERVER=foshk\nPORT=8080\n");

local $ENV{FOSHK_TEST_HOME} = $dir;
local $ENV{PERL5LIB} = "$dir/sdk";
local $ENV{TZ} = 'UTC';

my $now = time();
my %service = (
    time           => { datetime => '2026-12-23T08:00:00+00:00', epoch => $now - 3000 },
    temperature    => { air => 15, feelsLike => 13, windChill => 14, heatIndex => 16 },
    wind           => { direction => 90, cardinal => 'E', speed => 10, gust => 20 },
    humidity       => 40,
    pressure       => 1013,
    dewpoint       => 5,
    solarRadiation => 120,
    uvIndex        => 2,
    precipitation  => { rainToday => 4, rain1hr => 1, probability => 30 },
);
my $before = encode_json({ current => \%service, refresh => 60, generatedAt => '2026-12-23T08:00:00+00:00' });

# Answers of the FOSHKplugin. Name in the test => key in the NATIVE format
my %native = (
    temp => 'tempc', feelsLike => 'feelslikec', windChill => 'windchillc', heatIndex => 'heatindexc',
    winddir => 'winddir', windSpeed => 'windspeedkmh', windGust => 'windgustkmh', humidity => 'humidity',
    pressure => 'baromrelhpa', dewpt => 'dewptc', solar => 'solarradiation', uv => 'uv',
    precipRate => 'rainratemm', rain1hr => 'hourlyrainmm', precipTotal => 'dailyrainmm',
);
sub wu_answer {
    my (%v) = @_;
    return { observations => [{
        obsTimeUtc => strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($now)), epoch => $now,
        solarradiation => $v{solar}, UV => $v{uv}, winddir => $v{winddir}, humidity => $v{humidity},
        metric => { map { $_ => $v{$_} }
            qw(temp heatIndex dewpt windChill windSpeed windGust pressure precipRate precipTotal) },
    }] };
}
sub native_answer {
    my (%v) = @_;
    return { loxtime => $now - 1230768000, map { $native{$_} => $v{$_} } keys %v };
}

for my $format (
    ['grabber_foshk.pl',  'wu.json',     \&wu_answer,     0],
    ['grabber_foshk2.pl', 'native.json', \&native_answer, 1],
) {
    my ($script, $file, $answer, $isNative) = @$format;

    my $grab = sub {
        fixture('current.json', $before);
        fixture($file, encode_json($answer->(@_)));
        system($^X, "$root/bin/$script");
        is($?, 0, 'exit code');
        return decode_json(contents('current.json'));
    };
    # Everything except the given changes has to be left from the weather service
    my $is_kept = sub {
        my ($envelope, $changed, $name) = @_;
        my %want = (%{ decode_json($before)->{current} }, %$changed);
        my %have = %{ $envelope->{current} };
        delete $_->{time} for \%want, \%have;
        is_deeply(\%have, \%want, $name);
    };

    subtest "$script: station with all sensors" => sub {
        my $envelope = $grab->(temp => 1.2, feelsLike => -3.1, windChill => -2.5, heatIndex => 0.8, winddir => 0,
            windSpeed => 0, windGust => 3.6, humidity => 81, pressure => 1002.4, dewpt => -1.7, solar => 0, uv => 0,
            precipRate => 0, rain1hr => 0.3, precipTotal => 2.5);
        $is_kept->($envelope, {
            temperature => { air => 1.2, windChill => -2.5,
                $isNative ? (feelsLike => -3.1, heatIndex => 0.8) : (feelsLike => 13, heatIndex => undef) },
            wind => { direction => 0, cardinal => 'N', speed => 0, gust => 3.6 },
            humidity => 81, pressure => 1002, dewpoint => -1.7, solarRadiation => 0, uvIndex => 0,
            # The WU format has a rate only, the amount of the last hour stays the one of the weather service
            precipitation => { rainToday => 2.5, rain1hr => $isNative ? 0.3 : 1, rainRate => 0, probability => 30 },
        }, 'all values are taken over, also 0');
        is($envelope->{current}{time}{epoch}, $now, 'time of the observation');
        is($envelope->{foshk}{role}, 'localStation', 'metadata of the station');
    };

    subtest "$script: battery of the outdoor sensor is empty" => sub {
        $is_kept->($grab->(pressure => 1002.4), { pressure => 1002 }, 'only the pressure is changed');
    };

    subtest "$script: no wind sensor" => sub {
        $is_kept->($grab->(temp => 3, humidity => 81),
            { temperature => { air => 3, feelsLike => 13, windChill => undef, heatIndex => undef }, humidity => 81 },
            'wind stays, wind chill and heat index of another air temperature are removed');
    };

    subtest "$script: calm and mild" => sub {
        $is_kept->($grab->(temp => 12, feelsLike => 12, windChill => 12, heatIndex => 12), {
            temperature => { air => 12, windChill => 12, $isNative ? (feelsLike => 12, heatIndex => 12)
                : (feelsLike => 13, heatIndex => undef) },
        }, 'values of the station are used, even if they are the same as the air temperature');
    };

    subtest "$script: no temperature sensor" => sub {
        $is_kept->($grab->(winddir => 180, windSpeed => 7.5, windGust => 12),
            { wind => { direction => 180, cardinal => 'S', speed => 7.5, gust => 12 } }, 'temperature stays');
    };

    subtest "$script: single wind values" => sub {
        $is_kept->($grab->(winddir => 180), { wind => { %{ $service{wind} }, direction => 180, cardinal => 'S' } },
            'direction only');
        $is_kept->($grab->(windSpeed => 7.5), { wind => { %{ $service{wind} }, speed => 7.5 } }, 'speed only');
    };

    subtest "$script: FOSHKplugin has no data yet" => sub {
        $is_kept->($grab->(), {}, 'values of the weather service stay');
    };
}

done_testing();
