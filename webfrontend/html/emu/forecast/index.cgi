#!/usr/bin/perl
use warnings;
use strict;
use lib '/opt/loxberry/libs/perllib';

use LoxBerry::System;
use LoxBerry::Log;
require "$lbpbindir/weather4lox_log.pl";

# Log every Miniserver request into the daily Emulator log (shared with
# cloudemu.sh) instead of creating a new log file per request.
my $log = startWeatherLog(
	package => 'weather4lox',
	name    => 'Emulator',
	logdir  => $lbplogdir,
	message => 'Cloud Weather Emulator',
	daily   => 1,
);

my $requestinfo = "$ENV{'REMOTE_ADDR'} $ENV{'REQUEST_METHOD'} $ENV{'REQUEST_URI'} $ENV{'QUERY_STRING'} $ENV{'HTTP_USER_AGENT'}";

print "content-type: text/plain\r\n\r\n";

if ( -e "index.txt" ) {
	print LoxBerry::System::read_file("index.txt");
	LOGOK ("Weather data was requested from $requestinfo: Response sent");
} else {
	LOGWARN ("$requestinfo: Data currently not available");
}
