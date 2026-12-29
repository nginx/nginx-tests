#!/usr/bin/perl

# (C) Nginx, Inc.

# Tests for slice filter with image filter.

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

my $t = Test::Nginx->new()->has(qw/http proxy slice image_filter/)->plan(3)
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

        proxy_set_header   Range  $slice_range;

        location / {
            image_filter size;

            slice 1m;

            proxy_pass    http://127.0.0.1:8081/;
        }

        location /small/ {
            image_filter size;

            slice 32;

            proxy_pass    http://127.0.0.1:8081/;
        }
    }

    server {
        listen       127.0.0.1:8081;
        server_name  localhost;

        location / { }
    }
}

EOF

my $im = new GD::Image(10, 12);
my $white = $im->colorAllocate(255, 255, 255);

$t->write_file('png', $im->png);

$t->run();

###############################################################################

my $json = '{ "img" : { "width": 10, "height": 12, "type": "png" } }' . CRLF;

like(http_get('/png'), qr/\Q$json\E$/, 'slice');

TODO: {
local $TODO = 'not yet' unless $t->has_version('1.31.12');

# an image that is not complete in the first slice is rejected,
# and the next slice is not requested

my $r = http_get('/small/png');
like($r, qr/ 415 /, 'slice smaller than image');
unlike($r, qr/\{\}/, 'slice smaller than image - next slice');

}

###############################################################################
