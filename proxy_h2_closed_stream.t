#!/usr/bin/perl

# (C) Nginx, Inc.

# Tests for HTTP/2 backend with keepalive, frames for a closed stream
# received after the connection is reused for the next request.

###############################################################################

use warnings;
use strict;

use Test::More;

use IO::Socket::INET;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;
use Test::Nginx::HTTP2;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

my $t = Test::Nginx->new()->has(qw/http http_v2 proxy upstream_keepalive/)
	->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    upstream backend {
        server 127.0.0.1:8081;
        keepalive 1;
    }

    server {
        listen       127.0.0.1:8080;
        server_name  localhost;

        location / {
            proxy_pass http://backend;
            proxy_http_version 2;
        }
    }
}

EOF

$t->run_daemon(\&http_daemon);
$t->waitforsocket('127.0.0.1:' . port(8081));

$t->try_run('no proxy_http_version 2')->plan(11);

###############################################################################

my ($r, $n);

# RFC 9113, Section 5.1: WINDOW_UPDATE or RST_STREAM frames can be received
# for a short period after a frame with the END_STREAM flag is sent, and
# PRIORITY frames in any state; such frames for the previous stream must not
# fail the next request on a reused connection

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.11');

like($r = http_get('/window1'), qr/200 OK.*SEE-THIS/s, 'window update 1');
$r =~ m/X-Connection: (\d+)/i; $n = $1;
like(http_get('/window2'), qr/200 OK.*X-Connection: $n.*SEE-THIS/si,
	'late window update for closed stream');

like($r = http_get('/rst1'), qr/200 OK.*SEE-THIS/s, 'rst stream 1');
$r =~ m/X-Connection: (\d+)/i; $n = $1;
like(http_get('/rst2'), qr/200 OK.*X-Connection: $n.*SEE-THIS/si,
	'late rst stream for closed stream');

like($r = http_get('/priority1'), qr/200 OK.*SEE-THIS/s, 'priority 1');
$r =~ m/X-Connection: (\d+)/i; $n = $1;
like(http_get('/priority2'), qr/200 OK.*X-Connection: $n.*SEE-THIS/si,
	'late priority for closed stream');

# the same, with the frame payload split across reads

like($r = http_get('/split1'), qr/200 OK.*SEE-THIS/s, 'split 1');
$r =~ m/X-Connection: (\d+)/i; $n = $1;
like(http_get('/split2'), qr/200 OK.*X-Connection: $n.*SEE-THIS/si,
	'late split window update for closed stream');

like(`grep -F '[error]' ${\($t->testdir())}/error.log`, qr/^$/s, 'no errors');

}

# other frames for a closed stream are still an error

like(http_get('/data1'), qr/200 OK.*SEE-THIS/s, 'data 1');
like(http_get('/data2'), qr/502 Bad/, 'late data for closed stream');

###############################################################################

sub http_daemon {
	my $server = IO::Socket::INET->new(
		Proto => 'tcp',
		LocalHost => '127.0.0.1:' . port(8081),
		Listen => 5,
		Reuse => 1
	)
		or die "Can't create listening socket: $!\n";

	my $ccount = 0;
	my $client;

	while ($client = $server->accept()) {
		Test::Nginx::log_core('||',
			"connection from " . $client->peerhost());
		$client->autoflush(1);
		$client->sysread(my $buf, 24) == 24 or next; # preface
		$ccount++;

		my $c = Test::Nginx::HTTP2->new(1, socket => $client,
			pure => 1, preface => "") or next;

		$c->h2_settings(0);
		$c->h2_settings(1);

		my $prev;

		while (1) {
			my $frames = $c->read(all => [{ fin => 4 }]);
			my ($frame) = grep { $_->{type} eq "HEADERS" } @$frames;
			last unless $frame;
			my $sid = $frame->{sid};
			my $uri = $frame->{headers}{':path'};

			# a frame for the previous stream, now closed

			if ($uri eq '/window2') {
				$c->h2_window(1000, $prev);

			} elsif ($uri eq '/rst2') {
				$c->h2_rst($prev, 0);

			} elsif ($uri eq '/priority2') {
				$c->h2_priority(16, $prev);

			} elsif ($uri eq '/split2') {
				my $buf = pack("x2C2xNN", 4, 0x8, $prev, 1000);
				$c->raw_write(substr($buf, 0, 11));
				select undef, undef, undef, 0.1;
				$c->raw_write(substr($buf, 11));

			} elsif ($uri eq '/data2') {
				$c->raw_write(pack("x2C3Na*", 1, 0x0, 0x1,
					$prev, 'x'));
			}

			$c->new_stream({ body_more => 1, headers => [
				{ name => ':status', value => '200' },
				{ name => 'x-connection',
					value => $ccount, mode => 2 },
				{ name => 'content-length', value => 8 },
			]}, $sid);
			$c->h2_body('SEE-THIS');

			$prev = $sid;
		}
	}
}

###############################################################################
