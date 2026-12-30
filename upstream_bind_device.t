#!/usr/bin/perl

# (C) Nginx, Inc.

# Tests for fastcgi_bind_device and friends.

###############################################################################

use warnings;
use strict;

use Test::More;

use IO::Socket::INET;
use Socket qw/ SOL_SOCKET /;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

my $lo = $^O eq 'darwin' ? 'lo0' : 'lo';

# before Linux 5.7, SO_BINDTODEVICE requires CAP_NET_RAW

plan(skip_all => 'SO_BINDTODEVICE not permitted') unless eval {
	my $s = IO::Socket::INET->new(Proto => 'tcp');
	setsockopt($s, SOL_SOCKET, Socket::SO_BINDTODEVICE(), $lo);
};

my $t = Test::Nginx->new()->has(qw/http fastcgi http_v2 grpc memcached/)
	->has(qw/rewrite scgi tunnel uwsgi/);

# nothing listens on port 8081: a request which ignores the directive
# gets 502, while a nonexistent device fails before connecting with 500

$t->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    server {
        listen          127.0.0.1:8080;
        server_name     localhost;

        location /fastcgi {
            fastcgi_bind_device  nodev;
            fastcgi_pass  127.0.0.1:8081;
        }

        location /grpc {
            grpc_bind_device  nodev;
            grpc_pass  127.0.0.1:8081;
        }

        location /memcached {
            set $memcached_key $uri;
            memcached_bind_device  nodev;
            memcached_pass  127.0.0.1:8081;
        }

        location /scgi {
            scgi_bind_device  nodev;
            scgi_pass  127.0.0.1:8081;
        }

        location /uwsgi {
            uwsgi_bind_device  nodev;
            uwsgi_pass  127.0.0.1:8081;
        }
    }

    server {
        listen          127.0.0.1:8082;
        server_name     localhost;

        tunnel_bind_device  nodev;
        tunnel_pass;
    }
}

EOF

$t->try_run('no fastcgi_bind_device')->plan(12);

###############################################################################

my @modules = qw/fastcgi grpc memcached scgi uwsgi/;

like(http_get("/$_"), qr/ 500 /, $_) for @modules;
like(tunnel_connect(), qr/ 500 /, 'tunnel');

$t->stop();

my $log = $t->read_file('error.log');

for (@modules) {
	like($log, qr/SO_BINDTODEVICE, nodev\) failed.*request: "GET \/$_ /,
		"$_ log");
}

like($log, qr/SO_BINDTODEVICE, nodev\) failed.*request: "CONNECT /,
	'tunnel log');

###############################################################################

sub tunnel_connect {
	my $host = '127.0.0.1:' . port(8081);

	my $s = IO::Socket::INET->new(
		Proto => 'tcp',
		PeerAddr => '127.0.0.1:' . port(8082)
	)
		or die "Can't connect to nginx: $!\n";

	return http(<<EOF, socket => $s);
CONNECT $host HTTP/1.1
Host: $host

EOF
}

###############################################################################
