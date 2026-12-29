#!/usr/bin/perl

# (C) Vadim Zhestikov
# (C) Nginx, Inc.

# Tests for QUIC connection migration on NAT rebinding.

###############################################################################

use warnings;
use strict;

use Test::More;

use IO::Select;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;
use Test::Nginx::HTTP3;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

plan(skip_all => '127.0.0.20 local address required')
	unless defined IO::Socket::INET->new( LocalAddr => '127.0.0.20' );

my $t = Test::Nginx->new()->has(qw/http http_v3 cryptx/)
	->has_daemon('openssl')->plan(19);

$t->write_file_expand('nginx.conf', <<'EOF');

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

        add_header X-IP $remote_addr;
        add_header X-Port $remote_port;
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

$t->write_file('index.html', '');
$t->write_file('big.html', 'x' x 2000000);
$t->run();

###############################################################################

# An ACK received along with CONNECTION_CLOSE frees the congestion window,
# which used to let the remaining response data out before the connection
# was closed.  Also, PATH_CHALLENGE that follows CONNECTION_CLOSE in the
# same packet is not responded to.  A large max_ack_delay defers PTO probes
# past the client's packet.

my $s = Test::Nginx::HTTP3->new(8980, opts => { 11 => 1000 });
$s->{send_ack} = 0;
$s->new_stream({ path => '/big.html' });
$s->read(all => [{ type => 'HEADERS' }]);
$s->read(all => [{ type => 'DATA' }], wait => 0.2);

my %ack = map { $_ => 1 } 0 .. $s->{pn}[1][3];
$s->raw_write(Test::Nginx::HTTP3::build_ack(\%ack)
	. Test::Nginx::HTTP3::build_cc(0, "bye")
	. Test::Nginx::HTTP3::build_path_challenge("12345678"));

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

is(drain($s, 1), 0, 'no packets after ACK with CONNECTION_CLOSE');

}

undef $s;

# On NAT rebinding, packets sent on the old path are not acknowledged and
# fill the congestion window.  They used to count against the new path, and
# a PATH_CHALLENGE which did not fit was not sent until the validation timer
# expired, at least 1 second later; both paths are checked well before that.

$s = Test::Nginx::HTTP3->new(8980, opts => { 11 => 1000 });
$s->new_connection_id(1, 0, "connection_id_abc", "reset_token_0001");
$s->read(all => [{ type => 'NCID' }]);

$s->{send_ack} = 0;
$s->new_stream({ path => '/big.html' });
$s->read(all => [{ type => 'HEADERS' }]);
$s->read(all => [{ type => 'DATA' }], wait => 0.2);

my $old = $s->{socket};
$s->{socket} = IO::Socket::INET->new(
	Proto => "udp",
	LocalAddr => '127.0.0.20',
	PeerAddr => '127.0.0.1:' . port(8980));
$s->{frames_in} = [];
$s->ping(3, 1200);

my $frames = $s->read(all => [{ type => 'PATH_CHALLENGE' }], wait => 0.3);
my ($frame) = grep { $_->{type} eq "PATH_CHALLENGE" } @$frames;

# acknowledgements on the previous path would restart migration

$s->{socket} = $old;
$s->{frames_in} = [];
$frames = $s->read(all => [{ type => 'PATH_CHALLENGE' }], wait => 0.3);
my ($backup) = grep { $_->{type} eq "PATH_CHALLENGE" } @$frames;

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

ok($frame, 'full congestion window new path challenge');
ok($backup, 'full congestion window previous path challenge');

}

undef $s;

# On NAT rebinding the client keeps the connection id and moves to a new
# address.  The server validates the new path and the previous one, which
# becomes backup.  A late validation of the backup path used to overwrite the
# connection address, so streams created afterwards were attributed to the
# backup address while packets were exchanged on the new path.

$s = Test::Nginx::HTTP3->new();

# a client connection id of the same length as the initial one, so packets the
# server sends on the new path, which uses it, keep the short header length
$s->new_connection_id(1, 0, "connection_id_abc", "reset_token_0001");

# consume post-handshake packets on the initial path before rebinding
$frames = $s->read(all => [{ type => 'NCID' }]);

$old = $s->{socket};
my $new = IO::Socket::INET->new(
	Proto => "udp",
	LocalAddr => '127.0.0.20',
	PeerAddr => '127.0.0.1:' . port(8980));

$s->{socket} = $new;
$s->ping();

# validate the new path and consume its validation token, so the next token
# belongs to the backup path validation below

$frames = $s->read(all => [{ type => 'PATH_CHALLENGE' }]);
($frame) = grep { $_->{type} eq "PATH_CHALLENGE" } @$frames;
$s->path_response($frame->{data});

$s->read(all => [{ type => 'NEW_TOKEN' }]);

$frames = $s->read(all => [{ sid => $s->new_stream(), fin => 1 }]);
($frame) = grep { $_->{type} eq "HEADERS" } @$frames;
is($frame->{headers}{'x-ip'}, '127.0.0.20', 'new path');

# read the backup path challenge; an acknowledgement on the backup path is a
# non-probing frame and would restart migration, so it is withheld

$s->{socket} = $old;
$s->{send_ack} = 0;
$frames = $s->read(all => [{ type => 'PATH_CHALLENGE' }]);
($backup) = grep { $_->{type} eq "PATH_CHALLENGE" } @$frames;
$s->path_response($backup->{data});
$s->{send_ack} = 1;

# wait on the new path for the backup path validation token, then send a
# request; it is attributed to the new address, not the backup address

$s->{socket} = $new;
$s->{frames_in} = [];
$s->read(all => [{ type => 'NEW_TOKEN' }]);

$frames = $s->read(all => [{ sid => $s->new_stream(), fin => 1 }]);
($frame) = grep { $_->{type} eq "HEADERS" } @$frames;

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.11');

is($frame->{headers}{'x-ip'}, '127.0.0.20', 'new path after backup validation');

}

undef $s;

# With the default active_connection_id_limit of 2, the active and the backup
# paths held both client ids after the first rebinding, so packets from the
# next address were dropped.  The previous address does not answer.  After the
# first rebinding only the port changes; sockets of the previous paths are
# kept, so that their ports are not reused.

my @socks;

# max_udp_payload_size of 1200 keeps the server from probing for a larger
# path MTU: probes which the client does not acknowledge in time fill the
# congestion window, and PATH_CHALLENGE is not sent then; this works
# around the server behaviour fixed in 609aeca88 and 3ffd2f67b (1.31.12)

my %tp = (3 => 1200);

$s = Test::Nginx::HTTP3->new(8980, opts => \%tp);
my $scid = unpack("H*", $s->{scid});

# one spare client connection id, of the same length as the initial one
$s->new_connection_id(1, 0, "connection_id_abc", "reset_token_0001");
$s->read(all => [{ type => 'NCID' }]);

is(rebind($s), addr($s), 'rebinding');

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

# the new path keeps the client connection id of the active path

is(unpack("H*", $s->{last_dcid} // ''), $scid, 'rebinding client id');

is(rebind($s), addr($s), 'repeated rebinding');
is(unpack("H*", $s->{last_dcid} // ''), $scid,
	'repeated rebinding client id');

}

undef $s;

# a client which provides no spare connection ids

$s = Test::Nginx::HTTP3->new(8980, opts => \%tp);
$s->read(all => [{ type => 'NCID' }]);

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

is(rebind($s), addr($s), 'rebinding without spare ids');
is(unpack("H*", $s->{last_dcid} // ''), unpack("H*", $s->{scid}),
	'rebinding without spare ids client id');

}

undef $s;

# the client migrates to a new server connection id, so the previous path
# becomes the backup path; then the flow of the backup path is rebound,
# and the new path keeps the client connection id of the backup path,
# not of the active path

$s = Test::Nginx::HTTP3->new(8980, opts => \%tp);
$scid = unpack("H*", $s->{scid});
my $dcid = $s->{dcid};

$s->new_connection_id(1, 0, "connection_id_abc", "reset_token_0001");
$frames = $s->read(all => [{ type => 'NCID' }]);
($frame) = grep { $_->{type} eq "NCID" } @$frames;

$s->{dcid} = $frame->{cid};
is(rebind($s), addr($s), 'migration');
is($s->{last_dcid} // '', 'connection_id_abc', 'migration client id');

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

$s->{dcid} = $dcid;
is(rebind($s), addr($s), 'backup path rebinding');
is(unpack("H*", $s->{last_dcid} // ''), $scid,
	'backup path rebinding client id');

}

undef $s;

# a probing packet with a new server connection id creates a path with
# a new client connection id; the client retires it on the original path,
# so the probing path is freed; as the server connection id was not seen
# on other paths, the next packet with it from the same address is
# a migration rather than NAT rebinding, and a new client id is used

$s = Test::Nginx::HTTP3->new(8980, opts => \%tp);
$dcid = $s->{dcid};
my $sock = $s->{socket};

$s->new_connection_id(1, 0, "connection_id_abc", "reset_token_0001");
$frames = $s->read(all => [{ type => 'NCID' }]);
($frame) = grep { $_->{type} eq "NCID" } @$frames;
my $sid = $frame->{cid};

my $probe = IO::Socket::INET->new(
	Proto => "udp",
	LocalAddr => '127.0.0.20',
	PeerAddr => '127.0.0.1:' . port(8980));

# acknowledgements are non-probing frames and are withheld on the probe path

$s->{socket} = $probe;
$s->{dcid} = $sid;
$s->{frames_in} = [];
$s->{send_ack} = 0;
$s->path_challenge("probe_01");
$s->read(all => [{ type => 'PATH_RESPONSE' }]);

# the active path switches to "connection_id_def", the probing path is freed;
# an ACK may be already queued on this path, so RETIRE_CONNECTION_ID is
# waited for before the next packet is sent from the other socket;
# acknowledgements are withheld here as well, as PATH_RESPONSE acknowledged
# ahead of the packets queued on this path would have them declared lost
# and the congestion window reduced, see 609aeca88 and 3ffd2f67b (1.31.12)

$s->{socket} = $sock;
$s->{dcid} = $dcid;
$s->{frames_in} = [];
$s->start_chain();
$s->new_connection_id(2, 2, "connection_id_def", "reset_token_0002");
$s->new_connection_id(3, 0, "connection_id_ghi", "reset_token_0003");
$s->send_chain();
$s->read(all => [{ type => 'RCID' }], wait => 1);
$s->{send_ack} = 1;

$s->{dcid} = $sid;
is(rebind($s, $probe), addr($s), 'migration after probing path freed');
is($s->{last_dcid} // '', 'connection_id_ghi',
	'migration after probing path freed client id');

undef $s;

# A CONNECTION_CLOSE frame is a non-probing frame, so receiving it from a new
# address looks like NAT rebinding.  However, the server enters the draining
# state, where it must not send any packets, including PATH_CHALLENGE.

$s = Test::Nginx::HTTP3->new();
$s->new_connection_id(1, 0, "connection_id_abc", "reset_token_0001");
$frames = $s->read(all => [{ type => 'NCID' }]);

$s->{socket} = IO::Socket::INET->new(
	Proto => "udp",
	LocalAddr => '127.0.0.20',
	PeerAddr => '127.0.0.1:' . port(8980));

$s->{frames_in} = [];
$s->raw_write(Test::Nginx::HTTP3::build_cc(0, "bye"));

$frames = $s->read(all => [{ type => 'PATH_CHALLENGE' }], wait => 1);
($frame) = grep { $_->{type} eq "PATH_CHALLENGE" } @$frames;

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

ok(!defined $frame, 'no path validation in draining state');

}

undef $s;

# When the active path fails validation, the backup path is restored and the
# connection address follows it.  The backup path is validated first, which
# is waited for in the log.  The new path is validated once with a
# size-limited challenge, and its full-size validation is left unanswered.

SKIP: {
skip 'long test', 1 unless $ENV{TEST_NGINX_UNSAFE};

$s = Test::Nginx::HTTP3->new();
$s->new_connection_id(1, 0, "connection_id_abc", "reset_token_0001");
$frames = $s->read(all => [{ type => 'NCID' }]);

$old = $s->{socket};
$new = IO::Socket::INET->new(
	Proto => "udp",
	LocalAddr => '127.0.0.20',
	PeerAddr => '127.0.0.1:' . port(8980));

$s->{socket} = $new;
$s->ping();

my $n = validated($t);

$s->{socket} = $old;
$s->{send_ack} = 0;
$frames = $s->read(all => [{ type => 'PATH_CHALLENGE' }]);
($backup) = grep { $_->{type} eq "PATH_CHALLENGE" } @$frames;
$s->path_response($backup->{data});
$s->{send_ack} = 1;

for (1 .. 50) {
	last if validated($t) > $n;
	select undef, undef, undef, 0.1;
}

$s->{socket} = $new;
$s->{frames_in} = [];
$frames = $s->read(all => [{ type => 'PATH_CHALLENGE' }]);
($frame) = grep { $_->{type} eq "PATH_CHALLENGE" } @$frames;
$s->path_response($frame->{data});

for (1 .. 150) {
	last if $t->read_file('error.log') =~ /is restored from backup/;
	select undef, undef, undef, 0.1;
}

# packets received before the pause are not acknowledged

$s->{socket} = $old;
$s->{frames_in} = [];
$s->{ack}[3] = {};
$frames = $s->read(all => [{ sid => $s->new_stream(), fin => 1 }]);
($frame) = grep { $_->{type} eq "HEADERS" } @$frames;

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.11');

is($frame->{headers}{'x-ip'}, '127.0.0.1',
	'restored path after failed validation');

}

}

###############################################################################

sub rebind {
	my ($s, $sock) = @_;

	push @socks, $s->{socket};

	$s->{socket} = $sock || IO::Socket::INET->new(
		Proto => "udp",
		LocalAddr => '127.0.0.20',
		PeerAddr => '127.0.0.1:' . port(8980));

	# a full-size packet lets the server send a full-size PATH_CHALLENGE,
	# so the new path is validated in one round; packets received so far
	# are acknowledged in it, as PATH_CHALLENGE is not sent when packets
	# in flight or declared lost leave no room in the congestion window,
	# see 609aeca88 and 3ffd2f67b (1.31.12)

	$s->{frames_in} = [];
	undef $s->{last_dcid};

	my %ack = map { $_ => 1 } 0 .. $s->{pn}[1][3];
	$s->start_chain();
	$s->raw_write(Test::Nginx::HTTP3::build_ack(\%ack));
	$s->ping(3, 1200);
	$s->send_chain();

	my $frames = $s->read(all => [{ type => 'PATH_CHALLENGE' }], wait => 1);
	my ($frame) = grep { $_->{type} eq "PATH_CHALLENGE" } @$frames;
	return 'no challenge' unless $frame;

	$s->path_response($frame->{data});
	$s->read(all => [{ type => 'NEW_TOKEN' }]);

	$frames = $s->read(all => [{ sid => $s->new_stream(), fin => 1 }]);
	($frame) = grep { $_->{type} eq "HEADERS" } @$frames;
	return 'no response' unless $frame;

	return $frame->{headers}{'x-ip'} . ':' . $frame->{headers}{'x-port'};
}

sub addr {
	my ($s) = @_;

	return $s->{socket}->sockhost() . ':' . $s->{socket}->sockport();
}

sub validated {
	my ($t) = @_;

	return scalar(() = $t->read_file('error.log') =~ /successfully validated/g);
}

sub drain {
	my ($s, $wait) = @_;
	my $sel = IO::Select->new($s->{socket});
	my $n = 0;

	while ($sel->can_read($wait)) {
		$s->{socket}->sysread(my $buf, 65536) or last;
		$n++;
	}

	return $n;
}

###############################################################################
