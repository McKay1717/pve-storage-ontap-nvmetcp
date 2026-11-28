package NoPmxcfs;

# Loaded by the tests that load the plugin, after it: keeps them off the
# node's pmxcfs. On a PVE node PVE::Cluster is the real one, where a lock
# would be a cluster-wide one (and one a storage on the same SVM uses), taken
# only as root and with quorum; a test that relied on it would write to
# /etc/pve, or fail as a normal user or on a node without quorum. Here the
# pmxcfs locks die instead, so a test that reaches one without replacing it
# fails everywhere, not only on a node; a test replaces one with 'local',
# with run_locked() when the code is to run as under a free lock. The node
# is taken to be quorate, whatever it is: a test of the plugin without
# quorum replaces check_cfs_quorum. The plugin's secret files (password,
# NVMe secrets) are looked for in an empty temporary directory, not in
# /etc/pve/priv/storage, where a storage of the node may share a test's
# storage ID: what a test does not save there does not exist. Its files
# under /run/ontapnvme (activation stamps, and pending reconciles the node's
# pvestatd would carry out) go to a temporary directory too, and the keyring
# it reads in /proc/keys is an empty one. A test that needs other ones sets
# them after loading this module. A warning given to the task (PVE's log_warn, which
# prints it with a prefix and writes it to the journal) is a plain warning
# here, for a test to catch like the others; @TASK_WARNINGS keeps those.

use strict;
use warnings;

use File::Temp ();

# the warnings the plugin gave to the task, in order
our @TASK_WARNINGS;

# a pmxcfs lock that is free: runs the code and, as PVE::Cluster does, leaves
# its error in $@ instead of dying
sub run_locked {
    my (undef, undef, $code, @param) = @_;

    my $res = eval { $code->(@param) };

    return $res;
}

sub import {
    return if !eval { require PVE::Cluster; 1 };

    no strict 'refs';
    no warnings 'redefine';
    for my $f (qw(cfs_lock_domain cfs_lock_storage cfs_lock_file)) {
        *{"PVE::Cluster::$f"} = sub {
            die "test reached a real pmxcfs lock ($f '" . ($_[0] // '') . "'): replace it\n";
        };
    }
    # PVE::Storage imports cfs_lock_file (its storage.cfg lock)
    *PVE::Storage::cfs_lock_file = \&PVE::Cluster::cfs_lock_file
        if defined(&PVE::Storage::cfs_lock_file);
    *PVE::Cluster::check_cfs_quorum = sub { return 1 };
    # asks pmxcfs for its versions before a file is read again: without a
    # pmxcfs (off a node) it dies, and the plugin then takes storage.cfg as
    # unreadable; a test gives the configuration through PVE::Storage::config
    *PVE::Cluster::cfs_update = sub { return };
    if (eval { require PVE::RESTEnvironment; 1 }) {
        *PVE::RESTEnvironment::log_warn = sub {
            push @TASK_WARNINGS, $_[0];
            warn $_[0];
        };
    }

    $PVE::Storage::Custom::OntapNvmeTcpPlugin::PRIV_DIR = File::Temp::tempdir(CLEANUP => 1);
    my $tmp = File::Temp::tempdir(CLEANUP => 1);
    $PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$tmp/run";
    open(my $fh, '>', "$tmp/keys") or die "cannot create $tmp/keys: $!\n";
    close($fh);
    $PVE::Storage::Custom::OntapNvmeTcpPlugin::PROC_KEYS = "$tmp/keys";
}

1;
