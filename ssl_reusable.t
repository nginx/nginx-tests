#!/usr/bin/perl

# (C) Vadim Zhestikov
# (C) Nginx, Inc.

# Tests for http ssl module, reusable connections.

###############################################################################

use warnings;
use strict;

use Test::More;

use Socket qw/ SOL_SOCKET SO_RCVBUF /;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

plan(skip_all => 'not linux') if $^O ne 'linux';

my $t = Test::Nginx->new()->has(qw/http http_ssl socket_ssl/)
	->has_daemon('openssl')->plan(1)
	->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
    worker_connections 16;
}

http {
    %%TEST_GLOBALS_HTTP%%

    server {
        listen       127.0.0.1:8443 ssl sndbuf=4k;
        listen       127.0.0.1:8080;
        server_name  localhost;

        ssl_certificate_key localhost.key;
        ssl_certificate localhost.crt;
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

$t->write_file('index.html', 'X' x 12000);

$t->run();

###############################################################################

# on Linux, shrinking the receive buffer on an established connection
# drops data beyond it, so the responses stay unacknowledged in the server
# socket buffer, leaving no room for close notify

my $s = http('', start => 1, SSL => 1);
$s->setsockopt(SOL_SOCKET, SO_RCVBUF, 1) or die $!;

http(<<EOF, start => 1, socket => $s);
GET / HTTP/1.1
Host: localhost

GET /?last HTTP/1.1
Host: localhost

EOF

for (1 .. 50) {
	last if $t->read_file('access.log') =~ /last/;
	select undef, undef, undef, 0.1;
}

# reusing connections is expected to get past the one in ssl shutdown

my @conn = map { http('', start => 1) } 1 .. 16;

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

like(http_get('/'), qr/200 OK/, 'reuse with pending ssl shutdown');

}

$t->todo_alerts() unless $t->has_version('1.31.12');

###############################################################################
