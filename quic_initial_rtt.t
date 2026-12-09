#!/usr/bin/perl

# (C) Marc Blanchet

# Tests for QUIC initial RTT, the quic_initial_rtt directive.

###############################################################################

use warnings;
use strict;

use Test::More;

use IO::Select;
use Time::HiRes qw/ time /;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;
use Test::Nginx::HTTP3;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

my $t = Test::Nginx->new()->has(qw/http http_v3 cryptx/)
	->has_daemon('openssl')
	->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    ssl_certificate_key localhost.key;
    ssl_certificate localhost.crt;

    quic_initial_rtt 1s;

    server {
        listen       127.0.0.1:%%PORT_8980_UDP%% quic;
        server_name  localhost;

        location / { }
    }

    server {
        listen       127.0.0.1:%%PORT_8981_UDP%% quic;
        server_name  localhost;

        quic_retry on;

        location / { }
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

$t->try_run('no quic_initial_rtt')->plan(4);

###############################################################################

my $s;

# the server handshake packets are not acknowledged,
# they are sent again after the probe timeout, which is
# three times the initial RTT before the first RTT sample,
# that is 3s here and 999ms with the default initial RTT

$s = Test::Nginx::HTTP3->new(8980, probe => 1);

my $start = time();
my $select = IO::Select->new($s->{socket});

ok($select->can_read(1), 'handshake packets');

while ($select->can_read(0.5)) {
	$s->{socket}->sysread(my $buf, 65527);
}

ok(!$select->can_read($start + 2 - time()), 'no probe before timeout');
ok($select->can_read(2), 'probe after timeout');

# the retry token lifetime is 9 times the initial RTT, that is 9s here
# and 3s with the default initial RTT; the token is returned after 5s

$s = new_connection_delayed(5);
ok($s->handshake(), 'retry token lifetime');

###############################################################################

# expanded handshake version to return the retry token after a delay

sub new_connection_delayed {
	my ($delay) = @_;
	my $s = Test::Nginx::HTTP3->new(8981, probe => 1);
	$s->{socket}->sysread(my $buf, 65527);
	# read token and updated connection IDs
	(undef, undef, $s->{token}) = $s->decrypt_retry($buf);
	select undef, undef, undef, $delay;
	# an expired token is rejected with CONNECTION_CLOSE; acknowledging
	# it with an Initial packet without a token would trigger a new
	# Retry packet followed by a successful handshake
	$s->{send_ack} = 0;
	# apply connection IDs for new Initial secrets
	# and send the second Initial packet
	$s->retry(probe => 1);
	return $s;
}

###############################################################################
