#!/usr/bin/perl

# A task stopped (the GUI's Stop, Ctrl-C) once its new disk is complete on
# ONTAP, mapped and in the VM's consistency group, but before PVE has its
# name: while the disk's own snapshot schedule is cleared, or while the node
# is made to see the namespace. The allocation, or the clone, fails with the
# abort, in PVE's words, and leaves nothing behind: the volume leaves the CG
# and goes. A failure there that is no abort is only warned about, as
# before. Runs against an in-memory ONTAP (t/lib/FakeOntap.pm); nothing
# touches ONTAP, a device or /etc/pve.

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

use File::Path qw(make_path);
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
my $storeid = 'ontaptest';
my $scfg = {
    type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve',
    storage_prefix => 'p1_', ontap_portal => '10.1.0.1',
};
my $CG = 'p1_pve_cg_vm_100';
my $tmp = File::Temp::tempdir(CLEANUP => 1);
$PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = "$tmp/sys";
$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$tmp/run";
make_path("$tmp/sys/class/nvme", "$tmp/run");

# where the task is stopped: the snapshot schedule ('schedule'), making the
# namespace show up ('rescan'), the pause in it ('pause'); $fail: a failure
# of the schedule that is no abort; $second: a second abort (each Stop sends
# one), armed on an ONTAP call when the first one comes; $pause_abort: one
# more, in a pause of the rollback
my ($ontap, $where, $words, $fail, $second, $pause_abort);
no warnings 'redefine';
# the VM's lock is had at once, but for the second one ('lockwait'): the
# task is stopped while PVE waits for it, which PVE says in its own words
my $locks = 0;
local *PVE::Cluster::cfs_lock_domain = sub {
    if (($where // '') eq 'lockwait' && ++$locks == 2) {
        $@ = "cfs-lock 'domain-$_[0]' error: $words\n";
        return undef;
    }
    return NoPmxcfs::run_locked(@_);
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
my $headroom = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom;
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::find_free_diskname = sub { 'vm-100-disk-1' };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { 'nqn.host1' };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_auth = sub { {} };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_ensure_connected = sub { () };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub { };
my $schedule = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_apply_snapshot_schedule;
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_apply_snapshot_schedule = sub {
    die $fail if $fail;
    die "$words\n" if ($where // '') eq 'schedule';
    return $schedule->(@_);
};
my $rescan = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan;
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan = sub {
    if (($where // '') eq 'rescan') {
        $ontap->fail(@$second) if $second;
        die "$words\n";
    }
    return $rescan->(@_);
};
# the pause while the namespace shows up: stopped once
local *Time::HiRes::sleep = sub {
    if (($where // '') eq 'pause' || $pause_abort) {
        ($where, $pause_abort) = ($where eq 'pause' ? undef : $where, 0);
        die "$words\n";
    }
    $NOW += $_[0] if defined($NOW);
};
use warnings 'redefine';

my $warnings = '';
$SIG{__WARN__} = sub { $warnings .= $_[0] };

# VM 100 with disk 0 in its CG: the new disk joins it
sub setup {
    $ontap = FakeOntap->new(namespaces => 1);
    $ontap->add_volume('p1_vm_100_disk_0');
    $ontap->add_cg($CG, 'p1_vm_100_disk_0');
    ($where, $words, $fail, $locks, $second, $pause_abort) = (undef, undef, undef, 0, undef, 0);
    $warnings = '';
    $NOW = 1_800_000_000;
}

sub members {
    my $cg = $ontap->cg($CG) // return '(no CG)';
    return join(',', @{ $cg->{members} // [] });
}

sub alloc {
    my $r = eval { $P->alloc_image($storeid, $scfg, 100, 'raw', undef, 1024 * 1024) };
    return ($r, $@);
}

# -- nothing stopped ---------------------------------------------------------------

setup();
my ($r, $err) = alloc();
is($r, 'vm-100-disk-1', 'allocated') or diag($err);
is(members(), 'p1_vm_100_disk_0,p1_vm_100_disk_1', '... in the CG');

# -- stopped once the disk is complete ---------------------------------------------

for my $case (
    ['schedule', 'interrupted by signal', 'while its snapshot schedule is cleared'],
    ['rescan', 'received interrupt', 'while the node is made to see it'],
    ['pause', 'received interrupt', 'in the pause while the node is made to see it'],
    ['lockwait', 'interrupted by signal', 'waiting for the VM\'s lock to clear its schedule'],
) {
    my ($at, $w, $what) = @$case;
    setup();
    ($where, $words) = ($at, $w);
    ($r, $err) = alloc();
    like($err, qr/^(?:cfs-lock '[^']*' error: )?\Q$w\E\n\z/,
        "the task stopped $what: the allocation fails with the abort");
    is($r, undef, '... no name for PVE');
    ok(!$ontap->vol('p1_vm_100_disk_1'), '... the volume gone');
    is(members(), 'p1_vm_100_disk_0', '... after leaving the CG');
    is($warnings, '', '... nothing to warn about');
    next if $at ne 'rescan';
    # the name PVE never got: no mark of a new disk is left, which would make
    # a path() of it fail instead of answering with a placeholder
    my $path = eval { $P->path($scfg, 'vm-100-disk-1', $storeid) };
    like($path // $@, qr{^/dev/ontapnvme-unavailable/},
        '... and no mark of a new disk left for path()');
    $warnings = '';
}

# -- a schedule that cannot be cleared: warned about, as before --------------------

setup();
$fail = "ONTAP API error (500) on PATCH /api/storage/volumes/v-2 at https://10.0.0.2:"
    . " internal error\n";
($r, $err) = alloc();
is($r, 'vm-100-disk-1', 'the schedule failing otherwise: allocated') or diag($err);
like($warnings, qr/vm_100_disk_1/, '... the schedule left warned about');
ok($ontap->vol('p1_vm_100_disk_1'), '... the volume kept');

# -- a linked clone: the same ------------------------------------------------------

for my $at ('schedule', 'rescan') {
    setup();
    $ontap->add_volume('p1_base_900_disk_0',
        ns => { uuid => 'ns-base', name => '/vol/p1_base_900_disk_0/p1_vm_900_disk_0' });
    $ontap->put_snapshot('p1_base_900_disk_0', 'pve_base');
    ($where, $words) = ($at, 'interrupted by signal');
    $r = eval { $P->clone_image($scfg, $storeid, 'base-900-disk-0', 100) };
    is($@, "interrupted by signal\n", "a linked clone stopped ($at): fails with the abort");
    ok(!$ontap->vol('p1_vm_100_disk_1'), '... the clone gone');
    is(members(), 'p1_vm_100_disk_0', '... after leaving the CG');
    ok($ontap->vol('p1_base_900_disk_0'), '... the base kept');
}

# -- stopped before the disk is complete --------------------------------------------
#
# Before it joins the VM's CG: the space check, the snapshot autodelete of
# the new volume, the CG's creation, its policy, the membership. ONTAP may
# have done what it was asked when the abort came (a job polled), or not (a
# request cut short). The allocation fails with the abort and leaves nothing.

my $host = 'cannot reach ONTAP API at https://10.0.0.2';
my $cut = ' (the request may still have reached ONTAP: check whether it took effect before'
    . " retrying)\n";
for my $case (
    ['get_aggregate_space', "received interrupt\n", 0, { aggregate => 'aggr1' }, 1,
        'its space checked'],
    ['set_volume_snapshot_autodelete', "$host on PATCH /api/storage/volumes/x: interrupted"
        . " by signal$cut", 0, { snapshot_autodelete => 1 }, 1, 'its snapshot autodelete set'],
    ['create_consistency_group', "received interrupt\n", 1, {}, 0,
        'the CG made for it (ONTAP made it)'],
    ['create_consistency_group', "$host on POST /api/application/consistency-groups:"
        . " interrupted by signal$cut", 0, {}, 0, 'the CG made for it (the request cut short)'],
    ['add_volume_to_consistency_group', "received interrupt\n", 1, {}, 1,
        'it joins the CG (ONTAP added it)'],
    ['add_volume_to_consistency_group', "$host on PATCH /api/application/consistency-groups/x:"
        . " interrupted by signal$cut", 0, {}, 1, 'it joins the CG (the request cut short)'],
    ['set_consistency_group_snapshot_policy', "interrupted by signal\n", 0,
        { snapshot_policy => 'default' }, 1, 'the CG\'s policy set'],
) {
    my ($method, $err, $after, $opt, $with_cg, $what) = @$case;
    setup();
    $ontap->{cgs} = {} if !$with_cg;
    $ontap->{aggr_space} = { total => 1 << 50, used => 0, free => 1 << 50 };
    $ontap->fail($method => $err, after => $after);
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom = $headroom;
    use warnings 'redefine';
    my $r = eval { $P->alloc_image($storeid, { %$scfg, %$opt }, 100, 'raw', undef, 1 << 20) };
    is($@, $err, "the task stopped while $what: the allocation fails with the abort");
    is($r, undef, '... no name for PVE');
    ok(!$ontap->vol('p1_vm_100_disk_1'), '... no volume left');
    is(members(), $with_cg ? 'p1_vm_100_disk_0' : '(no CG)', '... nor in a CG');
}

# the volume's own schedule, set while it is outside the CG (ONTAP refused
# the membership), stopped
setup();
$ontap->fail(add_volume_to_consistency_group => "ONTAP API error (400) on PATCH"
    . " /api/application/consistency-groups/x: not supported\n");
$ontap->fail(set_volume_snapshot_policy => "interrupted by signal\n");
($r, $err) = do {
    my $r = eval {
        $P->alloc_image($storeid, { %$scfg, snapshot_policy => 'default' }, 100, 'raw', undef,
            1 << 20);
    };
    ($r, $@);
};
is($err, "interrupted by signal\n", 'its own schedule set, the task stopped: the allocation'
    . ' fails with the abort');
ok(!$ontap->vol('p1_vm_100_disk_1'), '... no volume left');

# an empty CG an earlier VM of this VMID left behind, adopted: its stale
# snapshots are purged first
for my $case (
    ['list_volumes_create_time', 'the VM\'s volumes are listed'],
    ['list_cg_snapshots', 'its stale snapshots are listed'],
    ['delete_cg_snapshot', 'its stale snapshots are deleted'],
) {
    my ($method, $what) = @$case;
    setup();
    $ontap = FakeOntap->new(namespaces => 1);
    $ontap->add_cg($CG);
    $ontap->put_cg_snapshot($CG, 'pve_snap_OLD');
    $ontap->fail($method => "interrupted by signal\n");
    ($r, $err) = alloc();
    is($err, "interrupted by signal\n", "an empty CG adopted, the task stopped while $what:"
        . ' the allocation fails with the abort');
    ok(!$ontap->vol('p1_vm_100_disk_1'), '... no volume left');
    is(members(), '', '... none in the CG');
}

# -- a second abort while the allocation is rolled back ------------------------------
#
# Each Stop sends one: the rollback is not given up for it.

for my $case (
    [[get_consistency_group => "interrupted by signal\n"], 0, 'in its CG lookup'],
    [[get_namespace_subsystem_map => "interrupted by signal\n"], 0, 'in its first attempt'],
    [[get_namespace_subsystem_map => "interrupted by signal\n"], 1,
        'in its first attempt, and a third in its pause'],
) {
    my ($arm, $pause, $what) = @$case;
    setup();
    ($where, $words, $second, $pause_abort) = ('rescan', 'interrupted by signal', $arm, $pause);
    ($r, $err) = alloc();
    is($err, "interrupted by signal\n", "a second abort $what: the allocation fails with the"
        . ' first');
    ok(!$ontap->vol('p1_vm_100_disk_1'), '... the volume gone');
    is(members(), 'p1_vm_100_disk_0', '... after leaving the CG');
}

# the second abort after ONTAP took the volume out of the CG: the undo, tried
# again, finds it out, and says nothing of a CG that may keep listing it
setup();
($where, $words, $second) = ('rescan', 'interrupted by signal',
    [remove_volume_from_consistency_group => "interrupted by signal\n", after => 1]);
($r, $err) = alloc();
is($err, "interrupted by signal\n", 'a second abort once the volume left the CG: the'
    . ' allocation fails with the first');
ok(!$ontap->vol('p1_vm_100_disk_1'), '... the volume gone');
is(members(), 'p1_vm_100_disk_0', '... out of the CG');
unlike($warnings, qr/may keep listing/, '... and not said to be left in it');

# -- a linked clone stopped before it is complete ------------------------------------

setup();
$ontap->add_volume('p1_base_900_disk_0',
    ns => { uuid => 'ns-base', name => '/vol/p1_base_900_disk_0/p1_vm_900_disk_0' });
$ontap->fail(create_snapshot => "interrupted by signal\n", after => 1);
$r = eval { $P->clone_image($scfg, $storeid, 'base-900-disk-0', 100) };
is($@, "interrupted by signal\n", 'the base\'s clone snapshot taken, the task stopped: the'
    . ' clone fails with the abort');
ok(!$ontap->vol('p1_vm_100_disk_1'), '... no clone made');

setup();
$ontap->add_volume('p1_base_900_disk_0',
    ns => { uuid => 'ns-base', name => '/vol/p1_base_900_disk_0/p1_vm_900_disk_0' });
$ontap->put_snapshot('p1_base_900_disk_0', 'pve_base');
$ontap->fail(add_volume_to_consistency_group => "received interrupt\n", after => 1);
$r = eval { $P->clone_image($scfg, $storeid, 'base-900-disk-0', 100) };
is($@, "received interrupt\n", 'a linked clone joining the CG, the task stopped: fails with'
    . ' the abort');
ok(!$ontap->vol('p1_vm_100_disk_1'), '... the clone gone');
is(members(), 'p1_vm_100_disk_0', '... after leaving the CG');

done_testing();
