#!/usr/bin/perl

# 'pvesm set --snapshot_policy / --snapshot_autodelete' reconciles the
# existing ONTAP objects from the update hook, inside PVE's lock on
# storage.cfg: within a time limit, waiting at most 5 s for a VM's lock, and
# PATCHing only what differs. What is left when time runs out is handed to
# pvestatd on this node, which finishes it from status(), outside the lock,
# with the committed configuration; what the hook did is checked again by
# pvestatd once the update is saved, and a minute later, and a pass of
# another node on the value saved before stops once the update is saved,
# reading storage.cfg again before each write. Runs against an in-memory
# ONTAP (t/lib/FakeOntap.pm) and a clock of its own; nothing sleeps, nothing
# touches ONTAP, /etc/pve or /run. The REST client's own rule that a write
# needs time left for its answer is not modelled here, so the counts below
# are of objects started on: plugin_reconcile_budget.t runs the reconciles
# through the client.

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
use POSIX ();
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

my $P = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $tmp = File::Temp::tempdir(CLEANUP => 1);
$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$tmp/run";
my $flag = "$tmp/run/st1\@reconcile-pending";

# every PATCH of a volume's autodelete settings takes $PATCH_SECS
my ($ontap, $PATCH_SECS, @lock_waits);
{
    no warnings 'redefine';
    my $orig = \&FakeOntap::set_volume_snapshot_autodelete;
    *FakeOntap::set_volume_snapshot_autodelete = sub {
        $NOW += $PATCH_SECS // 0;
        return $orig->(@_);
    };
}
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock = sub {
    push @lock_waits, $_[3];
    return $_[2]->();
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_aggregate_status = sub { (100, 50, 50, 1) };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_autosize_headroom = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_stranded_objects = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_warn_prefix_collisions = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_warn_fill = sub { };
use warnings 'redefine';

my $scfg = {
    type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve',
    username => 'pve', aggregate => 'aggr1',
};

sub setup {
    $ontap = FakeOntap->new();
    $ontap->add_volume("vm_10${_}_disk_0") for 0 .. 5;
    $ontap->add_volume('other_volume');
    unlink($flag);
    # the clock only goes forward: the rate limits of a test are over
    $NOW = ($NOW // 1_800_000_000) + 1000;
    ($PATCH_SECS, @lock_waits) = (0);
}

sub update {
    my ($update, $delete) = @_;

    my $warn = '';
    local $SIG{__WARN__} = sub { $warn .= $_[0] };
    my $ok = eval { $P->on_update_hook_full('st1', $scfg, $update, $delete, {}); 1 };
    return ($ok ? undef : $@, $warn);
}

sub status {
    my ($cfg) = @_;

    my $warn = '';
    local $SIG{__WARN__} = sub { $warn .= $_[0] };
    my $ok = eval { $P->status('st1', $cfg // $scfg, {}); 1 };
    return ($ok ? undef : $@, $warn);
}

sub patched {
    return [map { (split(/ /, $_))[1] } $ontap->calls_of('set_volume_snapshot_autodelete')];
}

sub uuid { return $ontap->vol($_[0])->{uuid} }

# what is left to pvestatd, as its file says ('' without one)
sub pending_text { return -e $flag ? PVE::Tools::file_get_contents($flag) : '' }

# a reconcile done less than a pass of another node after it was left is
# checked once more, a minute later (see _resume_reconciles): that pass,
# which finds nothing to do, says nothing, and the entry is then dropped
sub next_pass {
    my ($what, $cfg) = @_;

    ok(-s $flag, "$what: kept for one more pass");
    $NOW += 61;
    $ontap->{calls} = [];
    my ($err, $warn) = status($cfg);
    is($warn, '', "$what: which says nothing");
    ok(!-s $flag, "$what: and drops it");
}

# -- autodelete: only what differs -------------------------------------------------

setup();
$ontap->vol('vm_101_disk_0')->{autodelete} = { enabled => 1, prefix => 'pve_',
    defer_delete => 'prefix' };
$ontap->vol('vm_102_disk_0')->{autodelete} = { enabled => 1, prefix => 'other_',
    defer_delete => 'prefix' };
my ($err, $warn) = update({ snapshot_autodelete => 1 });
ok(!$err, 'autodelete on') or diag($err);
is($warn, '', '... quietly');
is_deeply(patched(), [map { uuid("vm_10${_}_disk_0") } 0, 2, 3, 4, 5],
    '... PATCHing the volumes not already so, and ours only');
like(pending_text(), qr/^snapshot_autodelete [0-9]+ 1$/,
    '... a check left to pvestatd, for the new value');
$ontap->{calls} = [];
$NOW += 10;
($err, $warn) = status({ %$scfg, snapshot_autodelete => 1 });
is_deeply([patched(), $warn], [[], ''], '... which finds nothing to do, quietly');
next_pass('the check', { %$scfg, snapshot_autodelete => 1 });

$ontap->{calls} = [];
($err) = update({ snapshot_autodelete => 1 });
is_deeply(patched(), [], 'again: nothing to PATCH');

($err) = update({}, ['snapshot_autodelete']);
is(scalar(@{patched()}), 6, 'deleted: every volume turned off');

# -- out of time: the rest goes to pvestatd -----------------------------------------

setup();
my $t0 = $NOW;
$PATCH_SECS = 6;
($err, $warn) = update({ snapshot_autodelete => 1 });
ok(!$err, 'a slow reconcile: the update goes through') or diag($err);
is(scalar(@{patched()}), 4, '... stopped once its 20 s were spent');
is($warn, "storage 'st1': the existing ONTAP objects were not all brought to the new"
    . " snapshot_autodelete within the time 'pvesm set' may hold the storage configuration"
    . " lock; pvestatd on this node finishes it in the background, outside the lock, or run"
    . " 'pvesm set st1 --snapshot_autodelete 1' again (each run goes on where the last one"
    . " stopped)\n", '... saying so');
is(PVE::Tools::file_get_contents($flag), 'snapshot_autodelete ' . ($t0 + 24) . " 1\n",
    '... left to pvestatd, for the new value');

# pvestatd: the committed configuration, outside the lock
$PATCH_SECS = 0;
$ontap->{calls} = [];
$NOW += 10;
($err, $warn) = status({ %$scfg, snapshot_autodelete => 1 });
ok(!$err, 'status()') or diag($err);
is(scalar(@{patched()}), 2, '... finishes the reconcile');
is($warn, "storage 'st1': the existing ONTAP objects were brought to the snapshot_autodelete"
    . " of the configuration\n", '... saying so');
$ontap->{calls} = [];
status({ %$scfg, snapshot_autodelete => 1 });
is(scalar($ontap->calls_of('list_volume_snapshot_autodelete')), 0, 'next poll: nothing to do');
next_pass('finished 10 s after it was left', { %$scfg, snapshot_autodelete => 1 });

# -- pvestatd with a configuration read before the update was saved ----------------

sub enabled {
    return scalar(grep { ($ontap->vol("vm_10${_}_disk_0")->{autodelete}{enabled} // 0) } 0 .. 5);
}

setup();
$PATCH_SECS = 6;
update({ snapshot_autodelete => 1 });
is(enabled(), 4, 'deferred after 4 volumes');
$PATCH_SECS = 0;
$ontap->{calls} = [];
$NOW += 10;
($err, $warn) = status(); # storage.cfg as it was before the update
is_deeply([patched(), $warn], [[], ''], 'the old configuration: nothing PATCHed back');
is(enabled(), 4, '... the volumes the hook did keep it');
like(PVE::Tools::file_get_contents($flag), qr/^snapshot_autodelete [0-9]+ 1$/,
    '... still pending');
$NOW += 61;
($err, $warn) = status({ %$scfg, snapshot_autodelete => 1 });
is(enabled(), 6, 'the saved configuration: finished');
ok(!-s $flag, '... and no longer pending');

# an update that was never saved: after 5 minutes, the configuration wins
setup();
$PATCH_SECS = 6;
update({ snapshot_autodelete => 1 });
$PATCH_SECS = 0;
$NOW += 299;
status();
is(enabled(), 4, 'never saved: waits for it');
$NOW += 61;
($err, $warn) = status();
is(enabled(), 0, '... then brings the objects back to the configuration');
like($warn, qr/^\Qstorage 'st1': the configuration does not have the snapshot_autodelete '1'\E
    \Q left to pvestatd 5 minutes ago or more (the change was not saved, or was replaced)\E/x,
    '... saying why');
ok(!-s $flag, '... no longer pending');

# an entry of the earlier format (no value): the configuration it gets
setup();
PVE::Tools::file_set_contents($flag, 'snapshot_autodelete ' . ($NOW - 5) . "\n");
status({ %$scfg, snapshot_autodelete => 1 });
is(enabled(), 6, 'entry without a value: done with the configuration');
next_pass('entry without a value', { %$scfg, snapshot_autodelete => 1 });

# a later update that the hook finishes takes the entry over
setup();
$ontap->add_cg("pve_cg_vm_10$_", "vm_10${_}_disk_0") for 0 .. 2;
PVE::Storage::Custom::OntapNvmeTcpPlugin::_defer_reconciles('st1',
    { snapshot_policy => 'hourly snaps' });
like(PVE::Tools::file_get_contents($flag), qr/^snapshot_policy [0-9]+ hourly%20snaps$/,
    'a value with a space: escaped in the file');
is(PVE::Storage::Custom::OntapNvmeTcpPlugin::_pending_reconciles('st1')->{snapshot_policy}{value},
    'hourly snaps', '... read back');
update({}, ['snapshot_policy']);
like(PVE::Tools::file_get_contents($flag), qr/^snapshot_policy [0-9]+ none$/,
    'a later update done in the hook: the entry is for its value');
$NOW += 61;
status();
ok(!-s $flag, '... and pvestatd drops it with that configuration');

# a pass that is cut short goes on later, at most once a minute
setup();
$PATCH_SECS = 8;
update({ snapshot_autodelete => 1 });
is(scalar(@{patched()}), 3, 'slower still: 3 volumes in the hook');
$NOW += 100;
$PATCH_SECS = 15;
($err, $warn) = status({ %$scfg, snapshot_autodelete => 1 });
is(scalar(@{patched()}), 3 + 2, 'pvestatd, slow too: goes on as far as it can');
ok(-s $flag, '... and keeps the rest');
$PATCH_SECS = 0;
$NOW += 10;
status({ %$scfg, snapshot_autodelete => 1 });
is(scalar(@{patched()}), 5, '... not again within a minute');
$NOW += 21;
status({ %$scfg, snapshot_autodelete => 1 });
ok(!-s $flag, '... then finishes');
is_deeply([sort @{patched()}], [sort map { uuid("vm_10${_}_disk_0") } 0 .. 5],
    '... every volume PATCHed once');

# left again while pvestatd works on it: kept for the next pass
setup();
PVE::Storage::Custom::OntapNvmeTcpPlugin::_defer_reconciles('st1', { snapshot_autodelete => 0 });
{
    no warnings 'redefine';
    my $orig = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_reconcile_snapshot_autodelete;
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_reconcile_snapshot_autodelete = sub {
        $NOW += 2;
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_defer_reconciles('st1',
            { snapshot_autodelete => 0 });
        return $orig->(@_);
    };
    status();
}
like(PVE::Tools::file_get_contents($flag), qr/^snapshot_autodelete /,
    'left again during the pass: still pending');

# a pass of pvestatd working from the configuration saved before an update,
# while the update's hook reconciles: it brings the objects back to the old
# value and drops its entry, but what the hook did is checked again once the
# update is saved
setup();
$ontap->add_cg("pve_cg_vm_10$_", "vm_10${_}_disk_0") for 0 .. 2;
PVE::Storage::Custom::OntapNvmeTcpPlugin::_defer_reconciles('st1', { snapshot_policy => 'daily' });
$NOW += 10;
my $stale_passes = 0;
{
    no warnings 'redefine';
    my $orig = \&FakeOntap::list_volume_snapshot_policies;
    # called once the hook set every CG: pvestatd's pass runs then
    local *FakeOntap::list_volume_snapshot_policies = sub {
        if (!$stale_passes++) {
            local $SIG{__WARN__} = sub { };
            PVE::Storage::Custom::OntapNvmeTcpPlugin::_resume_reconciles(
                { %$scfg, snapshot_policy => 'daily' }, 'st1',
            );
        }
        return $orig->(@_);
    };
    ($err, $warn) = update({ snapshot_policy => 'hourly' });
}
ok(!$err, 'pvestatd\'s pass for the value saved before, during the update') or diag($err);
is_deeply([map { $_->{policy} } map { $ontap->cg("pve_cg_vm_10$_") } 0 .. 2],
    [('daily') x 3], '... brought the CGs back to it');
like(pending_text(), qr/^snapshot_policy [0-9]+ hourly$/,
    '... but a check for the new value is pending');
$NOW += 61;
($err, $warn) = status({ %$scfg, snapshot_policy => 'hourly' });
is_deeply([map { $_->{policy} } map { $ontap->cg("pve_cg_vm_10$_") } 0 .. 2],
    [('hourly') x 3], 'the update saved: pvestatd brings the CGs to it');
is($warn, "storage 'st1': the existing ONTAP objects were brought to the snapshot_policy of"
    . " the configuration\n", '... saying so');
ok(!-s $flag, '... no longer pending');

# the same from another node's pvestatd, which this node cannot see
setup();
$ontap->add_cg("pve_cg_vm_10$_", "vm_10${_}_disk_0") for 0 .. 2;
update({ snapshot_policy => 'hourly' });
$ontap->cg('pve_cg_vm_101')->{policy} = 'daily';
$NOW += 10;
($err, $warn) = status({ %$scfg, snapshot_policy => 'hourly' });
is($ontap->cg('pve_cg_vm_101')->{policy}, 'hourly',
    'a CG set back by another node meanwhile: brought to the saved value');
next_pass('a CG set back', { %$scfg, snapshot_policy => 'hourly' });

# Two nodes. A pass of node 2's pvestatd, for an update made there before
# (to 'none'), works from storage.cfg as it read it before this node's
# update to 'daily' was saved. It reverts a CG; this node's update is saved
# and its check fixes that CG; node 2's pass then reads storage.cfg again
# before its next write, and stops short instead of reverting the rest
my $saved;
sub two_nodes {
    my ($between) = @_;

    setup();
    $ontap->add_cg("pve_cg_vm_10$_", "vm_10${_}_disk_0") for 0 .. 2;
    $saved = { %$scfg, snapshot_policy => 'none' };
    {
        local $PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$tmp/run2";
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_defer_reconciles('st1',
            { snapshot_policy => 'none' });
    }
    $NOW += 30;
    update({ snapshot_policy => 'daily' });
    $NOW += 5;

    no warnings 'redefine';
    local *PVE::Storage::config = sub { return { ids => { st1 => $saved } } };
    my $orig = \&FakeOntap::set_consistency_group_snapshot_policy;
    my $node2_writes = 0;
    local *FakeOntap::set_consistency_group_snapshot_policy = sub {
        my $res = $orig->(@_);
        $between->() if $_[2] eq 'none' && !$node2_writes++;
        return $res;
    };
    use warnings 'redefine';
    local $PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$tmp/run2";
    my $warn = '';
    local $SIG{__WARN__} = sub { $warn .= $_[0] };
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_resume_reconciles(
        { %$scfg, snapshot_policy => 'none' }, 'st1');

    return ($node2_writes, $warn);
}

sub policies {
    return [(map { $ontap->cg("pve_cg_vm_10$_")->{policy} } 0 .. 2),
        (map { $ontap->vol("vm_10${_}_disk_0")->{policy} } 3 .. 5)];
}

my ($node2_writes, $node2_warn) = two_nodes(sub {
    # this node's update is saved, and its pvestatd checks it
    $saved = { %$scfg, snapshot_policy => 'daily' };
    local $PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$tmp/run";
    status($saved);
});
is($node2_writes, 1, 'another node\'s pass on the old value: one CG reverted before the save');
is_deeply(policies(), [('daily') x 6],
    '... fixed by the check, the rest left alone once the update was saved');
is($node2_warn, '', '... which that pass does not warn about');
like(PVE::Tools::file_get_contents("$tmp/run2/st1\@reconcile-pending"),
    qr/^snapshot_policy [0-9]+ none$/, '... and its entry kept there');
next_pass('this node\'s check', $saved);

# the other node's pass may have sent a write just before the save, which
# lands after this node's first check: the check after it fixes it
setup();
$ontap->add_cg("pve_cg_vm_10$_", "vm_10${_}_disk_0") for 0 .. 2;
update({ snapshot_policy => 'daily' });
$NOW += 10;
status({ %$scfg, snapshot_policy => 'daily' });
ok(-s $flag, 'a check done 10 s after the update: kept for another');
$ontap->cg('pve_cg_vm_101')->{policy} = 'none';
$NOW += 61;
($err, $warn) = status({ %$scfg, snapshot_policy => 'daily' });
is($ontap->cg('pve_cg_vm_101')->{policy}, 'daily', '... which fixes a late revert');
is($warn, "storage 'st1': the existing ONTAP objects were brought to the snapshot_policy of"
    . " the configuration\n", '... saying so');
ok(!-s $flag, '... and drops it');

# -- the policy: a VM's lock waited for 5 s at most -------------------------------------

setup();
$ontap->add_cg("pve_cg_vm_10$_", "vm_10${_}_disk_0") for 0 .. 2;
($err, $warn) = update({ snapshot_policy => 'hourly' });
ok(!$err, 'policy') or diag($err);
is_deeply([map { $_->{policy} } map { $ontap->cg("pve_cg_vm_10$_") } 0 .. 2],
    [('hourly') x 3], '... on every CG');
ok(!grep({ !defined($_) || $_ > 5 } @lock_waits), '... no VM lock waited for more than 5 s');
like(pending_text(), qr/^snapshot_policy [0-9]+ hourly$/,
    '... done, a check left to pvestatd');

# out of time before the volumes
setup();
$ontap->add_cg("pve_cg_vm_10$_", "vm_10${_}_disk_0") for 0 .. 2;
{
    no warnings 'redefine';
    my $orig = \&FakeOntap::set_consistency_group_snapshot_policy;
    local *FakeOntap::set_consistency_group_snapshot_policy = sub {
        $NOW += 8;
        return $orig->(@_);
    };
    ($err, $warn) = update({ snapshot_policy => 'hourly' });
}
like($warn, qr/\Qnot all brought to the new snapshot_policy within the time\E.*
    \Q run 'pvesm set st1 --snapshot_policy hourly' again\E/x, 'policy cut short: said');
like(PVE::Tools::file_get_contents($flag), qr/^snapshot_policy /, '... left to pvestatd');
is(scalar($ontap->calls_of('list_volume_snapshot_policies')), 0, '... before the volumes');
$NOW += 10;
($err, $warn) = status({ %$scfg, snapshot_policy => 'hourly' });
is($ontap->cg('pve_cg_vm_102')->{policy}, 'hourly', 'pvestatd finishes it');
next_pass('policy finished', { %$scfg, snapshot_policy => 'hourly' });

# what pvestatd changed is said whatever the objects: a pass whose only
# change is a volume's own schedule, a disk in no CG (ONTAP before 9.12.1)
# given the policy or a template's cleared, says so too
sub policy_writes {
    return [$ontap->calls_of('set_consistency_group_snapshot_policy'),
        $ontap->calls_of('set_volume_snapshot_policy')];
}

setup();
$ontap->add_cg("pve_cg_vm_10$_", "vm_10${_}_disk_0") for 0 .. 1;
$ontap->cg("pve_cg_vm_10$_")->{policy} = 'hourly' for 0 .. 1;
$ontap->vol("vm_10${_}_disk_0")->{policy} = 'hourly' for 3 .. 5;
PVE::Storage::Custom::OntapNvmeTcpPlugin::_defer_reconciles('st1', { snapshot_policy => 'hourly' });
$NOW += 10;
($err, $warn) = status({ %$scfg, snapshot_policy => 'hourly' });
is_deeply(policy_writes(), ['set_volume_snapshot_policy ' . uuid('vm_102_disk_0') . ' hourly'],
    'pvestatd, a disk in no CG without the policy: only its own schedule set');
is($warn, "storage 'st1': the existing ONTAP objects were brought to the snapshot_policy of"
    . " the configuration\n", '... saying so');
next_pass('a disk\'s own schedule set', { %$scfg, snapshot_policy => 'hourly' });

setup();
$ontap->add_volume('base_106_disk_0', policy => 'hourly');
PVE::Storage::Custom::OntapNvmeTcpPlugin::_defer_reconciles('st1', { snapshot_policy => 'none' });
$NOW += 10;
($err, $warn) = status();
is_deeply(policy_writes(), ['set_volume_snapshot_policy ' . uuid('base_106_disk_0') . ' none'],
    'pvestatd, a template with a schedule: only its schedule cleared');
is($warn, "storage 'st1': the existing ONTAP objects were brought to the snapshot_policy of"
    . " the configuration\n", '... saying so');
next_pass('a template\'s schedule cleared');

# a node that does not poll the storage cannot finish it: say so
setup();
$PATCH_SECS = 6;
($err, $warn) = update({ snapshot_autodelete => 1, nodes => { 'some-other-node' => 1 } });
like($warn, qr/ lock; to finish it, run 'pvesm set st1 --snapshot_autodelete 1' again/,
    'storage not used on this node: re-run it');

# done in the hook where no pvestatd polls the storage: nothing is left for
# a check none makes; an entry an earlier update left is taken over, for
# the new value
setup();
$ontap->add_cg("pve_cg_vm_10$_", "vm_10${_}_disk_0") for 0 .. 2;
($err, $warn) = update({ snapshot_policy => 'hourly', nodes => { 'some-other-node' => 1 } });
is($warn, '', 'storage not used on this node, the reconcile done in the hook: quietly');
is_deeply([map { $_->{policy} } map { $ontap->cg("pve_cg_vm_10$_") } 0 .. 2],
    [('hourly') x 3], '... on every CG');
ok(!-s $flag, '... nothing left to pvestatd');
($err, $warn) = update({ snapshot_autodelete => 1, disable => 1 });
is($warn, '', 'storage disabled, the reconcile done in the hook: quietly');
is(enabled(), 6, '... on every volume');
ok(!-s $flag, '... nothing left to pvestatd');
PVE::Storage::Custom::OntapNvmeTcpPlugin::_defer_reconciles('st1', { snapshot_policy => 'daily' });
($err, $warn) = update({ snapshot_policy => 'none', nodes => { 'some-other-node' => 1 } });
like(pending_text(), qr/^snapshot_policy [0-9]+ none$/,
    '... an entry an earlier update left: taken over, for the new value');

# ONTAP unreachable from the hook: pvestatd tries later
setup();
$ontap->fail('list_volume_snapshot_autodelete',
    "cannot reach ONTAP API at https://10.0.0.2 on GET /api/storage/volumes: timeout\n");
($err, $warn) = update({ snapshot_autodelete => 1 });
ok(!$err, 'ONTAP unreachable: the update goes through');
ok(-s $flag, '... the reconcile left to pvestatd');
is(scalar($ontap->calls_of('list_volume_snapshot_policies')), 0, '... no second listing');

# a refused listing (fields an older ONTAP does not know): every volume
setup();
$ontap->fail('list_volume_snapshot_autodelete',
    "ONTAP API error (400) on GET /api/storage/volumes at https://10.0.0.2: Unknown field\n");
($err, $warn) = update({ snapshot_autodelete => 1 });
is(scalar(@{patched()}), 6, 'fields refused: every volume PATCHed');

# -- storage API < 13: the legacy hook gets the values set, not what is deleted -------

my $current;
sub legacy_update {
    my ($update) = @_;

    my $warn = '';
    local $SIG{__WARN__} = sub { $warn .= $_[0] };
    no warnings 'redefine';
    local *PVE::Storage::config = sub { return { ids => { st1 => $current } } };
    my $ok = eval { $P->on_update_hook('st1', $update); 1 };
    return ($ok ? undef : $@, $warn);
}

sub autodelete_on {
    setup();
    $ontap->vol("vm_10${_}_disk_0")->{autodelete} = { enabled => 1, prefix => 'pve_',
        defer_delete => 'prefix' } for 0 .. 5;
    $current = { %$scfg, snapshot_autodelete => 1 };
}

# a value set: reconciled in the hook, with the configuration it reads, as
# on_update_hook_full does
setup();
$current = { %$scfg };
($err, $warn) = legacy_update({ snapshot_autodelete => 1 });
ok(!$err, 'legacy hook, autodelete on') or diag($err);
is($warn, '', '... quietly');
is_deeply([sort @{patched()}], [sort map { uuid("vm_10${_}_disk_0") } 0 .. 5],
    '... PATCHing the volumes of the storage, and those only');
like(pending_text(), qr/^snapshot_autodelete [0-9]+ 1$/,
    '... a check left to pvestatd');

setup();
$current = { %$scfg };
$t0 = $NOW;
$PATCH_SECS = 6;
($err, $warn) = legacy_update({ snapshot_autodelete => 1 });
ok(!$err, 'legacy hook, a slow reconcile: the update goes through') or diag($err);
is(scalar(@{patched()}), 4, '... stopped once its 20 s were spent');
is($warn, "storage 'st1': the existing ONTAP objects were not all brought to the new"
    . " snapshot_autodelete within the time 'pvesm set' may hold the storage configuration"
    . " lock; pvestatd on this node finishes it in the background, outside the lock, or run"
    . " 'pvesm set st1 --snapshot_autodelete 1' again (each run goes on where the last one"
    . " stopped)\n", '... saying so');
is(-e $flag ? PVE::Tools::file_get_contents($flag) : undef,
    'snapshot_autodelete ' . ($t0 + 24) . " 1\n", '... left to pvestatd, for the new value');
$PATCH_SECS = 0;
$NOW += 10;
status({ %$scfg, snapshot_autodelete => 1 });
is(enabled(), 6, '... which finishes it');
next_pass('legacy hook, finished', { %$scfg, snapshot_autodelete => 1 });

setup();
$current = { %$scfg };
$ontap->add_cg("pve_cg_vm_10$_", "vm_10${_}_disk_0") for 0 .. 2;
($err, $warn) = legacy_update({ snapshot_policy => 'hourly' });
ok(!$err, 'legacy hook, policy') or diag($err);
is_deeply([map { $_->{policy} } map { $ontap->cg("pve_cg_vm_10$_") } 0 .. 2],
    [('hourly') x 3], '... on every CG');
like(pending_text(), qr/^snapshot_policy [0-9]+ hourly$/,
    '... done, a check left to pvestatd');

# deleted: pvestatd turns it off once the saved configuration shows it
autodelete_on();
($err, $warn) = legacy_update({});
ok(!$err, 'legacy hook, an update that may delete snapshot_autodelete') or diag($err);
is_deeply([patched(), $warn], [[], ''], '... nothing PATCHed in the hook, quietly');
like(PVE::Tools::file_get_contents($flag), qr/^snapshot_autodelete [0-9]+ 0 maybe$/,
    '... left to pvestatd, should it be a deletion');
$NOW += 10;
($err, $warn) = status($current);
is_deeply([patched(), $warn], [[], ''], 'configuration not saved yet: nothing PATCHed');
ok(-s $flag, '... still pending');
$NOW += 61;
($err, $warn) = status($scfg);
is(enabled(), 0, 'saved without it: every volume turned off');
is($warn, "storage 'st1': the existing ONTAP objects were brought to the snapshot_autodelete"
    . " of the configuration\n", '... saying so');
ok(!-s $flag, '... no longer pending');

# not deleted: dropped, quietly, without asking ONTAP
autodelete_on();
legacy_update({ content => 'images' });
$NOW += 10;
$ontap->{calls} = [];
status($current);
$NOW += 299;
($err, $warn) = status($current);
ok(!-s $flag, 'not a deletion: dropped once the configuration had time to be saved');
is_deeply([$warn, [grep { /snapshot_autodelete/ } @{$ontap->{calls}}]], ['', []],
    '... quietly, and nothing asked of ONTAP');
is(enabled(), 6, '... the volumes keep it');

# set by the update: the hook reconciles it, nothing is left for a deletion
autodelete_on();
($err, $warn) = legacy_update({ snapshot_autodelete => 0 });
is(enabled(), 0, 'set by the legacy hook: reconciled at once');
like(pending_text(), qr/^snapshot_autodelete [0-9]+ 0$/,
    '... a check pending, not one for a deletion');

# at its default already: nothing a deletion could change
setup();
$current = { %$scfg };
legacy_update({});
ok(!-s $flag, 'option not set: nothing pending');

# an entry left for a value an update set is kept
autodelete_on();
PVE::Storage::Custom::OntapNvmeTcpPlugin::_defer_reconciles('st1', { snapshot_autodelete => 1 });
legacy_update({});
like(PVE::Tools::file_get_contents($flag), qr/^snapshot_autodelete [0-9]+ 1$/,
    'an entry for a value set: kept');

# the storage is not polled on this node: say how to apply a deletion
autodelete_on();
$current->{nodes} = { 'some-other-node' => 1 };
($err, $warn) = legacy_update({});
ok(!-s $flag, 'not polled here: nothing left to pvestatd');
is($warn, "storage 'st1': this PVE release does not tell the plugin which options an update"
    . " deletes: if this one deletes snapshot_autodelete, the existing ONTAP objects keep the"
    . " old setting, as pvestatd on this node cannot reconcile them; to apply it at once, run"
    . " 'pvesm set st1 --snapshot_autodelete 0' instead\n", '... said');

# -- a deferral waiting for the lock while the last entry is dropped -------------------

# Is process $pid waiting for a flock (see /proc/locks)?
sub waits_for_flock {
    my ($pid) = @_;

    open(my $fh, '<', '/proc/locks') or return 0;
    return scalar(grep { m{\A[0-9]+: -> FLOCK\s+\S+\s+\S+\s+\Q$pid\E\s} } <$fh>);
}

SKIP: {
    skip 'needs /proc/locks to see a process wait for the lock', 2 if !-r '/proc/locks';
    setup();
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_defer_reconciles('st1',
        { snapshot_autodelete => 1 });
    my ($child, $seen);
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_pending_reconciles('st1', sub {
        my ($pending) = @_;
        # another process opens the file now, and waits for the lock held here
        # (a program of its own: a forked copy would share the lock held here)
        $child = fork() // die "cannot fork: $!\n";
        if (!$child) {
            exec($^X, (map { "-I$_" } grep { !ref($_) } @INC),
                '-MPVE::Storage', '-MPVE::Storage::Custom::OntapNvmeTcpPlugin', '-e',
                '$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = shift;'
                . ' PVE::Storage::Custom::OntapNvmeTcpPlugin::_defer_reconciles("st1",'
                . ' { snapshot_policy => "hourly" })', "$tmp/run")
                or POSIX::_exit(127);
        }
        for (1 .. 1000) {
            last if $seen = waits_for_flock($child);
            select(undef, undef, undef, 0.01);
        }
        delete $pending->{snapshot_autodelete};
    });
    my $status;
    for (1 .. 3000) {
        last if waitpid($child, POSIX::WNOHANG()) == $child && defined($status = $?);
        select(undef, undef, undef, 0.01);
    }
    kill('KILL', $child) if !defined($status);
    is($status, 0, 'deferred by another process meanwhile');
    # a process that only opened the file after the entry was dropped finds
    # it whatever became of the file: say that the race was not run, rather
    # than pass
    skip 'the other process was not seen waiting for the lock within 10 s', 1 if !$seen;
    is_deeply([keys %{ PVE::Storage::Custom::OntapNvmeTcpPlugin::_pending_reconciles('st1') }],
        ['snapshot_policy'], '... while the last entry was dropped: still pending');
}

done_testing();
