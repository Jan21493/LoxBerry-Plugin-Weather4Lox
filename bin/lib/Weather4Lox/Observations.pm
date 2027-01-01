package Weather4Lox::Observations;

# Record the current weather values and provide them for the last hours and days (issue #110).
#
# Every run of fetch.pl adds one sample of current.json to the running hour. That hour is kept in
# a small state (a JSON file on the RAM disk). When the hour is over, it becomes one row of the
# SQLite table "hours" in the data folder, so the SD card is written once per hour only.
# Days are calculated from the hours, because a local day can have 23 or 25 hours.
#
# This module has no LoxBerry dependencies, see tests/observations.t.
#
# Licensed under the Apache License, Version 2.0

use strict;
use warnings;
use POSIX qw(mktime strftime);
use Scalar::Util qw(looks_like_number);
use Exporter 'import';
use Weather4Lox::Staleness qw(parse_generated_at);
use Weather4Lox::SunMoon qw(sun_times moon_data);

our @EXPORT_OK = qw(
    @LXH_PERIODS @LXD_PERIODS KEEP_DAYS
    add_sample running_hour open_db store_hours load_hours missing_hours backfill_due
    history_url model_hours hourly_observations daily_observations day_weather_code summary
);

use constant HOUR      => 3600;
use constant KEEP_DAYS => 31;            # days with complete hours in the database
use constant MAX_GAP   => 2 * HOUR;      # longer gaps between two samples are an outage
use constant ASK_AGAIN => 6 * HOUR;      # for hours that the weather model did not deliver
use constant RETRY     => 1800;          # if the weather model did not answer
use constant MAX_AGE   => 3 * HOUR;      # older values are no measurement of now, e.g. the dummy files

# Weather of a whole day, see day_weather_code()
use constant WET_DAY     => 1;           # mm, less rain or snow does not count ...
use constant WET_HOURS   => 3;           # ... unless it lasts for some hours. Shorter rain is a shower
use constant STRONG_WIND => 62;          # km/h, wind force 8
use constant STRONG_GUST => 75;          # km/h, wind force 9
# Moderate and heavy: [amount of the day, highest amount of an hour]
my @RAIN_LEVELS = ([5, 2.5], [20, 10]);  # mm
my @SNOW_LEVELS = ([3, 1], [10, 3]);     # cm
# Cloud cover of the hourly codes if a service does not deliver it, in the middle of the limits
my %COVER = (clear => 5, fair => 18, partly_cloudy => 38, cloudy => 69, overcast => 94);

our @LXH_PERIODS = (1, 4, 8, 12, 16, 24, 32, 40, 48);     # last hours, like nxh
our @LXD_PERIODS = (1, 2, 3, 5, 7, 14, 30);               # last complete days

# Columns of the database: name => [path in "current", how to combine the samples of an hour]
my @VALUES = (
    [temp     => [qw(temperature air)],       qw(avg min max)],
    [feels    => [qw(temperature feelsLike)], qw(avg min max)],
    [humidity => [qw(humidity)],              qw(avg min max)],
    [pressure => [qw(pressure)],              qw(avg)],
    [dewpoint => [qw(dewpoint)],              qw(avg)],
    [wind     => [qw(wind speed)],            qw(avg max)],
    [gust     => [qw(wind gust)],             qw(max)],
    [solar    => [qw(solarRadiation)],        qw(avg)],
    [uv       => [qw(uvIndex)],               qw(max)],
    [cloud    => [qw(cloudCover)],            qw(avg)],
);
my @COLUMNS = (
    qw(hour model samples),
    (map { my ($name, undef, @how) = @$_; map {"${name}_$_"} @how } @VALUES),
    qw(wind_dir rain snow code rain_source rain_today snow_today rain_since snow_since),
);

##########################################################################
# Helpers

sub _number {
    my ($value) = @_;
    return undef if !defined $value || ref $value || !looks_like_number($value) || $value == -9999;
    return $value =~ /^[+-]?(?:nan|inf)/i ? undef : $value + 0;
}

sub _path {
    my ($data, @path) = @_;
    for my $key (@path) {
        return undef unless ref $data eq 'HASH';
        $data = $data->{$key};
    }
    return $data;
}

sub _round {
    my ($value, $digits) = @_;
    return defined $value ? sprintf("%.${digits}f", $value) + 0 : undef;
}

sub _day_start {
    my ($epoch) = @_;
    my @t = localtime($epoch);
    return mktime(0, 0, 0, @t[3, 4, 5], 0, 0, -1);
}

# Number of midnights between two times, independent of daylight saving time
sub _days_between {
    my ($from, $to) = @_;
    return int((_day_start($to) - _day_start($from)) / 86400 + 0.5);
}

sub _add {
    my ($entry, $value) = @_;
    $entry->{n}++;
    $entry->{sum} = ($entry->{sum} // 0) + $value;
    $entry->{min} = $value if !defined $entry->{min} || $value < $entry->{min};
    $entry->{max} = $value if !defined $entry->{max} || $value > $entry->{max};
    return;
}

##########################################################################
# Precipitation
#
# "rainToday" is a counter that starts at 0 every day. Its increase is the exact amount, no matter
# how often a service is queried. If there is no counter, the amount is calculated from "rain1hr"
# (amount of the last 60 minutes) or "rainRate" (mm/h, extrapolated from the current rain). Both apply
# to the time since the last sample: 6 mm/h for 10 minutes are 1 mm.

# "rainToday" of these sources is the forecast for the whole day and no counter
my %FORECAST = (wetteronline => 1);

# Who provides the precipitation? An own station first, then a station nearby, then the service.
# The Loxone grabber has no precipitation. Returns (rank, key), the lowest rank is preferred.
sub _rain_source {
    my ($envelope) = @_;
    my %rank = (localStation => 0, nearbyStation => 1, primary => 2);
    my ($best, $source);
    for my $key (sort keys %$envelope) {
        next if $key eq 'loxone' || ref $envelope->{$key} ne 'HASH';
        my $rank = $rank{ $envelope->{$key}{role} // '' } // next;
        ($best, $source) = ($rank, $key) if !defined $best || $rank < $best;
    }
    return ($best // 2, $source // 'unknown');
}

# Increase of a daily counter since its last value, which is updated in $last.
sub _increase {
    my ($last, $key, $value, $now) = @_;
    my $before = $last->{$key};
    $last->{$key} = $value;
    return 0 unless defined $before;                      # first value, nothing to compare with

    my $new_day = _day_start($now) != _day_start($last->{epoch});
    return $value if $new_day && $now - $last->{epoch} > MAX_GAP;     # restarted during an outage
    return $value - $before if $value >= $before;
    # The clock of a station can differ a little, so the counter may restart shortly after midnight
    return $value if $now - _day_start($now) < MAX_GAP;
    # During the day a service may correct its value downwards: go on when it exceeds the old one.
    # A much lower value is a restarted station.
    $last->{$key} = $before if $value >= $before / 2;
    return 0;
}

sub _add_precipitation {
    my ($state, $envelope, $current, $now) = @_;
    my ($rank, $source) = _rain_source($envelope);
    my $counters = $state->{counters} //= {};
    my $last     = $counters->{$source} //= {};
    my $hour     = $state->{precipitation}{$source} //= { rank => $rank };

    # Another source has delivered in the meantime and its amounts are recorded already
    if (defined $last->{epoch} && $now - $last->{epoch} > MAX_GAP
        && grep { ($_->{epoch} // 0) > $last->{epoch} } values %$counters) {
        $last = $counters->{$source} = {};
    }
    my $first_of_day = defined $last->{epoch} && _day_start($now) != _day_start($last->{epoch})
        && $now - _day_start($now) < HOUR && $now - $last->{epoch} <= MAX_GAP;

    for my $type (qw(rain snow)) {
        my $today = _number(_path($current, 'precipitation', "${type}Today"));
        my $last_hour = _number(_path($current, 'precipitation', "${type}1hr"));
        my $rate      = _number(_path($current, 'precipitation', "${type}Rate"));
        $_ = undef for grep { defined && $_ < 0 } $last_hour, $rate;
        if (defined($last_hour // $rate)) {
            my $time = defined $last->{epoch} ? ($now - $last->{epoch}) / HOUR : 0;
            $time = 1 if $time > 1;
            # Nobody knows how long it has rained like this during an outage
            $time = 0 if !defined $last_hour && $now - ($last->{epoch} // $now) > MAX_GAP;
            $hour->{"${type}_rated"} = ($hour->{"${type}_rated"} // 0) + ($last_hour // $rate) * $time;
        }
        next if !defined $today || $today < 0 || $FORECAST{$source};
        my $before   = $last->{$type};
        my $increase = _increase($last, $type, $today, $now);
        # Open-Meteo adds an hour to "today" when it is over, so the hour before midnight is never
        # part of it. Shortly after midnight it is the last full hour.
        $increase += $last_hour if $first_of_day && $source eq 'openmeteo' && defined $last_hour;
        # After an outage the counter contains the rain of the hours without a sample as well
        if (!defined $hour->{$type} && defined $before) {
            my $midnight = _day_start($now);
            my $since    = $last->{epoch} - $last->{epoch} % HOUR + HOUR;
            $since = $first_of_day && $source eq 'openmeteo' ? $midnight - HOUR : $midnight
                if $last->{epoch} < $midnight;
            $hour->{"${type}_since"} = $since if $last->{epoch} < $midnight || $today >= $before;
        }
        $hour->{$type} = ($hour->{$type} // 0) + $increase;
    }

    # Bright Sky delivers the hour before midnight separately, but often not before the second sample
    # of the day. Only add it if there were samples before midnight. A forecast may still be replaced
    # by the measured value, so add the difference in the first hours. "rank" 2: a station has its own
    # counter, and the value of the service is still in "current".
    $last->{before_midnight} = 0 if $first_of_day;
    my $late = _number(_path($current, qw(precipitation rainBeforeMidnight)));
    if ($rank == 2 && defined $late && defined $last->{before_midnight} && defined $hour->{rain}) {
        my $midnight = _day_start($now);
        if ($now - $midnight >= MAX_AGE || (!$first_of_day && _day_start($last->{epoch}) != $midnight)) {
            delete $last->{before_midnight};
        } elsif ($late > $last->{before_midnight}) {
            $hour->{rain}      += $late - $last->{before_midnight};
            $hour->{rain_since} = $midnight - HOUR;
            $last->{before_midnight} = $late;
        }
    }
    $last->{epoch} = $now;
    return;
}

# Amount of the hour, and the time since when it counts if that was before this hour
sub _precipitation {
    my ($state, $type) = @_;
    my $sources = $state->{precipitation} // {};
    for my $key (sort { $sources->{$a}{rank} <=> $sources->{$b}{rank} || $a cmp $b } keys %$sources) {
        my $entry = $sources->{$key};
        if (defined $entry->{$type}) {
            my $since = $entry->{"${type}_since"};
            return ($entry->{$type}, defined $since && $since < $state->{hour} ? $since : undef);
        }
        return ($entry->{"${type}_rated"}, undef) if defined $entry->{"${type}_rated"};
    }
    return (undef, undef);
}

##########################################################################
# Running hour

# Row of the hour in $state, undef if there is no sample yet
sub running_hour {
    my ($state) = @_;
    return undef unless $state->{samples};
    my %row = (hour => $state->{hour}, model => 0, samples => $state->{samples});
    for my $value (@VALUES) {
        my ($name, undef, @how) = @$value;
        my $entry = $state->{values}{$name} // next;
        for my $how (@how) {
            $row{"${name}_$how"} = $how eq 'avg' ? _round($entry->{sum} / $entry->{n}, 2) : $entry->{$how};
        }
    }
    if (my $dir = $state->{direction}) {
        # A direction has no mean value (350 and 10 degrees are north), so add up vectors
        $row{wind_dir} = _round(atan2($dir->{x}, $dir->{y}) * 180 / (4 * atan2(1, 1)), 0)
            if abs($dir->{x}) > 1e-6 || abs($dir->{y}) > 1e-6;
        $row{wind_dir} += 360 if defined $row{wind_dir} && $row{wind_dir} < 0;
    }
    for my $type (qw(rain snow)) {
        my ($amount, $since) = _precipitation($state, $type);
        $row{$type}          = _round($amount, 2);
        $row{"${type}_since"} = $since;
    }
    my $codes = $state->{codes} // {};
    ($row{code}) = sort { $codes->{$b} <=> $codes->{$a} || $a cmp $b } keys %$codes;

    # Counters at the end of the hour: after a reboot the next increase is calculated from them
    my $counters = $state->{counters} // {};
    my ($source) = sort {
        $state->{precipitation}{$a}{rank} <=> $state->{precipitation}{$b}{rank} || $a cmp $b
    } keys %{ $state->{precipitation} // {} };
    if (defined $source && $counters->{$source}) {
        $row{rain_source} = $source;
        $row{"${_}_today"} = $counters->{$source}{$_} for qw(rain snow);
    }
    return \%row;
}

# Add the content of current.json to the running hour.
# Parameter:
#   state:    state of the last call (updated in place), an empty hash after a reboot
#   envelope: content of current.json
#   now:      current epoch
#   previous: newest measured row of the database, only used if the state is empty
# Returns the row of the previous hour if it is over, otherwise undef.
sub add_sample {
    my ($state, $envelope, $now, $previous) = @_;

    if (!$state->{counters}) {
        $state->{counters} = {};
        if ($previous && defined $previous->{rain_source}) {
            $state->{counters}{ $previous->{rain_source} } = {
                epoch => $previous->{hour} + HOUR - 1,
                (map { defined $previous->{"${_}_today"} ? ($_ => $previous->{"${_}_today"}) : () } qw(rain snow)),
            };
        }
        # The very first hour is incomplete and there is no counter to compare with
        $state->{incomplete} = 1 unless $previous;
    }

    my $finished;
    my $hour = $now - $now % HOUR;
    if (defined $state->{hour} && $state->{hour} != $hour) {
        $finished = running_hour($state) unless $state->{incomplete};
        delete @$state{qw(samples values direction precipitation codes incomplete)};
    }
    $state->{hour} = $hour;

    # Nothing new, e.g. because the grabber failed
    my $current   = $envelope->{current};
    my $generated = $envelope->{generatedAt} // '';
    return $finished if ref $current ne 'HASH' || $generated eq ($state->{generatedAt} // '');
    my $epoch = parse_generated_at($generated);
    return $finished if !defined $epoch || $now - $epoch > MAX_AGE;
    $state->{generatedAt} = $generated;

    $state->{samples}++;
    for my $value (@VALUES) {
        my ($name, $path) = @$value;
        my $number = _number(_path($current, @$path)) // next;
        _add($state->{values}{$name} //= {}, $number);
    }
    my $direction = _number(_path($current, qw(wind direction)));
    if (defined $direction) {
        my $speed = _number(_path($current, qw(wind speed))) // 1;
        my $angle = $direction * atan2(1, 1) / 45;
        my $sum   = $state->{direction} //= { x => 0, y => 0 };
        $sum->{x} += sin($angle) * $speed;
        $sum->{y} += cos($angle) * $speed;
    }
    my $code = _path($current, qw(weatherCode weather4lox));
    $state->{codes}{$code}++ if defined $code && $code =~ /^[a-z][a-z0-9_]*$/ && $code ne 'no_data';
    _add_precipitation($state, $envelope, $current, $now);
    return $finished;
}

##########################################################################
# Database

sub open_db {
    my ($file) = @_;
    require DBI;
    my $db = DBI->connect("dbi:SQLite:dbname=$file", '', '',
        { RaiseError => 1, PrintError => 0, AutoCommit => 1 });
    $db->sqlite_busy_timeout(5000);
    my %text = map { $_ => 1 } qw(code rain_source);
    $db->do('CREATE TABLE IF NOT EXISTS hours (hour INTEGER PRIMARY KEY, '
        . join(', ', map { "$_ " . ($text{$_} ? 'TEXT' : 'REAL') } @COLUMNS[1 .. $#COLUMNS]) . ')');
    return $db;
}

# Store rows and delete the ones that are too old. A measured hour replaces a value of the weather
# model, but never the other way round.
sub store_hours {
    my ($db, $now, @rows) = @_;
    $db->begin_work;
    for my $model (0, 1) {
        my @selected = grep { ($_->{model} ? 1 : 0) == $model } @rows or next;
        my $sth = $db->prepare(($model ? 'INSERT OR IGNORE' : 'INSERT OR REPLACE')
            . ' INTO hours (' . join(', ', @COLUMNS) . ') VALUES (' . join(', ', ('?') x @COLUMNS) . ')');
        $sth->execute(@$_{@COLUMNS}) for @selected;
    }
    $db->do('DELETE FROM hours WHERE hour < ?', undef, _day_start($now) - (KEEP_DAYS + 1) * 86400);
    $db->commit;
    return;
}

# All rows, newest first
sub load_hours {
    my ($db) = @_;
    my $rows = $db->selectall_arrayref('SELECT * FROM hours ORDER BY hour DESC', { Slice => {} });
    for my $row (@$rows) {      # numbers must not become strings in the JSON files
        $_ = _number($_) // $_ for values %$row;
    }
    return $rows;
}

##########################################################################
# Values of the weather model for hours without a measurement: before the plugin was installed,
# or while the LoxBerry was switched off

# Missing hours of the last KEEP_DAYS days, newest first, without the running hour
sub missing_hours {
    my ($rows, $now) = @_;
    my $current = $now - $now % HOUR;
    my $oldest  = _day_start($now) - KEEP_DAYS * 86400;
    my %known   = map { $_->{hour} => 1 } @$rows;
    my @missing;
    for (my $hour = $current - HOUR; $hour >= $oldest; $hour -= HOUR) {
        push @missing, $hour unless $known{$hour};
    }
    return @missing;
}

# Is it time to get the missing hours? A new gap is filled immediately.
# Parameter:
#   asked:   last query, {time => epoch, ok => 1 if there was an answer}, empty if there was none
#   now:     current epoch
#   missing: result of missing_hours()
sub backfill_due {
    my ($asked, $now, @missing) = @_;
    return 0 unless @missing;
    my $age = $now - ($asked->{time} // 0);
    return $age >= RETRY ? 1 : 0 unless $asked->{ok};
    return 1 if $missing[0] + HOUR > $asked->{time};
    return $age >= ASK_AGAIN ? 1 : 0;
}

sub history_url {
    my ($latitude, $longitude) = @_;
    return "https://api.open-meteo.com/v1/forecast?latitude=$latitude&longitude=$longitude"
        . '&timezone=UTC&timeformat=unixtime&forecast_days=1&past_days=' . (KEEP_DAYS + 1)
        . '&hourly=temperature_2m,apparent_temperature,relative_humidity_2m,dew_point_2m,pressure_msl,'
        . 'precipitation,snowfall,weather_code,cloud_cover,wind_speed_10m,wind_direction_10m,'
        . 'wind_gusts_10m,uv_index,shortwave_radiation';
}

# Convert the response into rows for the hours that are over. $code converts a WMO code and the
# cloud cover into a Weather4Lox code.
sub model_hours {
    my ($response, $now, $code) = @_;
    my $data  = _path($response, 'hourly');
    my $times = _path($data, 'time');
    return () unless ref $times eq 'ARRAY';
    my $at = sub {
        my ($name, $i) = @_;
        return ref $data->{$name} eq 'ARRAY' ? _number($data->{$name}[$i]) : undef;
    };
    my @rows;
    for my $i (0 .. $#$times - 1) {
        my $hour = _number($times->[$i]) // next;
        next if $hour + HOUR > $now || $times->[$i + 1] != $hour + HOUR;
        # Temperature etc. are values at the full hour, so an hour lies between two of them.
        # Sums, radiation and gusts are reported for the preceding hour.
        my %row = (hour => $hour, model => 1, samples => 0);
        my %source = (
            temp => 'temperature_2m', feels => 'apparent_temperature', humidity => 'relative_humidity_2m',
            pressure => 'pressure_msl', dewpoint => 'dew_point_2m', wind => 'wind_speed_10m', cloud => 'cloud_cover',
        );
        for my $value (@VALUES) {
            my ($name, undef, @how) = @$value;
            my $field = $source{$name} // next;
            my @pair  = sort { $a <=> $b } grep { defined } map { $at->($field, $_) } $i, $i + 1;
            next unless @pair;
            my %result = (min => $pair[0], max => $pair[-1], avg => _round(($pair[0] + $pair[-1]) / 2, 2));
            $row{"${name}_$_"} = $result{$_} for @how;
        }
        next unless defined $row{temp_avg};           # the model has no data for this hour
        $row{wind_dir}  = $at->('wind_direction_10m', $i);
        $row{gust_max}  = $at->('wind_gusts_10m', $i + 1);
        $row{solar_avg} = $at->('shortwave_radiation', $i + 1);
        $row{uv_max}    = $at->('uv_index', $i + 1);
        $row{rain}      = $at->('precipitation', $i + 1);
        $row{snow}      = $at->('snowfall', $i + 1);
        $row{code}      = $code->($at->('weather_code', $i + 1), $row{cloud_avg}) if $code;
        push @rows, \%row;
    }
    return @rows;
}

##########################################################################
# Output, same structure as in the observations of grabber_visualcrossing.pl

sub _time {
    my ($epoch) = @_;
    my $iso = strftime('%Y-%m-%dT%H:%M:%S%z', localtime($epoch));
    $iso =~ s/(\d{2})$/:$1/;
    return { datetime => $iso, epoch => $epoch };
}

# Sunrise and sunset (epoch) of the local day, undef without a location
sub _sun {
    my ($epoch, $location) = @_;
    return sun_times(strftime('%Y-%m-%d', localtime($epoch)), @{ $location // {} }{qw(latitude longitude)});
}

# The first measured hour after an outage contains the precipitation of the whole outage, so the
# values of the weather model for these hours must not be added to it.
sub _without_doubled_rain {
    my ($rows) = @_;
    my @result = map { { %$_ } } @$rows;
    for my $type (qw(rain snow)) {
        for my $row (grep { !$_->{model} && defined $_->{"${type}_since"} } @result) {
            for (grep { $_->{model} && $_->{hour} >= $row->{"${type}_since"} && $_->{hour} < $row->{hour} } @result) {
                $_->{$type} = undef;
            }
        }
    }
    return \@result;
}

# hourlyobservations: hour 0 is the running hour, hour 1 the last complete one. Missing hours are
# left out, so the number always says how long ago it was. $location (latitude, longitude) is needed
# for day and night.
sub hourly_observations {
    my ($rows, $now, $max, $location) = @_;
    my $current = $now - $now % HOUR;
    my @result;
    for my $row (sort { $b->{hour} <=> $a->{hour} } @{ _without_doubled_rain($rows) }) {
        my $hour = ($current - $row->{hour}) / HOUR;
        next if $hour < 0 || $hour > $max;
        my ($sunrise, $sunset) = _sun($row->{hour}, $location);
        push @result, {
            hour           => $hour + 0,
            time           => _time($row->{hour}),
            source         => $row->{model} ? 'model' : 'measured',
            samples        => $row->{samples},
            temperature    => {
                air => _round($row->{temp_avg}, 1), min => $row->{temp_min}, max => $row->{temp_max},
                feelsLike => _round($row->{feels_avg}, 1),
            },
            humidity       => _round($row->{humidity_avg}, 1),
            pressure       => _round($row->{pressure_avg}, 0),
            dewpoint       => _round($row->{dewpoint_avg}, 1),
            wind           => {
                speed => _round($row->{wind_avg}, 1), gust => $row->{gust_max}, direction => $row->{wind_dir},
            },
            precipitation  => { rainHigh => $row->{rain}, snowHigh => $row->{snow} },
            solarRadiation => _round($row->{solar_avg}, 1),
            uvIndex        => $row->{uv_max},
            cloudCover     => _round($row->{cloud_avg}, 0),
            weatherCode    => { weather4lox => $row->{code} },
            # At the full hour, like in the forecasts
            isNight        => defined $sunrise ? ($row->{hour} < $sunrise || $row->{hour} > $sunset ? 1 : 0) : undef,
            moon           => moon_data($row->{hour}, 2),
        };
    }
    return \@result;
}

# Hours with rain or snow, undef if the precipitation is unknown
sub _wet_hours {
    my (@hours) = @_;
    return undef unless grep { defined $_->{rain} || defined $_->{snow} } @hours;
    return scalar grep { ($_->{rain} // 0) > 0 || ($_->{snow} // 0) > 0 } @hours;
}

# Weather4Lox code that describes a whole day, calculated from its hours.
# Parameter:
#   hours:    rows of the day
#   sunrise, sunset: epoch, undef without a location
sub day_weather_code {
    my ($hours, $sunrise, $sunset) = @_;

    # Clouds: mean of the hours with daylight. Before sunrise and without a location: of all hours.
    my @light = grep { defined $sunrise && $_->{hour} + HOUR / 2 >= $sunrise && $_->{hour} + HOUR / 2 <= $sunset } @$hours;
    @light = @$hours unless @light;
    my %clouds;
    for my $row (@light) {
        my $cover = $row->{cloud_avg} // $COVER{ (($row->{code} // '') =~ /^(clear|fair|partly_cloudy|cloudy|overcast)/)[0] // '' };
        _add(\%clouds, $cover) if defined $cover;
    }
    my $cover = $clouds{n} ? $clouds{sum} / $clouds{n} : undef;

    # Special weather is only known from the codes of the hours. Weather models report freezing
    # drizzle even if there is no measurable amount.
    my (%special, %level);
    for my $row (@$hours) {
        next unless ($row->{code} // '') =~ /^(?:cloudy|overcast)_(freezingrain|thunderstorm|snowthunderstorm|hail)(?:_([123]))?$/;
        my ($name, $strength) = ($1, $2 // 1);
        next if $name eq 'freezingrain' && defined _wet_hours($row) && !_wet_hours($row);
        $special{$name}++;
        $level{$name} = $strength if $strength > ($level{$name} // 0);
    }
    my ($type) = grep { $special{$_} } qw(hail snowthunderstorm thunderstorm freezingrain);
    my $level = $type ? $level{$type} : undef;

    # Rain in mm, snow in cm: 7 cm are 10 mm of water. The rain can contain the melted snow.
    my (%rain, %snow);
    for my $row (@$hours) {
        _add(\%rain, $row->{rain}) if defined $row->{rain};
        _add(\%snow, $row->{snow}) if defined $row->{snow};
    }
    my $wet    = _wet_hours(@$hours) // 0;
    my $melted = ($snow{sum} // 0) * 10 / 7;
    my $water  = $melted > ($rain{sum} // 0) ? $melted : $rain{sum} // 0;
    # A few drops do not make a rainy day
    if (!$type && ($water >= WET_DAY || $wet >= WET_HOURS)) {
        my $snowy = $water > 0 ? $melted / $water : 0;
        $type = $snowy >= 0.8 ? 'snow' : $snowy >= 0.2 ? 'sleet' : $wet < WET_HOURS ? 'shower' : 'rain';
        my ($sum, $max) = $type eq 'snow' ? ($snow{sum}, $snow{max}) : ($water, $rain{max} // 0);
        my $limits = $type eq 'snow' ? \@SNOW_LEVELS : \@RAIN_LEVELS;
        $level = 1 + grep { $sum >= $_->[0] || $max >= $_->[1] } @$limits;
    }
    if ($type) {
        # The symbols with sun or moon have two intensities, hail has only symbols without them
        my $sky = $type eq 'hail' || $level > 2 || !defined $cover || $cover > 86 ? 'overcast' : 'cloudy';
        $level = 2 if $type eq 'hail' && $level > 2;
        return "${sky}_${type}_$level";
    }

    return 'wind' if grep { ($_->{wind_max} // 0) >= STRONG_WIND || ($_->{gust_max} // 0) >= STRONG_GUST } @$hours;
    return 'fog' if 2 * (grep { ($_->{code} // '') =~ /(?:^|_)(?:fog|mist)$/ } @light) > @light;
    return 'no_data' unless defined $cover;
    # Limits of templates/Wettercodes.md and the remarks in lang-*.json
    return $cover <= 10 ? 'clear' : $cover <= 25 ? 'fair' : $cover <= 50 ? 'partly_cloudy' : $cover <= 86 ? 'cloudy' : 'overcast';
}

# dailyobservations: day 0 is today up to now, day 1 yesterday
# Options:
#   descriptions: weather_descriptions of the language file
#   metar:        function that returns the METAR code of a Weather4Lox code
sub daily_observations {
    my ($rows, $now, $location, %opt) = @_;
    my %days;
    for my $row (@{ _without_doubled_rain($rows) }) {
        my $day = _days_between($row->{hour}, $now);
        push @{ $days{$day} }, $row if $day >= 0 && $day <= KEEP_DAYS;
    }
    my @result;
    for my $day (sort { $a <=> $b } keys %days) {
        my @hours = @{ $days{$day} };
        my @sun  = _sun($hours[0]{hour}, $location);
        my $code = day_weather_code(\@hours, @sun[0, 1]);
        my ($sunrise, $sunset) = map { defined $_ ? strftime('%H:%M', localtime($_)) : undef } @sun[0, 1];
        my %value;
        for my $column (@COLUMNS) {
            my %entry;
            _add(\%entry, $_) for grep { defined && looks_like_number($_) } map { $_->{$column} } @hours;
            $value{$column} = $entry{n} ? { %entry, avg => $entry{sum} / $entry{n} } : {};
        }
        push @result, {
            day            => $day + 0,
            time           => _time(_day_start($hours[0]{hour})),
            hours          => scalar(@hours),
            modelHours     => scalar(grep { $_->{model} } @hours),
            temperature    => {
                avg => _round($value{temp_avg}{avg}, 1),
                max => { air => $value{temp_max}{max}, feelsLike => $value{feels_max}{max} },
                min => { air => $value{temp_min}{min}, feelsLike => $value{feels_min}{min} },
            },
            humidity       => {
                avg => _round($value{humidity_avg}{avg}, 1),
                max => $value{humidity_max}{max}, min => $value{humidity_min}{min},
            },
            wind           => {
                avg => { speed => _round($value{wind_avg}{avg}, 1) },
                max => { speed => $value{wind_max}{max}, gust => $value{gust_max}{max} },
            },
            pressure       => _round($value{pressure_avg}{avg}, 0),
            dewpoint       => _round($value{dewpoint_avg}{avg}, 1),
            precipitation  => {
                rainHigh => _round($value{rain}{sum}, 2), snowHigh => _round($value{snow}{sum}, 2),
                hours    => _wet_hours(@hours),
            },
            solarRadiation => _round($value{solar_avg}{avg}, 1),
            solarEnergy    => defined $value{solar_avg}{sum} ? _round($value{solar_avg}{sum} / 1000, 2) : undef,
            uvIndex        => $value{uv_max}{max},
            cloudCover     => _round($value{cloud_avg}{avg}, 0),
            weatherCode    => {
                weather4lox => $code,
                description => $opt{descriptions}{ $code eq 'clear' ? 'clear_day' : $code } // $opt{descriptions}{$code},
                metar       => $opt{metar} ? $opt{metar}->($code) : undef,
            },
            sunrise        => $sunrise,
            sunset         => $sunset,
        };
    }
    return \@result;
}

# Summary for Loxone, the counterpart of nxhN.
# summary($hourly, 'hour', 4): the running hour and the 4 hours before
# summary($daily, 'day', 3):   the last 3 complete days, without today
# "hours" says how many hours have data and "model" how many of them come from the weather model.
sub summary {
    my ($entries, $unit, $period) = @_;
    my %sum = (hours => 0, model => 0);
    my (@min, @max, $weighted, $weight);
    for my $entry (@$entries) {
        my $number = $entry->{$unit};
        next if $number > $period || ($unit eq 'day' && $number < 1);
        my $hours = $unit eq 'day' ? $entry->{hours} : 1;
        $sum{hours} += $hours;
        $sum{model} += $unit eq 'day' ? $entry->{modelHours} : ($entry->{source} eq 'model' ? 1 : 0);

        my $precipitation = $entry->{precipitation};
        my $temperature   = $entry->{temperature};
        $sum{prec} += $precipitation->{rainHigh} if defined $precipitation->{rainHigh};
        $sum{snow} += $precipitation->{snowHigh} if defined $precipitation->{snowHigh};
        # Wh/m2, like the sum of the hourly radiation in nxhN
        my $energy = $unit eq 'day' ? $entry->{solarEnergy} : $entry->{solarRadiation};
        $sum{sr} += $energy * ($unit eq 'day' ? 1000 : 1) if defined $energy;

        my ($min, $max, $mean) = $unit eq 'day'
            ? ($temperature->{min}{air}, $temperature->{max}{air}, $temperature->{avg})
            : @$temperature{qw(min max air)};
        push @min, $min if defined $min;
        push @max, $max if defined $max;
        if (defined $mean) {
            $weighted += $mean * $hours;
            $weight   += $hours;
        }
    }
    ($sum{ttmin}) = sort { $a <=> $b } @min if @min;
    ($sum{ttmax}) = sort { $b <=> $a } @max if @max;
    $sum{ttmean} = $weighted / $weight if $weight;
    return \%sum;
}

1;
