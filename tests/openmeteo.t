#!/usr/bin/perl

# Tests for the Open-Meteo conversion in bin/lib/Weather4Lox/OpenMeteo.pm.
# The fixtures are real API responses (Villach, 2026-12-20, forecast_days=3):
#   openmeteo_best_match.json              models=best_match
#   openmeteo_geosphere_arome_austria.json models=geosphere_arome_austria (all values null)

use strict;
use warnings;
use Test::More;
use FindBin;
use JSON::PP qw(decode_json);
use lib "$FindBin::Bin/../bin/lib";
use Weather4Lox::OpenMeteo qw(@MODELS forecast_url is_empty_response fill_missing
                              wmo_to_w4l current_data daily_data hourly_data);

sub read_file {
    my ($path) = @_;
    open(my $fh, '<:raw', $path) or die "Cannot read $path: $!";
    local $/;
    return <$fh>;
}
sub fixture { decode_json(read_file("$FindBin::Bin/fixtures/openmeteo_$_[0].json")) }

my $tz = 'Europe/Vienna';
# Without tzdata (e.g. a minimal container) localtime falls back to UTC
my $haveTz = -f "/usr/share/zoneinfo/$tz";

# Known Weather4Lox codes and Loxone picto codes
my $lang = decode_json(read_file("$FindBin::Bin/../webfrontend/html/lang-en.json"));
my %w4lCodes = map { $_ => 1 } keys %{ $lang->{weather_descriptions} };
my ($loxMap) = read_file("$FindBin::Bin/../bin/datatoloxone.pl") =~ /my %loxToEmu = \((.*?)\);/s;
my %loxCodes = map { $_ => 1 } $loxMap =~ /^\s*(\d+)\s*=>/mg;
ok(scalar keys %loxCodes >= 29, 'Loxone codes read from datatoloxone.pl');

subtest 'every WMO code maps to known Loxone and Weather4Lox codes' => sub {
    for my $code (0, 1, 2, 3, 45, 48, 51, 53, 55, 56, 57, 61, 63, 65, 66, 67, 71, 73, 75, 77,
                  80, 81, 82, 85, 86, 95, 96, 99) {
        for my $cover (undef, 0, 30, 60, 95) {
            my ($lox, $w4l) = wmo_to_w4l($code, $cover);
            my $label = "WMO $code, cloud cover " . ($cover // 'undef');
            ok(defined $lox && $loxCodes{$lox}, "$label: Loxone code $lox");
            ok(defined $w4l && $w4lCodes{$w4l}, "$label: W4L code $w4l");
        }
    }
    is_deeply([wmo_to_w4l(4)], [undef, undef], 'unknown WMO code gives undef');
    is_deeply([wmo_to_w4l(undef)], [undef, undef], 'missing WMO code gives undef');
};

subtest 'cloud cover refines cloudiness and precipitation symbols' => sub {
    is_deeply([wmo_to_w4l(2, 5)],   [1, 'clear'],    'partly cloudy with 5% is clear');
    is_deeply([wmo_to_w4l(2, 70)],  [4, 'cloudy'],   'partly cloudy with 70% is Loxone 4');
    is_deeply([wmo_to_w4l(1, 95)],  [5, 'overcast'], 'mainly clear with 95% is overcast');
    is_deeply([wmo_to_w4l(61, 50)], [10, 'cloudy_rain_1'],    'light rain with sun behind clouds');
    is_deeply([wmo_to_w4l(65, 50)], [12, 'overcast_rain_3'],  'heavy rain stays overcast (no cloudy_*_3)');
    is_deeply([wmo_to_w4l(80, 95)], [16, 'overcast_shower_1'], 'shower under overcast sky');
    is_deeply([wmo_to_w4l(96, 20)], [19, 'overcast_hail_1'],   'hail exists only as overcast');
    is_deeply([wmo_to_w4l(61, 50, 1)], [10, 'overcast_rain_1'],  'current conditions use overcast_ for rain');
    is_deeply([wmo_to_w4l(80, undef, 1)], [16, 'overcast_shower_1'], 'current conditions use overcast_ for showers');
    is_deeply([wmo_to_w4l(2, 30, 1)], [3, 'cloudy'], 'current cloudiness is unchanged');
};

subtest 'request URL' => sub {
    my $url = forecast_url(latitude => 46.61, longitude => 13.85, timezone => $tz, model => 'icon_d2');
    like($url, qr{^https://api\.open-meteo\.com/v1/forecast\?latitude=46\.61&longitude=13\.85&}, 'host and coordinates');
    like($url, qr/&timezone=Europe%2FVienna&/, 'time zone is URL-encoded');
    like($url, qr/&timeformat=unixtime&/, 'epoch times are requested');
    like($url, qr/&models=icon_d2&/, 'selected model');
    like(forecast_url(latitude => 1, longitude => 2, model => 'x;y'), qr/&models=best_match&/,
         'unknown model falls back to best_match');
    like(forecast_url(latitude => 1, longitude => 2, timezone => 'Etc/GMT+1'), qr/&timezone=Etc%2FGMT%2B1&/,
         'plus sign in time zone is URL-encoded');
    is($MODELS[0], 'best_match', 'best_match is the default model');
    ok(!grep({ $_ eq 'geosphere_arome_austria' } @MODELS), 'stale GeoSphere model is not offered');
};

subtest 'empty responses are detected and filled from best_match' => sub {
    my $best = fixture('best_match');
    my $geo  = fixture('geosphere_arome_austria');
    ok(!is_empty_response($best), 'best_match has data');
    ok(is_empty_response($geo), 'GeoSphere model returns only nulls');
    ok(fill_missing($geo, $best) > 100, 'values are filled');
    ok(!is_empty_response($geo), 'filled response has data');
    is_deeply($geo->{hourly}{weather_code}, $best->{hourly}{weather_code}, 'hourly codes come from best_match');
    is_deeply($geo->{daily}{temperature_2m_max}, $best->{daily}{temperature_2m_max}, 'daily values come from best_match');
};

subtest 'short-range model keeps its own values' => sub {
    my $best  = fixture('best_match');
    my $short = fixture('best_match');
    my $n = @{ $short->{hourly}{time} };
    $short->{hourly}{temperature_2m}[$_] = 99 for 0 .. 23;
    $short->{hourly}{temperature_2m}[$_] = undef for 24 .. $n - 1;
    is(fill_missing($short, $best), $n - 24, 'only missing hours are filled');
    is($short->{hourly}{temperature_2m}[0], 99, 'own value is kept');
    is($short->{hourly}{temperature_2m}[$n - 1], $best->{hourly}{temperature_2m}[$n - 1], 'missing value is filled');
};

my $res = fixture('best_match');
my $now = $res->{current}{time};
my %opt = (timezone => $tz, now => $now, descriptions => $lang->{weather_descriptions},
           cardinal => sub { 'N' }, metar => sub { 'OVC' });

subtest 'current conditions' => sub {
    my $cur = current_data($res, %opt);
    is($cur->{time}{epoch}, $now, 'observation time');
    like($cur->{time}{datetime}, qr/^2026-12-20T\d\d:\d\d:00[+-]\d\d:\d\d$/, 'ISO time with offset');
    SKIP: {
        skip 'tzdata not installed', 1 unless $haveTz;
        like($cur->{time}{datetime}, qr/\+01:00$/, 'local time of Europe/Vienna');
    }
    like($cur->{sunrise}, qr/^0[6-8]:\d\d$/, 'sunrise as HH:MM');
    like($cur->{sunset},  qr/^1[5-7]:\d\d$/, 'sunset as HH:MM');
    is($cur->{temperature}{air}, $res->{current}{temperature_2m}, 'air temperature');
    is_deeply([@{ $cur->{temperature} }{qw(windChill heatIndex)}], [undef, undef],
        'feels-like temperature is not used as wind chill or heat index');
    is($cur->{humidity}, $res->{current}{relative_humidity_2m}, 'humidity');
    is($cur->{visibility}, sprintf('%.2f', $res->{current}{visibility} / 1000) + 0, 'visibility in km');
    is($cur->{isNight}, $res->{current}{is_day} ? undef : 1, 'isNight from is_day');
    is($cur->{wind}{cardinal}, 'N', 'cardinal helper is used');
    is($cur->{weatherCode}{metar}, 'OVC', 'METAR helper is used');
    ok($w4lCodes{ $cur->{weatherCode}{weather4lox} }, 'known W4L code');
    is($cur->{weatherCode}{description},
       $lang->{weather_descriptions}{ $cur->{weatherCode}{weather4lox} }, 'description from language file');
    ok(defined $cur->{precipitation}{rainToday} && $cur->{precipitation}{rainToday} >= 0, 'rain today');
    ok(defined $cur->{precipitation}{probability}, 'probability of the next hour');
    like($cur->{precipitation}{type}, qr/^(?:none|rain|snow|mixed)$/, 'precipitation type is a string');
    unlike($cur->{weatherCode}{weather4lox}, qr/^cloudy_.+_\d$/, 'no cloudy_ precipitation symbol for current');
    my $noCode = current_data({ %$res, current => { %{ $res->{current} }, weather_code => undef } }, %opt);
    is($noCode->{weatherCode}{weather4lox}, 'no_data', 'missing weather code gives no_data');
};

subtest 'daily forecast' => sub {
    my $days = daily_data($res, %opt);
    is(scalar @$days, 3, 'one entry per day');
    is_deeply([map { $_->{day} } @$days], [0, 1, 2], 'days are numbered from 0');
    SKIP: {
        skip 'tzdata not installed', 1 unless $haveTz;
        is($days->[0]{time}{datetime}, '2026-12-20T00:00:00+01:00', 'day 0 is today at local midnight');
    }
    for my $day (@$days) {
        ok($day->{temperature}{max}{air} >= $day->{temperature}{min}{air}, "day $day->{day}: max >= min");
        ok($w4lCodes{ $day->{weatherCode}{weather4lox} }, "day $day->{day}: known W4L code");
        ok(defined $day->{humidity}{avg} && defined $day->{wind}{max}{speed}, "day $day->{day}: humidity and wind");
    }
};

subtest 'hourly forecast' => sub {
    my $hours = hourly_data($res, %opt);
    my $expected = grep { $_ > $now } @{ $res->{hourly}{time} };
    is(scalar @$hours, $expected, 'all hours after now');
    ok($hours->[0]{time}{epoch} > $now, 'first hour is in the future');
    is_deeply([map { $_->{hour} } @$hours], [1 .. $expected], 'hours are numbered from 1');
    my @night = grep { $_->{isNight} } @$hours;
    ok(@night && @night < @$hours, 'day and night hours');
    ok(!grep({ !$w4lCodes{ $_->{weatherCode}{weather4lox} } } @$hours), 'all hours have known W4L codes');
};

subtest 'hourly precipitation covers H..H+1 like the other grabbers' => sub {
    # Open-Meteo sums precipitation over the PRECEDING hour; Weather4Lox hour
    # H means H..H+1, so hour H takes the value Open-Meteo reports at H+1.
    my $hours = hourly_data($res, %opt);
    my %index;
    my $times = $res->{hourly}{time};
    $index{ $times->[$_] } = $_ for 0 .. $#$times;
    my ($checked, $codes) = (0, 0);
    for my $entry (@$hours) {
        my $i = $index{ $entry->{time}{epoch} };
        last if $i + 1 > $#$times;
        my $next = $res->{hourly}{precipitation}[ $i + 1 ];
        is($entry->{precipitation}{rainHigh}, sprintf('%.1f', $next) + 0, "hour $entry->{hour}: precipitation of the next entry")
            if $checked < 5;
        is($entry->{precipitation}{probability}, $res->{hourly}{precipitation_probability}[ $i + 1 ],
           "hour $entry->{hour}: probability of the next entry") if $checked < 5;
        $checked++;
    }
    ok($checked > 20, "checked $checked hours");
    my $last = $hours->[-1];
    is($last->{precipitation}{rainHigh}, undef, 'last hour has no following entry, so no precipitation value');
    ok(defined $last->{weatherCode}{weather4lox}, 'last hour keeps a weather code');
};

subtest 'hourly gusts, radiation and UV index cover H..H+1, instant values stay at H' => sub {
    # Open-Meteo: wind_gusts_10m is the maximum, shortwave_radiation and
    # uv_index the mean of the PRECEDING hour; temperature, wind speed and
    # cloud cover are instantaneous.
    my $hours = hourly_data($res, %opt);
    my $h = $res->{hourly};
    my %index;
    $index{ $h->{time}[$_] } = $_ for 0 .. $#{ $h->{time} };
    my $checked = 0;
    for my $entry (@$hours) {
        my $i = $index{ $entry->{time}{epoch} };
        last if $i + 1 > $#{ $h->{time} };
        my $n = $i + 1;
        my $want = sub { my ($fmt, $key, $j) = @_; defined $h->{$key}[$j] ? sprintf($fmt, $h->{$key}[$j]) + 0 : undef };
        is($entry->{wind}{gust},         $want->('%.1f', 'wind_gusts_10m', $n),      "hour $entry->{hour}: gust of the next entry");
        is($entry->{solarRadiation},     $want->('%.1f', 'shortwave_radiation', $n), "hour $entry->{hour}: radiation of the next entry");
        is($entry->{uvIndex},            $want->('%.1f', 'uv_index', $n),            "hour $entry->{hour}: UV index of the next entry");
        is($entry->{wind}{speed},        $want->('%.1f', 'wind_speed_10m', $i),      "hour $entry->{hour}: wind speed stays at H");
        is($entry->{temperature}{air},   $want->('%.1f', 'temperature_2m', $i),      "hour $entry->{hour}: temperature stays at H");
        is($entry->{cloudCover},         $want->('%.0f', 'cloud_cover', $i),         "hour $entry->{hour}: cloud cover stays at H");
        last if ++$checked >= 30;
    }
    ok($checked >= 30, "checked $checked hours");
    my $last = $hours->[-1];
    is($last->{solarRadiation}, undef, 'last hour has no following entry, so no radiation value');
    is($last->{wind}{gust}, undef, 'last hour has no following entry, so no gust value');
    ok(defined $last->{wind}{speed}, 'last hour keeps its instantaneous wind speed');
};

subtest 'output has the keys of the other grabbers' => sub {
    my %out = (
        current        => current_data($res, %opt),
        dailyforecast  => daily_data($res, %opt)->[0],
        hourlyforecast => hourly_data($res, %opt)->[0],
    );
    # added by grabber_openmeteo.pl or not available from Open-Meteo
    my %skip = map { $_ => 1 } qw(moon ozone heatIndex solarRadiation precipitation.snow1h);
    for my $key (sort keys %out) {
        my $dummy = decode_json(read_file("$FindBin::Bin/../data/dummies/$key.json"))->{$key};
        $dummy = $dummy->[0] if ref $dummy eq 'ARRAY';
        my @missing;
        my $walk;
        $walk = sub {
            my ($ref, $mine, $prefix) = @_;
            for my $k (sort keys %$ref) {
                my $path = "$prefix$k";
                next if $skip{$k} || $skip{$path};
                if (!exists $mine->{$k}) { push @missing, $path; next }
                $walk->($ref->{$k}, $mine->{$k}, "$path.")
                    if ref $ref->{$k} eq 'HASH' && ref $mine->{$k} eq 'HASH';
            }
        };
        $walk->($dummy, $out{$key}, '');
        is_deeply(\@missing, [], "$key has all keys of data/dummies/$key.json");
    }
};

done_testing();
