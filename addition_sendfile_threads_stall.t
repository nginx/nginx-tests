#!/usr/bin/perl

# (C) Gabriel Clima
# (C) Gcore

# Tests for addition module with sendfile in threads.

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

plan(skip_all => 'no sendfile in threads') if $^O ne 'linux';

my $t = Test::Nginx->new()->has(qw/http addition threads/)->plan(1);

$t->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    server {
        listen       127.0.0.1:8080 sndbuf=8k;
        server_name  localhost;

        sendfile on;
        aio threads;

        location / {
            add_after_body /after.html;
            addition_types *;
        }

        location /after.html {
            sendfile off;
        }
    }
}

EOF

$t->write_file('index.html', 'x' x (256 * 1024));
$t->write_file('after.html', 'y' x (128 * 1024));
$t->run();

###############################################################################

# the after body subrequest was active when the main request
# sendfile thread task completed, and its output was stalled

TODO: {
todo_skip 'stalls', 1 unless $t->has_version('1.31.12')
	or $ENV{TEST_NGINX_UNSAFE};

local $TODO = 'not yet' unless $t->has_version('1.31.12');

like(http_get('/'), qr/xy+$/, 'sendfile in threads');

}

###############################################################################
