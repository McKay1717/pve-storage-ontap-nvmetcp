#!/usr/bin/perl

# The client's kept-alive connection against a real TLS server on 127.0.0.1:
# calls share one connection; a forked child never uses, shuts down or
# otherwise disturbs the parent's TLS session, whether it exits with _exit,
# exits normally or drops the inherited cache; a connection the server closed
# under a request is replaced for a GET and never for a write; a client that
# was not told verify_ssl 0 refuses the server's self-signed certificate. The
# server reports which connection served each request and how many it served.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";

use JSON;
use POSIX ();
use Test::More;

use PVE::Storage::OntapNvmeTcp::Api;

BEGIN {
    eval {
        require IO::Socket::IP;
        require IO::Socket::SSL;
        require IO::Socket::SSL::Utils;
        1;
    } or plan skip_all => 'needs IO::Socket::IP and IO::Socket::SSL';
}

delete $ENV{PERL_LWP_ENV_PROXY};

my ($cert, $key) = eval {
    IO::Socket::SSL::Utils::CERT_create(CA => 1, subject => { commonName => 'localhost' });
};
plan skip_all => "cannot create a test certificate: $@" if !$cert;

my $listen = IO::Socket::IP->new(
    LocalAddr => '127.0.0.1',
    LocalPort => 0,
    Listen    => 16,
    ReuseAddr => 1,
) or plan skip_all => "cannot listen on 127.0.0.1: $!";
my $port = $listen->sockport;

# One process per connection. Every reply says which connection (the
# handler's pid) served it and the how-manieth request on it that was. After
# a request for /api/close-next, the next request on that connection is read
# and the connection closed without an answer.
sub serve {
    my ($c) = @_;

    IO::Socket::SSL->start_SSL($c, SSL_server => 1, SSL_cert => $cert, SSL_key => $key)
        or return;
    my ($n, $close_next) = (0, 0);
    while (defined(my $line = <$c>)) {
        my %h;
        while (defined(my $l = <$c>)) {
            last if $l =~ /\A\r?\n\z/;
            $h{lc($1)} = $2 if $l =~ /\A([^:]+):\s*(.*?)\r?\n\z/;
        }
        read($c, my $body, $h{'content-length'}) if $h{'content-length'};
        last if $close_next;
        $n++;
        $close_next = 1 if $line =~ m{ /api/close-next[ ?]};
        my $json = encode_json({ conn => "$$", n => $n, records => [] });
        print $c "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
            . "Content-Length: " . length($json) . "\r\n\r\n$json";
    }
    $c->close();
}

my $server = fork() // die "fork: $!\n";
if (!$server) {
    $SIG{CHLD} = 'IGNORE';
    while (1) {
        my $c = $listen->accept() or next;
        my $pid = fork();
        if (defined($pid) && !$pid) {
            close($listen);
            serve($c);
            POSIX::_exit(0);
        }
        close($c);
    }
}
close($listen);
my $test_pid = $$;
END { kill('KILL', $server) if $server && $$ == $test_pid; }

my $api = PVE::Storage::OntapNvmeTcp::Api->new(
    mgmt_ip    => '127.0.0.1',
    username   => 'pve',
    password   => 'pw',
    vserver    => 'svm1',
    verify_ssl => 0,
);
$api->{base_url} = "https://127.0.0.1:$port/api";

sub served { my $r = $api->_get($_[0] // '/x'); return "$r->{conn}/$r->{n}"; }

# run $code in a forked child, which reports what served its request
sub in_child {
    my ($code) = @_;

    pipe(my $r, my $w) or die "pipe: $!\n";
    my $pid = fork() // die "fork: $!\n";
    if (!$pid) {
        close($r);
        my $res = eval { $code->() } // "error: $@";
        print $w $res;
        close($w);
        POSIX::_exit(0);
    }
    close($w);
    my $res = do { local $/; <$r> };
    waitpid($pid, 0);
    return $res;
}

my $first = served();
my ($conn) = $first =~ m{\A([0-9]+)/1\z};
ok($conn, 'first request on a new connection');
is(served(), "$conn/2", 'second request reuses it');

my $child = in_child(sub { served() });
like($child, qr{\A[0-9]+/1\z}, 'forked child: request on a new connection');
isnt(($child =~ m{\A([0-9]+)/})[0], $conn, "forked child: not the parent's connection");
is(served(), "$conn/3", 'parent: its TLS session is intact after the child');

$child = in_child(sub {
    my $res = served();
    # normal exit: global destruction runs DESTROY on the inherited sockets
    my $pid = fork() // die "fork: $!\n";
    if (!$pid) { undef $api; exit(0); }
    waitpid($pid, 0);
    return $res;
});
like($child, qr{\A[0-9]+/1\z}, 'child that exits normally');
is(served(), "$conn/4", 'parent: intact after a normal exit in a child');

$child = in_child(sub {
    my $res = served();
    @{$api->{inherited_conn_caches}} = (); # DESTROY of the inherited sockets
    return $res;
});
like($child, qr{\A[0-9]+/1\z}, 'child that drops the inherited cache');
is(served(), "$conn/5", 'parent: intact after the inherited cache was destroyed');

# control: what keeping the inherited cache guards against (the child has
# not sent anything, so the parent's cache is still the client's)
$child = in_child(sub {
    $_->close() for $api->{ua}->conn_cache->get_connections;
    return 'closed';
});
is($child, 'closed', 'child closes the inherited connection');
isnt((served() =~ m{\A([0-9]+)/})[0], $conn,
    "control: an explicit close() in a child ends the parent's session");

# a connection the server closes under a request
my $before = served('/close-next');
my ($c2) = $before =~ m{\A([0-9]+)/};
my @warnings;
{
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    $api->set_debug(3);
    my $after = served();
    isnt(($after =~ m{\A([0-9]+)/})[0], $c2, 'GET resent on a new connection');
    like($after, qr{/1\z}, 'GET answered on the new connection');
    like($warnings[0] // '', qr{-> no reply \(Server closed connection without sending any},
        'trace: the failed attempt');
    like($warnings[1] // '', qr{-> 200 in [0-9]+ ms \(retry, new connection\)\n\z},
        'trace: the retry');

    @warnings = ();
    served('/close-next');
    my $err = eval { $api->_request('PATCH', '/x', { size => 1 }); undef } // $@;
    like($err, qr{^cannot reach ONTAP API at https://127\.0\.0\.1 on PATCH /api/x: Server closed},
        'write on a connection closed under it fails');
    like($err, qr{\(the request may still have reached ONTAP: check whether it took effect},
        'write failure: outcome flagged as unknown');
    is(scalar(grep { /REST PATCH / } @warnings), 1, 'write not resent');
    $api->set_debug(0);
}
like(served(), qr{\A[0-9]+/1\z}, 'next request on a new connection');

# certificate checks are on unless verify_ssl is 0: a client left at the
# default, or given an undefined verify_ssl as the plugin passes for a
# storage without one, refuses this server's self-signed certificate
for my $v ([], [verify_ssl => undef]) {
    my $strict = PVE::Storage::OntapNvmeTcp::Api->new(
        mgmt_ip  => '127.0.0.1',
        username => 'pve',
        password => 'pw',
        vserver  => 'svm1',
        @$v,
    );
    $strict->{base_url} = "https://127.0.0.1:$port/api";
    my $err = eval { $strict->_get('/x'); undef } // $@;
    my $what = @$v ? 'verify_ssl undefined' : 'verify_ssl not given';
    like($err, qr{^cannot reach ONTAP API at https://127\.0\.0\.1 on GET /api/x: .*certificate}i,
        "$what: self-signed certificate refused");
    like($err, qr{\(TLS verification failed: check the ONTAP certificate}, '... and said so');
}

done_testing();
