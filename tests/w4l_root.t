#!/usr/bin/perl
# Tests for the least-privilege root helper (sbin/w4l-root), its sudoers file and
# the callers. No test ever executes a valid root sub-command: valid commands are
# only run when the test is NOT root, where the helper must refuse with exit 77.

use strict;
use warnings;
use Test::More;
use FindBin;

my $root = "$FindBin::Bin/..";
my $helper = "$root/sbin/w4l-root";

sub read_file {
    my ($path) = @_;
    open(my $fh, '<', $path) or die "Cannot read $path: $!";
    local $/;
    return <$fh>;
}

# Runs the helper with the given arguments; returns (exit code, combined output).
sub run_helper {
    my @args = @_;
    open(my $fh, '-|') // die "fork: $!" or do {
        open(STDERR, '>&', \*STDOUT);
        exec('bash', $helper, @args) or die "exec: $!";
    };
    local $/;
    my $out = <$fh>;
    close $fh;
    return ($? >> 8, $out // '');
}

# Calls a pure function of the helper by sourcing it (main is not run then).
sub call_fn {
    my ($fn, @args) = @_;
    open(my $fh, '-|') // die "fork: $!" or do {
        open(STDERR, '>&', \*STDOUT);
        exec('bash', '-c', 'source "$1"; shift; fn=$1; shift; "$fn" "$@"', 'bash', $helper, $fn, @args)
            or die "exec: $!";
    };
    local $/;
    my $out = <$fh>;
    close $fh;
    return ($? >> 8, $out // '');
}

my @commands = qw(
    dnsmasq-conf-plugin dnsmasq-conf-standalone dnsmasq-conf-remove dnsmasq-install
    dnsmasq-enable-stop dnsmasq-restart dnsmasq-stop dnsmasq-purge
    resolvconf-unregister resolvconf-update apache-site-enable apache-site-disable apache-reload
);

# --- IPv4 validation ---------------------------------------------------------
for my $ip ('192.168.1.10', '10.0.0.1', '172.16.254.3', '223.255.255.255') {
    my ($rc) = call_fn('valid_ipv4', $ip);
    is($rc, 0, "valid_ipv4 accepts $ip");
}
my @bad = ('', '0.0.0.0', '127.0.0.1', '224.0.0.1', '256.1.1.1', '1.2.3', '1.2.3.4.5', '01.2.3.4',
    '1.2.3.04', '1.2.3.4 ', ' 1.2.3.4', "1.2.3.4\n", '1.2.3.4;id', '1.2.3.4/24', '$(id)', '`id`',
    'a.b.c.d', '1.2.3.-4', "1.2.3.4\nserver=8.8.8.8", '1.2.3.4#x', '::1', '192.168.1.10 --help');
for my $ip (@bad) {
    my ($rc) = call_fn('valid_ipv4', $ip);
    isnt($rc, 0, 'valid_ipv4 rejects ' . join('', map { ord($_) < 32 ? sprintf('\\x%02x', ord($_)) : $_ } split //, $ip));
}

# --- generated dnsmasq config --------------------------------------------------
my ($rc, $out) = call_fn('render_conf', '192.168.1.10', 'plugin');
is($out, "address=/weather.loxone.com/192.168.1.10\naddress=/weather-beta.loxone.com/192.168.1.10\n",
    'plugin mode config content');
($rc, $out) = call_fn('render_conf', '192.168.1.10', 'standalone');
is($out, "address=/weather.loxone.com/192.168.1.10\naddress=/weather-beta.loxone.com/192.168.1.10\n"
    . "# add cloudflare DNS servers\nserver=1.1.1.1\nserver=1.0.0.1\n", 'standalone mode config content');

# --- command line validation (all of these must fail before any action) ----------
for my $args ([], [''], ['sh'], ['rm'], ['-c'], ['dnsmasq-restart', 'extra'], ['apache-reload', '-f'],
    ['dnsmasq-conf-plugin'], ['dnsmasq-conf-plugin', 'x'], ['dnsmasq-conf-plugin', '1.2.3.4', 'extra'],
    ['dnsmasq-conf-standalone', '127.0.0.1'], ['dnsmasq-conf-standalone', '1.2.3.4;id'],
    ['DNSMASQ-RESTART'], ['dnsmasq-restart '], ['../dnsmasq-restart'], ['dnsmasq-conf-remove', '/etc/passwd'],
    ['apache-site-enable', 'default'], ['systemctl', 'stop', 'ssh'], ['dnsmasq-conf-plugin', '192.168.1.10', 'x']) {
    my ($code, $msg) = run_helper(@$args);
    is($code, 64, 'rejected with usage error: ' . join(' ', map { "'$_'" } @$args));
}

# Valid command lines must refuse to run without root (never executed as root here).
SKIP: {
    skip 'running as root: valid commands are not executed by tests', scalar(@commands) if $> == 0;
    for my $cmd (@commands) {
        my @args = $cmd =~ /^dnsmasq-conf-(?:plugin|standalone)$/ ? ($cmd, '192.168.1.10') : ($cmd);
        my ($code) = run_helper(@args);
        is($code, 77, "$cmd refuses without root");
    }
}

# --- static checks of the package ------------------------------------------------
my $sudoers = read_file("$root/sudoers/sudoers");
my @rules = grep { !/^\s*(#|$)/ } split /\n/, $sudoers;
is(scalar(@rules), 1, 'sudoers has exactly one rule');
like($rules[0], qr{^%loxberry ALL = NOPASSWD: REPLACELBHOMEDIR/sbin/plugins/weather4lox/w4l-root$},
    'sudoers allows only the root helper, without wildcards');
unlike($rules[0], qr{,|\*|ALL\s*$|/bin/|/usr/}, 'sudoers rule lists no generic commands');

my $cloudemu = read_file("$root/bin/cloudemu.sh");
my @sudo_lines = grep { /\bsudo\b/ && !/^\s*#/ } split /\n/, $cloudemu;
is(scalar(@sudo_lines), 1, 'cloudemu.sh calls sudo only once (inside W4L_ROOT)');
like($sudo_lines[0], qr/sudo -n "\$W4L_ROOT_BIN" "\$@"/, 'the single sudo call targets the helper');

my %known = map { $_ => 1 } @commands;
my @used = $cloudemu =~ /^\s*W4L_ROOT\s+([a-z-]+)/mg;
ok(scalar(@used) > 5, 'cloudemu.sh uses the helper');
my @unknown = grep { !$known{$_} } @used;
is_deeply(\@unknown, [], 'every helper sub-command used by cloudemu.sh is whitelisted');

for my $file ('webfrontend/htmlauth/index.cgi', 'webfrontend/htmlauth/config-backup.cgi') {
    unlike(read_file("$root/$file"), qr/\bsudo\b/, "$file does not call sudo");
}

my $postroot = read_file("$root/postroot.sh");
like($postroot, qr{install -o root -g root -m 0755 "\$W4L_SBIN_SRC" "\$W4L_SBIN_DIR/w4l-root"},
    'postroot installs the helper root-owned');
like($postroot, qr{W4L_SBIN_DIR="\$ARGV5/sbin/plugins/weather4lox"}, 'postroot target matches the sudoers path');
# LoxBerry runs postroot.sh after postupgrade.sh, so the helper is missing there.
like($postroot, qr{"Installing root helper w4l-root".*runuser -u loxberry -- "\$ARGV5/bin/plugins/\$ARGV3/cloudemu\.sh" enable}s,
    'postroot re-enables the emulator as loxberry after the helper is installed');
unlike(read_file("$root/postupgrade.sh"), qr{cloudemu\.sh"? enable}, 'postupgrade does not need the helper');
like(read_file("$root/uninstall/uninstall"), qr{sbin/plugins/REPLACELBPPLUGINDIR/w4l-root},
    'uninstall removes the helper');

# Root-run hooks must not execute loxberry-writable code as root.
my $daemon = read_file("$root/daemon/daemon");
my ($daemon_head) = $daemon =~ /\A(.*?)\nfi\n/s;
like($daemon_head, qr{if \[ "\$\(id -u\)" -eq 0 \]; then\s+exec /sbin/runuser -u loxberry -- /bin/bash "\$0" "\$\@"},
    'daemon drops root privileges before doing anything else');
unlike($daemon_head, qr{cloudemu|iniparser|\bcp\b|chown}, 'daemon does no work before dropping root');

my $uninstall = read_file("$root/uninstall/uninstall");
my @emu_calls = grep { /cloudemu\.sh"?\s+disable/ && !/^\s*#/ } split /\n/, $uninstall;
is(scalar(@emu_calls), 1, 'uninstall calls cloudemu.sh disable once');
like($emu_calls[0], qr{^\s*/sbin/runuser -u loxberry -- }, 'uninstall runs cloudemu.sh as loxberry');
ok(index($uninstall, 'cloudemu.sh" disable') < index($uninstall, 'rm -f "$LBHOMEDIR/sbin/plugins/REPLACELBPPLUGINDIR/w4l-root"'),
    'uninstall removes the helper only after disabling the emulator');

like($postroot, qr{find -P "\$W4L_LOGDIR".*-links 1.*-exec chown -h loxberry:loxberry}s,
    'postroot hands over old root-owned emulator log files without following symlinks');

done_testing();
