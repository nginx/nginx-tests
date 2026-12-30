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
	->has_daemon('openssl')->plan(18)
	->write_file_expand('nginx.conf', <<'EOF');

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

# reserved transport parameters are skipped

ok(get(27 => \'reserved'), 'reserved transport param');

# non-minimal varint encoding for integer transport parameter

my $nonminimal = "\xc0\x00\x00\x00\x00\x00\x75\x30";

ok(get(1 => \$nonminimal), 'non-minimal varint transport param');

# trailing bytes inside integer transport parameter

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

is(get_error(1 => \($nonminimal . "\x00")), 8,
	'integer transport param with trailing bytes');

my $streams = 1 << 60;

is(get_error(8 => $streams + 1), 8, 'initial_max_streams_bidi above 2^60');
is(get_error(9 => $streams + 1), 8, 'initial_max_streams_uni above 2^60');
ok(get(8 => $streams), 'initial_max_streams_bidi 2^60');
is(get_error(8 => [100, 100]), 8, 'duplicate transport param');

}

TODO: {
local $TODO = 'not yet'
	if $t->has_feature('openssl:3.5') and not $t->has_version('1.31.11');

is(get_error(1 => \"\x40"), 8, 'integer transport param truncated');

# invalid values

is(get_error(3 => 1199), 8, 'max_udp_payload_size too small');
is(get_error(3 => 65528), 8, 'max_udp_payload_size too large');
is(get_error(10 => 21), 8, 'ack_delay_exponent too large');
is(get_error(11 => 16384), 8, 'max_ack_delay too large');
is(get_error(14 => 1), 8, 'active_connection_id_limit too small');
is(get_error(15 => 'x' x 17), 8, 'initial_source_connection_id mismatch');

# server-only transport parameters

is(get_error(0 => \'x'), 8, 'original_destination_connection_id');
is(get_error(2 => \('x' x 16)), 8, 'stateless_reset_token');
is(get_error(13 => \'x'), 8, 'preferred_address');
is(get_error(16 => \'x'), 8, 'retry_source_connection_id');

}

###############################################################################

sub get {
	my (%tp) = @_;
	my $s = Test::Nginx::HTTP3->new(8980, opts => \%tp) or return;
	my $sid = $s->new_stream();
	my $frames = $s->read(all => [{ sid => $sid, fin => 1 }]);

	my ($frame) = grep { $_->{type} eq "HEADERS" } @$frames;
	return $frame;
}

sub get_error {
	my (%tp) = @_;
	my $s = Test::Nginx::HTTP3->new(8980, opts => \%tp, probe => 1);
	my $frames = $s->read(all => [{ type => 'CONNECTION_CLOSE' }]);

	my ($frame) = grep { $_->{type} eq "CONNECTION_CLOSE" } @$frames;
	return $frame->{error};
}

###############################################################################
