#!/usr/bin/perl
# Which dnsmasq is removed when the cloud emulator is disabled? Runs the real
# bin/cloudemu.sh against a stand-in for the root helper; the system is not touched.
use strict;
use warnings;
use FindBin;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Test::More;

my $root = tempdir(CLEANUP => 1);
my $home = "$root/home";
my $conf = "$root/dnsmasq.d/weather4lox.conf";
my $main = "$root/dnsmasq.conf";
my $bin  = "$root/bin";

sub put {
    my ($file, $content, $mode) = @_;
    (my $dir = $file) =~ s{/[^/]*$}{};
    make_path($dir);
    open(my $fh, '>', $file) or die "$file: $!";
    print $fh $content;
    close($fh);
    chmod($mode, $file) if $mode;
}

sub plugins {
    put("$home/data/system/plugindatabase.json", join("\n", map { qq{"title" : "$_"} } 'Weather 4 Loxone', @_) . "\n");
}

# Programs and LoxBerry parts used by the script
put("$bin/$_", "#!/bin/sh\nexit 0\n", 0755) for qw(ping systemctl resolvconf);
put("$bin/sudo", qq{#!/bin/sh\nshift\nexec "\$@"\n}, 0755);
put("$home/libs/bashlib/loxberry_log.sh", <<'SH');
declare -A ARRLOGS
loadvariables() { :; }
WRITE() { echo "$*"; }
for level in LOGDEB LOGINF LOGOK LOGWARN LOGERR; do eval "$level() { echo \"$level \$*\"; }"; done
SH
put("$home/bin/plugins/weather4lox/ownip.pl", "print '192.168.1.10';\n");
put("$home/bin/plugins/weather4lox/weather4lox_log_bridge.pl",
    qq{print join("\\t", '$root/emulator.log', 7, 1, 6, '1.0'), "\\n" if \$ARGV[0] eq 'start';\n});
make_path("$home/config/plugins/weather4lox", "$home/log/plugins/weather4lox", "$root/dnsmasq.d");
put("$home/sbin/plugins/weather4lox/w4l-root", <<"SH", 0755);
#!/bin/sh
echo "\$1" >> "$root/actions"
case "\$1" in
    dnsmasq-install) printf '#!/bin/sh\\n' > "$bin/dnsmasq"; chmod 755 "$bin/dnsmasq" ;;
    dnsmasq-purge) rm -f "$bin/dnsmasq" ;;
    dnsmasq-conf-remove) rm -f "$conf" ;;
    dnsmasq-conf-*) echo "\$2" > "$conf" ;;
esac
SH

# Only the paths of the system are replaced in the script.
open(my $in, '<', "$FindBin::Bin/../bin/cloudemu.sh") or die $!;
my $script = do { local $/; <$in> };
close($in);
$script =~ s/\r\n/\n/g;
$script =~ s{^\. /etc/environment$}{:}m or die 'environment not found';
$script =~ s{^PATH=".*"$}{PATH="$bin:/usr/bin:/bin"}m or die 'PATH not found';
$script =~ s{/etc/dnsmasq\.}{$root/dnsmasq.}g;
$script =~ s{command -v dnsmasq}{test -x "$bin/dnsmasq"}g;
put("$home/bin/plugins/weather4lox/cloudemu.sh", $script, 0755);

@ENV{qw(LBHOMEDIR LBPLOG LBPCONFIG LBSDATA)} = ($home, "$home/log/plugins", "$home/config/plugins", "$home/data/system");

# Runs the script and returns the root actions for dnsmasq.
my $output;
sub emulator {
    my @args = @_;
    unlink("$root/actions");
    $output = `bash "$home/bin/plugins/weather4lox/cloudemu.sh" @args 2>&1`;
    is($?, 0, "@args succeeds") or diag($output);
    open(my $fh, '<', "$root/actions") or return '';
    return join(' ', grep { /^dnsmasq/ } map { chomp; $_ } <$fh>);
}

sub own_dnsmasq { put("$bin/dnsmasq", "#!/bin/sh\n", 0755) }

my $kept    = 'dnsmasq-conf-remove dnsmasq-restart';
my $removed = 'dnsmasq-conf-remove dnsmasq-stop dnsmasq-purge';
# What Debian installs
put($main, "# Configuration file for dnsmasq.\n#\n#port=5353\n\n  # indented comment\n");
put("$root/dnsmasq.d/README", "# All files in this directory will be read by dnsmasq\n");

plugins();
own_dnsmasq();
is(emulator('disable'), '', 'emulator never enabled: dnsmasq is not touched');
is(emulator('disable', '--remove-dnsmasq'), '', 'not even if the settings page sends "remove"');
ok(-e "$bin/dnsmasq", 'dnsmasq is still installed');

# Only the emulator uses dnsmasq
unlink("$bin/dnsmasq");
like(emulator('enable'), qr/dnsmasq-install/, 'dnsmasq is installed for the emulator');
emulator('enable');    # e.g. after a plugin update or a restart
is(emulator('dnsmasq-entries'), '', 'listing the settings needs no root action');
is($output, '', 'comments and the emulator configuration are no other settings');
is(emulator('disable'), $removed, 'no other settings: dnsmasq is removed');
ok(!-e "$bin/dnsmasq", 'dnsmasq is gone');
emulator('enable');
is(emulator('disable', '--keep-dnsmasq'), $kept, 'the user keeps dnsmasq');

# dnsmasq is used for something else, no matter who installed it and when
my %other = ($main => "#port=5353\n  dhcp-range=192.168.1.50,192.168.1.90\n",
             "$root/dnsmasq.d/dhcp.conf" => "# my DHCP server\ndhcp-range=192.168.1.50,192.168.1.90\n");
for my $file (sort keys %other) {
    my $before = -e $file ? do { local (@ARGV, $/) = $file; <> } : undef;
    emulator('enable');
    put($file, $other{$file});
    emulator('dnsmasq-entries');
    is($output, "$file: dhcp-range=192.168.1.50,192.168.1.90\n", 'other settings are listed');
    is(emulator('disable'), $kept, 'other settings: dnsmasq is kept');
    like($output, qr/dhcp-range/, 'the settings are in the log');
    like($output, qr/^<WARNING> The dnsmasq service is kept/m, 'hint for the uninstallation');
    ok(-e "$bin/dnsmasq" && !-e $conf, 'only the emulator configuration is gone');
    emulator('enable');
    is(emulator('disable', '--remove-dnsmasq'), $removed, 'the user removes dnsmasq');
    defined $before ? put($file, $before) : unlink($file);
}
emulator('enable');
put("$root/dnsmasq.d/$_", "dhcp-range=192.168.1.50,192.168.1.90\n") for qw(dhcp.conf.dpkg-old dhcp.conf~);
is(emulator('disable'), $removed, 'files that dnsmasq does not read are ignored');

own_dnsmasq();
plugins('DNSmasq');
is(emulator('enable'), 'dnsmasq-conf-plugin dnsmasq-restart', 'DNSmasq plugin: enable as before');
is(emulator('disable'), $kept, 'DNSmasq plugin: disable as before');
ok(-e "$bin/dnsmasq", 'DNSmasq plugin: dnsmasq is kept');

done_testing();
