#!/usr/bin/perl

# All selected values are queued and sent via UDP at the end of datatoloxone.pl. This test sends the queue to a local
# UDP socket and checks that every packet fits into one Ethernet frame and that no value is lost or divided.

use strict;
use warnings;
use utf8;
use Test::More;
use FindBin;
use IO::Select;
use IO::Socket;
use IO::Socket::INET;
use Encode qw(encode_utf8 decode FB_CROAK);

use constant MAX_PAYLOAD => 1472;    # MTU 1500 - 20 bytes IP header - 8 bytes UDP header

open(my $sourceFile, '<:encoding(UTF-8)', "$FindBin::Bin/../bin/datatoloxone.pl") or die $!;
my $source = do { local $/; <$sourceFile> };
close($sourceFile) or die $!;

our ($sendUDPqueue, $pcfg, $udpport);
my @errors;
sub LOGINF ($) { }
sub LOGDEB ($) { }
sub LOGOK ($)  { }
sub LOGERR ($) { push @errors, $_[0] }

{
    package UdpTestConfig;
    sub param { return 1 }
}
$pcfg = bless {}, 'UdpTestConfig';
{
    no warnings 'once';
    *LoxBerry::System::get_miniservers = sub { return (1 => { IPAddress => '127.0.0.1', Name => 'Test' }) };
}

for my $function (qw(udpPackets sendUDP)) {
    my ($body) = $source =~ /^(sub $function \{.*?^\})/ms;
    if (!defined $body) {
        fail("$function exists");
        next;
    }
    eval $body;
    die $@ if $@;
}

my $receiver = IO::Socket::INET->new(Proto => 'udp', LocalAddr => '127.0.0.1', LocalPort => 0) or die "No UDP socket: $!";
$receiver->setsockopt(SOL_SOCKET, SO_RCVBUF, 1024 * 1024);
$udpport = $receiver->sockport;

# Send the queue and return the received packets
sub transfer {
    ($sendUDPqueue) = @_;
    @errors = ();
    my $ok = eval { sendUDP(); 1 };
    diag("sendUDP died: $@") if !$ok;
    ok($ok, 'sendUDP returns');
    my ($select, @packets) = (IO::Select->new($receiver));
    while ($select->can_read(0.3)) {
        defined $receiver->recv(my $packet, 65535) or die "recv: $!";
        push @packets, $packet;
    }
    return @packets;
}

# The names that datatoloxone.pl sends for the current values, 8 days, 48 hours and 8 periods. The value 0 is the
# shortest one, so the real queue is longer.
my @names;
my %count = (cur => [''], dfc => [0 .. 7], hfc => [1 .. 48], nxh => [4, 8, 12, 16, 24, 32, 40, 48]);
for my $prefix (qw(cur dfc hfc nxh)) {
    my $group = $prefix eq 'cur' ? '"cur"' : qr/"$prefix\$\{(?:per|p)\}"/;
    my @parts = $source =~ /^\s*sendToLox\(.*, $group, ("\w+"(?:, "\w+")*)\);/mg;
    cmp_ok(scalar @parts, '>', 7, scalar(@parts) . " values found for $prefix");
    for my $n (@{ $count{$prefix} }) {
        push @names, map { join('_', "$prefix$n", /"(\w+)"/g) } @parts;
    }
}

subtest 'all values selected' => sub {
    my $queue = join('', map { "$_\@0; " } @names);
    note(scalar(@names) . ' values, ' . length($queue) . ' bytes');
    my @packets = transfer($queue);
    is_deeply(\@errors, [], 'no error is logged');
    is(scalar(grep { length($_) > MAX_PAYLOAD } @packets), 0, 'no packet has to be fragmented');
    is(join('', @packets), $queue, 'all values arrive in the same order');
    is(scalar(grep { !/^\w+\@.*; \z/s } @packets), 0, 'each packet starts with a name and ends with a complete value');
    is($sendUDPqueue, '', 'queue is empty afterwards');
};

subtest 'long texts, queue above the UDP limit' => sub {
    my $queue = join('', map { "$_\@Bewölkt; später Regen 🌧; " } @names);
    cmp_ok(length(encode_utf8($queue)), '>', 65507, 'queue does not fit into a single UDP packet');
    my @packets = transfer($queue);
    is_deeply(\@errors, [], 'no error is logged');
    is(scalar(grep { length($_) > MAX_PAYLOAD } @packets), 0, 'no packet has to be fragmented');
    is(scalar(grep { !defined eval { decode('UTF-8', my $copy = $_, FB_CROAK) } } @packets), 0, 'no character is divided');
    is(scalar(grep { !/^\w+\@/ } @packets), 0, 'a text with a semicolon is not divided');
    is(join('', @packets), encode_utf8($queue), 'all values arrive in the same order');
};

subtest 'few values' => sub {
    my @packets = transfer('cur_tt@20.5; cur_hu@55; ');
    is_deeply(\@packets, ['cur_tt@20.5; cur_hu@55; '], 'still one packet with the same content');
};

subtest 'nothing selected' => sub {
    is_deeply([transfer('')], [], 'no packet is sent');
    is_deeply([transfer(undef)], [], 'no packet is sent without a queue');
};

subtest 'UDP socket cannot be opened' => sub {
    no warnings 'redefine';
    local *IO::Socket::INET::new = sub { $! = 101; return undef };
    is_deeply([transfer('cur_tt@20.5; ')], [], 'no packet is sent');
    is(scalar(@errors), 1, 'the error is logged and the script goes on');
};

done_testing();
