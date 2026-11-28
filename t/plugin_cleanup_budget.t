#!/usr/bin/perl

# The rollback of a failed allocation (_teardown_volume) and of a failed
# delete (_undo_free_steps) through the real REST client and its time
# budgets. An operation's write is sent only with the time left to wait for
# its answer (16 s), which would leave the 20 s of a rollback a few seconds
# of writes: on a slow ONTAP the volume delete was not sent, nor the retry's
# writes. A rollback's writes are sent until shortly before its end, and an
# operation that failed early leaves the rest of its own time to it. ONTAP
# answers each request in $LATENCY seconds of a clock of the test's own; the
# HTTP layer is a stand-in (_send), nothing touches ONTAP or /etc/pve.

use strict;
use warnings;

our $NOW;
BEGIN {
    $NOW = 1_800_000_000;
    *CORE::GLOBAL::time = sub () { return int($main::NOW) };
    *CORE::GLOBAL::sleep = sub (;$) { $main::NOW += $_[0] // 0; return $_[0] };
}

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use HTTP::Response;
use JSON;
use Test::More;
use URI;

BEGIN {
    eval {
        require PVE::Storage;
        require PVE::Storage::Custom::OntapNvmeTcpPlugin;
        1;
    } or plan skip_all => 'needs PVE::Storage and the PVE modules it loads (a PVE node)';
}

use NoPmxcfs;

# ONTAP: one volume with its namespace, mapped to one subsystem, maybe in a
# CG; $FAIL{what} = n: the first n requests of that kind answer 503;
# $SLOW{what} = [s, ...]: the requests of that kind take s more seconds each
my (%st, %FAIL, %SLOW, $LATENCY, @sent);

sub answer {
    my ($req, $code, $body) = @_;

    my $resp = HTTP::Response->new($code, $code == 200 ? 'OK' : 'Service Unavailable',
        ['Content-Type' => 'application/json'], encode_json($body));
    $resp->request($req);

    return $resp;
}

no warnings 'redefine';
# the plugin's wall-clock pauses (_pause) through the sleep() mocked above
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { sleep($_[0]) };
local *PVE::Storage::OntapNvmeTcp::Api::_send = sub {
    my ($self, $req) = @_;

    $NOW += $LATENCY;
    my $uri = URI->new($req->uri);
    my ($m, $p) = ($req->method, $uri->path);
    my $content = $req->content ? decode_json($req->content) : {};
    my $what = $m eq 'GET' ? '' : "$m $p";
    my $kind = $m eq 'GET' ? 'get'
        : $p =~ m{subsystem-maps} ? ($m eq 'POST' ? 'map' : 'unmap')
        : $p =~ m{/storage/namespaces/} ? 'nsdel'
        : $p =~ m{consistency-groups} ? 'cgadd'
        : $m eq 'DELETE' ? 'voldel'
        : ($content->{state} // '');
    $NOW += shift(@{ $SLOW{$kind} // [] }) // 0;
    push @sent, $kind if $m ne 'GET';
    if ($m ne 'GET' && ($FAIL{$kind} // 0) > 0) {
        $FAIL{$kind}--;
        return answer($req, 503, { error => { message => 'busy', code => '2' } });
    }

    my $body = {};
    if ($m eq 'GET' && $p eq '/api/storage/namespaces') {
        $body = { records => $st{ns} ? [{ uuid => 'ns-1', name => '/vol/vm_100_disk_0/x' }] : [] };
    }
    elsif ($m eq 'GET' && $p eq '/api/protocols/nvme/subsystem-maps') {
        $body = { records => [map { { subsystem => { uuid => $_, name => $_ } } }
            sort keys %{ $st{maps} }] };
    }
    elsif ($m eq 'GET' && $p eq '/api/storage/volumes') {
        # ONTAP gives the name a query by name asks for (the client takes
        # no record of another name)
        my %q = $uri->query_form;
        $body = { records => $st{vol} ? [{ uuid => 'vol-1', name => $q{name} }] : [] };
    }
    elsif ($kind eq 'unmap') {
        my ($sub) = $p =~ m{subsystem-maps/([^/]+)/};
        delete $st{maps}{$sub};
    }
    elsif ($kind eq 'map') {
        $st{maps}{ $content->{subsystem}{uuid} } = 1;
    }
    elsif ($kind eq 'nsdel') {
        $st{ns} = 0;
    }
    elsif ($kind eq 'voldel') {
        %st = (vol => 0, maps => {});
    }
    elsif ($kind eq 'offline' || $kind eq 'online') {
        $st{offline} = $kind eq 'offline' ? 1 : 0;
    }
    elsif ($kind eq 'cgadd') {
        $st{cg} = 1;
    }
    else {
        die "unexpected request $m $p\n";
    }

    return answer($req, 200, $body);
};
use warnings 'redefine';

my $api = PVE::Storage::OntapNvmeTcp::Api->new(
    mgmt_ip => '10.0.0.2', username => 'pve', password => 'pw', vserver => 'svm1',
);

sub setup {
    my (%opt) = @_;

    %st = (vol => 1, ns => 1, maps => { 'sub-1' => 1 }, offline => 0, cg => 0);
    %FAIL = %{ $opt{fail} // {} };
    %SLOW = %{ $opt{slow} // {} };
    $LATENCY = $opt{latency};
    @sent = ();
    $NOW = int($NOW) + 3600;
}

sub teardown {
    my ($started) = @_;

    my @w;
    local $SIG{__WARN__} = sub { push @w, $_[0] };
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_teardown_volume($api, 'vm_100_disk_0', $started);

    return join('', @w);
}

# -- the rollback of a failed allocation -----------------------------------------------

for my $lat (0.3, 0.6, 1, 1.2) {
    setup(latency => $lat);
    my $t0 = $NOW;
    my $warn = teardown();
    ok(!$st{vol}, "$lat s per request, no time left by the allocation: volume deleted")
        or diag($warn);
    is($warn, '', '... nothing to report');
    ok($NOW - $t0 <= 20, '... within the rollback\'s 20 s') or diag($NOW - $t0);
}

# a transient refusal: the second attempt still sends its writes
for my $lat (0.3, 1) {
    setup(latency => $lat, fail => { voldel => 1 });
    my $t0 = $NOW;
    my $warn = teardown();
    ok(!$st{vol}, "$lat s per request, volume delete refused once: retried, deleted")
        or diag($warn);
    like($warn, qr/^rollback of volume 'vm_100_disk_0' \(attempt 1\): volume delete: ONTAP API/,
        '... the refusal reported');
    unlike($warn, qr/incomplete|could not be verified/, '... nothing left');
    ok($NOW - $t0 <= 20, '... within 20 s') or diag($NOW - $t0);
}

# no time for a second attempt's writes: none, the volume reported. A second
# attempt made anyway would send no write either (the budget refuses them
# all): what tells is that it is not reported, nor paused for past the 20 s
setup(latency => 2.5, fail => { voldel => 1 });
my $t0 = $NOW;
my $warn = teardown();
is(scalar(grep { $_ eq 'voldel' } @sent), 1, 'no time for a second attempt: not made');
unlike($warn, qr/\(attempt 2\)/, '... nor reported');
ok($NOW - $t0 <= 20, '... no pause past the rollback\'s 20 s') or diag($NOW - $t0);
like($warn, qr/^\Qrollback of volume 'vm_100_disk_0' could not be verified (ONTAP time budget\E
    \Q exhausted, GET \/api\/storage\/volumes not sent) - it may still exist on ONTAP (its\E
    \Q namespace is deleted): check and clean it up manually\E$/mx,
    '... the volume reported, as far as known');
ok(!$st{offline}, '... back online: the delete\'s last write was still sent');

# the first attempt left the volume offline; the second took it offline
# again, too slowly for its DELETE, even sent late (the PATCH that brings the
# volume back online keeps its time, see the client's delete_volume), and
# brought it back online: no longer reported offline, which would say the
# hourly check skips it
setup(latency => 1, fail => { voldel => 1, online => 1 }, slow => { offline => [0, 3] });
$warn = teardown();
like($warn, qr/^\Qrollback of volume 'vm_100_disk_0' (attempt 1): volume delete: ONTAP API\E
    \Q error (503)\E.*\Q(volume left offline:\E/mx, 'first attempt: the volume left offline');
like($warn, qr/^\Qrollback of volume 'vm_100_disk_0' (attempt 2): volume delete: ONTAP time\E
    \Q budget exhausted, DELETE \/api\/storage\/volumes\/vol-1 not sent\E$/mx,
    '... second: its DELETE not sent');
is_deeply([grep { /^o(?:ff|n)line\z/ } @sent], [qw(offline online offline online)],
    '... after the volume was taken offline, then brought back online');
ok(!$st{offline}, '... online');
like($warn, qr/^\Qrollback of volume 'vm_100_disk_0' incomplete - it still exists on ONTAP\E
    \Q (its namespace is deleted) and must be cleaned up manually\E$/mx,
    '... reported as it is: not offline');

# the same when ONTAP refuses the second DELETE too, and the volume is
# brought back online after it
setup(latency => 0.3, fail => { voldel => 2, online => 1 });
$warn = teardown();
like($warn, qr/^\Qrollback of volume 'vm_100_disk_0' (attempt 1): volume delete: ONTAP API\E
    \Q error (503)\E.*\Q(volume left offline:\E/mx, 'first attempt: the volume left offline');
like($warn, qr/^\Qrollback of volume 'vm_100_disk_0' (attempt 2): volume delete: ONTAP API\E
    \Q error (503)\E/mx, '... second: its DELETE refused');
unlike($warn, qr/^[^\n]*\(attempt 2\)[^\n]*volume left offline/m, '... not left offline');
ok(!$st{offline}, '... online');
like($warn, qr/^\Qrollback of volume 'vm_100_disk_0' incomplete - it still exists on ONTAP\E
    \Q (its namespace is deleted) and must be cleaned up manually\E$/mx,
    '... reported as it is: not offline');

# an allocation that failed early leaves its own time to the rollback
setup(latency => 2.5, fail => { voldel => 1 });
$t0 = $NOW;
$warn = teardown($NOW - 5);
ok(!$st{vol}, 'failed early, slow ONTAP, delete refused once: retried, deleted')
    or diag($warn);
ok($NOW - $t0 <= 53, '... ending 58 s after the allocation started at the latest')
    or diag($NOW - $t0);

# -- the undo of a failed delete -----------------------------------------------------

# a delete that took the volume offline, unmapped it from two subsystems and
# took it out of its CG, then failed: all of it is put back
for my $lat (1, 1.5) {
    setup(latency => $lat);
    %st = (vol => 1, ns => 1, maps => {}, offline => 1, cg => 0);
    my $undo = {
        ns => { uuid => 'ns-1', name => '/vol/vm_100_disk_0/x' },
        maps => [['sub-1', 'pve'], ['sub-2', 'pve2']],
        cg => 'cg-1', offline => 1, vol_uuid => 'vol-1',
    };
    my @w;
    local $SIG{__WARN__} = sub { push @w, $_[0] };
    my $gone = PVE::Storage::Custom::OntapNvmeTcpPlugin::_undo_free_steps(
        $api, 'vm_100_disk_0', $undo,
    );
    is($gone, 0, "$lat s per request, undo of a failed delete: the volume is there");
    is_deeply([@st{qw(offline cg)}, sort keys %{ $st{maps} }], [0, 1, 'sub-1', 'sub-2'],
        '... back online, mapped to both subsystems, in its CG');
    is(join('', @w), '', '... nothing to report');
}

done_testing();
