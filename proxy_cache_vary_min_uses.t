#!/usr/bin/perl

# Tests for changes to Vary with proxy_cache_min_uses.

###############################################################################

use warnings;
use strict;

use IO::Select;
use IO::Socket::INET;
use Test::More;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx qw/ :DEFAULT http_end /;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

my $t = Test::Nginx->new()->has(qw/http proxy cache rewrite map/)
	->plan(58)->write_file_expand('nginx.conf', <<'EOF');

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
            proxy_cache_lock on;
            proxy_cache_lock_timeout 200ms;
            proxy_cache_revalidate on;
            add_header X-Cache-Status $upstream_cache_status;
        }
    }

    server {
        listen       127.0.0.1:8081;
        server_name  localhost;

        expires $lifetime;
        add_header Vary $arg_vary;
        add_header Accept-Ranges $arg_ranges;
        add_header Cache-Control $arg_control;
        add_header ETag '"seed"';

        location / {
            if ($arg_hold) {
                rewrite ^ /hold last;
            }
            if ($http_if_none_match = '"seed"') {
                return 304;
            }
            return 200 "$body\n";
        }

        location = /hold {
            proxy_pass http://127.0.0.1:8082;
        }
    }
}

EOF

$t->run();

###############################################################################

# Select the origin response in the query string without changing the cache key.

for my $path (qw/remove replace keep no-store fresh locked renewed restart
	range/)
{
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

my $origin = IO::Socket::INET->new(
	LocalAddr => '127.0.0.1:' . port(8082), Listen => 2, ReuseAddr => 1
) or die "listen: $!";

# Keep the second request for a variant in flight while a third times out
# on its cache lock.  Only the lock owner may populate the cache.

like(get('/locked?vary=Cookie', 'one'), qr/X-Cache-Status: MISS/,
	'first use of locked variant');
my ($pending, $upstream) = hold('/locked?vary=Cookie&hold=1', 'one');
like(get('/locked', 'one'), qr/X-Cache-Status: MISS.*\r\n\r\nshared\n/s,
	'lock waiter refetched');
like(get('/locked', 'two'), qr/X-Cache-Status: MISS/,
	'lock waiter did not populate primary');
like(finish($pending, $upstream), qr/X-Cache-Status: MISS.*delayed/s,
	'lock owner completed');

# A 304 updates the primary file in place while a different cookie waits
# for the origin.  The delayed 200 must leave the renewed entry fresh.

($pending, $upstream) = hold('/renewed?hold=1', 'one');
like(get('/renewed?vary=Cookie', 'seed'),
	qr/X-Cache-Status: REVALIDATED.*\r\n\r\nid=seed\n/s, 'primary revalidated');
like(finish($pending, $upstream), qr/X-Cache-Status: MISS.*delayed/s,
	'delayed refetch completed');
like(get('/renewed?vary=Cookie', 'seed'),
	qr/X-Cache-Status: HIT.*\r\n\r\nid=seed\n/s, 'revalidated primary retained');

# Restart with the files on disk and an empty shared cache zone.  The
# first lookup of the expired primary uses a different cookie.

$t->stop()->run();
like(get('/restart', 'one'), qr/X-Cache-Status: MISS.*\r\n\r\nshared\n/s,
	'cold cache refetched');
like(get('/restart', 'two'), qr/X-Cache-Status: HIT.*\r\n\r\nshared\n/s,
	'cold cache adopted new Vary');
like(get('/keep?vary=Cookie', 'three'), qr/X-Cache-Status: MISS.*id=three/s,
	'cold cache refetched a new cookie variant');
like(get('/keep?vary=Cookie', 'one'), qr/X-Cache-Status: HIT.*id=one/s,
	'cold cache retained the stored cookie variant');

# A request below the threshold forwards Range to the origin.  If the
# origin ignores it, preserve the full response even when Vary changes.

my %range = (
	'keep?vary=Cookie&ranges=none' => 'id=range',
	'range?ranges=none' => 'shared',
);

for my $url (sort keys %range) {
	my $r = http(<<EOF);
GET /$url HTTP/1.0
Host: localhost
Cookie: id=range
Range: bytes=0-2

EOF
	like($r, qr/^HTTP\/1\.\d 200 /, "$url full response");
	like($r, qr/Accept-Ranges: none/i, "$url range policy");
	like($r, qr/\r\n\r\n$range{$url}\n\z/, "$url complete body");
}
like(get('/range', 'other'), qr/X-Cache-Status: HIT.*\r\n\r\nshared\n/s,
	'full response cached after Vary was removed');

###############################################################################

sub get {
	my ($url, $cookie, $lang, %extra) = @_;
	$lang ||= 'en';

	return http(<<EOF, %extra);
GET $url HTTP/1.0
Host: localhost
Cookie: id=$cookie
Accept-Language: $lang

EOF
}

sub hold {
	my ($url, $cookie) = @_;
	my $pending = get($url, $cookie, 'en', start => 1);
	IO::Select->new($origin)->can_read(5) or die "origin request timed out";
	my $upstream = $origin->accept() or die "accept: $!";
	while (<$upstream>) {
		last if /^\r?\n$/;
	}
	return ($pending, $upstream);
}

sub finish {
	my ($pending, $upstream) = @_;
	print $upstream "HTTP/1.0 200 OK\r\nContent-Length: 8\r\n\r\ndelayed\n";
	close $upstream;
	return http_end($pending);
}

###############################################################################
