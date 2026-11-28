#!/usr/bin/perl

# Snapshots cannot be read: path() and activate_volume refuse a snapshot name
# (path() used to return the live namespace, so a full clone "from a
# snapshot" copied today's data), volume_has_feature offers neither copy nor
# clone from a snapshot, and clone_image refuses one. Needs PVE::Storage;
# nothing touches ONTAP or /etc/pve.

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

use NoPmxcfs;

my $class = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $scfg = { type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1' };

my $api_calls = 0;
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub {
    $api_calls++;
    die "no ONTAP in this test\n";
};
use warnings 'redefine';

my $has = sub {
    my ($feature, $volname, $snap) = @_;
    return $class->volume_has_feature($scfg, $feature, 'ontaptest', $volname, $snap);
};

ok($has->('copy', 'vm-100-disk-0'), 'full clone of the current disk');
ok($has->('copy', 'base-100-disk-0'), 'full clone of a template disk');
ok(!$has->('copy', 'vm-100-disk-0', 'snap1'), 'no full clone from a snapshot');
ok($has->('clone', 'base-100-disk-0'), 'linked clone of a template disk');
ok(!$has->('clone', 'vm-100-disk-0'), 'no linked clone of a regular disk');
ok(!$has->('clone', 'vm-100-disk-0', 'snap1'), 'no linked clone from a snapshot');
ok($has->('snapshot', 'vm-100-disk-0'), 'snapshots still offered');

my $snap_err = qr/^reading snapshots is not supported by the ONTAP NVMe\/TCP plugin$/;

eval { $class->path($scfg, 'vm-100-disk-0', 'ontaptest', 'snap1') };
like($@, $snap_err, 'path() refuses a snapshot');

eval { $class->filesystem_path($scfg, 'vm-100-disk-0', 'snap1') };
like($@, $snap_err, 'filesystem_path() refuses a snapshot');

eval {
    $class->qemu_blockdev_options($scfg, 'ontaptest', 'vm-100-disk-0', undef,
        { 'snapshot-name' => 'snap1' });
};
like($@, $snap_err, 'qemu_blockdev_options refuses a snapshot');

eval { $class->activate_volume('ontaptest', $scfg, 'vm-100-disk-0', 'snap1', {}) };
like($@, $snap_err, 'activate_volume refuses a snapshot');

is($api_calls, 0, 'refused before any ONTAP call');

ok(eval { $class->deactivate_volume('ontaptest', $scfg, 'vm-100-disk-0', 'snap1', {}) },
    'deactivate_volume with a snapshot stays a no-op');

{
    my $warn = '';
    local $SIG{__WARN__} = sub { $warn .= $_[0] };
    $api_calls = 0;
    eval { $class->path($scfg, 'vm-100-disk-0', 'ontaptest', '') };
    is($api_calls, 1, 'an empty snapshot name reads the current disk');
    like($warn, qr/\(no ONTAP in this test\)/, '... (whose lookup fails here)');
}

$api_calls = 0;
eval { $class->clone_image($scfg, 'ontaptest', 'base-100-disk-0', 101, 'snap1') };
like($@, qr/^linked clones from a snapshot are not supported/, 'clone_image refuses a snapshot');
is($api_calls, 0, 'clone_image refused before any ONTAP call');

eval { $class->clone_image($scfg, 'ontaptest', 'base-100-disk-0', 101) };
like($@, qr/^no ONTAP in this test/, 'clone_image without a snapshot goes on');

done_testing();
