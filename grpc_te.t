#!/usr/bin/perl

# (C) Nginx, Inc.

# Tests for grpc module, the TE request header field.

###############################################################################

use warnings;
use strict;

use Test::More;

use Socket qw/ CRLF /;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

my $t = Test::Nginx->new()->has(qw/http http_v2 grpc rewrite/)->plan(7)
	->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    server {
        listen       127.0.0.1:8080;
        server_name  localhost;

        location / {
            grpc_pass 127.0.0.1:8081;
        }
    }

    server {
        listen       127.0.0.1:8081;
        server_name  localhost;

        http2 on;

        location / {
            return 200 "te:$http_te:\n";
        }
    }
}

EOF

$t->run();

###############################################################################

like(get('TE: trailers'), qr/te:trailers:/, 'trailers');
like(get(), qr/te::/, 'no te');
like(get('TE: gzip, trailers'), qr/te:trailers:/, 'trailers in list');
like(get('TE: Trailers'), qr/te:trailers:/, 'trailers case');
like(get('TE: gzip'), qr/te::/, 'no trailers');

TODO: {
local $TODO = 'not yet';

like(get('TE: x-trailers'), qr/te::/, 'trailers substring');
like(get('TE: gzip', 'TE: trailers'), qr/te:trailers:/,
	'trailers in second line');

}

###############################################################################

sub get {
	my (@te) = @_;

	return http(
		'GET / HTTP/1.1' . CRLF .
		'Host: localhost' . CRLF .
		join('', map { $_ . CRLF } @te) .
		'Connection: close' . CRLF . CRLF
	);
}

###############################################################################
