#!/usr/bin/perl

# A consistency group that reports no member volumes is only taken for empty
# (its snapshots purged, the CG deleted or adopted) when the VM has no disk
# left either: a reply without the 'volumes' field, or one lagging behind a
# membership change, must not cost a live VM its snapshots. A cloud-init
# drive keeps such a CG from being deleted, but not a new VM of a reused
# VMID from adopting it. Runs against an in-memory ONTAP (t/lib/FakeOntap.pm).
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

my $plugin = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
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

my $cleanup = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_cleanup_cg_if_empty;
my $ensure = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_ensure_cg;

# VM 100 with two disks in its CG and two snapshots
sub setup {
    $ontap = FakeOntap->new(@_);
    $ontap->add_volume("p1_vm_100_disk_$_") for 0, 1;
    $ontap->add_cg('p1_pve_cg_vm_100', 'p1_vm_100_disk_0', 'p1_vm_100_disk_1');
    $ontap->put_cg_snapshot('p1_pve_cg_vm_100', "pve_snap_$_") for qw(A B);
    @warnings = ();
}

# the CG reply lacks its members
setup(cg_hide_volumes => 1);
$cleanup->($ontap, 100, 'p1_', $scfg);
ok($ontap->cg('p1_pve_cg_vm_100'), 'live VM: CG without a member list kept');
is_deeply($ontap->cg_snap_names('p1_pve_cg_vm_100'), [qw(pve_snap_A pve_snap_B)],
    '... with its snapshots');
is_deeply(\@warnings, [], '... quietly');

$ontap->add_volume('p1_vm_100_disk_2');
$ensure->($ontap, 100, 'p1_vm_100_disk_2', 'p1_', 'none');
is_deeply($ontap->cg_snap_names('p1_pve_cg_vm_100'), [qw(pve_snap_A pve_snap_B)],
    'new disk of a live VM: snapshots not purged');
is(
    $warnings[0],
    "CG p1_pve_cg_vm_100 reports no member volumes, but VM 100 still has volume(s)"
        . " p1_vm_100_disk_0, p1_vm_100_disk_1 - not treating it as empty, its snapshots"
        . " are kept\n",
    '... warned',
);
is_deeply($ontap->cg('p1_pve_cg_vm_100')->{members},
    [qw(p1_vm_100_disk_0 p1_vm_100_disk_1 p1_vm_100_disk_2)], '... and the disk joined');

# the sweep's pre-filter sees no members either; with quorum, so that the
# sweep goes on to the CG instead of leaving it for later
setup(cg_hide_volumes => 1);
$_->{ns} = { uuid => "ns-$_->{name}", name => "/vol/$_->{name}/$_->{name}" }
    for values %{ $ontap->{vols} };
{
    no warnings 'redefine';
    local *PVE::Cluster::check_cfs_quorum = sub { return 1 };
    use warnings 'redefine';
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_stranded_objects($ontap, $scfg, $storeid);
}
is_deeply($ontap->cg_snap_names('p1_pve_cg_vm_100'), [qw(pve_snap_A pve_snap_B)],
    'hourly sweep: live VM keeps its snapshots');
is(scalar($ontap->calls_of('delete_consistency_group')), 0, '... and its CG');

# the VM's volumes cannot be listed: nothing is decided
setup(cg_hide_volumes => 1);
$ontap->fail('list_volumes_create_time',
    "ONTAP API error (403) on GET /api/storage/volumes at https://10.0.0.2: denied\n");
$cleanup->($ontap, 100, 'p1_', $scfg);
ok($ontap->cg('p1_pve_cg_vm_100'), 'unverifiable: CG kept');
my $want = "cannot confirm that CG p1_pve_cg_vm_100 is empty, keeping it and its snapshots:"
    . " the volumes of VM 100 could not be listed (ONTAP API error (403)";
like($warnings[0], qr/^\Q$want\E/, '... with a warning');

# really empty: the last disk went, a RAM-state volume and a deleted disk
# parked in the recovery queue do not count
setup();
$ontap->{cgs}{ $ontap->cg('p1_pve_cg_vm_100')->{uuid} }{members} = [];
$ontap->vol($_)->{name} .= '_1234' for qw(p1_vm_100_disk_0); # recovery queue
$ontap->vol('p1_vm_100_disk_0_1234')->{state} = 'offline';
delete $ontap->{vols}{ $ontap->vol('p1_vm_100_disk_1')->{uuid} };
$ontap->add_volume('p1_vm_100_state_A');
$cleanup->($ontap, 100, 'p1_', $scfg);
ok(!$ontap->cg('p1_pve_cg_vm_100'), 'empty CG deleted');
is(scalar($ontap->calls_of('delete_cg_snapshot')), 2, '... after purging its snapshots');

# VMID reuse: a new VM's first disk adopts the stale empty CG
setup();
$ontap->{cgs}{ $ontap->cg('p1_pve_cg_vm_100')->{uuid} }{members} = [];
delete $ontap->{vols}{ $ontap->vol("p1_vm_100_disk_$_")->{uuid} } for 0, 1;
$ontap->add_volume('p1_vm_100_disk_0');
$ensure->($ontap, 100, 'p1_vm_100_disk_0', 'p1_', 'none');
is_deeply($ontap->cg_snap_names('p1_pve_cg_vm_100'), [], 'stale CG adopted: old snapshots purged');
like($warnings[0], qr/^adopting empty CG p1_pve_cg_vm_100 - purging its stale snapshots$/,
    '... as before');
is_deeply($ontap->cg('p1_pve_cg_vm_100')->{members}, ['p1_vm_100_disk_0'], '... disk joined');

# VMID reuse, the new VM's cloud-init drive allocated first (ide2 comes before
# scsi0): it stays out of the CG and does not make the stale CG look in use
setup();
$ontap->{cgs}{ $ontap->cg('p1_pve_cg_vm_100')->{uuid} }{members} = [];
delete $ontap->{vols}{ $ontap->vol("p1_vm_100_disk_$_")->{uuid} } for 0, 1;
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan = sub { };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_connect_opts = sub { return {} };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom = sub { };
    use warnings 'redefine';
    my $class = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
    is($class->alloc_image($storeid, $scfg, 100, 'raw', 'vm-100-cloudinit', 4 * 1024 * 1024),
        'vm-100-cloudinit', 'VMID reused: cloud-init drive allocated first');
    is_deeply($ontap->cg_snap_names('p1_pve_cg_vm_100'), [qw(pve_snap_A pve_snap_B)],
        '... the stale CG not touched yet');
    is($class->alloc_image($storeid, $scfg, 100, 'raw', undef, 1024 * 1024), 'vm-100-disk-0',
        '... then the first disk');
}
is_deeply($ontap->cg_snap_names('p1_pve_cg_vm_100'), [],
    '... which adopts the stale CG: old snapshots purged');
is_deeply([grep { /CG p1_pve_cg_vm_100/ } @warnings],
    ["adopting empty CG p1_pve_cg_vm_100 - purging its stale snapshots\n"], '... saying so');
is_deeply($ontap->cg('p1_pve_cg_vm_100')->{members}, ['p1_vm_100_disk_0'],
    '... the disk its only member');

# a cloud-init drive left alone still keeps the VM's member-less CG
setup();
$ontap->{cgs}{ $ontap->cg('p1_pve_cg_vm_100')->{uuid} }{members} = [];
delete $ontap->{vols}{ $ontap->vol("p1_vm_100_disk_$_")->{uuid} } for 0, 1;
$ontap->add_volume('p1_vm_100_cloudinit');
$cleanup->($ontap, 100, 'p1_', $scfg);
ok($ontap->cg('p1_pve_cg_vm_100'), 'clean-up: CG kept while the VM has its cloud-init drive');

# freeing the disks one by one still removes the CG at the end
setup();
my $class = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
$class->free_image($storeid, $scfg, 'vm-100-disk-0');
ok($ontap->cg('p1_pve_cg_vm_100'), 'first disk freed: CG stays');
$class->free_image($storeid, $scfg, 'vm-100-disk-1');
ok(!$ontap->cg('p1_pve_cg_vm_100'), 'last disk freed: CG removed');

done_testing();
