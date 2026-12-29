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

use LoxBerry::System;
use LoxBerry::Web;
use CGI::Carp qw(fatalsToBrowser);
use CGI;
use LWP::UserAgent;
use utf8;
use URI::Escape;
use Encode qw(encode_utf8);
use lib "$lbpbindir/lib";
use Weather4Lox::Input qw(safe_name html_escape js_attr location_results);
use warnings;
use strict;

##########################################################################
# Variables
##########################################################################

our $cfg;
our $pphrase;
our $lang;
our $template_title;
our $installdir;
our $planguagefile;
our $table;
our $version;
our $search;
our $queryurl;
our $res;
our $ua;
our $i;
our $results;
our $lat;
our $long;
our $numrestotal;
our $template;
our $city;
our $country;
our $addon;

##########################################################################
# Read Settings
##########################################################################

# Version of this script
$version = "4.7.0.0";

# Language
our $lang = lblanguage();

#########################################################################
# Parameter
#########################################################################

my $cgi = CGI->new;
$cgi->import_names('R');

$search = $R::search;

# Template
my $template = HTML::Template->new(
    filename => "$lbptemplatedir/addresslist.html",
    global_vars => 1,
    loop_context_vars => 1,
    die_on_bad_params => 0,
    #associate => $cfg,
);

# Prefix of the field IDs in the settings form, used in HTML and JavaScript
my $service = safe_name($R::service, "server");
$template->param( "SERVICE", $service);

##########################################################################
# Language Settings
##########################################################################

# Read translations
my %L = LoxBerry::System::readlanguage($template, "language.ini");

##########################################################################
# Main program
##########################################################################

if ($search) {

  my $lang = lblanguage();
  $search = uri_escape($search);
  $queryurl = "https://nominatim.openstreetmap.org/search?q=$search&format=json&addressdetails=1&accept-language=$lang";

  # If we received a query, send it to Google API
  $ua = new LWP::UserAgent;
  $ua->agent("Weather4Lox-LoxBerry/4.15 (LoxBerry Plugin; contact: loxberry.de)");
  $ua->default_header('Accept' => 'application/json');
  $res = $ua->get($queryurl);

  # JSON Answer - with error handling for HTTP failures and invalid responses
  my ($decoded_json, $error) = location_results($res);
  if (defined $error) {
    $table = "<tr><td>" . html_escape($error) . "</td></tr>\n";
    $template->param( "TABLE", $table);
    LoxBerry::Web::head();
    print $template->output();
    LoxBerry::Web::foot();
    exit;
  }

  # Count results
  $numrestotal = 0;
  for my $results( @{$decoded_json} ){
    $numrestotal++;
  }

  if (!$numrestotal) {
    $table = "<tr><td align=\"center\">" . $L{'SETTINGS.HINT_NO_SEARCH_RESULTS'} . "</td></tr>\n";
  } else { 
    $i = 1;
      for $results( @{$decoded_json} ){
        $city = $results->{address}->{city}
            || $results->{address}->{town}
            || $results->{address}->{village}
            || $results->{address}->{hamlet}
            || $results->{address}->{municipality}
            || $results->{address}->{island}          # e.g. Fuerteventura, Mallorca
            || $results->{address}->{archipelago}     # e.g. Canary Islands
            || $results->{address}->{county}          # e.g. administrative county
            || $results->{address}->{region}          # e.g. regional name
            || $results->{address}->{state}           # e.g. state or province
            || $results->{address}->{suburb}          # e.g. city district
            || $results->{address}->{neighbourhood}   # e.g. neighbourhood
            || "";
        $country = $results->{address}->{country} || "";

        # For some edge cases (e.g. natural features like mountains or seas), there may be no city/town/village,
        #  but the "name" field contains a useful name for the location. Use it as city if available and not identical to country name.
        if (!$city) {
            $city = $results->{name} || "-";
        }

        $lat = sprintf "%.6f", $results->{lat};
        $long = sprintf "%.6f", $results->{lon};
        # Build field ID prefix: for "server" service, coord fields have no prefix
        my $coord_prefix = ($service eq "server") ? "" : $service;

        # Escape city/country for the JS single-quoted strings inside onClick="..."
        # The results are character strings, the page is printed as UTF-8 bytes.
        my $city_js    = encode_utf8(js_attr($city));
        my $country_js = encode_utf8(js_attr($country));
        # Add City and Country update
        $addon = "";
        if ($service eq "server") {
          $addon = ";window.opener.document.getElementById('city').value = '$city_js'";
          $addon = $addon . ";window.opener.document.getElementById('country').value = '$country_js'";
        } else {
          $addon = ";window.opener.document.getElementById('" . $service . "city').value = '$city_js'";
          $addon = $addon . ";window.opener.document.getElementById('" . $service . "country').value = '$country_js'";
        }
        $table = $table . "<tr><td align=\"right\">$i\.</td><td>" . encode_utf8(html_escape($results->{display_name})) . "</td>\n";
        $table = "$table" ."<td style=\"vertical-align: middle; text-align: center\"><button type=\"button\" data-role=\"button\" data-inline=\"true\" data-mini=\"true\" onClick=\"window.opener.document.getElementById('" . $coord_prefix . "coordlat').value = '$lat';window.opener.document.getElementById('" . $coord_prefix . "coordlong').value = '$long';window.opener.document.getElementById('" . $coord_prefix . "city').value = '$city_js';window.opener.document.getElementById('" . $coord_prefix . "country').value = '$country_js'$addon;window.close()\"> <font size=\"-1\">" . $L{'SETTINGS.BUTTON_APPLY'} .  "</font></button></td></tr>\n";
        $i++;
      };
  }

  $template->param( "TABLE", $table);
}

LoxBerry::Web::head();
print $template->output();
LoxBerry::Web::foot();

exit;
