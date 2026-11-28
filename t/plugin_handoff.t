#!/usr/bin/perl

# The copy-less handoff (ontapnvme-move) maps the namespace to the target
# storage's subsystem before it reports success: nothing to do when it is
# mapped there already, mapped when it is mapped nowhere, moved over from the
# source storage's subsystem (ONTAP maps a namespace to one subsystem at
# most; this node's old device is given a moment to go, rescanned and said
# when it stays), put back when the new map fails (with a time budget of its own,
# saying what ONTAP shows when that fails too), and refused when mapped to a
# third subsystem or in use on this node, before the FlexVol is renamed, so
# that the VM config still names the disk. A move the lock's budget can no
# longer cover leaves the namespace where it is. Runs against an in-memory
# ONTAP (t/lib/FakeOntap.pm) and, for the budget, a clock of its own; sysfs
# is a tree in a temporary directory; nothing sleeps or touches ONTAP. The
# disk leaves its consistency group just before the rename, which keeps the
# time a write needs (the detach is sent as a clean-up's write, so that an
# ONTAP slow to answer the lookups before does not get every handoff of a
# CG member refused); when either fails, ONTAP is asked what was done, and a
# disk renamed by neither goes back to its CG (with a schedule of its own
# when that fails too), or the error says the rename is done. One ONTAP may
# still rename stays out of it, with that schedule, and a detach ONTAP may
# still carry out (a reply cut off, a job not read) is said to be one,
# whatever ONTAP shows. A CG detach ONTAP refuses is warned about; one whose
# outcome is unknown fails. The volume move to the target's aggregate is
# requested only when ONTAP shows none under way and the volume elsewhere: a
# run again after a failure (the VM config write) does not ask for the move
# its first run started, nor report the data as left on the source
# aggregate, and says what to run on ONTAP when that move is paused or waits
# for its cutover; nor is the move asked for once the lock's alarm cut the
# lookup short. A handoff that ran out of time goes on by itself in a lock
# period of its own, up to three: the tests of what one period does run with
# a single one.

use strict;
use warnings;

our $NOW;
our @SLEPT;
BEGIN {
    *CORE::GLOBAL::time = sub () { return $main::NOW // CORE::time() };
    *CORE::GLOBAL::sleep = sub (;$) {
        push @main::SLEPT, $_[0];
        $main::NOW += $_[0] if defined($main::NOW);
        return $_[0];
    };
}

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use File::Path qw(make_path remove_tree);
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
# one lock period, unless a test says otherwise (see "lock periods" below)
$PVE::Storage::Custom::OntapNvmeTcpPlugin::HANDOFF_PERIODS = 1;
my $tmp = File::Temp::tempdir(CLEANUP => 1);
my $sys = "$tmp/sys";
$PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = $sys;
$PVE::Storage::Custom::OntapNvmeTcpPlugin::PROC = "$tmp/proc";

my ($ontap, $clock, $on_sleep) = (undef, 1000);
# the per-VM lock as the plugin takes it, with the budget it sets
my $real_cg_lock = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock;
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock = sub { return $_[2]->() };
local *Time::HiRes::time = sub { return $clock };
local *Time::HiRes::sleep = sub { $clock += $_[0]; $on_sleep->() if $on_sleep; return $_[0] };
# the plugin's wall-clock pauses (_pause) through the sleep() mocked above
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { sleep($_[0]) };
use warnings 'redefine';

my $src = { type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve',
    storage_prefix => 'p1_' };

sub setup {
    my (@maps) = @_;

    remove_tree($sys, "$tmp/proc");
    make_path("$sys/class/block", "$tmp/proc/self");
    $ontap = FakeOntap->new();
    $ontap->add_volume('p1_vm_100_disk_0');
    $ontap->create_namespace('p1_vm_100_disk_0', 'p1_vm_100_disk_0', 4096);
    $ontap->vol('p1_vm_100_disk_0')->{ns}{maps} = [@maps];
    $ontap->add_cg('p1_pve_cg_vm_100', 'p1_vm_100_disk_0');
    $on_sleep = undef;
}

sub handoff {
    my ($dst_subsystem, %more) = @_;

    my $dst = { %$src, storage_prefix => 'p2_', subsystem => $dst_subsystem, %more };
    my $warn = '';
    local $SIG{__WARN__} = sub { $warn .= $_[0] };
    my $res = eval { $P->ontap_handoff_volume('st1', $src, 'st2', $dst, 'vm-100-disk-0', 0) };
    return ($@, $res, $warn);
}

sub maps { return $ontap->vol('p2_vm_100_disk_0')->{ns}{maps} }

# refused before anything changed: the volume keeps its name, its map and
# its CG
sub untouched {
    my ($what, @maps) = @_;

    my $v = $ontap->vol('p1_vm_100_disk_0');
    ok($v && !$ontap->vol('p2_vm_100_disk_0'), "$what: the volume keeps its name");
    is_deeply($v ? $v->{ns}{maps} : undef, [@maps], "$what: its map stays");
    is_deeply($ontap->cg('p1_pve_cg_vm_100') ? $ontap->cg('p1_pve_cg_vm_100')->{members} : undef,
        ['p1_vm_100_disk_0'], "$what: so does its CG");
    is(scalar($ontap->calls_of('set_volume_name')), 0, "$what: nothing renamed");
}

# what a failure past the rename adds
my $past_rename = "ONTAP has already renamed 'p1_vm_100_disk_0' to 'p2_vm_100_disk_0' and"
    . " taken it out of the consistency group of storage 'st1', while VM 100's config still"
    . " names 'st1:vm-100-disk-0': fix the cause, then run the same handoff again"
    . " (ontapnvme-move), which finishes it\n";

setup('pve');
my ($err, $res) = handoff('pve');
ok(!$err, 'one subsystem for both storages') or diag($err);
is_deeply(maps(), ['pve'], '... the map stays');
is($res->{remapped_from}, undef, '... nothing moved');
is(scalar($ontap->calls_of('map_namespace_to_subsystem')), 0, '... nothing mapped');
is($res->{subsystem}, 'pve', '... the target\'s subsystem reported');

setup('pve');
($err, $res) = handoff('gold');
ok(!$err, 'another subsystem for the target') or diag($err);
is_deeply(maps(), ['gold'], '... the namespace is mapped to it');
is($res->{remapped_from}, 'pve', '... moved from the source\'s');
is_deeply([map { (split(/ /))[0] } grep { /^(?:un)?map_namespace/ } @{$ontap->{calls}}],
    ['unmap_namespace_from_subsystem', 'map_namespace_to_subsystem'], '... unmapped first');

# this node's old device is given a moment to go
setup('pve');
my $uuid = $ontap->vol('p1_vm_100_disk_0')->{ns}{uuid};
make_path("$sys/class/block/nvme0n1");
PVE::Tools::file_set_contents("$sys/class/block/nvme0n1/uuid", "$uuid\n");
my $sleeps = 0;
$on_sleep = sub { remove_tree("$sys/class/block/nvme0n1") if ++$sleeps == 2 };
($err, $res) = handoff('gold');
ok(!$err, 'device here, unused') or diag($err);
is($sleeps, 2, '... waited for it to go');
is_deeply(maps(), ['gold'], '... then mapped');

# ... and when it stays (a change notification lost): its controllers are
# asked to rescan once, after a second, and it is said
setup('pve');
$uuid = $ontap->vol('p1_vm_100_disk_0')->{ns}{uuid};
make_path("$sys/class/block/nvme0n1", "$sys/class/nvme-subsystem/nvme-subsys0/nvme0",
    "$sys/class/nvme/nvme0");
PVE::Tools::file_set_contents("$sys/class/block/nvme0n1/uuid", "$uuid\n");
symlink('../../nvme-subsystem/nvme-subsys0', "$sys/class/block/nvme0n1/device");
PVE::Tools::file_set_contents("$sys/class/nvme/nvme0/state", "live\n");
my @cmds;
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub {
        push @cmds, join(' ', @{ $_[0] });
    };
    my $start = $clock;
    ($err, $res, my $warn) = handoff('gold');
    ok(!$err, 'device here, stays') or diag($err);
    is_deeply(\@cmds, ['nvme ns-rescan /dev/nvme0'], '... its controller asked to rescan, once');
    is($clock - $start, 5, '... waited for 5 s in all');
    is($warn, "this node still shows namespace '/vol/p2_vm_100_disk_0/p1_vm_100_disk_0' as"
        . " /dev/nvme0n1 through subsystem 'pve', which it was unmapped from: its device"
        . " through subsystem 'gold' appears only once that one is gone and 'gold' is"
        . " rescanned, which the next activation of the disk on this node does (or run"
        . " 'nvme ns-rescan /dev/nvme0')\n", '... and said');
    is_deeply(maps(), ['gold'], '... mapped all the same');
}

# without native multipath (nvme_core.multipath=N), a device per path, each
# dropped only by its own controller's rescan: every controller of the
# subsystem is asked, once
setup('pve');
$uuid = $ontap->vol('p1_vm_100_disk_0')->{ns}{uuid};
my $PVE_NQN = 'nqn.1992-08.com.netapp:sn.aaa:subsystem.pve';
for my $i (0, 1) {
    make_path("$sys/class/block/nvme${i}n1", "$sys/class/nvme/nvme$i");
    PVE::Tools::file_set_contents("$sys/class/block/nvme${i}n1/uuid", "$uuid\n");
    symlink("../../nvme/nvme$i", "$sys/class/block/nvme${i}n1/device");
    PVE::Tools::file_set_contents("$sys/class/nvme/nvme$i/$_->[0]", "$_->[1]\n")
        for [state => 'live'], [transport => 'tcp'], [subsysnqn => $PVE_NQN];
}
@cmds = ();
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub {
        my $line = join(' ', @{ $_[0] });
        push @cmds, $line;
        remove_tree("$sys/class/block/${1}n1") if $line =~ m{^nvme ns-rescan /dev/(nvme[01])$};
    };
    ($err, $res, my $warn) = handoff('gold');
    ok(!$err, 'multipath=N, a device per path') or diag($err);
    is_deeply([sort @cmds], ['nvme ns-rescan /dev/nvme0', 'nvme ns-rescan /dev/nvme1'],
        '... every controller of the subsystem asked to rescan, once');
    is($warn, '', '... both gone');
    is_deeply(maps(), ['gold'], '... then mapped');
}

# mapped nowhere: an interrupted run
setup();
($err, $res) = handoff('gold');
ok(!$err, 'mapped nowhere') or diag($err);
is_deeply(maps(), ['gold'], '... mapped');
is($res->{remapped_from}, undef, '... from nowhere');

# a third subsystem: left alone, and the disk as it was
setup('silver');
($err) = handoff('gold');
is($err, "namespace '/vol/p1_vm_100_disk_0/p1_vm_100_disk_0' is mapped to subsystem 'silver',"
    . " neither the source storage's ('pve') nor the target's ('gold'): map it to 'gold' on"
    . " ONTAP, then run the handoff again\n", 'mapped to a third subsystem: refused');
untouched('third subsystem', 'silver');
$ontap->vol('p1_vm_100_disk_0')->{ns}{maps} = [];
($err, $res) = handoff('gold');
ok(!$err, '... and a re-run once fixed hands it off') or diag($err);
is_deeply(maps(), ['gold'], '... mapped');

# interrupted past the rename: a re-run finishes, and checks the map again
setup('pve');
$ontap->set_volume_name($ontap->vol('p1_vm_100_disk_0')->{uuid}, 'p2_vm_100_disk_0');
$ontap->vol('p2_vm_100_disk_0')->{ns}{maps} = ['silver'];
($err) = handoff('gold');
is($err, "namespace '/vol/p2_vm_100_disk_0/p1_vm_100_disk_0' is mapped to subsystem 'silver',"
    . " neither the source storage's ('pve') nor the target's ('gold'): map it to 'gold' on"
    . " ONTAP, then run the handoff again\n$past_rename",
    'resumed, mapped to a third subsystem: refused, saying the rename is done');
is_deeply(maps(), ['silver'], '... untouched');
$ontap->vol('p2_vm_100_disk_0')->{ns}{maps} = ['pve'];
($err, $res) = handoff('gold');
ok(!$err, '... and a re-run once fixed finishes') or diag($err);
is_deeply(maps(), ['gold'], '... mapped');
is($res->{remapped_from}, 'pve', '... moved from the source\'s');

# the new map fails: back to the source's
setup('pve');
$ontap->fail('map_namespace_to_subsystem', "ONTAP API error (500) on POST x: oops\n");
($err) = handoff('gold');
is($err, "cannot map namespace '/vol/p2_vm_100_disk_0/p1_vm_100_disk_0' to subsystem 'gold' of"
    . " the target storage: ONTAP API error (500) on POST x: oops\n$past_rename",
    'new map fails: said, with the rename done and how to finish');
is_deeply(maps(), ['pve'], '... mapped back to the source\'s');
($err, $res) = handoff('gold');
ok(!$err, '... and a re-run finishes') or diag($err);
is_deeply(maps(), ['gold'], '... mapped');

# the target subsystem does not exist
setup('pve');
$ontap->{no_subsystem}{gold} = 1;
($err) = handoff('gold');
is($err, "subsystem 'gold' of the target storage not found on ONTAP\n", 'no such subsystem');
untouched('no such subsystem', 'pve');

# in use on this node: not pulled
setup('pve');
$uuid = $ontap->vol('p1_vm_100_disk_0')->{ns}{uuid};
make_path("$sys/class/block/nvme0n1", "$tmp/proc/4242/fd");
PVE::Tools::file_set_contents("$sys/class/block/nvme0n1/uuid", "$uuid\n");
PVE::Tools::file_set_contents("$tmp/proc/4242/comm", "kvm\n");
symlink('/dev/nvme0n1', "$tmp/proc/4242/fd/9");
($err) = handoff('gold');
like($err, qr/^volume 'vm-100-disk-0' is in use on this node: nvme0n1 is open in kvm\[4242\]/,
    'in use here: refused');
unlike($err, qr/already renamed/, '... before the rename');
untouched('in use', 'pve');

# -- the lock's time budget ------------------------------------------------------------

# Run $code under a lock budget of $secs seconds, with the subsystem map
# writes refused as the client refuses a write (less than its floor left)
# and taking $took->{method} seconds each; @left: what each was sent with.
my @left;
sub under_budget {
    my ($secs, $took, $code) = @_;

    local $NOW = 1_800_000_000;
    local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END = $NOW + $secs;
    @left = ();
    my $budgeted = sub {
        my ($method, $orig, @args) = @_;
        my $left = $PVE::Storage::OntapNvmeTcp::Api::LOCK_END - time();
        die "ONTAP time budget exhausted, POST /api/protocols/nvme/subsystem-maps not sent\n"
            if $left < PVE::Storage::OntapNvmeTcp::Api::write_floor();
        push @left, "$method $left";
        $NOW += $took->{$method} // 0;
        return $orig->(@args);
    };
    no warnings 'redefine';
    my $unmap = \&FakeOntap::unmap_namespace_from_subsystem;
    my $map = \&FakeOntap::map_namespace_to_subsystem;
    local *FakeOntap::unmap_namespace_from_subsystem = sub {
        $budgeted->('unmap_namespace_from_subsystem', $unmap, @_);
    };
    local *FakeOntap::map_namespace_to_subsystem = sub {
        $budgeted->('map_namespace_to_subsystem', $map, @_);
    };

    return $code->();
}

my $ns_name = '/vol/p2_vm_100_disk_0/p1_vm_100_disk_0';

# the disks of these runs are in no CG: the rename needs no detach before it
# (which is not started without the time for both writes)
sub setup_no_cg {
    setup(@_);
    $ontap->cg('p1_pve_cg_vm_100')->{members} = [];
}

# not enough left for the unmap, the wait for the device and the map
setup_no_cg('pve');
($err) = under_budget(22, {}, sub { handoff('gold') });
is($err, "ONTAP time budget exhausted: not enough time left to move namespace '$ns_name' from"
    . " subsystem 'pve' to 'gold' (the steps before took most of it); it stays mapped where it"
    . " is\n$past_rename", 'budget too short for the move: refused before the unmap');
is_deeply(maps(), ['pve'], '... still mapped to the source\'s subsystem');
is(scalar($ontap->calls_of('unmap_namespace_from_subsystem')), 0, '... nothing unmapped');
($err, $res) = under_budget(38, {}, sub { handoff('gold') });
ok(!$err, '... a re-run, with a budget of its own, finishes') or diag($err);
is_deeply(maps(), ['gold'], '... mapped');

# a slow unmap spends what the map needed: mapped back, with a budget of its own
setup_no_cg('pve');
my $warn;
($err, undef, $warn) = under_budget(24, { unmap_namespace_from_subsystem => 9 },
    sub { handoff('gold') });
is($err, "cannot map namespace '$ns_name' to subsystem 'gold' of the target storage: ONTAP"
    . " time budget exhausted, POST /api/protocols/nvme/subsystem-maps not sent\n$past_rename",
    'map refused for the budget: said, with how to finish');
is_deeply(maps(), ['pve'], '... mapped back to the source\'s subsystem');
is_deeply(\@left, ['unmap_namespace_from_subsystem 24', 'map_namespace_to_subsystem 20'],
    '... the map back sent with a budget of its own');
is($warn, '', '... nothing else to say');

# the map's answer is lost after ONTAP did it: the map back is refused, and
# the namespace said to be mapped to the target after all
setup('pve');
$ontap->fail('map_namespace_to_subsystem', "cannot reach ONTAP API at https://10.0.0.2 on POST"
    . " /api/protocols/nvme/subsystem-maps: read timeout (the request may still have reached"
    . " ONTAP)\n", after => 1);
($err, undef, $warn) = handoff('gold');
like($err, qr/^\Qcannot map namespace '$ns_name' to subsystem 'gold' of the target storage:\E
    \Q cannot reach ONTAP API\E/x, 'map answered too late: said');
is($warn, "could not map namespace '$ns_name' back to subsystem 'pve' either (ONTAP API error"
    . " (409) on POST /api/protocols/nvme/subsystem-maps: namespace already mapped): it is"
    . " mapped to subsystem 'gold' after all (ONTAP did the map, but its answer did not"
    . " arrive); the same handoff run again finishes it\n", '... with where it is mapped');
is_deeply(maps(), ['gold'], '... mapped to the target\'s subsystem');
($err, $res) = handoff('gold');
ok(!$err, '... a re-run finishes') or diag($err);
is($res->{remapped_from}, undef, '... with nothing left to map');

# both maps fail: mapped nowhere, or not known, as ONTAP says
for my $case (['nowhere', 'it is mapped to no subsystem, so no node sees the disk'],
    ['unknown', 'whether it is mapped to any subsystem is unknown (its maps cannot be read:'
        . ' ONTAP API error (503) on GET /api/protocols/nvme/subsystem-maps: busy)'])
{
    my ($what, $state) = @$case;
    setup('pve');
    my $calls = 0;
    no warnings 'redefine';
    local *FakeOntap::map_namespace_to_subsystem = sub {
        my ($self) = @_;
        $self->fail('get_namespace_subsystem_map', "ONTAP API error (503) on GET"
            . " /api/protocols/nvme/subsystem-maps: busy\n")
            if ++$calls == 2 && $what eq 'unknown';
        die "ONTAP API error (500) on POST /api/protocols/nvme/subsystem-maps: oops\n";
    };
    use warnings 'redefine';
    ($err, undef, $warn) = handoff('gold');
    like($err, qr/^\Qcannot map namespace '$ns_name' to subsystem 'gold'\E/,
        "both maps fail, $what: said");
    is($warn, "could not map namespace '$ns_name' back to subsystem 'pve' either (ONTAP API"
        . " error (500) on POST /api/protocols/nvme/subsystem-maps: oops): $state; the same"
        . " handoff run again finishes it\n", '... with what ONTAP shows');
}

# -- the detach from the CG and the rename ----------------------------------------------

# refused before anything changed, the rename tried: the volume keeps its
# name, its map and its CG
sub not_renamed {
    my ($what, @maps) = @_;

    ok($ontap->vol('p1_vm_100_disk_0') && !$ontap->vol('p2_vm_100_disk_0'),
        "$what: the volume keeps its name");
    is_deeply($ontap->vol('p1_vm_100_disk_0')->{ns}{maps}, [@maps], "$what: its map stays");
    is_deeply($ontap->cg('p1_pve_cg_vm_100')->{members}, ['p1_vm_100_disk_0'],
        "$what: it is in its CG");
}

# the rename refused once the disk left its CG: put back
setup('pve');
my $rename_err = "ONTAP API error (500) on PATCH /api/storage/volumes/v-1: oops\n";
$ontap->fail('set_volume_name', $rename_err);
($err) = handoff('gold');
is($err, $rename_err . "'p1_vm_100_disk_0' was not renamed, and is back in its consistency"
    . " group\n", 'rename refused: said, the disk back in its CG');
not_renamed('rename refused', 'pve');
($err, $res) = handoff('gold');
ok(!$err, '... a re-run hands it off') or diag($err);
is_deeply(maps(), ['gold'], '... mapped');
is_deeply($ontap->cg('p2_pve_cg_vm_100')->{members}, ['p2_vm_100_disk_0'],
    '... in the target\'s CG');

# ... and putting it back fails too: a schedule of its own meanwhile
setup('pve');
{
    local $src->{snapshot_policy} = 'hourly';
    $ontap->fail('set_volume_name', $rename_err);
    $ontap->fail('add_volume_to_consistency_group',
        "ONTAP API error (500) on PATCH /api/application/consistency-groups/c-1: busy\n");
    ($err) = handoff('gold');
    is($err, $rename_err . "'p1_vm_100_disk_0' was not renamed, but is out of the consistency"
        . " group of storage 'st1' (adding it back failed: ONTAP API error (500) on PATCH"
        . " /api/application/consistency-groups/c-1: busy): the VM's consistency-group"
        . " snapshots leave it out, and it has snapshot policy 'hourly' of its own meanwhile,"
        . " until the same handoff run again (ontapnvme-move) finishes it\n",
        '... adding it back fails too: said, with what it has');
    is($ontap->vol('p1_vm_100_disk_0')->{policy}, 'hourly', '... its own schedule given');
    ($err) = handoff('gold');
    ok(!$err, '... a re-run hands it off') or diag($err);
    is($ontap->vol('p2_vm_100_disk_0')->{policy}, 'none', '... the CG\'s schedule its own');
}

# the rename's answer lost after ONTAP did it: past the rename
setup('pve');
$ontap->fail('set_volume_name', "cannot reach ONTAP API at https://10.0.0.2 on PATCH"
    . " /api/storage/volumes/v-1: read timeout (the request may still have reached ONTAP)\n",
    after => 1);
($err) = handoff('gold');
like($err, qr/^cannot reach ONTAP API .*\n\Q$past_rename\E\z/,
    'rename answered too late: said, with the rename done and how to finish');
is(scalar($ontap->calls_of('add_volume_to_consistency_group')), 0, '... nothing put back');
($err) = handoff('gold');
ok(!$err, '... a re-run finishes') or diag($err);

# a disk in no CG: nothing to put back
setup('pve');
$ontap->cg('p1_pve_cg_vm_100')->{members} = [];
$ontap->fail('set_volume_name', $rename_err);
($err) = handoff('gold');
is($err, $rename_err . "'p1_vm_100_disk_0' was not renamed; nothing was changed\n",
    'a disk in no CG, rename refused: said');
is(scalar($ontap->calls_of('remove_volume_from_consistency_group')
    + $ontap->calls_of('add_volume_to_consistency_group')), 0, '... its CG left alone');

# ONTAP refuses the detach (before 9.12.1): warned, the disk renamed in its CG
setup('pve');
$ontap->fail('remove_volume_from_consistency_group',
    "ONTAP API error (400) on PATCH /api/application/consistency-groups/c-1: no\n");
($err, $res, $warn) = handoff('pve');
ok(!$err, 'detach refused by ONTAP: handed off') or diag($err);
like($warn, qr/^\Qfailed to remove p1_vm_100_disk_0 from CG (ONTAP 9.12.1+ required to modify\E
    \Q CG membership): ONTAP API error (400)\E/x, '... warned');

# a failed job is ONTAP's refusal too, without the version hint
my $wwarn = '';
{
    local $SIG{__WARN__} = sub { $wwarn .= $_[0] };
    setup('pve');
    $ontap->fail('remove_volume_from_consistency_group', "ONTAP job j-1 (PATCH"
        . " /api/application/consistency-groups/c-1) failed: volume busy (code 1)\n");
    is($P->can('_detach_from_cg')->($ontap, 100, 'p1_vm_100_disk_0', 'p1_'), undef,
        'a failed detach job: nothing left');
}
like($wwarn, qr/^failed to remove p1_vm_100_disk_0 from CG: ONTAP job j-1 /, '... warned');

# an outcome that is unknown: dies, whatever the caller
for my $case (['not sent for the budget', "ONTAP time budget exhausted, PATCH"
    . " /api/application/consistency-groups/c-1 not sent\n"],
    ['its job outlived the budget', "ONTAP job j-1 (PATCH"
    . " /api/application/consistency-groups/c-1) timed out: still 'running' after waiting"
    . " 21s; ONTAP may still complete it\n"],
    ['no answer', "cannot reach ONTAP API at https://10.0.0.2 on PATCH"
    . " /api/application/consistency-groups/c-1: read timeout (the request may still have"
    . " reached ONTAP)\n"])
{
    my ($what, $e) = @$case;
    setup('pve');
    $ontap->fail('remove_volume_from_consistency_group', $e);
    eval { $P->can('_detach_from_cg')->($ontap, 100, 'p1_vm_100_disk_0', 'p1_') };
    is($@, $e, "detach, $what: dies");
}

# Run $code under a lock budget of $secs seconds, with the CG detach and the
# rename refused as the client refuses a write (less than its floor left),
# the detach's job taking $detach_secs seconds, timing out when that is not
# left (ONTAP still completes it)
sub detach_budget {
    my ($secs, $detach_secs, $code) = @_;

    local $NOW = 1_800_000_000;
    local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END = $NOW + $secs;
    @left = ();
    my $sent = sub {
        my ($what) = @_;
        my $left = $PVE::Storage::OntapNvmeTcp::Api::LOCK_END - time();
        die "ONTAP time budget exhausted, $what not sent\n"
            if $left < PVE::Storage::OntapNvmeTcp::Api::write_floor();
        push @left, "$what $left";
        return $left;
    };
    no warnings 'redefine';
    my $remove = \&FakeOntap::remove_volume_from_consistency_group;
    my $rename = \&FakeOntap::set_volume_name;
    local *FakeOntap::remove_volume_from_consistency_group = sub {
        my $left = $sent->('PATCH /api/application/consistency-groups/c-1');
        my $res = $remove->(@_);
        if ($detach_secs >= $left) {
            $NOW += $left - 1;
            die "ONTAP job j-1 (PATCH /api/application/consistency-groups/c-1) timed out:"
                . " still 'running' after waiting " . ($left - 1) . "s; ONTAP may still"
                . " complete it\n";
        }
        $NOW += $detach_secs;
        return $res;
    };
    local *FakeOntap::set_volume_name = sub {
        $sent->('PATCH /api/storage/volumes/v-1');
        return $rename->(@_);
    };

    return $code->();
}

# a CG job that runs long: it gets the lock's budget less what the rename
# needs, which keeps that
setup('pve');
($err, $res) = detach_budget(38, 10, sub { handoff('gold') });
ok(!$err, 'a slow detach that ends in its budget: handed off') or diag($err);
is_deeply(\@left, ['PATCH /api/application/consistency-groups/c-1 22',
    'PATCH /api/storage/volumes/v-1 28'], '... the rename sent with the time a write needs');

# ... one that does not: no rename sent, the disk put back in its CG
setup('pve');
($err) = detach_budget(38, 30, sub { handoff('gold') });
is($err, "ONTAP job j-1 (PATCH /api/application/consistency-groups/c-1) timed out: still"
    . " 'running' after waiting 21s; ONTAP may still complete it\n'p1_vm_100_disk_0' was not"
    . " renamed, and is back in its consistency group\n",
    'a detach job that outlives its budget: said, the disk put back');
is(scalar($ontap->calls_of('set_volume_name')), 0, '... no rename sent');
not_renamed('detach job timed out', 'pve');

# ... one whose job ONTAP has not finished yet: it may still leave its CG
setup('pve');
{
    no warnings 'redefine';
    local *FakeOntap::remove_volume_from_consistency_group = sub {
        die "ONTAP job j-1 (PATCH /api/application/consistency-groups/c-1) timed out: still"
            . " 'running' after waiting 21s; ONTAP may still complete it\n";
    };
    use warnings 'redefine';
    ($err) = handoff('gold');
}
like($err, qr/\n\Q'p1_vm_100_disk_0' was not renamed and is still in its consistency group,\E
    \Q but ONTAP may still take it out: if it then shows it out of the consistency group of\E
    \Q storage 'st1', the same handoff run again (ontapnvme-move) finishes it\E\n\z/x,
    'a detach job still running: said that it may still leave its CG');
not_renamed('detach job still running', 'pve');

# ... a detach whose reply was cut off after ONTAP accepted it: no status,
# no failed job, so ONTAP may still take the disk out
setup('pve');
{
    no warnings 'redefine';
    local *FakeOntap::remove_volume_from_consistency_group = sub {
        die "cannot reach ONTAP API at https://10.0.0.2 on PATCH"
            . " /api/application/consistency-groups/c-1: connection lost while reading the"
            . " reply: read failed (ONTAP had answered HTTP 202: the request was accepted and"
            . " may have taken effect, check whether it did before retrying)\n";
    };
    use warnings 'redefine';
    ($err) = handoff('gold');
}
like($err, qr/\n\Q'p1_vm_100_disk_0' was not renamed and is still in its consistency group,\E
    \Q but ONTAP may still take it out: if it then shows it out of the consistency group of\E
    \Q storage 'st1', the same handoff run again (ontapnvme-move) finishes it\E\n\z/x,
    'a detach whose accepted reply was cut off: said that it may still leave its CG');
not_renamed('detach reply cut off', 'pve');

# ... one ONTAP accepted, whose job an SVM-scoped account cannot read (the
# client then returns the 202 as a success), and a rename ONTAP refuses
setup('pve');
$ontap->fail('set_volume_name', $rename_err);
{
    no warnings 'redefine';
    local *FakeOntap::remove_volume_from_consistency_group = sub {
        return { job => { uuid => 'j-1' } };
    };
    use warnings 'redefine';
    ($err) = handoff('gold');
}
is($err, $rename_err . "'p1_vm_100_disk_0' was not renamed and is still in its consistency"
    . " group, but ONTAP may still take it out: if it then shows it out of the consistency"
    . " group of storage 'st1', the same handoff run again (ontapnvme-move) finishes it\n",
    'a detach accepted, its job unread, the rename refused: said that it may still leave');
not_renamed('detach job unread', 'pve');

# ... one the time budget did not let be sent: nothing was changed
setup('pve');
$ontap->fail('remove_volume_from_consistency_group', "ONTAP time budget exhausted, PATCH"
    . " /api/application/consistency-groups/c-1 not sent\n");
($err) = handoff('gold');
is($err, "ONTAP time budget exhausted, PATCH /api/application/consistency-groups/c-1 not"
    . " sent\n'p1_vm_100_disk_0' was not renamed and is still in its consistency group;"
    . " nothing was changed\n", 'a detach not sent: nothing was changed');
not_renamed('detach not sent', 'pve');

# a rename ONTAP may still carry out once the disk left its CG: not put back
# (renamed there, it would stay in the source's CG under the target's name),
# but given a schedule of its own, and a re-run finishes it either way
my $rename_unfollowed = "ONTAP job j-2 (PATCH /api/storage/volumes/v-1) could not be followed"
    . " (its poll got no answer: read timeout): ONTAP accepted the request and may still"
    . " complete it; check whether it took effect before retrying\n";
for my $lands (0, 1) {
    setup('pve');
    local $src->{snapshot_policy} = 'hourly';
    $ontap->fail('set_volume_name', $rename_unfollowed);
    ($err) = handoff('gold');
    is($err, $rename_unfollowed . "'p1_vm_100_disk_0' is out of the consistency group of"
        . " storage 'st1' and not renamed yet, but ONTAP may still rename it, so it was not put"
        . " back in its consistency group: the VM's consistency-group snapshots leave it out,"
        . " and it has snapshot policy 'hourly' of its own meanwhile; either way, the same"
        . " handoff run again (ontapnvme-move) finishes it\n",
        "a rename that may still land after the detach (lands: $lands): said");
    is(scalar($ontap->calls_of('add_volume_to_consistency_group')), 0, '... not put back');
    is_deeply($ontap->cg('p1_pve_cg_vm_100')->{members}, [], '... out of its CG');
    is($ontap->vol('p1_vm_100_disk_0')->{policy}, 'hourly', '... its own schedule given');
    # ONTAP then renames it, or not
    $ontap->set_volume_name($ontap->vol('p1_vm_100_disk_0')->{uuid}, 'p2_vm_100_disk_0')
        if $lands;
    ($err, $res) = handoff('gold');
    ok(!$err, '... a re-run hands it off') or diag($err);
    is_deeply($ontap->cg('p2_pve_cg_vm_100')->{members}, ['p2_vm_100_disk_0'],
        '... into the target\'s CG');
    is_deeply($ontap->cg('p1_pve_cg_vm_100') ? $ontap->cg('p1_pve_cg_vm_100')->{members} : [],
        [], '... not left in the source\'s');
    is($ontap->vol('p2_vm_100_disk_0')->{policy}, 'none', '... the CG\'s schedule its own');
}

# ... in no CG: not "nothing was changed"
setup('pve');
$ontap->cg('p1_pve_cg_vm_100')->{members} = [];
$ontap->fail('set_volume_name', $rename_unfollowed);
($err) = handoff('gold');
is($err, $rename_unfollowed . "'p1_vm_100_disk_0' is not renamed yet, but ONTAP may still"
    . " rename it: either way, the same handoff run again (ontapnvme-move) finishes it\n",
    'a disk in no CG, a rename that may still land: said');

# ... in the CG still, the detach refused by ONTAP (before 9.12.1): it is
# the rename ONTAP may still carry out, not the detach
setup('pve');
$ontap->fail('remove_volume_from_consistency_group',
    "ONTAP API error (400) on PATCH /api/application/consistency-groups/c-1: no\n");
$ontap->fail('set_volume_name', $rename_unfollowed);
($err, undef, $warn) = handoff('gold');
is($err, $rename_unfollowed . "'p1_vm_100_disk_0' is not renamed yet and is still in its"
    . " consistency group, but ONTAP may still rename it: either way, the same handoff run"
    . " again (ontapnvme-move) finishes it\n",
    'detach refused, a rename that may still land: said');
like($warn, qr/^failed to remove p1_vm_100_disk_0 from CG /, '... the detach warned about');

# less left than two writes take: the detach is sent as a clean-up's write,
# until a few seconds before its share ends (what it did is read back when
# it fails), and the rename still keeps the time a write needs
setup('pve');
($err, $res) = detach_budget(24, 0, sub { handoff('gold') });
ok(!$err, '24 s left: handed off') or diag($err);
is_deeply(\@left, ['PATCH /api/application/consistency-groups/c-1 8',
    'PATCH /api/storage/volumes/v-1 24'], '... the detach sent with 8 s, the rename with 24');

# not enough left for both: nothing started
setup('pve');
($err) = detach_budget(19, 0, sub { handoff('gold') });
is($err, "ONTAP time budget exhausted: not enough time left to take 'p1_vm_100_disk_0' out of"
    . " its consistency group and rename it: ONTAP answered the lookups before too slowly"
    . " (they took 0s); nothing was changed. Retry the handoff when ONTAP answers faster, or"
    . " take the disk out of its consistency group on ONTAP first\n",
    'too little time left for both: refused');
untouched('too little time left for both', 'pve');
is(scalar($ontap->calls_of('remove_volume_from_consistency_group')), 0, '... nothing detached');

# FakeOntap with the client's rule (see the client's _request): a write is
# sent only with write_floor() seconds of the budget left, a GET with 1;
# with $PER_CALL set, each call takes that many seconds of the test's clock
our $PER_CALL;
{
    no strict 'refs';
    no warnings 'redefine';
    for my $m (grep { /^(?:create|delete|set|add|remove|map|unmap|get|list)_/ }
        sort keys %FakeOntap::)
    {
        my $orig = FakeOntap->can($m) or next;
        my $write = $m !~ /^(?:get|list)_/;
        *{"FakeOntap::$m"} = sub {
            if (defined($PER_CALL)) {
                my $end = $PVE::Storage::OntapNvmeTcp::Api::LOCK_END;
                my $need = $write ? PVE::Storage::OntapNvmeTcp::Api::write_floor() : 1;
                die "ONTAP time budget exhausted, $m not sent\n"
                    if defined($end) && int($end - time()) < $need;
                $NOW += $PER_CALL;
            }
            return $orig->(@_);
        };
    }
}

# Hand a CG member off, ONTAP answering every request in $secs seconds (a
# loaded cluster, a distant management LIF), under the per-VM lock's own
# budget
sub slow_handoff {
    my ($secs, %more) = @_;

    local $NOW = 1_800_000_000;
    local $PER_CALL = $secs;
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock = $real_cg_lock;
    local *PVE::Cluster::cfs_lock_domain = \&NoPmxcfs::run_locked;
    use warnings 'redefine';

    return handoff('pve', %more);
}

# at 1 s, the seven lookups before the detach take 7 s of the lock's 38 s,
# which left 31 s where 32 s were asked for: every run was refused
setup('pve');
($err, $res) = slow_handoff(1);
ok(!$err, 'a CG member, 1 s per request: handed off in one run') or diag($err);
ok($ontap->vol('p2_vm_100_disk_0') && !$ontap->vol('p1_vm_100_disk_0'), '... renamed');
is_deeply($ontap->cg('p2_pve_cg_vm_100') ? $ontap->cg('p2_pve_cg_vm_100')->{members} : undef,
    ['p2_vm_100_disk_0'], '... in the target\'s CG');
ok(!defined($PVE::Storage::OntapNvmeTcp::Api::LOCK_END), '... no budget left behind');

# at 2 s, the lookups take 14 s: the disk is still renamed, and what the
# lock's time no longer covers after the rename is left to a re-run
setup('pve');
($err) = slow_handoff(2);
like($err // '', qr/(?:\A|\n)\Q$past_rename\E\z/,
    'a CG member, 2 s per request: not refused before the rename');
ok($ontap->vol('p2_vm_100_disk_0') && !$ontap->vol('p1_vm_100_disk_0'), '... renamed');
($err) = slow_handoff(2);
ok(!$err, '... a re-run, as slow, finishes') or diag($err);
is_deeply($ontap->cg('p2_pve_cg_vm_100') ? $ontap->cg('p2_pve_cg_vm_100')->{members} : undef,
    ['p2_vm_100_disk_0'], '... in the target\'s CG');

# -- lock periods ---------------------------------------------------------------

# The same slow ONTAP, with the lock periods a handoff has: what the first
# one had no time for is done in the next, each under the per-VM lock with a
# budget of its own, and the caller gets the result of a handoff that went
# to its end.
{
    local $PVE::Storage::Custom::OntapNvmeTcpPlugin::HANDOFF_PERIODS = 3;

    setup('pve');
    ($err, $res, $warn) = slow_handoff(2);
    ok(!$err, 'a CG member, 2 s per request, three periods: handed off in one call')
        or diag($err);
    is($res->{volname}, 'vm-100-disk-0', '... with its result');
    ok($ontap->vol('p2_vm_100_disk_0') && !$ontap->vol('p1_vm_100_disk_0'), '... renamed');
    is_deeply($ontap->cg('p2_pve_cg_vm_100') ? $ontap->cg('p2_pve_cg_vm_100')->{members} : undef,
        ['p2_vm_100_disk_0'], '... in the target\'s CG');
    like($warn, qr/^\Qhandoff of 'vm-100-disk-0' to storage 'st2': ONTAP time budget\E
        \Q exhausted\E[^\n]*\n\Qthe handoff goes on with a time budget of its own (run 2 of 3)\E
        \n\z/mx, '... saying that it went on, and why');
    is(scalar(() = $warn =~ /goes on with a time budget of its own/g), 1, '... once');
    ok(!defined($PVE::Storage::OntapNvmeTcp::Api::LOCK_END), '... no budget left behind');

    # the namespace moved to the target's subsystem in a period that then
    # ran out of time: the handoff's result still says where it came from
    setup('pve');
    $ontap->fail('get_volume_snapshot_policy', "ONTAP time budget exhausted, GET"
        . " /api/storage/volumes not sent\n");
    ($err, $res, $warn) = handoff('gold');
    ok(!$err, 'out of time after the move to another subsystem: handed off') or diag($err);
    is_deeply(maps(), ['gold'], '... mapped to the target\'s subsystem');
    is($res->{remapped_from}, 'pve', '... the result names the subsystem it left');
    is(scalar($ontap->calls_of('unmap_namespace_from_subsystem')), 1, '... moved once');

    # an ONTAP too slow for the lookups alone: nothing is changed in any
    # period, and the last one's error is the handoff's
    setup('pve');
    ($err, $res, $warn) = slow_handoff(6);
    like($err, qr/\A\QONTAP time budget exhausted: not enough time left to take\E
        \Q 'p1_vm_100_disk_0' out of its consistency group and rename it:\E.*
        \Qnothing was changed\E/x,
        '6 s per request: fails after its three periods, nothing changed');
    untouched('6 s per request', 'pve');
    is(scalar(() = $warn =~ /goes on with a time budget of its own/g), 2,
        '... having said twice that it went on');

    # out of time, but with a request ONTAP may still carry out: the next
    # period must not start beside it
    my $out_of_time = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_handoff_out_of_time;
    ok($out_of_time->("ONTAP time budget exhausted, PATCH /api/storage/volumes/v-1 not sent\n"),
        'a request not sent for want of time: the handoff may go on');
    ok(!$out_of_time->("ONTAP time budget exhausted, GET /api/storage/volumes not sent\n"
        . "'p1_vm_100_disk_0' is not renamed yet, but ONTAP may still rename it: run the same"
        . " handoff again\n"), '... not while ONTAP may still rename the volume');
    ok(!$out_of_time->("ONTAP job j-1 (PATCH /api/storage/volumes/v-1) could not be followed (no"
        . " time was left to poll it): ONTAP accepted the request and may still complete it\n"),
        '... nor after a job that could not be followed');
    ok(!$out_of_time->("ONTAP API error (409) on PATCH /api/storage/volumes/v-1 at"
        . " https://10.0.0.2: busy (code 917)\n"), '... nor after a refusal');

    # what ONTAP refuses is not tried again
    setup('pve');
    $ontap->fail('set_volume_name', "ONTAP API error (403) on PATCH /api/storage/volumes/v-1 at"
        . " https://10.0.0.2: not authorized for that command (code 6)\n");
    ($err, $res, $warn) = handoff('pve');
    like($err, qr/ONTAP API error \(403\) on PATCH/, 'a rename ONTAP refuses: the handoff fails');
    is(scalar($ontap->calls_of('set_volume_name')), 1, '... in its first period');
    unlike($warn, qr/goes on with a time budget/, '... which is the only one');

    # only the line a period's error begins with says how it ended: the
    # lines after it may quote the budget error of a read-back
    ok($out_of_time->("ONTAP time budget exhausted, PATCH /api/storage/volumes/v-1 not sent\n"
        . "'p1_vm_100_disk_0' was not renamed, but is out of the consistency group of storage"
        . " 'st1' (adding it back failed: ONTAP API error (409) on PATCH"
        . " /api/application/consistency-groups/c-1 at https://10.0.0.2: busy (code 917))\n"),
        'a rename not sent, the disk left out of its CG by a refusal: the handoff may go on');
    ok(!$out_of_time->("cannot reach ONTAP API at https://10.0.0.2 on PATCH"
        . " /api/storage/volumes/v-1: read timeout\n'p1_vm_100_disk_0' was not renamed; whether"
        . " it is still in its consistency group is unknown (ONTAP time budget exhausted, GET"
        . " /api/application/consistency-groups not sent)\n"),
        '... not after a reply that was lost, whatever the read-back after it ran into');
    ok(!$out_of_time->("ONTAP API error (409) on PATCH /api/storage/volumes/v-1 at"
        . " https://10.0.0.2: busy (code 917)\n... (adding it back failed: ONTAP time budget"
        . " exhausted, PATCH /api/application/consistency-groups/c-1 not sent)\n"),
        '... nor after a refusal');

    # the lock periods taken, and what happens at the start of one
    my ($periods, $on_period);
    my $counted_lock = sub {
        $periods++;
        $on_period->($periods) if $on_period;
        return $_[2]->();
    };
    my $counted = sub {
        my (@args) = @_;
        $periods = 0;
        no warnings 'redefine';
        local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock = $counted_lock;
        return handoff(@args);
    };
    my $get_not_sent = "ONTAP time budget exhausted, GET /api/storage/volumes not sent\n";
    my $no_more = "The handoff does not go on by itself: ONTAP may not be done with a request of"
        . " this run, or may not show its result yet\n";

    # a period renamed the volume and ran out of time, and the next one fails
    # before it has looked at the volume: its error still says what the
    # first one left
    for my $c (
        ['its first lookup gets no answer', sub {
            $ontap->fail('get_volume_uuid', "cannot reach ONTAP API at https://10.0.0.2 on GET"
                . " /api/storage/volumes: read timeout\n");
        }, "cannot reach ONTAP API at https://10.0.0.2 on GET /api/storage/volumes: read"
            . " timeout\n"],
        ['its lock is not obtained', sub {
            die "cfs-lock 'domain-ontapcg-svm1-100' error: got lock request timeout\n";
        }, "cfs-lock 'domain-ontapcg-svm1-100' error: got lock request timeout\n"],
    ) {
        my ($what, $fails, $its_error) = @$c;
        setup('pve');
        $ontap->fail('get_volume_snapshot_policy', $get_not_sent);
        $on_period = sub { $fails->() if $_[0] == 2 };
        ($err, $res, $warn) = $counted->('pve');
        is($periods, 2, "renamed in a period out of time, the next one fails ($what)");
        is($err, $its_error . $past_rename, '... its error says that the volume is renamed');
    }
    $on_period = undef;

    # a period that renamed nothing leaves nothing to say
    setup('pve');
    $ontap->fail('get_consistency_group', "ONTAP time budget exhausted, GET"
        . " /api/application/consistency-groups not sent\n");
    $on_period = sub {
        die "cfs-lock 'domain-ontapcg-svm1-100' error: got lock request timeout\n" if $_[0] == 2;
    };
    ($err, $res, $warn) = $counted->('pve');
    is($err, "cfs-lock 'domain-ontapcg-svm1-100' error: got lock request timeout\n",
        'nothing renamed yet, the lock of the next period not obtained: its error alone');
    untouched('the lock of the second period not obtained', 'pve');
    $on_period = undef;

    # the create of the target's CG outlived its wait, its job still running,
    # and the lookup after it was not sent for want of time: a next period
    # would ask ONTAP for the same CG beside that job
    my $create_pending = sub {
        my ($job_runs) = @_;

        my $creates = 0;
        no warnings 'redefine';
        my $create = \&FakeOntap::create_consistency_group;
        local *FakeOntap::create_consistency_group = sub {
            my ($self) = @_;
            # a second request for a CG whose job still runs
            $self->fail('create_consistency_group', "ONTAP API error (409) on POST"
                . " /api/application/consistency-groups at https://10.0.0.2: duplicate entry"
                . " (code 53411842)\n")
                if $creates++;
            $self->fail('create_consistency_group', "ONTAP job j-9 (POST"
                . " /api/application/consistency-groups) timed out: still 'running' after"
                . " waiting 14s; ONTAP may still complete it\n")
                if $creates == 1 && $job_runs;
            $self->fail('get_consistency_group', "ONTAP time budget exhausted, GET"
                . " /api/application/consistency-groups not sent\n")
                if $creates == 1;
            return $create->(@_);
        };
        my @r = $counted->('pve', snapshot_policy => 'hourly');
        return (@r, $creates);
    };
    setup('pve');
    ($err, $res, $warn, my $creates) = $create_pending->(1);
    is($err, "ONTAP time budget exhausted, GET /api/application/consistency-groups not sent\n"
        . $past_rename . $no_more,
        'a CG create still running, then out of time: the handoff stops and says why');
    is($periods, 1, '... after one period');
    is($creates, 1, '... the CG asked for once');
    is($ontap->vol('p2_vm_100_disk_0')->{policy}, 'none', '... no schedule of its own given');
    unlike($warn, qr/goes on with a time budget/, '... nothing said of going on');

    # the same once ONTAP has created the CG, which no lookup has shown yet
    setup('pve');
    ($err, $res, $warn, $creates) = $create_pending->(0);
    is($err, "ONTAP time budget exhausted, GET /api/application/consistency-groups not sent\n"
        . $past_rename . $no_more, 'a CG created and not listed yet, then out of time: the same');
    is("$periods $creates", '1 1', '... one period, one create');

    # the join of the target's CG not sent for want of time: left to the
    # next period, where it was only warned about and the handoff ended as
    # done, the disk in no CG and without a schedule
    for my $step (qw(create_consistency_group add_volume_to_consistency_group)) {
        setup('pve');
        $ontap->add_cg('p2_pve_cg_vm_100') if $step =~ /^add/;
        $ontap->fail($step, "ONTAP time budget exhausted, $step not sent\n");
        ($err, $res, $warn) = $counted->('pve', snapshot_policy => 'hourly');
        ok(!$err, "$step not sent for want of time: handed off") or diag($err);
        is($periods, 2, '... in a second period');
        my $cg = $ontap->cg('p2_pve_cg_vm_100');
        is_deeply($cg ? $cg->{members} : undef, ['p2_vm_100_disk_0'], '... in the target\'s CG');
        is($cg ? $cg->{policy} : undef, 'hourly', '... which has the storage\'s policy');
        is($ontap->vol('p2_vm_100_disk_0')->{policy}, 'none', '... no schedule of its own');
        is(scalar($ontap->calls_of($step)), 2, '... asked for a second time, the first not sent');
    }
    {
        local $PVE::Storage::Custom::OntapNvmeTcpPlugin::HANDOFF_PERIODS = 1;
        setup('pve');
        $ontap->fail('create_consistency_group', "ONTAP time budget exhausted,"
            . " create_consistency_group not sent\n");
        ($err, $res, $warn) = handoff('pve', snapshot_policy => 'hourly');
        is($err, "ONTAP time budget exhausted, create_consistency_group not sent\n"
            . $past_rename, '... with no period left: an error, not a handoff done without a CG');
    }

    # the schedule of its own that a disk had outside a CG, not cleared for
    # want of time: left to the next period too
    setup('pve');
    $ontap->vol('p1_vm_100_disk_0')->{policy} = 'hourly';
    $ontap->fail('set_volume_snapshot_policy', "ONTAP time budget exhausted, PATCH"
        . " /api/storage/volumes/v-1 not sent\n");
    ($err, $res, $warn) = $counted->('pve', snapshot_policy => 'hourly');
    ok(!$err, 'the volume\'s own schedule not cleared for want of time: handed off')
        or diag($err);
    is($periods, 2, '... in a second period');
    is($ontap->vol('p2_vm_100_disk_0')->{policy}, 'none', '... its schedule cleared');
    # ... and a refusal of that write is still a warning
    setup('pve');
    $ontap->vol('p1_vm_100_disk_0')->{policy} = 'hourly';
    $ontap->fail('set_volume_snapshot_policy', "ONTAP API error (409) on PATCH"
        . " /api/storage/volumes/v-1 at https://10.0.0.2: busy (code 917)\n");
    ($err, $res, $warn) = $counted->('pve', snapshot_policy => 'hourly');
    ok(!$err, 'the same write refused by ONTAP: handed off') or diag($err);
    is($periods, 1, '... in one period');
    like($warn, qr/^could not set snapshot policy 'none' on volume 'p2_vm_100_disk_0': /m,
        '... with a warning');

    # the reply to the rename was lost, and the read-back of the CG after it
    # was not sent for want of time: the rename may still land
    setup('pve');
    $ontap->fail('set_volume_name', "cannot reach ONTAP API at https://10.0.0.2 on PATCH"
        . " /api/storage/volumes/v-1: read timeout (the request may still have reached ONTAP:"
        . " check whether it took effect before retrying)\n");
    {
        no warnings 'redefine';
        my $orig = \&FakeOntap::get_volume_uuid;
        my $armed = 0;
        local *FakeOntap::get_volume_uuid = sub {
            my ($self, $name) = @_;
            my $r = $orig->(@_);
            $self->fail('get_consistency_group', "ONTAP time budget exhausted, GET"
                . " /api/application/consistency-groups not sent\n")
                if $name eq 'p2_vm_100_disk_0' && $self->calls_of('set_volume_name')
                && !$armed++;
            return $r;
        };
        ($err, $res, $warn) = $counted->('pve');
    }
    like($err, qr/\Acannot reach ONTAP API [^\n]* read timeout \(the request may still have/,
        'a rename whose reply was lost, its read-back out of time: the handoff fails');
    like($err, qr/ONTAP time budget exhausted, GET [^\n]* not sent/, '... quoting the read-back');
    is($periods, 1, '... after one period');
    is(scalar($ontap->calls_of('set_volume_name')), 1, '... the rename sent once');

    # -- requests that were only warned about, or accepted without an error --

    my $lost = sub {
        return "cannot reach ONTAP API at https://10.0.0.2 on $_[0]: read timeout (the request"
            . " may still have reached ONTAP: check whether it took effect before retrying)\n";
    };
    my $not_sent = sub { return "ONTAP time budget exhausted, $_[0] not sent\n" };

    # the map to the target's subsystem was not sent for want of time, and
    # the reply to the map back was lost, which is only warned about: the
    # next period would map beside it
    setup('pve');
    {
        no warnings 'redefine';
        my $map = \&FakeOntap::map_namespace_to_subsystem;
        my $n = 0;
        local *FakeOntap::map_namespace_to_subsystem = sub {
            my ($self) = @_;
            $n++;
            $self->fail('map_namespace_to_subsystem',
                $not_sent->('POST /api/protocols/nvme/subsystem-maps')) if $n == 1;
            $self->fail('map_namespace_to_subsystem',
                $lost->('POST /api/protocols/nvme/subsystem-maps')) if $n == 2;
            return $map->(@_);
        };
        ($err, $res, $warn) = $counted->('gold');
    }
    is($periods, 1, 'the map not sent for want of time, the reply to the map back lost: one'
        . ' period');
    like($err, qr/\Acannot\ map\ namespace\ [^\n]*:\ ONTAP\ time\ budget\ exhausted,\ POST
        \ [^\n]*\ not\ sent\n/x, '... the error is the map that was not sent');
    like($err, qr/\n\Q$past_rename$no_more\E\z/, '... and says why the handoff stops there');
    like($warn, qr/^could not map namespace [^\n]* back to subsystem 'pve' either/m,
        '... the map back warned about');

    # the reply to the create of the target's CG was lost after ONTAP had
    # made it, and the read-back showed the CG with the volume in it: that
    # request is over, and a period that then runs out of time is followed
    # by the next
    setup('pve');
    $ontap->fail('create_consistency_group',
        $lost->('POST /api/application/consistency-groups'), after => 1);
    $ontap->fail('get_volume_snapshot_policy', $not_sent->('GET /api/storage/volumes'));
    ($err, $res, $warn) = $counted->('pve');
    ok(!$err, 'a CG create whose reply was lost, the CG read back, then out of time: handed off')
        or diag($err);
    is($periods, 2, '... in a second period');
    is(scalar($ontap->calls_of('create_consistency_group')), 1, '... the CG asked for once');
    is_deeply($ontap->cg('p2_pve_cg_vm_100') ? $ontap->cg('p2_pve_cg_vm_100')->{members} : undef,
        ['p2_vm_100_disk_0'], '... the disk in it');

    # the clean-up of the source's CG, left empty, lost its reply: no later
    # period asks for it again, and the handoff goes on
    setup('pve');
    $ontap->fail('delete_consistency_group',
        $lost->('DELETE /api/application/consistency-groups/c-1'));
    $ontap->fail('get_volume_snapshot_policy', $not_sent->('GET /api/storage/volumes'));
    ($err, $res, $warn) = $counted->('pve');
    ok(!$err, 'the delete of the source\'s CG without a reply, then out of time: handed off')
        or diag($err);
    is($periods, 2, '... in a second period');
    like($warn, qr/^failed to delete empty CG p1_pve_cg_vm_100: /m, '... the clean-up warned about');

    # the same reply lost before ONTAP had made the CG: nothing shows that
    # the request is over
    setup('pve');
    $ontap->fail('create_consistency_group',
        $lost->('POST /api/application/consistency-groups'));
    $ontap->fail('get_volume_snapshot_policy', $not_sent->('GET /api/storage/volumes'));
    ($err, $res, $warn) = $counted->('pve');
    is($err, $not_sent->('GET /api/storage/volumes') . $past_rename . $no_more,
        'a CG create whose reply was lost, no CG to read back, then out of time: stops');
    is($periods, 1, '... after one period');

    # the rename was not sent for want of time and the add back to the CG
    # failed with a reply cut off after ONTAP had accepted it: words of the
    # client that do not say "may still"
    setup('pve');
    $ontap->fail('set_volume_name', $not_sent->('PATCH /api/storage/volumes/v-1'));
    $ontap->fail('add_volume_to_consistency_group', "cannot reach ONTAP API at https://10.0.0.2"
        . " on PATCH /api/application/consistency-groups/c-1: connection lost while reading the"
        . " reply: read failed (ONTAP had answered HTTP 202: the request was accepted and may"
        . " have taken effect, check whether it did before retrying)\n");
    ($err, $res, $warn) = $counted->('pve');
    is($periods, 1, 'the rename not sent, the add back cut off after a 202: one period');
    like($err, qr/\AONTAP\ time\ budget\ exhausted,\ PATCH\ [^\n]*\ not\ sent\n
        [^\n]*adding\ it\ back\ failed/x,
        '... the error names the rename not sent and the add back');
    like($err, qr/\n\Q$no_more\E\z/, '... and says why the handoff stops there');
    unlike($err, qr/ONTAP has already renamed/, '... not that the volume is renamed');
    is(scalar($ontap->calls_of('set_volume_name')), 1, '... the rename asked for once');

    # an SVM-scoped account that cannot read jobs: ONTAP accepts the add back
    # as a job the client leaves running, with no error. The next period
    # would rename the volume before that job puts it back in the source's CG
    setup('pve');
    $ontap->{svm_scoped} = 1;
    $ontap->fail('set_volume_name', $not_sent->('PATCH /api/storage/volumes/v-1'));
    {
        no warnings 'redefine';
        local *FakeOntap::add_volume_to_consistency_group = sub {
            my ($self, $uuid, $vol) = @_;
            push @{$self->{calls}}, "add_volume_to_consistency_group $uuid $vol";
            $self->{unsettled_writes}++; # the client's count of a job left running
            return {};
        };
        ($err, $res, $warn) = $counted->('pve');
    }
    is($periods, 1, 'SVM-scoped, the add back accepted as a job left running: one period');
    like($err, qr/\n\Q$no_more\E\z/, '... the handoff stops, saying why');
    ok($ontap->vol('p1_vm_100_disk_0') && !$ontap->vol('p2_vm_100_disk_0'), '... nothing renamed');

    # the same account: the rename is accepted as a job left running, and
    # the next lookup has no time left. A next period would find the old
    # name and ask for the rename again
    setup('pve');
    $ontap->{svm_scoped} = 1;
    {
        no warnings 'redefine';
        local *FakeOntap::set_volume_name = sub {
            my ($self, $uuid, $name) = @_;
            push @{$self->{calls}}, "set_volume_name $uuid $name";
            $self->{unsettled_writes}++;
            $self->fail('get_consistency_group',
                $not_sent->('GET /api/application/consistency-groups'));
            return {};
        };
        ($err, $res, $warn) = $counted->('pve');
    }
    is($periods, 1, 'SVM-scoped, the rename accepted as a job left running, then out of time:'
        . ' one period');
    is(scalar($ontap->calls_of('set_volume_name')), 1, '... the rename asked for once');
    like($err, qr/\n\Q$no_more\E\z/, '... the handoff stops, saying why');
    unlike($err, qr/was not renamed/, '... without saying that the volume was not renamed');
}

# -- the volume move to the target storage's aggregate ----------------------

# hand the disk over to a storage on aggregate 'aggr2', with the volume move
sub relocate {
    my (%dst) = @_;

    my $dst = { %$src, storage_prefix => 'p2_', subsystem => 'pve', aggregate => 'aggr2',
        %dst };
    my $warn = '';
    local $SIG{__WARN__} = sub { $warn .= $_[0] };
    my $res = eval { $P->ontap_handoff_volume('st1', $src, 'st2', $dst, 'vm-100-disk-0', 1) };
    return ($@, $res, $warn);
}

sub moves { return scalar($ontap->calls_of('move_volume_aggregate')) }

setup('pve');
($err, $res) = handoff('pve');
is($res->{relocation}, 'skipped', 'no volume move asked for: none requested');
is($res->{relocating}, 0, '... none reported');
is(scalar($ontap->calls_of('get_volume_location')) + moves(), 0, '... nothing asked of ONTAP');

setup('pve');
@SLEPT = ();
($err, $res, $warn) = relocate();
ok(!$err, 'volume move: handed off') or diag($err);
is($warn, '', '... without a warning');
is($res->{relocation}, 'started', '... the move started');
is($res->{relocating}, 1, '... and reported running');
is(moves(), 1, '... requested once');
is_deeply(\@SLEPT, [2], '... its job checked after 2 s');
my $moving = $ontap->vol('p2_vm_100_disk_0');
is_deeply($moving->{move}, { state => 'replicating', to => 'aggr2' }, '... to the aggregate');

# the VM config write failed (or something past the rename did): the same
# command run again finds the move under way, and does not ask for another
($err, $res, $warn) = relocate();
ok(!$err, 'run again: handed off') or diag($err);
is($warn, '', '... without a warning');
is($res->{relocation}, 'under_way', '... the move found under way');
is($res->{move_state}, 'replicating', '... in its state');
is($res->{relocating}, 1, '... reported running');
is(moves(), 1, '... not requested again');

# ... paused, or waiting for its cutover: it may not go on by itself, which
# is said, with what to run on ONTAP
my $args = '-vserver svm1 -volume p2_vm_100_disk_0';
for my $state ('paused', 'cutover_wait', 'cutover_pending') {
    $moving->{move}{state} = $state;
    ($err, $res, $warn) = relocate();
    ok(!$err, "run again, the move $state: handed off") or diag($err);
    is($warn, "volume move of 'p2_vm_100_disk_0' to aggregate 'aggr2' "
        . ($state eq 'paused' ? 'is paused' : "waits for its cutover (state '$state')")
        . " - the disk now belongs to 'st2', but its data stays on the source aggregate until "
        . ($state eq 'paused'
            ? "the move is resumed on ONTAP ('volume move resume $args')"
            : "then: 'volume move show $args' on ONTAP shows whether it needs 'volume move"
                . " trigger-cutover $args'")
        . "\n", '... said, with what to run on ONTAP');
    is($res->{relocation}, 'waiting', '... the move found waiting');
    is($res->{move_state}, $state, '... in its state');
    is($res->{relocating}, 0, '... not reported running');
    is(moves(), 1, '... not requested again');
}
$moving->{move}{state} = 'replicating';

# ... once the move is over: the data is on the target's aggregate
$moving->{aggr} = 'aggr2';
$moving->{move}{state} = 'success';
($err, $res, $warn) = relocate();
ok(!$err, 'run again after the move: handed off') or diag($err);
is($warn, '', '... without a warning');
is($res->{relocation}, 'done', '... the data found on the aggregate');
is($res->{relocating}, 0, '... no move reported running');
is(moves(), 1, '... none requested');

# both storages on one aggregate
setup('pve');
$ontap->vol('p1_vm_100_disk_0')->{aggr} = 'aggr2';
($err, $res, $warn) = relocate();
ok(!$err, 'volume already on the aggregate: handed off') or diag($err);
is($warn, '', '... without a warning');
is($res->{relocation}, 'done', '... said to be there');
is(moves(), 0, '... no move requested');

# a move to another aggregate under way
setup('pve');
$ontap->vol('p1_vm_100_disk_0')->{move} = { state => 'cutover_wait', to => 'aggr3' };
($err, $res, $warn) = relocate();
ok(!$err, 'a move to another aggregate under way: handed off') or diag($err);
is($warn, "volume move to aggregate 'aggr2' not requested - the disk now belongs to 'st2',"
    . " but ONTAP shows a move of 'p2_vm_100_disk_0' to aggregate 'aggr3' under way (state"
    . " 'cutover_wait')\n", '... said');
is($res->{relocation}, 'not_started', '... no move to the target\'s');
is(moves(), 0, '... none requested');

# ONTAP refuses the move, the volume known to be where it was
setup('pve');
$ontap->fail(move_volume_aggregate => "ONTAP API error (400) on PATCH"
    . " /api/storage/volumes/v-1: not enough space (code 1)\n");
($err, $res, $warn) = relocate();
ok(!$err, 'move refused: handed off') or diag($err);
is($warn, "volume move could not be started - the disk now belongs to 'st2', but its data"
    . " remains on aggregate 'aggr1': ONTAP API error (400) on PATCH /api/storage/volumes/v-1:"
    . " not enough space (code 1)\n", '... said where the data is');
is($res->{relocation}, 'not_started', '... reported not started');
is($res->{relocating}, 0, '... nor running');

# where the volume is cannot be read: the move is requested as before
setup('pve');
$ontap->fail(get_volume_location => "ONTAP API error (403) on GET /api/storage/volumes/v-1:"
    . " not authorized (code 6)\n");
($err, $res, $warn) = relocate();
ok(!$err, 'location unreadable: handed off') or diag($err);
is($warn, '', '... without a warning');
is($res->{relocation}, 'started', '... the move requested and started');

# ... and the request refused: a move may be under way, ONTAP says where
setup('pve');
$ontap->vol('p1_vm_100_disk_0')->{move} = { state => 'replicating', to => 'aggr2' };
$ontap->fail(get_volume_location => "ONTAP API error (403) on GET /api/storage/volumes/v-1:"
    . " not authorized (code 6)\n");
($err, $res, $warn) = relocate();
ok(!$err, 'location unreadable, move refused: handed off') or diag($err);
like($warn, qr/^\Qvolume move to aggregate 'aggr2' may not have started - the disk now belongs\E
    \Q to 'st2'; 'volume move show -vserver svm1 -volume p2_vm_100_disk_0' on ONTAP shows\E
    \Q where its data is: ONTAP API error (400)\E/x, '... said where to look');
unlike($warn, qr/remains on/, '... not that the data stayed on the source aggregate');
is($res->{relocation}, 'unknown', '... reported unknown');
is($res->{relocating}, 0, '... not reported running');

# a request that may have reached ONTAP: the same
setup('pve');
$ontap->fail(move_volume_aggregate => "cannot reach ONTAP API at https://10.0.0.2 on PATCH"
    . " /api/storage/volumes/v-1: read timeout (the request may still have reached ONTAP:"
    . " check whether it took effect before retrying)\n");
($err, $res, $warn) = relocate();
ok(!$err, 'move request lost: handed off') or diag($err);
like($warn, qr/^\Qvolume move to aggregate 'aggr2' may not have started\E/,
    '... said that it may have started');
is($res->{relocation}, 'unknown', '... reported unknown');

# the lock's alarm cut the location lookup short: nothing goes on after it,
# no move is requested
setup('pve');
my $alarm = "cannot reach ONTAP API at https://10.0.0.2 on GET /api/storage/volumes/v-1:"
    . " 'domain-ontapcg-svm1-100'-locked command timed out - aborting\n";
$ontap->fail(get_volume_location => $alarm);
($err, $res, $warn) = relocate();
ok(!$err, 'the lock\'s alarm during the location lookup: handed off') or diag($err);
is($warn, "volume move to aggregate 'aggr2' not requested - the disk now belongs to 'st2';"
    . " 'volume move show -vserver svm1 -volume p2_vm_100_disk_0' on ONTAP shows where its"
    . " data is: $alarm", '... said where to look');
is($res->{relocation}, 'unknown', '... reported unknown');
is($res->{relocating}, 0, '... not reported running');
is(moves(), 0, '... no move requested');

# its job fails at once; on an svm_scoped storage, the account is the likely
# cause
for my $scoped (0, 1) {
    setup('pve');
    $ontap->{move_job} = { state => 'failure', error => { message => 'denied', code => 5 } };
    ($err, $res, $warn) = relocate(svm_scoped => $scoped);
    ok(!$err, "move job failed (svm_scoped $scoped): handed off") or diag($err);
    is($warn, "volume move failed (denied (code 5)) - the disk now belongs to 'st2' but its"
        . " data remains on the source aggregate"
        . ($scoped
            ? "; moving a volume needs cluster-scoped credentials, which an svm_scoped storage"
                . " does not have"
            : '')
        . "\n", '... said');
    is($res->{relocation}, 'not_started', '... reported not started');
}

done_testing();
