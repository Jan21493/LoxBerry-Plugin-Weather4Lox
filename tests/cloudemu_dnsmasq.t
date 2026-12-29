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
my $keep = "$home/config/plugins/weather4lox/dnsmasq_keep";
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
WRITE() { :; }
for level in LOGDEB LOGINF LOGOK LOGWARN; do eval "$level() { :; }"; done
LOGERR() { echo "ERROR: $*"; }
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
$script =~ s{/etc/dnsmasq\.d/}{$root/dnsmasq.d/}g;
$script =~ s{command -v dnsmasq}{test -x "$bin/dnsmasq"}g;
put("$home/bin/plugins/weather4lox/cloudemu.sh", $script, 0755);

@ENV{qw(LBHOMEDIR LBPLOG LBPCONFIG LBSDATA)} = ($home, "$home/log/plugins", "$home/config/plugins", "$home/data/system");

# Runs the script and returns the root actions for dnsmasq.
sub emulator {
    unlink("$root/actions");
    my $out = `bash "$home/bin/plugins/weather4lox/cloudemu.sh" $_[0] 2>&1`;
    is($?, 0, "$_[0] succeeds") or diag($out);
    open(my $fh, '<', "$root/actions") or return '';
    return join(' ', grep { /^dnsmasq/ } map { chomp; $_ } <$fh>);
}

sub own_dnsmasq { put("$bin/dnsmasq", "#!/bin/sh\n", 0755) }

plugins();
own_dnsmasq();
is(emulator('disable'), '', 'emulator never enabled: own dnsmasq is not touched');
ok(-e "$bin/dnsmasq", 'own dnsmasq is still installed');

unlike(emulator('enable'), qr/dnsmasq-install/, 'own dnsmasq is used');
ok(-e $conf, 'emulator is configured');
emulator('enable');    # e.g. after a plugin update or a restart
is(emulator('disable'), 'dnsmasq-conf-remove dnsmasq-restart', 'own dnsmasq: only the configuration is removed');
ok(-e "$bin/dnsmasq" && !-e $conf, 'own dnsmasq is kept without the emulator configuration');
ok(!-e $keep, 'marker is removed');

unlink("$bin/dnsmasq");
like(emulator('enable'), qr/dnsmasq-install/, 'dnsmasq is installed for the emulator');
emulator('enable');
like(emulator('disable'), qr/dnsmasq-conf-remove dnsmasq-stop dnsmasq-purge/, 'dnsmasq of the emulator is removed');
ok(!-e "$bin/dnsmasq", 'dnsmasq of the emulator is gone');

own_dnsmasq();
emulator('enable');
unlink("$bin/dnsmasq");    # the user removes the own dnsmasq while the emulator is enabled
emulator('enable');
like(emulator('disable'), qr/dnsmasq-purge/, 'dnsmasq installed again by the emulator is removed');

own_dnsmasq();
put($conf, "192.168.1.10\n");    # enabled by an older version, origin of dnsmasq unknown
like(emulator('disable'), qr/dnsmasq-purge/, 'enabled by an older version: as before');

own_dnsmasq();
plugins('DNSmasq');
is(emulator('enable'), 'dnsmasq-conf-plugin dnsmasq-restart', 'DNSmasq plugin: enable as before');
is(emulator('disable'), 'dnsmasq-conf-remove dnsmasq-restart', 'DNSmasq plugin: disable as before');
ok(-e "$bin/dnsmasq", 'DNSmasq plugin: dnsmasq is kept');

done_testing();
