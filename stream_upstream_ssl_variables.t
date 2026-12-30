#!/usr/bin/perl

# (C) Nginx, Inc.

# Stream tests for upstream SSL variables: $upstream_ssl_status,
# $upstream_ssl_protocol, $upstream_ssl_cipher, $upstream_ssl_curve,
# $upstream_ssl_sigalg and $upstream_ssl_session_reused.

###############################################################################

use warnings;
use strict;

use Test::More;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;
use Test::Nginx::Stream qw/ stream /;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

my $t = Test::Nginx->new()->has(qw/stream stream_ssl stream_return/)
	->has_daemon('openssl');

plan(skip_all => 'no upstream ssl variables')
	unless $t->has_version('1.31.12');

$t->plan(16)->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
}

stream {
    %%TEST_GLOBALS_STREAM%%

    log_format upstream_ssl '$upstream_ssl_status:$upstream_ssl_protocol'
                            ':$upstream_ssl_cipher:$upstream_ssl_curve'
                            ':$upstream_ssl_sigalg'
                            ':$upstream_ssl_session_reused';

    proxy_ssl on;

    upstream next {
        server 127.0.0.1:8087;
        server 127.0.0.1:8083;
    }

    upstream hs_next {
        server 127.0.0.1:8084;
        server 127.0.0.1:8083;
    }

    server {
        listen      127.0.0.1:8088;
        proxy_pass  next;
        proxy_next_upstream on;
        access_log  %%TESTDIR%%/next.log upstream_ssl;
    }

    server {
        listen      127.0.0.1:8085;
        proxy_pass  127.0.0.1:8084;
        access_log  %%TESTDIR%%/hs_fail.log upstream_ssl;
    }

    server {
        listen      127.0.0.1:8086;
        proxy_pass  hs_next;
        proxy_next_upstream on;
        access_log  %%TESTDIR%%/hs_next.log upstream_ssl;
    }

    server {
        listen      127.0.0.1:8089;
        proxy_pass  127.0.0.1:8083;
        proxy_ssl_verify on;
        proxy_ssl_name no.match.example.com;
        proxy_ssl_trusted_certificate localhost.crt;
        access_log  %%TESTDIR%%/verify.log upstream_ssl;
    }

    server {
        listen      127.0.0.1:8080;
        proxy_pass  127.0.0.1:8083;
        proxy_ssl_session_reuse off;
        access_log  %%TESTDIR%%/ssl.log upstream_ssl;
    }

    server {
        listen      127.0.0.1:8090;
        proxy_pass  127.0.0.1:8083;
        proxy_ssl_session_reuse on;
        access_log  %%TESTDIR%%/reuse.log upstream_ssl;
    }


    server {
        listen      127.0.0.1:8082;
        proxy_pass  127.0.0.1:8084;
        proxy_ssl   off;
        access_log  %%TESTDIR%%/plain.log upstream_ssl;
    }

    server {
        listen      127.0.0.1:8083 ssl;
        return      "backend OK";

        ssl_certificate_key localhost.key;
        ssl_certificate localhost.crt;
        ssl_session_cache builtin;
    }

    server {
        listen      127.0.0.1:8084;
        return      "plain OK";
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

$t->run();

###############################################################################

# basic SSL proxy

is(stream('127.0.0.1:' . port(8080))->read(), 'backend OK', 'ssl proxy');

# SSL session resumption

is(stream('127.0.0.1:' . port(8090))->read(), 'backend OK', 'ssl session new');
is(stream('127.0.0.1:' . port(8090))->read(), 'backend OK',
	'ssl session reused');

# plain upstream

is(stream('127.0.0.1:' . port(8082))->read(), 'plain OK', 'plain proxy');

# two upstream attempts, the first one to a closed port: one value per
# attempt, comma-separated

is(stream('127.0.0.1:' . port(8088))->read(), 'backend OK', 'next upstream');

# failed SSL handshake and failed certificate verification

stream('127.0.0.1:' . port(8085))->read();
is(stream('127.0.0.1:' . port(8086))->read(), 'backend OK',
	'handshake fail next upstream');
stream('127.0.0.1:' . port(8089))->read();

# verify log output

$t->stop();

my $ssl_log = $t->read_file('ssl.log');
like($ssl_log, qr/^SUCCESS:(TLS|SSL)v[\d.]+:[\w-]+:\S+:\S+:\.$/m,
	'log - ssl variables');

TODO: {
local $TODO = 'no negotiated group'
	unless $t->has_feature('openssl:3.0.0')
	or $t->has_module('BoringSSL|AWS-LC');

like($ssl_log, qr/^[^:]+:[^:]+:[^:]+:[\w.]+:/m, 'log - ssl curve');

}

TODO: {
local $TODO = 'no sigalg before OpenSSL 3.5'
	unless $t->has_feature('openssl:3.5');

like($ssl_log, qr/^[^:]+:[^:]+:[^:]+:[^:]+:[\w.]+:/m, 'log - ssl sigalg');

}

my @reuse = split /\n/, $t->read_file('reuse.log');

like($reuse[0], qr/^SUCCESS:(TLS|SSL)v[\d.]+:[\w-]+:\S+:\S+:\.$/,
	'log - ssl session new');

TODO: {
local $TODO = 'no TLSv1.3 sessions in LibreSSL'
	if $t->has_module('LibreSSL') && $ssl_log =~ /:TLSv1\.3:/;

like($reuse[1], qr/^SUCCESS:(TLS|SSL)v[\d.]+:[\w-]+:\S+:\S+:r$/,
	'log - ssl session reused');

}

my $next_log = $t->read_file('next.log');

like($next_log, qr/^-, SUCCESS:-, (TLS|SSL)v[\d.]+:.*:-, \.$/m,
	'log - next upstream protocol');

my $hs_fail_log = $t->read_file('hs_fail.log');
like($hs_fail_log, qr/^FAILED:-:-:-:-:-$/m, 'log - failed handshake');

my $hs_next_log = $t->read_file('hs_next.log');
like($hs_next_log, qr/^FAILED, SUCCESS:-, (TLS|SSL)v[\d.]+:.*:-, \.$/m,
	'log - failed handshake next upstream');

my $verify_log = $t->read_file('verify.log');
like($verify_log, qr/^FAILED:(TLS|SSL)v[\d.]+:[\w-]+:.*:[.r]$/m,
	'log - failed verify keeps negotiated values');

my $plain_log = $t->read_file('plain.log');
like($plain_log, qr/^-:-:-:-:-:-$/m, 'log - plain upstream no ssl');

###############################################################################
