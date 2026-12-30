#!/usr/bin/perl
# Runs geolocation.cgi and mslocation.cgi with stubbed LoxBerry modules and a stubbed
# answer of Nominatim. Names have to arrive in the page as valid UTF-8, next to the
# language strings, which are UTF-8 bytes.
use strict;
use warnings;
use Test::More;
use Encode qw(decode encode_utf8 FB_CROAK);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP qw(encode_json);
use utf8;

my $root = "$FindBin::Bin/..";
my $dir  = tempdir(CLEANUP => 1);
make_path("$dir/sdk/LoxBerry", "$dir/sdk/LWP");
binmode($_, ':encoding(UTF-8)') for Test::More->builder->output, Test::More->builder->failure_output;

sub fixture {
    my ($path, $contents) = @_;
    open(my $fh, '>:raw', $path) or die "$path: $!";
    print {$fh} $contents;
    close($fh) or die "$path: $!";
}

fixture("$dir/sdk/LoxBerry/System.pm", encode_utf8(<<'PERL'));
package LoxBerry::System;
use Exporter 'import';
our @EXPORT = qw($lbpbindir $lbptemplatedir lblanguage);
our $lbpbindir = $ENV{W4L_TEST_BIN};
our $lbptemplatedir = $ENV{W4L_TEST_TEMPLATES};
sub lblanguage { 'de' }
sub readlanguage { ('SETTINGS.BUTTON_APPLY' => 'Übernehmen', 'SETTINGS.HINT_NO_SEARCH_RESULTS' => 'Nichts gefunden') }
sub get_miniservers { (1 => { Name => 'Büro', Location => 'Mödling', Latitude => 48.08, Longitude => 16.28 }) }
1;
PERL
fixture("$dir/sdk/LoxBerry/Web.pm", <<'PERL');
package LoxBerry::Web;
use HTML::Template;
sub head { print "Content-Type: text/html; charset=utf-8\n\n" }
sub foot {}
1;
PERL
fixture("$dir/sdk/LWP/UserAgent.pm", <<'PERL');
package LWP::UserAgent;
use HTTP::Response;
$INC{'LWP/UserAgent.pm'} = __FILE__;
sub new { bless {}, shift }
sub agent {}
sub default_header {}
sub get {
    open(my $fh, '<:raw', "$ENV{W4L_TEST_DIR}/answer.json") or die $!;
    local $/;
    return HTTP::Response->new(200, 'OK', ['Content-Type' => 'application/json; charset=utf-8'], <$fh>);
}
1;
PERL
local @ENV{qw(W4L_TEST_BIN W4L_TEST_TEMPLATES W4L_TEST_DIR REQUEST_METHOD)} = ("$root/bin", "$root/templates", $dir, 'GET');

# Returns the page as text, undef if it is not valid UTF-8
sub page {
    my ($script, $query, @places) = @_;
    fixture("$dir/answer.json", encode_json(\@places));
    local $ENV{QUERY_STRING} = $query;
    open(my $pipe, '-|', $^X, "-I$dir/sdk", "$root/webfrontend/htmlauth/$script") or die $!;
    binmode($pipe);
    my $bytes = do { local $/; <$pipe> };
    close($pipe);
    is($?, 0, "$script runs");
    return eval { decode('UTF-8', $bytes, FB_CROAK) };
}

sub place {
    my ($city, $country) = @_;
    return { lat => '46.61', lon => '13.85', display_name => "$city, $country", address => { city => $city, country => $country } };
}

for my $case (['Villach', 'Österreich'], ['Zürich', 'Schweiz'], ['Łódź', 'Polen'], ['Kärntner Straße', 'Česko'], ['Wien', 'Austria']) {
    my ($city, $country) = @$case;
    my $page = page('geolocation.cgi', 'service=server&search=x', place($city, $country));
    ok(defined $page, "$city, $country: the page is valid UTF-8");
    $page //= '';
    like($page, qr/<td>\Q$city, $country\E<\/td>/, 'the result is readable');
    like($page, qr/getElementById\('city'\)\.value = '\Q$city\E'/, 'the city is taken over');
    like($page, qr/getElementById\('country'\)\.value = '\Q$country\E'/, 'the country is taken over');
    like($page, qr/Übernehmen/, 'the language string is readable');
}

for my $country ('Österreich', 'Česko', 'Austria') {
    my $page = page('mslocation.cgi', 'service=server', place('Mödling', $country));
    ok(defined $page, "Miniserver, $country: the page is valid UTF-8");
    $page //= '';
    like($page, qr/Büro, Mödling, \Q$country\E,/, 'the location of the Miniserver is readable');
    like($page, qr/getElementById\('country'\)\.value = '\Q$country\E'/, 'the country is taken over');
}

done_testing();
