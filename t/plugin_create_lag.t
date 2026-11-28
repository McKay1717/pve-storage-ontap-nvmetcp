#!/usr/bin/perl

# A read that closely follows a create may miss the new object on a busy
# ONTAP: the lookups an allocation, a linked clone, a VM's new CG and a
# template's missing pve_base make right after creating them are retried
# (5 times, 12 for an SVM-scoped account, pausing 1, 2, 3, 4 and then 5 s),
# so a short lag costs nothing. An object that never shows up fails the
# operation, which removes what it created (the volume, its namespace); a
# lookup that fails is not retried. The in-memory ONTAP (t/lib/FakeOntap.pm)
# misses each new object for its first lookups (its option lag); nothing
# sleeps, nothing touches ONTAP or /etc/pve.

use strict;
use warnings;

our @SLEPT;
BEGIN {
    *CORE::GLOBAL::sleep = sub (;$) { push @main::SLEPT, $_[0]; return $_[0] };
}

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

my $P = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $scfg = { type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve' };

my ($ontap, @warnings);
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
# the per-VM lock is had at once (see t/lib/NoPmxcfs.pm)
local *PVE::Cluster::cfs_lock_domain = \&NoPmxcfs::run_locked;
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::find_free_diskname = sub { 'vm-100-disk-1' };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan = sub { };
# the plugin's wall-clock pauses (_pause) through the sleep() mocked above
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { sleep($_[0]) };
use warnings 'redefine';

$SIG{__WARN__} = sub { push @warnings, $_[0] };

sub setup {
    $ontap = FakeOntap->new(@_);
    @SLEPT = ();
    @warnings = ();
}

sub alloc {
    my ($cfg) = @_;

    my $r = eval { $P->alloc_image('st1', $cfg // $scfg, 100, 'raw', undef, 1024 * 1024) };

    return ($r, $@);
}

# what the in-memory ONTAP has of $vol (a CG with cg => 1), or an empty
# hash: a failed check goes on to the next one
sub has {
    my ($vol, $cg) = @_;

    return ($cg ? $ontap->cg($vol) : $ontap->vol($vol)) // {};
}

sub gone {
    my ($what) = @_;

    ok(!$ontap->vol('vm_100_disk_1'), "$what: the volume removed");
    is(scalar($ontap->calls_of('delete_volume')), 1, '... by the rollback');
}

# -- alloc_image: the new volume -------------------------------------------
# (looked for with its comment, the create's mark: see _confirm_followed_create)

setup(lag => { get_volume_identity => 2 });
my ($r, $err) = alloc();
is($r, 'vm-100-disk-1', 'volume missed by 2 lookups: allocated') or diag($err);
is_deeply(\@SLEPT, [1, 2], '... after pauses of 1 and 2 s');
ok(has('vm_100_disk_1')->{ns}, '... with its namespace');

setup(lag => { get_volume_identity => 5 });
($r, $err) = alloc();
is($err, "volume 'vm_100_disk_1' was accepted by ONTAP but not shown in time; ONTAP showed it"
    . " later, and it is deleted\n", 'volume missed by all 5 lookups: allocation fails, saying'
    . ' the volume deleted');
is_deeply(\@SLEPT, [1, 2, 3, 4], '... after 4 pauses');
gone('volume not visible');

# ... while a namespace, which the allocation did not make, is inside it: the
# rollback leaves it alone with the volume, as ONTAP deletes a volume with
# what it holds
setup(lag => { get_volume_identity => 5 });
{
    no warnings 'redefine';
    my $create = \&FakeOntap::create_volume;
    local *FakeOntap::create_volume = sub {
        my ($self, $name) = @_;
        my $res = $create->(@_);
        $self->vol($name)->{ns} = { uuid => 'ns-other', name => "/vol/$name/$name" };
        return $res;
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
like($err, qr/^\Qvolume 'vm_100_disk_1' was accepted by ONTAP but not shown in time; its\E
    \Q rollback left it, as said. If its comment on ONTAP is 'pve-storage-ontap-nvmetcp create\E
    \ [0-9a-f]{16}\Q' and it holds no namespace, it is the create's, with no data and nothing\E
    \Q in PVE naming it: remove it with 'pvesm free st1:vm-100-disk-1'\E\n\z/x,
    'volume missed by all 5 lookups, another\'s namespace inside: allocation fails, removing'
    . ' it only if it holds no namespace');
ok((has('vm_100_disk_1')->{ns} // {})->{uuid} eq 'ns-other', '... the volume left alone, with it');
ok(!$ontap->calls_of('delete_volume') && !$ontap->calls_of('delete_namespace'),
    '... nothing deleted');
like(join('', @warnings), qr/^\Qrollback of volume 'vm_100_disk_1': a namespace is inside it\E/m,
    '... said');

# an SVM-scoped account may be handed a job it cannot follow: 12 lookups
setup(svm_scoped => 1, lag => { get_volume_identity => 11 });
($r, $err) = alloc();
is($r, 'vm-100-disk-1', 'SVM-scoped, volume missed by 11 lookups: allocated') or diag($err);
is_deeply(\@SLEPT, [1, 2, 3, 4, (5) x 7], '... at the 12th');

setup(svm_scoped => 1, lag => { get_volume_identity => 12 });
($r, $err) = alloc();
like($err, qr/^volume 'vm_100_disk_1' was accepted by ONTAP but not shown in time; ONTAP/,
    'SVM-scoped, missed by all 12: allocation fails');
gone('SVM-scoped volume not visible');

# the task stopped while the volume is looked for: the abort, as it is, once
# the rollback is over
setup();
$ontap->fail('get_volume_identity', "received interrupt\n");
($r, $err) = alloc();
is($err, "received interrupt\n", 'stopped while the new volume is looked for: the abort');
ok(scalar($ontap->calls_of('delete_volume')), '... after the rollback');

# a lookup that fails is the error, not a miss: no retry
my $unreachable = "cannot reach ONTAP API at https://10.0.0.2 on GET /api/storage/volumes:"
    . " read timeout\n";
setup();
$ontap->fail('get_volume_identity', $unreachable);
($r, $err) = alloc();
is($err, "cannot confirm volume 'vm_100_disk_1' after creating it: "
    . ($unreachable =~ s/\n\z//r) . "; ONTAP showed it later, and it is deleted\n",
    'volume lookup failing: allocation fails with its reason');
is_deeply(\@SLEPT, [], '... at once');
gone('volume lookup failing');

# -- alloc_image: the namespace, when its POST answers without its record ----

setup(no_records => 1);
($r, $err) = alloc();
is($r, 'vm-100-disk-1', 'namespace POST without a record: looked up') or diag($err);
is(scalar($ontap->calls_of('get_namespace_by_name')), 1, '... once');

setup(no_records => 1, lag => { get_namespace_by_name => 2 });
($r, $err) = alloc();
is($r, 'vm-100-disk-1', '... missed by 2 lookups: allocated') or diag($err);
is_deeply(\@SLEPT, [1, 2], '... after pauses of 1 and 2 s');
my $ns_uuid = (has('vm_100_disk_1')->{ns} // {})->{uuid} // 'none';
is(($ontap->calls_of('map_namespace_to_subsystem'))[0],
    "map_namespace_to_subsystem subsys-pve $ns_uuid", '... and its namespace mapped');

setup(no_records => 1, lag => { get_namespace_by_name => 5 });
($r, $err) = alloc();
is($err, "failed to create namespace vm_100_disk_1: ONTAP does not show it after its"
    . " creation\n", '... missed by all 5: allocation fails');
gone('namespace not visible');
is(scalar($ontap->calls_of('delete_namespace')), 1, '... its namespace first');

setup(no_records => 1);
$ontap->fail('get_namespace_by_name', $unreachable);
($r, $err) = alloc();
is($err, "failed to create namespace vm_100_disk_1: $unreachable",
    '... lookup failing: allocation fails with its reason');
is_deeply(\@SLEPT, [], '... at once');
gone('namespace lookup failing');

# -- the VM's new CG ------------------------------------------------------------

# the CG's read-back misses it: retried, so the disk is not given a schedule
# of its own on top of the CG's
setup(lag => { get_consistency_group => 2 });
($r, $err) = alloc({ %$scfg, snapshot_policy => 'hourly' });
is($r, 'vm-100-disk-1', 'new CG missed by 2 read-backs: allocated') or diag($err);
is_deeply(has('pve_cg_vm_100', 1)->{members}, ['vm_100_disk_1'], '... the disk in the CG');
is(has('pve_cg_vm_100', 1)->{policy}, 'hourly', '... which has the schedule');
is(has('vm_100_disk_1')->{policy}, 'none', '... the disk none of its own');
is_deeply(\@warnings, [], '... quietly');

# -- clone_image ------------------------------------------------------------------

sub template {
    my (%opt) = @_;

    setup(%opt);
    $ontap->add_volume('base_900_disk_0',
        ns => { uuid => 'ns-base', name => '/vol/base_900_disk_0/vm_900_disk_0' });
}

sub clone {
    my $r = eval { $P->clone_image($scfg, 'st1', 'base-900-disk-0', 100) };
    return ($r, $@);
}

# the clone's namespace is looked up by name, then by its volume
template(lag => { get_namespace_by_name => 2, list_namespaces => 2 });
$ontap->put_snapshot('base_900_disk_0', 'pve_base');
($r, $err) = clone();
is($r, 'base-900-disk-0/vm-100-disk-1', 'clone\'s namespace missed by 2 lookups: cloned')
    or diag($err);
is_deeply(\@SLEPT, [1, 2], '... after pauses of 1 and 2 s');
is(scalar($ontap->calls_of('delete_volume')), 0, '... the clone kept');

template(lag => { get_namespace_by_name => 5, list_namespaces => 5 });
$ontap->put_snapshot('base_900_disk_0', 'pve_base');
($r, $err) = clone();
is($err, "clone of 'base-900-disk-0' failed: cloned namespace not found in"
    . " 'vm_100_disk_1'\n", '... missed by all 5: the clone fails');
gone('clone\'s namespace not visible');

# a template without pve_base: the snapshot taken for the clone is waited for
template(lag => { get_snapshot_by_name => 2 });
($r, $err) = clone();
is($r, 'base-900-disk-0/vm-100-disk-1', 'pve_base taken, missed by 2 lookups: cloned')
    or diag($err);
is(($ontap->calls_of('clone_volume'))[0], 'clone_volume vm_100_disk_1 base_900_disk_0 pve_base',
    '... from it');
like($warnings[0] // '', qr/^base volume 'base_900_disk_0' had no 'pve_base' snapshot/,
    '... saying it was taken');

template(lag => { get_snapshot_by_name => 5 });
($r, $err) = clone();
is($err, "snapshot 'pve_base' of base volume 'base_900_disk_0' was accepted by ONTAP but is"
    . " not visible - check it on ONTAP\n", '... missed by all 5: no clone');
is(scalar($ontap->calls_of('clone_volume')), 0, '... none attempted');

done_testing();
