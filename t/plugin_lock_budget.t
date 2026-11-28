#!/usr/bin/perl

# pmxcfs aborts the code run under one of its locks after 60 s: the REST calls
# the plugin makes under its per-VM lock and in the operations PVE runs under
# its storage lock share a time budget that ends before that, and the rollback
# of a failed operation gets one of its own; the work an allocation or a
# linked clone does under the per-VM lock gets a budget of its own, that lock
# is not waited for past the time a write still needs, and a new disk is
# never left out of its VM's CG for want of time, whether it joins the CG or
# creates it. The lookups of an object just created stop before the budget
# ends instead of pausing past it. Runs against an in-memory ONTAP
# (t/lib/FakeOntap.pm); nothing touches ONTAP or /etc/pve.

use strict;
use warnings;

# a clock of the test's own while $NOW is set, which sleep() advances
our $NOW;
BEGIN {
    *CORE::GLOBAL::time = sub () { return $main::NOW // CORE::time() };
    *CORE::GLOBAL::sleep = sub {
        return CORE::sleep($_[0]) if !defined($main::NOW);
        $main::NOW += $_[0];
        return $_[0];
    };
}

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use File::Temp ();
use Test::More;

BEGIN {
    eval {
        require PVE::Storage;
        require PVE::Storage::Custom::OntapNvmeTcpPlugin;
        1;
    } or plan skip_all => 'needs PVE::Storage and the PVE modules it loads (a PVE node)';
}

use FakeOntap;
use NoPmxcfs;

my $P = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $scfg = { type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve' };

sub lock_left {
    my $end = $PVE::Storage::OntapNvmeTcp::Api::LOCK_END;
    return defined($end) ? $end - time() : undef;
}

# the per-VM lock is had at once: _cg_lock's own code runs, with the budget it
# sets (see t/lib/NoPmxcfs.pm)
no warnings 'redefine';
local *PVE::Cluster::cfs_lock_domain = \&NoPmxcfs::run_locked;
# the plugin's wall-clock pauses (_pause) through the sleep() mocked above
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { sleep($_[0]) };
use warnings 'redefine';

my $left;
PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock($scfg, 100, sub { $left = lock_left() });
ok($left >= 37 && $left <= 38, "per-VM lock: 38 s for its REST calls ($left)");
ok(!defined(lock_left()), '... none outside it');

PVE::Storage::OntapNvmeTcp::Api::lock_budget(10, sub {
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock($scfg, 100, sub { $left = lock_left() });
});
ok($left <= 10, 'nested in a shorter budget: the shorter one');

# an allocation whose namespace cannot be created: its rollback runs with a
# budget of its own, not with what the allocation left
my $ontap = FakeOntap->new();
my @seen;
{
    no warnings 'redefine';
    # the volume's lookups: by name, and by what it carries (the create's
    # mark, see _confirm_followed_create)
    my $orig = \&FakeOntap::get_volume_uuid;
    *FakeOntap::get_volume_uuid = sub { push @seen, lock_left(); return $orig->(@_) };
    my $orig_id = \&FakeOntap::get_volume_identity;
    *FakeOntap::get_volume_identity = sub { push @seen, lock_left(); return $orig_id->(@_) };
}
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::find_free_diskname = sub { 'vm-100-disk-0' };
use warnings 'redefine';

$ontap->fail('create_namespace', "ONTAP API error (400) on POST /api/storage/namespaces: no\n");
my $warnings = '';
local $SIG{__WARN__} = sub { $warnings .= $_[0] };
eval { $P->alloc_image('st1', $scfg, 100, 'raw', undef, 1024) };
like($@, qr/^failed to create namespace vm_100_disk_0: ONTAP API error \(400\)/,
    'allocation fails with ONTAP\'s reason');
ok($seen[0] >= 37 && $seen[0] <= 38, "allocation: 38 s for its REST calls ($seen[0])");
ok($seen[-1] >= 57 && $seen[-1] <= 58,
    "failed early, its rollback: the rest of the allocation's 38 s and 20 s more ($seen[-1])");
ok(!$ontap->vol('vm_100_disk_0'), '... which removed the volume');
ok(!defined(lock_left()), 'no budget left behind');

# a delete ONTAP refuses: what free_image undid is put back with a budget of
# its own, not with what the delete left (its lookup of the volume comes first)
{
    my $busy = "ONTAP API error (409) on DELETE /api/storage/volumes/x: volume is busy\n";
    my $delete_secs = 0;
    no warnings 'redefine';
    local $PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = File::Temp::tempdir(CLEANUP => 1);
    local *FakeOntap::delete_volume = sub {
        my ($self, $uuid, $force) = @_;
        $self->_call('delete_volume', $uuid, $force ? 1 : 0);
        $NOW += $delete_secs;
        die $busy;
    };
    use warnings 'redefine';
    local $NOW = CORE::time();

    for my $c (
        [0, 57, 58, "failed early: the rest of the delete's 38 s and 20 s more"],
        [45, 20, 20, 'failed after 45 s: 20 s of its own'],
    ) {
        my ($secs, $min, $max, $what) = @$c;
        $ontap = FakeOntap->new();
        $ontap->add_volume('vm_100_disk_0');
        $ontap->create_namespace('vm_100_disk_0', 'vm_100_disk_0', 4096);
        $delete_secs = $secs;
        @seen = ();
        eval { $P->free_image('st1', $scfg, 'vm-100-disk-0') };
        is($@, "failed to delete volume 'vm_100_disk_0': $busy", "refused delete ($secs s)");
        ok($seen[-1] >= $min && $seen[-1] <= $max, "... $what ($seen[-1])");
        ok($ontap->vol('vm_100_disk_0')->{ns}, '... the disk kept');
        ok(!defined(lock_left()), '... no budget left behind');
    }
}

# -- the per-VM lock of an allocation or linked clone: a budget of its own ----------------

# FakeOntap with the client's rule (see the client's _request): a write is
# sent only with write_floor() seconds of the budget left, a GET with 1; each
# call takes $COST{method} seconds of the test's clock (writes 1 by default).
# What the client tells of the volume delete that just failed sends nothing,
# whatever its name.
my (%COST, $LOCK_WAIT);
{
    no warnings 'redefine';
    for my $m (grep { /^(?:create|delete|set|add|remove|map|unmap|clone|get|list)_/ }
        sort keys %FakeOntap::)
    {
        next if $m =~ /^delete_(?:refused_for|left_state)\z/;
        my $orig = FakeOntap->can($m) or next;
        my $write = $m !~ /^(?:get|list)_/;
        no strict 'refs';
        *{"FakeOntap::$m"} = sub {
            if (defined($NOW)) {
                my $end = $PVE::Storage::OntapNvmeTcp::Api::LOCK_END;
                my $need = $write ? PVE::Storage::OntapNvmeTcp::Api::write_floor() : 1;
                die "ONTAP time budget exhausted, $m not sent\n"
                    if defined($end) && int($end - time()) < $need;
                $NOW += $COST{$m} // ($write ? 1 : 0);
            }
            return $orig->(@_);
        };
    }
}
# the per-VM lock is had after $LOCK_WAIT seconds ('all': its whole timeout),
# or not within its timeout; a list of them gives one per lock taken. Each
# lock's timeout is kept in @LOCK_TIMEOUTS, with the time it was asked for
my @LOCK_TIMEOUTS;
no warnings 'redefine';
local *PVE::Cluster::cfs_lock_domain = sub {
    my ($domain, $timeout, $code) = @_;
    $@ = undef;
    push @LOCK_TIMEOUTS, [$timeout, $NOW];
    my $w = ref($LOCK_WAIT) ? shift(@$LOCK_WAIT) : $LOCK_WAIT;
    my $wait = ($w // 0) eq 'all' ? $timeout : $w // 0;
    if (defined($NOW) && $wait > $timeout) {
        $NOW += $timeout;
        $@ = "got lock request timeout\n";
        return undef;
    }
    $NOW += $wait if defined($NOW);
    return eval { $code->() };
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::find_free_diskname = sub { 'vm-100-disk-1' };
use warnings 'redefine';

my $cgscfg = { %$scfg, snapshot_policy => 'hourly' };

# VM 100 has disk 0 in its CG; ONTAP is busy: the volume POST takes 8 s, the
# map 14 s
sub vm100 {
    $ontap = FakeOntap->new();
    $ontap->add_volume('vm_100_disk_0');
    $ontap->add_cg('pve_cg_vm_100', 'vm_100_disk_0');
    %COST = (create_volume => 8, clone_volume => 8, map_namespace_to_subsystem => 14);
    $warnings = '';
}

# VM 100 has no CG yet: its first disk, or a linked clone of a template into
# it, creates one. ONTAP is as busy, and the CG lookup takes 1 s, so that a
# lock had with the time for one write left has none for the CG's creation
sub newvm {
    $ontap = FakeOntap->new();
    %COST = (create_volume => 8, clone_volume => 8, map_namespace_to_subsystem => 14,
        get_consistency_group => 1);
    $warnings = '';
}

# the operations below start at T0, so that the per-VM lock is waited for
# at most until T0 + 95 less a write's time
my $T0 = 1_800_000_000;

# returns what alloc_image returned, its error and the seconds it took;
# $setup (default vm100) sets ONTAP up
sub alloc_slow {
    my ($wait, $setup) = @_;

    ($setup // \&vm100)->();
    $NOW = $T0;
    $LOCK_WAIT = $wait;
    @LOCK_TIMEOUTS = ();
    my $r = eval { $P->alloc_image('st1', $cgscfg, 100, 'raw', undef, 1024 * 1024) };
    my $err = $@;
    my $took = $NOW - $T0;
    $NOW = undef;

    return ($r, $err, $took);
}

# was the lock wait $n (from 0) capped at the time a write still needs?
sub capped {
    my ($n) = @_;

    my ($timeout, $at) = @{ $LOCK_TIMEOUTS[$n] // return 0 };
    my $cap = int($T0 + 95 - $at) - PVE::Storage::OntapNvmeTcp::Api::write_floor();
    $cap = 1 if $cap < 1;

    return $timeout == $cap ? 1 : 0;
}

sub member {
    my $cg = $ontap->cg('pve_cg_vm_100') // return 0;
    return (grep { $_ eq $_[0] } @{ $cg->{members} }) ? 1 : 0;
}

my ($r, $err) = alloc_slow();
is($r, 'vm-100-disk-1', 'slow allocation: done') or diag($err);
ok(member('vm_100_disk_1'), '... the disk in the VM\'s CG (with a budget of its own)');
is($warnings, '', '... without a warning');

($r, $err) = alloc_slow(30);
ok(member('vm_100_disk_1'), 'per-VM lock held 30 s by another operation: the disk joins');

# the per-VM lock is had too late for the writes: the allocation fails and is
# rolled back, instead of leaving the disk out of the CG
($r, $err) = alloc_slow(65);
like($err, qr/^failed to provision namespace vm_100_disk_1: got lock request timeout/,
    'per-VM lock not had in time: allocation fails');
ok(!$ontap->vol('vm_100_disk_1'), '... rolled back');
# the lock is not waited for past the time a write still needs: held 57 s by
# another operation, it is given up after 55 (it is asked for 24 s in)
($r, $err) = alloc_slow(57);
like($err, qr/^failed to provision namespace vm_100_disk_1: got lock request timeout/,
    'per-VM lock held 57 s: allocation fails');
ok(capped(0), "... waited for $LOCK_TIMEOUTS[0][0] s, no longer than a write allows");
ok(!$ontap->vol('vm_100_disk_1'), '... rolled back');
# had with the time for one write left: the CG's policy is set, the
# membership is not sent
($r, $err) = alloc_slow('all');
like($err, qr/^\Qfailed to provision namespace vm_100_disk_1: ONTAP time budget exhausted,\E
    \Q add_volume_to_consistency_group not sent\E/x,
    'per-VM lock had too late to join the CG: allocation fails');
is(scalar($ontap->calls_of('set_consistency_group_snapshot_policy')), 1,
    '... after the policy\'s write');
ok(!$ontap->vol('vm_100_disk_1'), '... rolled back');
unlike($warnings, qr/9\.12\.1/, '... no word of the ONTAP release');
# with a slower CG lookup, the time for one write left goes to it: the
# policy's write is not sent either
($r, $err) = alloc_slow('all', sub { vm100(); $COST{get_consistency_group} = 1 });
like($err, qr/^\Qfailed to provision namespace vm_100_disk_1: ONTAP time budget exhausted,\E
    \Q set_consistency_group_snapshot_policy not sent\E/x,
    'no time for the CG\'s policy: allocation fails');
ok(!$ontap->vol('vm_100_disk_1'), '... rolled back');
unlike($warnings, qr/could not set snapshot policy/, '... not a warning');

# a new VM: its CG is created with the disk, or the allocation fails and is
# rolled back, instead of leaving the disk out of a CG with no schedule of
# the CG's
($r, $err) = alloc_slow(undef, \&newvm);
is($r, 'vm-100-disk-1', 'slow allocation, new VM: done') or diag($err);
ok(member('vm_100_disk_1'), '... in a new CG');
($r, $err) = alloc_slow('all', \&newvm);
like($err, qr/^\Qfailed to provision namespace vm_100_disk_1: ONTAP time budget exhausted,\E
    \Q create_consistency_group not sent\E/x,
    'new VM, per-VM lock had too late to create the CG: allocation fails');
ok(!$ontap->vol('vm_100_disk_1'), '... rolled back');
ok(!$ontap->cg('pve_cg_vm_100'), '... no CG');
unlike($warnings, qr/failed to create CG/, '... no fallback to a schedule of its own');

# ONTAP refusing the CG's creation: the disk keeps a schedule of its own, as
# before
newvm();
$ontap->fail('create_consistency_group',
    "ONTAP API error (400) on POST /api/application/consistency-groups: not supported\n");
is(eval { $P->alloc_image('st1', $cgscfg, 100, 'raw', undef, 1024 * 1024) }, 'vm-100-disk-1',
    'CG creation refused by ONTAP: allocation done') or diag($@);
like($warnings, qr/^\Qfailed to create CG pve_cg_vm_100 \E\S+\Q this disk falls back to\E
    \Q per-volume (non-atomic) snapshots: ONTAP API error (400)\E/xm, '... with a warning');
ok(!$ontap->cg('pve_cg_vm_100'), '... no CG');
is($ontap->vol('vm_100_disk_1')->{policy}, 'hourly', '... and a schedule of its own');

# ONTAP refusing the membership change: the disk stays out, as before
vm100();
$ontap->fail('add_volume_to_consistency_group',
    "ONTAP API error (400) on PATCH /api/application/consistency-groups/x: not supported\n");
is(eval { $P->alloc_image('st1', $cgscfg, 100, 'raw', undef, 1024 * 1024) }, 'vm-100-disk-1',
    'membership refused by ONTAP: allocation done') or diag($@);
like($warnings, qr/^\Qfailed to add vm_100_disk_1 to CG pve_cg_vm_100 (modifying CG membership\E
    \Q needs ONTAP 9.12.1+); this disk will be excluded\E/xm, '... with the ONTAP release hint');
is($ontap->vol('vm_100_disk_1')->{policy}, 'hourly', '... and a schedule of its own');
vm100();
$ontap->fail('add_volume_to_consistency_group',
    "cannot reach ONTAP API at https://10.0.0.2 on PATCH /api/x: timeout\n");
eval { $P->alloc_image('st1', $cgscfg, 100, 'raw', undef, 1024 * 1024) };
like($warnings, qr/^failed to add vm_100_disk_1 to CG pve_cg_vm_100; this disk will be/m,
    'ONTAP not reached: no ONTAP release hint');

# the schedule step's wait for the lock is capped too: the membership PATCH
# takes 30 s, then the lock is not had; the allocation is done, with the
# schedule left, before T0 + 95
{
    my $took;
    ($r, $err, $took) =
        alloc_slow([0, 1000], sub { vm100(); $COST{add_volume_to_consistency_group} = 30 });
    is($r, 'vm-100-disk-1', 'schedule step\'s lock not had: allocation done') or diag($err);
    ok(capped(1), "... waited for $LOCK_TIMEOUTS[1][0] s, no longer than a write allows");
    ok($took <= 95, "... done in $took s");
    like($warnings, qr/^\Qcould not check the snapshot schedule of new volume 'vm_100_disk_1';\E
        .*got\ lock\ request\ timeout/xm, '... with a warning');
}

# the schedule step after the disk is in place cannot fail the allocation
vm100();
$ontap->fail('get_volume_snapshot_policy',
    "cannot reach ONTAP API at https://10.0.0.2 on GET /api/storage/volumes: timeout\n");
$r = eval { $P->alloc_image('st1', $cgscfg, 100, 'raw', undef, 1024 * 1024) };
is($r, 'vm-100-disk-1', 'schedule lookup failing: allocation done') or diag($@);
ok($ontap->vol('vm_100_disk_1') && member('vm_100_disk_1'), '... the disk kept, in the CG');
like($warnings, qr/^\Qcould not check the snapshot schedule of new volume 'vm_100_disk_1';\E
    \Q running 'pvesm set st1 --snapshot_policy hourly' again reconciles it: cannot reach\E/xm,
    '... with a warning');

# a linked clone: the same
sub clone_slow {
    my ($wait, $setup) = @_;

    ($setup // \&vm100)->();
    $ontap->add_volume('base_900_disk_0',
        ns => { uuid => 'ns-base', name => '/vol/base_900_disk_0/vm_900_disk_0' });
    $ontap->put_snapshot('base_900_disk_0', 'pve_base');
    $NOW = $T0;
    $LOCK_WAIT = $wait;
    @LOCK_TIMEOUTS = ();
    my $r = eval { $P->clone_image($cgscfg, 'st1', 'base-900-disk-0', 100) };
    my $err = $@;
    $NOW = undef;

    return ($r, $err);
}

($r, $err) = clone_slow();
is($r, 'base-900-disk-0/vm-100-disk-1', 'slow linked clone: done') or diag($err);
ok(member('vm_100_disk_1'), '... the clone in the VM\'s CG');
($r, $err) = clone_slow(58);
like($err, qr/^clone of 'base-900-disk-0' failed: got lock request timeout/,
    'per-VM lock held 58 s: linked clone fails');
ok(capped(0), "... waited for $LOCK_TIMEOUTS[0][0] s, no longer than a write allows");
ok(!$ontap->vol('vm_100_disk_1'), '... rolled back');
($r, $err) = clone_slow('all');
like($err, qr/^\Qclone of 'base-900-disk-0' failed: ONTAP time budget exhausted,\E
    \Q add_volume_to_consistency_group not sent\E/x,
    'per-VM lock had too late: linked clone fails');
ok(!$ontap->vol('vm_100_disk_1'), '... rolled back');
# the usual linked clone, of a template into a new VM, creates its CG
($r, $err) = clone_slow(undef, \&newvm);
is($r, 'base-900-disk-0/vm-100-disk-1', 'slow linked clone, new VM: done') or diag($err);
ok(member('vm_100_disk_1'), '... in a new CG');
($r, $err) = clone_slow('all', \&newvm);
like($err, qr/^\Qclone of 'base-900-disk-0' failed: ONTAP time budget exhausted,\E
    \Q create_consistency_group not sent\E/x,
    'new VM, per-VM lock had too late to create the CG: linked clone fails');
ok(!$ontap->vol('vm_100_disk_1'), '... rolled back');
ok(!$ontap->cg('pve_cg_vm_100'), '... no CG');

# -- the lookups of what was just created: no pause past the budget -------------------

# svm_scoped: the volume POST answers 202 with a job the account cannot read
# (11 s), and the volume never shows up; the lookups pause 1, 2, 3, 4, 5, 5, ...
# s. The last one the budget allows is sent with 2 s left: no 5 s pause after
# it, which would start the rollback, and its 20 s of its own, 3 s after the
# budget ended
{
    $ontap = FakeOntap->new(svm_scoped => 1);
    %COST = ();
    $LOCK_WAIT = undef;
    $warnings = '';
    my $t0 = $NOW = 1_800_000_000;
    my ($teardown_at, $looks);
    no warnings 'redefine';
    local *FakeOntap::create_volume = sub {
        $_[0]->_call('create_volume', $_[1]);
        $NOW += 11;
        return {};
    };
    my $teardown = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_teardown_volume;
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_teardown_volume = sub {
        $teardown_at //= $NOW;
        $looks //= scalar($ontap->calls_of('get_volume_identity'));
        return $teardown->(@_);
    };
    use warnings 'redefine';
    eval { $P->alloc_image('st1', $scfg, 100, 'raw', undef, 1024 * 1024) };
    $err = $@;
    $NOW = undef;
    like($err, qr/^\Qcannot confirm volume 'vm_100_disk_1' after creating it: ONTAP time budget\E
        \Q exhausted: volume 'vm_100_disk_1' is not visible on ONTAP yet, and no time is left\E
        \Q to look again; check on ONTAP whether it exists. If its comment on ONTAP is\E
        \Q 'pve-storage-ontap-nvmetcp create \E[0-9a-f]{16}\Q' and it holds no namespace, it is\E
        \Q the create's, with no data and nothing in PVE naming it: remove it with 'pvesm free\E
        \Q st1:vm-100-disk-1'\E\n\z/x, 'volume never visible: the lookups stop with the budget');
    is($looks, 8, '... after 8 of them');
    ok(defined($teardown_at) && $teardown_at - $t0 <= 38,
        '... and roll back before the budget ends, so both end before the 60 s alarm ('
            . (defined($teardown_at) ? $teardown_at - $t0 : 'none') . ' s)');
}

# _poll_for: no pause that leaves no time for the next look
{
    local $NOW = 1_800_000_000;
    local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END = $NOW + 5;
    my $looks = 0;
    my $res = PVE::Storage::Custom::OntapNvmeTcpPlugin::_poll_for(5, 2, sub { $looks++; 0 });
    is($res, undef, 'polling for what never shows up, 5 s left: not found');
    is_deeply([$looks, $NOW - 1_800_000_000], [3, 4], '... after 3 looks in 4 s, not 5 in 8 s');
}

# a rollback whose volume delete fails with less than a write's time left:
# what the client says the delete left the volume in is still read (it sends
# nothing), and the volume said to be offline
{
    $ontap = FakeOntap->new();
    $ontap->add_volume('vm_100_disk_0');
    %COST = ();
    $warnings = '';
    local $NOW = 1_800_000_000;
    no warnings 'redefine';
    local *FakeOntap::delete_volume = sub {
        my ($self, $uuid) = @_;
        $self->_call('delete_volume', $uuid);
        $NOW += 7;
        $self->{delete_left} = 'offline';
        die "ONTAP API error (500) on DELETE /api/storage/volumes/$uuid: busy\n";
    };
    use warnings 'redefine';
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_teardown_volume(
        $ontap, 'vm_100_disk_0', undef, $NOW + 10,
    );
    like($warnings, qr/^\Qrollback of volume 'vm_100_disk_0' incomplete - it still exists on\E
        \Q ONTAP (its namespace is deleted), offline (the hourly check for stranded objects\E
        \Q skips it)\E/mx, 'rollback, delete refused with 3 s left: the volume said offline');
    unlike($warnings, qr/delete_left_state/, '... its state not taken for a REST call');
}

done_testing();
