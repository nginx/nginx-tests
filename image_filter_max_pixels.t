#!/usr/bin/perl

# (C) Nginx, Inc.

# Tests for image filter module, image_filter_max_pixels directive.

###############################################################################

use warnings;
use strict;

use Test::More;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

eval { require GD; };
plan(skip_all => 'GD not installed') if $@;

my $t = Test::Nginx->new()->has(qw/http image_filter/)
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

        image_filter_max_pixels 11999;

        location /resize {
            image_filter resize 10 12;
            alias %%TESTDIR%%/;
        }

        location /rotate {
            image_filter rotate 90;
            alias %%TESTDIR%%/;
        }

        location /exact {
            image_filter resize 10 12;
            image_filter_max_pixels 12000;
            alias %%TESTDIR%%/;
        }

        location /off {
            image_filter resize 10 12;
            image_filter_max_pixels 0;
            alias %%TESTDIR%%/;
        }

        location /asis {
            image_filter resize 100 120;
            alias %%TESTDIR%%/;
        }

        location /size {
            image_filter size;
            alias %%TESTDIR%%/;
        }

        location /test {
            image_filter test;
            alias %%TESTDIR%%/;
        }
    }
}

EOF

my $im = new GD::Image(100, 120);
$im->colorAllocate(255, 255, 255);

$t->write_file('jpeg', $im->jpeg);
$t->write_file('gif', $im->gif);
$t->write_file('png', $im->png);

$im = GD::Image->newTrueColor(100, 120);
$t->write_file('webp', $im->can('webp') ? $im->webp : '');

$t->try_run('no image_filter_max_pixels')->plan(10);

###############################################################################

like(http_get('/resize/jpeg'), qr/415 Unsupported/, 'jpeg');
like(http_get('/resize/gif'), qr/415 Unsupported/, 'gif');
like(http_get('/resize/png'), qr/415 Unsupported/, 'png');

SKIP: {
skip 'no WebP support', 1 unless http_get('/off/webp') =~ /200 OK/;

like(http_get('/resize/webp'), qr/415 Unsupported/, 'webp');

}

like(http_get('/rotate/gif'), qr/415 Unsupported/, 'rotate');

is(gif_size('/exact/gif'), '10 12', 'not exceeded');
is(gif_size('/off/gif'), '10 12', 'off');

# the limit applies only to images that are decoded

is(gif_size('/asis/gif'), '100 120', 'as is');
like(http_get('/size/gif'), qr/"width": 100/, 'size');
like(http_get('/test/gif'), qr/200 OK/, 'test');

###############################################################################

sub gif_size {
	join ' ', unpack("x6v2", http_get_body(@_));
}

sub http_get_body {
	my ($uri) = @_;

	return undef if !defined $uri;

	my $text = http_get($uri);

	if ($text !~ /(.*?)\x0d\x0a?\x0d\x0a?(.*)/ms) {
		return undef;
	}

	return $2;
}

###############################################################################
