#!/usr/bin/perl

# (C) Nginx, Inc.

# Tests for http proxy module, failure accounting with proxy_next_upstream
# when switching to the next upstream server is not possible.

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

my $t = Test::Nginx->new()->has(qw/http proxy rewrite/)->plan(4);

$t->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    upstream u {
        server 127.0.0.1:8081 max_fails=1 fail_timeout=60s;
        server 127.0.0.1:8082;
    }

    upstream u2 {
        server 127.0.0.1:8081 max_fails=1 fail_timeout=60s;
        server 127.0.0.1:8082;
    }

    upstream u3 {
        server 127.0.0.1:8081 max_fails=1 fail_timeout=60s;
        server 127.0.0.1:8082;
    }

    upstream u4 {
        server 127.0.0.1:8081 max_fails=1 fail_timeout=60s;
        server 127.0.0.1:8082;
    }

    server {
        listen       127.0.0.1:8080;
        server_name  localhost;

        location /unbuffered {
            proxy_pass http://u;
            proxy_request_buffering off;
            proxy_next_upstream error timeout non_idempotent http_502;
        }

        location /post {
            proxy_pass http://u4;
            proxy_next_upstream http_502;
        }

        location /last {
            proxy_pass http://u2;
            proxy_next_upstream http_502;
            proxy_next_upstream_tries 1;
        }

        location /404 {
            proxy_pass http://u3;
            proxy_next_upstream http_404;
            proxy_next_upstream_tries 1;
        }
    }

    server {
        listen       127.0.0.1:8081;
        server_name  localhost;

        location / {
            return 502;
        }

        location /404 {
            return 404;
        }
    }

    server {
        listen       127.0.0.1:8082;
        server_name  localhost;

        location / {
            return 200;
        }
    }
}

EOF

$t->run();

###############################################################################

# request body is not yet read when the response is received,
# so switching to the next server is not possible

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

is(join(' ', map { unbuffered() } 1 .. 6), '502 200 200 200 200 200',
	'unbuffered body failure accounted');

# switching is not possible for non-idempotent requests

is(join(' ', map { status(http_post('/post')) } 1 .. 6),
	'502 200 200 200 200 200', 'non-idempotent failure accounted');

# switching is not possible as it is the last try

is(join(' ', map { status(http_get('/last')) } 1 .. 6),
	'502 200 200 200 200 200', 'last try failure accounted');

}

# 404 is not a failure, the server is not excluded

is(join(' ', map { status(http_get('/404')) } 1 .. 6),
	'404 200 404 200 404 200', 'last try 404 not accounted as failure');

###############################################################################

sub unbuffered {
	return status(http(<<EOF, sleep => 0.2, body => '0123456789'));
POST /unbuffered HTTP/1.0
Host: localhost
Content-Length: 10

EOF
}

sub http_post {
	my ($uri) = @_;
	return http(<<EOF);
POST $uri HTTP/1.0
Host: localhost
Content-Length: 0

EOF
}

sub status {
	my ($r) = @_;
	return 'undef' unless defined $r;
	return $r =~ /^HTTP\/1\.\d (\d+)/ ? $1 : 'unknown';
}

###############################################################################
