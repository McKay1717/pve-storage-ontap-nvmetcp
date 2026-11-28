#!/usr/bin/perl

# on_add_hook ('pvesm add'): the client is built like every other client of
# the storage (svm_scoped included), and the configured aggregate is checked
# against ONTAP: refused when ONTAP says it is wrong, a warning when ONTAP
# cannot tell. A refused add leaves no secret behind. Its REST calls end
# before the activation that follows under the same storage.cfg lock: the
# checks that only warn share a short budget, which leaves the subsystem and
# host entry steps what they need at the speed ONTAP answers, and are
# skipped when ONTAP is slow; a host entry the add's time no longer lets be
# sent is left to the activation that follows, whose REST calls, that write
# included, end with the add's time too. The lock's alarm, as a
# request reports it, is never taken for ONTAP's answer. status() says once
# why a storage whose aggregate is missing stays inactive. The REST client
# is replaced by a stand-in, with a clock of the test's own; nothing touches
# ONTAP or /etc/pve.

use strict;
use warnings;

our $NOW;
BEGIN {
    *CORE::GLOBAL::time = sub () { return $main::NOW // CORE::time() };
}

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use File::Temp ();
use Test::More;

BEGIN {
    eval {
        require PVE::Storage;
        require PVE::Storage::Custom::OntapNvmeTcpPlugin;
        1;
    } or plan skip_all => 'needs PVE::Storage and the PVE modules it loads (a PVE node)';
}

use NoPmxcfs;

package FakeAddApi {
    our (@built, %behaviour, @calls, @deadlines, $lock_end);

    sub new {
        my ($class, %o) = @_;
        push @built, {%o};
        return bless { %o, %behaviour }, $class;
    }

    # a request: with {lat} seconds per request, refused as the client
    # refuses it (none once the budget is spent, a write not without the
    # time it needs), and taking that long on the test's clock, or until
    # the budget ends, when the client gives up waiting
    sub _call {
        my ($self, $what, $write) = @_;
        my $left;
        if ($self->{lat}) {
            my $end = $PVE::Storage::OntapNvmeTcp::Api::LOCK_END;
            $end = $self->{deadline}
                if defined($self->{deadline}) && (!defined($end) || $self->{deadline} < $end);
            $left = int($end - time()) if defined($end);
            die "ONTAP time budget exhausted, $what not sent\n"
                if defined($left)
                    && $left < ($write ? PVE::Storage::OntapNvmeTcp::Api::write_floor() : 1);
        }
        push @calls, $what;
        die $self->{fail}{$what} if $self->{fail}{$what};
        return if !$self->{lat};
        if (defined($left) && $self->{lat} > $left) {
            $main::NOW = time() + $left;
            die "cannot reach ONTAP API at https://10.0.0.1 on $what: read timeout\n";
        }
        $main::NOW = time() + $self->{lat};
    }

    sub is_svm_scoped { return $_[0]{svm_scoped} }
    sub with_deadline {
        my ($self, $secs, $code) = @_;
        push @deadlines, $secs;
        my $end = time() + $secs;
        $end = $self->{deadline} if defined($self->{deadline}) && $self->{deadline} < $end;
        local $self->{deadline} = $end;
        return $code->();
    }
    sub with_timeout { return $_[2]->() }

    sub get_svm_uuid {
        my ($self) = @_;
        $lock_end = $PVE::Storage::OntapNvmeTcp::Api::LOCK_END;
        $self->_call('get_svm_uuid');
        # ONTAP took $self->{slow} seconds to answer
        $main::NOW = time() + $self->{slow} if $self->{slow};
        return $self->{svm_uuid} // 'svm-uuid-1';
    }

    sub aggregate_exists {
        my ($self, $aggr) = @_;
        $self->_call('aggregate_exists');
        return $self->{cluster_aggrs}{$aggr} ? 1 : 0;
    }

    sub svm_aggregate_names { $_[0]->_call('svm_aggregate_names'); return $_[0]{svm_aggrs} }
    sub list_volumes_create_time { $_[0]->_call('list_volumes_create_time'); return [] }
    sub get_subsystem {
        my ($self, $name) = @_;
        $self->_call('get_subsystem');
        return $self->{no_subsystem} ? undef : { uuid => 'sub-1', name => $name };
    }
    sub create_subsystem { $_[0]->_call('create_subsystem', 1); return {} }
    sub get_subsystem_host {
        $_[0]->_call('get_subsystem_host');
        return $_[0]{no_host} ? undef : { nqn => $_[2] };
    }
    sub add_host_to_subsystem { $_[0]->_call('add_host_to_subsystem', 1); return {} }
}

my $class = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my (@saved, @deleted);
# what every add deletes first: the NVMe secret files an earlier storage of
# the ID may have left (see on_add_hook)
my @CLEARED = qw(dhchap dhchapc tlspsk);

no warnings 'redefine';
local *PVE::Storage::OntapNvmeTcp::Api::new = sub { shift; return FakeAddApi->new(@_) };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_save_secret = sub { push @saved, $_[1] };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_delete_secret = sub { push @deleted, $_[1] };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { return 'nqn.host' };
local *PVE::Storage::config = sub { return { ids => {} } }; # no other storage
local *Time::HiRes::time = sub { return $main::NOW // CORE::time() };
use warnings 'redefine';

sub add {
    my ($scfg, %behaviour) = @_;

    (@saved, @deleted, @FakeAddApi::built, @FakeAddApi::calls, @FakeAddApi::deadlines) = ();
    $FakeAddApi::lock_end = undef;
    %FakeAddApi::behaviour = %behaviour;
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    my $ok = eval {
        $class->on_add_hook('ontaptest', { type => 'ontapnvme', %$scfg }, password => 'pw');
        1;
    };
    return ($ok ? undef : $@, join('', @warnings));
}

my %cluster = (
    mgmt_ip => '10.0.0.1', username => 'pve', vserver => 'svm1', subsystem => 'pve',
    aggregate => 'aggr1',
);
my %svm = (%cluster, mgmt_ip => '10.0.0.2', svm_scoped => 1, svm_capacity => 100);

# -- cluster-scoped -----------------------------------------------------

my ($err, $warn) = add(\%cluster, cluster_aggrs => { aggr1 => 1 });
ok(!defined($err), 'cluster: existing aggregate accepted') or diag($err);
is($warn, '', '... silently');
ok(!$FakeAddApi::built[0]{svm_scoped}, '... cluster-scoped client');
is_deeply(\@FakeAddApi::calls,
    [qw(get_svm_uuid aggregate_exists list_volumes_create_time list_volumes_create_time
        get_subsystem get_subsystem_host)],
    '... SVM, aggregate, volumes named like the storage\'s, then subsystem and host entry');

($err) = add(\%cluster, cluster_aggrs => {});
is($err, "aggregate 'aggr1' not found on the ONTAP cluster at 10.0.0.1 (list them with"
    . " 'storage aggregate show')\n", 'cluster: missing aggregate refused');
is_deeply(\@deleted, [@CLEARED, qw(pw dhchap dhchapc tlspsk)], '... secrets dropped');
ok(!grep({ $_ eq 'get_subsystem' } @FakeAddApi::calls), '... before the subsystem is touched');

($err, $warn) = add(\%cluster,
    fail => { aggregate_exists => "ONTAP API error (403) on GET /api/storage/aggregates\n" });
ok(!defined($err), 'cluster: aggregate lookup refused: add goes on');
like($warn, qr/^cannot check that aggregate 'aggr1' exists on ONTAP: ONTAP API error \(403\)/,
    '... with a warning');

($err) = add(\%cluster, fail => { get_svm_uuid => "cannot reach ONTAP API at x\n" });
is($err, "ONTAP connection failed: cannot reach ONTAP API at x\n", 'unreachable: refused');
is(scalar(@deleted), @CLEARED + 4, '... secrets dropped');

# -- SVM-scoped ---------------------------------------------------------

($err, $warn) = add(\%svm, svm_aggrs => ['aggr0', 'AGGR1']);
ok(!defined($err), 'svm_scoped: assigned aggregate accepted') or diag($err);
is($warn, '', '... silently');
is($FakeAddApi::built[0]{svm_scoped}, 1, '... with an SVM-scoped client');
ok(!grep({ $_ eq 'aggregate_exists' } @FakeAddApi::calls), '... no cluster-scoped lookup');

($err) = add(\%svm, svm_aggrs => ['aggr0', 'aggr2']);
is($err, "aggregate 'aggr1' is not assigned to SVM 'svm1' (assigned: aggr0,aggr2): an"
    . " SVM-scoped account can only create volumes on the SVM's aggregates. Assign it"
    . " on ONTAP ('vserver modify -vserver svm1 -aggr-list aggr0,aggr2,aggr1') or choose"
    . " one of those\n", 'svm_scoped: unassigned aggregate refused');
is(scalar(@deleted), @CLEARED + 4, '... secrets dropped');

my $cannot = qr/^cannot check that aggregate 'aggr1' is assigned to SVM 'svm1' \(/;
for my $case ([undef, 'not reported'], [[], 'empty']) {
    ($err, $warn) = add(\%svm, svm_aggrs => $case->[0]);
    ok(!defined($err), "svm_scoped: list $case->[1]: add goes on");
    like($warn, qr/${cannot}ONTAP does not show this account the SVM's aggregates\): an/,
        '... with a warning');
}
($err, $warn) = add(\%svm,
    fail => { svm_aggregate_names => "ONTAP API error (403) on GET /api/svm/svms\n" });
ok(!defined($err), 'svm_scoped: list refused: add goes on');
like($warn, qr/${cannot}ONTAP API error \(403\) on GET \/api\/svm\/svms\): an SVM-scoped/,
    '... with a warning');

# -- under the storage.cfg lock: a budget, and the alarm ------------------

my $t0 = time();
($err, $warn) = add(\%cluster, cluster_aggrs => { aggr1 => 1 });
ok(defined($FakeAddApi::lock_end) && $FakeAddApi::lock_end >= $t0 + 35
    && $FakeAddApi::lock_end <= time() + 35, 'REST calls end 35 s after the hook starts')
    or diag($FakeAddApi::lock_end);
ok(!defined($PVE::Storage::OntapNvmeTcp::Api::LOCK_END), '... only during the hook');
is($FakeAddApi::deadlines[0], 10, '... the checks that only warn sharing 10 s');

($err, $warn) = add(\%cluster, cluster_aggrs => { aggr1 => 1 }, slow => 10);
ok(!defined($err), 'slow ONTAP: add goes on') or diag($err);
is($warn, "ONTAP answers slowly: not checked that aggregate 'aggr1' is usable by this storage,"
    . " nor whether SVM 'svm1' already holds volumes named like this storage's\n",
    '... without the checks that only warn, saying so');
is_deeply(\@FakeAddApi::calls, [qw(get_svm_uuid get_subsystem get_subsystem_host)],
    '... the subsystem steps keep their time');
$NOW = undef;

# ONTAP slow on every request: the checks get what the subsystem and host
# entry steps, at that speed, leave them
for my $case ([2.5, 10], [3.5, 7], [5, 4]) {
    my ($lat, $secs) = @$case;
    local $NOW = 1_800_000_000;
    ($err, $warn) = add(\%cluster, cluster_aggrs => { aggr1 => 1 }, lat => $lat, no_host => 1);
    ok(!defined($err), "$lat s per request: added") or diag($err);
    is($FakeAddApi::deadlines[0], $secs, "... the checks get $secs s");
    is((grep { $_ eq 'add_host_to_subsystem' } @FakeAddApi::calls), 1,
        '... the host entry sent');
    unlike($warn, qr/left to the storage's activation/, '... by the add');
}

{
    local $NOW = 1_800_000_000;
    ($err, $warn) = add(\%cluster, cluster_aggrs => { aggr1 => 1 }, lat => 7, no_host => 1);
    ok(!defined($err), '7 s per request: added') or diag($err);
    like($warn, qr/^ONTAP answers slowly: not checked that aggregate 'aggr1'/,
        '... without the checks');
    my $left = "ONTAP answers slowly: the subsystem and this node's host entry are left to the"
        . " storage's activation that follows: ONTAP time budget exhausted, add_host_to_subsystem"
        . " not sent\n";
    like($warn, qr/\n\Q$left\E\z/, '... the host entry left to the activation');
    is_deeply(\@deleted, \@CLEARED, '... its secrets kept (only earlier files cleared)');
}

# The activation PVE runs right after the add, under the same lock: its
# REST calls, the host entry the hook left it included, end 55 s after the
# hook's started, before pmxcfs's alarm (its own budget does not bound a
# write). A later activation in the same process is not bound by the add.
{
    local $PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR =
        File::Temp::tempdir(CLEANUP => 1) . '/run';
    my ($lock_end, $connected);
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_cli_installed = sub { 1 };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_warn_config_problems = sub { };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_warn_native_multipath = sub { };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_connect_opts = sub { return {} };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api_down = sub { 0 };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_live_subsys_nqns = sub { return () };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_auth = sub { return {} };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub {
        return FakeAddApi->new(%FakeAddApi::behaviour);
    };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_ensure_connected = sub {
        $lock_end = $PVE::Storage::OntapNvmeTcp::Api::LOCK_END;
        $connected++;
    };
    use warnings 'redefine';
    my $scfg = { type => 'ontapnvme', %cluster };
    my $activate = sub {
        @FakeAddApi::calls = ();
        local $SIG{__WARN__} = sub { };
        return eval { $class->activate_storage('ontaptest', $scfg); 1 } ? undef : $@;
    };

    # 7 s per request: the host entry sent with the add's time left
    local $NOW = 1_800_000_000;
    my $t0 = $NOW;
    ($err, $warn) = add(\%cluster, cluster_aggrs => { aggr1 => 1 }, lat => 7, no_host => 1);
    like($warn, qr/left to the storage's activation/, 'the host entry left to the activation');
    $err = $activate->();
    ok(!defined($err), '... which sends it, 7 s per request') or diag($err);
    ok(grep({ $_ eq 'add_host_to_subsystem' } @FakeAddApi::calls), '... the entry added');
    is($lock_end, $t0 + 55, '... its REST calls ending 55 s after the hook started');

    # 9 s per request: not sent past the time a write needs, refused
    # before the lock's alarm
    $NOW = $t0 = $NOW + 1000;
    $connected = 0;
    ($err, $warn) = add(\%cluster, cluster_aggrs => { aggr1 => 1 }, lat => 9, no_host => 1);
    like($warn, qr/left to the storage's activation/, '9 s per request: left to the activation');
    $err = $activate->();
    like($err, qr/^\QONTAP answered too slowly for 'pvesm add' to set up the subsystem and this\E
        \Q node's host entry within PVE's lock on storage.cfg (ONTAP time budget exhausted,\E
        \Q add_host_to_subsystem not sent): retry the add when ONTAP answers faster\E\n\z/x,
        '... the activation refuses the write it has no time left for');
    ok(time() <= $t0 + 55, '... before the lock\'s alarm');
    is($connected, 0, '... and goes no further');

    # the next activation of this process is not the add's
    $NOW += 1000;
    %FakeAddApi::behaviour = ();
    $err = $activate->();
    ok(!defined($err), 'a later activation') or diag($err);
    ok(!defined($lock_end), '... not bound by the add');
}

my $alarm = "cannot reach ONTAP API at https://10.0.0.1 on GET /api/storage/aggregates:"
    . " 'storage.cfg'-locked command timed out - aborting\n";
for my $case (
    [\%cluster, 'aggregate_exists'],
    [\%svm, 'svm_aggregate_names'],
    [\%cluster, 'list_volumes_create_time'],
) {
    my ($scfg, $what) = @$case;
    ($err, $warn) = add($scfg, cluster_aggrs => { aggr1 => 1 }, svm_aggrs => ['aggr1'],
        fail => { $what => $alarm });
    is($err, $alarm, "the lock's alarm in $what: the add fails");
    is($warn, '', '... not taken for an answer');
    is(scalar(@deleted), @CLEARED + 4, '... secrets dropped');
    ok(!grep({ $_ eq 'get_subsystem' } @FakeAddApi::calls), '... nothing more asked');
}

($err, $warn) = add(\%cluster, cluster_aggrs => { aggr1 => 1 }, no_subsystem => 1,
    fail => { create_subsystem => $alarm });
is($err, "ONTAP connection failed: $alarm", "the lock's alarm creating the subsystem: fails");
is(scalar(@deleted), @CLEARED + 4, '... secrets dropped');
($err, $warn) = add(\%cluster, cluster_aggrs => { aggr1 => 1 }, no_subsystem => 1,
    fail => { create_subsystem => "ONTAP API error (409) on POST x: exists\n" });
like($warn, qr/^failed to create subsystem: ONTAP API error \(409\)/,
    'a refused subsystem creation: a warning, as before');
($err, $warn) = add(\%cluster, cluster_aggrs => { aggr1 => 1 }, no_subsystem => 1,
    fail => { create_subsystem => "interrupted by signal\n" });
like($err, qr/: interrupted by signal$/, 'the subsystem being created, the task stopped: fails'
    . ' with the abort');
unlike($warn, qr/failed to create subsystem/, '... not taken for a refused creation');

# -- status(): a missing aggregate is said once -------------------------

package FakeStatusApi {
    our $space;
    sub with_timeout { return $_[2]->() }
    sub with_deadline { return $_[2]->() }
    sub list_volume_autosize { return [] }
    sub list_namespaces { return [] }
    sub list_volumes_create_time { return [] }
    sub list_consistency_groups { return [] }
    sub get_aggregate_space { return $space }
}

{
    # status() keeps the node-wide stamps of its sweeps there
    local $PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR =
        File::Temp::tempdir(CLEANUP => 1) . '/run';
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { bless {}, 'FakeStatusApi' };
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    my $scfg = { %cluster, type => 'ontapnvme' };

    $FakeStatusApi::space = undef;
    is_deeply([$class->status('ontaptest', $scfg)], [0, 0, 0, 0], 'status: inactive');
    $class->status('ontaptest', $scfg);
    is(scalar(@warnings), 1, '... said once');
    like($warnings[0], qr/^storage 'ontaptest': aggregate 'aggr1' not found on ONTAP, or not/,
        '... naming the aggregate');

    $FakeStatusApi::space = { total => 10, free => 4, used => 6 };
    is_deeply([$class->status('ontaptest', $scfg)], [10, 4, 6, 1], 'status: active again');
    $FakeStatusApi::space = undef;
    $class->status('ontaptest', $scfg);
    is(scalar(@warnings), 2, 'missing again: said again');
}

done_testing();
