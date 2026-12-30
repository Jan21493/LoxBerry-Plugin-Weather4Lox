use strict;
use warnings;
use Test::More;

# Settings page of the cloud emulator: is the user asked about dnsmasq, and is the
# answer passed on? The LoxBerry modules and cloudemu.sh are replaced by stubs. What
# cloudemu.sh does with it is tested in cloudemu_dnsmasq.t.

use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open2;

my $root   = "$FindBin::Bin/..";
my $dir    = tempdir(CLEANUP => 1);
my $config = "$dir/weather4lox.cfg";
make_path("$dir/sdk/LoxBerry", "$dir/bin", "$dir/dnsmasq.d");
symlink("$root/bin/lib", "$dir/bin/lib") or die $!;

sub fixture {
    my ($path, $contents) = @_;
    open my $fh, '>:raw', $path or die "$path: $!";
    print {$fh} $contents;
    close $fh or die "$path: $!";
}

fixture("$dir/sdk/LoxBerry/System.pm", <<'PERL');
package LoxBerry::System;
use Exporter 'import';
our @EXPORT = qw($lbhomedir $lbpconfigdir $lbphtmldir $lbplogdir $lbpbindir $lbpplugindir $lbptemplatedir);
our $lbhomedir = our $lbpconfigdir = our $lbphtmldir = our $lbplogdir = $ENV{LOX_TEST_HOME};
our $lbpbindir = "$lbhomedir/bin";
our $lbpplugindir = 'weather4lox';
our $lbptemplatedir = $ENV{LOX_TEST_TEMPLATES};
sub pluginversion { 'test' }
sub lbversion { '4.0.0' }
sub get_miniservers { () }
sub get_localip { '192.168.1.10' }
sub plugindata { $ENV{LOX_TEST_DNSMASQ_PLUGIN} ? { PLUGINDB_TITLE => 'DNSmasq' } : undef }
sub readlanguage {
    my %lang;
    open my $fh, '<:raw', "$lbptemplatedir/lang/language_en.ini" or die $!;
    my $section;
    while (<$fh>) {
        $section = $1 if /^\[(.+)\]/;
        $lang{"$section.$1"} = $2 if /^(\w+)="(.*)"$/;
    }
    $_[0]->param(%lang) if ref $_[0];
    return %lang;
}
1;
PERL
fixture("$dir/sdk/LoxBerry/Web.pm", <<'PERL');
package LoxBerry::Web;
use HTML::Template;
use Exporter 'import';
our @EXPORT = qw(mslist_select_html);
sub mslist_select_html { '' }
sub lbheader {}
sub lbfooter {}
1;
PERL
fixture("$dir/sdk/LoxBerry/Log.pm", <<'PERL');
package LoxBerry::Log;
use Exporter 'import';
our @EXPORT = qw(LOGOK LOGINF LOGDEB LOGWARN LOGCRIT);
sub LOGOK ($) {}
sub LOGINF ($) {}
sub LOGDEB ($) {}
sub LOGWARN ($) {}
sub LOGCRIT ($) {}
1;
PERL

local $ENV{LOX_TEST_HOME}      = $dir;
local $ENV{LOX_TEST_TEMPLATES} = "$root/templates";
local $ENV{PERL5LIB}           = "$dir/sdk";
local $ENV{HTTP_HOST}          = 'loxberry';

sub request {
    my ($script, $body) = @_;
    local $ENV{REQUEST_METHOD} = 'POST';
    local $ENV{CONTENT_TYPE}   = 'application/x-www-form-urlencoded';
    local $ENV{CONTENT_LENGTH} = length $body;
    my $pid = open2(my $out, my $in, $^X, "$dir/$script");
    print {$in} $body;
    close $in;
    my $output = do { local $/; <$out> } // '';
    close $out;
    waitpid($pid, 0);
    is($?, 0, "$script exited cleanly");
    return $output;
}

copy("$root/config/weather4lox.cfg", $config) or die $!;
# Only the path of the system is replaced in the page.
open(my $in, '<:raw', "$root/webfrontend/htmlauth/index.cgi") or die $!;
my $page = do { local $/; <$in> };
close($in);
$page =~ s{/etc/dnsmasq\.d/}{$dir/dnsmasq.d/}g or die 'path not found';
fixture("$dir/index.cgi", $page);
fixture("$dir/bin/cloudemu.sh", qq{#!/bin/sh\n[ "\$1" = dnsmasq-entries ] && exec cat "$dir/entries"\necho "\$*" >> "$dir/calls"\n});
chmod 0755, "$dir/bin/cloudemu.sh";
fixture("$dir/entries", '');

sub question { return request('index.cgi', 'form=3') =~ /(<select name="emudnsmasq".*?<\/select>)/s ? $1 : '' }

is(question(), '', 'emulator off: no question');
fixture("$dir/dnsmasq.d/weather4lox.conf", '');
like(question(), qr/selected="selected" value="remove"/, 'emulator on, no other settings: remove is suggested');
fixture("$dir/entries", "/etc/dnsmasq.conf: dhcp-host=<script>,192.168.1.60\n");
like(question(), qr/selected="selected" value="keep"/, 'other settings: keep is suggested');
like(request('index.cgi', 'form=3'), qr/dnsmasq\.conf: dhcp-host=&lt;script&gt;,192\.168\.1\.60/, 'they are shown, HTML is escaped');
{
    local $ENV{LOX_TEST_DNSMASQ_PLUGIN} = 1;
    is(question(), '', 'DNSmasq plugin: no question');
}

for my $case (['emu=0&emudnsmasq=keep', 'disable --keep-dnsmasq'], ['emu=0&emudnsmasq=remove', 'disable --remove-dnsmasq'],
              ['emu=0', 'disable'], ['emu=0&emudnsmasq=%3Bid', 'disable'], ['emu=1&emudnsmasq=remove', 'enable']) {
    unlink("$dir/calls");
    request('index.cgi', "form=3&saveformdata3=1&$case->[0]");
    open(my $fh, '<', "$dir/calls") or die $!;
    is(<$fh>, "$case->[1]\n", "$case->[0]: $case->[1]");
}

done_testing();
