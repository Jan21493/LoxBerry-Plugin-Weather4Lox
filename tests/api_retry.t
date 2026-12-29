#!/usr/bin/perl
# apiCall() in grabber_utils.pl tries again if the service is overloaded, but only
# for grabbers that ask for it. The answers are stubbed and nothing really sleeps.
use strict;
use warnings;
our @slept;
BEGIN { *CORE::GLOBAL::sleep = sub { push @slept, $_[0]; return $_[0] } }
use Test::More;
use FindBin;
use LWP::UserAgent;
use HTTP::Response;
use JSON;

our @log;
for my $level (qw(LOGDEB LOGINF LOGOK LOGWARN LOGERR LOGCRIT)) {
    no strict 'refs';
    *{"main::$level"} = sub { push @log, "$level @_" };
}
require "$FindBin::Bin/../bin/grabber_utils.pl";

my @codes;
my $calls;
{
    no warnings 'redefine';
    *LWP::UserAgent::get = sub {
        my $code = $codes[$calls++] // die 'too many calls';
        return HTTP::Response->new($code, 'Status', [], $code == 200 ? '{"ok":1}' : '{"error":true}');
    };
}
sub call {
    my ($codes, %options) = @_;
    @codes = @$codes;
    $calls = 0;
    @slept = @log = ();
    return apiCall(url => 'http://127.0.0.1:9/', info => 'stub', failok => 1, %options);
}

is_deeply(call([200], retry => 1), { ok => 1 }, '200: answer');
is($calls, 1, '200: one call');
is(@slept, 0, '200: no wait');

for my $code (502, 503, 504) {
    is_deeply(call([$code, 200], retry => 1), { ok => 1 }, "$code, then 200: answer");
    is(@slept, 1, "$code, then 200: waited once");
    cmp_ok($slept[0], '>=', 5, 'at least 5 s');
    cmp_ok($slept[0], '<', 10, 'less than 10 s');
    ok(!(grep { /^LOG(?:WARN|ERR|CRIT)/ } @log), 'no warning if a later attempt works');
}

is_deeply(call([503, 503, 200], retry => 1), { ok => 1 }, 'third attempt works');
is(@slept, 2, 'waited twice');
cmp_ok($slept[1], '>=', 15, 'the second time at least 15 s');
cmp_ok($slept[1], '<', 20, 'less than 20 s');

is(call([503, 503, 503], retry => 1), undef, 'still overloaded: undef with failok');
is($calls, 3, 'gives up after three calls');
ok((grep { /^LOGWARN Failed to fetch data for stub! Status: 503/ } @log), 'warning logged');

is(call([503, 404], retry => 1), undef, '503, then 404: undef');
is($calls, 2, 'the new error is not repeated');

for my $code (400, 401, 404, 429, 500) {
    is(call([$code], retry => 1), undef, "$code: undef");
    is($calls, 1, "$code: not repeated");
}
is(call([503]), undef, 'without retry: undef');
is($calls, 1, 'without retry: one call as before');

# Every request of the forecast and air quality grabbers has to use it
for my $grabber (qw(grabber_openmeteo.pl grabber_openmeteo_airquality.pl)) {
    open my $fh, '<', "$FindBin::Bin/../bin/$grabber" or die "$grabber: $!";
    my $source = do { local $/; <$fh> };
    my @requests = $source =~ /apiCall\((.*?)\n\s*\);/sg;
    ok(scalar @requests, "$grabber: requests found");
    is((scalar grep { !/^\s*retry\s*=>\s*1,/m } @requests), 0, "$grabber: tries again");
}

done_testing;
