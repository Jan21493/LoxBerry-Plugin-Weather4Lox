#!/usr/bin/perl

# Copyright 2016-2023 Michael Schlenstedt, michael@loxberry.de
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

##########################################################################
# Modules
##########################################################################

use Config::Simple '-strict';
use CGI::Carp qw(fatalsToBrowser);
use CGI;
use LWP::UserAgent;
use JSON qw( decode_json );
use LoxBerry::System;
use LoxBerry::Web;
use Encode qw(encode);
use lib "$lbpbindir/lib";
use Weather4Lox::Input qw(safe_name);
use Weather4Lox::Languages qw(discover_languages);
use Weather4Lox::Observations qw(@LXH_PERIODS @LXD_PERIODS);
use Weather4Lox::OpenMeteo qw(@MODELS);
use Weather4Lox::LoxValues qw(DEFAULT_LOX_PREFIX lox_value_names selected_lox_values);

use strict;
use warnings;

use IO::Handle ();                 # for STDOUT->autoflush
use Scalar::Util qw(looks_like_number);
use Fcntl qw(:flock);

##########################################################################
# Unbuffered output (important for "saving" progress)
##########################################################################
BEGIN {
    $| = 1;                          # autoflush for currently selected filehandle (STDOUT)
    STDOUT->autoflush(1);
}

##########################################################################
# Variables
##########################################################################

# Read Form
my $cgi = CGI->new;
my $form = $cgi->param('form') // '';

##########################################################################
# Read Settings
##########################################################################

# Version of this script
my $version = LoxBerry::System::pluginversion();

# Settings
open my $config_lock, '>>', "$lbpconfigdir/.config-backup.lock"
    or die "Cannot open configuration lock: $!";
flock($config_lock, LOCK_EX) or die "Cannot lock configuration: $!";
my $cfg = new Config::Simple("$lbpconfigdir/weather4lox.cfg");

$cfg->save();

# Upgrade fallback: populate SERVER.CITY/COUNTRY from existing per-service values
if (!$cfg->param("SERVER.CITY")) {
    my $fallback_city = $cfg->param("VISUALCROSSING.STATION")
        || $cfg->param("OPENWEATHER.STATION")
        || $cfg->param("WEATHERFLOW.CITY")
        || "";
    my $fallback_country = $cfg->param("VISUALCROSSING.COUNTRY")
        || $cfg->param("OPENWEATHER.COUNTRY")
        || $cfg->param("WEATHERFLOW.COUNTRY")
        || "";
    if ($fallback_city) {
        $cfg->param("SERVER.CITY", $fallback_city);
        $cfg->param("SERVER.COUNTRY", $fallback_country);
        $cfg->save();
    }
}

#########################################################################
# Parameter
#########################################################################

my $error;

##########################################################################
# Main program
##########################################################################

# Template
my $template = HTML::Template->new(
    filename => "$lbptemplatedir/settings.html",
    global_vars => 1,
    loop_context_vars => 1,
    die_on_bad_params => 0,
    associate => $cfg,
);
$template->param( WTTRIN_STATIONID => join(',', $cfg->param('WTTRIN.STATIONID')) );

# Language
my %L = LoxBerry::System::readlanguage($template, "language.ini");

##########################################################################
# Save Form 1 (Server Settings)
##########################################################################
# Form 1 save is handled entirely client-side via AJAX POST to ajax-save.cgi.
# No server-side rendering needed for Form 1 save.

##########################################################################
# Save Form 2 (Miniserver)
##########################################################################
if ($cgi->param('saveformdata2')) {

    $template->param( FORMNO => '2' );

    my $dfc = '';
    for (my $i=1;$i<=8;$i++) {
        if ( $cgi->param("dfc$i") ) {
            $dfc = $dfc ? "$dfc;$i" : $i;
        }
    }

    my $hfc = '';
    for (my $i=1;$i<=48;$i++) {
        if ( $cgi->param("hfc$i") ) {
            $hfc = $hfc ? "$hfc;$i" : $i;
        }
    }

    my $nxh = '';
    my @periods = (4, 8, 12, 16, 24, 32, 40, 48);
    for my $p (@periods) {
        if ( $cgi->param("nxh$p") ) {
            $nxh = $nxh ? "$nxh;$p" : $p;
        }
    }

    # Recorded values of the last hours and days
    my $lxh = join(';', grep { $cgi->param("lxh$_") } @LXH_PERIODS);
    my $lxd = join(';', grep { $cgi->param("lxd$_") } @LXD_PERIODS);

    # Write configuration file(s)
    $cfg->param("SERVER.SENDDFC", "$dfc");
    $cfg->param("SERVER.SENDHFC", "$hfc");
    $cfg->param("SERVER.SENDNXH", "$nxh");
    $cfg->param("SERVER.SENDLXH", $lxh);
    $cfg->param("SERVER.SENDLXD", $lxd);
    $cfg->param("SERVER.SENDUDP", $cgi->param('sendudp') // '');
    $cfg->param("SERVER.UDPPORT", $cgi->param('udpport') // '');
    $cfg->param("SERVER.MSNO", $cgi->param('msno') // '');
    $cfg->param("SERVER.TOPIC", $cgi->param('mqtttopic') // '');
    $cfg->param("SERVER.MQTTSTRUCTURED", $cgi->param('mqttstructured') // '');

    $cfg->save();

    save('');
    exit;
}

##########################################################################
# Save Form 3 (Website)
##########################################################################
if ($cgi->param('saveformdata3')) {

    $template->param( FORMNO => '3' );

    # Write configuration file(s)
    my $emu_value = $cgi->param('emu') // '';
    # These become part of the URL written to webpage.html below. Anything that
    # is not a plain name is replaced by the default of a new installation.
    my $theme_value = safe_name(scalar $cgi->param('theme'), 'ocean');
    my $mode_value = safe_name(scalar $cgi->param('mode'), '');
    my $iconset_value = safe_name(scalar $cgi->param('iconset'), 'naturalistic');
    my $themelang_value = safe_name(scalar $cgi->param('themelang'), 'en');
    my $data_value = $cgi->param('themedata') // '';
    $data_value = 'forecast' if $data_value !~ /\A(?:observations|both)\z/;
    $cfg->param("SERVER.EMU", $emu_value);
    $cfg->param("SERVER.EMUSTALE", $cgi->param('emustale') // '');
    $cfg->param("WEB.THEME", $theme_value);
    $cfg->param('WEB.MODE', $mode_value);
    $cfg->param("WEB.ICONSET", $iconset_value);
    $cfg->param("WEB.LANG", $themelang_value);
    $cfg->param("WEB.DATA", $data_value);

    $cfg->save();

    my $message = '';
    # Write cached webpage
    open(F1,">$lbplogdir/webpage.html");
    flock(F1,2);
    open(F,"<$lbptemplatedir/themes/new-style.theme.html");
    # Only expose the 'themeurl' variable to the template - no other package
    # scalars should be accessible via the <!--$varname--> substitution.
    my %_tmpl = ( themeurl => "./$theme_value.theme.html?mode=$mode_value&iconset=$iconset_value&lang=$themelang_value"
        . ($data_value eq 'forecast' ? '' : "&data=$data_value") );
    {
        while (<F>) {
            $_ =~ s/<!--\$(.*?)-->/
                if (!exists $_tmpl{$1}) {
                    $message = "Template variable '\$$1' is undefined (line $. in $lbptemplatedir\/themes\/new-style.theme.html)";
                    '';
                } else {
                    $_tmpl{$1};
                }
            /ge;
            print F1 $_;
        }
    }
    close(F);
    #flock(F1,8);
    close(F1);

    if (-e "$lbplogdir/webpage.html") {
        $message .= "$lbplogdir/webpage.html created.";
    }

    # Enable/Disable CloudEmu
    if ( $emu_value ) {
        system("$lbpbindir/cloudemu.sh enable > /dev/null 2>&1");
    } else {
        my $dnsmasq = ($cgi->param('emudnsmasq') // '') =~ /^(keep|remove)$/ ? "--$1-dnsmasq" : '';
        system("$lbpbindir/cloudemu.sh disable $dnsmasq > /dev/null 2>&1");
    }

    save($message);
    exit;
}

##########################################################################
# Normal page rendering (menus)
##########################################################################

# Navbar
our %navbar;
$navbar{1}{Name} = "$L{'SETTINGS.LABEL_SERVER_SETTINGS'}";
$navbar{1}{URL} = 'index.cgi?form=1';

$navbar{2}{Name} = "$L{'SETTINGS.LABEL_MINISERVERCONNECTION'}";
$navbar{2}{URL} = 'index.cgi?form=2';

$navbar{3}{Name} = "$L{'SETTINGS.LABEL_WEBSITE'} / $L{'SETTINGS.LABEL_CLOUDEMU'}";
$navbar{3}{URL} = 'index.cgi?form=3';

$navbar{99}{Name} = "$L{'SETTINGS.LABEL_LOG'}";
$navbar{99}{URL} = 'index.cgi?form=99';

# Menu: Server
if ($form eq "1" || !$form) {

    $navbar{1}{active} = 1;
    $template->param( "FORM1", 1);


    my @values;
    my %labels;

    # Weather Service
    $template->param("CURRENT_WEATHERSERVICE", $cfg->param("SERVER.WEATHERSERVICE"));

    @values = ( 'visualcrossing', 'openweather', 'wttrin', 'wetteronline', 'weatherflow', 'openmeteo', 'brightsky', );
    %labels = (
        'visualcrossing' => 'Visual Crossing',
        'openweather' => 'OpenWeatherMap',
        'wttrin' => 'wttr.in',
        'wetteronline' => 'WetterOnline',
        'weatherflow' => 'Weatherflow',
        'openmeteo' => 'Open-Meteo',
        'brightsky' => 'Bright Sky',
    );
    my $wservice = $cgi->popup_menu(
        -name    => 'weatherservice',
        -id      => 'weatherservice',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.WEATHERSERVICE'),
    );
    $template->param( WEATHERSERVICE => $wservice );

    # DFC Weather Service
    $template->param("CURRENT_WEATHERSERVICEDFC", $cfg->param("SERVER.WEATHERSERVICEDFC"));

    @values = ( 'visualcrossing', 'openweather', 'wttrin', 'wetteronline', 'weatherflow', 'openmeteo', 'brightsky', );
    %labels = (
        'visualcrossing' => 'Visual Crossing',
        'openweather' => 'OpenWeatherMap',
        'wttrin' => 'wttr.in',
        'wetteronline' => 'WetterOnline',
        'weatherflow' => 'Weatherflow',
        'openmeteo' => 'Open-Meteo',
        'brightsky' => 'Bright Sky',
    );
    my $wservicedfc = $cgi->popup_menu(
        -name    => 'weatherservicedfc',
        -id      => 'weatherservicedfc',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.WEATHERSERVICEDFC'),
    );
    $template->param( WEATHERSERVICEDFC => $wservicedfc );

    # Use alternate DFC Weather Service
    @values = ('0', '1' );
    %labels = (
        '0' => $L{'SETTINGS.LABEL_OFF'},
        '1' => $L{'SETTINGS.LABEL_ON'},
    );
    my $usealternatedfc = $cgi->popup_menu(
        -name    => 'usealternatedfc',
        -id      => 'usealternatedfc',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.USEALTERNATEDFC'),
    );
    $template->param( USEALTERNATEDFC => $usealternatedfc );

    # HFC Weather Service
    $template->param("CURRENT_WEATHERSERVICEHFC", $cfg->param("SERVER.WEATHERSERVICEHFC"));

    @values = ( 'visualcrossing', 'openweather', 'wttrin', 'wetteronline', 'weatherflow', 'openmeteo', 'brightsky', );
    %labels = (
        'visualcrossing' => 'Visual Crossing',
        'openweather' => 'OpenWeatherMap',
        'wttrin' => 'wttr.in',
        'wetteronline' => 'WetterOnline',
        'weatherflow' => 'Weatherflow',
        'openmeteo' => 'Open-Meteo',
        'brightsky' => 'Bright Sky',
    );
    my $wservicehfc = $cgi->popup_menu(
        -name    => 'weatherservicehfc',
        -id      => 'weatherservicehfc',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.WEATHERSERVICEHFC'),
    );
    $template->param( WEATHERSERVICEHFC => $wservicehfc );

    # Use alternate HFC Weather Service
    @values = ('0', '1' );
    %labels = (
        '0' => $L{'SETTINGS.LABEL_OFF'},
        '1' => $L{'SETTINGS.LABEL_ON'},
    );
    my $usealternatehfc = $cgi->popup_menu(
        -name    => 'usealternatehfc',
        -id      => 'usealternatehfc',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.USEALTERNATEHFC'),
    );
    $template->param( USEALTERNATEHFC => $usealternatehfc );

    # Units
    @values = ('1', '0' );
    %labels = (
        '1' => $L{'SETTINGS.LABEL_METRIC'},
        '0' => $L{'SETTINGS.LABEL_IMPERIAL'},
    );
    my $metric = $cgi->popup_menu(
        -name    => 'metric',
        -id      => 'metric',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.METRIC'),
    );
    $template->param( METRIC => $metric );

    # LoxGrabber
    @values = ('0', '1' );
    %labels = (
        '0' => $L{'SETTINGS.LABEL_OFF'},
        '1' => $L{'SETTINGS.LABEL_ON'},
    );
    my $loxgrabber = $cgi->popup_menu(
        -name    => 'loxgrabber',
        -id      => 'loxgrabber',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.LOXGRABBER'),
    );
    $template->param( LOXGRABBER => $loxgrabber );
    my %lox_selected = map { $_ => 1 } selected_lox_values($cfg->param('LOX.VALUES'));
    $template->param(
        LOX_PREFIX => $cfg->param('LOX.PREFIX') // '',
        LOX_DEFAULT_PREFIX => DEFAULT_LOX_PREFIX,
        LOX_VALUES_ENABLED => ($cfg->param('SERVER.LOXGRABBER') // '') eq '1',
        LOX_VALUES => [map {
            my $key = uc $_;
            {
                LOX_VALUE => $_,
                LOX_VALUE_CHECKED => $lox_selected{$_},
                LOX_VALUE_LABEL => $L{"SETTINGS.LABEL_LOXVAL_$key"},
                LOX_VALUE_HINT => $L{"SETTINGS.HINT_LOXVAL_$key"},
            }
        } lox_value_names()],
    );

    # WUGrabber
    @values = ('0', '1' );
    %labels = (
        '0' => $L{'SETTINGS.LABEL_OFF'},
        '1' => $L{'SETTINGS.LABEL_ON'},
    );
    my $wugrabber = $cgi->popup_menu(
        -name    => 'wugrabber',
        -id      => 'wugrabber',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.WUGRABBER'),
    );
    $template->param( WUGRABBER => $wugrabber );

    # FOSHKGrabber
    @values = ('0', '1' );
    %labels = (
        '0' => $L{'SETTINGS.LABEL_OFF'},
        '1' => $L{'SETTINGS.LABEL_ON'},
    );
    my $foshkgrabber = $cgi->popup_menu(
        -name    => 'foshkgrabber',
        -id      => 'foshkgrabber',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.FOSHKGRABBER'),
    );
    $template->param( FOSHKGRABBER => $foshkgrabber );

    # FOSHKNewAPI
    @values = ('0', '1' );
    %labels = (
        '0' => $L{'SETTINGS.LABEL_OFF'},
        '1' => $L{'SETTINGS.LABEL_ON'},
    );
    my $foshknewapi = $cgi->popup_menu(
        -name    => 'foshknewapi',
        -id      => 'foshknewapi',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.FOSHKNEWAPI'),
    );
    $template->param( FOSHKNEWAPI => $foshknewapi );

    # PWSCatchUploadGrabber
    @values = ('0', '1' );
    %labels = (
        '0' => $L{'SETTINGS.LABEL_OFF'},
        '1' => $L{'SETTINGS.LABEL_ON'},
    );
    my $pwscatchuploadgrabber = $cgi->popup_menu(
        -name    => 'pwscatchuploadgrabber',
        -id      => 'pwscatchuploadgrabber',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.PWSCATCHUPLOADGRABBER'),
    );
    $template->param( PWSCATCHUPLOADGRABBER => $pwscatchuploadgrabber );

    # OpenMeteoAirQualityGrabber
    @values = ('0', '1' );
    %labels = (
        '0' => $L{'SETTINGS.LABEL_OFF'},
        '1' => $L{'SETTINGS.LABEL_ON'},
    );
    my $openmeteoairqualitygrabber = $cgi->popup_menu(
        -name    => 'openmeteoairqualitygrabber',
        -id      => 'openmeteoairqualitygrabber',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.OPENMETEOAIRQUALITYGRABBER'),
    );
    $template->param( OPENMETEOAIRQUALITYGRABBER => $openmeteoairqualitygrabber );

    # Pollen sensitivity dropdowns (0-7 scale)
    # Read defaults from w4l-settings.json (single source of truth)
    my %pollen_defaults = (grasses => 0, birch => 0, alder => 0, mugwort => 0, olive => 0, ragweed => 0);
    {
        my $settingsFile = "$lbphtmldir/w4l-settings.json";
        if (-f $settingsFile) {
            if (open(my $fh, '<:utf8', $settingsFile)) {
                my $json_str = do { local $/; <$fh> };
                close $fh;
                my $w4l = eval { decode_json($json_str) };
                if ($@) {
                    warn "weather4lox: could not parse $settingsFile: $@";
                } elsif ($w4l && ref($w4l->{pollen}) eq 'HASH') {
                    %pollen_defaults = (
                        grasses => $w4l->{pollen}{grass}   // 0,
                        birch   => $w4l->{pollen}{birch}   // 0,
                        alder   => $w4l->{pollen}{alder}   // 0,
                        mugwort => $w4l->{pollen}{mugwort} // 0,
                        olive   => $w4l->{pollen}{olive}   // 0,
                        ragweed => $w4l->{pollen}{ragweed} // 0,
                    );
                }
            } else {
                warn "weather4lox: could not open $settingsFile: $!";
            }
        }
    }

    @values = ('0', '1', '2', '3', '4', '5', '6', '7');
    %labels = (
        '0' => $L{'SETTINGS.LABEL_POLLEN_LEVEL_0'},
        '1' => $L{'SETTINGS.LABEL_POLLEN_LEVEL_1'},
        '2' => $L{'SETTINGS.LABEL_POLLEN_LEVEL_2'},
        '3' => $L{'SETTINGS.LABEL_POLLEN_LEVEL_3'},
        '4' => $L{'SETTINGS.LABEL_POLLEN_LEVEL_4'},
        '5' => $L{'SETTINGS.LABEL_POLLEN_LEVEL_5'},
        '6' => $L{'SETTINGS.LABEL_POLLEN_LEVEL_6'},
        '7' => $L{'SETTINGS.LABEL_POLLEN_LEVEL_7'},
    );

    my $pollen_grasses = $cgi->popup_menu(
        -name    => 'pollen_grasses',
        -id      => 'pollen_grasses',
        -values  => \@values,
        -labels  => \%labels,
        -default => $pollen_defaults{grasses},
    );
    $template->param( POLLEN_GRASSES => $pollen_grasses );

    my $pollen_birch = $cgi->popup_menu(
        -name    => 'pollen_birch',
        -id      => 'pollen_birch',
        -values  => \@values,
        -labels  => \%labels,
        -default => $pollen_defaults{birch},
    );
    $template->param( POLLEN_BIRCH => $pollen_birch );

    my $pollen_alder = $cgi->popup_menu(
        -name    => 'pollen_alder',
        -id      => 'pollen_alder',
        -values  => \@values,
        -labels  => \%labels,
        -default => $pollen_defaults{alder},
    );
    $template->param( POLLEN_ALDER => $pollen_alder );

    my $pollen_mugwort = $cgi->popup_menu(
        -name    => 'pollen_mugwort',
        -id      => 'pollen_mugwort',
        -values  => \@values,
        -labels  => \%labels,
        -default => $pollen_defaults{mugwort},
    );
    $template->param( POLLEN_MUGWORT => $pollen_mugwort );

    my $pollen_olive = $cgi->popup_menu(
        -name    => 'pollen_olive',
        -id      => 'pollen_olive',
        -values  => \@values,
        -labels  => \%labels,
        -default => $pollen_defaults{olive},
    );
    $template->param( POLLEN_OLIVE => $pollen_olive );

    my $pollen_ragweed = $cgi->popup_menu(
        -name    => 'pollen_ragweed',
        -id      => 'pollen_ragweed',
        -values  => \@values,
        -labels  => \%labels,
        -default => $pollen_defaults{ragweed},
    );
    $template->param( POLLEN_RAGWEED => $pollen_ragweed );

    # Maskkeys
    @values = ('0', '1' );
    %labels = (
        '0' => $L{'SETTINGS.LABEL_OFF'},
        '1' => $L{'SETTINGS.LABEL_ON'},
    );
    my $maskkeys = $cgi->popup_menu(
        -name    => 'maskkeys',
        -id      => 'maskkeys',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.MASKKEYS'),
    );
    $template->param( MASKKEYS => $maskkeys );

    # Fill missing observations with a manual fetch
    @values = ('0', '1' );
    %labels = (
        '0' => $L{'SETTINGS.LABEL_OFF'},
        '1' => $L{'SETTINGS.LABEL_ON'},
    );
    my $fetchobs = $cgi->popup_menu(
        -name    => 'fetchobs',
        -id      => 'fetchobs',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.FETCHOBS') // 0,
    );
    $template->param( FETCHOBS => $fetchobs );

    # GetData
    @values = ('0', '1' );
    %labels = (
        '0' => $L{'SETTINGS.LABEL_OFF'},
        '1' => $L{'SETTINGS.LABEL_ON'},
    );
    my $getdata = $cgi->popup_menu(
        -name    => 'getdata',
        -id      => 'getdata',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.GETDATA'),
    );
    $template->param( GETDATA => $getdata );

    # Record observations
    @values = ('0', '1' );
    %labels = (
        '0' => $L{'SETTINGS.LABEL_OFF'},
        '1' => $L{'SETTINGS.LABEL_ON'},
    );
    my $useweatherobs = $cgi->popup_menu(
        -name    => 'useweatherobs',
        -id      => 'useweatherobs',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.USEWEATHEROBS') // 0,
    );
    $template->param( USEWEATHEROBS => $useweatherobs );

    # Cron
    @values = ('1', '3', '5', '10', '15', '30', '60' );
    %labels = (
         '1' => $L{'SETTINGS.LABEL_1MINUTE'},
         '3' => $L{'SETTINGS.LABEL_3MINUTE'},
         '5' => $L{'SETTINGS.LABEL_5MINUTE'},
        '10' => $L{'SETTINGS.LABEL_10MINUTE'},
        '15' => $L{'SETTINGS.LABEL_15MINUTE'},
        '30' => $L{'SETTINGS.LABEL_30MINUTE'},
        '60' => $L{'SETTINGS.LABEL_60MINUTE'},
    );
    my $cron = $cgi->popup_menu(
        -name    => 'cron',
        -id      => 'cron',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.CRON'),
    );
    $template->param( CRON => $cron );

    # Cron Forecast
    @values = ('0', '1', '3', '5', '10', '15', '30', '60' );
    %labels = (
        '0' => $L{'SETTINGS.LABEL_SAME_AS_DEFAULT'},
        '1' => $L{'SETTINGS.LABEL_1MINUTE'},
        '3' => $L{'SETTINGS.LABEL_3MINUTE'},
        '5' => $L{'SETTINGS.LABEL_5MINUTE'},
        '10' => $L{'SETTINGS.LABEL_10MINUTE'},
        '15' => $L{'SETTINGS.LABEL_15MINUTE'},
        '30' => $L{'SETTINGS.LABEL_30MINUTE'},
        '60' => $L{'SETTINGS.LABEL_60MINUTE'},
    );
    my $cron_alternate = $cgi->popup_menu(
        -name    => 'cron_alternate',
        -id      => 'cron_alternate',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.CRON_ALTERNATE'),
    );
    $template->param( CRON_ALTERNATE => $cron_alternate );

    # Cron Air Quality
    @values = ('0', '1', '3', '5', '10', '15', '30', '60' );
    %labels = (
        '0' => $L{'SETTINGS.LABEL_SAME_AS_DEFAULT'},
        '1' => $L{'SETTINGS.LABEL_1MINUTE'},
        '3' => $L{'SETTINGS.LABEL_3MINUTE'},
        '5' => $L{'SETTINGS.LABEL_5MINUTE'},
        '10' => $L{'SETTINGS.LABEL_10MINUTE'},
        '15' => $L{'SETTINGS.LABEL_15MINUTE'},
        '30' => $L{'SETTINGS.LABEL_30MINUTE'},
        '60' => $L{'SETTINGS.LABEL_60MINUTE'},
    );
    my $cron_airquality = $cgi->popup_menu(
        -name    => 'cron_airquality',
        -id      => 'cron_airquality',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.CRON_AIRQUALITY'),
    );
    $template->param( CRON_AIRQUALITY => $cron_airquality );

    # Cron local / own weather station for more accurate current weather data
    @values = ('0', '1', '3', '5', '10', '15', '30', '60' );
    %labels = (
        '0' => $L{'SETTINGS.LABEL_SAME_AS_DEFAULT'},
        '1' => $L{'SETTINGS.LABEL_1MINUTE'},
        '3' => $L{'SETTINGS.LABEL_3MINUTE'},
        '5' => $L{'SETTINGS.LABEL_5MINUTE'},
        '10' => $L{'SETTINGS.LABEL_10MINUTE'},
        '15' => $L{'SETTINGS.LABEL_15MINUTE'},
        '30' => $L{'SETTINGS.LABEL_30MINUTE'},
        '60' => $L{'SETTINGS.LABEL_60MINUTE'},
    );
    my $cron_local = $cgi->popup_menu(
        -name    => 'cron_local',
        -id      => 'cron_local',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.CRON_LOCAL'),
    );
    $template->param( CRON_LOCAL => $cron_local );

    # Fill hours without a recording from Open-Meteo
    @values = ('24', '0' );
    %labels = (
         '24' => $L{'SETTINGS.LABEL_OBS_FILL_GAPS'},
         '0' => $L{'SETTINGS.LABEL_CALCULATED_ONLY'},
    );
    my $cronobs = $cgi->popup_menu(
        -name    => 'cron_obs',
        -id      => 'cron_obs',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.CRON_OBS'),
    );
    $template->param( CRON_OBS => $cronobs );

    # OpenWeather Language
    @values = ('af', 'ar', 'az', 'bg', 'ca', 'cs', 'da', 'de', 'el', 'en', 'es', 'eu', 'fa', 'fi', 'fr', 'gl', 'he', 'hi', 'hr', 'hu', 'id', 'it', 'ja', 'kr', 'la', 'lt', 'mk', 'no', 'nl', 'pl', 'pt', 'pt_br', 'ro', 'ru', 'se', 'sk', 'sl', 'sr', 'th', 'tr', 'uk', 'vi', 'zh_cn', 'zh_tw', 'zu');

    %labels = (
        'af' => 'Africaans',
        'ar' => 'Arabic',
        'az' => 'Azerbaijani',
        'bg' => 'Bulgarian',
        'ca' => 'Catalan',
        'ca' => 'Catalan',
        'cs' => 'Czech',
        'da' => 'Danish',
        'de' => 'German',
        'el' => 'Greek',
        'en' => 'English',
        'es' => 'Spanish',
        'eu' => 'Basque',
        'fa' => 'Persian (Farsi)',
        'fi' => 'Finnish',
        'fr' => 'French',
        'hr' => 'Croatian',
        'ga' => 'Galician',
        'he' => 'Hebrew',
        'hi' => 'Hindi',
        'hr' => 'Croatian',
        'hu' => 'Hungarian',
        'id' => 'Indonesian',
        'it' => 'Italian',
        'ja' => 'Japanese',
        'kr' => 'Korean',
        'la' => 'Latvian',
        'lt' => 'Lithuanian',
        'mk' => 'Macedonian',
        'no' => 'Norwegian',
        'nl' => 'Dutch',
        'pl' => 'Polish',
        'pt' => 'Portuguese',
        'pt_br' => 'Portuguese Brasil',
        'ro' => 'Romanian',
        'ru' => 'Russian',
        'se' => 'Swedish',
        'sk' => 'Slovak',
        'sl' => 'Slovenian',
        'sr' => 'Serbian',
        'th' => 'Thai',
        'tr' => 'Turkish',
        'uk' => 'Ukrainian',
        'vi' => 'Vietnamese',
        'zh_cn' => 'simplified Chinese',
        'zh_tw' => 'traditional Chinese',
        'zu' => 'Zulu',
    );
    my $openweatherlang = $cgi->popup_menu(
        -name    => 'openweatherlang',
        -id      => 'openweatherlang',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('OPENWEATHER.LANG'),
    );
    $template->param( OPENWEATHERLANG => $openweatherlang );

    # Weatherflow Language
    @values = ('en');

    %labels = (
        'en' => 'English',
    );
    my $weatherflowlang = $cgi->popup_menu(
        -name    => 'weatherflowlang',
        -id      => 'weatherflowlang',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('WEATHERFLOW.LANG'),
    );
    $template->param( WEATHERFLOWLANG => $weatherflowlang );

    # VisualCrossing Language
    @values = ('de', 'en', 'es', 'fi', 'fr', 'it', 'ja', 'ko', 'pt', 'ru', 'nl', 'sr', 'zh');

    %labels = (
        'de' => 'German',
        'en' => 'English',
        'es' => 'Spanish',
        'fi' => 'Finnish',
        'fr' => 'French',
        'it' => 'Italian',
        'ja' => 'Japanese',
        'ko' => 'Korean',
        'nl' => 'Netherlands',
        'pt' => 'Portuguese',
        'ru' => 'Russian',
        'sr' => 'Serbian',
        'zh' => 'simplified Chinese',
    );
    my $visualcrossinglang = $cgi->popup_menu(
        -name    => 'visualcrossinglang',
        -id      => 'visualcrossinglang',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('VISUALCROSSING.LANG'),
    );
    $template->param( VISUALCROSSINGLANG => $visualcrossinglang );

    # wttr.in Language
    @values = ('af', 'am', 'ar', 'be', 'bn', 'ca', 'da', 'de', 'el', 'en', 'et', 'fa', 'fr', 'gl', 'hi', 'hu', 'ia', 'id', 'it', 'lt', 'mg', 'nb', 'nl', 'oc', 'pl', 'pt-br', 'ro', 'ru', 'ta', 'th', 'tr', 'uk', 'vi', 'zh-cn', 'zh-tw');

    %labels = (
        'af' => 'Africaans',
        'am' => 'Amharic',
        'ar' => 'Arabic',
        'be' => 'Belarusian',
        'bn' => 'Bengali',
        'ca' => 'Catalan',
        'da' => 'Danish',
        'de' => 'German',
        'el' => 'Greek',
        'en' => 'English',
        'et' => 'Estonian',
        'fa' => 'Persian (Farsi)',
        'fr' => 'French',
        'gl' => 'Galician',
        'hi' => 'Hindi',
        'ia' => 'Interlingua',
        'id' => 'Indonesian',
        'it' => 'Italian',
        'lt' => 'Lithuanian',
        'mg' => 'Malagasy',
        'nb' => 'Norwegian Bokmal',
        'nl' => 'Dutch',
        'oc' => 'Occitan',
        'pl' => 'Polish',
        'pt-br' => 'Portuguese Brasil',
        'ro' => 'Romanian',
        'ru' => 'Russian',
        'ta' => 'Tamil',
        'th' => 'Thai',
        'tr' => 'Turkish',
        'uk' => 'Ukrainian',
        'vi' => 'Vietnamese',
        'zh-cn' => 'simplified Chinese',
    'zh-tw' => 'traditional Chinese',
    );
    my $wttrinweatherlang = $cgi->popup_menu(
        -name    => 'wttrinlang',
        -id      => 'wttrinlang',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('WTTRIN.LANG'),
    );
    $template->param( WTTRINLANG => $wttrinweatherlang );

    # Open-Meteo forecast model
    my %openmeteoModelLabels = (
        'best_match'           => $L{'SETTINGS.LABEL_OPENMETEO_BESTMATCH'},
        'ecmwf_ifs'            => 'ECMWF IFS (9 km, 15 days)',
        'ecmwf_ifs025'         => 'ECMWF IFS (25 km, 15 days)',
        'icon_seamless'        => 'DWD ICON',
        'icon_d2'              => 'DWD ICON-D2 (2 km, ~2 days)',
        'meteoswiss_icon_ch2'  => 'MeteoSwiss ICON-CH2 (2 km, ~5 days)',
        'meteoswiss_icon_ch1'  => 'MeteoSwiss ICON-CH1 (1 km, ~33 h)',
        'meteofrance_seamless' => 'Meteo-France (~4 days)',
        'ukmo_seamless'        => 'UK Met Office',
        'knmi_seamless'        => 'KNMI',
        'geosphere_seamless'   => 'GeoSphere Austria (C-LAEF 1 km + ECMWF)',
        'geosphere_claef_austria' => 'GeoSphere C-LAEF (1 km, ~2.5 days, Austria)',
        'dmi_seamless'         => 'DMI',
        'gfs_seamless'         => 'NOAA GFS',
    );
    my $openmeteoModel = $cgi->popup_menu(
        -name    => 'openmeteomodel',
        -id      => 'openmeteomodel',
        -values  => \@MODELS,
        -labels  => { map { $_ => ($openmeteoModelLabels{$_} // $_) } @MODELS },
        -default => $cfg->param('OPENMETEO.MODEL') || 'best_match',
    );
    $template->param( OPENMETEOMODEL => $openmeteoModel );

    # Central language selector (used by all services)
    @values = ('cs', 'de', 'en', 'da', 'el', 'es', 'fa', 'fr', 'hi', 'hu', 'id', 'it', 'lt', 'nl', 'pl', 'ro', 'ru', 'th', 'tr', 'uk', 'vi');
    %labels = (
        'cs' => 'Czech',
    	'da' => 'Danish',
        'de' => 'German',
        'el' => 'Greek',
        'en' => 'English',
        'es' => 'Spanish',
        'fa' => 'Persian',
        'fr' => 'French',
        'hi' => 'Hindi',
        'hu' => 'Hungarian',
        'id' => 'Indonesian',
        'it' => 'Italian',
        'lt' => 'Lithuanian',
        'nl' => 'Dutch',
        'pl' => 'Polish',
        'ro' => 'Romanian',
        'ru' => 'Russian',
        'th' => 'Thai',
        'tr' => 'Turkish',
        'uk' => 'Ukrainian',
        'vi' => 'Vietnamese',
    );
    my $serverlang = $cgi->popup_menu(
        -name    => 'serverlang',
        -id      => 'serverlang',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.LANG') || 'en',
    );
    $template->param( SERVERLANG => $serverlang );

    # Show 'Address from MS' button only, if LoxBerry version is >= 4 and if at least one MS is configured in the Loxberry System
    my $lbversion = LoxBerry::System::lbversion();
    my ($major) = $lbversion =~ /^(\d+)/;
    my %miniservers = LoxBerry::System::get_miniservers();

    if (defined $major && $major >= 4 && %miniservers && keys(%miniservers) > 0) {
        $template->param( SHOW_MSADDRESS_BUTTON => 1);
    } else {
        $template->param( SHOW_MSADDRESS_BUTTON => 0);
    }

#########################################################################################
# Menu: Send to Miniserver
#########################################################################################
} elsif ($form eq "2") {
    $navbar{2}{active} = 1;
    $template->param( "FORM2", 1);
    $template->param( "WEBSITE", "http://$ENV{HTTP_HOST}/plugins/$lbpplugindir/weatherdata.html");

    # Miniserver
    my $mshtml = mslist_select_html( FORMID => 'msno', SELECTED => $cfg->param('SERVER.MSNO'), DATA_MINI => 1 );
    $template->param( MINISERVER => $mshtml );

    # SendUDP
    my @values = ('0', '1' );
    my %labels = (
        '0' => $L{'SETTINGS.LABEL_OFF'},
        '1' => $L{'SETTINGS.LABEL_ON'},
    );
    my $sendudp = $cgi->popup_menu(
        -name    => 'sendudp',
        -id      => 'sendudp',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.SENDUDP'),
    );
    $template->param( SENDUDP => $sendudp );

    # MQTT structured topics
    my $mqttstructured = $cgi->popup_menu(
        -name    => 'mqttstructured',
        -id      => 'mqttstructured',
        -values  => \@values,
        -labels  => \%labels,
        -default => defined $cfg->param('SERVER.MQTTSTRUCTURED') ? $cfg->param('SERVER.MQTTSTRUCTURED') : 1,
    );
    $template->param( MQTTSTRUCTURED => $mqttstructured );

    # DFC
    my $dfc;
    my $n;
    my $checked;
    my @fields = split(/;/,$cfg->param('SERVER.SENDDFC'));
    for (my $i=1; $i<=8; $i++) {
        $checked = 0;
        foreach ( split( /;/,$cfg->param('SERVER.SENDDFC') ) ) {
            if ($_ eq $i) {
                $checked = 1;
            }
        }
        $n = $i-1;
        $dfc .= $cgi->checkbox(
            -name    => "dfc$i",
            -id      => "dfc$i",
            -checked => $checked,
            -value   => '1',
            -label   => "+$n $L{'SETTINGS.LABEL_DAYS'}",
        );
    }
    $template->param( DFC => $dfc );

    # HFC
    my $hfc;
    @fields = split(/;/,$cfg->param('SERVER.SENDHFC'));
    for (my $i=1; $i<=48; $i++) {
        $checked = 0;
        foreach ( split( /;/,$cfg->param('SERVER.SENDHFC') ) ) {
            if ($_ eq $i) {
                $checked = 1;
            }
        }
        $hfc .= $cgi->checkbox(
            -name    => "hfc$i",
            -id      => "hfc$i",
            -checked => $checked,
            -value   => '1',
            -label   => "+$i $L{'SETTINGS.LABEL_HOURS'}",
        );
    }
    $template->param( HFC => $hfc );

    # NXH
    my $nxh;
    @fields = split(/;/,$cfg->param('SERVER.SENDNXH'));
    my @periods = (4, 8, 12, 16, 24, 32, 40, 48);
    for my $p (@periods) {
        $checked = 0;
        foreach ( split( /;/,$cfg->param('SERVER.SENDNXH') ) ) {
            if ($_ eq $p) {
                $checked = 1;
            }
        }
        $nxh .= $cgi->checkbox(
            -name    => "nxh$p",
            -id      => "nxh$p",
            -checked => $checked,
            -value   => '1',
            -label   => sprintf($L{'SETTINGS.LABEL_NXH_AGG'}, $p),
        );
    }
    $template->param( NXH => $nxh );

    # LXH and LXD: recorded values of the last hours and days
    $template->param( OBS_RECORDED => $cfg->param('SERVER.USEWEATHEROBS') ? 1 : 0 );
    for my $set (['lxh', \@LXH_PERIODS], ['lxd', \@LXD_PERIODS]) {
        my ($prefix, $periods) = @$set;
        my %selected = map { $_ => 1 } split /;/, $cfg->param('SERVER.SEND' . uc $prefix) // '';
        $template->param( uc $prefix => join '', map {
            $cgi->checkbox(
                -name    => "$prefix$_",
                -id      => "$prefix$_",
                -checked => $selected{$_} ? 1 : 0,
                -value   => '1',
                -label   => sprintf($L{'SETTINGS.LABEL_' . uc($prefix) . '_AGG'}, $_),
            )
        } @$periods );
    }

#########################################################################################
# Menu: Website / Cloud weather Emulator
#########################################################################################
} elsif ($form eq "3") {
    $navbar{3}{active} = 1;
    $template->param( "FORM3", 1);
    $template->param( "WEBSITE", "http://$ENV{HTTP_HOST}/plugins/$lbpplugindir/webpage.html");

    # Check for installed DNSMASQ-Plugin
    my $checkdnsmasq = LoxBerry::System::plugindata('DNSmasq');
    if (ref($checkdnsmasq) eq 'HASH' && $checkdnsmasq->{PLUGINDB_TITLE}) {
        $template->param(EMUWARNING => $L{'SETTINGS.ERR_DNSMASQ_PLUGIN'}) if $template;
    } elsif (-e "/etc/dnsmasq.d/$lbpplugindir.conf") {
        # The emulator is enabled: ask on disabling if dnsmasq is removed as well.
        my $entries = `$lbpbindir/cloudemu.sh dnsmasq-entries 2>/dev/null` // '';
        $template->param( EMUDNSMASQ => $cgi->popup_menu(
            -name    => 'emudnsmasq',
            -id      => 'emudnsmasq',
            -values  => ['remove', 'keep'],
            -labels  => {
                'remove' => $L{'SETTINGS.LABEL_EMUDNSMASQ_REMOVE'},
                'keep'   => $L{'SETTINGS.LABEL_EMUDNSMASQ_KEEP'},
            },
            -default => $entries eq '' ? 'remove' : 'keep',
        ));
        $template->param( EMUDNSMASQENTRIES => $cgi->escapeHTML($entries) );
    }
    # Cloudweather Emu
    my @values = ('0', '1' );
    my %labels = (
        '0' => $L{'SETTINGS.LABEL_OFF'},
        '1' => $L{'SETTINGS.LABEL_ON'},
    );
    my $emu = $cgi->popup_menu(
        -name    => 'emu',
        -id      => 'emu',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.EMU'),
    );
    $template->param( EMU => $emu );
    # Remove emulator data if the primary weather service is outdated
    my $emustale = $cgi->popup_menu(
        -name    => 'emustale',
        -id      => 'emustale',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('SERVER.EMUSTALE') // 0,
    );
    $template->param( EMUSTALE => $emustale );
    $template->param( MYIP => LoxBerry::System::get_localip() );

    # Theme
    @values = ('dark', 'light', 'custom' );
    %labels = (
        'dark' => "Dark Theme (Classic, veraltet)",
        'light' => "Light Theme (Classic, veraltet)",
        'custom' => "Custom Theme (Your Own Classic, veraltet)",
    );

    # Find all 'new style' theme files in $lbphtmldir and add them to the list
    my @theme_files;
    if (opendir(my $dh, $lbphtmldir)) {
        @theme_files = sort grep {
            /^[^.].*theme\.html$/ && -f "$lbphtmldir/$_"
        } readdir($dh);
        closedir($dh);

        @theme_files = map { "$lbphtmldir/$_" } @theme_files;
    }

    # Get theme titles from files meta infos and add to selection list
    foreach my $theme_file (@theme_files) {

        # Extract theme key from filename, e.g. "arctic.theme.html" -> "arctic"
        my ($theme_key) = $theme_file =~ m{([^/\\]+)\.theme\.html$};
        next if !defined $theme_key || $theme_key eq '';

        # Read title from file
        my $title = $theme_key;
        if (open my $fh, '<', $theme_file) {
            while (my $line = <$fh>) {
                # 
                if ($line =~ /<meta\s+[^>]*name\s*=\s*["']title["'][^>]*content\s*=\s*["']([^"']+)["']/i) {
                    $title = $1;
                    last;
                }
            }
            close $fh;
        }

        # Add theme to selection list if not already present
        if (!grep { $_ eq $theme_key } @values) {
            push @values, $theme_key;
            
            # Set label for the theme
            $labels{$theme_key} = $title . " (New Style)";
        }
    }

    my $theme = $cgi->popup_menu(
        -name    => 'theme',
        -id      => 'theme',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('WEB.THEME'),
    );
    $template->param( THEME => $theme );

    # Mode (new-style themes only)
    @values = ('dark', 'light', 'system');
    %labels = (
        'dark' => "Dark Mode",
        'light' => "Light Mode",
        'system' => "System Mode (automatic)",
    );
    my $mode = $cgi->popup_menu(
        -name    => 'mode',
        -id      => 'mode',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('WEB.MODE'),
    );
    $template->param( MODE => $mode );

    # Icon Set
    @values = ('color', 'flat', 'dark', 'light', 'green', 'silver', 'realistic', 'naturalistic', 'custom' );
    %labels = (
        'color' => "Color Set (42 icons, PNG format, 150x150)",
        'flat' => "Flat Set (42 icons, PNG format, 150x150)",
        'dark' => "Dark Set (42 icons, PNG format, 150x150)",
        'darksvg' => "Dark SVG Set (42 icons, SVG format, scalable)",
        'light' => "Light Set (42 icons, PNG format, 150x150)",
        'green' => "Green Set (42 icons, PNG format, 150x150)",
        'silver' => "Silver Set (42 icons, SVG format, scalable)",
        'realistic' => "Realistic Set (26 icons, PNG format, 150x150)",
        'naturalistic' => "Naturalistic Set (168 icons, PNG format, 600x600)",
        'custom' => "Custom Set",
    );
    my $iconset = $cgi->popup_menu(
        -name    => 'iconset',
        -id      => 'iconset',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('WEB.ICONSET'),
    );
    $template->param( ICONSET => $iconset );

    # Forecast and/or recorded values (Deep Ocean only)
    @values = ('forecast', 'both', 'observations');
    %labels = (
        'forecast' => $L{'SETTINGS.LABEL_THEMEDATA_FORECAST'},
        'both' => $L{'SETTINGS.LABEL_THEMEDATA_BOTH'},
        'observations' => $L{'SETTINGS.LABEL_THEMEDATA_OBSERVATIONS'},
    );
    my $themedata = $cgi->popup_menu(
        -name    => 'themedata',
        -id      => 'themedata',
        -values  => \@values,
        -labels  => \%labels,
        -default => $cfg->param('WEB.DATA') || 'forecast',
    );
    $template->param( THEMEDATA => $themedata );

    # Theme LANG
    @values = ();
    %labels = ();
    for my $language (@{discover_languages($lbphtmldir)}) {
        push @values, $language->{code};
        $labels{$language->{code}} = encode('UTF-8', $language->{language});
    }
    @values = sort @values;
    my $selected_lang = $cfg->param('WEB.LANG') || 'en';
    my $themelang = $cgi->popup_menu(
        -name    => 'themelang',
        -id      => 'themelang',
        -values  => \@values,
        -labels  => \%labels,
        -default => exists $labels{$selected_lang} ? $selected_lang : 'en',
    );
    $template->param( THEMELANG => $themelang );

# Menu: Logfiles
} elsif ($form eq "99") {
    $navbar{99}{active} = 1;
    $template->param( "FORM99", 1 );
    $template->param( "LOGLIST_HTML", LoxBerry::Web::loglist_html() );

}

# Template Vars and Form parts
$template->param( "LBPPLUGINDIR", $lbpplugindir);

# Template
LoxBerry::Web::lbheader($L{'SETTINGS.LABEL_PLUGINTITLE'} . " V$version", "https://wiki.loxberry.de/plugins/Weather4Loxone/start", "help.html");
print $template->output();
LoxBerry::Web::lbfooter();

exit;


# globals:
my $saving_page_started = 0;

##########################################################################
# Error
##########################################################################
sub error {
    my ($err) = @_;
    if ($saving_page_started) {
        my $msg = $err // '';
        $msg =~ s/\\/\\\\/g; $msg =~ s/"/\\"/g; $msg =~ s/\r?\n/\\n/g;
        print qq{
          <script>
            (function(){
              var el = document.getElementById('savinglog');
              if(el){ el.textContent += "\\nERROR: $msg\\n"; }
            })();
          </script>
        };
        STDOUT->flush();
        LoxBerry::Web::lbfooter();
        exit;
    }

    $template->param( "SAVING", 0);
    $template->param( "ERROR", 1);
    $template->param( "ERRORMESSAGE", $err);

    LoxBerry::Web::lbheader($L{'SETTINGS.LABEL_PLUGINTITLE'} . " V$version", "https://wiki.loxberry.de/plugins/Weather4Loxone/start", "help.html");
    print $template->output();
    STDOUT->flush();
    LoxBerry::Web::lbfooter();
    exit;
}

##########################################################################
# Save
##########################################################################
sub save {
    my ($message) = @_;
    if ($saving_page_started) {
        print qq{<script>window.location.href="./index.cgi?form=$form";</script>};
        STDOUT->flush();
        LoxBerry::Web::lbfooter();
        exit;
    }

    $template->param( "SAVING", 0);
    $template->param( "SAVE", 1);
    $template->param( "SAVEMESSAGE", $message);

    LoxBerry::Web::lbheader($L{'SETTINGS.LABEL_PLUGINTITLE'} . " V$version", "https://wiki.loxberry.de/plugins/weather4loxone/start", "help.html");
    print $template->output();
    STDOUT->flush();
    LoxBerry::Web::lbfooter();
    exit;
}
