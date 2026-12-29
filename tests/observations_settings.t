use strict;
use warnings;
use Test::More;

# Settings page of the recording (issue #110): which choices are shown, saved and sent.
# The LoxBerry modules are replaced by stubs. The rules of the recording are in observations.t.

use Config::Simple '-strict';
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open2;
use JSON::PP qw(decode_json);
use lib "$FindBin::Bin/../bin/lib";
use Weather4Lox::Observations qw(@LXH_PERIODS @LXD_PERIODS);

my $root   = "$FindBin::Bin/..";
my $dir    = tempdir(CLEANUP => 1);
my $config = "$dir/weather4lox.cfg";
make_path("$dir/sdk/LoxBerry", "$dir/bin");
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
sub plugindata { return }
sub get_localip { '127.0.0.1' }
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
    my $pid = open2(my $out, my $in, $^X, "$root/webfrontend/htmlauth/$script");
    print {$in} $body;
    close $in;
    my $output = do { local $/; <$out> } // '';
    close $out;
    waitpid($pid, 0);
    is($?, 0, "$script exited cleanly");
    return $output;
}

sub setting { return Config::Simple->new($config)->param("SERVER.$_[0]") }

# Names of the checkboxes, or only of the checked ones
sub choices {
    my ($html, $prefix, $checked) = @_;
    return join ' ', map { /name="(\w+)"/ } grep { !$checked || /\bchecked\b/ }
        $html =~ /(<input type="checkbox" name="$prefix\d+"[^>]*>)/g;
}

copy("$root/config/weather4lox.cfg", $config) or die $!;

subtest 'default configuration' => sub {
    is(setting('USEWEATHEROBS'), 0, 'nothing is recorded before the user wants it');
    my $html = request('index.cgi', 'form=1');
    like($html, qr/<select name="useweatherobs"/, 'switch for the recording');
    like($html, qr/<option selected="selected" value="24">Fill missing hours from Open-Meteo/, 'missing hours are filled');
    like($html, qr/<option value="0">Calculate from current data only/, 'or not');
    like($html, qr/<select name="fetchobs"/, 'switch for the manual fetch');
    unlike($html, qr/weatherserviceobs/i, 'no weather service has to be chosen');
    $html = request('index.cgi', 'form=2');
    is(choices($html, 'lxh'), join(' ', map { "lxh$_" } @LXH_PERIODS), 'all periods of the last hours');
    is(choices($html, 'lxd'), join(' ', map { "lxd$_" } @LXD_PERIODS), 'all periods of the last days');
    is(choices($html, 'lx[hd]', 1), '', 'nothing is selected');
    like($html, qr/The recording is switched off/, 'hint that nothing is recorded');
};

subtest 'switch the recording on' => sub {
    my (undef, $json) = split /\r?\n\r?\n/, request('ajax-save.cgi', 'form=1&useweatherobs=1&cron_obs=0'), 2;
    ok(decode_json($json)->{ok}, 'saved');
    is(setting('USEWEATHEROBS'), 1, 'recording');
    is(setting('CRON_OBS'), 0, 'without values of the weather model');
    my $html = request('index.cgi', 'form=1');
    like($html, qr/<option selected="selected" value="0">Calculate from current data only/, 'the choice is shown again');
    unlike(request('index.cgi', 'form=2'), qr/The recording is switched off/, 'no hint');
};

subtest 'select what is sent' => sub {
    # 5 hours and 4 days do not exist
    request('index.cgi', 'form=2&saveformdata2=1&nxh4=1&lxh1=1&lxh24=1&lxh5=1&lxd3=1&lxd30=1&lxd4=1');
    is(setting('SENDLXH'), '1;24', 'hours');
    is(setting('SENDLXD'), '3;30', 'days');
    is(setting('SENDNXH'), '4', 'forecasts are saved as before');
    my $html = request('index.cgi', 'form=2');
    is(choices($html, 'lxh', 1), 'lxh1 lxh24', 'selected hours are shown again');
    is(choices($html, 'lxd', 1), 'lxd3 lxd30', 'selected days as well');

    request('index.cgi', 'form=2&saveformdata2=1');
    is(setting('SENDLXH') . setting('SENDLXD'), '', 'nothing selected');
};

subtest 'configuration of an older version' => sub {
    open my $fh, '<', "$root/config/weather4lox.cfg" or die $!;
    fixture($config, join '', grep { !/^(?:USEWEATHEROBS|CRON_OBS|SENDLX[HD])=/ } <$fh>);
    like(request('index.cgi', 'form=1'), qr/<select name="useweatherobs"/, 'server settings');
    is(choices(request('index.cgi', 'form=2'), 'lx[hd]', 1), '', 'nothing is selected');
};

subtest 'show the recorded values on the website' => sub {
    copy("$root/config/weather4lox.cfg", $config) or die $!;
    my $form = 'form=3&saveformdata3=1&theme=ocean&mode=dark&iconset=color&themelang=de';
    my $data = sub { Config::Simple->new($config)->param('WEB.DATA') };
    my $url  = sub {
        open my $fh, '<', "$dir/webpage.html" or die $!;
        my ($href) = do { local $/; <$fh> } =~ /location\.href = "([^"]*)"/;
        return $href;
    };
    my $selected = sub { return join ' ', request('index.cgi', 'form=3') =~ /<option selected="selected" value="(forecast|both|observations)">/g };
    my $base = './ocean.theme.html?mode=dark&iconset=color&lang=de';

    is($selected->(), 'forecast', 'a new installation shows the forecast only');
    for my $value (qw(both observations)) {
        request('index.cgi', "$form&themedata=$value");
        is($data->(), $value, "$value: saved");
        is($url->(), "$base&data=$value", "$value: part of the URL");
        is($selected->(), $value, "$value: shown again");
    }
    for my $value ('forecast', '', 'x%22%3E', "both%0A") {
        request('index.cgi', "$form&themedata=$value");
        is($data->(), 'forecast', "'$value': forecast is saved");
        is($url->(), $base, "'$value': the URL is unchanged");
    }

    open my $fh, '<', "$root/config/weather4lox.cfg" or die $!;
    fixture($config, join '', grep { !/^DATA=/ } <$fh>);
    is($selected->(), 'forecast', 'configuration of an older version');

    open $fh, '<', "$root/postinstall.sh" or die $!;
    my $install = do { local $/; <$fh> };
    like($install, qr{^ln -s \S+/$_\.json \S+/webfrontend/html/\S+/$_\.json }m, "$_.json is linked into the web folder")
        for qw(hourlyobservations dailyobservations);
};

done_testing();
