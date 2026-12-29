#!/usr/bin/perl

# (C) Nginx, Inc.

# Tests for sticky upstreams with draining servers and next upstream.

###############################################################################

use warnings;
use strict;

use Test::More;

use IO::Select;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

my $t = Test::Nginx->new()->has(qw/http proxy rewrite upstream_sticky/)
	->has(qw/map upstream_hash upstream_least_conn/)->plan(13);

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

    map $arg_sticky $key {
        "~^(?<sid>\w+)$"  key;
    }

    upstream u_hash {
        hash $key;
        server 127.0.0.1:8081 route=1 max_fails=0;
        server 127.0.0.1:8082 route=2;
        sticky route $sid;
    }

    upstream u_busy {
        server 127.0.0.1:8083 route=1 max_conns=1 max_fails=0 drain;
        server 127.0.0.1:8084 route=2 max_fails=0 weight=9;
        server 127.0.0.1:8082 route=3;
        sticky route $arg_sticky;
    }

    upstream u_failed {
        server 127.0.0.1:8083 route=1 fail_timeout=2s drain;
        server 127.0.0.1:8084 route=2 max_fails=0 weight=9;
        server 127.0.0.1:8082 route=3;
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

        location /hash {
            proxy_pass http://u_hash;
        }

        location /busy {
            proxy_pass http://u_busy;
            proxy_buffering off;
        }

        location /failed {
            proxy_pass http://u_failed;
        }

        location /failed/first {
            proxy_pass http://u_failed;
            proxy_next_upstream_tries 1;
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

$t->run_daemon(\&http_daemon, port(8083), port(8084));
$t->run();

$t->waitforsocket('127.0.0.1:' . port(8083));
$t->waitforsocket('127.0.0.1:' . port(8084));

###############################################################################

my ($p1, $p2, $p3, $p4) = (port(8081), port(8082), port(8083), port(8084));

is(tried('/?sticky=1'), "200 $p1 $p2", 'draining next');
is(tried('/status?sticky=1'), "200 $p1 $p2", 'draining next status');
is(tried('/lc?sticky=1'), "200 $p1 $p2", 'draining next least_conn');
is(tried('/backup?sticky=1'), "200 $p1 $p2", 'draining next backup');
is(tried('/drain_backup?sticky=1'), "200 $p1 $p2", 'next to draining backup');

# draining server is not available at first, but is available on a retry

my $s = http_get('/busy/hold?sticky=1', start => 1);
IO::Select->new($s)->can_read(5);

is(tried('/busy?sticky=1'), "200 $p4 $p3 $p2", 'draining max_conns');

http_get('/failed/first?sticky=1');

is(tried('/failed?sticky=1'), "200 $p4 $p3 $p2", 'draining fail_timeout');

# number of tries is still limited

is(tried('/tries?sticky=1'), "502 $p1", 'draining next tries');

# draining server is not counted for requests not bound to it

is(tried('/'), "200 $p2", 'not bound');
is(tried('/dead'), "502 $p1", 'not bound next');

# variable set while hash key is evaluated

is(tried('/hash?sticky=1'), "200 $p1 $p2", 'variable from hash');
is(tried('/hash?sticky=2'), "200 $p2", 'variable from hash, other server');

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

sub http_daemon {
	my (@ports) = @_;
	my $sel = IO::Select->new();
	my $held;

	for my $port (@ports) {
		$sel->add(IO::Socket::INET->new(
			Proto => 'tcp',
			LocalHost => "127.0.0.1:$port",
			Listen => 5,
			Reuse => 1
		))
			or die "Can't create listening socket: $!\n";
	}

	local $SIG{PIPE} = 'IGNORE';

	while (my @ready = $sel->can_read) {
		foreach my $server (@ready) {
			my $client = $server->accept() or next;
			$client->autoflush(1);

			my $uri = '';

			while (<$client>) {
				$uri = $1 if /^GET (\S+)/;
				last if (/^\x0d?\x0a?$/);
			}

			if ($uri =~ m!^/busy/hold!) {
				print $client "HTTP/1.1 200 OK\x0d\x0a" .
					"Content-Length: 1\x0d\x0a\x0d\x0a";
				$held = $client;
				next;
			}

			if ($client->sockport() == port(8084)) {

				# make draining server available before closing

				if ($uri =~ m!^/busy!) {
					close $held;
					select undef, undef, undef, 0.2;

				} else {
					select undef, undef, undef, 3.2;
				}
			}

			close $client;
		}
	}
}

###############################################################################
