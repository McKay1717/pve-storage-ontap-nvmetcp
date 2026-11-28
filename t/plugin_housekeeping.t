#!/usr/bin/perl

# The housekeeping sweeps (volumes near their autosize ceiling every 5
# minutes, objects stranded by interrupted operations and other storages
# sharing the prefix hourly) run from status(), pvestatd's poll, never from
# activation, which every VM start runs, and at most once per period on the
# node: a stamp file per storage and sweep, which every process of the node
# honours (child processes stand in for them here). The stranded-object
# sweep reaps empty CGs only with quorum and does not wait long for a VM's
# lock. The REST client is a stand-in, the stamps go to a temporary
# directory; nothing touches ONTAP, /run or /etc/pve.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use Fcntl qw(:flock);
use File::Temp ();
use POSIX ();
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

use FakeOntap;
use NoPmxcfs;

package FakeHkApi {
    our ($space, @bounds);
    our ($timeout, $deadline);

    sub with_timeout {
        my ($self, $t, $code) = @_;
        local $timeout = $t;
        return $code->();
    }

    sub with_deadline {
        my ($self, $secs, $code) = @_;
        local $deadline = $secs;
        return $code->();
    }

    sub get_aggregate_space { return $space }
}

my $P = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $tmp = File::Temp::tempdir(CLEANUP => 1);
my $run = "$tmp/run";
$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = $run;

my $due = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_stamp_due;

# what _stamp_due answers in another process of the node
sub in_child {
    my ($code) = @_;

    my $pid = fork() // die "fork: $!\n";
    if (!$pid) {
        my $res = eval { $code->() };
        POSIX::_exit(defined($res) ? ($res ? 1 : 0) : 2);
    }
    waitpid($pid, 0);

    return $? >> 8;
}

# -- the stamp ----------------------------------------------------------------

$NOW = 1_800_000_000;
is($due->('st1', 'sweep', 60), 1, 'first time: due');
my $stamp = "$run/st1\@sweep";
ok(-f $stamp, '... stamped');
is((stat($run))[2] & 07777, 0700, '... in a directory of mode 0700');
is((stat($stamp))[2] & 07777, 0600, '... with mode 0600');
is((stat($stamp))[9], $NOW, '... dated now');
is($due->('st1', 'sweep', 60), 0, 'again: not due');
is(in_child(sub { $due->('st1', 'sweep', 60) }), 0, '... nor in another process');
is(in_child(sub { $due->('st2', 'sweep', 60) }), 1, 'another storage: due');
is(in_child(sub { $due->('st1', 'other', 60) }), 1, 'another task: due');

$NOW += 59;
is(in_child(sub { $due->('st1', 'sweep', 60) }), 0, '59 s later: not due');
$NOW += 1;
is(in_child(sub { $due->('st1', 'sweep', 60) }), 1, '60 s later: due in another process');
is($due->('st1', 'sweep', 60), 0, '... which stamped it for this one too');

PVE::Tools::file_set_contents("$run/st5\@sweep", "1\n");
utime($NOW + 30, $NOW + 30, "$run/st5\@sweep");
is(in_child(sub { $due->('st5', 'sweep', 7200) }), 0, 'stamp 30 s ahead: not due');
utime($NOW + 3600, $NOW + 3600, "$run/st5\@sweep");
is(in_child(sub { $due->('st5', 'sweep', 7200) }), 1, 'stamp an hour ahead (clock step): due');

$NOW += 600;
{
    open(my $fh, '<', $stamp) or die "$stamp: $!\n";
    flock($fh, LOCK_EX) or die "flock: $!\n";
    is(in_child(sub { $due->('st1', 'sweep', 60) }), 0, 'another process holds the lock: not due');
}
is(in_child(sub { $due->('st1', 'sweep', 60) }), 1, '... released: due');

# a stamp created by a process that was killed before it wrote it
PVE::Tools::file_set_contents("$run/st3\@sweep", '');
is(in_child(sub { $due->('st3', 'sweep', 60) }), 1, 'empty stamp: due');

is($due->('../x', 'sweep', 60), 0, 'malformed storage ID: never due');
is($due->('st1', 'a/b', 60), 0, 'malformed task: never due');

{
    # /run not writable: this process's memory decides
    local $PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$stamp/x";
    is($due->('st4', 'sweep', 60), 1, 'no stamp possible: due');
    is($due->('st4', 'sweep', 60), 0, '... once per period in this process');
    $NOW += 60;
    is($due->('st4', 'sweep', 60), 1, '... and again after it');
}

# -- status() sweeps, node-wide -----------------------------------------------

my $scfg = {
    type => 'ontapnvme', mgmt_ip => '10.0.0.1', vserver => 'svm1', subsystem => 'pve',
    aggregate => 'aggr1',
};

my (@capacity, @stranded, @prefix);

sub status {
    my ($id) = @_;

    (@capacity, @stranded, @prefix) = ();
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };

    return $P->status($id, $scfg);
}

{
    my $api = bless {}, 'FakeHkApi';
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { $api };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_autosize_headroom = sub {
        push @capacity, $_[2];
    };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_stranded_objects = sub {
        push @stranded, [$_[2], $FakeHkApi::timeout, $FakeHkApi::deadline];
    };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_warn_prefix_collisions = sub {
        push @prefix, $_[2];
    };
    use warnings 'redefine';

    $FakeHkApi::space = { total => 100, free => 60, used => 40 };
    is_deeply([status('hk1')], [100, 60, 40, 1], 'status');
    is_deeply(\@capacity, ['hk1'], '... autosize sweep');
    is_deeply(\@stranded, [['hk1', 10, 20]],
        '... stranded-object sweep, 10 s per GET, 20 s in all');
    is_deeply(\@prefix, ['hk1'], '... search for storages sharing the prefix');
    status('hk1');
    is(scalar(@capacity) + scalar(@stranded) + scalar(@prefix), 0, 'next poll: no sweep');
    is(in_child(sub { status('hk1'); return @capacity + @stranded + @prefix }), 0,
        '... nor from another process of the node');

    $NOW += 300;
    status('hk1');
    is_deeply([scalar(@capacity), scalar(@stranded), scalar(@prefix)], [1, 0, 0],
        '5 minutes later: autosize sweep');
    $NOW += 3300;
    status('hk1');
    is_deeply([scalar(@capacity), scalar(@stranded), scalar(@prefix)], [1, 1, 1],
        'an hour later: all');

    $FakeHkApi::space = undef;
    $NOW += 3600;
    my @res = status('hk1');
    is_deeply(\@res, [0, 0, 0, 0], 'aggregate missing: inactive');
    is(scalar(@capacity) + scalar(@stranded), 0, '... no sweep');
    $FakeHkApi::space = { total => 100, free => 60, used => 40 };
    status('hk1');
    is_deeply([scalar(@capacity), scalar(@stranded)], [1, 1], '... until it is back');
}

# -- the reap of empty CGs ----------------------------------------------------

my $ontap;
my @locks;
my $lock_err;
no warnings 'redefine';
local *PVE::Cluster::cfs_lock_domain = sub {
    my ($domain, $timeout, $code) = @_;
    push @locks, [$domain, $timeout];
    if ($lock_err) {
        $@ = $lock_err;
        return undef;
    }
    $@ = undef;
    return $code->();
};
my $quorate = 1;
local *PVE::Cluster::check_cfs_quorum = sub { return $quorate };
use warnings 'redefine';

my $sweep = sub {
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    @locks = ();
    $ontap = FakeOntap->new();
    $ontap->add_cg('pve_cg_vm_100');
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_stranded_objects($ontap, $scfg, 'hk2');
    return join('', @warnings);
};

my $warn = $sweep->();
ok(!$ontap->cg('pve_cg_vm_100'), 'empty CG of a gone VM reaped');
is_deeply(\@locks, [['ontapcg-svm1-100', 5]], '... under its lock, waiting 5 s at most');
is($warn, '', '... quietly');

$quorate = 0;
$warn = $sweep->();
ok($ontap->cg('pve_cg_vm_100'), 'no quorum: CG left for later');
is(scalar(@locks), 0, '... no lock asked for');
is($warn, '', '... quietly');
$quorate = 1;

$lock_err = "cfs-lock 'ontapcg-svm1-100' error: got lock request timeout\n";
$warn = $sweep->();
ok($ontap->cg('pve_cg_vm_100'), 'VM busy (lock timeout): CG left for later');
is($warn, '', '... quietly');

$lock_err = "cfs-lock 'ontapcg-svm1-100' error: pve cluster filesystem not online.\n";
$warn = $sweep->();
is($warn, "could not reap empty CG 'pve_cg_vm_100': cfs-lock 'ontapcg-svm1-100' error: pve"
    . " cluster filesystem not online.\n", 'other lock failure: warned');

done_testing();
