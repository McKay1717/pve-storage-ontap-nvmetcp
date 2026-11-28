#!/usr/bin/perl

# volume_snapshot reuses a same-named snapshot only when this process took it
# for an earlier disk of the same snapshot operation (the CG snapshot covers
# every member); any other one, a leftover of an older point in time, is
# refused instead of being recorded as the new snapshot. Runs against an
# in-memory ONTAP (t/lib/FakeOntap.pm). Needs PVE::Storage; nothing touches
# ONTAP or /etc/pve.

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
my $scfg = { type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1' };

my $ontap;
# ONTAP systems of other storages, by storage ID
my %ontap_of;
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap_of{ $_[1] } // $ontap };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock = sub { return $_[2]->() };
use warnings 'redefine';

my @warnings;
$SIG{__WARN__} = sub { push @warnings, $_[0] };

# VM 100: disks 0-2 in the CG, disk 3 outside it
sub setup {
    $ontap = FakeOntap->new();
    $ontap->add_volume("vm_100_disk_$_") for 0 .. 3;
    $ontap->add_cg('pve_cg_vm_100', map { "vm_100_disk_$_" } 0 .. 2);
    @warnings = ();
}

sub snapshot {
    my ($disk, $snap, $sid) = @_;
    return eval {
        $class->volume_snapshot($scfg, $sid // $storeid, "vm-100-disk-$disk", $snap);
        1;
    };
}

sub delete_snapshot {
    my ($disk, $snap) = @_;
    return eval {
        $class->volume_snapshot_delete($scfg, $storeid, "vm-100-disk-$disk", $snap);
        1;
    };
}

setup();
ok(snapshot($_, 'S1'), "disk $_ snapshotted") for 0 .. 2;
is(scalar($ontap->calls_of('create_cg_snapshot')), 1, 'one CG snapshot for the three members');
is(scalar($ontap->calls_of('create_snapshot')), 0, 'no per-volume snapshot');

# a leftover CG snapshot (a forced delsnapshot whose ONTAP delete failed)
setup();
$ontap->put_cg_snapshot('pve_cg_vm_100', 'pve_snap_S1');
ok(!snapshot(0, 'S1'), 'leftover CG snapshot refused');
my $taken = $ontap->cg('pve_cg_vm_100')->{snaps}[0]{create_time};
is(
    $@,
    "snapshot 'S1': ONTAP already has a snapshot 'pve_snap_S1' on consistency group"
        . " 'pve_cg_vm_100', taken $taken, that this snapshot operation did not take - likely"
        . " left over from a failed or forced snapshot deletion. Using it would record an older"
        . " state as 'S1': delete it on ONTAP first, or choose another snapshot name\n",
    '... with the remedy',
);
is(scalar($ontap->calls_of('create_cg_snapshot')), 0, 'nothing taken');
ok(!snapshot(1, 'S1'), 'refused for the next disk as well');

# after a delete through PVE the name is free again, in the same process
ok(delete_snapshot(0, 'S1'), 'leftover deleted');
ok(snapshot($_, 'S1'), "disk $_ snapshotted again") for 0 .. 2;
is(scalar($ontap->calls_of('create_cg_snapshot')), 1, 'one fresh CG snapshot');

# a second operation with that name in the same process, after PVE deleted
# the first: the CG snapshot it takes is new, not the old one
setup();
ok(snapshot($_, 'S2'), "disk $_: first S2") for 0 .. 2;
ok(delete_snapshot($_, 'S2'), "disk $_: S2 deleted") for 0 .. 2;
ok(snapshot($_, 'S2'), "disk $_: second S2") for 0 .. 2;
is(scalar($ontap->calls_of('create_cg_snapshot')), 2, 'a CG snapshot each time');

# the CG POST fails after ONTAP took the snapshot (reply lost)
setup();
$ontap->fail('create_cg_snapshot', "cannot reach ONTAP API at https://10.0.0.2: timeout\n",
    after => 1);
ok(snapshot(0, 'S3'), 'disk 0: lost reply, snapshot found') or diag($@);
ok(snapshot(1, 'S3'), 'disk 1: reuses it');
is(scalar($ontap->calls_of('create_snapshot')), 0, 'no per-volume fallback');
is_deeply(\@warnings, [], 'no fallback warning');

# the CG POST really fails: per-volume snapshots, a refused name stays refused
setup();
$ontap->fail('create_cg_snapshot', "ONTAP API error (500) on POST /api/x: busy\n");
ok(snapshot(0, 'S4'), 'disk 0: per-volume fallback');
like($warnings[0],
    qr/^CG snapshot failed, falling back to a per-volume snapshot for 'vm_100_disk_0': ONTAP/,
    '... warned');
ok(snapshot(1, 'S4'), 'disk 1: CG snapshot refused by the copy on disk 0, falls back');
is(scalar($ontap->calls_of('create_snapshot')), 2, 'two per-volume snapshots');

# the task stopped while the CG snapshot is taken: the snapshot fails with
# the abort, never with a per-volume one in place of the CG's
for my $after (0, 1) {
    setup();
    @warnings = ();
    $ontap->fail('create_cg_snapshot', "cannot reach ONTAP API at https://10.0.0.2 on POST"
        . " /api/application/consistency-groups/x/snapshots: interrupted by signal (the"
        . " request may still have reached ONTAP: check whether it took effect before"
        . " retrying)\n", after => $after);
    ok(!snapshot(0, 'S7'), 'the CG snapshot cut short by an abort'
        . ($after ? ' (ONTAP took it)' : '') . ': fails');
    like($@, qr/: interrupted by signal \(the request may still/, '... with the abort');
    is(scalar($ontap->calls_of('create_snapshot')), 0, '... no per-volume snapshot');
    is_deeply(\@warnings, [], '... no fallback warning');
}

# the CG snapshot refused, the task stopped while it is looked for (the
# reply may have been lost after ONTAP took it): no per-volume fallback
setup();
@warnings = ();
$ontap->fail('create_cg_snapshot', "ONTAP API error (500) on POST /api/x: busy\n");
{
    my $n = 0;
    my $orig = \&FakeOntap::get_cg_snapshot_by_name;
    no warnings 'redefine';
    local *FakeOntap::get_cg_snapshot_by_name = sub {
        die "received interrupt\n" if ++$n == 2;
        return $orig->(@_);
    };
    use warnings 'redefine';
    ok(!snapshot(0, 'S10'), 'the CG snapshot refused, the task stopped while it is looked for:'
        . ' fails');
    is($@, "received interrupt\n", '... with the abort');
    is(scalar($ontap->calls_of('create_snapshot')), 0, '... no per-volume snapshot');
}

# the task stopped while a snapshot is deleted: the delete ends there, the
# other copies are not looked for
setup();
ok(snapshot($_, 'S8'), "disk $_: S8") for 0 .. 2;
$ontap->fail('delete_cg_snapshot', "received interrupt\n");
ok(!delete_snapshot(0, 'S8'), 'the CG snapshot being deleted, the task stopped: fails');
is($@, "received interrupt\n", '... with the abort');
is(scalar($ontap->calls_of('list_snapshots')), 0, '... no other copy looked for');

# ... and while the snapshot of a disk outside the CG is deleted
setup();
ok(snapshot(3, 'S9'), 'disk 3, outside the CG: S9');
$ontap->fail('delete_snapshot', "received interrupt\n");
ok(!delete_snapshot(3, 'S9'), 'its snapshot being deleted, the task stopped: fails');
is($@, "received interrupt\n", '... with the abort, not as a copy that could not be deleted');

# a leftover per-volume snapshot on a member, or on a disk outside the CG
setup();
$ontap->put_snapshot('vm_100_disk_0', 'pve_snap_S5');
ok(!snapshot(0, 'S5'), 'leftover on a member refused');
like($@, qr/^snapshot 'S5': ONTAP already has a snapshot 'pve_snap_S5' on volume 'vm_100_disk_0'/,
    '... naming the volume');
is(scalar($ontap->calls_of('create_snapshot')), 0, 'nothing taken');

setup();
$ontap->put_snapshot('vm_100_disk_3', 'pve_snap_S6');
ok(snapshot($_, 'S6'), "member disk $_ snapshotted") for 0 .. 2;
ok(!snapshot(3, 'S6'), 'leftover on the disk outside the CG refused');
like($@, qr/on volume 'vm_100_disk_3'/, '... naming it');

# two storages with one prefix on one SVM (unsupported, but existing ones keep
# working) share the VM's CG: the CG snapshot taken for the disk on one covers
# the disk on the other
setup();
ok(snapshot(0, 'S9'), 'storage A: disk 0 snapshotted');
ok(snapshot(1, 'S9', 'ontapother'), 'storage B sharing the CG: disk 1 reuses it') or diag($@);
ok(snapshot(2, 'S9'), 'storage A: disk 2 reuses it') or diag($@);
is(scalar($ontap->calls_of('create_cg_snapshot')), 1, 'one CG snapshot for both storages');
is(scalar($ontap->calls_of('create_snapshot')), 0, 'no per-volume snapshot');
ok(delete_snapshot(0, 'S9'), 'deleted through storage A');
ok(snapshot(1, 'S9', 'ontapother'), 'storage B: a new S9 after the delete') or diag($@);
is(scalar($ontap->calls_of('create_cg_snapshot')), 2, '... is a new CG snapshot');

setup();
$ontap->put_cg_snapshot('pve_cg_vm_100', 'pve_snap_S10');
ok(!snapshot(1, 'S10', 'ontapother'), 'a leftover is refused through storage B');
like($@, qr/^snapshot 'S10': ONTAP already has a snapshot 'pve_snap_S10' on consistency group/,
    '... as such');

# a VM with disks on two ONTAP systems has a CG on each: the snapshot taken
# on one is not taken for the other's
setup();
my $other = FakeOntap->new();
$other->add_volume("vm_100_disk_$_") for 5, 6;
$other->add_cg('pve_cg_vm_100', 'vm_100_disk_5', 'vm_100_disk_6');
$ontap_of{ontapother} = $other;
ok(snapshot(0, 'S11'), 'system X: disk 0 snapshotted');
ok(snapshot(5, 'S11', 'ontapother'), 'system Y: disk 5 snapshotted') or diag($@);
ok(snapshot(1, 'S11'), 'system X: disk 1 reuses the snapshot of X') or diag($@);
ok(snapshot(6, 'S11', 'ontapother'), 'system Y: disk 6 reuses the snapshot of Y') or diag($@);
is(scalar($ontap->calls_of('create_cg_snapshot')), 1, 'one CG snapshot on X');
is(scalar($other->calls_of('create_cg_snapshot')), 1, 'one CG snapshot on Y');
$other->put_cg_snapshot('pve_cg_vm_100', 'pve_snap_S12');
ok(snapshot(0, 'S12'), 'system X: S12 taken');
ok(!snapshot(5, 'S12', 'ontapother'), 'system Y: a leftover S12 is still refused');
delete $ontap_of{ontapother};

# SVM-scoped: a per-volume snapshot whose job the account may not follow is
# only reported taken once ONTAP shows it, as a CG snapshot
{
    no warnings 'redefine';
    my $polls = 0;
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_poll_for = sub {
        my ($tries, $delay, $check) = @_;
        for (1 .. $tries) {
            $polls++;
            my $res = eval { $check->() };
            return $res if $res;
        }
        return undef;
    };

    setup();
    $ontap->{svm_scoped} = 1;
    ok(snapshot(3, 'S7'), 'SVM-scoped: per-volume snapshot seen on ONTAP');
    is($polls, 1, '... at the first look');

    setup();
    $ontap->{svm_scoped} = 1;
    local *FakeOntap::create_snapshot = sub {
        my ($self, $uuid, $name) = @_;
        $self->_call('create_snapshot', $uuid, $name);
        return {}; # 202, job not followed, not taken (yet)
    };
    $polls = 0;
    ok(!snapshot(3, 'S8'), 'SVM-scoped: per-volume snapshot not seen: fails');
    is($@, "snapshot 'pve_snap_S8' of volume 'vm_100_disk_3' was accepted by ONTAP but cannot"
        . " be verified - check it on ONTAP before trusting this snapshot\n", '... saying so');
    is($polls, 5, '... after looking for it');
}

done_testing();
