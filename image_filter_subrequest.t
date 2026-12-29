#!/usr/bin/perl

# (C) Nginx, Inc.

# Tests for image filter module in subrequests.

###############################################################################

use warnings;
use strict;

use Test::More;

use Socket qw/CRLF/;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

eval { require GD; };
plan(skip_all => 'GD not installed') if $@;

my $t = Test::Nginx->new()->has(qw/http image_filter ssi addition/)->plan(7)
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

        location /size {
            image_filter size;
            alias %%TESTDIR%%/;
        }

        location /buffered {
            image_filter size;
            addition_types *;
            add_after_body /added.html;
            alias %%TESTDIR%%/;
        }

        location /ssi {
            ssi on;
        }

        location /before.html {
            add_before_body /size/png;
        }

        location /after.html {
            add_after_body /size/png;
        }
    }
}

EOF

my $im = new GD::Image(10, 12);
my $white = $im->colorAllocate(255, 255, 255);

$t->write_file('png', $im->png);
$t->write_file('txt', 'text');
$t->write_file('ssi.html', 'X<!--#include virtual="/size/png" -->X');
$t->write_file('ssi_txt.html', 'X<!--#include virtual="/size/txt" -->X');
$t->write_file('before.html', 'SEE-THIS');
$t->write_file('after.html', 'SEE-THIS');
$t->write_file('added.html', 'SEE-THIS');

$t->run();

###############################################################################

my $json = '{ "img" : { "width": 10, "height": 12, "type": "png" } }' . CRLF;

like(http_get('/size/png'), qr/\Q$json\E$/, 'size');

TODO: {
todo_skip 'not yet', 6 unless $t->has_version('1.31.12');

# if data is buffered, there should be no interleaved data in output

like(http_get('/buffered/png'), qr/\Q$json\ESEE-THIS$/, 'buffered');

like(http_get('/ssi.html'), qr/X\Q$json\EX$/, 'ssi include');
like(http_get('/after.html'), qr/SEE-THIS\Q$json\E$/, 'after body');

my $r = get('/before.html');
like($r, qr/\Q$json\E.*SEE-THIS/s, 'before body');
unlike($r, qr/\x0d\x0a?0\x0d\x0a?\x0d\x0a?\w/, 'only final chunk');

# an error in a subrequest should not complete the response

like(get('/ssi_txt.html'), qr/\{\}\x0d\x0a\x0d\x0a$/,
	'ssi include wrong type');

}

###############################################################################

sub get {
	my ($uri) = @_;
	return http(<<EOF);
GET $uri HTTP/1.1
Host: localhost
Connection: close

EOF
}

###############################################################################
