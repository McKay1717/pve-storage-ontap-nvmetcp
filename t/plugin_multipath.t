#!/usr/bin/perl

# The plugin relies on native NVMe multipath (one device per namespace over
# every path). A node booted with nvme_core.multipath=N gets a warning from
# activation, hourly per storage, and goes on working. sysfs is a tree in a
# temporary directory, the stamps go to another; nothing touches ONTAP, a
# device or /run.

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
}

BEGIN {
    eval {
        require PVE::Storage;
        require PVE::Storage::Custom::OntapNvmeTcpPlugin;
        1;
    } or plan skip_all => 'needs PVE::Storage and the PVE modules it loads (a PVE node)';
}

use NoPmxcfs;

my $P = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $tmp = File::Temp::tempdir(CLEANUP => 1);
my $param = "$tmp/sys/module/nvme_core/parameters/multipath";
$PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = "$tmp/sys";
$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$tmp/run";

my $connected = 0;
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_cli_installed = sub { 1 };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api_down = sub { 1 };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_auth = sub { {} };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_ensure_connected = sub { $connected++ };
use warnings 'redefine';

my $scfg = { type => 'ontapnvme', mgmt_ip => '10.0.0.1', vserver => 'svm1', subsystem => 'pve' };

sub multipath {
    my ($value) = @_;

    remove_tree("$tmp/sys");
    return if !defined($value);
    make_path("$tmp/sys/module/nvme_core/parameters");
    PVE::Tools::file_set_contents($param, "$value\n");
}

sub activate {
    my ($id) = @_;

    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    $connected = 0;
    my $ok = eval { $P->activate_storage($id // 'st1', $scfg, {}) };
    die $@ if $@;

    return join('', @warnings);
}

$NOW = 1_800_000_000;
multipath('Y');
is(activate(), '', 'native multipath on: nothing said');

multipath(undef);
is(activate(), '', 'nvme_core not loaded: nothing said');

multipath('N');
is(activate(), "storage 'st1': native NVMe multipath is off on this node"
    . " (nvme_core.multipath=N): each path to a namespace is a device of its own, and a VM"
    . " uses one of them, with no failover when its LIF or ONTAP node goes away (takeover,"
    . " upgrade). The plugin requires native NVMe multipath: remove nvme_core.multipath=N"
    . " from /etc/modprobe.d (then 'update-initramfs -u -k all') or from the kernel command"
    . " line (/etc/default/grub, then 'update-grub'; on a node booted through"
    . " proxmox-boot-tool, /etc/kernel/cmdline or /etc/default/grub, then"
    . " 'proxmox-boot-tool refresh'), and reboot the node\n", 'off: warned');
is($connected, 1, '... and activation goes on');
$NOW += 3599;
is(activate(), '', '... not again within the hour');
like(activate('st2'), qr/^storage 'st2': native NVMe multipath is off/,
    '... hourly per storage');
$NOW += 1;
like(activate(), qr/^storage 'st1': native NVMe multipath is off/, '... but after it');

done_testing();
