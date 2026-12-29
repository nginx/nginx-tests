#!/usr/bin/perl

# (C) Sergey Kandaurov
# (C) Nginx, Inc.

# Tests for HTTP/2 protocol with error_page directive.

###############################################################################

use warnings;
use strict;

use Test::More;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;
use Test::Nginx::HTTP2;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

my $t = Test::Nginx->new()->has(qw/http http_v2 proxy rewrite/)->plan(7)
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

        http2 on;
        lingering_close off;

        client_max_body_size 5;

        error_page 400 = /close;

        location / { }

        location /close {
            return 444;
        }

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

$t->write_file('413.html', 'SEE-THIS');
$t->write_file('range.html', 'SEE-THIS');

mkdir($t->testdir() . '/recursive');
$t->write_file('recursive/413.html', 'SEE-THIS');

$t->run();

###############################################################################

# tests for socket leaks with "return 444" in error_page

my ($s, $sid, $frames, $frame);

# make sure there is no socket leak when the request is rejected
# due to missing mandatory ":scheme" pseudo-header and "return 444;"
# is used in error_page 400 (ticket #274)

my $s1 = Test::Nginx::HTTP2->new();
$sid = $s1->new_stream({ headers => [
	{ name => ':method', value => 'GET' },
	{ name => ':path', value => '/' },
	{ name => ':authority', value => 'localhost' }]});
$frames = $s1->read(all => [{ type => 'RST_STREAM' }]);

($frame) = grep { $_->{type} eq "RST_STREAM" } @$frames;
is($frame->{sid}, $sid, 'error 400 return 444 - missing header');

# make sure there is no socket leak when the request is rejected
# due to invalid method with lower-case letters and "return 444;"
# is used in error_page 400 (ticket #2455)

my $s2 = Test::Nginx::HTTP2->new();
$sid = $s2->new_stream({ method => 'foo' });
$frames = $s2->read(all => [{ type => 'RST_STREAM' }]);

($frame) = grep { $_->{type} eq "RST_STREAM" } @$frames;
is($frame->{sid}, $sid, 'error 400 return 444 - invalid header');

# error_page 413 should work when the body is discarded,
# including with recursive_error_pages

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

$s = Test::Nginx::HTTP2->new();
$sid = $s->new_stream({ path => '/large', body => '0123456789' });
$frames = $s->read(all => [{ sid => $sid, fin => 1 }]);

($frame) = grep { $_->{type} eq "HEADERS" } @$frames;
is($frame->{headers}->{':status'}, 413, 'error 413 - status');

($frame) = grep { $_->{type} eq "DATA" } @$frames;
is($frame->{data}, 'SEE-THIS', 'error 413 - body');

$s = Test::Nginx::HTTP2->new();
$sid = $s->new_stream({ path => '/recursive/', body => '0123456789' });
$frames = $s->read(all => [{ sid => $sid, fin => 1 }]);

($frame) = grep { $_->{type} eq "HEADERS" } @$frames;
is($frame->{headers}->{':status'}, 413, 'error 413 recursive - status');

($frame) = grep { $_->{type} eq "DATA" } @$frames;
is($frame->{data}, 'SEE-THIS', 'error 413 recursive - body');

}

# a request without a body should not get Content-Length
# when redirected to a proxied location

$s = Test::Nginx::HTTP2->new();
$sid = $s->new_stream({ headers => [
	{ name => ':method', value => 'GET' },
	{ name => ':path', value => '/range.html' },
	{ name => ':scheme', value => 'http' },
	{ name => ':authority', value => 'localhost' },
	{ name => 'range', value => 'bytes=100-' }]});
$frames = $s->read(all => [{ sid => $sid, fin => 1 }]);

($frame) = grep { $_->{type} eq "DATA" } @$frames;
is($frame->{data}, 'length::', 'error 416 - no content length');

# while keeping $s1 and $s2, stop nginx; this should result in
# "open socket ... left in connection ..." alerts if any of these
# sockets are still open

$t->stop();

###############################################################################
