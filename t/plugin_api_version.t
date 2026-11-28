#!/usr/bin/perl

# api(): the storage API version reported to PVE is the host's APIVER while it
# lies within the range this plugin supports (12-16), clamped to the nearest
# end otherwise. A loader whose APIVER is below 12 then rejects the plugin as
# newer than itself. PVE::Storage is not loaded here: its APIVER constant
# would be inlined into the plugin, the test defines its own per case.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use Test::More;

BEGIN {
    eval {
        require PVE::Storage::Custom::OntapNvmeTcpPlugin;
        1;
    } or plan skip_all => 'needs PVE::Storage and the PVE modules it loads (a PVE node)';
}

use NoPmxcfs;

my $class = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';

is($class->api(), 16, 'no APIVER available: the supported maximum');

my %want = (11 => 16, 12 => 12, 13 => 13, 14 => 14, 15 => 15, 16 => 16, 17 => 16, 20 => 16);
for my $hostver (sort { $a <=> $b } keys %want) {
    no warnings 'redefine';
    local *PVE::Storage::APIVER = sub { return $hostver };
    is($class->api(), $want{$hostver}, "host APIVER $hostver: api() $want{$hostver}");
}

done_testing();
