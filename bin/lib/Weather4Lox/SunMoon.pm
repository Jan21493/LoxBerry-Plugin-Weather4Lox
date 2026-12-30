package Weather4Lox::SunMoon;

# Sunrise, sunset and moon for sources that do not provide them.
#
# Licensed under the Apache License, Version 2.0

use strict;
use warnings;
use POSIX qw(floor);
use Time::Local qw(timegm);
use Exporter 'import';

our @EXPORT_OK = qw(sun_times moon_data);

# Sunrise and sunset as epoch for a local date (YYYY-MM-DD) and a position (sunrise equation, accuracy of a few minutes).
# Returns (undef, undef) during polar night or midnight sun.
my %cache;
sub sun_times {
    my ($date, $latitude, $longitude) = @_;
    return (undef, undef) unless defined $date && $date =~ /^(\d{4})-(\d{2})-(\d{2})$/ && defined $latitude && defined $longitude;
    my ($year, $month, $day) = ($1, $2, $3);
    return @{ $cache{"$date $latitude $longitude"} //= do {
        my @result = (undef, undef);
        my $rad = atan2(1, 1) / 45;
        my $jd  = timegm(0, 0, 12, $day, $month - 1, $year) / 86400 + 2440587.5;
        my $n   = floor($jd - 2451545.0 + 0.5);
        my $js  = $n - $longitude / 360;
        my $m   = _mod360(357.5291 + 0.98560028 * $js);
        my $c   = 1.9148 * sin($m * $rad) + 0.02 * sin(2 * $m * $rad) + 0.0003 * sin(3 * $m * $rad);
        my $l   = _mod360($m + $c + 180 + 102.9372);
        my $jt  = 2451545.0 + $js + 0.0053 * sin($m * $rad) - 0.0069 * sin(2 * $l * $rad);
        my $dec = _asin(sin($l * $rad) * sin(23.4397 * $rad));
        my $cosw = (sin(-0.833 * $rad) - sin($latitude * $rad) * sin($dec)) / (cos($latitude * $rad) * cos($dec));
        if ($cosw >= -1 && $cosw <= 1) {
            my $w = atan2(sqrt(1 - $cosw * $cosw), $cosw) / $rad;
            @result = map { int((($_ - 2440587.5) * 86400) + 0.5) } ($jt - $w / 360, $jt + $w / 360);
        }
        \@result;
    } };
}

sub _mod360 {
    my ($x) = @_;
    return $x - 360 * floor($x / 360);
}

sub _asin {
    my ($x) = @_;
    return atan2($x, sqrt(1 - $x * $x));
}

# Moon at a time (epoch), same structure as in the forecasts
sub moon_data {
    my ($epoch, $decimals) = @_;
    require Astro::MoonPhase;
    my ($phase, $illumination, $age) = (Astro::MoonPhase::phase($epoch))[0, 1, 2];
    return {
        age       => sprintf("%.${decimals}f", $age) + 0,                   # moon age in days
        percent   => sprintf("%.${decimals}f", $illumination * 100) + 0,    # moon illumination in percent
        phase     => sprintf("%.${decimals}f", $phase * 100) + 0,           # 0% = new moon, 50% = full moon
        direction => $age < 29.53 / 2 ? 'waxing' : 'waning',
    };
}

1;
