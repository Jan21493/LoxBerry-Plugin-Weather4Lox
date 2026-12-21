package Weather4Lox::OpenMeteo;

# Conversion of Open-Meteo forecast API responses into the Weather4Lox
# current / dailyforecast / hourlyforecast structures.
#
# This module has no LoxBerry dependencies, so it can be tested without an
# installed LoxBerry (see tests/openmeteo.t). Network access, logging, moon
# data and writing the JSON files stay in bin/grabber_openmeteo.pl.
#
# API documentation: https://open-meteo.com/en/docs
#
# Licensed under the Apache License, Version 2.0

use strict;
use warnings;
use POSIX qw(strftime);
use Scalar::Util qw(looks_like_number);
use Exporter 'import';

our @EXPORT_OK = qw(
    @MODELS forecast_url is_empty_response fill_missing wmo_to_w4l
    current_data daily_data hourly_data
);

# Models offered in the settings. Short-range models (e.g. icon_d2 about 2 days,
# meteoswiss_icon_ch1 about 33 hours) leave later hours and days empty; the
# grabber fills them from best_match (see fill_missing).
# geosphere_arome_austria is not listed: Open-Meteo has not updated it since
# 2026-11-04 because GeoSphere retired nwp-v1-1h-2500m, every value is null.
# Its successor is geosphere_claef_austria (C-LAEF, 1 km, ~2.5 days); the
# geosphere_seamless model adds ECMWF IFS after that and covers the whole period.
our @MODELS = qw(
    best_match
    ecmwf_ifs
    ecmwf_ifs025
    icon_seamless
    icon_d2
    meteoswiss_icon_ch2
    meteoswiss_icon_ch1
    meteofrance_seamless
    ukmo_seamless
    knmi_seamless
    geosphere_seamless
    geosphere_claef_austria
    dmi_seamless
    gfs_seamless
);

my $CURRENT = join ',', qw(
    temperature_2m apparent_temperature relative_humidity_2m dew_point_2m
    pressure_msl wind_speed_10m wind_direction_10m wind_gusts_10m precipitation
    rain showers snowfall weather_code cloud_cover is_day visibility uv_index
    shortwave_radiation
);
my $HOURLY = join ',', qw(
    temperature_2m apparent_temperature relative_humidity_2m dew_point_2m
    pressure_msl precipitation_probability precipitation rain showers snowfall
    weather_code cloud_cover visibility wind_speed_10m wind_direction_10m
    wind_gusts_10m uv_index shortwave_radiation is_day
);
my $DAILY = join ',', qw(
    weather_code temperature_2m_max temperature_2m_min apparent_temperature_max
    apparent_temperature_min sunrise sunset uv_index_max precipitation_sum
    rain_sum showers_sum snowfall_sum precipitation_hours
    precipitation_probability_max wind_speed_10m_max wind_gusts_10m_max
    wind_direction_10m_dominant wind_speed_10m_mean relative_humidity_2m_mean
    relative_humidity_2m_max relative_humidity_2m_min dew_point_2m_mean
    pressure_msl_mean cloud_cover_mean visibility_mean
);

##########################################################################
# Build the request URL. Units are the API defaults: °C, km/h, mm, snowfall in
# cm, visibility in m. timeformat=unixtime returns all times as epoch seconds.
sub forecast_url {
    my (%p) = @_;
    my $model = $p{model} // 'best_match';
    $model = 'best_match' unless grep { $_ eq $model } @MODELS;
    my $tz = $p{timezone} // 'auto';
    $tz =~ s/([^A-Za-z0-9_.~-])/sprintf('%%%02X', ord $1)/ge;
    my $days = $p{days} // 8;
    return "https://api.open-meteo.com/v1/forecast"
         . "?latitude=$p{latitude}&longitude=$p{longitude}"
         . "&timezone=$tz&timeformat=unixtime&forecast_days=$days&models=$model"
         . "&current=$CURRENT&hourly=$HOURLY&daily=$DAILY";
}

##########################################################################
# A model outside its area (or one Open-Meteo stopped updating) returns a valid
# response in which every value is null. Returns 1 in that case.
sub is_empty_response {
    my ($res) = @_;
    return 1 unless ref $res eq 'HASH';
    return 0 if defined(($res->{current} // {})->{weather_code});
    for my $code (@{ ($res->{hourly} // {})->{weather_code} // [] }) {
        return 0 if defined $code;
    }
    return 1;
}

##########################################################################
# Fill null values of $res from $fallback (same request with models=best_match).
# Series are matched by time, so the two responses do not need the same length.
# Returns the number of filled values.
sub fill_missing {
    my ($res, $fallback) = @_;
    return 0 unless ref $res eq 'HASH' && ref $fallback eq 'HASH';
    my $filled = 0;

    my ($cur, $fcur) = ($res->{current} //= {}, $fallback->{current} // {});
    for my $key (keys %$fcur) {
        next if defined $cur->{$key} || !defined $fcur->{$key};
        $cur->{$key} = $fcur->{$key};
        $filled++;
    }

    for my $block (qw(hourly daily)) {
        my $b  = $res->{$block} // next;
        my $fb = $fallback->{$block} // next;
        my %index;
        my $ftimes = $fb->{time} // [];
        $index{ $ftimes->[$_] } = $_ for 0 .. $#$ftimes;
        my $times = $b->{time} // [];
        for my $key (keys %$fb) {
            next if $key eq 'time' || ref $fb->{$key} ne 'ARRAY';
            my $series = $b->{$key} //= [ (undef) x @$times ];
            for my $i (0 .. $#$times) {
                next if defined $series->[$i];
                my $j = $index{ $times->[$i] } // next;
                next unless defined $fb->{$key}[$j];
                $series->[$i] = $fb->{$key}[$j];
                $filled++;
            }
        }
    }
    return $filled;
}

##########################################################################
# WMO weather codes => [Loxone picto code, Weather4Lox code]
# WMO codes: https://open-meteo.com/en/docs (section "WMO Weather interpretation codes")
# Loxone codes: see %loxToEmu in bin/datatoloxone.pl
# Weather4Lox codes: keys of weather_descriptions in webfrontend/html/lang-*.json
my %WMO = (
     0 => [ 1, 'clear'],                       # clear sky
     1 => [ 2, 'fair'],                        # mainly clear
     2 => [ 3, 'cloudy'],                      # partly cloudy
     3 => [ 5, 'overcast'],                    # overcast
    45 => [ 6, 'fog'],                         # fog
    48 => [ 6, 'fog'],                         # depositing rime fog
    51 => [13, 'overcast_rain_1'],             # drizzle, light
    53 => [13, 'overcast_rain_1'],             # drizzle, moderate
    55 => [13, 'overcast_rain_2'],             # drizzle, dense
    56 => [14, 'overcast_freezingrain_1'],     # freezing drizzle, light
    57 => [15, 'overcast_freezingrain_2'],     # freezing drizzle, dense
    61 => [10, 'overcast_rain_1'],             # rain, slight
    63 => [11, 'overcast_rain_2'],             # rain, moderate
    65 => [12, 'overcast_rain_3'],             # rain, heavy
    66 => [14, 'overcast_freezingrain_1'],     # freezing rain, light
    67 => [15, 'overcast_freezingrain_3'],     # freezing rain, heavy
    71 => [20, 'overcast_snow_1'],             # snow fall, slight
    73 => [21, 'overcast_snow_2'],             # snow fall, moderate
    75 => [22, 'overcast_snow_3'],             # snow fall, heavy
    77 => [20, 'overcast_snow_1'],             # snow grains
    80 => [16, 'cloudy_shower_1'],             # rain showers, slight
    81 => [17, 'cloudy_shower_2'],             # rain showers, moderate
    82 => [17, 'overcast_shower_3'],           # rain showers, violent
    85 => [23, 'cloudy_snow_1'],               # snow showers, slight
    86 => [24, 'cloudy_snow_2'],               # snow showers, heavy
    95 => [18, 'cloudy_thunderstorm_2'],       # thunderstorm, slight or moderate
    96 => [19, 'overcast_hail_1'],             # thunderstorm with slight hail
    99 => [19, 'overcast_hail_2'],             # thunderstorm with heavy hail
);

# Codes with a cloudy_ variant (sun or moon visible). Intensity 3 exists only
# for overcast_, see templates/Wettercodes.md.
my %HAS_CLOUDY = map { $_ => 1 } qw(shower rain sleet snow freezingrain thunderstorm snowthunderstorm);

# $isCurrent: current conditions show precipitation only with overcast_*
# symbols (templates/Wettercodes.md, section "Kontext").
sub wmo_to_w4l {
    my ($code, $cloudCover, $isCurrent) = @_;
    return (undef, undef) unless defined $code && looks_like_number($code);
    my $entry = $WMO{int $code} or return (undef, undef);
    my ($lox, $w4l) = @$entry;
    $w4l =~ s/^cloudy_(?=[a-z]+_[123]$)/overcast_/ if $isCurrent;
    return ($lox, $w4l) unless defined $cloudCover && looks_like_number($cloudCover);

    # WMO 0-3 only has four grades of cloudiness, the cloud cover gives five
    # (same thresholds as grabber_visualcrossing.pl)
    if ($code <= 3) {
        return (1, 'clear')    if $cloudCover <= 10;
        return (2, 'fair')     if $cloudCover <= 25;
        return (3, 'cloudy')   if $cloudCover <= 50;
        return (4, 'cloudy')   if $cloudCover <= 86;
        return (5, 'overcast');
    }

    # Precipitation: show sun/moon behind clouds if the sky is not overcast,
    # and no sun/moon if it is.
    if ($w4l =~ /^(cloudy|overcast)_([a-z]+)_([123])$/ && $HAS_CLOUDY{$2}) {
        my ($type, $level) = ($2, $3);
        if ($cloudCover < 87 && $level <= 2 && !$isCurrent) {
            $w4l = "cloudy_${type}_$level";
        } elsif ($cloudCover >= 87) {
            $w4l = "overcast_${type}_$level";
        }
    }
    return ($lox, $w4l);
}

##########################################################################
# Helpers

sub _num {
    my ($fmt, $v, $factor) = @_;
    return undef unless defined $v && !ref $v && looks_like_number($v);
    return undef if $v =~ /^(?:nan|inf|infinity)$/i;
    $v *= $factor if defined $factor;
    return sprintf($fmt, $v) + 0;
}

# strftime in the given time zone; the previous TZ is restored afterwards
sub _strftime_tz {
    my ($fmt, $epoch, $tz) = @_;
    return undef unless defined $epoch && $epoch =~ /^\d+$/;
    return strftime($fmt, localtime($epoch)) unless defined $tz && $tz ne '';
    my $saved = $ENV{TZ};
    $ENV{TZ} = $tz;
    POSIX::tzset();
    my $text = strftime($fmt, localtime($epoch));
    if (defined $saved) { $ENV{TZ} = $saved } else { delete $ENV{TZ} }
    POSIX::tzset();
    return $text;
}

sub _iso {
    my $iso = _strftime_tz("%Y-%m-%dT%H:%M:%S%z", @_) // return undef;
    $iso =~ s/(\d{2})(\d{2})$/$1:$2/;
    return $iso;
}

sub _hhmm { return _strftime_tz("%H:%M", @_) }

# Value $i of an hourly or daily series
sub _at {
    my ($block, $key, $i) = @_;
    my $series = ($block // {})->{$key};
    return undef unless ref $series eq 'ARRAY' && defined $i && $i >= 0 && $i <= $#$series;
    return $series->[$i];
}

# Precipitation type as in data/json-schema.md: none, rain, snow or mixed
sub _type {
    my ($rain, $snow) = @_;
    my $isRain = defined $rain && looks_like_number($rain) && $rain > 0;
    my $isSnow = defined $snow && looks_like_number($snow) && $snow > 0;
    return $isRain && $isSnow ? 'mixed' : $isRain ? 'rain' : $isSnow ? 'snow' : 'none';
}

sub _description {
    my ($w4l, $isNight, $desc) = @_;
    return undef unless defined $w4l;
    $desc //= {};
    if ($w4l eq 'clear') {
        my $key = $isNight ? 'clear_night' : 'clear_day';
        return $desc->{$key} // ($isNight ? 'Clear' : 'Sunny');
    }
    return $desc->{$w4l} // $w4l;
}

sub _weather_code {
    my ($code, $cloudCover, $isNight, $opt, $isCurrent) = @_;
    my ($lox, $w4l) = wmo_to_w4l($code, $cloudCover, $isCurrent);
    $w4l //= 'no_data';      # missing value, e.g. fallback to best_match failed
    return {
        loxone      => $lox,
        weather4lox => $w4l,
        description => _description($w4l, $isNight, $opt->{descriptions}),
        image       => undef,
        metar       => ($opt->{metar} && defined $w4l) ? $opt->{metar}->($w4l) : undef,
    };
}

sub _wind {
    my ($dir, $speed, $gust, $opt) = @_;
    $dir = _num('%.0f', $dir);
    return {
        direction => $dir,
        cardinal  => ($opt->{cardinal} && defined $dir) ? $opt->{cardinal}->($dir) : undef,
        speed     => _num('%.1f', $speed),
        gust      => _num('%.1f', $gust),
    };
}

# Index of the hourly entry covering the hour before $now (Open-Meteo sums
# precipitation over the preceding hour) and of the first entry after $now.
sub _hour_index {
    my ($res, $now) = @_;
    my $times = ($res->{hourly} // {})->{time} // [];
    my ($past, $next);
    for my $i (0 .. $#$times) {
        if ($times->[$i] <= $now) { $past = $i } elsif (!defined $next) { $next = $i }
    }
    return ($past, $next);
}

##########################################################################
# Current conditions. Options: timezone, now (epoch), descriptions (hashref of
# weather_descriptions from lang-<xx>.json), cardinal and metar (coderefs).
sub current_data {
    my ($res, %opt) = @_;
    my $cur   = $res->{current} // {};
    my $daily = $res->{daily}   // {};
    my $tz    = $opt{timezone} // $res->{timezone};
    my $now   = $opt{now} // $cur->{time} // time();
    my ($past, $next) = _hour_index($res, $now);

    my $isNight    = (defined $cur->{is_day} && !$cur->{is_day}) ? 1 : undef;
    my $cloudCover = _num('%.0f', $cur->{cloud_cover});
    my $air        = _num('%.1f', $cur->{temperature_2m});
    my $feelsLike  = _num('%.1f', $cur->{apparent_temperature});

    # Precipitation of today up to now, from the hourly model data
    my ($rainToday, $snowToday) = (0, 0);
    my $todayStart = _at($daily, 'time', 0);
    my $times = ($res->{hourly} // {})->{time} // [];
    for my $i (0 .. $#$times) {
        next unless defined $todayStart && $times->[$i] > $todayStart && $times->[$i] <= $now;
        $rainToday += _at($res->{hourly}, 'precipitation', $i) // 0;
        $snowToday += _at($res->{hourly}, 'snowfall', $i) // 0;
    }

    return {
        time        => { datetime => _iso($cur->{time}, $tz), epoch => $cur->{time} },
        sunrise     => _hhmm(_at($daily, 'sunrise', 0), $tz),
        sunset      => _hhmm(_at($daily, 'sunset', 0), $tz),
        temperature => {
            air       => $air,
            feelsLike => $feelsLike,
            windChill => (defined $feelsLike && defined $air && $feelsLike < $air) ? $feelsLike : undef,
            heatIndex => (defined $feelsLike && defined $air && $feelsLike > $air) ? $feelsLike : undef,
        },
        humidity       => _num('%.0f', $cur->{relative_humidity_2m}),
        wind           => _wind($cur->{wind_direction_10m}, $cur->{wind_speed_10m}, $cur->{wind_gusts_10m}, \%opt),
        pressure       => _num('%.0f', $cur->{pressure_msl}),
        dewpoint       => _num('%.1f', $cur->{dew_point_2m}),
        visibility     => _num('%.2f', $cur->{visibility}, 0.001),
        solarRadiation => _num('%.1f', $cur->{shortwave_radiation}),
        uvIndex        => _num('%.0f', $cur->{uv_index}),
        # rain1hr/snow1hr: last full hour (hourly values are sums over the preceding hour)
        precipitation  => {
            rain1hr     => _num('%.1f', _at($res->{hourly}, 'precipitation', $past)),
            snow1hr     => _num('%.1f', _at($res->{hourly}, 'snowfall', $past)),
            probability => _num('%.0f', _at($res->{hourly}, 'precipitation_probability', $next)),
            type        => _type(($cur->{rain} // 0) + ($cur->{showers} // 0), $cur->{snowfall}),
            rainToday   => _num('%.1f', $rainToday),
            snowToday   => _num('%.1f', $snowToday),
        },
        weatherCode => _weather_code($cur->{weather_code}, $cloudCover, $isNight, \%opt, 1),
        cloudCover  => $cloudCover,
        isNight     => $isNight,
    };
}

##########################################################################
# Daily forecast, day 0 is today
sub daily_data {
    my ($res, %opt) = @_;
    my $d  = $res->{daily} // {};
    my $tz = $opt{timezone} // $res->{timezone};
    my @days;
    for my $i (0 .. $#{ $d->{time} // [] }) {
        my $cloudCover = _num('%.0f', _at($d, 'cloud_cover_mean', $i));
        my $gustMax    = _at($d, 'wind_gusts_10m_max', $i);
        my $dir        = _at($d, 'wind_direction_10m_dominant', $i);
        push @days, {
            day         => $i,
            time        => { datetime => _iso($d->{time}[$i], $tz), epoch => $d->{time}[$i] },
            sunrise     => _hhmm(_at($d, 'sunrise', $i), $tz),
            sunset      => _hhmm(_at($d, 'sunset', $i), $tz),
            temperature => {
                max => {
                    air       => _num('%.1f', _at($d, 'temperature_2m_max', $i)),
                    feelsLike => _num('%.1f', _at($d, 'apparent_temperature_max', $i)),
                    heatIndex => undef,
                },
                min => {
                    air       => _num('%.1f', _at($d, 'temperature_2m_min', $i)),
                    feelsLike => _num('%.1f', _at($d, 'apparent_temperature_min', $i)),
                    windChill => undef,
                },
            },
            # Open-Meteo has no average gust, the daily maximum is used for both
            wind => {
                avg => _wind($dir, _at($d, 'wind_speed_10m_mean', $i), $gustMax, \%opt),
                max => _wind($dir, _at($d, 'wind_speed_10m_max', $i),  $gustMax, \%opt),
            },
            humidity => {
                avg => _num('%.1f', _at($d, 'relative_humidity_2m_mean', $i)),
                max => _num('%.1f', _at($d, 'relative_humidity_2m_max', $i)),
                min => _num('%.1f', _at($d, 'relative_humidity_2m_min', $i)),
            },
            pressure      => _num('%.0f', _at($d, 'pressure_msl_mean', $i)),
            dewpoint      => _num('%.1f', _at($d, 'dew_point_2m_mean', $i)),
            precipitation => {
                probability => _num('%.0f', _at($d, 'precipitation_probability_max', $i)),
                rainHigh    => _num('%.1f', _at($d, 'precipitation_sum', $i)),
                snowHigh    => _num('%.1f', _at($d, 'snowfall_sum', $i)),
                duration    => _num('%.1f', _at($d, 'precipitation_hours', $i)),
                type        => _type((_at($d, 'rain_sum', $i) // 0) + (_at($d, 'showers_sum', $i) // 0),
                                     _at($d, 'snowfall_sum', $i)),
            },
            weatherCode => _weather_code(_at($d, 'weather_code', $i), $cloudCover, undef, \%opt),
            uvIndex     => _num('%.1f', _at($d, 'uv_index_max', $i)),
            visibility  => _num('%.2f', _at($d, 'visibility_mean', $i), 0.001),
            cloudCover  => $cloudCover,
        };
    }
    return \@days;
}

##########################################################################
# Hourly forecast, hour 1 is the first full hour after now
sub hourly_data {
    my ($res, %opt) = @_;
    my $h   = $res->{hourly} // {};
    my $tz  = $opt{timezone} // $res->{timezone};
    my $now = $opt{now} // time();
    my @hours;
    my $hour = 1;
    for my $i (0 .. $#{ $h->{time} // [] }) {
        my $epoch = $h->{time}[$i];
        next if $epoch <= $now;
        my $isNight    = (defined _at($h, 'is_day', $i) && !_at($h, 'is_day', $i)) ? 1 : undef;
        my $cloudCover = _num('%.0f', _at($h, 'cloud_cover', $i));
        # In Weather4Lox hour H means H..H+1 (like the daily values, which
        # cover their own day). Open-Meteo reports precipitation, its
        # probability, the precipitation part of weather_code, the gusts
        # (maximum), the radiation and the UV index (mean) for the PRECEDING
        # hour, so these come from the next entry (H+1 = H..H+1). Temperature,
        # wind speed, cloud cover etc. are instantaneous values and stay at H.
        # https://open-meteo.com/en/docs ("Preceding hour sum/probability/max/mean")
        my $n = $i + 1;
        push @hours, {
            hour        => $hour++,
            time        => { datetime => _iso($epoch, $tz), epoch => $epoch },
            temperature => {
                air       => _num('%.1f', _at($h, 'temperature_2m', $i)),
                feelsLike => _num('%.1f', _at($h, 'apparent_temperature', $i)),
                heatIndex => undef,
                windChill => undef,
            },
            humidity       => _num('%.0f', _at($h, 'relative_humidity_2m', $i)),
            wind           => _wind(_at($h, 'wind_direction_10m', $i), _at($h, 'wind_speed_10m', $i),
                                    _at($h, 'wind_gusts_10m', $n), \%opt),
            pressure       => _num('%.0f', _at($h, 'pressure_msl', $i)),
            dewpoint       => _num('%.1f', _at($h, 'dew_point_2m', $i)),
            visibility     => _num('%.2f', _at($h, 'visibility', $i), 0.001),
            solarRadiation => _num('%.1f', _at($h, 'shortwave_radiation', $n)),
            uvIndex        => _num('%.1f', _at($h, 'uv_index', $n)),
            precipitation  => {
                probability => _num('%.0f', _at($h, 'precipitation_probability', $n)),
                rainHigh    => _num('%.1f', _at($h, 'precipitation', $n)),
                snowHigh    => _num('%.1f', _at($h, 'snowfall', $n)),
                duration    => undef,
                type        => _type((_at($h, 'rain', $n) // 0) + (_at($h, 'showers', $n) // 0),
                                     _at($h, 'snowfall', $n)),
            },
            # weather code of H..H+1 (precipitation part), refined with the
            # cloud cover at the end of that hour
            weatherCode => _weather_code(_at($h, 'weather_code', $n) // _at($h, 'weather_code', $i),
                                         _num('%.0f', _at($h, 'cloud_cover', $n)) // $cloudCover,
                                         $isNight, \%opt),
            cloudCover  => $cloudCover,
            isNight     => $isNight,
        };
    }
    return \@hours;
}

1;
