#!/usr/bin/perl

# Tests for http proxy module, client connection close detection
# with level-triggered event methods.

###############################################################################

use warnings;
use strict;

use Test::More;

use IO::Select;
use Socket qw/ CRLF SHUT_WR /;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

my $t = Test::Nginx->new()->has(qw/http proxy --with-select_module/)->plan(3);

$t->write_file_expand('nginx.conf', <<'EOF_CONF');

%%TEST_GLOBALS%%

daemon off;

events {
    use select;
}

http {
    %%TEST_GLOBALS_HTTP%%

    log_format  test  "$uri:$status";

    server {
        listen       127.0.0.1:8080;
        server_name  localhost;

        client_header_buffer_size 1k;

        location / {
            proxy_pass http://127.0.0.1:8081;
            access_log %%TESTDIR%%/test.log test;
        }
    }
}

EOF_CONF

$t->run_daemon(\&http_daemon);
$t->run()->waitforsocket('127.0.0.1:' . port(8081));

###############################################################################

# the client connection has to be monitored after reading a request,
# even if the last read filled the buffer completely

request_close('/preread', 900);
request_close('/full', 1024);
request_close('/partial', 1040);

$t->stop();

my $log = $t->read_file('test.log');

like($log, qr!^/preread:499!m, 'body preread');
like($log, qr!^/full:499!m, 'body preread, header buffer is full');
like($log, qr!^/partial:499!m, 'body partially preread');

###############################################################################

sub request_close {
	my ($uri, $size) = @_;

	my $body = 'x' x 29;
	my $head = "POST $uri HTTP/1.0" . CRLF
		. 'Host: localhost' . CRLF
		. 'Content-Length: 29' . CRLF
		. 'X-Pad: ';
	my $pad = 'x' x ($size - length($head . CRLF . CRLF . $body));

	my $s = http($head . $pad . CRLF . CRLF . $body, start => 1);

	# let nginx pass the request to backend

	select undef, undef, undef, 0.3;

	shutdown($s, SHUT_WR);

	# wait for connection close, either by nginx or by backend timeout

	while (IO::Select->new($s)->can_read(5)) {
		last unless $s->sysread(my $buf, 1024);
	}

	$s->close();
}

###############################################################################

sub http_daemon {
	my $server = IO::Socket::INET->new(
		Proto => 'tcp',
		LocalAddr => '127.0.0.1:' . port(8081),
		Listen => 5,
		Reuse => 1
	)
		or die "Can't create listening socket: $!\n";

	local $SIG{PIPE} = 'IGNORE';

	while (my $client = $server->accept()) {
		$client->autoflush(1);

		my $r = '';

		while (IO::Select->new($client)->can_read(1)) {
			$client->sysread($r, 4096, length($r)) or last;
			last if $r =~ /\x0d\x0a\x0d\x0ax{29}$/;
		}

		next if $r eq '';

		# respond only if nginx keeps connection open

		next if IO::Select->new($client)->can_read(2);

		print $client 'HTTP/1.0 200 OK' . CRLF . CRLF . 'SEE-THIS';

	} continue {
		close $client;
	}
}

###############################################################################
