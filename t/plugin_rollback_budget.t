#!/usr/bin/perl

# The restore of a snapshot rollback through the real REST client and the
# per-VM lock's time budget. An SVM-scoped account sends a restore only with
# 30 s of its budget left (15 s for ONTAP to finish it, see the client's
# _request); within the lock's 38 s, the lookups before it had 8 s, and a
# slow ONTAP failed every retry of the rollback. A restore leaves nothing to
# clean up, so it gets the time the lock keeps for a clean-up: up to 58 s
# after the lock was taken. A disk-by-disk restore needs every disk's copy
# of the snapshot looked up: that is done before the lock, as PVE checks a
# rollback first, and the restore of a VM of many disks keeps its time.
# A restore that ONTAP accepts and has not finished when the lock's time is
# up is followed after the lock, and the rollback returns once the disk's
# namespace, which ONTAP has offline meanwhile, is online again.
# ONTAP answers each request in $LATENCY seconds of a clock of the test's
# own; the HTTP layer is a stand-in (_send), nothing touches ONTAP or
# /etc/pve.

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

my $P = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';

# ONTAP: VM 100's $NDISK disks (0 and 1 by default) in its CG, each with
# the PVE snapshot $SNAP, and a CG snapshot of it covering them all.
# $CG_REFUSAL: ONTAP refuses the CG restore with a 400. $PARTIAL: ONTAP
# marks the CG snapshot partial (a member joined and left since), which is
# restored disk by disk.
my ($LATENCY, $SNAP, $CG_REFUSAL, @sent);
our ($PARTIAL, $NDISK) = (0, 2);
# A restore takes ONTAP $JOB_SECS seconds (undef: one request's latency):
# answered inline within the return_timeout it was sent with, as job-1
# past it, which ends in failure with $JOB_FAIL. The first $POLL_DOWN polls
# of the job get no answer, and with $POLL_REFUSED all get that HTTP status.
# The namespace of a disk is offline for the next $NS_OFFLINE lookups.
our ($JOB_SECS, $JOB_FAIL, $POLL_DOWN, $POLL_REFUSED, $NS_OFFLINE) = (undef, undef, 0, 0, 0);
my ($job_end, @polls, @gets, @ns_secs);

no warnings 'redefine';
local *PVE::Storage::OntapNvmeTcp::Api::_send = sub {
    my ($self, $req, $timeout) = @_;

    $NOW += $LATENCY;
    my $uri = URI->new($req->uri);
    my %q = $uri->query_form;
    my ($m, $p) = ($req->method, $uri->path);
    my $t = '2027-01-01T00:00:00+00:00';
    my $members = [map { { volume => { name => "vm_100_disk_$_" } } } 0 .. $NDISK - 1];
    my ($code, $body) = (200, {});
    push @gets, $p if $m eq 'GET';
    if ($m ne 'GET') {
        push @sent, "$m $p" . (defined($q{return_timeout}) ? " $q{return_timeout}" : '');
        if ($CG_REFUSAL && $p =~ m{/consistency-groups/}) {
            ($code, $body) = (400, { error => { message => 'not covered', code => '53411900' } });
        }
        elsif (defined($JOB_SECS) && $JOB_SECS <= ($q{return_timeout} // 0)) {
            $NOW += $JOB_SECS - $LATENCY;
        }
        elsif (defined($JOB_SECS)) {
            $job_end = $NOW - $LATENCY + $JOB_SECS;
            $NOW += $q{return_timeout} - $LATENCY;
            ($code, $body) = (202, { job => { uuid => 'job-1' } });
        }
    }
    elsif ($p eq '/api/cluster/jobs/job-1') {
        push @polls, $NOW;
        if ($POLL_DOWN-- > 0) {
            my $down = HTTP::Response->new(500, 'read timeout',
                ['Client-Warning' => 'Internal response'], 'read timeout');
            $down->request($req);
            return $down;
        }
        $body = {
            uuid => 'job-1', description => $sent[-1] =~ s/ [0-9]+\z//r,
            state => $NOW < $job_end ? 'running' : $JOB_FAIL ? 'failure' : 'success',
            ($JOB_FAIL ? (message => $JOB_FAIL, code => 917) : ()),
        };
        ($code, $body) = ($POLL_REFUSED, { error => { message => 'not authorized', code => '6' } })
            if $POLL_REFUSED;
    }
    elsif ($p eq '/api/storage/namespaces') {
        push @ns_secs, $timeout;
        $body = { records => [{
            uuid => 'ns-1', name => $q{name},
            status => { state => $NS_OFFLINE-- > 0 ? 'offline' : 'online' },
        }] };
    }
    elsif ($p eq '/api/storage/volumes') {
        $body = { records => [{ uuid => 'vol-1', name => $q{name} }] };
    }
    elsif ($p eq '/api/storage/volumes/vol-1/snapshots') {
        $body = { records => [{ uuid => 'vs-1', name => "pve_snap_$SNAP", create_time => $t }] };
    }
    elsif ($p eq '/api/application/consistency-groups') {
        $body = { records => [{ uuid => 'cg-1', name => 'pve_cg_vm_100',
            volumes => [map { $_->{volume} } @$members] }] };
    }
    elsif ($p eq '/api/application/consistency-groups/cg-1/snapshots') {
        $body = { records => [{ uuid => 'cs-1', name => "pve_snap_$SNAP", create_time => $t,
            is_partial => $PARTIAL ? JSON::true : JSON::false, snapshot_volumes => $members }] };
    }
    else {
        die "unexpected request $m $p\n";
    }
    my $resp = HTTP::Response->new($code, undef, ['Content-Type' => 'application/json'],
        encode_json($body));
    $resp->request($req);

    return $resp;
};
# the per-VM lock is had at once: _cg_lock's own code runs, with the budget it
# sets (see t/lib/NoPmxcfs.pm)
local *PVE::Cluster::cfs_lock_domain = \&NoPmxcfs::run_locked;
# the plugin's wall-clock pauses (_pause) through the sleep() mocked above
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { sleep($_[0]) };
use warnings 'redefine';

my %api;
for my $svm (0, 1) {
    $api{$svm} = PVE::Storage::OntapNvmeTcp::Api->new(
        mgmt_ip => '10.0.0.2', username => 'pve', password => 'pw', vserver => 'svm1',
        svm_scoped => $svm,
    );
}
my $SVM;
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $api{$SVM} };
use warnings 'redefine';

my $n = 0;

# roll disk 0 back, ONTAP answering in $lat s; the restores sent, and the error.
# With $pve, as PVE does: volume_rollback_is_possible first, outside the lock.
sub rollback {
    my ($svm, $lat, $refusal, $pve) = @_;

    ($SVM, $LATENCY, $CG_REFUSAL) = ($svm, $lat, $refusal);
    $SNAP = 's' . ++$n;
    @sent = ();
    $NOW = int($NOW) + 3600;
    my $scfg = {
        type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve',
        svm_scoped => $svm,
    };
    local $SIG{__WARN__} = sub { };
    eval {
        $P->volume_rollback_is_possible($scfg, 'st1', 'vm-100-disk-0', $SNAP) if $pve;
        $P->volume_snapshot_rollback($scfg, 'st1', 'vm-100-disk-0', $SNAP);
    };

    return ([@sent], $@);
}

for my $svm (0, 1) {
    for my $lat (1, 2, 3, 4, 5) {
        my ($sent, $err) = rollback($svm, $lat);
        is(scalar(@$sent), 1, "svm_scoped $svm, $lat s per request: the CG restored")
            or diag($err);
        like($sent->[0] // '', qr{^PATCH /api/application/consistency-groups/cg-1 }, '... by it');
        ok(!defined($PVE::Storage::OntapNvmeTcp::Api::LOCK_END), '... no budget left behind');
    }
}

my ($sent) = rollback(1, 1);
is_deeply($sent, ['PATCH /api/application/consistency-groups/cg-1 30'],
    'fast lookups: ONTAP gets the full 30 s for the restore');

# too slow even for that: refused before anything changes
my $err;
($sent, $err) = rollback(1, 6);
is_deeply($sent, [], 'svm_scoped, 6 s per request: nothing restored');
like($err, qr{^ONTAP\ time\ budget\ exhausted,\ PATCH\ /api/application/consistency-groups/cg-1
    \ not\ sent:\ ONTAP\ would\ have\ [0-9]+s\ to\ finish\ it}x, '... the restore refused');

# the CG restore refused by ONTAP: the disk's own restore still gets its time
for my $lat (1, 2) {
    ($sent, $err) = rollback(1, $lat, 1);
    is_deeply([map { (split(/ /, $_))[1] } @$sent],
        ['/api/application/consistency-groups/cg-1', '/api/storage/volumes/vol-1'],
        "svm_scoped, $lat s per request, CG restore refused: the disk restored on its own")
        or diag($err);
}

# A VM of 4 to 6 disks restored disk by disk: after ONTAP refused the CG
# restore, or for a snapshot ONTAP marks partial. Every disk needs a copy of
# its own of the snapshot, two lookups per disk: volume_rollback_is_possible
# makes them before the lock, and the disk's restore keeps its time
for my $case (['CG restore refused', 1, 0], ['partial snapshot', 0, 1]) {
    my ($what, $refusal, $partial) = @$case;
    local $PARTIAL = $partial;
    for my $disks (4, 6) {
        local $NDISK = $disks;
        for my $svm (0, 1) {
            for my $lat (1, 2) {
                ($sent, $err) = rollback($svm, $lat, $refusal, 1);
                my ($vol) = grep { m{^PATCH /api/storage/volumes/vol-1 } } @$sent;
                my $rt = $vol ? (split(/ /, $vol))[2] : 0;
                ok($rt >= 15, "$what, $disks disks, svm_scoped $svm, $lat s per request: the"
                    . " disk restored on its own, with ${rt}s for ONTAP") or diag($err);
            }
        }
    }
}

# ... at 1 s per request, ONTAP has the full 30 s for it
{
    local ($PARTIAL, $NDISK) = (0, 6);
    ($sent) = rollback(1, 1, 1, 1);
    is_deeply($sent, ['PATCH /api/application/consistency-groups/cg-1 30',
        'PATCH /api/storage/volumes/vol-1 30'],
        '6 disks, CG restore refused, 1 s per request: the disk restored with 30 s for ONTAP');
}

# PVE's own sequence: volume_rollback_is_possible for every disk before it
# stops the VM, then, for each disk, volume_rollback_is_possible again and
# the rollback under the lock. The copies looked up before the VM stopped
# may be close to $COPIES_CHECK_TTL old when the second check takes them;
# the rollback right after it, with the lock's lookups in between, still
# uses them instead of looking them up again within the restore's time.
sub rollback_all_disks {
    my ($svm, $lat, $refusal, $stop) = @_;

    ($SVM, $LATENCY, $CG_REFUSAL) = ($svm, $lat, $refusal);
    $SNAP = 's' . ++$n;
    @sent = ();
    $NOW = int($NOW) + 3600;
    my $scfg = {
        type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve',
        svm_scoped => $svm,
    };
    my @vols = map { "vm-100-disk-$_" } 0 .. $NDISK - 1;
    local $SIG{__WARN__} = sub { };
    my @done;
    eval {
        $P->volume_rollback_is_possible($scfg, 'st1', $_, $SNAP) for @vols;
        $NOW += $stop;
        for my $vol (@vols) {
            $P->volume_rollback_is_possible($scfg, 'st1', $vol, $SNAP);
            $P->volume_snapshot_rollback($scfg, 'st1', $vol, $SNAP);
            push @done, $vol;
        }
    };

    return (scalar(@done), $@);
}

for my $case (['CG restore refused', 1, 0], ['partial snapshot', 0, 1]) {
    my ($what, $refusal, $partial) = @$case;
    local $PARTIAL = $partial;
    local $NDISK = 4;
    for my $stop (0, 30, 46, 52, 59) {
        my ($done, $err) = rollback_all_disks(1, 2, $refusal, $stop);
        is($done, 4, "$what, svm_scoped, 2 s per request, VM stopped in ${stop}s: every disk"
            . " rolled back") or diag($err);
    }
}

# -- a restore that outlives the lock's time ------------------------------

# roll disk 0 back as PVE does, ONTAP answering in 1 s and taking $JOB_SECS
# seconds for the restore; what was sent, the error, the warnings, how long
# it took and how many polls of the job were made after the lock's 58 s
sub slow {
    my ($svm, %o) = @_;

    ($SVM, $LATENCY, $CG_REFUSAL) = ($svm, 1, $o{refusal});
    $SNAP = 's' . ++$n;
    (@sent, @polls, @gets, @ns_secs) = ();
    $NOW = int($NOW) + 3600;
    my $scfg = {
        type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve',
        svm_scoped => $svm,
    };
    my @warn;
    local $SIG{__WARN__} = sub { push @warn, @_ };
    my $t0 = $NOW;
    eval {
        $P->volume_rollback_is_possible($scfg, 'st1', 'vm-100-disk-0', $SNAP);
        $P->volume_snapshot_rollback($scfg, 'st1', 'vm-100-disk-0', $SNAP);
    };
    my $err = $@;
    my $late = grep { $_ - $t0 > 58 } @polls;
    if (!$err && $o{disk1}) {
        eval {
            $P->volume_rollback_is_possible($scfg, 'st1', 'vm-100-disk-1', $SNAP);
            $P->volume_snapshot_rollback($scfg, 'st1', 'vm-100-disk-1', $SNAP);
        };
        $err = $@;
    }

    return ([@sent], $err, join('', @warn), $NOW - $t0, $late);
}

my $waiting = qr{^rollback\ of\ 'st1:vm-100-disk-0'\ to\ 's[0-9]+':\ ONTAP\ has\ not\ finished
    \ the\ restore\ yet\ \(job\ job-1\);\ waiting\ for\ it,\ for\ 600\ s\ at\ most\n\z}x;

for my $svm (0, 1) {
    # 64 s, what a lab's array took under its nightly load
    local $JOB_SECS = 64;
    my ($sent, $err, $warn, $took, $late) = slow($svm, disk1 => 1);
    is($err, '', "svm_scoped $svm, a restore of 64 s: the rollback succeeds") or diag($err);
    is_deeply($sent, ['PATCH /api/application/consistency-groups/cg-1 30'],
        '... one restore asked for, which the second disk does not ask again');
    like($warn, $waiting, '... said to be waited for');
    ok($late > 0, '... its job followed past the time of the lock');
    ok($took >= 64 && $took < 90, "... for as long as it takes (${took}s)");
    ok(!defined($PVE::Storage::OntapNvmeTcp::Api::LOCK_END), '... no budget left behind');
}

{
    # within the lock's time: nothing to say
    local $JOB_SECS = 40;
    my ($sent, $err, $warn) = slow(0);
    is($err, '', 'a restore of 40 s: the rollback succeeds') or diag($err);
    is($warn, '', '... within the time of the lock, without a word');
}

{
    local ($JOB_SECS, $JOB_FAIL) = (64, 'snapshot is busy');
    my ($sent, $err, $warn) = slow(0);
    like($err, qr{^ONTAP\ job\ job-1\ \(PATCH\ /api/application/consistency-groups/cg-1\)
        \ failed:\ .*snapshot\ is\ busy}x, 'a restore that fails after the lock: its failure')
        or diag($err);
    like($warn, $waiting, '... after it was waited for');
    # not taken for done: the next disk asks for its restore
    local $JOB_FAIL;
    $JOB_SECS = 1;
    my @before = @sent;
    $SNAP =~ s/^s//;
    $n = $SNAP - 1;
    ($sent, $err) = slow(0, disk1 => 1);
    is($err, '', '... and the rollback run again restores') or diag($err);
    is(scalar(@$sent), 1, '... the CG, once');
}

{
    # longer than a rollback waits
    local $JOB_SECS = 700;
    my ($sent, $err, $warn, $took) = slow(0);
    like($err, qr{^ONTAP\ job\ job-1\ .*timed\ out:\ still\ 'running'\ after\ waiting
        \ [0-9]+s;\ ONTAP\ may\ still\ complete\ it}x, 'a restore of 700 s: given up on')
        or diag($err);
    ok($took >= 600 && $took < 700, "... after 600 s past the lock (${took}s)");
}

{
    # a management gateway that slow: polls without an answer say nothing
    # of the job, under the lock (one ends the wait there) and after it
    local ($JOB_SECS, $POLL_DOWN) = (64, 4);
    my ($sent, $err, $warn) = slow(0);
    is($err, '', 'polls of the job that get no answer: the rollback still succeeds')
        or diag($err);
    like($warn, $waiting, '... the job followed after the lock');
}

{
    # the disk's own restore, after ONTAP refused the CG's
    local $JOB_SECS = 64;
    my ($sent, $err, $warn) = slow(1, refusal => 1);
    is($err, '', 'a disk restored on its own in 64 s: the rollback succeeds') or diag($err);
    is_deeply([map { (split(/ /, $_))[1] } @$sent],
        ['/api/application/consistency-groups/cg-1', '/api/storage/volumes/vol-1'],
        '... one restore of the disk');
    like($warn, qr/ONTAP has not finished the restore yet \(job job-1\)/, '... waited for');
}

{
    # an account that may not read its job cannot follow it either
    local ($JOB_SECS, $POLL_REFUSED) = (64, 403);
    my ($sent, $err, $warn) = slow(1);
    like($err, qr{^ONTAP\ job\ job-1\ .*\ outlived\ return_timeout\ and\ this\ SVM-scoped
        \ account\ may\ not\ read\ it\ \(HTTP\ 403\)}x,
        'a job this SVM-scoped account may not read: reported as before') or diag($err);
    unlike($warn, qr/waiting for it/, '... nothing waited for');
}

{
    # An abort of the task (the GUI's Stop: SIGTERM, which PVE's worker
    # turns into a die) while the wait under the lock pauses between polls
    # of the restore's job: the rollback ends with it, nothing is followed
    local $JOB_SECS = 64;
    my $pauses = 0;
    no warnings 'redefine';
    local *CORE::GLOBAL::sleep = sub (;$) {
        die "received interrupt\n" if ++$pauses == 3;
        $main::NOW += $_[0] // 0;
        return $_[0];
    };
    use warnings 'redefine';
    my ($sent, $err, $warn, $took, $late) = slow(0);
    is($err, "received interrupt\n", 'aborted during the wait under the lock: the rollback ends'
        . ' with the abort');
    is($late, 0, '... no poll of the job after the lock');
    unlike($warn, qr/waiting for it/, '... nothing said to be waited for');
}

# -- the namespace of a restored disk --------------------------------------

{
    # offline for a while after the restore: waited for
    local $NS_OFFLINE = 5;
    my ($sent, $err, $warn, $took) = slow(0);
    is($err, '', 'namespace offline after the restore: the rollback succeeds') or diag($err);
    is($warn, '', '... without a word once it is online again');
    is(scalar(grep { $_ eq '/api/storage/namespaces' } @gets), 6, '... looked up until then');
    is_deeply([grep { $_ != 10 } @ns_secs], [], '... each lookup with 10 s for its answer');
    ok($took >= 10, "... a look every 2 s (${took}s)");
}

{
    # still offline two minutes later: said, the rollback is done all the same
    local $NS_OFFLINE = 1000;
    my ($sent, $err, $warn, $took) = slow(0);
    is($err, '', 'namespace that stays offline: the rollback is not failed for it')
        or diag($err);
    like($warn, qr{^'st1:vm-100-disk-0'\ is\ restored,\ but\ its\ namespace\ is\ still\ offline
        \ on\ ONTAP\ 120\ s\ later:\ a\ VM\ started\ on\ it\ now\ may\ not\ find\ its\ disk\n\z}x,
        '... said');
    ok($took >= 120 && $took < 150, "... after 120 s of looking (${took}s)");
}

done_testing();
