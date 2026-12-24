#!/usr/bin/perl

# (C) Gabriel Clima
# (C) Gcore

# Test for a stalled response with add_after_body, sendfile and aio threads.
#
# The main request posts a sendfile thread task and starts the footer
# subrequest, which becomes the active request while the task is running.
# The footer is read without sendfile, so its output is held in its own
# buffers and its writer runs while the main request's task is active.  The
# task completion runs only the main request's writer, so nothing runs the
# footer's writer after the task completes.
#
# The clients read through small socket buffers, so that sendfile() sends only
# a few kilobytes per call.

###############################################################################

use warnings;
use strict;

use Test::More;

use IO::Select;
use IO::Socket::INET;
use Socket qw/ SOL_SOCKET SO_RCVBUF pack_sockaddr_in inet_aton /;
use Time::HiRes qw/ time /;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

my $t = Test::Nginx->new()->has(qw/http addition threads/)->plan(1);

$t->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
    worker_connections  1024;
}

http {
    %%TEST_GLOBALS_HTTP%%

    server {
        listen       127.0.0.1:8080 sndbuf=8k;
        server_name  localhost;

        sendfile      on;
        aio           threads;
        send_timeout  60s;

        location / {
            add_after_body  /footer/object;
            addition_types  *;
        }

        location /footer/ {
            sendfile  off;
            alias     %%TESTDIR%%/;
        }
    }
}

EOF

my $size = 1024 * 1024;
my $clients = 16;
my $requests = 200;
my $idle = 3;

$t->write_file('object', 'x' x $size);
$t->run();

###############################################################################

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

is(stress(), "stalled 0, complete $requests", 'no stalled responses');

}

###############################################################################

sub stress {
	my ($started, $stalled, $complete) = (0, 0, 0);
	my $select = IO::Select->new();
	my %state;

	while ($started < $requests || $select->count()) {

		while ($started < $requests && $select->count() < $clients) {
			my $s = IO::Socket::INET->new(Proto => 'tcp');
			$s->setsockopt(SOL_SOCKET, SO_RCVBUF, 4096);
			$s->connect(pack_sockaddr_in(port(8080), inet_aton('127.0.0.1')))
				or die "connect: $!\n";
			$s->syswrite("GET /object HTTP/1.0\r\nHost: localhost\r\n\r\n");
			$select->add($s);
			$state{$s} = { bytes => 0, last => time() };
			$started++;
		}

		for my $s ($select->can_read(0.5)) {
			my $n = $s->sysread(my $buf, 4096);

			if ($n) {
				$state{$s}{bytes} += $n;
				$state{$s}{last} = time();
				next;
			}

			$complete++ if $state{$s}{bytes} > 2 * $size;
			delete $state{$s};
			$select->remove($s);
			$s->close();
		}

		my $now = time();

		for my $s ($select->handles()) {
			next if $now - $state{$s}{last} < $idle;

			$stalled++;
			delete $state{$s};
			$select->remove($s);
			$s->close();
		}
	}

	return "stalled $stalled, complete $complete";
}

###############################################################################
