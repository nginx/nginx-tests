#!/usr/bin/perl

# (C) Vadim Zhestikov
# (C) Nginx, Inc.

# Tests for browser module.

###############################################################################

use warnings;
use strict;

use Test::More;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

my $t = Test::Nginx->new()->has(qw/http browser/)->plan(4)
	->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    modern_browser        msie 5.0;
    modern_browser_value  modern;

    add_header X-Modern   $modern_browser;
    add_header X-Ancient  $ancient_browser;

    server {
        listen       127.0.0.1:8080;
        server_name  inherit;

        location /loc.html { }
    }

    server {
        listen       127.0.0.1:8080;
        server_name  redefine;

        modern_browser  msie 7.0;
    }
}

EOF

$t->write_file('index.html', '');
$t->write_file('loc.html', '');
$t->run();

###############################################################################

my $msie6 = 'Mozilla/4.0 (compatible; MSIE 6.0; Windows NT 5.1)';
my $msie8 = 'Mozilla/4.0 (compatible; MSIE 8.0; Windows NT 6.1)';

# a locally defined modern_browser replaces the one of the http block

like(get('/', 'redefine', $msie8), qr/^X-Modern: modern/m,
	'modern browser redefined');
like(get('/', 'redefine', $msie6), qr/^X-Ancient: 1/m,
	'ancient browser redefined');

# modern_browser defined in the http block is honoured when inherited

TODO: {
local $TODO = 'not yet';

like(get('/', 'inherit', $msie6), qr/^X-Modern: modern/m,
	'modern browser inherited');
like(get('/loc.html', 'inherit', $msie6), qr/^X-Modern: modern/m,
	'modern browser inherited in location');

}

###############################################################################

sub get {
	my ($uri, $host, $ua) = @_;
	return http(<<EOF);
GET $uri HTTP/1.0
Host: $host
User-Agent: $ua

EOF
}

###############################################################################
