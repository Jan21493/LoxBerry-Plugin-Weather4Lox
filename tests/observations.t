#!/usr/bin/perl

# Tests for lib/Weather4Lox/Observations.pm: recording of the current values for the last hours and
# days (issue #110). Needs no installed LoxBerry; the database tests need DBD::SQLite.

use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin;
use POSIX qw(mktime strftime);
use lib "$FindBin::Bin/../bin/lib";
use Weather4Lox::Observations qw(@LXH_PERIODS @LXD_PERIODS KEEP_DAYS add_sample running_hour open_db store_hours
    load_hours missing_hours backfill_due history_url model_hours hourly_observations daily_observations
    day_weather_code summary);

$ENV{TZ} = 'Europe/Berlin';
POSIX::tzset();

sub at { my ($y, $m, $d, $h, $min) = @_; return mktime(0, $min // 0, $h // 0, $d, $m - 1, $y - 1900, 0, 0, -1) }

# current.json with the given values, written by the given grabbers
sub envelope {
    my ($now, $current, %roles) = @_;
    %roles = (openweather => 'primary') unless %roles;
    my $generated = strftime('%Y-%m-%dT%H:%M:%S', localtime($now));
    return {
        generatedAt => $generated, current => $current, location => {},
        map { $_ => { role => $roles{$_}, generatedAt => $generated } } keys %roles,
    };
}
sub rain { my ($today, $rate) = @_; return { precipitation => { rainToday => $today, rain1hr => $rate } } }

# Feed samples [epoch, current, roles...], returns the finished rows and the state
sub feed {
    my ($samples, $state, $previous) = @_;
    $state //= {};
    my @rows;
    for my $sample (@$samples) {
        my ($now, $current, @roles) = @$sample;
        my $row = add_sample($state, envelope($now, $current, @roles), $now, $previous);
        push @rows, $row if $row;
    }
    return (\@rows, $state);
}
my $before = { hour => at(2026, 7, 9, 23), model => 0 };     # an older row: not the very first start
my $start  = at(2026, 7, 10, 10);

subtest 'values of an hour' => sub {
    my ($rows, $state) = feed([
        [$start,        { temperature => { air => 20 }, humidity => 50, wind => { speed => 10, gust => 20, direction => 350 } }],
        [$start + 900,  { temperature => { air => 22 }, humidity => 60, wind => { speed => 10, gust => 45, direction => 10 } }],
        [$start + 1800, { temperature => { air => 27 }, humidity => undef, wind => { speed => 40, gust => 30, direction => 0 } }],
        [$start + 3600, { temperature => { air => 30 } }],
    ], undef, $before);
    is(scalar @$rows, 1, 'one hour is over');
    my $row = $rows->[0];
    is($row->{hour}, $start, 'time of the hour');
    is($row->{samples}, 3, 'number of samples');
    is($row->{temp_avg}, 23, 'mean temperature');
    is("$row->{temp_min} $row->{temp_max}", '20 27', 'lowest and highest temperature');
    is($row->{humidity_avg}, 55, 'a missing value is not 0');
    is($row->{wind_max}, 40, 'highest wind speed');
    is($row->{gust_max}, 45, 'highest gust');
    is($row->{wind_dir}, 0, 'mean of 350, 10 and 0 degrees is north, not 120 degrees');
    is($row->{solar_avg}, undef, 'value that nobody delivers is missing');
    is($row->{rain}, undef, 'no precipitation values: unknown, not 0 mm');
    is($state->{samples}, 1, 'the next hour has started');
    is(running_hour($state)->{temp_avg}, 30, 'running hour');
};

subtest 'outdated values are not recorded' => sub {
    my $state = {};
    my $data = envelope($start, { temperature => { air => 20 } });
    add_sample($state, $data, $start, $before);
    add_sample($state, $data, $start + 60 * $_, $before) for 1 .. 5;
    is($state->{samples}, 1, 'unchanged current.json counts once');
    my $row = add_sample($state, $data, $start + 3600, $before);
    is($row->{samples}, 1, 'hour ends without a new value');
    is(running_hour($state), undef, 'and the next hour has no value');
    is(add_sample($state, $data, $start + 7200, $before), undef, 'an hour without a value is no row');
    $state = {};
    add_sample($state, envelope($start - 86400, { temperature => { air => 20 } }), $start, $before);
    is(running_hour($state), undef, 'dummy file of the installation is ignored');
};

subtest 'first start' => sub {
    my ($rows) = feed([map { [$start + 3000 + $_ * 300, rain(12)] } 0 .. 14]);
    is(scalar @$rows, 1, 'the first, incomplete hour is not stored') or diag explain $rows;
    is($rows->[0]{hour}, $start + 3600, 'the first complete one is');
    is($rows->[0]{rain}, 0, 'rain before the start is not counted');
};

subtest 'rain from the daily counter' => sub {
    my ($rows) = feed([
        [$start, rain(2, 9)], [$start + 600, rain(2.4, 9)], [$start + 3000, rain(3, 9)],
        [$start + 3600, rain(3.5, 9)], [$start + 7200, rain(3.5, 0)], [$start + 10800, rain(3.5)],
    ], undef, $before);
    is_deeply([map { $_->{rain} } @$rows], [1, 0.5, 0], 'increase of the counter, no matter how often it is read');

    my $night = at(2026, 7, 10, 23);
    ($rows) = feed([
        [$night, rain(5)], [$night + 3300, rain(6)],
        [$night + 3600, rain(6)], [$night + 3780, rain(0)], [$night + 5400, rain(0.7)], [$night + 7200, rain(0.7)],
    ], undef, $before);
    is_deeply([map { $_->{rain} } @$rows], [1, 0.7], 'counter that restarts three minutes after midnight');

    ($rows) = feed([
        [$start, rain(3)], [$start + 600, rain(2.9)], [$start + 1200, rain(3.4)], [$start + 3600, rain(3.4)],
    ], undef, $before);
    is($rows->[0]{rain}, 0.4, 'downward correction during the day adds nothing');

    ($rows) = feed([
        [$start, rain(3)], [$start + 600, rain(0)], [$start + 1200, rain(0.4)], [$start + 3600, rain(0.4)],
    ], undef, $before);
    is($rows->[0]{rain}, 0.4, 'station restarted during the day');

    ($rows) = feed([
        [at(2026, 7, 10, 18), rain(2)], [at(2026, 7, 11, 9), rain(5)], [at(2026, 7, 11, 10), rain(5)],
    ], undef, $before);
    is_deeply([map { $_->{rain} } @$rows], [0, 5], 'after an outage over midnight everything since midnight counts');
};

subtest 'rain after a reboot' => sub {
    my $previous = { hour => $start - 3600, model => 0, rain_source => 'foshk', rain_today => 4 };
    my ($rows) = feed([[$start + 1800, rain(6), foshk => 'localStation'], [$start + 3600, rain(6), foshk => 'localStation']],
        undef, $previous);
    is($rows->[0]{rain}, 2, 'the counter continues from the last stored hour');
};

subtest 'rain of an outage is not counted twice' => sub {
    my $model = sub { map { { hour => $_, model => 1, samples => 0, temp_avg => 1, rain => 0.7 } } @_ };
    my $total = sub {
        my ($now, @rows) = @_;
        return [map { $_->{precipitation}{rainHigh} } @{ daily_observations(\@rows, $now) }];
    };
    # Switched off from 11:00 to 14:00, the station has gone on
    my ($rows) = feed([[$start, rain(3)], [$start + 1800, rain(3.2)], [$start + 4 * 3600, rain(5)], [$start + 5 * 3600, rain(5)]],
        undef, $before);
    my @gap = map { $start + 3600 * $_ } 1 .. 3;
    is_deeply($total->($start + 5 * 3600, @$rows, $model->(@gap)), [2], 'only the counter of the station');
    is_deeply([map { $_->{precipitation}{rainHigh} } @{ hourly_observations([@$rows, $model->(@gap)], $start + 5 * 3600, 5) }],
        [1.8, undef, undef, undef, 0.2], 'the hours of the outage have no amount of their own');

    # Rebooted at 12:10, the hour from 11:00 on is lost
    my $previous = { hour => $start, model => 0, temp_avg => 1, rain => 0.2, rain_source => 'openweather', rain_today => 3.2 };
    ($rows) = feed([[$start + 7800, rain(4)], [$start + 10800, rain(4)]], undef, $previous);
    is_deeply($total->($start + 10800, $previous, @$rows, $model->($start + 3600)), [1], 'reboot');

    # Switched off from 22:00 to 02:00: nobody has measured the rain before midnight
    my $evening = at(2026, 7, 10, 21);
    ($rows) = feed([[$evening, rain(3)], [$evening + 5 * 3600, rain(1.5)], [$evening + 6 * 3600, rain(1.5)]], undef, $before);
    is_deeply($total->($evening + 6 * 3600, @$rows, $model->(map { $evening + 3600 * $_ } 1 .. 4)), [1.5, 1.4], 'over midnight');

    # No counter: the weather model is the only source for these hours
    ($rows) = feed([[$start, rain(undef, 0)], [$start + 4 * 3600, rain(undef, 0)], [$start + 5 * 3600, rain(undef, 0)]], undef, $before);
    is_deeply($total->($start + 5 * 3600, @$rows, $model->(@gap)), [2.1], 'without a counter');
};

subtest 'rain without a counter' => sub {
    # The amount of the last 60 minutes is sent every 15 minutes. It must not be added up, and it
    # must not be counted twice when the next hour begins.
    my @samples = map { [$start + 900 * $_, rain(undef, $_ < 4 ? 0 : $_ < 8 ? 2 : 0)] } 0 .. 12;
    my ($rows) = feed(\@samples, undef, $before);
    is_deeply([map { $_->{rain} } @$rows], [0, 2, 0], 'amount of the last 60 minutes');

    ($rows) = feed([[$start, rain(undef, 1)], [$start + 3600, rain(undef, 1.2)], [$start + 7200, rain(undef, 0.4)],
        [$start + 10800, rain(undef, 0)]], undef, $before);
    is_deeply([map { $_->{rain} } @$rows], [0, 1.2, 0.4], 'one sample per hour');

    # A rate of 6 mm/h for 10 minutes is 1 mm, no matter how often it is queried
    my $rate = sub { return { precipitation => { rainRate => $_[0] } } };
    for my $step (60, 300) {
        ($rows) = feed([map { [$start + $_ * $step, $rate->($_ * $step > 600 && $_ * $step <= 1200 ? 6 : 0)] }
            0 .. 3600 / $step], undef, $before);
        is($rows->[0]{rain}, 1, "rate every $step s");
    }
    ($rows) = feed([[$start, $rate->(6)], [$start + 4 * 3600, $rate->(6)], [$start + 5 * 3600, $rate->(0)]], undef, $before);
    is_deeply([map { $_->{rain} } @$rows], [0, 0], 'a rate says nothing about the time of an outage');

    ($rows) = feed([[$start, rain(undef, -9999)], [$start + 3600, rain(undef, 0)]], undef, $before);
    is($rows->[0]{rain}, undef, '-9999 is no value');
};

subtest 'a rate does not replace the daily amount' => sub {
    my $both = sub { return { precipitation => { rainToday => $_[0], rainRate => $_[1], rain1hr => $_[2] } } };
    my ($rows) = feed([[$start, $both->(3, 0, 5)], [$start + 1800, $both->(3.4, 30, 5)], [$start + 3600, $both->(3.4, 0, 5)]],
        undef, $before);
    is($rows->[0]{rain}, 0.4, 'the counter of the station counts');
};

subtest 'WetterOnline: rain of today is a forecast' => sub {
    my ($rows) = feed([
        [$start, rain(8, 0), wetteronline => 'primary'], [$start + 1800, rain(12, 0.5), wetteronline => 'primary'],
        [$start + 3600, rain(12, 0), wetteronline => 'primary'],
    ], undef, $before);
    is($rows->[0]{rain}, 0.25, 'a new forecast for the day is no rain');
};

subtest 'when are missing hours filled?' => sub {
    my $now = $start + 1800;
    my $old = $start - 10 * 3600;
    is(backfill_due({}, $now), 0, 'nothing is missing');
    is(backfill_due({}, $now, $old), 1, 'first time');
    is(backfill_due({ time => $now - 60, ok => 1 }, $now, $old), 0, 'the weather model does not have this hour');
    is(backfill_due({ time => $now - 6 * 3600, ok => 1 }, $now, $old), 1, '... ask again after 6 hours');
    is(backfill_due({ time => $start - 1200, ok => 1 }, $now, $start - 3600, $old), 1, 'a new gap is filled immediately');
    is(backfill_due({ time => $now - 60, ok => 0 }, $now, $start - 3600), 0, 'no answer: not every minute');
    is(backfill_due({ time => $now - 1800, ok => 0 }, $now, $start - 3600), 1, '... but after 30 minutes');
};

subtest 'rain with own station and weather service' => sub {
    my @station = (openweather => 'primary', foshk => 'localStation');
    my ($rows) = feed([
        [$start, rain(3), @station], [$start + 60, rain(3.2), @station],
        [$start + 120, rain(8), openweather => 'primary'],          # station has failed once
        [$start + 180, rain(3.3), @station], [$start + 3600, rain(3.3), @station],
    ], undef, $before);
    is($rows->[0]{rain}, 0.3, 'counters of different sources are not mixed');

    # The station is missing for some hours, then its counter contains rain that is recorded already
    ($rows) = feed([
        [$start, rain(3), @station],
        (map { [$start + 1800 * $_, rain(5 + $_), openweather => 'primary'] } 1 .. 7),
        [$start + 4 * 3600, rain(9), @station], [$start + 4 * 3600 + 60, rain(9.5), @station],
        [$start + 5 * 3600, rain(9.5), @station],
    ], undef, $before);
    is_deeply([map { $_->{rain} } @$rows], [0, 2, 2, 2, 0.5], 'nothing is counted twice when the station returns');

    ($rows) = feed([
        [$start, rain(3), openweather => 'primary', loxone => 'localStation'],
        [$start + 1800, rain(4), openweather => 'primary'],
        [$start + 3600, rain(4), openweather => 'primary', loxone => 'localStation'],
    ], undef, $before);
    is($rows->[0]{rain}, 1, 'the Loxone grabber has no rain, the weather service stays the source');
};

subtest 'Open-Meteo: hour before midnight' => sub {
    my $night = at(2026, 7, 10, 23);
    # rainToday: complete hours of today, rain1hr: the last complete hour
    my ($rows) = feed([
        [$night + 900, rain(4, 1), openmeteo => 'primary'], [$night + 2700, rain(4, 1), openmeteo => 'primary'],
        [$night + 4500, rain(0, 2.5), openmeteo => 'primary'], [$night + 6300, rain(0, 2.5), openmeteo => 'primary'],
        [$night + 8100, rain(0.3, 0.3), openmeteo => 'primary'], [$night + 10800, rain(0.3, 0), openmeteo => 'primary'],
    ], undef, $before);
    is_deeply([map { $_->{rain} } @$rows], [0, 2.5, 0.3], '23:00-24:00 is counted once');
};

subtest 'Bright Sky: hour before midnight' => sub {
    my $night = at(2026, 7, 10, 23);
    my $rain = sub { my ($minutes, $today, $late, @roles) = @_;
        return [$night + 60 * $minutes, { precipitation => { rainToday => $today, rain1hr => 9, rainBeforeMidnight => $late } },
            @roles ? @roles : (brightsky => 'primary')] };
    my $hours = sub { my ($rows, $state) = feed([@_], undef, $before);
        return [(map { $_->{rain} } @$rows), running_hour($state)->{rain}] };

    # At 00:05 the current values are from 23:30, so 23:00-24:00 is not complete yet
    is_deeply($hours->($rain->(5, 4, 0), $rain->(35, 4, 0), $rain->(65, 0), $rain->(95, 0, 2.5), $rain->(125, 0.3, 2.5), $rain->(185, 0.3, 2.5)),
        [0, 2.5, 0.3, 0], 'counted once, although it is missing in the first sample');
    is_deeply($hours->($rain->(5, 4, 0), $rain->(65, 0), $rain->(125, 0.3, 2.5)), [0, 0, 2.8], 'one sample per hour');
    is_deeply($hours->($rain->(5, 4, 0), $rain->(65, 0, 2), $rain->(95, 0, 2.5), $rain->(125, 0, 1), $rain->(155, 0, 2.6)),
        [0, 2.5, 0.1], 'forecast replaced by the measured value');
    is_deeply($hours->($rain->(65, 0), $rain->(95, 0, 2.5), $rain->(125, 0, 2.5)), [0, 0],
        'not counted if the recording starts after midnight');
    is_deeply($hours->($rain->(-120, 4, 0), $rain->(95, 0, 2.5), $rain->(125, 0, 2.5)), [0, 0, 0],
        'not counted after an outage, nobody has measured this hour');
    is_deeply($hours->($rain->(5, 4, 0), $rain->(65, 0), $rain->(605, 1, 2.5)), [0, 0, 1], 'not counted later in the day');
    is_deeply($hours->(map { $rain->(@$_, brightsky => 'primary', foshk => 'localStation') } [5, 4, 0], [65, 0, 2.5], [125, 0, 2.5]),
        [0, 0, 0], 'an own station has counted this hour already');

    # Last sample at 22:50: the row of the weather model for 23:00 contains the same rain
    my ($rows, $state) = feed([$rain->(-10, 4, 0), $rain->(65, 0), $rain->(95, 0, 2.5)], undef, $before);
    my $model = { hour => $night, model => 1, samples => 0, rain => 2.4 };
    my $hourly = hourly_observations([@$rows, running_hour($state), $model], $night + 60 * 95, 48);
    is(summary($hourly, 'hour', 4)->{prec}, 2.5, 'not added to the value of the weather model');
};

subtest 'weather model' => sub {
    like(history_url(46.6, 13.8), qr/latitude=46\.6&longitude=13\.8&.*past_days=32\b/, 'URL');
    my $hour = $start - 2 * 3600;
    my %hourly = (
        time => [map { $hour + 3600 * $_ } 0 .. 4],
        temperature_2m => [10, 14, undef, 9, 9], precipitation => [9, 1.5, 0.2, 0, 7],
        shortwave_radiation => [0, 100, 200, 300, 400], wind_direction_10m => [90, 180, 180, 180, 180],
        weather_code => [0, 61, 3, 3, 3], cloud_cover => [100, 100, 100, 100, 100],
    );
    my @rows = model_hours({ hourly => \%hourly }, $start + 1800, sub { "code$_[0]" });
    is(scalar @rows, 2, 'only hours that are over');
    is("$rows[0]{temp_avg} $rows[0]{temp_min} $rows[0]{temp_max}", '12 10 14', 'temperature between two full hours');
    is($rows[0]{rain}, 1.5, 'precipitation is reported for the preceding hour');
    is($rows[0]{solar_avg}, 100, 'radiation as well');
    is($rows[0]{code}, 'code61', 'weather code as well');
    is($rows[0]{wind_dir}, 90, 'direction at the beginning');
    is($rows[1]{temp_avg}, 14, 'a single missing value');
    is($rows[0]{model}, 1, 'marked as model');
    is_deeply([model_hours(undef, $start)], [], 'no response');
    is_deeply([model_hours({ hourly => { time => [$hour, $hour + 3600] } }, $start)], [], 'response without values');
};

# Complete hours with 1 degree more every hour and 0.5 mm rain
sub hours {
    my ($from, $to, %more) = @_;
    my @rows;
    for (my $hour = $from; $hour < $to; $hour += 3600) {
        my $temp = scalar @rows;
        push @rows, { hour => $hour, model => 0, samples => 60, temp_avg => $temp, temp_min => $temp - 1,
            temp_max => $temp + 1, rain => 0.5, solar_avg => 100, %more };
    }
    return @rows;
}

subtest 'output' => sub {
    my $now  = at(2026, 7, 12, 3, 30);
    my @rows = hours(at(2026, 7, 10, 0), at(2026, 7, 12, 4));
    splice @rows, 50, 1;                                 # 02:00 is missing
    $rows[49]{model} = 1;
    my $hourly = hourly_observations(\@rows, $now, 48);
    is_deeply([map { $_->{hour} } @$hourly[0 .. 2]], [0, 2, 3], 'missing hour leaves a gap');
    is($hourly->[-1]{hour}, 48, 'not more hours than requested');
    is($hourly->[0]{time}{datetime}, '2026-07-12T03:00:00+02:00', 'local time');
    is($hourly->[1]{source}, 'model', 'source of the hour');

    my $daily = daily_observations(\@rows, $now);
    is_deeply([map { "$_->{day}:$_->{hours}:$_->{modelHours}" } @$daily], ['0:3:1', '1:24:0', '2:24:0'], 'local days');
    is($daily->[1]{precipitation}{rainHigh}, 12, 'rain of a day');
    is($daily->[1]{temperature}{max}{air}, 48, 'highest temperature of a day');
    is($daily->[1]{temperature}{min}{air}, 23, 'lowest temperature of a day');
    is($daily->[1]{solarEnergy}, 2.4, 'kWh/m2 of a day');

    my $last4 = summary($hourly, 'hour', 4);
    is_deeply([@$last4{qw(hours model prec sr)}], [4, 1, 2, 400], 'last 4 hours and the running one, one is missing');
    is_deeply([@$last4{qw(ttmin ttmax)}], [46, 52], 'temperatures of the last 4 hours');
    my $last2 = summary($daily, 'day', 2);
    is_deeply([@$last2{qw(hours model prec sr)}], [48, 0, 24, 4800], 'last 2 complete days without today');
    is($last2->{ttmean}, 23.5, 'mean temperature');
    is_deeply(summary([], 'hour', 4), { hours => 0, model => 0 }, 'no data: no values instead of 0');
    ok($LXH_PERIODS[-1] <= 72 && $LXD_PERIODS[-1] <= KEEP_DAYS, 'periods are covered by the files');
};

subtest 'sun and moon' => sub {
    my $vienna = { latitude => 48.21, longitude => 16.37 };
    my @rows   = hours(at(2026, 6, 20, 0), at(2026, 6, 22, 0));
    my $now    = at(2026, 6, 21, 23, 30);
    my %night  = map { (localtime($_->{time}{epoch}))[2] => $_->{isNight} } @{ hourly_observations(\@rows, $now, 23, $vienna) };
    is(join(' ', grep { $night{$_} } sort { $a <=> $b } keys %night), '0 1 2 3 4 21 22 23', 'night at the full hour');
    is($night{12}, 0, 'day is 0, not missing');
    my ($day) = grep { $_->{day} == 1 } @{ daily_observations(\@rows, $now, $vienna) };
    my ($up, $down) = map { my ($h, $m) = split /:/; $h * 60 + $m } @$day{qw(sunrise sunset)};
    ok(abs($up - (4 * 60 + 54)) <= 5 && abs($down - (20 * 60 + 58)) <= 5, "sunrise $day->{sunrise}, sunset $day->{sunset}");
    # Full moon on 2026-06-30 at 01:57
    for my $test ([at(2026, 6, 26), 'waxing'], [at(2026, 7, 4), 'waning']) {
        my ($hour) = @{ hourly_observations([hours($test->[0], $test->[0] + 3600)], $test->[0], 0, $vienna) };
        is($hour->{moon}{direction}, $test->[1], "$test->[1], $hour->{moon}{age} days old");
    }
    my ($unknown) = @{ hourly_observations(\@rows, $now, 0) };
    ok(exists $unknown->{isNight} && !defined $unknown->{isNight}, 'no location: day or night is unknown');
    is(daily_observations(\@rows, $now)->[0]{sunrise}, undef, 'no location: no sunrise');
};

subtest 'weather of a day' => sub {
    my $midnight = at(2026, 6, 21);
    my ($sunrise, $sunset) = ($midnight + 5 * 3600, $midnight + 21 * 3600);
    # 24 hours, "8-10" => {...} changes some of them
    my $day = sub {
        my ($all, %some) = @_;
        my @hours = map { { hour => $midnight + $_ * 3600, model => 0, rain => 0, %$all } } 0 .. 23;
        for my $range (keys %some) {
            my ($from, $to) = split /-/, $range;
            $hours[$_] = { %{ $hours[$_] }, %{ $some{$range} } } for $from .. $to // $from;
        }
        return \@hours;
    };
    my $code = sub { return day_weather_code($day->(@_), $sunrise, $sunset) };

    is($code->({ cloud_avg => $_->[0] }), $_->[1], "$_->[0] % clouds: $_->[1]")
        for [10, 'clear'], [25, 'fair'], [50, 'partly_cloudy'], [86, 'cloudy'], [87, 'overcast'];
    is($code->({ cloud_avg => 0 }, '0-4' => { cloud_avg => 100 }, '21-23' => { cloud_avg => 100 }), 'clear',
        'clouds at night do not count');
    is(day_weather_code([@{ $day->({ cloud_avg => 100 }) }[0 .. 2]], $sunrise, $sunset), 'overcast', 'today before sunrise');
    is(day_weather_code($day->({ cloud_avg => 0 }, '0-15' => { cloud_avg => 100 })), 'cloudy', 'no location: all hours');
    is($code->({ code => $_ }), $_, "no cloud cover, hours with $_") for qw(clear fair partly_cloudy cloudy overcast);
    is($code->({ rain => undef }), 'no_data', 'nothing is known');

    is($code->({ cloud_avg => 60 }, '8-9' => { rain => 0.3 }), 'cloudy', 'a few drops are no rainy day');
    is($code->({ cloud_avg => 60 }, '8-10' => { rain => 0.2 }), 'cloudy_rain_1', 'light rain for 3 hours');
    is($code->({ cloud_avg => 60 }, '8-9' => { rain => 0.5 }), 'cloudy_shower_1', 'short rain is a shower');
    is($code->({ cloud_avg => 0 }, 8 => { rain => 3 }), 'cloudy_shower_2', '3 mm in an hour, no rain without clouds');
    is($code->({ cloud_avg => 100 }, '8-17' => { rain => 0.5 }), 'overcast_rain_2', '5 mm in 10 hours');
    is($code->({ cloud_avg => 60 }, '0-19' => { rain => 1 }), 'overcast_rain_3', 'heavy rain has no symbol with sun');
    is($code->({ rain => undef }, '8-10' => { rain => 0.2 }), 'overcast_rain_1', 'rain, clouds unknown');

    is($code->({ cloud_avg => 100, rain => undef }, '8-11' => { snow => 0.5 }), 'overcast_snow_1', 'snow without rain');
    is($code->({ cloud_avg => 100 }, '8-11' => { snow => 1.4, rain => 2 }), 'overcast_snow_2', 'the rain is melted snow');
    is($code->({ cloud_avg => 100 }, '8-11' => { snow => 3 }), 'overcast_snow_3', 'heavy snow');
    is($code->({ cloud_avg => 100 }, '8-11' => { snow => 0.35, rain => 1 }), 'overcast_sleet_1', 'rain and snow');

    is($code->({ cloud_avg => 60 }, 16 => { code => 'overcast_thunderstorm_2', rain => 4 }), 'cloudy_thunderstorm_2', 'thunderstorm');
    is($code->({ cloud_avg => 60 }, 16 => { code => 'overcast_thunderstorm_3' }, 17 => { code => 'cloudy_thunderstorm_1' }),
        'overcast_thunderstorm_3', 'the strongest one');
    is($code->({ cloud_avg => 60 }, 16 => { code => 'overcast_hail_2' }, 17 => { code => 'overcast_thunderstorm_1' }),
        'overcast_hail_2', 'hail');
    is($code->({ cloud_avg => 100 }, 6 => { code => 'overcast_freezingrain_1', rain => 0.1 }), 'overcast_freezingrain_1', 'freezing rain');
    is($code->({ cloud_avg => 100 }, '6-9' => { code => 'overcast_freezingrain_1' }), 'overcast', 'freezing drizzle without any amount');
    is($code->({ cloud_avg => 100, rain => undef }, 6 => { code => 'overcast_freezingrain_1' }), 'overcast_freezingrain_1',
        'freezing rain, amount unknown');

    is($code->({ cloud_avg => 60 }, 12 => { gust_max => 75 }), 'wind', 'stormy gust');
    is($code->({ cloud_avg => 60 }, 12 => { gust_max => 74, wind_max => 61 }), 'cloudy', 'less wind');
    is($code->({ cloud_avg => 60 }, 12 => { gust_max => 90 }, '8-10' => { rain => 1 }), 'cloudy_rain_1', 'rain and wind');
    is($code->({ cloud_avg => 100 }, '5-13' => { code => 'fog' }), 'fog', 'fog for most of the day');
    is($code->({ cloud_avg => 20 }, '5-9' => { code => 'fog' }), 'fair', 'fog in the morning');

    my ($entry) = @{ daily_observations($day->({ cloud_avg => 0 }, 8 => { rain => 0.2 }, 9 => { snow => 0.1 }), $midnight + 86000,
        { latitude => 48.21, longitude => 16.37 }, metar => sub {"M-$_[0]"},
        descriptions => { clear => 'Sunny, clear', clear_day => 'Sunny' }) };
    is_deeply($entry->{weatherCode}, { weather4lox => 'clear', description => 'Sunny', metar => 'M-clear' }, 'weatherCode');
    is($entry->{precipitation}{hours}, 2, 'hours with rain or snow');
    ($entry) = @{ daily_observations($day->({ rain => undef }), $midnight + 86000) };
    is($entry->{precipitation}{hours}, undef, 'unknown precipitation is not 0 hours');
    is_deeply($entry->{weatherCode}, { weather4lox => 'no_data', description => undef, metar => undef }, 'no values');
};

subtest 'daylight saving time' => sub {
    for my $test (['2026-10-25', at(2026, 10, 25), at(2026, 10, 26), 25], ['2026-03-29', at(2026, 3, 29), at(2026, 3, 30), 23]) {
        my ($date, $from, $to, $hours) = @$test;
        my @rows  = hours($from - 86400, $to + 86400);
        my ($day) = grep { $_->{time}{datetime} =~ /^$date/ } @{ daily_observations(\@rows, $to + 40000) };
        is("$day->{day} $day->{hours}", "1 $hours", "$date has $hours hours");
    }
};

subtest 'missing hours' => sub {
    my $now = at(2026, 7, 31, 12, 30);
    is(scalar(my @all = missing_hours([], $now)), KEEP_DAYS * 24 + 12, 'empty database');
    is(scalar(my @none = missing_hours([hours($now - 1800 - 40 * 86400, $now - 1800)], $now)), 0,
        'nothing is missing, the running hour does not count');
};

SKIP: {
    skip 'DBD::SQLite is not installed', 1 unless eval { require DBI; require DBD::SQLite; 1 };
    subtest 'database' => sub {
        my $file = tempdir(CLEANUP => 1) . '/observations.db';
        my $now  = at(2026, 7, 31, 12, 30);
        my $db   = open_db($file);
        is_deeply(load_hours($db), [], 'new database is empty');
        my $hour = $now - 1800 - 3600;
        store_hours($db, $now, { hour => $hour, model => 1, samples => 0, rain => 1 });
        store_hours($db, $now, { hour => $hour, model => 0, samples => 60, rain => 2, code => 'overcast_rain_1', rain_source => 'foshk' });
        store_hours($db, $now, { hour => $hour, model => 1, samples => 0, rain => 3 },
            { hour => $hour - 3600, model => 1, samples => 0, rain => 4 },
            { hour => $now - 1800 - 40 * 86400, model => 1, samples => 0, rain => 5 });
        $db->disconnect;
        my $rows = load_hours(open_db($file));
        is_deeply([map { "$_->{model}:$_->{rain}" } @$rows], ['0:2', '1:4'],
            'measurement replaces the model but not the other way round, old rows are deleted');
        is("$rows->[0]{code} $rows->[0]{rain_source}", 'overcast_rain_1 foshk', 'texts');
        is(scalar(my @left = missing_hours($rows, $now)), KEEP_DAYS * 24 + 10, 'both hours are known');

        open(my $fh, '>', "$file.2") or die $!;
        print {$fh} 'x' x 5000;
        close($fh);
        ok(!eval { load_hours(open_db("$file.2")); 1 }, 'damaged file is an error');
        like($@, qr/malformed|not a database/, 'that observations.pl recognizes');
    };
}

done_testing();
