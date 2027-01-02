package Weather4Lox::Input;

# Checks for values that come from a form, a URL, an online service or the
# configuration file, before they reach a command line, a file name or HTML.
# Pure functions without LoxBerry dependencies, see tests/input.t.

use strict;
use warnings;
use Exporter 'import';
use JSON::PP qw(decode_json);

our @EXPORT_OK = qw(is_interval interval_or safe_name html_escape js_attr location_results tempest_token);

# Same limit as the import in ConfigBackup.pm: up to one day in minutes.
use constant MAX_INTERVAL => 1440;

# True for an empty value (not set) or a whole number of minutes.
sub is_interval {
    my ($value) = @_;
    return 1 if !defined $value || $value eq '';
    return $value =~ /\A[0-9]{1,4}\z/ && $value <= MAX_INTERVAL ? 1 : 0;
}

# Interval in minutes; $default if the value is not set, 0 or invalid.
sub interval_or {
    my ($value, $default) = @_;
    return $default if !defined $value || $value eq '' || !is_interval($value);
    return $value > 0 ? $value + 0 : $default;
}

# Name of a theme, icon set, language or service. It must not contain
# anything with a meaning in a path, a URL or HTML.
sub safe_name {
    my ($value, $default) = @_;
    return $value if defined $value && $value =~ /\A[A-Za-z0-9][A-Za-z0-9_-]*\z/;
    return $default;
}

# Accept the token itself or a copied query parameter, but not a full URL.
sub tempest_token {
    my ($value) = @_;
    return undef if ref $value;
    $value //= '';
    $value =~ s/\A\s+|\s+\z//g;
    return '' if $value eq '';
    $value =~ s/\Atoken=//;
    return $value =~ /\A[A-Za-z0-9._~-]+={0,2}\z/ ? $value : undef;
}

sub html_escape {
    my ($text) = @_;
    $text //= '';
    my %entity = ('&' => '&amp;', '<' => '&lt;', '>' => '&gt;', '"' => '&quot;', "'" => '&#39;');
    $text =~ s/([&<>"'])/$entity{$1}/g;
    return $text;
}

# Text for a single-quoted JavaScript string inside an HTML attribute such as
# onClick="...". The browser decodes the HTML first, then runs the script.
sub js_attr {
    my ($text) = @_;
    $text //= '';
    $text =~ s/([\\'])/\\$1/g;
    $text =~ s/[\r\n\x{2028}\x{2029}]+/ /g;
    return html_escape($text);
}

# Nominatim returns an array on success, including an empty array for no matches.
sub location_results {
    my ($response) = @_;
    my $status = $response->status_line;
    return (undef, "Location search failed (HTTP $status).") unless $response->is_success;

    my $body = $response->decoded_content(charset => 'none');
    my $results = eval { decode_json($body // '') };
    return (undef, "Error parsing API response (HTTP $status).") if $@;
    return (undef, "Unexpected location results (HTTP $status).")
        if ref($results) ne 'ARRAY'
        || grep { ref($_) ne 'HASH' || (defined $_->{address} && ref($_->{address}) ne 'HASH') } @$results;

    return ($results, undef);
}

1;
