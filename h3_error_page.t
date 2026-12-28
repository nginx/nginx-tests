#!/usr/bin/perl

# (C) Suraj Prajapati

# Tests for HTTP/3 protocol with error_page directive.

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

my $t = Test::Nginx->new()->has(qw/http http_v3 proxy rewrite cryptx/)
	->has_daemon('openssl')->plan(5)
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

        client_max_body_size 5;

        location / { }

        location /large {
            error_page 413 /413.html;
        }

        location /recursive/ {
            recursive_error_pages on;
            error_page 413 /recursive/413.html;
        }

        location /range.html {
            error_page 416 = @backend;
        }

        location @backend {
            max_ranges 0;
            proxy_pass http://127.0.0.1:8081;
        }
    }

    server {
        listen       127.0.0.1:8081;
        server_name  localhost;

        return 200 "length:$http_content_length:";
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

$t->write_file('413.html', 'SEE-THIS');
$t->write_file('range.html', 'SEE-THIS');

mkdir("$d/recursive");
$t->write_file('recursive/413.html', 'SEE-THIS');

$t->run();

###############################################################################

my ($s, $sid, $frames, $frame);

# error_page 413 should work when the body is discarded,
# including with recursive_error_pages

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

$s = Test::Nginx::HTTP3->new();
$sid = $s->new_stream({ path => '/large', body => '0123456789' });
$frames = $s->read(all => [{ sid => $sid, fin => 1 }]);

($frame) = grep { $_->{type} eq "HEADERS" } @$frames;
is($frame->{headers}->{':status'}, 413, 'error 413 - status');

($frame) = grep { $_->{type} eq "DATA" } @$frames;
is($frame->{data}, 'SEE-THIS', 'error 413 - body');

$s = Test::Nginx::HTTP3->new();
$sid = $s->new_stream({ path => '/recursive/', body => '0123456789' });
$frames = $s->read(all => [{ sid => $sid, fin => 1 }]);

($frame) = grep { $_->{type} eq "HEADERS" } @$frames;
is($frame->{headers}->{':status'}, 413, 'error 413 recursive - status');

($frame) = grep { $_->{type} eq "DATA" } @$frames;
is($frame->{data}, 'SEE-THIS', 'error 413 recursive - body');

}

# a request without a body should not get Content-Length
# when redirected to a proxied location

$s = Test::Nginx::HTTP3->new();
$sid = $s->new_stream({ headers => [
	{ name => ':method', value => 'GET' },
	{ name => ':path', value => '/range.html' },
	{ name => ':scheme', value => 'https' },
	{ name => ':authority', value => 'localhost' },
	{ name => 'range', value => 'bytes=100-' }]});
$frames = $s->read(all => [{ sid => $sid, fin => 1 }]);

($frame) = grep { $_->{type} eq "DATA" } @$frames;
is($frame->{data}, 'length::', 'error 416 - no content length');

###############################################################################
