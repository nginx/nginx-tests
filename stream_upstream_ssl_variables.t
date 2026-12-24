#!/usr/bin/perl

# (C) Nginx, Inc.

# Stream tests for upstream SSL variables: $upstream_ssl_protocol,
# $upstream_ssl_cipher, $upstream_ssl_curve and $upstream_ssl_sigalg.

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
	unless $t->has_version('1.31.7');

$t->plan(8)->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
}

stream {
    %%TEST_GLOBALS_STREAM%%

    log_format upstream_ssl '$upstream_ssl_protocol:$upstream_ssl_cipher'
                            ':$upstream_ssl_curve:$upstream_ssl_sigalg';

    proxy_ssl on;

    upstream next {
        server 127.0.0.1:8087;
        server 127.0.0.1:8083;
    }

    server {
        listen      127.0.0.1:8088;
        proxy_pass  next;
        proxy_next_upstream on;
        access_log  %%TESTDIR%%/next.log upstream_ssl;
    }

    server {
        listen      127.0.0.1:8080;
        proxy_pass  127.0.0.1:8083;
        proxy_ssl_session_reuse off;
        access_log  %%TESTDIR%%/ssl.log upstream_ssl;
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

# plain upstream

is(stream('127.0.0.1:' . port(8082))->read(), 'plain OK', 'plain proxy');

# two upstream attempts, the first one to a closed port: one value per
# attempt, comma-separated

is(stream('127.0.0.1:' . port(8088))->read(), 'backend OK', 'next upstream');

# verify log output

$t->stop();

my $ssl_log = $t->read_file('ssl.log');
like($ssl_log, qr/^(TLS|SSL)v[\d.]+:[\w-]+:\S+:\S+$/m,
	'log - ssl variables');

TODO: {
local $TODO = 'no negotiated group'
	unless $t->has_feature('openssl:3.0.0')
	or $t->has_module('BoringSSL|AWS-LC');

like($ssl_log, qr/^[^:]+:[^:]+:[\w.]+:/m, 'log - ssl curve');

}

TODO: {
local $TODO = 'no sigalg before OpenSSL 3.5'
	unless $t->has_feature('openssl:3.5');

like($ssl_log, qr/:[\w.]+$/m, 'log - ssl sigalg');

}

my $next_log = $t->read_file('next.log');

like($next_log, qr/^-, (TLS|SSL)v[\d.]+:/m, 'log - next upstream protocol');

my $plain_log = $t->read_file('plain.log');
like($plain_log, qr/^-:-:-:-$/m, 'log - plain upstream no ssl');

###############################################################################
