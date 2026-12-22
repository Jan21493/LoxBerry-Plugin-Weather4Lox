#!/usr/bin/perl
# apiCall() in grabber_utils.pl gives up on a server that does not answer after
# $apiTimeout seconds instead of LWP's default of 180 s. Only 127.0.0.1 is used.
use strict;
use warnings;
use Test::More;
use FindBin;
use IO::Socket::INET;
use LWP::UserAgent;
use HTTP::Response;
use JSON;
use Time::HiRes qw(time);

# grabber_utils.pl logs through the LoxBerry::Log functions of the grabber
our @log;
for my $level (qw(LOGDEB LOGINF LOGOK LOGWARN LOGERR LOGCRIT)) {
    no strict 'refs';
    *{"main::$level"} = sub { push @log, "$level @_" };
}
require "$FindBin::Bin/../bin/grabber_utils.pl";

is($main::apiTimeout, 30, 'default timeout is 30 s');

{
    my $seen;
    no warnings 'redefine';
    local *LWP::UserAgent::get = sub {
        $seen = $_[0]->timeout;
        return HTTP::Response->new(200, 'OK', [], '{"ok":1}');
    };
    my $res = apiCall(url => 'http://127.0.0.1:9/answer', info => 'stub', failok => 1);
    is($seen, 30, 'apiCall passes the timeout to LWP');
    is_deeply($res, { ok => 1 }, 'answer is decoded as before');
}

# A server that accepts the connection but never answers
my $srv = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 5, ReuseAddr => 1)
    or die "listen: $!";
my $port = $srv->sockport;
{
    local $main::apiTimeout = 2;
    @log = ();
    my $t0  = time;
    my $res = apiCall(url => "http://127.0.0.1:$port/hang", info => 'hanging service', failok => 1);
    my $dt  = time - $t0;
    ok(!defined $res, 'hanging service: undef with failok');
    cmp_ok($dt, '>=', 1.5, 'waited for the timeout');
    cmp_ok($dt, '<', 15, 'gave up after the timeout, not after 180 s');
    ok((grep { /^LOGWARN Failed to fetch data for hanging service/ } @log), 'warning logged');
}

done_testing;
