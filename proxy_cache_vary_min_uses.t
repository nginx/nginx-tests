#!/usr/bin/perl

# Tests for changes to Vary with proxy_cache_min_uses.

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

my $t = Test::Nginx->new()->has(qw/http proxy cache rewrite/)
	->plan(28)->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    proxy_cache_path %%TESTDIR%%/cache keys_zone=one:1m;
    proxy_cache_key  $uri;

    map $arg_vary $body {
        Cookie           $http_cookie;
        Accept-Language  $http_accept_language;
        default          shared;
    }

    map $arg_short $lifetime {
        1        2s;
        default  60s;
    }

    server {
        listen       127.0.0.1:8080;
        server_name  localhost;

        location / {
            proxy_pass http://127.0.0.1:8081;
            proxy_cache one;
            proxy_cache_min_uses 2;
            add_header X-Cache-Status $upstream_cache_status;
        }
    }

    server {
        listen       127.0.0.1:8081;
        server_name  localhost;

        expires $lifetime;
        add_header Vary $arg_vary;
        add_header Cache-Control $arg_control;

        location / {
            return 200 "$body\n";
        }
    }
}

EOF

$t->run();

###############################################################################

# Select the origin response in the query string without changing the cache key.

for my $path (qw(remove replace keep no-store fresh)) {
	my $short = $path eq 'fresh' ? '' : '&short=1';
	my $url = "/$path?vary=Cookie$short";
	like(get($url, 'seed'), qr/X-Cache-Status: MISS/, "$path first use");
	like(get($url, 'seed'), qr/X-Cache-Status: MISS/, "$path second use");
	like(get($url, 'seed'), qr/X-Cache-Status: HIT/, "$path cached");
}

sleep(3);

# The first refetch replaces an expired primary entry if the Vary key changes.

like(get('/remove', 'one'), qr/X-Cache-Status: MISS.*\r\n\r\nshared\n/s,
	'removed Vary refetched');
like(get('/remove', 'two'), qr/X-Cache-Status: HIT.*\r\n\r\nshared\n/s,
	'removed Vary shared across cookies');

like(get('/replace?vary=Accept-Language', 'one'), qr/X-Cache-Status: MISS/,
	'changed Vary refetched');
like(get('/replace?vary=Accept-Language', 'two'), qr/X-Cache-Status: HIT/,
	'changed Vary shared across cookies');
like(get('/replace?vary=Accept-Language', 'two', 'fr'),
	qr/X-Cache-Status: MISS.*\r\n\r\nfr\n/s, 'new language isolated');

# An unchanged Vary key still needs two uses before the variant is stored.

like(get('/keep?vary=Cookie', 'one'), qr/X-Cache-Status: MISS.*id=one/s,
	'cookie variant first use');
like(get('/keep?vary=Cookie', 'one'), qr/X-Cache-Status: MISS.*id=one/s,
	'cookie variant second use');
like(get('/keep?vary=Cookie', 'one'), qr/X-Cache-Status: HIT.*id=one/s,
	'cookie variant cached');
like(get('/keep?vary=Cookie', 'two'), qr/X-Cache-Status: MISS.*id=two/s,
	'different cookie isolated');

like(get('/no-store?control=no-store', 'one'), qr/X-Cache-Status: MISS/,
	'uncacheable response refetched');
like(get('/no-store?control=no-store', 'two'), qr/X-Cache-Status: MISS/,
	'uncacheable response did not replace primary entry');
like(get('/fresh', 'one'), qr/X-Cache-Status: MISS/,
	'refetch used a different cookie while primary was fresh');
like(get('/fresh?vary=Cookie', 'seed'), qr/X-Cache-Status: HIT.*id=seed/s,
	'fresh primary entry still cached');

###############################################################################

sub get {
	my ($url, $cookie, $lang) = @_;
	$lang ||= 'en';

	return http(<<EOF);
GET $url HTTP/1.0
Host: localhost
Cookie: id=$cookie
Accept-Language: $lang

EOF
}

###############################################################################
