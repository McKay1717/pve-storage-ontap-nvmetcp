#!/usr/bin/perl

# Backup fleecing images (vm-<vmid>-fleece-<n>): vzdump allocates them under
# that exact name and frees them after the backup. They are created under it,
# stay out of the VM's consistency group, its snapshot schedule and the
# snapshot reserve, are listed (so leftovers are seen), skip the recovery
# queue when freed, and a leftover is reported instead of being reused. Runs
# against an in-memory ONTAP (t/lib/FakeOntap.pm). Needs PVE::Storage;
# nothing touches ONTAP, the NVMe fabric or /etc/pve.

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
    type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve',
    storage_prefix => 'p1_', snapshot_policy => 'hourly', snapshot_reserve => 10,
};

my $ontap;
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock = sub { return $_[2]->() };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_connect_opts = sub { return {} };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom = sub { };
use warnings 'redefine';

my @warnings;
$SIG{__WARN__} = sub { push @warnings, $_[0] };

# -- names --------------------------------------------------------------

is_deeply([$class->parse_volname('vm-100-fleece-0')],
    ['images', 'vm-100-fleece-0', 100, undef, undef, undef, 'raw'], 'fleecing image parsed');
for my $bad (qw(vm-100-fleece- vm-100-fleece-a vm-100-fleece-0x base-100-fleece-0)) {
    eval { $class->parse_volname($bad) };
    like($@, qr/^unable to parse ONTAP NVMe volume name/, "'$bad' refused");
}
is(PVE::Storage::Custom::OntapNvmeTcpPlugin::_ontap_to_pve('p1_vm_100_fleece_3', 'p1_'),
    'vm-100-fleece-3', 'ONTAP name maps back');

# -- allocation ---------------------------------------------------------

$ontap = FakeOntap->new();
$ontap->add_volume('p1_vm_100_disk_0');
$ontap->add_cg('p1_pve_cg_vm_100', 'p1_vm_100_disk_0');

# 5121 KiB: not a whole number of 4 KiB blocks, as a block node's size may be
is($class->alloc_image($storeid, $scfg, 100, 'raw', 'vm-100-fleece-0', 5121),
    'vm-100-fleece-0', 'allocated under the requested name');
my $vol = $ontap->vol('p1_vm_100_fleece_0');
ok($vol, 'volume p1_vm_100_fleece_0 created');
is($vol->{ns}{space}{size}, 5124 * 1024, 'namespace rounded up, never down');
is($vol->{create_opts}{snapshot_policy}, 'none', 'no snapshot policy');
is($vol->{create_opts}{schedule_active}, 0, 'no schedule');
is($vol->{create_opts}{snapshot_reserve}, 0, 'no snapshot reserve despite snapshot_reserve 10');
is_deeply($ontap->cg('p1_pve_cg_vm_100')->{members}, ['p1_vm_100_disk_0'], 'not in the CG');
is_deeply([$ontap->calls_of('set_volume_snapshot_policy')], [], 'no schedule reconcile');
is_deeply([$ontap->calls_of('get_consistency_group')], [], 'the CG is not even looked up');

$ontap = FakeOntap->new();
$class->alloc_image($storeid, $scfg, 100, 'raw', 'vm-100-fleece-0', 1024);
ok(!$ontap->cg('p1_pve_cg_vm_100'), 'no CG created for a fleecing image alone');

# a disk still gets the storage's reserve
$class->alloc_image($storeid, $scfg, 100, 'raw', undef, 1024);
is($ontap->vol('p1_vm_100_disk_0')->{create_opts}{snapshot_reserve}, 10, 'disk keeps its reserve');

eval { $class->alloc_image($storeid, $scfg, 100, 'raw', 'vm-101-fleece-0', 1024) };
like($@, qr/^illegal name 'vm-101-fleece-0' - should be 'vm-100-\*'/, 'other VM refused');

# a leftover of an interrupted backup holds the name
my $creates = scalar($ontap->calls_of('create_volume'));
eval { $class->alloc_image($storeid, $scfg, 100, 'raw', 'vm-100-fleece-0', 1024) };
is($@, "fleecing image 'vm-100-fleece-0' already exists on ONTAP (volume"
    . " 'p1_vm_100_fleece_0'), left over from an earlier backup: remove it with"
    . " 'pvesm free ontaptest:vm-100-fleece-0' and retry\n", 'leftover reported');
is(scalar($ontap->calls_of('create_volume')), $creates, '... before creating anything');

# -- listing ------------------------------------------------------------

my $list = $class->list_images($storeid, $scfg, undef, undef, {});
is_deeply([sort map { $_->{volid} } @$list],
    ['ontaptest:vm-100-disk-0', 'ontaptest:vm-100-fleece-0'], 'fleecing image listed');
my ($fl) = grep { $_->{name} eq 'vm-100-fleece-0' } @$list;
is($fl->{vmid}, 100, '... with its VM');
is_deeply($class->list_images($storeid, $scfg, 101, undef, {}), [], 'not for another VM');

# -- free ---------------------------------------------------------------

$class->free_image($storeid, $scfg, 'vm-100-fleece-0');
ok(!$ontap->vol('p1_vm_100_fleece_0'), 'fleecing image freed');
like(($ontap->calls_of('delete_volume'))[-1], qr/ 1$/, '... skipping the recovery queue');
$class->free_image($storeid, $scfg, 'vm-100-disk-0');
like(($ontap->calls_of('delete_volume'))[-1], qr/ 0$/, 'a disk still goes to the queue');

# -- stranded-object sweep ----------------------------------------------

$ontap = FakeOntap->new();
$ontap->add_volume('p1_vm_100_fleece_1', create_time => '2020-01-01T00:00:00+00:00');
@warnings = ();
PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_stranded_objects($ontap, $scfg, $storeid);
like(join('', @warnings),
    qr/stranded volume 'p1_vm_100_fleece_1' .* 'pvesm free ontaptest:vm-100-fleece-1'/,
    'namespace-less fleecing volume reported by the sweep');

done_testing();
