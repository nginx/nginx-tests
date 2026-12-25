#!/usr/bin/perl

# (C) Nginx, Inc.

# Tests for sticky upstreams ('route' method) with drain feature.

###############################################################################

use warnings;
use strict;

use Test::More;

use Socket qw/ CRLF /;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

my $t = Test::Nginx->new()->has(qw/http proxy rewrite upstream_sticky/);

$t->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    upstream u {
        server 127.0.0.1:8081 route=1;
        server 127.0.0.1:8082 route=2;
        server 127.0.0.1:8083 route=3;
        server 127.0.0.1:8084 route=4;
        sticky route $arg_sticky;
    }

    upstream u2 {
        server 127.0.0.1:8085 route=5 drain max_fails=0;
        server 127.0.0.1:8087 route=7 max_fails=0;
        sticky route $arg_sticky;
    }

    upstream u3 {
        server 127.0.0.1:8086 route=6 drain max_fails=0;
        server 127.0.0.1:8087 route=7 max_fails=0;
        sticky route $arg_sticky;
    }

    server {
        listen       127.0.0.1:8081;
        listen       127.0.0.1:8082;
        listen       127.0.0.1:8083;
        listen       127.0.0.1:8084;
        listen       127.0.0.1:8087;
        server_name  localhost;

        location / {
            return 200 "backend_$server_port";
        }
    }

    server {
        listen       127.0.0.1:8086;
        server_name  localhost;

        return 503;
    }

    server {
        listen       127.0.0.1:8080;
        server_name  localhost;

        location / {
            proxy_pass http://u;
        }

        location /next {
            proxy_pass http://u2;
            add_header X-Upstream $upstream_addr always;
        }

        location /next_503 {
            proxy_pass http://u3;
            proxy_next_upstream http_503;
            add_header X-Upstream $upstream_addr always;
        }

        location /next_tries {
            proxy_pass http://u2;
            proxy_next_upstream_tries 1;
            add_header X-Upstream $upstream_addr always;
        }
    }
}

EOF

$t->try_run('no sticky upstream')->plan(12);

###############################################################################

my ($p0, $p1, $p2, $p3, $p4) = (port(8080), port(8081), port(8082), port(8083),
	port(8084));
my ($p5, $p6, $p7) = (port(8085), port(8086), port(8087));

is(rr('/', 16), (join ' ', map { $p1, $p2, $p3, $p4 } (1 .. 4)),
	'new requests rr');

is(sticky('/', 'sticky=1', 4), "$p1 $p1 $p1 $p1", 'sticky');

my $conf = $t->read_file('nginx.conf');

$conf =~ s/(:$p1 route=.*);/$1 drain;/;
$t->write_file('nginx.conf', $conf);

ok(reload($t, 1), 'reload - 1');

is(sticky('/', 'sticky=1', 4), "$p1 $p1 $p1 $p1", 'still sticky');

is(rr('/', 12), (join ' ', map { $p2, $p3, $p4 } (1 .. 4)), 'drained never rr');

$conf =~ s/server\s.*:$_\s.*;// for ($p2, $p3, $p4);
$t->write_file('nginx.conf', $conf);

ok(reload($t, 2), 'reload - 2');

is(sticky('/', 'sticky=1', 4), "$p1 $p1 $p1 $p1", 'still sticky - single');

# a request bound to a draining server is passed to the next server on failure

my $r = http_get('/next?sticky=5');

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

like($r, qr/^HTTP\/1\.[01] 200/m, 'drain next - status');
like($r, qr/X-Upstream: 127\.0\.0\.1:$p5, 127\.0\.0\.1:$p7/,
	'drain next - upstreams');
like($r, qr/backend_$p7/, 'drain next - response');

like(http_get('/next_503?sticky=6'),
	qr/X-Upstream: 127\.0\.0\.1:$p6, 127\.0\.0\.1:$p7\x0d?$/m,
	'drain next - http_503');

}

like(http_get('/next_tries?sticky=5'), qr/X-Upstream: 127\.0\.0\.1:$p5\x0d?$/m,
	'drain next - tries limit');

###############################################################################

sub rr {
	my ($uri, $num) = @_;
	return join ' ', map { get_backend($uri) } (1 .. $num);
}

sub sticky {
	my ($uri, $key, $num) = @_;
	return join ' ', map { get_backend("$uri?$key") } (1 .. $num);
}

sub get_backend {
	my ($uri) = @_;
	return http_get($uri) =~ /backend_(\d+)/ && $1;
}

sub reload {
	my ($t, $exp) = @_;

	$t->reload();

	for (1 .. 30) {
		my @count = $t->read_file('error.log') =~ /exited with code/g;
		return 1 if @count == $exp;
		select undef, undef, undef, 0.2;
	}
}

###############################################################################
