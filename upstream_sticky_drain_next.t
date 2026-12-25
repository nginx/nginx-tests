#!/usr/bin/perl

# (C) Nginx, Inc.

# Tests for sticky upstreams with draining servers and next upstream.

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

my $t = Test::Nginx->new()->has(qw/http proxy rewrite upstream_sticky/)
	->has(qw/upstream_least_conn/)->plan(9);

$t->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    upstream u {
        server 127.0.0.1:8081 route=1 max_fails=0 drain;
        server 127.0.0.1:8082 route=2;
        sticky route $arg_sticky;
    }

    upstream u_lc {
        least_conn;
        server 127.0.0.1:8081 route=1 max_fails=0 drain;
        server 127.0.0.1:8082 route=2;
        sticky route $arg_sticky;
    }

    upstream u_backup {
        server 127.0.0.1:8081 route=1 max_fails=0 drain;
        server 127.0.0.1:8082 route=2 backup;
        sticky route $arg_sticky;
    }

    upstream u_drain_backup {
        server 127.0.0.1:8081 route=2 max_fails=0;
        server 127.0.0.1:8082 route=1 backup drain;
        sticky route $arg_sticky;
    }

    upstream u_dead {
        server 127.0.0.1:8082 route=1 drain;
        server 127.0.0.1:8081 route=2 max_fails=0;
        sticky route $arg_sticky;
    }

    server {
        listen       127.0.0.1:8080;
        server_name  localhost;

        add_header X-Upstream $upstream_addr always;

        location / {
            proxy_pass http://u;
        }

        location /status {
            proxy_pass http://u;
            proxy_next_upstream http_503;
        }

        location /tries {
            proxy_pass http://u;
            proxy_next_upstream_tries 1;
        }

        location /lc {
            proxy_pass http://u_lc;
        }

        location /backup {
            proxy_pass http://u_backup;
        }

        location /drain_backup {
            proxy_pass http://u_drain_backup;
        }

        location /dead {
            proxy_pass http://u_dead;
        }
    }

    server {
        listen       127.0.0.1:8081;
        server_name  localhost;

        location / {
            return 444;
        }

        location /status {
            return 503;
        }
    }

    server {
        listen       127.0.0.1:8082;
        server_name  localhost;

        location / {
            return 200 OK;
        }
    }
}

EOF

$t->run();

###############################################################################

my ($p1, $p2) = (port(8081), port(8082));

is(tried('/?sticky=1'), "200 $p1 $p2", 'draining next');
is(tried('/status?sticky=1'), "200 $p1 $p2", 'draining next status');
is(tried('/lc?sticky=1'), "200 $p1 $p2", 'draining next least_conn');
is(tried('/backup?sticky=1'), "200 $p1 $p2", 'draining next backup');
is(tried('/drain_backup?sticky=1'), "200 $p1 $p2", 'next to draining backup');

# number of tries is still limited

is(tried('/tries?sticky=1'), "502 $p1", 'draining next tries');

# draining server is not counted for requests not bound to it

is(tried('/'), "200 $p2", 'not bound');
is(tried('/dead'), "502 $p1", 'not bound next');

$t->stop();

unlike($t->read_file('error.log'), qr/no live upstreams/, 'no extra tries');

###############################################################################

sub tried {
	my ($uri) = @_;
	my $r = http_get($uri);
	my ($code) = $r =~ m!^HTTP/1.1 (\d+)!;
	my ($addr) = $r =~ m!X-Upstream: (.*?)\x0d?$!m;
	return join ' ', $code, $addr =~ /:(\d+)/g;
}

###############################################################################
