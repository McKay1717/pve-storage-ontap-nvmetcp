#!/usr/bin/perl

# Disk sizes: the namespace gets the size PVE asks for, rounded up to whole
# 4 KiB blocks, and 4 MiB at least: what PVE takes a TPM state to have on
# any storage, and no more than the vma reader accepts above the size of an
# archived tpmstate (a TPM state restored into less is lost at the VM's
# first stop: swtpm cannot grow its store on a block device). An EFI disk
# is the exception: it keeps the size of its variables, 128 or 528 KiB,
# which the mirror that moves the EFI disk of a running VM wants of its
# target (for a machine version before 10.0, PVE gives QEMU no size for a
# larger one). The FlexVol around it gets the namespace plus WAFL headroom
# outside its snapshot reserve, and never less than ONTAP's 20 MiB; the
# space check before an allocation asks for that FlexVol.
# volume_size_info's lookup is bounded by PVE's timeout, at least 10 s. A
# resize grows the FlexVol first and never shrinks anything; it waits for
# this node's device to show the new size. Runs against an in-memory ONTAP
# (t/lib/FakeOntap.pm) and a sysfs tree in a temporary directory. Needs
# PVE::Storage; nothing touches ONTAP, a device, /run or /etc/pve.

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

my $class = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $plan = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_size_plan;

my $KiB = 1024;
my $MiB = 1024 * $KiB;
my $GiB = 1024 * $MiB;

# -- the plan -------------------------------------------------------------------

# the namespace of a request: rounded up to a block, 4 MiB at least unless
# the request is that of an EFI disk's variables
sub ns_of {
    my ($kib) = @_;

    my $ns = int(($kib * $KiB + 4095) / 4096) * 4096;
    return $ns if $kib == 128 || $kib == 528;
    return $ns < 4 * $MiB ? 4 * $MiB : $ns;
}

# what every plan must hold, in integers: the namespace is the request
# rounded up to a block and 4 MiB at least (an EFI disk's excepted), the
# FlexVol's active space (outside the reserve) holds the namespace and its
# 5 % headroom, no FlexVol is below 20 MiB
sub plan_ok {
    my ($kib, $reserve, $what) = @_;

    my ($ns, $vol) = $plan->($kib, $reserve);
    my $req = $kib * $KiB;
    my @bad;
    push @bad, "namespace $ns not a multiple of 4096" if $ns % 4096;
    push @bad, "namespace $ns below the request $req" if $ns < $req;
    push @bad, "namespace $ns below 4 MiB" if $ns < 4 * $MiB && $kib != 128 && $kib != 528;
    push @bad, "namespace $ns, not " . ns_of($kib) . ", for the request $req"
        if $ns != ns_of($kib);
    push @bad, "FlexVol $vol not a multiple of 4096" if $vol % 4096;
    push @bad, "FlexVol $vol below 20 MiB" if $vol < 20 * $MiB;
    push @bad, "active space of FlexVol $vol below namespace $ns"
        if $vol * (100 - $reserve) < $ns * 100;
    push @bad, "active space of FlexVol $vol below namespace $ns plus 5 %"
        if $vol * (100 - $reserve) < $ns * 105;

    return ok(!@bad, $what) || diag(join("\n", @bad));
}

my @sizes = (
    [9, '9 KiB (a tpmstate restored from a file of 8704 bytes)'],
    [127, '127 KiB'],
    [128, '128 KiB (an OVMF 2m efidisk)'],
    [129, '129 KiB'],
    [528, '528 KiB (an OVMF 4m efidisk, 540672 bytes)'],
    [4 * 1024, '4 MiB (a tpmstate)'],
    [4 * 1024 + 1, '4097 KiB (not a whole block)'],
    [20 * 1024, '20 MiB (the FlexVol minimum)'],
    [10 * 1024 * 1024, '10 GiB'],
);
for my $s (@sizes) {
    my ($kib, $name) = @$s;
    # 0: no snapshot policy; 5: a policy, snapshot_reserve unset; 20 and 90
    # (ONTAP's maximum): snapshot_reserve set
    for my $reserve (0, 5, 20, 90) {
        plan_ok($kib, $reserve, "$name, reserve $reserve %");
    }
}

# the exact values: they are what ONTAP is asked for
is_deeply([$plan->(9, 0)], [4 * $MiB, 20 * $MiB], '9 KiB: 4 MiB, not 12288 bytes');
is_deeply([$plan->(17, 0)], [4 * $MiB, 20 * $MiB], '17 KiB: 4 MiB, not 20480 bytes');
is_deeply([$plan->(128, 0)], [131072, 20 * $MiB], '128 KiB, the 2m EFI variables: as asked');
is_deeply([$plan->(528, 5)], [540672, 20 * $MiB], '528 KiB, the 4m EFI variables: as asked');
is_deeply([$plan->('528', 0)], [540672, 20 * $MiB], '... given as a string');
is_deeply([$plan->(527, 0)], [4 * $MiB, 20 * $MiB], '527 KiB: 4 MiB');
is_deeply([$plan->(529, 0)], [4 * $MiB, 20 * $MiB], '529 KiB: 4 MiB');
is_deeply([$plan->(4096, 0)], [4 * $MiB, 20 * $MiB], '4 MiB: 4 MiB');
is_deeply([$plan->(4097, 0)], [4 * $MiB + 4096, 20 * $MiB], '4097 KiB: a block more');
is_deeply([$plan->(4096, 90)], [4 * $MiB, 44044288], '4 MiB, 90 % reserve: FlexVol above 20 MiB');
is_deeply([$plan->(20480, 0)], [20 * $MiB, 22020096], '20 MiB: FlexVol 105 %');
is_deeply([$plan->(20480, 5)], [20 * $MiB, 23179264], '20 MiB, 5 % reserve');
is_deeply([$plan->(10 * 1024 * 1024, 0)], [10 * $GiB, 11274289152], '10 GiB');
is_deeply([$plan->(10 * 1024 * 1024, 5)], [10 * $GiB, 11867676672], '10 GiB, 5 % reserve');
is_deeply([$plan->(10 * 1024 * 1024, 20)], [10 * $GiB, 14092861440], '10 GiB, 20 % reserve');

# What a .vma restore must stay within: PVE asks for the archived device's
# size rounded up to a KiB, and the vma reader takes a target of that size
# or up to 4 MiB more. An archived tpmstate has 8704 bytes when its source
# was a file of a VM never started and 16896 once the VM has run (swtpm 0.8),
# 4 MiB when it was a block device, 20 MiB when it was a namespace of an
# earlier release; an efidisk has the size of its OVMF variables, or 4 MiB
# when it was a logical volume.
for my $bytes (512, 8704, 16896, 131072, 540672, 4 * $MiB - 1, 4 * $MiB, 4 * $MiB + 512,
    20 * $MiB) {
    my ($ns) = $plan->(int(($bytes + 1023) / 1024), 5);
    ok($ns >= $bytes && $ns - $bytes <= 4 * $MiB,
        "a device of $bytes bytes: its namespace within the vma reader's 4 MiB tolerance");
    if ($bytes == 131072 || $bytes == 540672) {
        is($ns, $bytes, '... and of the very size of the EFI variables, for a mirror onto it');
    }
    else {
        ok($ns >= 4 * $MiB, '... and large enough for a TPM state');
    }
}

# a sweep of sizes around block and MiB boundaries, and odd large ones
my @sweep = ((1 .. 70), (1020 .. 1030), (4090 .. 4102), (20476 .. 20484), 1048575, 1048577,
    7340033, 104857601);
my @bad = grep {
    my $kib = $_;
    grep {
        my ($ns, $vol) = $plan->($kib, $_);
        $ns % 4096 || $ns != ns_of($kib) || $vol % 4096
            || $vol < 20 * $MiB || $vol * (100 - $_) < $ns * 105
    } (0, 1, 5, 33, 90)
} @sweep;
is_deeply(\@bad, [], 'every size of the sweep keeps every rule');

is_deeply([$plan->(0, 0)], [4 * $MiB, 20 * $MiB], 'size 0: the minimum');
is_deeply([$plan->(undef, undef)], [4 * $MiB, 20 * $MiB], 'size and reserve unset');
is_deeply([$plan->(20480, 95)], [$plan->(20480, 90)], 'reserve above 90 % taken as 90 %');
is_deeply([$plan->(20480, -1)], [$plan->(20480, 0)], 'negative reserve taken as 0');

# the reserve the storage's options give a new volume
my $reserve = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_snapshot_reserve_pct;
is($reserve->({}), 0, 'no snapshot policy: no reserve');
is($reserve->({ snapshot_policy => 'default' }), 5, 'a snapshot policy: ONTAP default 5 %');
is($reserve->({ snapshot_policy => 'default', snapshot_reserve => 20 }), 20,
    'snapshot_reserve wins');
is($reserve->({ snapshot_reserve => 0, snapshot_policy => 'default' }), 0,
    'snapshot_reserve 0 wins too');
is($reserve->({ snapshot_policy => 'default' }, 1), 0, 'no reserve for a volume never snapshotted');

# -- allocation -----------------------------------------------------------------

my $storeid = 'ontaptest';
my $ontap;
my @warnings;
$SIG{__WARN__} = sub { push @warnings, $_[0] };

my $tmp = File::Temp::tempdir(CLEANUP => 1);
my $sys = "$tmp/sys";
$PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = $sys;

# a clock of its own for the device wait, which then takes no time
our ($NOW, @CMDS, $RESCAN_SETS);
my $T0 = int(Time::HiRes::time());
$NOW = $T0;
# the space check, which the allocations below skip but one
my $headroom = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom;
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock = sub { return $_[2]->() };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom = sub { };
local *Time::HiRes::time = sub { return $NOW };
local *Time::HiRes::sleep = sub { $NOW += $_[0] };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub {
    my ($cmd) = @_;
    push @CMDS, join(' ', @$cmd);
    # the kernel learns the new size from the rescan, on the device of the
    # controller rescanned
    my ($ctrl) = $cmd->[-1] =~ m{\A/dev/nvme([0-9]+)\z};
    put("$sys/class/block/nvme${ctrl}n1/size", $RESCAN_SETS)
        if defined($RESCAN_SETS) && defined($ctrl);
    return 0;
};
use warnings 'redefine';

sub put {
    my ($file, $value) = @_;

    (my $dir = $file) =~ s{/[^/]+\z}{};
    make_path($dir);
    PVE::Tools::file_set_contents($file, "$value\n");
}

# the ONTAP calls made since the $n-th one, without their arguments
sub calls_since {
    my ($n) = @_;

    my @calls = @{$ontap->{calls}};
    return map { (split(/ /))[0] } @calls[$n .. $#calls];
}

sub alloc {
    my ($scfg, $kib, $name) = @_;

    return $class->alloc_image($storeid, $scfg, 100, 'raw', $name, $kib);
}

my %base = (
    type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve',
    storage_prefix => 'p1_', aggregate => 'aggr1',
);

for my $c (
    [{}, 0, 'no snapshot policy'],
    [{ snapshot_policy => 'default' }, 5, 'a snapshot policy'],
    [{ snapshot_policy => 'default', snapshot_reserve => 20 }, 20, 'snapshot_reserve 20'],
) {
    my ($opts, $pct, $what) = @$c;
    my $scfg = { %base, %$opts };
    for my $s (@sizes) {
        my ($kib, $name) = @$s;
        $ontap = FakeOntap->new();
        my $volname = alloc($scfg, $kib);
        is($volname, 'vm-100-disk-0', "$what, $name: allocated");
        my $vol = $ontap->vol('p1_vm_100_disk_0');
        my ($ns, $flexvol) = $plan->($kib, $pct);
        is($vol->{ns}{space}{size}, $ns, "$what, $name: namespace as planned");
        is($vol->{size}, $flexvol, "$what, $name: FlexVol as planned");
        is($vol->{reserve}, $pct, "$what, $name: created with a $pct % reserve");
    }
}

# a RAM-state volume is never snapshotted: no reserve from the policy alone
$ontap = FakeOntap->new();
alloc({ %base, snapshot_policy => 'default' }, 4 * 1024 * 1024 + 1, 'vm-100-state-s1');
my $state = $ontap->vol('p1_vm_100_state_s1');
is($state->{reserve}, 0, 'RAM state: no reserve');
is($state->{size}, ($plan->(4 * 1024 * 1024 + 1, 0))[1], 'RAM state: FlexVol without reserve');
is($state->{ns}{space}{size}, 4 * $GiB + 4096, 'RAM state: namespace rounded up');

# an explicit snapshot_reserve applies to it all the same, as the README says
$ontap = FakeOntap->new();
alloc({ %base, snapshot_policy => 'default', snapshot_reserve => 20 }, 4 * 1024 * 1024,
    'vm-100-state-s2');
$state = $ontap->vol('p1_vm_100_state_s2');
is($state->{reserve}, 20, 'RAM state, snapshot_reserve 20: a 20 % reserve');
is($state->{size}, ($plan->(4 * 1024 * 1024, 20))[1], '... and a FlexVol sized for it');

is_deeply(\@warnings, [], 'no warning while allocating');

# the space check before an allocation asks for the FlexVol, not the
# namespace: 10 GiB with a 20 % snapshot reserve need 14092861440 bytes
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom = $headroom;
    use warnings 'redefine';
    my $scfg = { %base, snapshot_policy => 'default', snapshot_reserve => 20 };
    my $flexvol = ($plan->(10 * 1024 * 1024, 20))[1];
    is($flexvol, 14092861440, '10 GiB, 20 % reserve: the FlexVol planned');

    $ontap = FakeOntap->new(aggr_space => { total => 100 * $GiB, used => 88 * $GiB,
        free => 12 * $GiB });
    ok(!eval { alloc($scfg, 10 * 1024 * 1024); 1 }, '12 GiB free on the aggregate: refused');
    is($@, "not enough space on storage: need 14092861440 bytes, 12884901888 available\n",
        '... for want of the FlexVol\'s size');
    is_deeply([grep { /^create_/ } calls_since(0)], [], '... before creating anything');
    is(scalar($ontap->calls_of('get_aggregate_space aggr1')), 1, '... asked of its aggregate');

    $ontap = FakeOntap->new(aggr_space => { total => 100 * $GiB, used => 0, free => $flexvol });
    is(eval { alloc($scfg, 10 * 1024 * 1024) }, 'vm-100-disk-0', 'the FlexVol fits: allocated')
        or diag($@);
    is($ontap->vol('p1_vm_100_disk_0')->{size}, $flexvol, '... with that size');

    # An API that no connection can be opened to is not a reading to skip:
    # the allocation would wait for the same dead address, and fail for
    # want of the time that wait took
    my %roomy = (aggr_space => { total => 100 * $GiB, used => 0, free => 100 * $GiB });
    my $dead = "cannot reach ONTAP API at https://10.0.0.2 on GET /api/storage/aggregates:"
        . " Can't connect to 10.0.0.2:443 (Connection timed out)\n";
    $ontap = FakeOntap->new(%roomy);
    $ontap->fail('get_aggregate_space', $dead);
    ok(!eval { alloc($scfg, 10 * 1024 * 1024); 1 },
        'no connection to the API at the space check: refused');
    is($@, $dead, '... with the error of the connection');
    is_deeply([grep { /^create_/ } calls_since(0)], [], '... before creating anything');

    # any other failure of that reading is skipped, as before
    for my $c (
        ['no reply to the space check', "cannot reach ONTAP API at https://10.0.0.2 on GET"
            . " /api/storage/aggregates: read timeout\n"],
        ['the space check refused', "ONTAP API error (403) on GET /api/storage/aggregates at"
            . " https://10.0.0.2: not authorized for that command (code 6)\n"],
    ) {
        $ontap = FakeOntap->new(%roomy);
        $ontap->fail('get_aggregate_space', $c->[1]);
        is(eval { alloc($scfg, 10 * 1024 * 1024) }, 'vm-100-disk-0',
            "$c->[0]: allocated all the same") or diag($@);
    }
}

# -- resize ---------------------------------------------------------------------

# the namespace has no device on this node unless a test puts one in sysfs
sub resize {
    my ($scfg, $bytes, $running, $volname) = @_;

    return eval {
        $class->volume_resize($scfg, $storeid, $volname // 'vm-100-disk-0', $bytes, $running);
    };
}

my $scfg = { %base, snapshot_policy => 'default' };

$ontap = FakeOntap->new();
alloc($scfg, 1025);
my $vol = $ontap->vol('p1_vm_100_disk_0');
ok(resize($scfg, 10 * $GiB), 'grown to 10 GiB') or diag($@);
is($vol->{ns}{space}{size}, 10 * $GiB, 'namespace grown');
is($vol->{size}, ($plan->(10 * 1024 * 1024, 5))[1], 'FlexVol grown as planned for its reserve');
is($vol->{autosize_max}, int($vol->{size} * 3), 'autosize ceiling raised to 300 %');
is_deeply([grep { /^(?:resize_|set_volume_autosize)/ } calls_since(0)],
    [qw(set_volume_autosize resize_volume resize_namespace)],
    'ceiling, then FlexVol, then namespace');

# the task stopped while the autosize ceiling is raised: the resize ends
# there, before anything grows
{
    my $before = scalar(@{$ontap->{calls}});
    $ontap->fail(set_volume_autosize => "interrupted by signal\n");
    ok(!resize($scfg, 12 * $GiB), 'the ceiling being raised, the task stopped: fails');
    is($@, "interrupted by signal\n", '... with the abort');
    is_deeply([grep { /^resize_/ } calls_since($before)], [], '... nothing grown');
    is($vol->{ns}{space}{size}, 10 * $GiB, '... the namespace as it was');
}

my $calls = scalar(@{$ontap->{calls}});
ok(!resize($scfg, 5 * $GiB), 'shrinking refused');
is($@, "shrinking disks is not supported ('vm-100-disk-0' has 10737418240 bytes, 5368709120"
    . " requested)\n", '... saying so');
is_deeply([grep { /^(?:resize_|set_volume_autosize)/ } calls_since($calls)], [],
    '... before changing anything');
is($vol->{ns}{space}{size}, 10 * $GiB, '... namespace kept');

$calls = scalar(@{$ontap->{calls}});
ok(resize($scfg, 10 * $GiB), 'same size: nothing to do');
is_deeply([grep { /^(?:resize_|set_volume_autosize)/ } calls_since($calls)], [],
    '... nothing resized');

ok(resize($scfg, 10 * $GiB + 1), 'one byte more');
is($vol->{ns}{space}{size}, 10 * $GiB + 4096, '... a block more');

# a FlexVol autosize grew past the target, with a higher ceiling: kept
$ontap = FakeOntap->new();
alloc($scfg, 1024 * 1024);
$vol = $ontap->vol('p1_vm_100_disk_0');
$vol->{size} = 50 * $GiB;
$vol->{autosize_max} = 150 * $GiB;
ok(resize($scfg, 2 * $GiB), 'grown while the FlexVol is larger');
is($vol->{ns}{space}{size}, 2 * $GiB, '... namespace grown');
is($vol->{size}, 50 * $GiB, '... FlexVol not shrunk');
is($vol->{autosize_max}, 150 * $GiB, '... ceiling not lowered');
is(scalar($ontap->calls_of('resize_volume')), 0, '... FlexVol not touched');
is(scalar($ontap->calls_of('set_volume_autosize')), 0, '... nor its ceiling');

# autosize off: the ceiling is left alone
$ontap = FakeOntap->new();
alloc({ %$scfg, autosize => 0 }, 1024 * 1024);
ok(resize({ %$scfg, autosize => 0 }, 2 * $GiB), 'autosize 0: grown');
is(scalar($ontap->calls_of('set_volume_autosize')), 0, '... ceiling not set');

# an EFI disk of an earlier release: 20 MiB namespace, FlexVol int(105 %)
$ontap = FakeOntap->new();
my $vuuid = $ontap->add_volume('p1_vm_100_disk_1', size => 22020096);
$ontap->{vols}{$vuuid}{ns} =
    { uuid => 'ns-legacy', name => '/vol/p1_vm_100_disk_1/p1_vm_100_disk_1',
        space => { size => 20 * $MiB } };
is(scalar($class->volume_size_info($scfg, $storeid, 'vm-100-disk-1')), 20 * $MiB,
    'legacy 20 MiB namespace: size reported as is');

# PVE's timeout (3 s for an efidisk) bounds the lookup, but never below 10 s:
# a hung management API costs such a call seconds, not two full GETs, and a
# slow one does not fail it
{
    my @bounded;
    no warnings 'redefine';
    local *FakeOntap::with_deadline = sub {
        my ($self, $secs, $code) = @_;
        my $n = scalar(@{$self->{calls}});
        my $res = $code->();
        push @bounded, [$secs, scalar(@{$self->{calls}}) - $n];
        return $res;
    };
    use warnings 'redefine';
    for my $c ([3, 10], [5, 10], [10, 10], [30, 30], [undef, undef]) {
        my ($timeout, $secs) = @$c;
        my $what = 'timeout ' . ($timeout // 'none');
        @bounded = ();
        my $n = scalar(@{$ontap->{calls}});
        is(scalar($class->volume_size_info($scfg, $storeid, 'vm-100-disk-1', $timeout)),
            20 * $MiB, "$what: size reported");
        my $lookups = scalar(@{$ontap->{calls}}) - $n;
        is_deeply(\@bounded, defined($secs) ? [[$secs, $lookups]] : [],
            defined($secs) ? "... the lookup within $secs s" : '... the lookup not bounded');
    }
}
ok(resize($scfg, 20 * $MiB, 0, 'vm-100-disk-1'), 'legacy: resized to its own size');
is($ontap->vol('p1_vm_100_disk_1')->{ns}{space}{size}, 20 * $MiB, '... namespace unchanged');
is($ontap->vol('p1_vm_100_disk_1')->{size}, 23179264,
    '... no reserve reported: FlexVol brought to the rule of the storage (5 %)');
ok(resize($scfg, 21 * $MiB, 0, 'vm-100-disk-1'), 'legacy: grown by 1 MiB');
is($ontap->vol('p1_vm_100_disk_1')->{ns}{space}{size}, 21 * $MiB, '... namespace grown');

# the FlexVol cannot grow: nothing changed, and said so
$ontap = FakeOntap->new();
alloc($scfg, 1024 * 1024);
$ontap->fail(resize_volume => "ONTAP API error (409) on PATCH /api/storage/volumes/x:"
    . " aggregate full\n");
ok(!resize($scfg, 4 * $GiB), 'FlexVol grow refused: resize fails');
like($@, qr/^cannot grow volume 'p1_vm_100_disk_0' to [0-9]+ bytes, disk left at 1073741824 bytes:/,
    '... saying the disk is unchanged');
is($ontap->vol('p1_vm_100_disk_0')->{ns}{space}{size}, $GiB, '... namespace not grown');
is(scalar($ontap->calls_of('resize_namespace')), 0, '... not even tried');

eval { $class->volume_resize($scfg, $storeid, 'vm-100-disk-0', 8 * $GiB, 0, 'snap1') };
like($@, qr/^resizing a snapshot is not supported/, 'a snapshot is never resized');

ok(!resize($scfg, 8 * $GiB, 0, 'vm-100-disk-7'), 'unknown disk');
like($@, qr/^namespace not found for 'p1_vm_100_disk_7'/, '... the old message kept');

# -- resize: this node's device ---------------------------------------------------

my $NS_UUID = '00000001-1111-2222-3333-444444444444';

sub with_device {
    my ($sectors) = @_;

    $ontap = FakeOntap->new();
    alloc($scfg, 1024 * 1024);
    $ontap->vol('p1_vm_100_disk_0')->{ns}{uuid} = $NS_UUID;
    put("$sys/class/block/nvme0n1/uuid", $NS_UUID);
    put("$sys/class/block/nvme0n1/size", $sectors);
    put("$sys/class/nvme/nvme0/state", 'live');
    make_path("$sys/class/nvme-subsystem/nvme-subsys0/nvme0");
    unlink("$sys/class/block/nvme0n1/device");
    symlink('../../nvme-subsystem/nvme-subsys0', "$sys/class/block/nvme0n1/device")
        or die "symlink: $!\n";
    ($NOW, @CMDS, $RESCAN_SETS, @warnings) = ($T0);
}

# the change notification arrives in time
with_device(2 * $GiB / 512);
ok(resize($scfg, 2 * $GiB, 1), 'device shows the new size: done') or diag($@);
is_deeply(\@CMDS, [], '... no rescan');
is($NOW, $T0, '... no wait');

# it does not: a rescan after 2 s brings it
with_device($GiB / 512);
$RESCAN_SETS = 2 * $GiB / 512;
ok(resize($scfg, 2 * $GiB, 1), 'device catches up after a rescan') or diag($@);
is_deeply(\@CMDS, ['nvme ns-rescan /dev/nvme0'], '... of its controller');
ok($NOW - $T0 >= 2 && $NOW - $T0 < 3, '... forced after 2 s');
is_deeply(\@warnings, [], '... no warning');

# never: a running VM cannot grow its disk, a stopped one is warned
with_device($GiB / 512);
ok(!resize($scfg, 2 * $GiB, 1), 'running VM, device stuck: resize fails');
like($@, qr{^namespace '/vol/p1_vm_100_disk_0/p1_vm_100_disk_0' was grown on ONTAP, but },
    '... ONTAP grown');
like($@, qr{ /dev/nvme0n1 on this node still shows 1073741824 bytes, less than the 2147483648},
    '... the device not');
like($@, qr/run 'qm rescan --vmid 100' to record it and restart the VM\n\z/, '... with the remedy');
ok($NOW - $T0 >= 15 && $NOW - $T0 < 16, '... after 15 s');
is(scalar(@CMDS), 1, '... one rescan');

with_device($GiB / 512);
ok(resize($scfg, 2 * $GiB, 0), 'stopped VM, device stuck: resize done');
is(scalar(@warnings), 1, '... with a warning');
like($warnings[0] // '', qr/still shows 1073741824 bytes, less than the 2147483648 requested/,
    '... naming both sizes');

# Without native multipath (nvme_core.multipath=N) each path is a device of
# its own, hanging off its controller: nvme0n1 and nvme10n1, sizes in
# sectors. The VM may have been given either.
sub with_two_paths {
    my ($sectors0, $sectors10) = @_;

    with_device($sectors0);
    remove_tree("$sys/class/nvme-subsystem");
    for my $c (0, 10) {
        put("$sys/class/block/nvme${c}n1/uuid", $NS_UUID);
        put("$sys/class/block/nvme${c}n1/size", $c ? $sectors10 : $sectors0);
        put("$sys/class/nvme/nvme$c/state", 'live');
        unlink("$sys/class/block/nvme${c}n1/device");
        symlink("../../nvme$c", "$sys/class/block/nvme${c}n1/device") or die "symlink: $!\n";
    }
}

# the first path's device shows the new size at once, the other's after a
# rescan of its controller
with_two_paths(2 * $GiB / 512, $GiB / 512);
$RESCAN_SETS = 2 * $GiB / 512;
ok(resize($scfg, 2 * $GiB, 1), 'multipath=N: the second path catches up after a rescan')
    or diag($@);
is_deeply(\@CMDS, ['nvme ns-rescan /dev/nvme10'], '... of its controller only');
ok($NOW - $T0 >= 2 && $NOW - $T0 < 3, '... forced after 2 s');

with_two_paths(2 * $GiB / 512, $GiB / 512);
ok(!resize($scfg, 2 * $GiB, 1), 'multipath=N, the second path stuck: resize fails');
like($@, qr{ /dev/nvme10n1 on this node still shows 1073741824 bytes, less than the 2147483648},
    '... naming its device');

with_two_paths($GiB / 512, $GiB / 512);
ok(!resize($scfg, 2 * $GiB, 1), 'multipath=N, both paths stuck: resize fails');
like($@, qr{\Q /dev/nvme0n1 (1073741824 bytes), /dev/nvme10n1 (1073741824 bytes) on this node\E
    \Q still show less than the 2147483648 requested\E}x, '... naming both');
is_deeply([sort @CMDS], ['nvme ns-rescan /dev/nvme0', 'nvme ns-rescan /dev/nvme10'],
    '... each controller rescanned once');

done_testing();
