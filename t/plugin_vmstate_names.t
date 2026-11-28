#!/usr/bin/perl

# RAM-state volume names: ONTAP names cannot contain '-', so it is stored as
# '_' and snapshot names that differ only in '-' and '_' map to one volume.
# Allocating a state volume whose ONTAP name is taken is refused with the
# reason (no ONTAP create is attempted), and the name the listing shows frees
# the very volume. Runs against an in-memory ONTAP (t/lib/FakeOntap.pm).
# Needs PVE::Storage; nothing touches ONTAP, the NVMe fabric or /etc/pve.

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
    storage_prefix => 'p1_',
};

my $ontap = FakeOntap->new();
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock = sub { return $_[2]->() };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_connect_opts = sub { return {} };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom = sub { };
use warnings 'redefine';

is($class->alloc_image($storeid, $scfg, 100, 'raw', 'vm-100-state-pre-upgrade', 4096),
    'vm-100-state-pre-upgrade', 'RAM state allocated');
ok($ontap->vol('p1_vm_100_state_pre_upgrade'), "... as p1_vm_100_state_pre_upgrade");

my $creates = scalar($ontap->calls_of('create_volume'));
eval { $class->alloc_image($storeid, $scfg, 100, 'raw', 'vm-100-state-pre_upgrade', 4096) };
is($@, "RAM-state volume 'p1_vm_100_state_pre_upgrade' for 'vm-100-state-pre_upgrade'"
    . " already exists on ONTAP. ONTAP volume names cannot contain '-', so '-' is stored"
    . " as '_': snapshot names that differ only in '-' and '_' share this volume and"
    . " cannot both keep RAM state, choose another snapshot name. If no snapshot of VM"
    . " 100 uses it, it is left over from an interrupted snapshot or hibernation: remove"
    . " it with 'pvesm free ontaptest:vm-100-state-pre_upgrade' and retry\n",
    'colliding RAM-state name refused with the reason');
is(scalar($ontap->calls_of('create_volume')), $creates, '... before any ONTAP create');

my $list = $class->list_images($storeid, $scfg, 100, undef, {});
is_deeply([map { $_->{volid} } @$list], ['ontaptest:vm-100-state-pre_upgrade'],
    "listed with '_' for '-'");

$class->free_image($storeid, $scfg, 'vm-100-state-pre_upgrade');
ok(!$ontap->vol('p1_vm_100_state_pre_upgrade'), 'the listed name frees the volume');

done_testing();
