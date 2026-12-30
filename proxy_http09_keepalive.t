#!/usr/bin/perl

# (C) Phuc Duong

# Tests for proxy: a response without a status line is passed to HTTP/1.x
# clients as HTTP/0.9.  It has no framing, so the client connection
# must be closed after it, both when proxied and when cached.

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

my $t = Test::Nginx->new()->has(qw/http proxy cache rewrite/)->plan(8)
	->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    proxy_cache_path  %%TESTDIR%%/cache  levels=1:2 keys_zone=NAME:1m;

    server {
        listen       127.0.0.1:8080;
        server_name  localhost;

        location /raw {
            proxy_pass http://127.0.0.1:8081;
        }

        location /cached {
            proxy_pass http://127.0.0.1:8081;
            proxy_cache NAME;
            proxy_cache_valid any 1m;
        }

        location /next {
            return 200 "NEXT";
        }
    }
}

EOF

$t->run_daemon(\&http_daemon);
$t->run()->waitforsocket('127.0.0.1:' . port(8081));

###############################################################################

my $r = pair('/next');
like($r, qr/NEXT.*NEXT/s, 'keepalive control');

$r = pair('/raw');
like($r, qr/^SEE-THIS/, 'no status line');
TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

unlike($r, qr/NEXT/, 'no status line - connection closed');

}

$r = pair('/cached');
like($r, qr/^SEE-THIS/, 'cache miss');
TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

unlike($r, qr/NEXT/, 'cache miss - connection closed');

}

$r = pair('/cached');
like($r, qr/^SEE-THIS/, 'cache hit');
TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

unlike($r, qr/NEXT/, 'cache hit - connection closed');

}

$t->stop_daemons();
like(pair('/cached'), qr/^SEE-THIS/, 'cached indeed');

###############################################################################

sub pair {
	my ($uri) = @_;
	return http("GET $uri HTTP/1.1" . CRLF . 'Host: localhost' . CRLF . CRLF
		. 'GET /next HTTP/1.1' . CRLF . 'Host: localhost' . CRLF
		. 'Connection: close' . CRLF . CRLF);
}

sub http_daemon {
	my $server = IO::Socket::INET->new(
		Proto => 'tcp',
		LocalHost => '127.0.0.1:' . port(8081),
		Listen => 5,
		Reuse => 1
	)
		or die "Can't create listening socket: $!\n";

	local $SIG{PIPE} = 'IGNORE';

	while (my $client = $server->accept()) {
		$client->autoflush(1);
		while (<$client>) { last if /^\x0d?\x0a?$/; }
		print $client 'SEE-THIS';
		close $client;
	}
}

###############################################################################
