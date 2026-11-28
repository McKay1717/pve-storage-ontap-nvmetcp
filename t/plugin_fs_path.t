#!/usr/bin/perl

# filesystem_path() gets no storage ID, so it cannot find a namespace: it
# says so instead of failing on a missing password, and rename_snapshot (only
# used for PVE's volume-chain snapshots) is refused instead of falling back to
# the base implementation's file rename. An API client is never built without
# a storage ID. Needs PVE::Storage; nothing touches ONTAP or /etc/pve.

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
my $scfg = { type => 'ontapnvme', mgmt_ip => '10.0.0.2', username => 'pve', vserver => 'svm1' };

my $read_pw = 0;
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_read_password = sub { $read_pw++; 'pw' };
use warnings 'redefine';

my @warnings;
local $SIG{__WARN__} = sub { push @warnings, $_[0] };

eval { $class->filesystem_path($scfg, 'vm-100-disk-0') };
is($@, "filesystem_path() is not supported by the ONTAP NVMe/TCP plugin (volume"
    . " 'vm-100-disk-0'): resolving a namespace needs the storage ID, use path()\n",
    'filesystem_path() refused with the reason');

eval { $class->rename_snapshot($scfg, 'ontaptest', 'vm-100-disk-0', 'a', 'b') };
is($@, "renaming a snapshot is not supported by the ONTAP NVMe/TCP plugin\n",
    'rename_snapshot refused');

for my $id (undef, '') {
    eval { PVE::Storage::Custom::OntapNvmeTcpPlugin::_api($scfg, $id) };
    like($@, qr/^internal error: ONTAP API client requested without a storage ID$/,
        'no API client without a storage ID');
}
is($read_pw, 0, '... and no password read for it');

is_deeply(\@warnings, [], 'no warnings');

done_testing();
