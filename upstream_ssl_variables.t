#!/usr/bin/perl

# (C) Nginx, Inc.

# Tests for upstream SSL variables: $upstream_ssl_status,
# $upstream_ssl_protocol, $upstream_ssl_cipher, $upstream_ssl_curve,
# $upstream_ssl_sigalg and $upstream_ssl_session_reused.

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

my $t = Test::Nginx->new()->has(qw/http proxy http_ssl upstream_keepalive/)
	->has_daemon('openssl');

plan(skip_all => 'no upstream ssl variables')
	unless $t->has_version('1.31.12');

$t->plan(31)->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    log_format upstream_ssl '$upstream_ssl_status:$upstream_ssl_protocol'
                            ':$upstream_ssl_cipher:$upstream_ssl_curve'
                            ':$upstream_ssl_sigalg'
                            ':$upstream_ssl_session_reused';

    upstream ka {
        server 127.0.0.1:8081;
        keepalive 10;
    }

    upstream next {
        server 127.0.0.1:8083;
        server 127.0.0.1:8081;
    }

    upstream hs_next {
        server 127.0.0.1:8082;
        server 127.0.0.1:8081;
    }

    server {
        listen 127.0.0.1:8081 ssl;

        ssl_certificate_key localhost.key;
        ssl_certificate localhost.crt;
        ssl_session_cache builtin;

        location / {
            return 200 "backend OK";
        }

        location /redirect {
            add_header X-Accel-Redirect /xar_plain;
            return 204;
        }
    }

    server {
        listen       127.0.0.1:8080;
        server_name  localhost;

        location /ssl {
            proxy_pass https://127.0.0.1:8081/;
            proxy_ssl_session_reuse off;

            add_header X-SSL-Status $upstream_ssl_status;
            add_header X-SSL-Protocol $upstream_ssl_protocol;
            add_header X-SSL-Cipher $upstream_ssl_cipher;
            add_header X-SSL-Curve $upstream_ssl_curve;
            add_header X-SSL-Sigalg $upstream_ssl_sigalg;
            add_header X-SSL-Session $upstream_ssl_session_reused;
            access_log %%TESTDIR%%/ssl.log upstream_ssl;
        }

        location /ssl_reuse {
            proxy_pass https://127.0.0.1:8081/;
            proxy_ssl_session_reuse on;

            add_header X-SSL-Session $upstream_ssl_session_reused;
            access_log %%TESTDIR%%/reuse.log upstream_ssl;
        }


        location /plain {
            proxy_pass http://127.0.0.1:8082/;

            add_header X-SSL-Status $upstream_ssl_status;
            add_header X-SSL-Protocol $upstream_ssl_protocol;
            access_log %%TESTDIR%%/plain.log upstream_ssl;
        }

        location /static {
            add_header X-SSL-Status "[$upstream_ssl_status]";
            access_log %%TESTDIR%%/static.log upstream_ssl;
            return 200 "static OK";
        }

        location /hs_fail {
            proxy_pass https://127.0.0.1:8082/;

            access_log %%TESTDIR%%/hs_fail.log upstream_ssl;
        }

        location /hs_next {
            proxy_pass https://hs_next/;
            proxy_next_upstream error;

            access_log %%TESTDIR%%/hs_next.log upstream_ssl;
        }

        location /next {
            proxy_pass https://next/;
            proxy_next_upstream error timeout invalid_header http_502;

            access_log %%TESTDIR%%/next.log upstream_ssl;
        }

        location /keepalive {
            proxy_pass https://ka/;
            proxy_http_version 1.1;
            proxy_set_header Connection "";

            access_log %%TESTDIR%%/keepalive.log upstream_ssl;
        }

        location /verify {
            proxy_pass https://127.0.0.1:8081/;
            proxy_ssl_verify on;
            proxy_ssl_name no.match.example.com;
            proxy_ssl_trusted_certificate localhost.crt;

            access_log %%TESTDIR%%/verify.log upstream_ssl;
        }

        location /xar {
            proxy_pass https://127.0.0.1:8081/redirect;
        }

        location /xar_plain {
            internal;
            proxy_pass http://127.0.0.1:8082/;

            access_log %%TESTDIR%%/xar.log upstream_ssl;
        }

        location /bind {
            proxy_bind 127.0.0.1:8080;
            proxy_pass https://127.0.0.1:8081/;

            access_log %%TESTDIR%%/bind.log upstream_ssl;
        }

        location /bind_fallback {
            proxy_bind 127.0.0.1:8080;
            proxy_pass https://127.0.0.1:8081/;
            error_page 500 = /ssl_fallback;
        }

        location /ssl_fallback {
            internal;
            proxy_pass https://127.0.0.1:8081/;

            access_log %%TESTDIR%%/bind_fallback.log upstream_ssl;
        }
    }

    server {
        listen 127.0.0.1:8082;

        location / {
            return 200 "plain OK";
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

$t->run();

###############################################################################

# basic SSL proxy - verify status, protocol and cipher are populated

my $r = http_get('/ssl');

like($r, qr/X-SSL-Status: SUCCESS/m, 'ssl status header');
like($r, qr/X-SSL-Protocol: (TLS|SSL)v[\d.]+/m, 'ssl protocol header');
like($r, qr/X-SSL-Cipher: [\w-]+/m, 'ssl cipher header');
like($r, qr/X-SSL-Curve: \S+/m, 'ssl curve header');
like($r, qr/X-SSL-Sigalg: \S+/m, 'ssl sigalg header');
like($r, qr/X-SSL-Session: \./m, 'ssl session reused header');

# SSL session resumption

like(http_get('/ssl_reuse'), qr/X-SSL-Session: \./m, 'ssl session new');

TODO: {
local $TODO = 'no TLSv1.3 sessions in LibreSSL'
	if $t->has_module('LibreSSL') && $r =~ /X-SSL-Protocol: TLSv1\.3/;

like(http_get('/ssl_reuse'), qr/X-SSL-Session: r/m, 'ssl session reused');

}

# plain upstream - all SSL variables are dash

my $plain = http_get('/plain');

like($plain, qr/200 OK/s, 'plain upstream');
like($plain, qr/^X-SSL-Status: -\x0d?$/m, 'plain upstream no ssl status');
like($plain, qr/^X-SSL-Protocol: -\x0d?$/m, 'plain upstream no ssl protocol');

# no upstream - variables are empty (not_found) before negotiation

my $static = http_get('/static');

like($static, qr/X-SSL-Status: \[\]/m, 'no upstream ssl status empty');

# failed SSL handshake (SSL client against plain HTTP server)

http_get('/hs_fail');
http_get('/hs_next');

# keepalive upstream - connection is cached and reused without a handshake,
# variables must still be populated on every request

http_get('/keepalive') for 1 .. 3;

# two upstream attempts, the first one to a closed port: one value per
# attempt, comma-separated

http_get('/next');

# two upstream groups, separated by an internal redirect: values of the
# first group, then " : ", then the second group

http_get('/xar');

# a certificate rejected by proxy_ssl_verify reports FAILED status while
# keeping the negotiated values captured before verification

http_get('/verify');

# attempts failing before peer assignment (state->peer == NULL) still emit "-"

http_get('/bind');
http_get('/bind_fallback');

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

my $plain_log = $t->read_file('plain.log');
like($plain_log, qr/^-:-:-:-:-:-$/m, 'log - plain upstream no ssl');

my $static_log = $t->read_file('static.log');
like($static_log, qr/^-:-:-:-:-:-$/m, 'log - static no upstream');

my $hs_fail_log = $t->read_file('hs_fail.log');
like($hs_fail_log, qr/^FAILED:-:-:-:-:-$/m, 'log - failed handshake');

my $hs_next_log = $t->read_file('hs_next.log');
like($hs_next_log,
	qr/^FAILED, SUCCESS:-, (TLS|SSL)v[\d.]+:-, [\w-]+:.*:-, \.$/m,
	'log - failed handshake next upstream');

my $next_log = $t->read_file('next.log');

like($next_log, qr/^-, SUCCESS:-, (TLS|SSL)v[\d.]+:/m,
	'log - next upstream protocol');
like($next_log, qr/^-, SUCCESS:-, \S+:-, [\w-]+:.*:-, \.$/m,
	'log - next upstream cipher');

my $verify_log = $t->read_file('verify.log');

like($verify_log, qr/^FAILED:(TLS|SSL)v[\d.]+:[\w-]+:.*:[.r]$/m,
	'log - failed verify keeps negotiated values');

my $xar_log = $t->read_file('xar.log');

like($xar_log, qr/^SUCCESS : -:(TLS|SSL)v[\d.]+ : -:.*:[.r] : -$/m,
	'log - upstream groups');

my $bind_log = $t->read_file('bind.log');

like($bind_log, qr/^-:-:-:-:-:-$/m, 'log - failed connect before peer set');

my $bind_fallback_log = $t->read_file('bind_fallback.log');

like($bind_fallback_log,
	qr/^- : SUCCESS:- : (TLS|SSL)v[\d.]+:- : [\w-]+:.*:- : [.r]$/m,
	'log - failed connect before peer set fallback');

my @ka = split /\n/, $t->read_file('keepalive.log');

is(scalar @ka, 3, 'log - keepalive requests');

like($ka[0], qr/^SUCCESS:(TLS|SSL)v[\d.]+:[\w-]+:.*:\.$/,
	'log - keepalive handshaked connection');
like($ka[1], qr/^SUCCESS:(TLS|SSL)v[\d.]+:[\w-]+:.*:\.$/,
	'log - keepalive reused connection');
like($ka[2], qr/^SUCCESS:(TLS|SSL)v[\d.]+:[\w-]+:.*:\.$/,
	'log - keepalive reused connection 2');

###############################################################################
