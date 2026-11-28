#!/usr/bin/perl

# The snapshot_policy and snapshot_autodelete reconciles through the real
# REST client and its time budgets, which send a write only with the time
# left to wait for its answer: under the storage.cfg lock of the update hook
# that leaves a few seconds of writes, and pvestatd must still get through a
# storage of many VMs, a little further every minute, instead of looking at
# the same first objects again each time. ONTAP answers each request in
# $LATENCY seconds of a clock of the test's own; the HTTP layer is a
# stand-in (_send), nothing touches ONTAP, /etc/pve or /run.

use strict;
use warnings;

our $NOW;
BEGIN {
    $NOW = 1_800_000_000;
    *CORE::GLOBAL::time = sub () { return int($main::NOW) };
    *CORE::GLOBAL::sleep = sub (;$) { $main::NOW += $_[0] // 0; return $_[0] };
}

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use File::Temp ();
use HTTP::Response;
use JSON;
use Test::More;
use URI;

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
$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$tmp/run";
my $flag = "$tmp/run/st1\@reconcile-pending";

# ONTAP: CGs and volumes by name, and what it was asked
my (%cg, %vol, $LATENCY, @writes, $unreachable);

sub records {
    my ($objs, $name) = @_;

    my @names = $name =~ /\*/ ? sort keys %$objs : ($objs->{$name} ? ($name) : ());
    return [map { $objs->{$_} } @names];
}

no warnings 'redefine';
local *PVE::Storage::OntapNvmeTcp::Api::_send = sub {
    my ($self, $req) = @_;

    $NOW += $LATENCY;
    die "cannot reach ONTAP API at https://10.0.0.2: timeout\n" if $unreachable;
    my $uri = URI->new($req->uri);
    my %q = $uri->query_form;
    my ($m, $p) = ($req->method, $uri->path);
    my $body = {};
    if ($m eq 'GET' && $p eq '/api/application/consistency-groups') {
        $body = { records => records(\%cg, $q{name}) };
    }
    elsif ($m eq 'GET' && $p eq '/api/storage/volumes') {
        $body = { records => records(\%vol, $q{name}) };
    }
    elsif ($m eq 'PATCH' && $p =~ m{^/api/application/consistency-groups/(\S+)$}) {
        my ($c) = grep { $_->{uuid} eq $1 } values %cg;
        $c->{snapshot_policy}{name} = decode_json($req->content)->{snapshot_policy}{name};
        push @writes, "cg $c->{name}";
    }
    elsif ($m eq 'PATCH' && $p =~ m{^/api/storage/volumes/(\S+)$}) {
        my ($v) = grep { $_->{uuid} eq $1 } values %vol;
        my $c = decode_json($req->content);
        $v->{snapshot_policy}{name} = $c->{snapshot_policy}{name} if $c->{snapshot_policy};
        $v->{space}{snapshot}{autodelete} = $c->{space}{snapshot}{autodelete}
            if $c->{space};
        push @writes, "vol $v->{name}";
    }
    else {
        die "unexpected request $m $p\n";
    }
    my $resp = HTTP::Response->new(200, 'OK', ['Content-Type' => 'application/json'],
        encode_json($body));
    $resp->request($req);

    return $resp;
};
my $api = PVE::Storage::OntapNvmeTcp::Api->new(
    mgmt_ip => '10.0.0.2', username => 'pve', password => 'pw', vserver => 'svm1',
);
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $api };
local *PVE::Cluster::cfs_lock_domain = sub {
    my ($domain, $timeout, $code) = @_;
    $@ = undef;
    return eval { $code->() };
};
use warnings 'redefine';

my $scfg = { type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve' };

# $n VMs, each with a CG on policy $policy holding its disk
sub setup {
    my ($n, $policy) = @_;

    (%cg, %vol, @writes) = ();
    for my $id (1 .. $n) {
        $cg{"pve_cg_vm_$id"} = { uuid => "cg-$id", name => "pve_cg_vm_$id",
            snapshot_policy => { name => $policy }, volumes => [{ name => "vm_${id}_disk_0" }] };
        $vol{"vm_${id}_disk_0"} = { uuid => "vol-$id", name => "vm_${id}_disk_0",
            snapshot_policy => { name => 'none' } };
    }
    unlink($flag);
    $unreachable = 0;
    $NOW = int($NOW) + 7200;
}

sub on_policy {
    my ($policy) = @_;
    return scalar(grep { $_->{snapshot_policy}{name} eq $policy } values %cg);
}

# the hook's reconciles, then pvestatd's every minute; returns the number of
# CGs on $policy after the hook and after each pvestatd run, and the longest
# pvestatd run
sub converge {
    my ($update, $policy, $runs) = @_;

    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    my $start = $NOW;
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_run_update_reconciles(
        'st1', $scfg, $update, [], int($NOW) + 45,
    );
    my $hook = $NOW - $start;
    my @progress = (on_policy($policy));
    my $longest = 0;
    for (1 .. $runs) {
        last if !-s $flag;
        $NOW += 60;
        my $t0 = $NOW;
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_resume_reconciles(
            { %$scfg, %$update }, 'st1',
        );
        $longest = $NOW - $t0 if $NOW - $t0 > $longest;
        push @progress, on_policy($policy);
    }

    return (\@progress, $hook, $longest, \@warnings);
}

# -- snapshot_policy on 60 VMs ---------------------------------------------------------

setup(60, 'none');
$LATENCY = 0.25;
my ($progress, $hook, $longest, $warnings) = converge({ snapshot_policy => 'default' },
    'default', 10);
ok($progress->[0] > 0 && $progress->[0] < 60, 'hook: some CGs, then out of time')
    or diag("@$progress");
ok($hook <= 21, '... within its 20 s') or diag($hook);
ok(!(grep { $progress->[$_] <= $progress->[$_ - 1] && $progress->[$_] < 60 } 1 .. $#$progress),
    'pvestatd: further every run') or diag("@$progress");
is($progress->[-1], 60, '... until every CG has the policy') or diag("@$progress");
ok(@$progress <= 6, '... within a few minutes') or diag("@$progress");
ok(!-s $flag, '... and nothing is left pending');
ok($longest <= 20 + 16 + 1, '... each run within 20 s plus the answer of its last write')
    or diag($longest);
is(scalar(grep { /^cg / } @writes), 60, 'each CG PATCHed once');
is(scalar(grep { /^vol / } @writes), 0, 'no member volume PATCHed (they keep none)');
like(join('', @$warnings), qr/were brought to the snapshot_policy of the configuration/,
    'done: said');

# nothing to change: two listings, no lock, no write
setup(60, 'default');
PVE::Storage::Custom::OntapNvmeTcpPlugin::_defer_reconciles('st1',
    { snapshot_policy => 'default' });
$LATENCY = 0.25;
$NOW += 60;
my $t0 = $NOW;
{
    my @w;
    local $SIG{__WARN__} = sub { push @w, $_[0] };
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_resume_reconciles(
        { %$scfg, snapshot_policy => 'default' }, 'st1',
    );
}
ok(!-s $flag, 'every object already so: done in one pvestatd run');
is(scalar(@writes), 0, '... no write');
ok($NOW - $t0 < 1, '... two listings, nothing re-read') or diag($NOW - $t0);

# per-volume fallback (no CG) and RAM state that a schedule must leave
setup(3, 'default');
delete $cg{pve_cg_vm_3};
$vol{vm_3_disk_0}{snapshot_policy}{name} = 'none';
$vol{vm_1_state_A} = { uuid => 'vol-s', name => 'vm_1_state_A',
    snapshot_policy => { name => 'default' } };
$LATENCY = 0.1;
converge({ snapshot_policy => 'default' }, 'default', 3);
is($vol{vm_3_disk_0}{snapshot_policy}{name}, 'default', 'a disk in no CG gets the policy');
is($vol{vm_1_state_A}{snapshot_policy}{name}, 'none', 'RAM state gets none');
is_deeply([sort @writes], ['vol vm_1_state_A', 'vol vm_3_disk_0'], '... nothing else written');

# 30 disks in no CG (ONTAP 9.10/9.11): each gets the policy on the volume,
# and a write the client refuses for want of time is work left, not done
setup(30, 'none');
%cg = ();
$LATENCY = 0.1;
sub vols_on {
    my ($policy) = @_;
    return scalar(grep { $_->{snapshot_policy}{name} eq $policy } values %vol);
}
{
    my @w;
    local $SIG{__WARN__} = sub { push @w, $_[0] };
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_run_update_reconciles(
        'st1', $scfg, { snapshot_policy => 'default' }, [], int($NOW) + 45,
    );
    my $hook_vols = vols_on('default');
    ok($hook_vols > 0 && $hook_vols < 30, 'per-volume: the hook gets some volumes')
        or diag($hook_vols);
    ok(-s $flag, '... and leaves the rest to pvestatd, not done');
    like(join('', @w), qr/were not all brought to the new snapshot_policy/, '... said');
    for (1 .. 10) {
        last if !-s $flag;
        $NOW += 60;
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_resume_reconciles(
            { %$scfg, snapshot_policy => 'default' }, 'st1',
        );
    }
}
is(vols_on('default'), 30, '... which brings every volume to the policy');
ok(!-s $flag, '... and nothing is left pending');

# -- snapshot_autodelete on 40 volumes, slow ONTAP --------------------------------------

setup(40, 'none');
$LATENCY = 0.5;
($progress) = converge({ snapshot_autodelete => 1 }, 'none', 20);
my $on = grep { ($_->{space}{snapshot}{autodelete}{enabled} // 0) } values %vol;
is($on, 40, 'autodelete, 0.5 s per request: every volume, in the end');
ok(!-s $flag, '... nothing left pending');
ok(@$progress <= 6, '... within a few minutes') or diag(scalar(@$progress));

# -- a reconcile that does not get anywhere is said, hourly ------------------------------

setup(5, 'none');
$LATENCY = 0.1;
PVE::Storage::Custom::OntapNvmeTcpPlugin::_defer_reconciles('st1',
    { snapshot_policy => 'default' });
$unreachable = 1;
my @warned;
{
    local $SIG{__WARN__} = sub { push @warned, $_[0] };
    for (1 .. 40) {
        $NOW += 60;
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_resume_reconciles(
            { %$scfg, snapshot_policy => 'default' }, 'st1',
        );
    }
}
ok(-s $flag, 'ONTAP not answering: still pending');
is(scalar(@warned), 1, '... warned once in 40 minutes');
like($warned[0] // '', qr/^\Qstorage 'st1': the existing ONTAP objects are still not all\E
    \Q brought to the snapshot_policy of the configuration, 3\E[01]\Q minutes after the\E
    \Q change;\E/x,
    '... after half an hour, saying since when');

done_testing();
