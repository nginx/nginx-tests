#!/usr/bin/perl

# (C) Nginx, Inc.

# Tests for http ssl module, $ssl_client_der_base64_cert variable.

###############################################################################

use warnings;
use strict;

use Test::More;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx qw/ :DEFAULT http_end /;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

my $t = Test::Nginx->new()->has(qw/http http_ssl rewrite socket_ssl/)
	->has_daemon('openssl');

$t->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    ssl_certificate_key localhost.key;
    ssl_certificate localhost.crt;
    ssl_verify_client optional_no_ca;

    server {
        listen       127.0.0.1:8443 ssl;
        server_name  localhost;

        location / {
            return 200 "body $ssl_session_reused:$ssl_client_der_base64_cert";
        }

        location /protocol {
            return 200 $ssl_protocol;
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

$t->try_run('no ssl_client_der_base64_cert')->plan(3);

###############################################################################

# the base64 body of a PEM certificate is its DER encoding

my ($der) = $t->read_file('localhost.crt')
	=~ /-----BEGIN CERTIFICATE-----(.*)-----END CERTIFICATE-----/s;
$der =~ s/\s//g;

my $s = get(1, SSL_session_cache_size => 100, start => 1);

like(http_end($s), qr/^body \.:\Q$der\E$/m, 'der base64 cert');
like(get(0), qr/^body \.:$/m, 'no cert');

TODO: {
local $TODO = 'no TLSv1.3 sessions, old Net::SSLeay'
	if $Net::SSLeay::VERSION < 1.88 && test_tls13();
local $TODO = 'no TLSv1.3 sessions, old IO::Socket::SSL'
	if $IO::Socket::SSL::VERSION < 2.061 && test_tls13();
local $TODO = 'no TLSv1.3 sessions in LibreSSL'
	if $t->has_module('LibreSSL') && test_tls13();

like(get(1, SSL_reuse_ctx => $s), qr/^body r:\Q$der\E$/m,
	'der base64 cert - session reused');

}

###############################################################################

sub test_tls13 {
	return http_get('/protocol', SSL => 1) =~ /TLSv1.3/;
}

sub get {
	my ($cert, %extra) = @_;

	return http_get(
		'/',
		SSL => 1,
		$cert ? (
		SSL_cert_file => "$d/localhost.crt",
		SSL_key_file => "$d/localhost.key"
		) : (),
		%extra
	);
}

###############################################################################
