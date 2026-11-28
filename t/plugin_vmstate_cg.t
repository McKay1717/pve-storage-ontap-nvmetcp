#!/usr/bin/perl

# RAM-state volumes (vm-N-state-*) and cloud-init drives (vm-N-cloudinit),
# which PVE never snapshots, stay out of the VM's consistency group and its
# snapshot schedule; one an earlier release put in the CG and a snapshot does
# not cover no longer blocks the rollback: it stays in the CG, and each disk
# is restored from its own copy of the snapshot. So is a snapshot ONTAP
# marks partial although it covers every member (one joined and left since).
# What a CG restore cannot do and no disk-by-disk restore can finish is
# refused by volume_rollback_is_possible, before PVE stops the VM. Runs
# against an in-memory ONTAP (t/lib/FakeOntap.pm). Needs PVE::Storage;
# nothing touches ONTAP, the NVMe fabric or /etc/pve.

use strict;
use warnings;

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

my $class = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $storeid = 'ontaptest';
my $scfg = {
    type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve',
    storage_prefix => 'p1_', snapshot_policy => 'hourly',
};

# no device of any namespace on this node (see _refuse_local_use)
$PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = File::Temp::tempdir(CLEANUP => 1);

my $ontap;
my $polls;
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock = sub { return $_[2]->() };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_connect_opts = sub { return {} };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_poll_for = sub {
    my ($tries, $delay, $check) = @_;
    for (1 .. $tries) {
        $polls++;
        my $res = eval { $check->() };
        return $res if $res;
    }
    return undef;
};
use warnings 'redefine';

my @warnings;
$SIG{__WARN__} = sub { push @warnings, $_[0] };

# -- allocation ---------------------------------------------------------

$ontap = FakeOntap->new();
is($class->alloc_image($storeid, $scfg, 100, 'raw', undef, 1024 * 1024), 'vm-100-disk-0',
    'disk allocated');
ok(_member('p1_vm_100_disk_0'), 'a disk joins the CG');
is($ontap->vol('p1_vm_100_disk_0')->{create_opts}{schedule_active}, 1,
    'a disk gets the snapshot reserve of the schedule');

is($class->alloc_image($storeid, $scfg, 100, 'raw', 'vm-100-state-snap1', 4 * 1024 * 1024),
    'vm-100-state-snap1', 'RAM state allocated');
my $state = $ontap->vol('p1_vm_100_state_snap1');
ok($state, 'RAM-state volume created');
ok(!_member('p1_vm_100_state_snap1'), 'RAM state stays out of the CG');
is($state->{policy}, 'none', 'RAM state has no schedule');
is($state->{create_opts}{schedule_active}, 0, '... and no snapshot reserve');
is_deeply([$ontap->calls_of('set_volume_snapshot_policy')], [], 'no policy reconcile needed');

$ontap = FakeOntap->new();
$class->alloc_image($storeid, $scfg, 100, 'raw', 'vm-100-state-snap1', 4 * 1024 * 1024);
ok(!$ontap->cg('p1_pve_cg_vm_100'), 'no CG created for RAM state alone');

$ontap = FakeOntap->new();
$class->alloc_image($storeid, $scfg, 100, 'raw', undef, 1024 * 1024);
is($class->alloc_image($storeid, $scfg, 100, 'raw', 'vm-100-cloudinit', 4 * 1024 * 1024),
    'vm-100-cloudinit', 'cloud-init drive allocated');
my $ci = $ontap->vol('p1_vm_100_cloudinit');
ok(!_member('p1_vm_100_cloudinit'), 'a cloud-init drive stays out of the CG');
is($ci->{policy}, 'none', '... has no schedule');
is($ci->{create_opts}{schedule_active}, 0, '... and no snapshot reserve');

# -- schedule reconcile ------------------------------------------------

$ontap = FakeOntap->new();
$ontap->add_volume('p1_vm_100_disk_0');
$ontap->add_volume('p1_vm_100_state_old', policy => 'hourly'); # fallback of old
$ontap->add_cg('p1_pve_cg_vm_100', 'p1_vm_100_disk_0');
PVE::Storage::Custom::OntapNvmeTcpPlugin::_reconcile_snapshot_policy($storeid, $scfg);
is($ontap->vol('p1_vm_100_state_old')->{policy}, 'none', 'reconcile clears a RAM-state schedule');
is($ontap->vol('p1_vm_100_disk_0')->{policy}, 'none', 'CG member keeps none');

# -- rollback with RAM-state members of earlier releases ----------------

# disk 0 and 1 in the CG; snapshot A; then the volumes @late join the CG, as
# a RAM-state volume did under earlier releases (its snapshot since deleted,
# an orphan). ONTAP takes A for partial from then on (FakeOntap's default;
# partial_on_add => 0 for an ONTAP that does not report it).
sub setup {
    my ($late, %opt) = @_;
    # every disk has its namespace, which a rollback looks for once restored
    $ontap = FakeOntap->new(namespaces => 1, %opt);
    $ontap->add_volume("p1_vm_100_disk_$_") for 0, 1;
    my $cg = $ontap->add_cg('p1_pve_cg_vm_100', 'p1_vm_100_disk_0', 'p1_vm_100_disk_1');
    $ontap->put_cg_snapshot('p1_pve_cg_vm_100', 'pve_snap_A');
    for my $vol (@{$late // []}) {
        $ontap->add_volume($vol);
        $ontap->add_volume_to_consistency_group($cg, $vol);
    }
    @{$ontap->{calls}} = ();
    @warnings = ();
    @NoPmxcfs::TASK_WARNINGS = ();
    $polls = 0;
}

sub rollback {
    my ($disk, $snap) = @_;
    return eval {
        $class->volume_rollback_is_possible($scfg, $storeid, "vm-100-disk-$disk", $snap);
        $class->volume_snapshot_rollback($scfg, $storeid, "vm-100-disk-$disk", $snap);
        1;
    };
}

# the snapshot each volume was restored to, by PVE name
sub restored {
    return [map { ($ontap->vol("p1_vm_100_$_")->{restored_to} // '-') =~ s/^pve_snap_//r } @_];
}

sub restores {
    return [$ontap->calls_of('restore_cg_snapshot'), $ontap->calls_of('restore_snapshot')];
}

sub free {
    my ($volname) = @_;
    return eval { $class->free_image($storeid, $scfg, $volname); 1 };
}

# the copy a CG snapshot left on a member, gone (deleted on ONTAP by hand)
sub drop_copy {
    my ($vol, $snap) = @_;
    my $v = $ontap->vol($vol);
    $v->{snaps} = [grep { $_->{name} ne $snap } @{$v->{snaps}}];
}

for my $partial (1, 0) {
    my $t = $partial ? 'partial reported' : 'partial not reported';
    setup(['p1_vm_100_state_B'], partial_on_add => $partial);
    ok(rollback(0, 'A'), "$t: rollback past an uncovered RAM-state member") or diag($@);
    ok(_member('p1_vm_100_state_B'), '... the member stays in the CG');
    is_deeply([$ontap->calls_of('remove_volume_from_consistency_group'),
        $ontap->calls_of('restore_cg_snapshot')], [], '... no CG change, no CG restore');
    is_deeply(restored(qw(disk_0 disk_1 state_B)), [qw(A - -)],
        '... the disk restored from its own copy of A');
    like($warnings[0], qr/^\Qrollback of 'ontaptest:vm-100-disk-0' to 'A': RAM-state member(s)\E
        \Q p1_vm_100_state_B, which the snapshot does not cover, stay in the CG; restoring the\E
        \Q disk from its own copy of the snapshot instead of restoring CG p1_pve_cg_vm_100\E$/x,
        '... saying why');
    is_deeply(\@NoPmxcfs::TASK_WARNINGS, [$warnings[0]],
        '... to the task, which then ends with WARNINGS instead of OK');
    ok(rollback(1, 'A'), '... second disk too');
    is_deeply(restored(qw(disk_0 disk_1 state_B)), [qw(A A -)], '... from its own copy');
    is_deeply($ontap->cg_snap_names('p1_pve_cg_vm_100'), ['pve_snap_A'],
        '... the CG snapshot kept');
}

# a covered RAM-state member stays (it was there at snapshot time)
setup(['p1_vm_100_state_B']);
$ontap->put_cg_snapshot('p1_pve_cg_vm_100', 'pve_snap_C');
ok(rollback(0, 'C'), 'rollback to a snapshot covering the RAM-state member');
ok(_member('p1_vm_100_state_B'), 'covered RAM-state member stays in the CG');
is(scalar($ontap->calls_of('remove_volume_from_consistency_group')), 0, 'nothing detached');
is(scalar($ontap->calls_of('restore_cg_snapshot')), 1, '... the CG restored');
ok(rollback(1, 'C'), 'second disk: done with the first');
is(scalar($ontap->calls_of('restore_cg_snapshot')), 1, 'one CG restore');

# a member that left the CG after the snapshot (a disk deleted or reassigned):
# ONTAP takes the CG's snapshots for invalid, the volume copies stay valid
setup();
$ontap->remove_volume_from_consistency_group(
    $ontap->cg('p1_pve_cg_vm_100')->{uuid}, 'p1_vm_100_disk_1');
@{$ontap->{calls}} = ();
ok(rollback(0, 'A'), 'rollback after a member left the CG') or diag($@);
is(scalar($ontap->calls_of('restore_cg_snapshot')), 0, '... no CG restore');
is_deeply(restored(qw(disk_0 disk_1)), [qw(A -)], '... the disk restored, not the one gone');
like($warnings[0], qr/: volume\(s\) p1_vm_100_disk_1 left the CG after the snapshot; restoring/,
    '... saying why');
is_deeply([$ontap->calls_of('add_volume_to_consistency_group'),
    $ontap->calls_of('remove_volume_from_consistency_group')], [], '... no CG change');
ok(!_member('p1_vm_100_disk_1'), '... the volume gone stays out of the CG');
is_deeply($ontap->cg_snap_names('p1_pve_cg_vm_100'), ['pve_snap_A'],
    '... the CG snapshot kept');

# a member removed that the snapshot never covered (an orphan RAM-state volume
# freed since): not seen in the snapshot, but ONTAP refuses the CG restore
setup(['p1_vm_100_state_B'], partial_on_add => 0);
$ontap->remove_volume_from_consistency_group(
    $ontap->cg('p1_pve_cg_vm_100')->{uuid}, 'p1_vm_100_state_B');
@{$ontap->{calls}} = ();
ok(rollback(0, 'A'), 'CG restore refused by ONTAP: the disk restored on its own') or diag($@);
is_deeply(restored(qw(disk_0 disk_1)), [qw(A -)], '... from its own copy of A');
like($warnings[0],
    qr/: ONTAP refused to restore the CG \(ONTAP API error \(400\) on PATCH .*\); restoring the/,
    '... saying why');
ok(rollback(1, 'A'), '... the second disk too');
is_deeply(restored(qw(disk_0 disk_1)), [qw(A A)], '... from its own copy');

# a CG restore that failed once accepted may have reverted members: no more
setup();
$ontap->fail('restore_cg_snapshot',
    "ONTAP job j-1 (PATCH /api/application/consistency-groups/x) failed: boom\n");
ok(!rollback(0, 'A'), 'CG restore job failed: rollback fails');
like($@, qr/^ONTAP job j-1 .* failed: boom$/, '... with the job error');
is(scalar($ontap->calls_of('restore_snapshot')), 0, '... no volume restore after it');

# partial although it covers every member: a member joined and left since
setup();
$ontap->cg('p1_pve_cg_vm_100')->{snaps}[0]{is_partial} = 1;
ok(rollback(0, 'A'), 'snapshot marked partial, every member covered: disk by disk')
    or diag($@);
is(scalar($ontap->calls_of('restore_cg_snapshot')), 0, '... no CG restore');
is_deeply(restored(qw(disk_0 disk_1)), [qw(A -)], '... the disk restored from its own copy');
like($warnings[0], qr/^\Qrollback of 'ontaptest:vm-100-disk-0' to 'A': ONTAP marks it partial\E
    \Q although it covers every current member (as after a member joined the CG and left it\E
    \Q again); restoring the disk from its own copy of the snapshot instead of restoring CG\E
    \Q p1_pve_cg_vm_100\E$/x, '... saying why');
ok(rollback(1, 'A'), '... second disk too') or diag($@);
is_deeply(restored(qw(disk_0 disk_1)), [qw(A A)], '... from its own copy');

# members not reported: what the snapshot lacks cannot be told
setup(['p1_vm_100_state_B'], hide_snapshot_volumes => 1);
ok(!rollback(0, 'A'), 'snapshot marked partial, members not reported: refused');
like($@, qr/^can't rollback, snapshot 'A' is marked partial on ONTAP/,
    '... by volume_rollback_is_possible, before PVE stops the VM');
is_deeply(restores(), [], '... nothing restored');
ok(!eval { $class->volume_snapshot_rollback($scfg, $storeid, 'vm-100-disk-0', 'A'); 1 },
    '... and by volume_snapshot_rollback called directly');
like($@, qr/^snapshot 'A' is marked partial on ONTAP/, '... saying so');
is_deeply(restores(), [], '... nothing restored');

# a disk without its own copy: no disk is restored, none could be left behind
setup();
$ontap->cg('p1_pve_cg_vm_100')->{snaps}[0]{is_partial} = 1;
drop_copy('p1_vm_100_disk_1', 'pve_snap_A');
ok(!eval { $class->volume_rollback_is_possible($scfg, $storeid, 'vm-100-disk-0', 'A') },
    'disk by disk, one disk without its own copy: refused for every disk');
like($@, qr/^\Qcan't rollback, CG snapshot 'A' cannot be restored as a whole (ONTAP marks it\E
    \Q partial\E.*\Q), and member volume(s) p1_vm_100_disk_1 have no copy of their own of it to\E
    \Q restore the disk from: restore per-volume manually\E$/x, '... naming it');
ok(!rollback(0, 'A'), '... the rollback fails');
is_deeply(restores(), [], '... before anything is restored');

# a CG restore ONTAP refuses, one disk without its own copy: the same
setup(['p1_vm_100_state_B'], partial_on_add => 0);
$ontap->remove_volume_from_consistency_group(
    $ontap->cg('p1_pve_cg_vm_100')->{uuid}, 'p1_vm_100_state_B');
drop_copy('p1_vm_100_disk_1', 'pve_snap_A');
@{$ontap->{calls}} = ();
ok(!rollback(0, 'A'), 'CG restore refused by ONTAP, a disk without its own copy: fails');
like($@, qr/^CG snapshot 'A' cannot be restored as a whole \(ONTAP refused to restore the CG/,
    '... saying why');
like($@, qr/member volume\(s\) p1_vm_100_disk_1 have no copy of their own/, '... naming it');
is_deeply([$ontap->calls_of('restore_snapshot')], [], '... no disk restored');

# ... called directly, without volume_rollback_is_possible: looked up then
setup(['p1_vm_100_state_B'], partial_on_add => 0);
$ontap->remove_volume_from_consistency_group(
    $ontap->cg('p1_pve_cg_vm_100')->{uuid}, 'p1_vm_100_state_B');
drop_copy('p1_vm_100_disk_1', 'pve_snap_A');
@{$ontap->{calls}} = ();
ok(!eval { $class->volume_snapshot_rollback($scfg, $storeid, 'vm-100-disk-0', 'A'); 1 },
    'CG restore refused by ONTAP, a disk without its own copy, called directly: fails');
like($@, qr/member volume\(s\) p1_vm_100_disk_1 have no copy of their own/, '... naming it');
is_deeply([$ontap->calls_of('restore_snapshot')], [], '... no disk restored');

# -- members that joined after the snapshot and left (partial reported) ------

# a RAM-state volume an earlier release put in the CG, freed since
setup(['p1_vm_100_state_B']);
ok(free('vm-100-state-B'), 'orphan RAM-state member freed') or diag($@);
ok(!_member('p1_vm_100_state_B'), '... it left the CG');
@{$ontap->{calls}} = ();
@warnings = ();
ok(rollback(0, 'A'), '... rollback to the older snapshot goes ahead') or diag($@);
like($warnings[0], qr/: ONTAP marks it partial although it covers every current member/,
    '... disk by disk, saying why');
ok(rollback(1, 'A'), '... second disk too') or diag($@);
is(scalar($ontap->calls_of('restore_cg_snapshot')), 0, '... no CG restore');
is_deeply(restored(qw(disk_0 disk_1)), [qw(A A)], '... each disk from its own copy');

# a free_image whose delete failed put the disk back in the CG
setup();
$ontap->fail('delete_volume',
    "ONTAP API error (409) on DELETE /api/storage/volumes/x: volume is busy (code 13)\n");
ok(!free('vm-100-disk-1'), 'failed delete of a disk');
ok(_member('p1_vm_100_disk_1'), '... it is back in the CG');
@{$ontap->{calls}} = ();
@warnings = ();
ok(rollback(0, 'A'), '... rollback goes ahead') or diag($@);
like($warnings[0], qr/: ONTAP marks it partial although it covers every current member/,
    '... disk by disk, saying why');
ok(rollback(1, 'A'), '... second disk too') or diag($@);
is_deeply(restored(qw(disk_0 disk_1)), [qw(A A)], '... each disk from its own copy');

# -- cloud-init drives ------------------------------------------------------

# a cloud-init drive added after the snapshot: no reason to refuse
setup();
$class->alloc_image($storeid, $scfg, 100, 'raw', 'vm-100-cloudinit', 4 * 1024 * 1024);
ok(!_member('p1_vm_100_cloudinit'), 'cloud-init drive added after snapshot A: not in the CG');
ok(rollback(0, 'A'), '... rollback to A goes ahead') or diag($@);
is(scalar($ontap->calls_of('restore_cg_snapshot')), 1, '... as a CG restore');
ok(!defined($ontap->vol('p1_vm_100_cloudinit')->{restored_to}), '... the drive not restored');

# one an earlier release put in the CG, not covered by the snapshot
setup(['p1_vm_100_cloudinit']);
ok(rollback(0, 'A'), 'rollback past an uncovered cloud-init member') or diag($@);
ok(_member('p1_vm_100_cloudinit'), '... the member stays in the CG');
is_deeply([$ontap->calls_of('remove_volume_from_consistency_group'),
    $ontap->calls_of('restore_cg_snapshot')], [], '... no CG change, no CG restore');
is_deeply(restored(qw(disk_0 cloudinit)), [qw(A -)], '... the disk restored from its copy');
like($warnings[0], qr/: cloud-init member\(s\) p1_vm_100_cloudinit, which the snapshot does/,
    '... saying why');

# a regular disk added after the snapshot still refuses the restore, before
# PVE stops the VM
setup([qw(p1_vm_100_state_B p1_vm_100_disk_2)]);
ok(!eval { $class->volume_rollback_is_possible($scfg, $storeid, 'vm-100-disk-0', 'A') },
    'uncovered disk member refused by volume_rollback_is_possible');
my $refusal = $@;
like($refusal,
    qr/^\Qcan't rollback, CG snapshot 'A' does not cover current member volume(s)\E
    \Q p1_vm_100_disk_2 (added\E/x, '... with the member named (RAM state left out)');
like($refusal, qr/\Q(detaching them from the VM is not enough: an unused disk stays in the\E
    \Q CG)\E/x, '... not taking a detach (PVE only) for a way out of the CG');
ok(!eval { $class->volume_snapshot_rollback($scfg, $storeid, 'vm-100-disk-0', 'A'); 1 },
    '... and by volume_snapshot_rollback called directly');
like($@, qr/^CG snapshot 'A' does not cover current member volume\(s\) p1_vm_100_disk_2 \(added/,
    '... saying so');
is_deeply(restores(), [], '... nothing restored');

# once that disk is deleted, the other disks are restored one by one
ok(free('vm-100-disk-2'), 'the added disk deleted') or diag($@);
@warnings = ();
ok(rollback(0, 'A'), '... rollback goes ahead') or diag($@);
like($warnings[0], qr/\Q: RAM-state member(s) p1_vm_100_state_B, which the snapshot does not\E
    \Q cover, stay in the CG; restoring the disk\E/x, '... disk by disk, saying why');
ok(rollback(1, 'A'), '... second disk too') or diag($@);
is_deeply(restored(qw(disk_0 disk_1)), [qw(A A)], '... each disk from its own copy');

# reassigning it to another VM takes it out of the CG too, and keeps its data
setup(['p1_vm_100_disk_2']);
is($class->rename_volume($scfg, $storeid, 'vm-100-disk-2', 200), "$storeid:vm-200-disk-0",
    'the added disk reassigned to another VM') or diag($@);
ok(!_member('p1_vm_100_disk_2') && !_member('p1_vm_200_disk_0'), '... it left the CG');
ok(rollback(0, 'A'), '... rollback goes ahead') or diag($@);
ok(rollback(1, 'A'), '... second disk too') or diag($@);
is_deeply(restored(qw(disk_0 disk_1)), [qw(A A)], '... each disk from its own copy');
ok(!defined($ontap->vol('p1_vm_200_disk_0')->{restored_to}), '... the reassigned disk untouched');

setup(['p1_vm_100_disk_2']);
ok(free('vm-100-disk-2'), 'a disk added after the snapshot, deleted (no other late member)')
    or diag($@);
@warnings = ();
ok(rollback(0, 'A'), '... rollback goes ahead') or diag($@);
like($warnings[0], qr/: ONTAP marks it partial although it covers every current member/,
    '... disk by disk, saying why');

sub _member {
    my ($vol) = @_;
    my $cg = $ontap->cg('p1_pve_cg_vm_100') // return 0;
    return (grep { $_ eq $vol } @{ $cg->{members} }) ? 1 : 0;
}

done_testing();
