#!/usr/bin/perl

# A new disk whose consistency-group step fails is rolled back, and leaves
# the CG it may have joined before its volume is deleted: a CG naming a
# deleted volume is never seen as empty, and keeps every rollback of the
# VM's other disks to an earlier CG snapshot from being allowed. A CG the
# step created for the disk alone is deleted instead; a delete ONTAP did
# not answer may have taken effect, and no membership change is tried
# after it. What ONTAP does not show as done cannot be undone: said, with
# the CG to check. Runs against an in-memory ONTAP (t/lib/FakeOntap.pm);
# nothing touches ONTAP or /etc/pve.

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
my $storeid = 'ontaptest';
my $scfg = {
    type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve',
    storage_prefix => 'p1_',
};
my $CG = 'p1_pve_cg_vm_100';
my $unreachable = "cannot reach ONTAP API at https://10.0.0.2 on GET"
    . " /api/application/consistency-groups: read timeout\n";

# get_consistency_group answers its first $cg_ok calls, then dies once
my ($ontap, $cg_ok, $cg_calls, @locks, @undo_left);
{
    no warnings 'redefine';
    my $orig = \&FakeOntap::get_consistency_group;
    *FakeOntap::get_consistency_group = sub {
        if (defined($cg_ok) && ++$cg_calls > $cg_ok) {
            $cg_ok = undef;
            die $unreachable;
        }
        my $end = $PVE::Storage::OntapNvmeTcp::Api::LOCK_END;
        push @undo_left, $end - time() if defined($end);
        return $orig->(@_);
    };
}

# the per-VM lock is had at once (its wait for it is recorded): _cg_lock's
# own code runs, with the budget it sets
no warnings 'redefine';
local *PVE::Cluster::cfs_lock_domain = sub {
    push @locks, $_[1];
    return NoPmxcfs::run_locked(@_);
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::find_free_diskname = sub { 'vm-100-disk-1' };
use warnings 'redefine';

my $warnings = '';
$SIG{__WARN__} = sub { $warnings .= $_[0] };

# VM 100 with disk 0 in its CG and a CG snapshot A of it; with $no_cg, a VM
# without disks or CG. Its next get_consistency_group lookups answer $ok
# times, then the one after fails.
sub setup {
    my (%opt) = @_;

    # the disk has its namespace, which a rollback looks for once restored
    $ontap = FakeOntap->new(namespaces => 1);
    if (!$opt{no_cg}) {
        $ontap->add_volume('p1_vm_100_disk_0');
        $ontap->add_cg($CG, 'p1_vm_100_disk_0');
        $ontap->put_cg_snapshot($CG, 'pve_snap_A');
    }
    ($cg_ok, $cg_calls, @locks, @undo_left) = ($opt{ok}, 0);
    $warnings = '';
}

sub alloc {
    my $r = eval { $P->alloc_image($storeid, $scfg, 100, 'raw', undef, 1024 * 1024) };
    return ($r, $@);
}

sub members {
    my $c = $ontap->cg($CG) // return undef;
    return join(',', @{ $c->{members} });
}

sub rollback_disk0 {
    return eval {
        $P->volume_rollback_is_possible($scfg, $storeid, 'vm-100-disk-0', 'A', []);
        $P->volume_snapshot_rollback($scfg, $storeid, 'vm-100-disk-0', 'A');
        1;
    };
}

# -- the volume joined, then the lookup that follows failed ------------------

setup(ok => 1);
my ($r, $err) = alloc();
is($err, "failed to provision namespace p1_vm_100_disk_1: $unreachable",
    'disk joined the CG, the lookup after failed: allocation fails');
ok(!$ontap->vol('p1_vm_100_disk_1'), '... the volume rolled back');
is(members(), 'p1_vm_100_disk_0', '... after leaving the CG');
is(scalar($ontap->calls_of('remove_volume_from_consistency_group')), 1, '... taken out of it');
ok(!$ontap->calls_of('delete_consistency_group'), '... the VM\'s CG kept');
is($warnings, '', '... nothing to warn about');
is_deeply([@locks[1 .. $#locks]], [3], '... the lock waited for briefly');
ok(@undo_left && $undo_left[-1] <= 8, "... and the undo within 8 s ($undo_left[-1])");

ok(rollback_disk0(), 'disk 0 can still be rolled back to the CG snapshot before') or diag($@);
like($warnings, qr/restoring the disk from its own copy of the snapshot/,
    '... disk by disk, as the CG\'s snapshot is partial');
is($ontap->vol('p1_vm_100_disk_0')->{restored_to}, 'pve_snap_A', '... restored');

# failing late, after the per-VM lock's work (the map took 60 s): the undo's
# seconds come out of the rollback's 20, the teardown gets no fresh budget
setup(ok => 1);
{
    local $NOW = 1_800_000_000;
    my $teardown_end;
    no warnings 'redefine';
    my $map = \&FakeOntap::map_namespace_to_subsystem;
    local *FakeOntap::map_namespace_to_subsystem = sub { $NOW += 60; return $map->(@_) };
    my $remove = \&FakeOntap::remove_volume_from_consistency_group;
    local *FakeOntap::remove_volume_from_consistency_group = sub {
        $NOW += 5;
        return $remove->(@_);
    };
    my $delete = \&FakeOntap::delete_volume;
    local *FakeOntap::delete_volume = sub {
        $teardown_end //= $PVE::Storage::OntapNvmeTcp::Api::LOCK_END;
        return $delete->(@_);
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
    is($teardown_end - 1_800_000_000, 80,
        'late failure: the undo and the teardown share the rollback\'s 20 s');
    is(members(), 'p1_vm_100_disk_0', '... the volume out of the CG');
    ok(!$ontap->vol('p1_vm_100_disk_1'), '... and rolled back');
}

# a linked clone: the same
setup(ok => 1);
$ontap->add_volume('p1_base_900_disk_0',
    ns => { uuid => 'ns-base', name => '/vol/p1_base_900_disk_0/p1_vm_900_disk_0' });
$ontap->put_snapshot('p1_base_900_disk_0', 'pve_base');
eval { $P->clone_image($scfg, $storeid, 'base-900-disk-0', 100) };
is($@, "clone of 'base-900-disk-0' failed: $unreachable",
    'linked clone joined the CG, the lookup after failed: clone fails');
ok(!$ontap->vol('p1_vm_100_disk_1'), '... the clone rolled back');
is(members(), 'p1_vm_100_disk_0', '... after leaving the CG');
is($warnings, '', '... nothing to warn about');

# -- the CG was created for the disk, then the read-back failed --------------

setup(no_cg => 1, ok => 1);
($r, $err) = alloc();
is($err, "failed to provision namespace p1_vm_100_disk_1: $unreachable",
    'CG created with the disk, its read-back failed: allocation fails');
ok(!$ontap->vol('p1_vm_100_disk_1'), '... the volume rolled back');
ok(!$ontap->cg($CG), '... after the CG made for it was deleted');
ok(!$ontap->calls_of('remove_volume_from_consistency_group'), '... no membership change');
is($warnings, '', '... nothing to warn about');

# ONTAP refusing to delete it: the volume leaves it instead
setup(no_cg => 1, ok => 1);
{
    no warnings 'redefine';
    local *FakeOntap::delete_consistency_group = sub {
        $_[0]->_call('delete_consistency_group', $_[1]);
        die "ONTAP API error (409) on DELETE /api/application/consistency-groups/x: busy\n";
    };
    ($r, $err) = alloc();
}
ok(!$ontap->vol('p1_vm_100_disk_1'), 'CG delete refused: the volume rolled back');
is(members(), '', '... after leaving the CG');
like($warnings, qr/^could not delete CG \Q$CG\E, created for 'p1_vm_100_disk_1': ONTAP API error/m,
    '... the refusal warned about');
unlike($warnings, qr/may keep listing/, '... nothing left to check');

# no answer to the delete: it may have taken effect, the CG may be gone, and
# no membership change is tried on it
setup(no_cg => 1, ok => 1);
my $lost = "cannot reach ONTAP API at https://10.0.0.2 on DELETE"
    . " /api/application/consistency-groups/x: read timeout";
{
    no warnings 'redefine';
    local *FakeOntap::delete_consistency_group = sub {
        $_[0]->_call('delete_consistency_group', $_[1]);
        die "$lost\n";
    };
    ($r, $err) = alloc();
}
ok(!$ontap->vol('p1_vm_100_disk_1'), 'CG delete unanswered: the volume rolled back');
ok(!$ontap->calls_of('remove_volume_from_consistency_group'), '... no membership change tried');
is($warnings, "CG $CG may keep listing volume 'p1_vm_100_disk_1', which this rollback deletes:"
    . " $lost - check the group's members on ONTAP and remove the volume from it there\n",
    '... with the CG to check, and why');

# -- what cannot be undone, or needs no undo --------------------------------

# the membership request accepted, ONTAP not showing its effect yet
setup(ok => 1);
{
    no warnings 'redefine';
    local *FakeOntap::add_volume_to_consistency_group = sub {
        $_[0]->_call('add_volume_to_consistency_group', $_[1], $_[2]);
        return {};
    };
    ($r, $err) = alloc();
}
ok(!$ontap->vol('p1_vm_100_disk_1'), 'membership not shown yet: the volume rolled back');
like($warnings, qr/^\QCG $CG may keep listing volume 'p1_vm_100_disk_1', which this rollback\E
    \Q deletes (ONTAP was asked to put it there and does not show it as a member: the job of\E
    \Q that request may still be running) - check the group's members on ONTAP and remove the\E
    \Q volume from it there\E$/mx, '... with the CG to check');

# ONTAP refusing to take the volume out
setup(ok => 1);
$ontap->fail('remove_volume_from_consistency_group',
    "ONTAP API error (400) on PATCH /api/application/consistency-groups/x: not supported\n");
($r, $err) = alloc();
ok(!$ontap->vol('p1_vm_100_disk_1'), 'removal refused: the volume rolled back');
like($warnings, qr/^failed to remove p1_vm_100_disk_1 from CG \(ONTAP 9\.12\.1\+ required/m,
    '... ONTAP\'s refusal warned about');
like($warnings, qr/^\QCG $CG may keep listing volume 'p1_vm_100_disk_1', which this rollback\E
    \Q deletes - check\E/mx, '... with the CG to check');

# the lock not had: said, and the volume still rolled back
setup(ok => 1);
{
    no warnings 'redefine';
    my $n = 0;
    local *PVE::Cluster::cfs_lock_domain = sub {
        push @locks, $_[1];
        if (++$n > 1) {
            $@ = "got lock request timeout\n";
            return undef;
        }
        return NoPmxcfs::run_locked(@_);
    };
    ($r, $err) = alloc();
}
ok(!$ontap->vol('p1_vm_100_disk_1'), 'lock not had for the undo: the volume rolled back');
like($warnings, qr/^\QCG $CG may keep listing volume 'p1_vm_100_disk_1', which this rollback\E
    \Q deletes: got lock request timeout - check\E/mx, '... with the CG to check');

# ONTAP refused the membership change: nothing to undo
setup(ok => 1);
$ontap->fail('add_volume_to_consistency_group',
    "ONTAP API error (400) on PATCH /api/application/consistency-groups/x: not supported\n");
($r, $err) = alloc();
is($err, "failed to provision namespace p1_vm_100_disk_1: $unreachable",
    'membership refused, the lookup after failed: allocation fails');
ok(!$ontap->vol('p1_vm_100_disk_1'), '... the volume rolled back');
is(scalar(@locks), 1, '... without the lock taken again');
unlike($warnings, qr/may keep listing/, '... nor anything to check');

# the CG step failed before any membership request: nothing to undo
setup(ok => 0);
($r, $err) = alloc();
is($err, "failed to provision namespace p1_vm_100_disk_1: $unreachable",
    'CG lookup failed: allocation fails');
ok(!$ontap->vol('p1_vm_100_disk_1'), '... the volume rolled back');
is(scalar(@locks), 1, '... without the lock taken again');
is($warnings, '', '... nothing to warn about');

done_testing();
