#!/usr/bin/perl

# (C) Ievgen Bondarenko
# (C) Nginx, Inc.

# Tests for the landlock_path directive.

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

plan(skip_all => 'not linux') if $^O ne 'linux';

# landlock_create_ruleset(NULL, 0, LANDLOCK_CREATE_RULESET_VERSION)

plan(skip_all => 'no landlock in kernel') if syscall(444, 0, 0, 1) < 1;

my $t = Test::Nginx->new()->has(qw/http proxy cache dav/)
	->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

landlock_path %%TESTDIR%%/www;
landlock_path %%TESTDIR%%/file ro;
landlock_path %%TESTDIR%%/upload rw;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    proxy_cache_path   %%TESTDIR%%/cache  keys_zone=one:1m
                       use_temp_path=off;

    access_log   %%TESTDIR%%/logs/access.log;

    server {
        listen       127.0.0.1:8080;
        server_name  localhost;

        location / {
            root   %%TESTDIR%%/www;
        }

        location /outside/ {
            alias  %%TESTDIR%%/outside/;
        }

        location /file {
            alias  %%TESTDIR%%/file;
        }

        location /cache/ {
            proxy_pass         http://127.0.0.1:8081/;
            proxy_cache        one;
            proxy_cache_valid  any 1m;
            add_header         X-Cache-Status $upstream_cache_status;
        }

        location /body/ {
            proxy_pass                 http://127.0.0.1:8081/post/;
            client_body_in_file_only   on;
        }

        location /upload/ {
            alias        %%TESTDIR%%/upload/;
            dav_methods  PUT DELETE;
        }

        location /upload/www/ {
            alias        %%TESTDIR%%/www/;
            dav_methods  PUT DELETE;
        }

        location /links/ {
            alias             %%TESTDIR%%/www/;
            disable_symlinks  on;
        }
    }

    server {
        listen       127.0.0.1:8081;
        server_name  localhost;

        location / {
            root   %%TESTDIR%%/www;
        }

        location /post/ {
            return 200 POSTED;
        }
    }
}

EOF

mkdir($t->testdir() . '/' . $_) for qw/www outside upload logs/;

$t->write_file('www/t', 'SEE-THIS');
$t->write_file('outside/t', 'SECRET');
$t->write_file('file', 'SINGLE');

$t->try_run('no landlock_path')->plan(16);

###############################################################################

like(http_get('/t'), qr/SEE-THIS/, 'allowed directory');
like(http_get('/file'), qr/SINGLE/, 'allowed file');
like(http_get('/outside/t'), qr/403 Forbidden/, 'other directory');

like(http_get('/links/t'), qr/SEE-THIS/, 'disable_symlinks');

# cache and temporary files are allowed

like(http_get('/cache/t'), qr/MISS.*SEE-THIS/s, 'cache write');
like(http_get('/cache/t'), qr/HIT.*SEE-THIS/s, 'cache read');
like(http_body('POST', '/body/t'), qr/POSTED/, 'request body in file');

# writing requires the rw parameter

like(http_body('PUT', '/upload/t'), qr/201 Created/, 'write allowed');
is($t->read_file('upload/t'), '12345', 'file written');
like(http_body('DELETE', '/upload/t', ''), qr/204 No/, 'delete allowed');

like(http_body('PUT', '/upload/www/t'), qr/500 Internal/, 'write denied');
like(http_body('DELETE', '/upload/www/t', ''), qr/403 Forbidden/,
	'delete denied');

# log files are reopened by name in the worker process

rename($t->testdir() . '/logs/access.log', $t->testdir() . '/logs/access.old');

kill 'USR1', $t->read_file('nginx.pid');

for (1 .. 50) {
	last if -e $t->testdir() . '/logs/access.log';
	select undef, undef, undef, 0.1;
}

like(http_get('/t?reopened'), qr/SEE-THIS/, 'after reopen');

# the restriction applies to the new worker processes as well

$t->reload();

like(http_get('/t'), qr/SEE-THIS/, 'allowed directory after reload');
like(http_get('/outside/t'), qr/403 Forbidden/, 'other directory after reload');

$t->stop();

like($t->read_file('logs/access.log'), qr/reopened/, 'log reopened');

###############################################################################

sub http_body {
	my ($method, $url, $body) = @_;

	$body = '12345' unless defined $body;
	my $length = length $body;

	return http(<<EOF . $body);
$method $url HTTP/1.0
Host: localhost
Content-Length: $length

EOF
}

###############################################################################
