#!/usr/bin/perl

# Freeing a disk is refused while its namespace is in use on this node: open
# in a process (a VM running here), mounted, used as swap, or held by
# device-mapper or md, on the device or one of its partitions. A user that
# goes away within a moment (udev, an LVM scan) does not count. Without
# native multipath each path is a device of its own, and every one is looked
# at. The refusal comes before anything changes on ONTAP. Guest LVM volumes
# the host activated on the namespace are taken down when nothing uses them,
# so that host LVM alone does not block a delete. sysfs and /proc are trees in
# a temporary directory, ONTAP an in-memory stand-in (t/lib/FakeOntap.pm);
# no command runs (dmsetup is recorded, never executed).

use strict;
use warnings;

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
my $tmp = File::Temp::tempdir(CLEANUP => 1);
my ($sys, $proc) = ("$tmp/sys", "$tmp/proc");
$PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = $sys;
$PVE::Storage::Custom::OntapNvmeTcpPlugin::PROC = $proc;

sub put {
    my ($file, $value) = @_;

    (my $dir = $file) =~ s{/[^/]+\z}{};
    make_path($dir);
    PVE::Tools::file_set_contents($file, "$value\n");
}

my $fd = 3;

sub opener {
    my ($pid, $comm, $target) = @_;

    make_path("$proc/$pid/fd");
    put("$proc/$pid/comm", $comm);
    symlink($target, "$proc/$pid/fd/" . $fd++);
}

# a partition, under its device and in the class directory, as sysfs shows it
sub partition {
    my ($part, $devnum) = @_;

    put("$sys/class/block/nvme1n4/$part/dev", $devnum);
    make_path("$sys/class/block/nvme1n4/$part/holders");
    symlink("$sys/class/block/nvme1n4/$part", "$sys/class/block/$part");
}

my ($ontap, $ns_uuid);
# the commands the plugin would have run (see the run_command stand-in below)
my (@cmds, $dmsetup_fails, $dmsetup_late, $dmsetup_abort);

sub setup {
    remove_tree($sys, $proc);
    (@cmds, $dmsetup_fails, $dmsetup_late, $dmsetup_abort) = ();
    make_path("$proc/self");
    put("$proc/self/mountinfo", "22 1 0:21 / /proc rw - proc proc rw");
    put("$proc/swaps", "Filename\tType\tSize\tUsed\tPriority");
    $ontap = FakeOntap->new();
    $ontap->add_volume('vm_100_disk_0');
    $ontap->create_namespace('vm_100_disk_0', 'vm_100_disk_0', 4096);
    $ns_uuid = $ontap->vol('vm_100_disk_0')->{ns}{uuid};
    # the namespace's device here, and an unrelated one
    put("$sys/class/block/nvme1n4/uuid", $ns_uuid);
    put("$sys/class/block/nvme1n4/dev", '259:7');
    make_path("$sys/class/block/nvme1n4/holders");
    put("$sys/class/block/nvme0n1/uuid", 'ffffffff-0000-0000-0000-000000000000');
    put("$sys/class/block/nvme0n1/dev", '259:0');
}

# a clock of our own: the wait for a user to go away takes no time
my ($clock, $sleeps, $on_sleep) = (1000, 0);
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
# the per-VM lock is had at once (see t/lib/NoPmxcfs.pm)
local *PVE::Cluster::cfs_lock_domain = \&NoPmxcfs::run_locked;
local *Time::HiRes::time = sub { return $clock };
local *Time::HiRes::sleep = sub {
    $clock += $_[0];
    $sleeps++;
    $on_sleep->() if $on_sleep;
    return $_[0];
};
# never run a command here: 'dmsetup remove' of a guest LVM volume is
# recorded, and takes the volume out of the sysfs tree unless it is to fail
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub {
    my ($cmd) = @_;
    push @cmds, join(' ', @$cmd);
    # $dmsetup_abort: the words of a task stopped while dmsetup runs
    die "command '@$cmd' failed: $dmsetup_abort\n" if $dmsetup_abort;
    # $dmsetup_fails: 1 for every removal, or the name of the one that fails
    die "command '@$cmd' failed: exit code 1\n"
        if $dmsetup_fails && ($dmsetup_fails eq '1' || $dmsetup_fails eq $cmd->[-1]);
    my $name = $cmd->[-1];
    for my $dm (glob("$sys/class/block/dm-*")) {
        my ($n) = $dm =~ m{/(dm-[0-9]+)\z} or next;
        next if (eval { PVE::Tools::file_read_firstline("$dm/dm/name") } // '') ne $name;
        remove_tree($_) for glob("$sys/class/block/*/holders/$n"),
            glob("$sys/class/block/*/*/holders/$n"), $dm;
    }
    # $dmsetup_late: the name of a volume removed, but whose dmsetup was then
    # killed waiting for udev
    die "command '@$cmd' failed: got timeout\n" if ($dmsetup_late // '') eq $name;
    return 0;
};
use warnings 'redefine';

my $scfg = { type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve' };

sub free {
    my $err = eval { $P->free_image('st1', $scfg, 'vm-100-disk-0'); 1 } ? undef : $@;
    return $err;
}

sub untouched {
    my ($what) = @_;

    ok($ontap->vol('vm_100_disk_0') && $ontap->vol('vm_100_disk_0')->{ns}, "$what: disk kept");
    is(scalar($ontap->calls_of('delete_volume')) + scalar($ontap->calls_of('delete_namespace')),
        0, '... nothing deleted');
}

setup();
opener(4242, 'kvm', '/dev/nvme1n4');
opener(4243, 'bash', '/dev/nvme0n1');
opener(4244, 'kvm', '/dev/pts/0');
my $err = free();
is($err, "volume 'vm-100-disk-0' is in use on this node: nvme1n4 is open in kvm[4242]. Stop"
    . " what uses it (shut down the VM, or detach the disk from it), unmount it, or deactivate"
    . " the volume group on it (by UUID, never by name, which a host VG may share: 'vgs -o"
    . " vg_name,vg_uuid,pv_name', then 'vgchange -an --select vg_uuid=<uuid>'), then retry\n",
    'open in a process: refused, naming it, a VG to deactivate by UUID');
untouched('open');
is($sleeps, 6, '... after waiting 1.5 s for it to go away');

setup();
partition('nvme1n4p2', '259:9');
make_path("$sys/class/block/nvme1n4p2/holders/dm-3");
put("$sys/class/block/dm-3/dm/name", 'guestvg-root');
$err = free();
like($err, qr/^\Qvolume 'vm-100-disk-0' is in use on this node: nvme1n4p2 is held by dm-3\E
    \Q (guestvg-root). Stop\E/x, 'partition held by device-mapper: refused, naming it');
untouched('held');
is_deeply(\@cmds, [], '... a holder that is not an LVM volume is not taken down');

# an LVM volume of a guest's VG the host activated: deactivated by UUID
setup();
partition('nvme1n4p2', '259:9');
make_path("$sys/class/block/nvme1n4p2/holders/dm-3");
put("$sys/class/block/dm-3/dm/name", 'pve-root');
put("$sys/class/block/dm-3/dm/uuid", 'LVM-' . ('Ab3dEf' . 'gH1j' x 5 . 'kLmN0p') . ('x' x 32));
put("$sys/class/block/dm-3/dev", '252:3');
make_path("$sys/class/block/dm-3/holders");
opener(4300, 'dd', '/dev/dm-3');
$err = free();
is($err, "volume 'vm-100-disk-0' is in use on this node: nvme1n4p2 is held by dm-3 (pve-root)."
    . " Stop what uses it (shut down the VM, or detach the disk from it), unmount it, or"
    . " deactivate the volume group on it (by UUID, never by name, which a host VG may share:"
    . " 'vgchange -an --select vg_uuid=Ab3dEf-gH1j-gH1j-gH1j-gH1j-gH1j-kLmN0p'), then retry."
    . " Host LVM activated the guest's volume group: to keep it off the storage's namespaces,"
    . " see 'Host LVM and the guests' volume groups' in the plugin's README\n",
    'held by a guest LVM volume open in a process: refused, with the VG to deactivate by UUID');
untouched('held by LVM');
is_deeply(\@cmds, [], '... nothing taken down');

setup();
partition('nvme1n4p1', '259:8');
put("$proc/self/mountinfo", "22 1 0:21 / /proc rw - proc proc rw\n"
    . "97 25 259:8 / /mnt/guest rw,relatime - ext4 /dev/nvme1n4p1 rw");
put("$proc/swaps", "Filename\tType\tSize\tUsed\tPriority\n"
    . "/dev/nvme1n4\tpartition\t1024\t0\t-2");
$err = free();
like($err, qr/in use on this node: nvme1n4p1 is mounted on \/mnt\/guest; nvme1n4 is used as swap\./,
    'mounted partition, swap: refused');
untouched('mounted');

# a probe that is gone a moment later
setup();
opener(4250, 'systemd-udevd', '/dev/nvme1n4');
$sleeps = 0;
$on_sleep = sub { remove_tree("$proc/4250") };
$err = free();
$on_sleep = undef;
ok(!defined($err), 'a user gone a moment later: freed') or diag($err);
is($sleeps, 1, '... after one short wait');
ok(!$ontap->vol('vm_100_disk_0'), '... deleted');

# An LVM command that only scans is no user: it reads labels and keeps the
# devices of its scan open until it is over, for minutes when one of them
# does not answer (the vgs pvestatd runs for the node's LVM storages)
setup();
opener(4260, 'vgs', '/dev/nvme1n4');
opener(4261, 'lvscan', '/dev/nvme1n4p1');
partition('nvme1n4p1', '259:8');
$sleeps = 0;
$err = free();
ok(!defined($err), 'open in vgs and lvscan only: freed') or diag($err);
is($sleeps, 0, '... without waiting for them to end');
ok(!$ontap->vol('vm_100_disk_0'), '... deleted');

# what changes or activates something counts, like any other process:
# pvscan activates volumes with --cache -aay
for my $comm (qw(vgchange lvcreate lvm pvscan)) {
    setup();
    opener(4262, $comm, '/dev/nvme1n4');
    $err = free();
    like($err, qr/^\Qvolume 'vm-100-disk-0' is in use on this node: nvme1n4 is open in\E
        \Q $comm\E\[4262\]\.\ Stop/x, "open in $comm: refused");
    untouched("open in $comm");
}

setup();
opener(4263, 'vgs', '/dev/nvme1n4');
opener(4264, 'kvm', '/dev/nvme1n4');
$err = free();
like($err, qr/^\Qvolume 'vm-100-disk-0' is in use on this node: nvme1n4 is open in\E
    \Q kvm[4264]. Stop\E/x, 'a VM beside the scan: refused, the scan not named');
untouched('open in a VM and a scan');

# Without native multipath (nvme_core.multipath=N) each path is a device of
# its own: nvme10n1, the namespace through a second controller, comes first
# in sysfs, and the user is on the other path's device
sub second_path {
    put("$sys/class/block/nvme10n1/uuid", $ns_uuid);
    put("$sys/class/block/nvme10n1/dev", '259:12');
    make_path("$sys/class/block/nvme10n1/holders");
}

setup();
second_path();
opener(4242, 'kvm', '/dev/nvme1n4');
$err = free();
like($err, qr/^\Qvolume 'vm-100-disk-0' is in use on this node: nvme1n4 is open in kvm[4242].\E/,
    'multipath=N, open through the second path\'s device: refused, naming it');
untouched('open, second path');

# host LVM activated the guest's VG on one path's device, and sees it on the
# other: one VG to deactivate
setup();
second_path();
my $vg_uuid = 'LVM-' . ('Ab3dEf' . 'gH1j' x 5 . 'kLmN0p');
partition('nvme1n4p2', '259:9');
make_path("$sys/class/block/nvme1n4p2/holders/dm-3");
put("$sys/class/block/dm-3/dm/name", 'guestvg-root');
put("$sys/class/block/dm-3/dm/uuid", $vg_uuid . ('x' x 32));
put("$sys/class/block/nvme10n1/nvme10n1p2/dev", '259:13');
make_path("$sys/class/block/nvme10n1/nvme10n1p2/holders/dm-4");
symlink("$sys/class/block/nvme10n1/nvme10n1p2", "$sys/class/block/nvme10n1p2");
put("$sys/class/block/dm-4/dm/name", 'guestvg-swap');
put("$sys/class/block/dm-4/dm/uuid", $vg_uuid . ('y' x 32));
put("$sys/class/block/dm-4/dev", '252:4');
put("$proc/swaps", "Filename\tType\tSize\tUsed\tPriority\n/dev/dm-4\tpartition\t1024\t0\t-2");
$err = free();
like($err, qr/^\Qvolume 'vm-100-disk-0' is in use on this node: nvme10n1p2 is held by dm-4\E
    \Q (guestvg-swap); nvme1n4p2 is held by dm-3 (guestvg-root). Stop\E/x,
    'multipath=N, held by device-mapper on both paths: refused, naming both');
like($err, qr/\Q(by UUID, never by name, which a host VG may share: 'vgchange -an --select\E
    \Q vg_uuid=Ab3dEf-gH1j-gH1j-gH1j-gH1j-gH1j-kLmN0p'), then retry.\E/x,
    '... one VG to deactivate');
untouched('held, both paths');
is_deeply(\@cmds, [], '... nothing taken down while one of its volumes is used as swap');

setup();
second_path();
partition('nvme1n4p2', '259:9');
make_path("$sys/class/block/nvme1n4p2/holders/dm-3");
put("$sys/class/block/dm-3/dm/name", 'guestvg-root');
$err = free();
like($err, qr/^\Qvolume 'vm-100-disk-0' is in use on this node: nvme1n4p2 is held by dm-3\E/,
    'multipath=N, held by device-mapper through the second path only: refused');
untouched('held, second path');

setup();
second_path();
$err = free();
ok(!defined($err), 'multipath=N, both paths unused: freed') or diag($err);

# Guest LVM volumes the host activated and nothing uses are taken down
# (dmsetup remove, no LVM command), then the disk is freed
sub guest_lv {
    my ($dm, $name, $lv) = @_;

    put("$sys/class/block/$dm/dm/name", $name);
    put("$sys/class/block/$dm/dm/uuid", $vg_uuid . ($lv x 32));
    put("$sys/class/block/$dm/dev", '252:' . ($dm =~ s/\D//gr));
    make_path("$sys/class/block/$dm/holders");
}

sub free_warned {
    my @warn;
    local $SIG{__WARN__} = sub { push @warn, @_ };
    my $err = free();
    return ($err, join('', @warn));
}

setup();
partition('nvme1n4p2', '259:9');
make_path("$sys/class/block/nvme1n4p2/holders/dm-3", "$sys/class/block/nvme1n4p2/holders/dm-5");
guest_lv('dm-3', 'guestvg-root', 'x');
guest_lv('dm-5', 'guestvg-swap', 'z');
my $warned;
($err, $warned) = free_warned();
ok(!defined($err), 'idle guest LVM volumes: freed') or diag($err);
is_deeply(\@cmds, ['dmsetup remove -- guestvg-root', 'dmsetup remove -- guestvg-swap'],
    '... after taking them down with dmsetup, by name, without --force');
like($warned, qr/^\Qvolume 'vm-100-disk-0': took down 'guestvg-root', 'guestvg-swap', guest LVM\E
    \Q volume(s) the host had activated on it and nothing used\E$/mx, '... and saying so');
ok(!$ontap->vol('vm_100_disk_0'), '... deleted');

# multipath=N: the guest's VG seen through both paths, idle: both taken down
setup();
second_path();
partition('nvme1n4p2', '259:9');
make_path("$sys/class/block/nvme1n4p2/holders/dm-3");
put("$sys/class/block/nvme10n1/nvme10n1p2/dev", '259:13');
make_path("$sys/class/block/nvme10n1/nvme10n1p2/holders/dm-4");
symlink("$sys/class/block/nvme10n1/nvme10n1p2", "$sys/class/block/nvme10n1p2");
guest_lv('dm-3', 'guestvg-root', 'x');
guest_lv('dm-4', 'guestvg-root2', 'y');
($err) = free_warned();
ok(!defined($err), 'multipath=N, idle guest LVM volumes on both paths: freed') or diag($err);
is(scalar(@cmds), 2, '... both taken down');

# in use, stacked, not LVM, or dmsetup failing: refused as before, the disk
# kept
for my $case (
    ['mounted', sub {
        put("$proc/self/mountinfo", "22 1 0:21 / /proc rw - proc proc rw\n"
            . "97 25 252:3 / /mnt/guest rw,relatime - ext4 /dev/mapper/guestvg-root rw");
    }, 0],
    ['open in a process', sub { opener(4301, 'qemu-img', '/dev/dm-3') }, 0],
    ['held in turn', sub { make_path("$sys/class/block/dm-3/holders/dm-9") }, 0],
    ['a snapshot layer', sub {
        put("$sys/class/block/dm-3/dm/uuid", $vg_uuid . ('x' x 32) . '-real');
    }, 0],
    ['a name dmsetup would not get as is', sub {
        put("$sys/class/block/dm-3/dm/name", '-guestvg-root');
    }, 0],
    ['dmsetup failing', sub { $dmsetup_fails = 1 }, 1],
) {
    my ($what, $prepare, $tried) = @$case;
    setup();
    partition('nvme1n4p2', '259:9');
    make_path("$sys/class/block/nvme1n4p2/holders/dm-3");
    guest_lv('dm-3', 'guestvg-root', 'x');
    $prepare->();
    ($err) = free_warned();
    like($err, qr/^\Qvolume 'vm-100-disk-0' is in use on this node: nvme1n4p2 is held by dm-3\E/,
        "guest LVM volume $what: refused");
    untouched("guest LVM volume $what");
    is(scalar(@cmds), $tried, '... ' . ($tried ? 'the removal failed' : 'nothing taken down'));
}

# the task stopped while a guest LVM volume is taken down (a 'qm destroy'
# stopped in the GUI): the delete ends there, in PVE's words, the disk kept
for my $words ('received interrupt', 'interrupted by signal') {
    setup();
    partition('nvme1n4p2', '259:9');
    make_path("$sys/class/block/nvme1n4p2/holders/dm-3",
        "$sys/class/block/nvme1n4p2/holders/dm-5");
    guest_lv('dm-3', 'guestvg-root', 'x');
    guest_lv('dm-5', 'guestvg-swap', 'z');
    $dmsetup_abort = $words;
    ($err) = free_warned();
    is($err, "$words\n", "a guest LVM volume taken down, the task stopped ('$words'): the"
        . ' delete ends with the abort');
    untouched('guest LVM volume taken down when the task stopped');
    is(scalar(@cmds), 1, '... no other volume taken down after it');
}

# the second of two removals failing: the first is said to be done, and the
# refusal names what still holds the disk, not what was taken down
setup();
partition('nvme1n4p2', '259:9');
make_path("$sys/class/block/nvme1n4p2/holders/dm-3", "$sys/class/block/nvme1n4p2/holders/dm-5");
guest_lv('dm-3', 'guestvg-root', 'x');
guest_lv('dm-5', 'guestvg-swap', 'z');
$dmsetup_fails = 'guestvg-swap';
($err, $warned) = free_warned();
like($warned, qr/^\Qvolume 'vm-100-disk-0': took down 'guestvg-root', guest LVM volume(s)\E/m,
    'guest LVM volumes, the second removal failing: the first said to be taken down');
like($err, qr/^\Qvolume 'vm-100-disk-0' is in use on this node: nvme1n4p2 is held by dm-5\E/,
    '... and the delete refused for what still holds the disk');
unlike($err, qr/dm-3|guestvg-root/, '... not for the volume taken down');
untouched('guest LVM volume whose removal failed');

# a removal reported as failed although the kernel removed the volume
# (dmsetup killed while it waited for udev): what is gone is said, and the
# disk, held by nothing, is freed
setup();
partition('nvme1n4p2', '259:9');
make_path("$sys/class/block/nvme1n4p2/holders/dm-3");
guest_lv('dm-3', 'guestvg-root', 'x');
$dmsetup_late = 'guestvg-root';
($err, $warned) = free_warned();
ok(!defined($err), 'dmsetup killed after the volume went: freed') or diag($err);
like($warned, qr/^\Qvolume 'vm-100-disk-0': took down 'guestvg-root', guest LVM\E/m,
    '... the volume said to be taken down');

# a volume found held by two others leaves nothing behind for the next delete
# of the process: an idle volume is then taken down
setup();
partition('nvme1n4p2', '259:9');
make_path("$sys/class/block/nvme1n4p2/holders/dm-3");
guest_lv('dm-3', 'guestvg-root', 'x');
make_path(map { "$sys/class/block/dm-3/holders/$_" } qw(dm-8 dm-9));
($err) = free_warned();
like($err, qr/is in use on this node/, 'guest LVM volume held by two others: refused');
setup();
partition('nvme1n4p2', '259:9');
make_path("$sys/class/block/nvme1n4p2/holders/dm-3");
guest_lv('dm-3', 'guestvg-root', 'x');
($err) = free_warned();
ok(!defined($err), '... then, in the same process, an idle one: freed') or diag($err);
is_deeply(\@cmds, ['dmsetup remove -- guestvg-root'], '... after taking it down');

# no device of it on this node, or others in use: not in use here
setup();
unlink("$sys/class/block/nvme1n4/uuid");
opener(4242, 'kvm', '/dev/nvme0n1');
$err = free();
ok(!defined($err), 'no device here: freed') or diag($err);

setup();
$err = free();
ok(!defined($err), 'device here, unused: freed') or diag($err);
ok(!$ontap->vol('vm_100_disk_0'), '... deleted');

done_testing();
