#!/usr/bin/perl
# Weather descriptions from lang-<xx>.json reach the JSON files (current, daily,
# hourly) for the themes encoded exactly once. readJsonFile() returns character
# strings and writeJsonFile() encodes to UTF-8 itself, so the grabbers must not
# call encode_utf8() on them first (umlauts came out garbled in the themes).
use strict;
use warnings;
use Test::More;
use FindBin;
use File::Temp qw(tempdir);
use JSON::PP;
use JSON::XS ();

our @log;
for my $level (qw(LOGDEB LOGINF LOGOK LOGWARN LOGERR LOGCRIT)) {
    no strict 'refs';
    *{"main::$level"} = sub { push @log, "$level @_" };
}
require "$FindBin::Bin/../bin/grabber_utils.pl";

sub read_raw {
    my ($path) = @_;
    open(my $fh, '<:raw', $path) or die "Cannot read $path: $!";
    local $/;
    return <$fh>;
}

# Read the language file the way the grabbers do
my $decoder = JSON::XS->new->utf8->boolean_values(JSON::PP::false, JSON::PP::true);
my $de = main::readJsonFile("$FindBin::Bin/../webfrontend/html", 'lang-de', $decoder);
my $cs = main::readJsonFile("$FindBin::Bin/../webfrontend/html", 'lang-cs', $decoder);
is($de->{weather_descriptions}{cloudy}, "Bew\x{f6}lkt", 'lang-de read as characters');

# Write it the way the grabbers do and read it back the way a browser does
my $dir = tempdir(CLEANUP => 1);
main::writeJsonFile($dir, 'current', { weatherCode => { description => $de->{weather_descriptions}{cloudy} } });
my $bytes = read_raw("$dir/current.json");
like($bytes, qr/Bew\xC3\xB6lkt/, 'umlaut written as UTF-8 once');
unlike($bytes, qr/\xC3\x83/, 'no double encoding');
is(JSON::PP->new->utf8->decode($bytes)->{weatherCode}{description}, "Bew\x{f6}lkt", 'a browser decodes it back to the original text');

my @nonAscii = grep { /[^\x00-\x7f]/ } values %{ $cs->{weather_descriptions} };
ok(@nonAscii > 0, 'lang-cs has descriptions with diacritics');
main::writeJsonFile($dir, 'daily', { d => [ @nonAscii ] });
is_deeply(JSON::PP->new->utf8->decode(read_raw("$dir/daily.json"))->{d}, \@nonAscii, 'Czech descriptions survive');

# The grabbers pass the descriptions on unchanged
for my $g (qw(openmeteo brightsky wetteronline wttrin)) {
    my $src = read_raw("$FindBin::Bin/../bin/grabber_$g.pl");
    unlike($src, qr/encode_utf8\(\s*\$langData->\{weather_descriptions\}/,
           "grabber_$g.pl does not encode descriptions before writeJsonFile");
}

done_testing();
