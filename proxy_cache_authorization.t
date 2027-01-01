#!/usr/bin/perl

# (C) Ievgen Bondarenko

# Tests for http proxy cache, responses to requests with Authorization.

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

my $t = Test::Nginx->new()->has(qw/http proxy cache rewrite/)->plan(16)
	->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    proxy_cache_path   %%TESTDIR%%/cache  keys_zone=NAME:1m;

    server {
        listen       127.0.0.1:8080;
        server_name  localhost;

        add_header  X-Cache-Status  $upstream_cache_status;

        proxy_cache  NAME;

        location / {
            proxy_pass  http://127.0.0.1:8081;
        }

        location /valid {
            proxy_pass  http://127.0.0.1:8081;
            proxy_cache_valid  any 1m;
        }

        location /ignore {
            proxy_pass  http://127.0.0.1:8081;
            proxy_cache_valid  any 1m;
            proxy_ignore_headers  Cache-Control;
        }

        location /error {
            proxy_pass  http://127.0.0.1:8081;
            proxy_intercept_errors on;
            error_page 404 = /fallback;
        }

        location /fallback {
            proxy_cache off;
            return 204;
        }
    }

    server {
        listen       127.0.0.1:8081;
        server_name  localhost;

        location /max-age {
            add_header Cache-Control max-age=60;
            return 204;
        }

        location /expires {
            add_header Expires "Thu, 31 Dec 2037 23:55:55 GMT";
            return 204;
        }

        location /public {
            add_header Cache-Control "public, max-age=60";
            return 204;
        }

        location /public-separate {
            add_header Cache-Control max-age=60;
            add_header Cache-Control public;
            return 204;
        }

        location /s-maxage {
            add_header Cache-Control s-maxage=60;
            return 204;
        }

        location /must-revalidate {
            add_header Cache-Control "max-age=60, must-revalidate";
            return 204;
        }

        location /x-accel-expires {
            add_header X-Accel-Expires 60;
            add_header Cache-Control max-age=60;
            return 204;
        }

        location /x-accel-expires-at {
            add_header Cache-Control max-age=60;
            add_header X-Accel-Expires @4102444800;
            return 204;
        }

        location /valid {
            return 204;
        }

        location /valid/max-age {
            add_header Cache-Control max-age=60;
            return 204;
        }

        location /ignore {
            add_header Cache-Control max-age=60;
            return 204;
        }

        location /t.html {
            add_header Cache-Control max-age=60;
        }

        location /error {
            add_header Cache-Control max-age=60 always;
            return 404;
        }
    }
}

EOF

$t->write_file('t.html', 'SEE-THIS');

$t->run();

###############################################################################

# RFC 9111, 3.5.  Storing Responses to Authenticated Requests

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

is(twice('/max-age'), 'MISS MISS', 'max-age');
is(twice('/expires'), 'MISS MISS', 'expires');
is(twice('/valid/max-age'), 'MISS MISS', 'max-age with proxy_cache_valid');
is(twice('/error'), 'MISS MISS', 'max-age with intercepted error');

}

is(twice('/public'), 'MISS HIT', 'public');
is(twice('/public-separate'), 'MISS HIT', 'public in a separate header');
is(twice('/s-maxage'), 'MISS HIT', 's-maxage');
is(twice('/must-revalidate'), 'MISS HIT', 'must-revalidate');

# caching enabled by nginx-specific means

is(twice('/x-accel-expires'), 'MISS HIT', 'x-accel-expires');
is(twice('/x-accel-expires-at'), 'MISS HIT', 'x-accel-expires at');
is(twice('/valid'), 'MISS HIT', 'proxy_cache_valid');
is(twice('/ignore'), 'MISS HIT', 'proxy_ignore_headers');

# a response to a request without Authorization is used for all requests

is(status(get('/t.html')), 'MISS', 'no authorization');
is(status(get('/t.html')), 'HIT', 'no authorization cached');

my $r = get('/t.html', 'Authorization: Basic dXNlcjpwYXNz');
is(status($r), 'HIT', 'authorization cached');

$r =~ /Last-Modified: ([^\x0d]+)/;
like(get('/t.html', 'Authorization: Basic dXNlcjpwYXNz',
	"If-Modified-Since: $1"), qr/ 304 /, 'authorization cached not modified');

###############################################################################

sub twice {
	my ($uri) = @_;
	return status(get($uri, 'Authorization: Basic dXNlcjpwYXNz'))
		. ' ' . status(get($uri));
}

sub status {
	my ($r) = @_;
	return $r =~ /X-Cache-Status: (\w+)/ ? $1 : '';
}

sub get {
	my ($uri, @headers) = @_;
	return http(join("\x0d\x0a", "GET $uri HTTP/1.0", 'Host: localhost',
		@headers, '', ''));
}

###############################################################################
