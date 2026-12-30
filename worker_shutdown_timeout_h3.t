#!/usr/bin/perl

# (C) Nginx, Inc.

# Tests for worker_shutdown_timeout directive with HTTP/3.

###############################################################################

use warnings;
use strict;

use Test::More;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;
use Test::Nginx::HTTP3;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

my $t = Test::Nginx->new()->has(qw/http http_v3 cryptx proxy/)
	->has_daemon('openssl')->plan(8);

$t->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;
worker_shutdown_timeout 100ms;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    keepalive_timeout 10s;
    client_header_timeout 10s;
    proxy_read_timeout 10s;

    ssl_certificate_key localhost.key;
    ssl_certificate localhost.crt;

    server {
        listen       127.0.0.1:%%PORT_8980_UDP%% quic;
        server_name  localhost;

        location / {
            return 200 "OK\n";
        }

        location /slow {
            proxy_pass http://127.0.0.1:%%PORT_8081%%;
        }
    }
}

EOF

$t->write_file('openssl.conf', <<EOF);
[ req ]
default_bits = 2048
encrypt_key = no
distinguished_name = req_distinguished_name
[ req_distinguished_name ]
EOF

my $d = $t->testdir();

foreach my $name ('localhost') {
	system('openssl req -x509 -new '
		. "-config $d/openssl.conf -subj /CN=$name/ "
		. "-out $d/$name.crt -keyout $d/$name.key "
		. ">>$d/openssl.out 2>&1") == 0
		or die "Can't create certificate for $name: $!\n";
}

$t->run_daemon(\&http_silent_daemon);
$t->run()->waitforsocket('127.0.0.1:' . port(8081));

###############################################################################

# 1. In-flight request with silent upstream and unacknowledging client

my $s = Test::Nginx::HTTP3->new();
$s->{send_ack} = 0;
ok(defined $s->new_stream({ path => '/slow' }), 'HTTP/3 in-flight request');

# 2. In-flight request where client keeps connection alive with PINGs

my $s_ping = Test::Nginx::HTTP3->new();
$s_ping->{send_ack} = 0;
ok(defined $s_ping->new_stream({ path => '/slow' }),
	'HTTP/3 pinging request');

# 3. Completed request where client never ACKs response FIN

my $s_fin = Test::Nginx::HTTP3->new();
$s_fin->{send_ack} = 0;
ok(defined $s_fin->new_stream({ path => '/' }), 'HTTP/3 unacked response');

# 4. Partial request headers and QPACK dynamic table blocked stream

my $s_hdr = Test::Nginx::HTTP3->new();
$s_hdr->{send_ack} = 0;
$s_hdr->raw_write($s_hdr->build_stream("\x01\x40\x64\x00", sid => 0,
	start => 1));
ok(defined $s_hdr->new_stream({ path => '/', ric => 2 }, 4),
	'HTTP/3 partial and blocked headers');

# Reload NGINX so old worker enters shutting down state

$t->reload();

# worker_shutdown_timeout (100ms) expires while requests are in-flight.
# Send periodic PINGs without acknowledging anything, and verify that
# CONNECTION_CLOSE is received and the old worker exits promptly rather
# than waiting for keepalive_timeout / proxy_read_timeout (10s).

my $exited = 0;
for (1 .. 30) {
	eval { $s_ping->ping(); };
	if ($t->read_file('error.log') =~ /\bexiting\b/) {
		$exited = 1;
		last;
	}
	select undef, undef, undef, 0.1;
}

ok($exited, 'old worker exited within shutdown timeout');

my $frames = $s->read(all => [{ type => 'CONNECTION_CLOSE' }]);

my ($frame) = grep { $_->{type} eq 'CONNECTION_CLOSE' } @$frames;
ok($frame, 'shutdown timeout CONNECTION_CLOSE received');
is($frame ? $frame->{'phrase'} : '', 'shutdown timeout',
	'shutdown timeout phrase');

like($t->read_file('access.log'), qr/"GET \/slow HTTP\/3\.0" (?!504)\d{3} /,
	'request terminated');

###############################################################################

sub http_silent_daemon {
	my $server = IO::Socket::INET->new(
		Proto => 'tcp',
		LocalAddr => '127.0.0.1:' . port(8081),
		Listen => 5,
		Reuse => 1
	)
		or die "Can't create listening socket: $!\n";

	while (my $client = $server->accept()) {
		$client->autoflush(1);
		while (<$client>) { }
	}
}

###############################################################################
