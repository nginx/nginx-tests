#!/usr/bin/perl

# (C) Nginx, Inc.

# Tests for QUIC transport parameters parsing.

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

my $t = Test::Nginx->new()->has(qw/http http_v3 cryptx/)
	->has_daemon('openssl')->plan(3)
	->write_file_expand('nginx.conf', <<'EOF_CONF');

%%TEST_GLOBALS%%

daemon off;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    ssl_certificate_key localhost.key;
    ssl_certificate localhost.crt;

    server {
        listen       127.0.0.1:%%PORT_8980_UDP%% quic;
        server_name  localhost;

        location / {
            return 200 "ok\n";
        }
    }
}

EOF_CONF

$t->write_file('openssl.conf', <<EOF_OSSL);
[ req ]
default_bits = 2048
encrypt_key = no
distinguished_name = req_distinguished_name
[ req_distinguished_name ]
EOF_OSSL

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

my ($s, $sid, $frames, $frame);

# non-minimal varint encoding for integer transport parameter (valid per RFC)

my $nonminimal = "\x40\x05";
$s = Test::Nginx::HTTP3->new(8980, opts => { 1 => \$nonminimal });
$sid = $s->new_stream();
$frames = $s->read(all => [{ sid => $sid, fin => 1 }]);
($frame) = grep { $_->{type} eq "HEADERS" } @$frames;
is($frame->{headers}->{':status'}, 200, 'non-minimal varint transport param');

# trailing bytes inside integer transport parameter

my $trailing = "\x05\x00";
$s = Test::Nginx::HTTP3->new(8980, opts => { 1 => \$trailing }, probe => 1);
$frames = $s->read(all => [{ type => 'CONNECTION_CLOSE' }]);
($frame) = grep { $_->{type} eq "CONNECTION_CLOSE" } @$frames;
is($frame->{error}, 8, 'integer transport param with trailing bytes');

$t->stop();

# expected invalid transport parameter error logged

like($t->read_file('error.log'), qr/failed to parse transport param/,
	'log message');

###############################################################################
