#!/usr/bin/perl

# (C) Nginx, Inc.

# Tests for HTTP/2 request body reading started after the client
# closed the connection.

###############################################################################

use warnings;
use strict;

use Test::More;

use IO::Select;
use IO::Socket::INET;
use Socket qw/ CRLF SOL_SOCKET SO_LINGER /;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx qw/ :DEFAULT http_end /;
use Test::Nginx::HTTP2;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

my $t = Test::Nginx->new()->has(qw/http http_v2 perl proxy auth_request/)
	->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    log_format test $uri:$status;

    server {
        listen       127.0.0.1:8080;
        server_name  localhost;

        http2 on;

        access_log %%TESTDIR%%/test.log test;

        location /sleep {
            perl 'sub {
                my $r = shift;

                $r->sleep(100, sub {
                    my $r = shift;

                    $r->has_request_body(sub {
                        my $r = shift;
                        $r->send_http_header;
                        $r->print("body");
                        return OK;
                    });

                    return OK;
                });

                return OK;
            }';
        }

        location /auth_request {
            auth_request /auth;
            proxy_pass http://127.0.0.1:8081/;
        }

        location = /auth {
            internal;
            proxy_pass http://127.0.0.1:8082;
            proxy_pass_request_body off;
            proxy_set_header Content-Length "";
            access_log off;
        }

        location /block {
            perl 'sub {
                my $r = shift;
                select(undef, undef, undef, 0.5);
                $r->send_http_header;
                $r->print("unblocked");
                return OK;
            }';
            access_log off;
        }
    }

    server {
        listen       127.0.0.1:8081;
        server_name  localhost;

        location / {
            return 200;
        }
    }
}

EOF

my $auth = IO::Socket::INET->new(
	Proto => 'tcp',
	LocalAddr => '127.0.0.1:' . port(8082),
	Listen => 5,
	Reuse => 1
)
	or die "Can't create listening socket: $!\n";

$t->run()->plan(3);

###############################################################################

# client closed the connection before reading of the request body started

my $s = Test::Nginx::HTTP2->new();
$s->new_stream({ path => '/sleep', body_more => 1 });
$s->{socket}->close();

# client closed the connection after sending the whole request body

$s = Test::Nginx::HTTP2->new();
$s->new_stream({ path => '/sleep/body', body => 'SEE-THIS' });
$s->{socket}->close();

select undef, undef, undef, 0.3;

# client reset the connection, but the reset was not yet seen when reading
# of the request body started: the auth response is handled first, as the
# worker is blocked while both arrive; this relies on events being reported
# in the order they became ready, with poll or select the reset is handled
# first and the case passes either way

$s = Test::Nginx::HTTP2->new();
$s->new_stream({ path => '/auth_request', body_more => 1 });

IO::Select->new($auth)->can_read(8) or die "No auth request\n";
my $backend = $auth->accept() or die "Can't accept auth request: $!\n";
my $req = '';
while ($req !~ /\x0d\x0a\x0d\x0a/) {
	IO::Select->new($backend)->can_read(8)
		or die "Timeout reading auth request\n";
	$backend->sysread($req, 4096, length $req)
		or die "Unexpected end of auth request\n";
}

my $block = http_get('/block', start => 1);
select undef, undef, undef, 0.1;

$backend->syswrite('HTTP/1.1 204 No Content' . CRLF
	. 'Connection: close' . CRLF . CRLF);
select undef, undef, undef, 0.1;

setsockopt($s->{socket}, SOL_SOCKET, SO_LINGER, pack('ii', 1, 0));
$s->{socket}->close();

http_end($block);
$backend->close();

$t->stop();

my $log = $t->read_file('test.log');

like($log, qr!^/sleep/body:499$!m, 'closed after body');

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

like($log, qr!^/sleep:499$!m, 'closed before body');
like($log, qr!^/auth_request:499$!m, 'reset not seen before body');

}

###############################################################################
