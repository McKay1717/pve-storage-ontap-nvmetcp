#!/usr/bin/perl

# path() answers for a volume without a device on this node (namespace
# missing or offline on ONTAP, lookup refused, no path to the subsystem) with
# a placeholder that is never a device, and a warning: PVE calls it before
# removing a volume ('pvesm free', the GUI's Remove) and for 'qm rescan',
# which must work for such volumes. activate_volume, which PVE calls before
# any I/O, fails loudly instead, and QEMU never gets the placeholder. A
# namespace this process just created stays strict in path(). sysfs is a tree
# in a temporary directory, ONTAP an in-memory stand-in (t/lib/FakeOntap.pm);
# nothing sleeps, nothing touches a device.

use strict;
use warnings;

our @SLEPT;
BEGIN {
    *CORE::GLOBAL::sleep = sub (;$) { push @main::SLEPT, $_[0]; return $_[0] };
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
my $tmp = File::Temp::tempdir(CLEANUP => 1);
my $sys = "$tmp/sys";
$PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = $sys;
$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$tmp/run";

my ($ontap, $paths_up, $api_err);
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub {
    die $api_err if $api_err;
    return $ontap;
};
# the per-VM lock is had at once (see t/lib/NoPmxcfs.pm)
local *PVE::Cluster::cfs_lock_domain = \&NoPmxcfs::run_locked;
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_ensure_connected = sub { return () };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_connect_missing = sub { return undef };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_ns_rescan = sub { return 0 };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_paths_up = sub { return $paths_up };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_connect_opts = sub { return {} };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_find_dev_by_ontapdevices = sub { undef };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan = sub { };
# the plugin's wall-clock pauses (_pause) through the sleep() mocked above
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { sleep($_[0]) };
use warnings 'redefine';

my $scfg = { type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve' };
my $PH = '/dev/ontapnvme-unavailable/st1/vm_100_disk_0';

sub setup {
    remove_tree($sys);
    make_path("$sys/class/block");
    $ontap = FakeOntap->new();
    $ontap->add_volume('vm_100_disk_0');
    $ontap->create_namespace('vm_100_disk_0', 'vm_100_disk_0', 4096);
    $ontap->vol('vm_100_disk_0')->{ns}{status} = { state => 'online' };
    ($paths_up, $api_err, @SLEPT) = (1, undef);
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_invalidate_api_cache('st1');
}

sub device {
    my ($vol) = @_;

    make_path("$sys/class/block/nvme0n3");
    PVE::Tools::file_set_contents("$sys/class/block/nvme0n3/uuid",
        $ontap->vol($vol)->{ns}{uuid} . "\n");
}

sub with_warnings {
    my ($code) = @_;

    my $warn = '';
    local $SIG{__WARN__} = sub { $warn .= $_[0] };
    my @res = eval { $code->() };

    return ($@, $warn, @res);
}

sub path_list { return $P->path($scfg, $_[0] // 'vm-100-disk-0', 'st1') }
sub activate { return $P->activate_volume('st1', $scfg, $_[0] // 'vm-100-disk-0', undef, {}) }

# -- a volume whose namespace is gone (a stranded FlexVol) -------------------------

setup();
delete $ontap->vol('vm_100_disk_0')->{ns};
my ($err, $warn, @res) = with_warnings(\&path_list);
ok(!$err, 'namespace missing: path() does not die') or diag($err);
is_deeply(\@res, [$PH, 100, 'images'], '... placeholder, owner and type');
is($warn, "storage 'st1': volume 'vm-100-disk-0' has no device on this node (namespace not"
    . " found in volume 'vm_100_disk_0'); answering with $PH, which never exists\n",
    '... with a warning');
is_deeply(\@SLEPT, [], '... at once');
ok(!-e '/dev/ontapnvme-unavailable', '... a directory that does not exist');
($err) = with_warnings(\&activate);
is($err, "namespace not found in volume 'vm_100_disk_0'\n", 'activation fails with the reason');

# so 'pvesm free' works: path() for the owner, then free_image
($err) = with_warnings(sub {
    my (undef, $owner, $vtype) = path_list();
    die "wrong owner\n" if $owner != 100 || $vtype ne 'images';
    $P->free_image('st1', $scfg, 'vm-100-disk-0');
});
ok(!$err, '... and the volume can be freed') or diag($err);
ok(!$ontap->vol('vm_100_disk_0'), '... it is');

# -- offline on ONTAP ---------------------------------------------------------------

setup();
$ontap->vol('vm_100_disk_0')->{ns}{status} = { state => 'offline' };
($err, $warn, @res) = with_warnings(sub { scalar path_list() });
is($res[0], $PH, 'namespace offline: a placeholder');
like($warn, qr/\(namespace '\/vol\/vm_100_disk_0\/vm_100_disk_0' is offline on ONTAP - fix/,
    '... with the reason');
($err) = with_warnings(\&activate);
like($err, qr/^namespace '\/vol\/vm_100_disk_0\/vm_100_disk_0' is offline on ONTAP - fix the/,
    'activation fails with the reason');

# -- the lookup is refused ----------------------------------------------------------

setup();
$api_err = "ONTAP API error (401) on GET /api/svm/svms at https://10.0.0.2: denied\n";
($err, $warn, @res) = with_warnings(sub { scalar path_list() });
is($res[0], $PH, 'lookup refused: a placeholder');
like($warn, qr/\(ONTAP API error \(401\) on GET/, '... with the reason');
($err) = with_warnings(\&activate);
like($err, qr/^ONTAP API error \(401\)/, 'activation fails with it');

# -- online, but no device here -------------------------------------------------------

setup();
$paths_up = 0;
($err, $warn, @res) = with_warnings(sub { scalar path_list() });
is($res[0], $PH, 'no path to the subsystem: a placeholder');
is_deeply(\@SLEPT, [], '... at once');
like($warn, qr/not visible: this node has no path to subsystem 'pve'\); answering/,
    '... with the reason');

setup();
($err, $warn, @res) = with_warnings(sub { scalar path_list() });
is($res[0], $PH, 'paths up, no device: a placeholder');
is_deeply(\@SLEPT, [1, 2, 4, 8], '... after waiting for it, as before');
($err) = with_warnings(\&activate);
like($err, qr/ not visible on this node after fabric rescan - check NVMe\/TCP connectivity/,
    'activation fails with the reason');

# -- the device is there ---------------------------------------------------------------

setup();
device('vm_100_disk_0');
($err, $warn, @res) = with_warnings(\&activate);
ok(!$err && !$warn, 'device here: activated') or diag($err . $warn);
$ontap->{calls} = [];
($err, $warn, @res) = with_warnings(\&path_list);
is_deeply(\@res, ['/dev/nvme0n3', 100, 'images'], '... path() answers it');
is_deeply($ontap->{calls}, [], '... from what activation found, without ONTAP');
my $opts = $P->qemu_blockdev_options($scfg, 'st1', 'vm-100-disk-0', undef, {});
is_deeply($opts, { driver => 'host_device', filename => '/dev/nvme0n3' }, '... QEMU gets it');

# -- QEMU never gets the placeholder ------------------------------------------------

setup();
$ontap->vol('vm_100_disk_0')->{ns}{status} = { state => 'offline' };
($err) = with_warnings(sub { $P->qemu_blockdev_options($scfg, 'st1', 'vm-100-disk-0', undef, {}) });
like($err, qr/^\Qvolume 'vm-100-disk-0' of storage 'st1' cannot be attached: namespace\E
    \Q '\/vol\/vm_100_disk_0\/vm_100_disk_0' is offline on ONTAP\E/x,
    'qemu_blockdev_options refuses the placeholder, with the reason');

# -- a namespace this process just created: strict ------------------------------------

setup();
my $name = $P->alloc_image('st1', $scfg, 100, 'raw', 'vm-100-disk-5', 1024);
is($name, 'vm-100-disk-5', 'allocated');
($err, $warn, @res) = with_warnings(sub { scalar path_list('vm-100-disk-5') });
like($err, qr/^\QNVMe device for namespace '\/vol\/vm_100_disk_5\/vm_100_disk_5'\E.*
    \Q not visible on this node after fabric rescan\E/x,
    '... path() of it fails as activation would');
device('vm_100_disk_5');
($err, $warn, @res) = with_warnings(sub { scalar path_list('vm-100-disk-5') });
is($res[0], '/dev/nvme0n3', '... and finds it once it shows');

# -- the placeholder ------------------------------------------------------------------

is(PVE::Storage::Custom::OntapNvmeTcpPlugin::_unavailable_path('st-2.a', 'gold_vm_1_disk_0'),
    '/dev/ontapnvme-unavailable/st-2.a/gold_vm_1_disk_0', 'placeholder: storage and volume');
is(PVE::Storage::Custom::OntapNvmeTcpPlugin::_unavailable_path('..', 'a/../b'),
    '/dev/ontapnvme-unavailable/_../a_.._b', '... never a traversal');
is(PVE::Storage::Custom::OntapNvmeTcpPlugin::_unavailable_path('st1', ''),
    '/dev/ontapnvme-unavailable/st1/_', '... never empty');

eval { $P->path($scfg, 'vm-100-disk-0', undef) };
like($@, qr/^internal error: path\(\) of volume 'vm-100-disk-0' without a storage ID/,
    'path() without a storage ID: an internal error');

done_testing();
