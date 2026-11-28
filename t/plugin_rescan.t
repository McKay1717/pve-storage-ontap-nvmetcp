#!/usr/bin/perl

# 'nvme connect-all' leaves connected controllers alone, so a namespace
# mapped meanwhile only shows up on them through ONTAP's change
# notification. After an allocation or a clone, the node that mapped the
# namespace gives it a second, then has the live controllers of the
# storage's subsystem (and only those) rescan; path() rescans when it cannot
# find a device, twice. Neither dies for a portal it cannot reach. A device
# of the namespace left under a subsystem ONTAP no longer maps it to is
# rescanned away, or refused, never handed out; one under a subsystem it is
# still mapped to (a handoff by an earlier release) is used. With no path
# live, activation warns that the disk's I/O waits, or its error names the
# paths. sysfs is a tree in a temporary directory, nvme-cli, the probe and
# the REST client
# are stand-ins; nothing touches ONTAP, a device or /run.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use File::Path qw(make_path remove_tree);
use File::Temp ();
use Test::More;

our $NOW;
BEGIN {
    *CORE::GLOBAL::time = sub () { return $main::NOW // CORE::time() };
    *CORE::GLOBAL::sleep = sub { $main::NOW += $_[0] if defined($main::NOW); return $_[0] };
}

BEGIN {
    eval {
        require PVE::Storage;
        require PVE::Storage::Custom::OntapNvmeTcpPlugin;
        1;
    } or plan skip_all => 'needs PVE::Storage and the PVE modules it loads (a PVE node)';
}

use NoPmxcfs;

package FakeRescanApi {
    our ($ns, @lifs, $maps, $map_reads);

    sub with_timeout { return $_[2]->() }
    sub with_deadline { return $_[2]->() }
    sub get_namespace_by_name { return $ns }
    sub get_namespace_subsystem_map {
        $map_reads++;
        return [map { { subsystem => { name => $_, uuid => "u-$_" } } } @{$maps // []}];
    }
    sub list_namespaces { return [] }
    sub get_nvme_lifs { return [map { { ip => $_ } } @lifs] }
}

my $NQN = 'nqn.1992-08.com.netapp:sn.aaa:subsystem.pve';
my $UUID = '00000001-1111-2222-3333-444444444444';

my $tmp = File::Temp::tempdir(CLEANUP => 1);
my $sys = "$tmp/sys";
$PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = $sys;
$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$tmp/run";

sub put {
    my ($file, $value) = @_;

    (my $dir = $file) =~ s{/[^/]+\z}{};
    make_path($dir);
    PVE::Tools::file_set_contents($file, "$value\n");
}

sub ctrl {
    my ($name, $traddr, $state, $nqn, $transport) = @_;

    my %attr = (
        transport => $transport // 'tcp', state => $state, subsysnqn => $nqn // $NQN,
        address => "traddr=$traddr,trsvcid=4420",
    );
    put("$sys/class/nvme/$name/$_", $attr{$_}) for keys %attr;
}

my (@cmds, @probes, $appear_after, $on_rescan);
my $api = bless {}, 'FakeRescanApi';
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { $api };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_auth = sub { {} };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { 'nqn.host1' };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_portal_reachable = sub {
    push @probes, $_[0];
    return 0;
};
local *Time::HiRes::sleep = sub { $NOW += $_[0] };
local *Time::HiRes::time = sub { return $NOW // CORE::time() };
# the plugin's wall-clock pauses (_pause) through the sleep() mocked above
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { sleep($_[0]) };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub {
    my ($cmd) = @_;
    my $line = join(' ', @$cmd);
    push @cmds, $line;
    # the namespace shows up once the controllers rescanned often enough
    if ($line =~ /^nvme ns-rescan / && defined($appear_after) && --$appear_after == 0) {
        put("$sys/class/block/nvme0n7/uuid", $UUID);
    }
    $on_rescan->($1) if $on_rescan && $line =~ m{^nvme ns-rescan /dev/(\S+)};
    die "command '$line' failed: exit code 1\n" if $line =~ /ontapdevices/;
};
use warnings 'redefine';

my $scfg = { mgmt_ip => '10.0.0.1', vserver => 'svm1', subsystem => 'pve' };

sub setup {
    remove_tree($sys, "$tmp/run");
    ctrl('nvme0', '10.1.0.1', 'live');
    ctrl('nvme1', '10.1.0.2', 'live');
    ctrl('nvme2', '10.1.0.3', 'connecting');
    ctrl('nvme3', '10.1.0.1', 'live', 'nqn.1992-08.com.netapp:sn.aaa:subsystem.other');
    ctrl('nvme4', '0000:01:00.0', 'live', 'nqn.local', 'pcie');
    @FakeRescanApi::lifs = ('10.1.0.1', '10.1.0.2', '10.1.0.3');
    (@cmds, @probes) = ();
    ($appear_after, $on_rescan, $FakeRescanApi::maps, $FakeRescanApi::map_reads) = ();
    $NOW = 1_800_000_000;
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_invalidate_api_cache('st1');
}

sub with_warnings {
    my ($code) = @_;

    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    my @res = eval { $code->() };

    return ($@, join('', @warnings), @res);
}

my $rescan = sub {
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan($scfg, $api, 'st1', $NQN, $UUID);
};

# -- after an allocation or a clone -------------------------------------------------

setup();
put("$sys/class/block/nvme0n7/uuid", $UUID);
my ($err, $warn) = with_warnings($rescan);
is_deeply(\@cmds, [], 'new namespace already visible: no rescan');
is($warn, '', '... quietly');

setup();
$NOW = 1_800_000_000;
($err, $warn) = with_warnings($rescan);
is_deeply(\@cmds, ['nvme ns-rescan /dev/nvme0', 'nvme ns-rescan /dev/nvme1'],
    'not visible: the live controllers of the subsystem rescan, those only');
is($NOW, 1_800_000_001, '... after a second');
ok(!$err, '... without dying') or diag($err);

setup();
@FakeRescanApi::lifs = ('10.1.0.1', '10.1.0.2', '10.1.0.3', '10.1.0.9');
($err, $warn) = with_warnings($rescan);
is_deeply(\@probes, ['10.1.0.9'], 'a portal without a path is tried');
ok(!$err, '... unreachable: no error') or diag($err);
like($warn, qr/^storage 'st1': 1 of 4 NVMe\/TCP portals have no path/m, '... a warning');
is_deeply(\@cmds, ['nvme ns-rescan /dev/nvme0', 'nvme ns-rescan /dev/nvme1'], '... rescan');

setup();
remove_tree("$sys/class/nvme");
@FakeRescanApi::lifs = ();
($err, $warn) = with_warnings($rescan);
ok(!$err, 'no portal, no path: no error') or diag($err);
like($warn, qr/^storage 'st1': cannot connect to the NVMe\/TCP portals: no NVMe\/TCP portals/,
    '... a warning');

# -- path() cannot find the device ------------------------------------------------------

$FakeRescanApi::ns = { uuid => $UUID, name => '/vol/vm_100_disk_0/vm_100_disk_0',
    status => { state => 'online' } };
my $path = sub {
    return scalar(PVE::Storage::Custom::OntapNvmeTcpPlugin->path($scfg, 'vm-100-disk-0', 'st1'));
};

setup();
$appear_after = 4; # the second rescan, on two controllers
my ($perr, $pwarn, $dev) = with_warnings($path);
is($dev, '/dev/nvme0n7', 'path(): found after the second rescan') or diag($perr);
is(scalar(grep { /^nvme ns-rescan/ } @cmds), 4, '... two rescans of the two live controllers');
is($NOW - 1_800_000_000, 7, '... (made 3 s in) at the next look, 7 s in');

my $activate = sub {
    return PVE::Storage::Custom::OntapNvmeTcpPlugin->activate_volume(
        'st1', $scfg, 'vm-100-disk-0', undef, {},
    );
};

setup();
($perr) = with_warnings($activate);
like($perr, qr/^\QNVMe device for namespace '\/vol\/vm_100_disk_0\/vm_100_disk_0' (uuid=$UUID)\E
    \Q not visible on this node after fabric rescan\E/x, 'never shows up: activation fails');
is(scalar(grep { /^nvme ns-rescan/ } @cmds), 4, '... after two rescans');
is($NOW - 1_800_000_000, 15, '... and 15 s');

# no path live, each one coming back (the kernel never gives up on ONTAP's,
# ctrl_loss_tmo -1): the device native multipath keeps is used, with a
# warning; without one, the error names the paths
setup();
put("$sys/class/nvme/$_/state", 'connecting') for qw(nvme0 nvme1);
put("$sys/class/block/nvme0n7/uuid", $UUID);
($perr, $pwarn) = with_warnings($activate);
ok(!$perr, 'no path live, the device there: activation goes on') or diag($perr);
is($pwarn, "volume 'vm-100-disk-0': no NVMe/TCP path to subsystem 'pve' is live on this node"
    . " (nvme0 (10.1.0.1, connecting), nvme1 (10.1.0.2, connecting), nvme2 (10.1.0.3,"
    . " connecting)): its I/O waits until the kernel has one back\n", '... saying its I/O waits');

setup();
put("$sys/class/nvme/$_/state", 'connecting') for qw(nvme0 nvme1);
($perr) = with_warnings($activate);
is($perr, "NVMe device for namespace '/vol/vm_100_disk_0/vm_100_disk_0' (uuid=$UUID) not"
    . " visible on this node after fabric rescan - no path to subsystem 'pve' is live on this"
    . " node, the kernel is bringing them back: nvme0 (10.1.0.1, connecting), nvme1 (10.1.0.2,"
    . " connecting), nvme2 (10.1.0.3, connecting)\n", 'no path live, no device: the error names'
    . ' the paths');

setup();
put("$sys/class/block/nvme0n7/uuid", $UUID);
($perr, $pwarn) = with_warnings($activate);
ok(!$perr && $pwarn eq '', 'a path live: no warning') or diag($perr, $pwarn);

setup();
($perr, $pwarn, $dev) = with_warnings($path);
is($dev, '/dev/ontapnvme-unavailable/st1/vm_100_disk_0', 'path(): a placeholder instead');
like($pwarn, qr/^\Qstorage 'st1': volume 'vm-100-disk-0' has no device on this node (NVMe\E
    \Q device for namespace '\/vol\/vm_100_disk_0\/vm_100_disk_0' (uuid=$UUID) not visible on\E
    \Q this node after fabric rescan\E/mx, '... with the reason');
is($NOW - 1_800_000_000, 15, '... after the same wait');

setup();
@FakeRescanApi::lifs = ('10.1.0.9');
remove_tree("$sys/class/nvme");
PVE::Storage::Custom::OntapNvmeTcpPlugin::_stamp_due('st1', 'path-10.1.0.9', 60);
($perr) = with_warnings($activate);
is_deeply(\@probes, ['10.1.0.9'], 'activation: a portal without a path is tried,'
    . ' even when tried a moment ago');
like($perr, qr/this node has no path to subsystem 'pve', and connecting failed: 10\.1\.0\.9:/,
    '... and fails at once without one');
is($NOW, 1_800_000_000, '... without waiting');

# -- a device left under the subsystem the namespace was moved from -------------------

# nvme9n1: a head of the namespace under subsystem 'other' (nvme-subsys1, whose
# controller nvme3 is live), from before ontapnvme-move mapped it to 'pve'
sub stale_head {
    put("$sys/class/block/nvme9n1/uuid", $UUID);
    make_path("$sys/class/nvme-subsystem/nvme-subsys1/nvme3");
    put("$sys/class/nvme-subsystem/nvme-subsys1/subsysnqn",
        'nqn.1992-08.com.netapp:sn.aaa:subsystem.other');
    symlink('../../nvme-subsystem/nvme-subsys1', "$sys/class/block/nvme9n1/device")
        or die "symlink: $!\n";
}

sub path_of {
    my ($volname) = @_;

    return with_warnings(sub {
        scalar(PVE::Storage::Custom::OntapNvmeTcpPlugin->path($scfg, $volname, 'st1'));
    });
}

# no longer mapped there: rescanned away, then the device through 'pve'
setup();
stale_head();
$FakeRescanApi::maps = ['pve'];
$on_rescan = sub {
    my ($ctrl) = @_;
    remove_tree("$sys/class/block/nvme9n1") if $ctrl eq 'nvme3';
    put("$sys/class/block/nvme0n7/uuid", $UUID)
        if $ctrl eq 'nvme0' && !-e "$sys/class/block/nvme9n1";
};
($perr, $pwarn, $dev) = path_of('vm-101-disk-0');
is($dev, '/dev/nvme0n7', 'device left under another subsystem: the one through the storage\'s')
    or diag($perr, $pwarn);
is_deeply([(grep { /ns-rescan/ } @cmds)[0 .. 2]],
    ['nvme ns-rescan /dev/nvme3', 'nvme ns-rescan /dev/nvme0', 'nvme ns-rescan /dev/nvme1'],
    '... once the old subsystem\'s controller dropped the old one');

# ... and it does not go: said, with the remedy
setup();
stale_head();
$FakeRescanApi::maps = ['pve'];
($perr) = with_warnings(sub {
    PVE::Storage::Custom::OntapNvmeTcpPlugin->activate_volume(
        'st1', $scfg, 'vm-102-disk-0', undef, {},
    );
});
is($perr, "namespace '/vol/vm_100_disk_0/vm_100_disk_0' is no longer mapped to subsystem"
    . " 'other' on ONTAP, but this node still shows it as /dev/nvme9n1 through that subsystem"
    . " (nqn.1992-08.com.netapp:sn.aaa:subsystem.other): its device through subsystem 'pve'"
    . " appears only once that one is gone. Run 'nvme ns-rescan /dev/nvme3' on this node, then"
    . " try again\n", 'stays: activation fails, saying why');
is_deeply(\@cmds, ['nvme ns-rescan /dev/nvme3'], '... after a rescan of its controller');
is($NOW - 1_800_000_000, 3, '... and 3 s');

# without native multipath (nvme_core.multipath=N), one device per path under
# 'other' (nvme3n1, nvme5n1, nvme6n1 of controllers nvme3, nvme5, nvme6), each
# dropped by its own controller's rescan only; the kernel attaches the
# namespace through 'pve' once none is left
my $OTHER = 'nqn.1992-08.com.netapp:sn.aaa:subsystem.other';
my @PATHS = ([qw(nvme3n1 nvme3)], [qw(nvme5n1 nvme5)], [qw(nvme6n1 nvme6)]);

sub stale_paths {
    my (@paths) = @_;

    ctrl('nvme5', '10.1.0.2', 'live', $OTHER);
    ctrl('nvme6', '10.1.0.3', 'live', $OTHER);
    for my $p (@paths) {
        my ($dev, $ctrl) = @$p;
        put("$sys/class/block/$dev/uuid", $UUID);
        symlink("../../nvme/$ctrl", "$sys/class/block/$dev/device") or die "symlink: $!\n";
    }
}

setup();
stale_paths(@PATHS);
$FakeRescanApi::maps = ['pve'];
$on_rescan = sub {
    my ($ctrl) = @_;
    for my $p (@PATHS) {
        remove_tree("$sys/class/block/$p->[0]") if $ctrl eq $p->[1];
    }
    put("$sys/class/block/nvme0n7/uuid", $UUID)
        if $ctrl eq 'nvme0' && !grep { -e "$sys/class/block/$_->[0]" } @PATHS;
};
($perr, $pwarn, $dev) = path_of('vm-104-disk-0');
is($dev, '/dev/nvme0n7', 'multipath=N, a device per path left under another subsystem: the'
    . ' one through the storage\'s') or diag($perr, $pwarn);
is_deeply([sort grep { m{/nvme[356]$} } map { /^nvme ns-rescan (\S+)/ ? $1 : () } @cmds],
    ['/dev/nvme3', '/dev/nvme5', '/dev/nvme6'],
    '... once every controller of the old subsystem dropped its own');

# ... and they do not go: all of them said, with every controller to rescan
setup();
stale_paths(@PATHS[0, 1]);
$FakeRescanApi::maps = ['pve'];
($perr) = with_warnings(sub {
    PVE::Storage::Custom::OntapNvmeTcpPlugin->activate_volume(
        'st1', $scfg, 'vm-105-disk-0', undef, {},
    );
});
is($perr, "namespace '/vol/vm_100_disk_0/vm_100_disk_0' is no longer mapped to subsystem"
    . " 'other' on ONTAP, but this node still shows it as /dev/nvme3n1, /dev/nvme5n1 through"
    . " that subsystem ($OTHER): its device through subsystem 'pve' appears only once those are"
    . " gone. Run 'nvme ns-rescan /dev/nvme3' and 'nvme ns-rescan /dev/nvme5' and 'nvme"
    . " ns-rescan /dev/nvme6' on this node, then try again\n",
    'multipath=N, they stay: activation fails, naming them all');

# a device of the namespace under 'other' that shows up while the device
# through 'pve' is awaited (the old subsystem's controller reconnected): not
# handed out, rescanned away like the first
setup();
stale_paths($PATHS[0]);
$FakeRescanApi::maps = ['pve'];
my $pve_rescans = 0;
$on_rescan = sub {
    my ($ctrl) = @_;
    for my $p (@PATHS) {
        remove_tree("$sys/class/block/$p->[0]") if $ctrl eq $p->[1];
    }
    return if $ctrl ne 'nvme0';
    if (++$pve_rescans == 1) {
        stale_paths($PATHS[1]);
    }
    elsif (!grep { -e "$sys/class/block/$_->[0]" } @PATHS) {
        put("$sys/class/block/nvme0n7/uuid", $UUID);
    }
};
($perr, $pwarn, $dev) = path_of('vm-106-disk-0');
is($dev, '/dev/nvme0n7', 'a stale device shows up while waiting: not handed out')
    or diag($perr, $pwarn);
is(scalar(grep { $_ eq 'nvme ns-rescan /dev/nvme5' } @cmds), 2,
    '... its controller rescanned again once it was found');

# still mapped there (handed off by an earlier release): the device to use
setup();
stale_head();
$FakeRescanApi::maps = ['other'];
($perr, $pwarn, $dev) = path_of('vm-103-disk-0');
is($dev, '/dev/nvme9n1', 'still mapped to the other subsystem: its device') or diag($perr);
is_deeply(\@cmds, [], '... nothing rescanned');
is($FakeRescanApi::map_reads, 1, '... once its maps were read');
($perr, $pwarn, $dev) = path_of('vm-103-disk-0');
is($dev, '/dev/nvme9n1', '... and again a moment later');
is($FakeRescanApi::map_reads, 1, '... from what this process knows');

# path() forces the attempt once a minute per storage in a process
setup();
$NOW = 1_800_001_000;
@FakeRescanApi::lifs = ('10.1.0.9');
remove_tree("$sys/class/nvme");
PVE::Storage::Custom::OntapNvmeTcpPlugin::_stamp_due('st1', 'path-10.1.0.9', 60);
($perr, $pwarn, $dev) = with_warnings($path);
is_deeply(\@probes, ['10.1.0.9'], 'path(): a portal without a path is tried at once');
like($dev, qr{^/dev/ontapnvme-unavailable/}, '... no path: a placeholder');
@probes = ();
with_warnings($path);
is_deeply(\@probes, [], '... not again a moment later');
$NOW += 61;
with_warnings($path);
is_deeply(\@probes, ['10.1.0.9'], '... but a minute later');

done_testing();
