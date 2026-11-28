#!/usr/bin/perl

# Volume names: what parse_volname accepts and returns for every kind of
# volume (disk, template, linked clone in PVE's compound form, cloud-init,
# RAM state, fleecing image), and the mapping to ONTAP names ('-' becomes
# '_', the storage prefix goes in front) and back, which list_images,
# alloc_image and every lookup rely on. A full round trip allocates each
# kind, lists it and finds the ONTAP volume again from the listed volid.
# Runs against an in-memory ONTAP (t/lib/FakeOntap.pm). Needs PVE::Storage;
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

# a helper of the plugin
sub fn { return \&{"PVE::Storage::Custom::OntapNvmeTcpPlugin::$_[0]"} }

my $to_ontap = fn('_pve_to_ontap');
my $to_pve = fn('_ontap_to_pve');

# -- parse_volname --------------------------------------------------------------

# volname => [name, vmid, basename, basevmid, isBase]
my %parsed = (
    'vm-100-disk-0' => ['vm-100-disk-0', 100, undef, undef, undef],
    'vm-100-disk-12' => ['vm-100-disk-12', 100, undef, undef, undef],
    'base-100-disk-1' => ['base-100-disk-1', 100, undef, undef, 1],
    'base-100-disk-0/vm-101-disk-2' => ['vm-101-disk-2', 101, 'base-100-disk-0', 100, undef],
    # a linked clone made a template itself
    'base-100-disk-0/base-102-disk-0' => ['base-102-disk-0', 102, 'base-100-disk-0', 100, 1],
    'vm-100-cloudinit' => ['vm-100-cloudinit', 100, undef, undef, undef],
    'vm-100-state-snap1' => ['vm-100-state-snap1', 100, undef, undef, undef],
    'vm-100-state-pre-upgrade_2' => ['vm-100-state-pre-upgrade_2', 100, undef, undef, undef],
    'vm-100-state-suspend-2026-10-07' =>
        ['vm-100-state-suspend-2026-10-07', 100, undef, undef, undef],
    'vm-100-fleece-0' => ['vm-100-fleece-0', 100, undef, undef, undef],
    'vm-999999999-disk-0' => ['vm-999999999-disk-0', 999999999, undef, undef, undef],
);
for my $volname (sort keys %parsed) {
    is_deeply([$class->parse_volname($volname)], ['images', @{ $parsed{$volname} }, 'raw'],
        "parse_volname('$volname')");
}

for my $bad (
    '', 'vm-100-disk', 'vm-100-disk-a', 'vm-100-disk-0.raw', 'vm-100-disk-0.qcow2',
    'vm-abc-disk-0', 'subvol-100-disk-0', 'base-100-cloudinit', 'base-100-state-s1',
    'vm-100-disk-0/vm-101-disk-0', 'base-100-disk-0/', '/vm-100-disk-0',
    'base-100-disk-0/vm-101-cloudinit', 'base-100-disk-0/vm-101-state-s1', 'vm-100-state-',
    'vm-100-state-a b', 'vm-100-fleece-x', 'vm-100-cloudinit-0', 'vm-100-disk-0 ',
) {
    eval { $class->parse_volname($bad) };
    like($@, qr/^unable to parse ONTAP NVMe volume name/,
        "parse_volname refuses '$bad'");
}

# -- PVE <-> ONTAP names --------------------------------------------------------

my %ontap = (
    'vm-100-disk-0' => 'vm_100_disk_0',
    'base-100-disk-1' => 'base_100_disk_1',
    'vm-100-cloudinit' => 'vm_100_cloudinit',
    'vm-100-state-snap1' => 'vm_100_state_snap1',
    'vm-100-fleece-3' => 'vm_100_fleece_3',
);
for my $prefix ('', 'p1_', 'Px9_', 'vm_', '_') {
    for my $pve (sort keys %ontap) {
        my $name = $to_ontap->($pve, $prefix);
        is($name, "$prefix$ontap{$pve}", "'$pve' with prefix '$prefix' is '$name' on ONTAP");
        is($to_pve->($name, $prefix), $pve, "... and maps back");
    }
}
is($to_ontap->('vm-100-disk-0', undef), 'vm_100_disk_0', 'prefix unset');
is($to_pve->('vm_100_disk_0', undef), 'vm-100-disk-0', '... both ways');

# RAM-state names: ONTAP has no '-', listed with '_', both spellings find it
is($to_ontap->('vm-100-state-pre-upgrade', 'p1_'), 'p1_vm_100_state_pre_upgrade',
    "RAM state: '-' of the snapshot name stored as '_'");
is($to_pve->('p1_vm_100_state_pre_upgrade', 'p1_'), 'vm-100-state-pre_upgrade',
    '... listed with \'_\'');
is($to_ontap->('vm-100-state-pre_upgrade', 'p1_'), 'p1_vm_100_state_pre_upgrade',
    '... which finds the same volume');

# names of disks, CGs and snapshots
is(fn('_ontap_name')->(100, 2, 'p1_'), 'p1_vm_100_disk_2', '_ontap_name');
is(fn('_ontap_name')->(100, 2), 'vm_100_disk_2', '_ontap_name without prefix');
is(fn('_cg_name')->(100, 'p1_'), 'p1_pve_cg_vm_100', '_cg_name');
is(fn('_snap_name')->('before-upgrade'), 'pve_snap_before-upgrade', '_snap_name');
is(fn('_parse_snap_name')->('pve_snap_before-upgrade'), 'before-upgrade', '_parse_snap_name');
is(fn('_parse_snap_name')->('hourly.2026-10-07_0905'), undef, '... not a PVE snapshot');
is(fn('_parse_snap_name')->('pve_base'), undef, '... nor the base snapshot');

my $disk = fn('_parse_ontap_disk_name');
is_deeply([$disk->('p1_vm_100_disk_3', 'p1_')], [100, 3], '_parse_ontap_disk_name: a disk');
is_deeply([$disk->('p1_vm_100_cloudinit', 'p1_')], [100, 'cloudinit'], '... cloud-init');
is_deeply([$disk->('vm_100_disk_3', '')], [100, 3], '... without prefix');
is_deeply([$disk->($_, 'p1_')], [], "... not '$_'")
    for qw(p1_base_100_disk_0 p1_vm_100_state_s1 p1_vm_100_fleece_0 p1_vm_100_disk_3_1);

my $is_fleece = fn('_is_fleece');
ok($is_fleece->('p1_vm_100_fleece_0', 'p1_'), '_is_fleece');
ok(!$is_fleece->($_, 'p1_'), "... not '$_'") for qw(p1_vm_100_disk_0 p1_vm_100_state_fleece_0);

# the base a linked clone's FlexClone parent names
my $lc_base = fn('_linked_clone_base');
is($lc_base->('p1_base_100_disk_0', 'p1_'), 'base-100-disk-0', 'linked clone base');
is($lc_base->('base_100_disk_0', ''), 'base-100-disk-0', '... without prefix');
is($lc_base->($_, 'p1_'), undef, "... none for parent '" . ($_ // 'undef') . "'")
    for (undef, 'p1_vm_100_disk_0', 'p2_base_100_disk_0', 'p1_base_100_disk_0_1');

# compound names: the child maps, the base maps back from its ONTAP parent
for my $prefix ('', 'p1_') {
    my (undef, $name, $vmid, $basename) = $class->parse_volname('base-100-disk-0/vm-101-disk-2');
    is($to_ontap->($name, $prefix), "${prefix}vm_101_disk_2",
        "linked clone, prefix '$prefix': the clone's volume");
    is($lc_base->($to_ontap->($basename, $prefix), $prefix), $basename,
        '... its base found again from the FlexClone parent');
}

# -- alloc_image: the name asked for ---------------------------------------------

my $storeid = 'ontaptest';
my $scfg = {
    type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve',
    storage_prefix => 'p1_',
};

# PVE::Storage registers an installed plugin itself (find_free_diskname needs
# its plugin data); one loaded from the sources is registered here
if (!eval { PVE::Storage::Plugin->lookup('ontapnvme') }) {
    $class->register();
    PVE::Storage::Plugin->init();
}

my $ontap;
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock = sub { return $_[2]->() };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom = sub { };
use warnings 'redefine';

my @warnings;
$SIG{__WARN__} = sub { push @warnings, $_[0] };

sub alloc {
    my ($vmid, $name) = @_;

    return $class->alloc_image($storeid, $scfg, $vmid, 'raw', $name, 1024);
}

$ontap = FakeOntap->new();
for my $c (
    ['vm-101-disk-0', 'another VM\'s disk'],
    ['vm-1000-disk-0', 'a VMID that only starts like it'],
    ['vm-10-disk-0', 'a VMID it starts with'],
    ['base-100-disk-0', 'a template name'],
    ['vm-101-cloudinit', 'another VM\'s cloud-init drive'],
    ['vm-101-state-s1', 'another VM\'s RAM state'],
    ['vm-101-fleece-0', 'another VM\'s fleecing image'],
) {
    my ($name, $what) = @$c;
    eval { alloc(100, $name) };
    is($@, "illegal name '$name' - should be 'vm-100-*'\n", "VMID mismatch refused: $what");
}
eval { alloc(100, 'vm-100-foo') };
is($@, "invalid namespace name 'vm-100-foo'\n", 'unknown kind of name refused');
eval { $class->alloc_image($storeid, $scfg, 100, 'qcow2', undef, 1024) };
like($@, qr/^unsupported format 'qcow2'/, 'only raw');
is(scalar($ontap->calls_of('create_volume')), 0, 'nothing created for a refused name');

is(alloc(100, 'vm-100-disk-5'), 'vm-100-disk-5', 'explicit disk name honoured');
ok($ontap->vol('p1_vm_100_disk_5'), '... as p1_vm_100_disk_5');
is(alloc(100, 'vm-100-fleece-2'), 'vm-100-fleece-2', 'fleecing name honoured');
ok($ontap->vol('p1_vm_100_fleece_2'), '... as p1_vm_100_fleece_2');
is(alloc(100, undef), 'vm-100-disk-0', 'no name: the first free disk');
is(alloc(100, undef), 'vm-100-disk-1', '... then the next');

# a template's disk index is taken too, a volume of another prefix is not
$ontap->add_volume('p1_base_100_disk_2');
$ontap->add_volume('p2_vm_100_disk_3');
$ontap->add_volume('vm_100_disk_4');
is(alloc(100, undef), 'vm-100-disk-3', 'template index skipped, other prefixes ignored');

# -- the round trip: allocate, list, find the volume again --------------------------

$ontap = FakeOntap->new();
is(alloc(100, undef), 'vm-100-disk-0', 'disk of VM 100');
is($class->create_base($storeid, $scfg, 'vm-100-disk-0'), 'base-100-disk-0', 'made a template');
my $clone = $class->clone_image($scfg, $storeid, 'base-100-disk-0', 101);
is($clone, 'base-100-disk-0/vm-101-disk-0', 'linked clone: compound name');
is(alloc(101, undef), 'vm-101-disk-1', 'second disk of VM 101');
is(alloc(101, 'vm-101-cloudinit'), 'vm-101-cloudinit', 'cloud-init drive');
is(alloc(101, 'vm-101-state-before-update'), 'vm-101-state-before-update', 'RAM state');
is(alloc(101, 'vm-101-fleece-0'), 'vm-101-fleece-0', 'fleecing image');

# another storage on the same SVM, without prefix, and one with another
$ontap->add_volume($_) for qw(vm_101_disk_7 p2_vm_101_disk_8);
for my $v (qw(vm_101_disk_7 p2_vm_101_disk_8)) {
    $ontap->create_namespace($v, $v, 4096);
}

my $list = $class->list_images($storeid, $scfg, undef, undef, {});
is_deeply([sort map { $_->{volid} } @$list], [sort map { "$storeid:$_" } (
    'base-100-disk-0',
    'base-100-disk-0/vm-101-disk-0',
    'vm-101-disk-1',
    'vm-101-cloudinit',
    'vm-101-state-before_update',
    'vm-101-fleece-0',
)], 'every kind listed, nothing of the other storages');

for my $img (@$list) {
    my ($sid, $volname) = PVE::Storage::parse_volume_id($img->{volid});
    my (undef, $name, $vmid) = $class->parse_volname($volname);
    is($vmid, $img->{vmid}, "$volname: listed with its VMID");
    my $vol = $to_ontap->($name, 'p1_');
    ok($ontap->vol($vol), "$volname: ONTAP volume '$vol' found again");
    ok(defined($ontap->get_namespace_by_name("/vol/$vol/$vol"))
        || @{ $ontap->list_namespaces("/vol/$vol/*") },
        "$volname: and its namespace");
}

is_deeply([sort map { $_->{name} } @{ $class->list_images($storeid, $scfg, 100, undef, {}) }],
    ['base-100-disk-0'], 'VMID filter: VM 100');
is(scalar(@{ $class->list_images($storeid, $scfg, 101, undef, {}) }), 5, 'VMID filter: VM 101');
is_deeply(
    [map { $_->{volid} }
        @{ $class->list_images($storeid, $scfg, undef, ["$storeid:vm-101-cloudinit"], {}) }],
    ["$storeid:vm-101-cloudinit"], 'volume list filter',
);

my $nsless = { %$scfg, storage_prefix => '' };
is_deeply([sort map { $_->{name} } @{ $class->list_images('other', $nsless, undef, undef, {}) }],
    ['vm-101-disk-7'], 'the prefix-less storage sees only its own');

is_deeply(\@warnings, [], 'no warning');

done_testing();
