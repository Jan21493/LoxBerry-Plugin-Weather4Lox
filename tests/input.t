#!/usr/bin/perl

# Checks for values from forms, URLs, online services and the configuration.

use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../bin/lib";
use Weather4Lox::Input qw(is_interval interval_or safe_name html_escape js_attr);

my @bad_intervals = ('5;id', '5 5', '5|id', '$(id)', '`id`', "5\n", "5\nid", '-5', '1.5', 'abc', '1441', '99999', "\x{0665}");
my @bad_names = ('../dark', 'dark/x', 'a.b', 'a b', '"><b>', "x'", 'a&b', "dark\n", '-dark', '', undef);

subtest 'is_interval' => sub {
    ok(is_interval($_), 'accepts ' . ($_ // 'undef')) for undef, '', 0, 1, 15, 24, 60, 1440;
    ok(!is_interval($_), 'rejects ' . explain_text($_)) for @bad_intervals;
};

subtest 'interval_or' => sub {
    is(interval_or(5, 15), 5, 'a set interval is used');
    is(interval_or($_, 15), 15, 'default for ' . explain_text($_)) for undef, '', 0, '0', '00', @bad_intervals;
};

subtest 'safe_name' => sub {
    is(safe_name($_, 'x'), $_, "accepts $_") for qw(ocean dark de at naturalistic server new-style my_theme2);
    is(safe_name($_, 'x'), 'x', 'default for ' . explain_text($_)) for @bad_names;
    is(safe_name('../dark'), undef, 'undef without a default');
};

subtest 'escaping' => sub {
    is(html_escape(q{<a href="x">'&'</a>}), '&lt;a href=&quot;x&quot;&gt;&#39;&amp;&#39;&lt;/a&gt;', 'html_escape');
    is(html_escape(undef), '', 'html_escape without a value');
    is(html_escape("Wei\x{df}enbach"), "Wei\x{df}enbach", 'umlauts stay as they are');
    is(js_attr(q{L'Aquila}), q{L\&#39;Aquila}, 'single quote');
    is(js_attr(q{a"b\\c}), q{a&quot;b\\\\c}, 'double quote and backslash');
    is(js_attr("a\r\nb"), 'a b', 'line break');
};

# The shipped names must pass the check
subtest 'shipped themes, languages and icon sets' => sub {
    my $root = "$FindBin::Bin/..";
    my @names = map { m{([^/]+)/([^/.]+)\.main\.html$} ? ($1, $2) : () } glob("$root/templates/themes/*/*.main.html");
    push @names, map { m{([^/]+)\.theme\.html$} ? $1 : () } glob("$root/webfrontend/html/*.theme.html");
    push @names, map { m{lang-([^/]+)\.json$} ? $1 : () } glob("$root/webfrontend/html/lang-*.json");
    push @names, map { m{([^/]+)$} } grep { -d } glob("$root/webfrontend/html/icons/*");
    my %seen;
    @names = grep { !$seen{$_}++ } @names;
    cmp_ok(scalar @names, '>', 20, 'names found');
    is(safe_name($_), $_, $_) for @names;
};

subtest 'use in the scripts' => sub {
    my $fetch = source('bin/fetch.pl');
    unlike($fetch, qr/run_grabber\s*\(\s*["']/, 'fetch.pl passes every command as a list');
    unlike($fetch, qr/system\s*\(/, 'fetch.pl does not use a shell');
    unlike($fetch, qr/param\("SERVER\.CRON[A-Z_]*"\)\s*(?:\|\||;)/, 'fetch.pl checks every interval');

    my $save = source('webfrontend/htmlauth/ajax-save.cgi');
    my ($checked) = $save =~ /for my \$k \(qw\(([^)]+)\)\) \{\s*die "Invalid interval/;
    my %checked = map { $_ => 1 } split ' ', $checked // '';
    ok($checked{$_}, "ajax-save.cgi checks $_") for $save =~ /"SERVER\.CRON[A-Z_]*", \$R->\{(\w+)\}/g;

    for my $file (qw(geolocation.cgi mslocation.cgi)) {
        like(source("webfrontend/htmlauth/$file"), qr/\$service = safe_name\(/, "$file checks the service");
    }
    my $show = source('webfrontend/htmlauth/show.cgi');
    like($show, qr/\$$_\s+= safe_name\(\$query\{$_\}/, "show.cgi checks $_") for qw(theme iconset lang);
};

done_testing();

sub explain_text {
    my ($text) = @_;
    return 'undef' unless defined $text;
    $text =~ s/([^ -~])/sprintf('\\x{%x}', ord($1))/ge;
    return "'$text'";
}

sub source {
    my ($file) = @_;
    open(my $fh, '<', "$FindBin::Bin/../$file") or die "$file: $!";
    local $/;
    return scalar <$fh>;
}
