#!/usr/bin/perl

# volume_rollback_is_possible / volume_snapshot_rollback against an in-memory
# ONTAP (t/lib/FakeOntap.pm): an ONTAP restore deletes every snapshot newer
# than the restored one, so a rollback past newer PVE snapshots (or pve_base,
# or snapshots of unknown age or of the target's second) is refused, while
# newer snapshots PVE did not take only draw a warning; a VM's CG is
# restored once, for its first disk.
# Needs PVE::Storage; nothing touches ONTAP or /etc/pve.

use strict;
use warnings;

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

my $class = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $storeid = 'ontaptest';
my $scfg = {
    type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', storage_prefix => 'p1_',
};

my $ontap;
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock = sub { return $_[2]->() };
use warnings 'redefine';

my @warnings;
$SIG{__WARN__} = sub { push @warnings, $_[0] };

# VM 100: two disks in its CG, PVE snapshots A, B, C taken on the CG
sub setup {
    # every disk has its namespace, which a rollback looks for once restored
    $ontap = FakeOntap->new(namespaces => 1);
    $ontap->add_volume("p1_vm_100_disk_$_") for 0, 1;
    $ontap->add_cg('p1_pve_cg_vm_100', 'p1_vm_100_disk_0', 'p1_vm_100_disk_1');
    $ontap->put_cg_snapshot('p1_pve_cg_vm_100', "pve_snap_$_") for qw(A B C);
    @warnings = ();
    @NoPmxcfs::TASK_WARNINGS = ();
}

sub possible {
    my ($disk, $snap, $blockers, $sid) = @_;
    return eval {
        $class->volume_rollback_is_possible($scfg, $sid // $storeid, "vm-100-disk-$disk",
            $snap, $blockers);
    };
}

sub rollback {
    my ($disk, $snap, $sid) = @_;
    return eval {
        $class->volume_snapshot_rollback($scfg, $sid // $storeid, "vm-100-disk-$disk", $snap);
        1;
    };
}

# PVE's order: every disk checked, then each disk checked and rolled back
sub pve_rollback {
    my ($snap, @disks) = @_;
    for my $d (@disks) {
        possible($d, $snap) or return undef;
    }
    for my $d (@disks) {
        possible($d, $snap) or return undef;
        rollback($d, $snap) or return undef;
    }
    return 1;
}

setup();
my $blockers = [];
ok(!possible(0, 'A', $blockers), 'rollback past newer PVE snapshots refused');
is(
    $@,
    "can't rollback, 'A' is not most recent snapshot on 'ontaptest:vm-100-disk-0' - an ONTAP"
        . " restore would delete the newer snapshot(s) B, C (delete them first)\n",
    'one line naming the newer snapshots',
);
is_deeply($blockers, [qw(B C)], 'blockers reported to the caller');
ok(!possible(1, 'B'), 'refused on the other disk too');
ok(!rollback(0, 'A'), 'a direct rollback call is refused as well');
like($@, qr/^can't rollback, 'A' is not most recent snapshot/, '... with the same message');
is(scalar($ontap->calls_of('restore_cg_snapshot')), 0, 'nothing restored');
is_deeply($ontap->cg_snap_names('p1_pve_cg_vm_100'), [map { "pve_snap_$_" } qw(A B C)],
    'all snapshots kept');

ok(!possible(0, 'X'), 'unknown snapshot refused');
is($@, "can't rollback, snapshot 'X' does not exist on 'ontaptest:vm-100-disk-0'\n",
    '... saying so');

setup();
ok(pve_rollback('C', 0, 1), 'rollback to the newest snapshot of a 2-disk CG');
is(scalar($ontap->calls_of('restore_cg_snapshot')), 1, 'the CG is restored once');
is($ontap->vol('p1_vm_100_disk_1')->{restored_to}, 'pve_snap_C', 'second disk restored with it');
is_deeply(\@warnings, [], 'no warning');

# a new snapshot ends the rollback: the next one checks again
ok(eval { $class->volume_snapshot($scfg, $storeid, 'vm-100-disk-0', 'D'); 1 }, 'snapshot D')
    or diag($@);
ok(!possible(1, 'C'), 'rollback to C now refused on the second disk');
like($@, qr/would delete the newer snapshot\(s\) D /, '... because of D');

# the second disk's checks after the CG restore see what ONTAP left behind
# (newer snapshots still listed)
setup();
my $orig = \&FakeOntap::restore_cg_snapshot;
{
    no warnings 'redefine';
    local *FakeOntap::restore_cg_snapshot = sub {
        my ($self, $uuid, $snap_uuid) = @_;
        $self->_call('restore_cg_snapshot', $uuid, $snap_uuid);
        return {}; # accepted, newer snapshots not deleted yet
    };
    $ontap->put_cg_snapshot('p1_pve_cg_vm_100', 'pve_snap_D');
    $ontap->{cgs}{ $ontap->cg('p1_pve_cg_vm_100')->{uuid} }{snaps} =
        [grep { $_->{name} ne 'pve_snap_D' } @{ $ontap->cg('p1_pve_cg_vm_100')->{snaps} }];
    # D only lingers on the second disk's volume
    $ontap->vol('p1_vm_100_disk_0')->{snaps} =
        [grep { $_->{name} ne 'pve_snap_D' } @{ $ontap->vol('p1_vm_100_disk_0')->{snaps} }];
    ok(possible(0, 'C'), 'first disk: C is the newest');
    ok(rollback(0, 'C'), 'first disk: CG restored');
    ok(possible(1, 'C'), 'second disk: not checked again after the CG restore');
    ok(rollback(1, 'C'), 'second disk: nothing to do');
    is(scalar($ontap->calls_of('restore_cg_snapshot')), 1, 'still one CG restore');
}

# two storages with one prefix on one SVM (unsupported, but existing ones keep
# working) share the VM's CG: the restore for the disk on one reverted the
# disk on the other too
setup();
ok(possible(0, 'C') && possible(1, 'C', undef, 'ontapother'), 'both storages: C is the newest');
ok(rollback(0, 'C'), 'storage A: CG restored');
ok(possible(1, 'C', undef, 'ontapother'), 'storage B: disk 1 was restored with it')
    or diag($@);
ok(rollback(1, 'C', 'ontapother'), 'storage B: nothing to do') or diag($@);
is(scalar($ontap->calls_of('restore_cg_snapshot')), 1, 'one CG restore for both storages');

# newer snapshots PVE did not take: deleted by the restore, but no blockers
setup();
$ontap->put_cg_snapshot('p1_pve_cg_vm_100', 'hourly.2026-10-06_0905');
$ontap->put_snapshot('p1_vm_100_disk_1', 'admin_copy');
ok(pve_rollback('C', 0, 1), 'scheduled and manual snapshots do not block');
is(scalar(@warnings), 2, 'one warning per distinct set');
is(
    $warnings[0],
    "rollback of VM 100 to 'C' also deletes 1 newer ONTAP snapshot(s) that PVE did not take:"
        . " hourly.2026-10-06_0905 (an ONTAP restore deletes every snapshot newer than the one"
        . " it restores)\n",
    'warning names the CG schedule snapshot',
);
like($warnings[1], qr/that PVE did not take: hourly\.2026-10-06_0905, admin_copy /,
    'second disk names its own one too, oldest first');
is_deeply(\@NoPmxcfs::TASK_WARNINGS, \@warnings,
    'both given to the task, which then ends with WARNINGS instead of OK');
is_deeply($ontap->cg_snap_names('p1_pve_cg_vm_100'), [map { "pve_snap_$_" } qw(A B C)],
    'the restore deleted the scheduled snapshot');

# snapshots of unknown age block, a target of unknown age cannot be checked
setup();
$ontap->put_snapshot('p1_vm_100_disk_0', 'pve_snap_Z', create_time => 'not a time');
$blockers = [];
ok(!possible(0, 'C', $blockers), 'a PVE snapshot of unknown age blocks');
is_deeply($blockers, ['Z'], '... and is named');
$ontap->vol('p1_vm_100_disk_1')->{snaps}[2]{create_time} = undef;
$ontap->cg('p1_pve_cg_vm_100')->{snaps}[2]{create_time} = undef;
ok(!possible(1, 'C'), 'target of unknown age');
like($@, qr/^can't rollback, ONTAP reports no usable creation time for snapshot 'C'/,
    '... refused');

# ONTAP's create_time has a resolution of one second: a snapshot of the
# target's second may be newer, and a restore deletes it. PVE's block, on a
# CG member and on a disk outside the CG; others are warned about, and go
setup();
my $tC = $ontap->cg('p1_pve_cg_vm_100')->{snaps}[2]{create_time};
$ontap->put_cg_snapshot('p1_pve_cg_vm_100', 'pve_snap_Z', create_time => $tC);
$blockers = [];
ok(!possible(0, 'C', $blockers), 'a PVE snapshot of the same second blocks');
like($@, qr/ would delete the newer snapshot\(s\) Z \(delete them first\)\n\z/,
    '... naming it');
is_deeply($blockers, ['Z'], '... reported to the caller');
ok(!rollback(1, 'C'), '... on the other disk too');
is(scalar($ontap->calls_of('restore_cg_snapshot')), 0, '... nothing restored');

setup();
$ontap->add_volume('p1_vm_100_disk_2');
$ontap->put_snapshot('p1_vm_100_disk_2', "pve_snap_$_") for qw(A B);
$ontap->put_snapshot('p1_vm_100_disk_2', 'pve_snap_Z',
    create_time => $ontap->vol('p1_vm_100_disk_2')->{snaps}[1]{create_time});
$blockers = [];
ok(!possible(2, 'B', $blockers), 'non-member: a PVE snapshot of the same second blocks');
is_deeply($blockers, ['Z'], '... named');

setup();
$tC = $ontap->cg('p1_pve_cg_vm_100')->{snaps}[2]{create_time};
$ontap->put_snapshot('p1_vm_100_disk_0', 'admin_same', create_time => $tC);
ok(pve_rollback('C', 0, 1), 'a foreign snapshot of the same second does not block')
    or diag($@);
like($warnings[0] // '', qr/that PVE did not take: admin_same \(/, '... but is warned about');
is_deeply([map { $_->{name} } @{ $ontap->vol('p1_vm_100_disk_0')->{snaps} }],
    [map { "pve_snap_$_" } qw(A B C)], '... and deleted by the restore');

# a snapshot PVE did not take never blocks, not even one of unknown age (a
# restore may delete it: warned about); older snapshots are kept by the
# restore and are neither
setup();
$ontap->put_snapshot('p1_vm_100_disk_0', 'admin_old', create_time => '2020-01-01T00:00:00+00:00');
$ontap->put_snapshot('p1_vm_100_disk_0', 'admin_undated', create_time => undef);
$blockers = ['from_caller'];
ok(possible(0, 'C', $blockers), 'foreign snapshots, one of unknown age: no block')
    or diag($@);
is_deeply($blockers, ['from_caller'], "... the caller's list left as it was");
is(scalar(@warnings), 1, '... one warning');
like($warnings[0] // '', qr/that PVE did not take: admin_undated \(/,
    '... naming the undated one only');
ok(!possible(0, 'B', $blockers), 'with them, rollback past C still refused');
is_deeply($blockers, ['from_caller', 'C'], '... C added to the caller\'s list');

# the volume's own time wins over the CG's
setup();
$ontap->cg('p1_pve_cg_vm_100')->{snaps}[2]{create_time} = undef;
ok(possible(0, 'C'), "the volume's copy gives the time");

# pve_base on a volume counts as a PVE snapshot
setup();
$ontap->put_snapshot('p1_vm_100_disk_0', 'pve_base');
$blockers = [];
ok(!possible(0, 'C', $blockers), 'a newer pve_base blocks');
is_deeply($blockers, ['pve_base'], '... by its name');

# a disk outside the CG: its own snapshots, restored per volume
setup();
$ontap->add_volume('p1_vm_100_disk_2');
$ontap->put_snapshot('p1_vm_100_disk_2', "pve_snap_$_") for qw(A B);
ok(!possible(2, 'A'), 'non-member: older snapshot refused');
ok(pve_rollback('B', 2), 'non-member: newest snapshot restored');
is(scalar($ontap->calls_of('restore_snapshot')), 1, 'per-volume restore');
is(scalar($ontap->calls_of('restore_cg_snapshot')), 0, 'no CG restore');

# a CG restore the client could not confirm (an SVM-scoped account that may
# not read its job): the rollback fails, and the next disk is not taken for
# restored with it
setup();
my $unconfirmed = "ONTAP job j-1 (PATCH /api/application/consistency-groups/x) outlived"
    . " return_timeout and this SVM-scoped account may not read it (HTTP 403): ONTAP may"
    . " still be running it\n";
$ontap->fail('restore_cg_snapshot', $unconfirmed);
ok(!pve_rollback('C', 0, 1), 'unconfirmed CG restore: the rollback fails');
is($@, $unconfirmed, "... with the client's reason");
ok(rollback(1, 'C'), 'a retry restores the CG');
is(scalar($ontap->calls_of('restore_cg_snapshot')), 2, '... once more');

# The lookup of the disks' copies, before PVE stops the VM, may fail: it is
# made again under the lock. An abort of the task (the GUI's Stop, Ctrl-C)
# must keep PVE from going on with the rollback
setup();
{
    my $err;
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_member_copies = sub { die $err };
    use warnings 'redefine';
    $err = "received interrupt\n";
    ok(!possible(0, 'C'), 'the check before a rollback cut short by an abort: refused');
    is($@, "received interrupt\n", '... with the abort');
    $err = "cannot reach ONTAP API at https://10.0.0.2 on GET x: read timeout\n";
    ok(possible(0, 'C'), 'the copies not looked up for another reason: allowed, as before')
        or diag($@);
}

# -- a restore ONTAP has not finished when the lock's time is up -----------

# ... is no failure: its job is followed after the lock, and the disks it
# restores count as restored once it is over
setup();
$ontap->{slow_restore} = 1;
ok(pve_rollback('C', 0, 1), 'CG restore still running at the end of the lock: the rollback'
    . ' succeeds') or diag($@);
is(scalar($ontap->calls_of('restore_cg_snapshot')), 1, '... one restore asked for');
is_deeply([map { (split(/ /, $_))[2] } $ontap->calls_of('follow_job')], [600],
    '... its job followed once, for ten minutes at most');
is_deeply([map { $ontap->vol("p1_vm_100_disk_$_")->{restored_to} } 0, 1],
    ['pve_snap_C', 'pve_snap_C'], '... both disks restored');
is(scalar(@warnings), 1, '... one line about it');
like($warnings[0], qr/^\Qrollback of 'ontaptest:vm-100-disk-0' to 'C': ONTAP has not finished the\E
    \Q restore yet (job job-\E[0-9]+\Q); waiting for it, for 600 s at most\E\n\z/x,
    '... saying what is waited for');
is_deeply(\@NoPmxcfs::TASK_WARNINGS, [], '... which does not make the task end with warnings');

# the job fails: so does the rollback, and nothing counts as restored
setup();
$ontap->{slow_restore} = 1;
$ontap->fail('follow_job', "ONTAP job j-2 (PATCH /api/application/consistency-groups/x) failed:"
    . " snapshot is busy (code 917)\n");
ok(!pve_rollback('C', 0, 1), 'the job of the CG restore fails: the rollback fails');
like($@, qr/^ONTAP job j-2 .* failed: snapshot is busy/, '... with its failure');
$ontap->{slow_restore} = 0;
ok(rollback(1, 'C'), '... and the next disk is not taken for restored');
is(scalar($ontap->calls_of('restore_cg_snapshot')), 2, '... the CG is restored for it');

# a disk outside the CG, restored on its own
setup();
$ontap->add_volume('p1_vm_100_disk_2');
$ontap->put_snapshot('p1_vm_100_disk_2', 'pve_snap_A');
$ontap->{slow_restore} = 1;
ok(pve_rollback('A', 2), 'restore of one disk still running at the end of the lock: the'
    . ' rollback succeeds') or diag($@);
is(scalar($ontap->calls_of('follow_job')), 1, '... its job followed');
is($ontap->vol('p1_vm_100_disk_2')->{restored_to}, 'pve_snap_A', '... the disk restored');

# -- the namespace of a restored disk --------------------------------------

# ONTAP has it offline while it restores: the rollback returns once it is
# online again
{
    my $pauses = 0;
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { $pauses += $_[0] };
    use warnings 'redefine';

    setup();
    $ontap->{restore_offline} = 3;
    ok(pve_rollback('C', 0, 1), 'namespaces offline after the restore: the rollback succeeds')
        or diag($@);
    is(scalar($ontap->calls_of('get_namespace_by_name')), 8,
        '... each disk\'s namespace looked up until it is online');
    is($pauses, 12, '... every 2 s');
    is_deeply(\@warnings, [], '... without a word');

    # no restore asked for (the second disk of a CG restore): looked at all the same
    setup();
    ok(pve_rollback('C', 0, 1), 'a rollback') or diag($@);
    is_deeply([$ontap->calls_of('get_namespace_by_name')],
        [map { "get_namespace_by_name /vol/p1_vm_100_disk_$_/p1_vm_100_disk_$_" } 0, 1],
        '... looks at the namespace of each disk once');

    # a rollback that is refused looks at nothing
    setup();
    ok(!rollback(0, 'A'), 'a refused rollback');
    is(scalar($ontap->calls_of('get_namespace_by_name')), 0, '... waits for no namespace');
}

done_testing();
