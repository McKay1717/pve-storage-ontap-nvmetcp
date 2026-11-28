#!/usr/bin/perl

# clone_image takes a template's missing pve_base snapshot (interrupted
# templating, or deleted) under the template's lock instead of failing every
# linked clone. Runs against an in-memory ONTAP (t/lib/FakeOntap.pm). Needs
# PVE::Storage; nothing touches ONTAP, the NVMe fabric or /etc/pve.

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
my $scfg = { type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve' };

# PVE::Storage registers an installed plugin itself (find_free_diskname needs
# its plugin data); one loaded from the sources is registered here
if (!eval { PVE::Storage::Plugin->lookup('ontapnvme') }) {
    $class->register();
    PVE::Storage::Plugin->init();
}

my ($ontap, @locks);
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock = sub {
    push @locks, $_[1];
    return $_[2]->();
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_connect_opts = sub { return {} };
use warnings 'redefine';

my @warnings;
$SIG{__WARN__} = sub { push @warnings, $_[0] };

sub setup {
    my (%opt) = @_;
    $ontap = FakeOntap->new();
    $ontap->add_volume('base_100_disk_0',
        ns => { uuid => 'ns-base', name => '/vol/base_100_disk_0/vm_100_disk_0' });
    $ontap->put_snapshot('base_100_disk_0', 'pve_base') if $opt{with_base_snap};
    @warnings = ();
    @locks = ();
}

sub clone {
    return eval { $class->clone_image($scfg, $storeid, 'base-100-disk-0', 101) };
}

setup(with_base_snap => 1);
is(clone(), 'base-100-disk-0/vm-101-disk-0', 'linked clone of a complete template');
is(scalar($ontap->calls_of('create_snapshot')), 0, 'no snapshot taken');
is(($ontap->calls_of('clone_volume'))[0], 'clone_volume vm_101_disk_0 base_100_disk_0 pve_base',
    'cloned from pve_base');
ok(!grep({ $_ == 100 } @locks), "template's lock not needed");

setup();
is(clone(), 'base-100-disk-0/vm-101-disk-0', 'template without pve_base: clone made')
    or diag($@);
is_deeply($ontap->snap_names('base_100_disk_0'), ['pve_base'], 'pve_base taken');
is($locks[0], 100, "... under the template's lock");
is(
    $warnings[0],
    "base volume 'base_100_disk_0' had no 'pve_base' snapshot (templating was interrupted, or"
        . " it was deleted): took it for this linked clone\n",
    '... with a warning',
);
is(clone(), 'base-100-disk-0/vm-101-disk-1', 'next clone');
is(scalar($ontap->calls_of('create_snapshot')), 1, '... finds it');

setup();
$ontap->fail('create_snapshot',
    "ONTAP API error (403) on POST /api/storage/volumes/x/snapshots: denied\n");
ok(!defined(clone()), 'snapshot cannot be taken: clone fails');
my $want = "base volume 'base_100_disk_0' has no 'pve_base' snapshot to clone from, and taking"
    . " it failed: ONTAP API error (403)";
like($@, qr/^\Q$want\E/, '... saying why');
is(scalar($ontap->calls_of('clone_volume')), 0, 'nothing cloned');

setup();
$ontap->fail('create_snapshot', "cannot reach ONTAP API at https://10.0.0.2: timeout\n",
    after => 1);
is(clone(), 'base-100-disk-0/vm-101-disk-0', 'snapshot taken despite a lost reply: clone made');

done_testing();
