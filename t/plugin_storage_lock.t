#!/usr/bin/perl

# PVE waits 10 s for its lock on a shared storage when its caller names no
# wait: the plugin's operations hold it for longer, so it waits 90 s, and
# keeps a wait its caller asks for. The pmxcfs lock is replaced: nothing
# touches /etc/pve.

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

my @locks;
{
    no warnings 'redefine';
    *PVE::Cluster::cfs_lock_storage = sub {
        my ($storeid, $timeout, $code, @param) = @_;
        push @locks, [$storeid, $timeout];
        return NoPmxcfs::run_locked($storeid, $timeout, $code, @param);
    };
}

my $P = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';

is($P->cluster_lock_storage('st1', 1, undef, sub { return "ran @_" }, 'a', 'b'), 'ran a b',
    'the code runs under the lock, with its arguments');
is_deeply(\@locks, [['st1', 90]], '... the lock waited for up to 90 s');

@locks = ();
$P->cluster_lock_storage('st1', 1, 0, sub { 1 });
is_deeply(\@locks, [['st1', 90]], 'a wait of 0 (PVE: its default) also becomes 90 s');

@locks = ();
$P->cluster_lock_storage('st1', 1, 5, sub { 1 });
is_deeply(\@locks, [['st1', 5]], 'a wait the caller asks for is kept');

my $err = do {
    local $@;
    eval { $P->cluster_lock_storage('st1', 1, undef, sub { die "boom\n" }) };
    $@;
};
is($err, "boom\n", 'an error of the code under the lock reaches the caller');

done_testing();
