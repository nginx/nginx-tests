#!/usr/bin/perl

# (C) Ievgen Bondarenko

# Tests for http ssl module, default value of the ssl_ciphers directive.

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

my $t = Test::Nginx->new()
	->has(qw/http http_ssl rewrite socket_ssl_sslversion/)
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

    ssl_protocols TLSv1.2;

    server {
        listen       127.0.0.1:8443 ssl;
        server_name  localhost;

        return 200 "cipher $ssl_cipher";
    }

    server {
        listen       127.0.0.1:8444 ssl;
        server_name  localhost;

        ssl_ciphers HIGH:!aNULL:!MD5;

        return 200 "cipher $ssl_cipher";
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

plan(skip_all => 'no RSA key exchange')
	unless get(8444, 'AES128-GCM-SHA256') =~ /cipher AES128-GCM-SHA256/;

$t->plan(4);

###############################################################################

my $rsa = 'AES128-GCM-SHA256';
my $ecdhe = 'ECDHE-RSA-AES128-GCM-SHA256';

like(get(8443, $ecdhe), qr/cipher $ecdhe$/m, 'ecdhe');

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

is(get(8443, $rsa), '', 'rsa key exchange');
like(get(8443, "$rsa:$ecdhe"), qr/cipher $ecdhe$/m, 'rsa key exchange first');

}

like(get(8444, $rsa), qr/cipher $rsa$/m, 'rsa key exchange enabled');

###############################################################################

sub get {
	my ($port, $ciphers) = @_;
	return http_get(
		'/', PeerAddr => '127.0.0.1:' . port($port),
		SSL => 1,
		SSL_version => 'TLSv12',
		SSL_cipher_list => $ciphers
	) || '';
}

###############################################################################
