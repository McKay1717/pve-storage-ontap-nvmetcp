#!/usr/bin/perl

# A create ONTAP said done is the operation's only when the volume of its
# name shows the create's mark (its comment): between the create and the
# look, the new volume can have been deleted and its name taken by another
# (an older plugin sharing the prefix, a hand). Such a volume is neither used
# nor deleted, nor taken out of its consistency group; without a mark (an
# ONTAP that took no comment), a volume of the name that cannot be told by
# its UUID is left alone too. The in-memory ONTAP (t/lib/FakeOntap.pm)
# stands in; nothing touches ONTAP or /etc/pve.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use File::Path qw(make_path);
use File::Temp ();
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
my $storeid = 'ontaptest';
my $scfg = {
    type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve',
    storage_prefix => 'p1_', ontap_portal => '10.1.0.1',
};

my $tmp = File::Temp::tempdir(CLEANUP => 1);
$PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = "$tmp/sys";
$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$tmp/run";
make_path("$tmp/sys/class/nvme", "$tmp/run");

my ($ontap, $rescan_hook);
no warnings 'redefine';
local *PVE::Cluster::cfs_lock_domain = \&NoPmxcfs::run_locked;
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::find_free_diskname = sub { 'vm-100-disk-1' };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { 'nqn.host1' };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_auth = sub { {} };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_ensure_connected = sub { () };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan = sub {
    $rescan_hook->() if $rescan_hook;
};
local *Time::HiRes::sleep = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { };
use warnings 'redefine';

my $warnings = '';
$SIG{__WARN__} = sub { $warnings .= $_[0] };

my $OTHER_MARK = 'pve-storage-ontap-nvmetcp create 00000000000000aa';
my $mark_re = qr/pve-storage-ontap-nvmetcp create [0-9a-f]{16}/;

sub setup {
    my (%opt) = @_;
    $ontap = FakeOntap->new(namespaces => 1, %opt);
    $ontap->add_volume('p1_vm_100_disk_0');
    $ontap->add_cg('p1_pve_cg_vm_100', 'p1_vm_100_disk_0');
    $ontap->add_volume('p1_base_900_disk_0',
        ns => { uuid => 'ns-base', name => '/vol/p1_base_900_disk_0/p1_vm_900_disk_0' });
    $ontap->put_snapshot('p1_base_900_disk_0', 'pve_base');
    $ontap->{calls} = [];
    $warnings = '';
    $rescan_hook = undef;
}

sub alloc {
    my ($vmid, $name) = @_;
    my $r = eval { $P->alloc_image($storeid, $scfg, $vmid // 100, 'raw', $name, 1024 * 1024) };
    return ($r, $@);
}

sub clone {
    my $r = eval { $P->clone_image($scfg, $storeid, 'base-900-disk-0', 100) };
    return ($r, $@);
}

# the volume of $name gone, another's of the name there: carrying another
# create's mark, empty unless %opt says
sub replace_with_other {
    my ($name, %opt) = @_;
    my $v = $ontap->vol($name);
    delete $ontap->{vols}{ $v->{uuid} } if $v;
    $ontap->add_volume($name, uuid => 'vol-other', ns => undef, comment => $OTHER_MARK, %opt);
}

sub calls_matching {
    my ($re) = @_;
    return [grep { $_ =~ $re } @{$ontap->{calls}}];
}

my ($r, $err);

# -- an allocation whose volume of the name is another's right after the
# create: not used, nothing made in it, nothing deleted
setup();
{
    no warnings 'redefine';
    my $create = \&FakeOntap::create_volume;
    local *FakeOntap::create_volume = sub {
        my ($self, $name) = @_;
        my $res = $create->(@_);
        replace_with_other($name);
        return $res;
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
like($err, qr/^\Qcannot confirm volume 'p1_vm_100_disk_1' after creating it: volume\E
    \Q 'p1_vm_100_disk_1' on ONTAP is not shown to be the one this create asked for (it carries\E
    .*\Q); its rollback left it, as said.\E/x,
    'an allocation, the name passed to another volume: fails, saying why') or diag($err);
like($warnings, qr/^\Qrollback of volume 'p1_vm_100_disk_1': it carries another comment\E/m,
    '... its rollback, by the mark, leaving the other volume, said');
my $o = $ontap->vol('p1_vm_100_disk_1');
ok($o && $o->{uuid} eq 'vol-other' && !$o->{ns}, '... nothing made in the other volume');
is_deeply(calls_matching(qr/^(?:create_namespace|map_namespace|add_volume_to_consistency|delete_)/),
    [], '... nothing created, mapped, grouped or deleted');
ok(!grep({ $_ eq 'p1_vm_100_disk_1' } @{ $ontap->cg('p1_pve_cg_vm_100')->{members} }),
    '... nor put in the VM\'s group');

# ... and the same for a linked clone: another's clone of the base under the
# name, its namespace mapped nowhere yet, is never mapped as the clone's disk
setup();
{
    no warnings 'redefine';
    my $clone_volume = \&FakeOntap::clone_volume;
    local *FakeOntap::clone_volume = sub {
        my ($self, $new) = @_;
        my $res = $clone_volume->(@_);
        replace_with_other($new,
            ns => { uuid => 'ns-old', name => "/vol/$new/p1_vm_900_disk_0", maps => [] });
        return $res;
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
like($err, qr/^\Qclone of 'base-900-disk-0' failed: the volume of the namespace found in\E
    \Q 'p1_vm_100_disk_1' (UUID vol-other) is not taken for the clone: it carries another\E
    \Q comment, where the clone carries its mark '\E$mark_re\Q'\E$/x,
    'a linked clone, the name passed to another clone: fails, saying why') or diag($err);
is_deeply(calls_matching(qr/^(?:map_namespace|unmap_namespace|delete_)/), [],
    '... the other clone\'s namespace never mapped, nothing deleted');
ok($ontap->vol('p1_vm_100_disk_1'), '... the other clone left');

# ... a linked clone whose lookup by name lags, its namespace listed: the
# volume that namespace is in, read by its UUID, must carry the clone's mark
setup(lag => { get_volume_identity => 1 });
{
    no warnings 'redefine';
    my $identity = \&FakeOntap::get_volume_identity_by_uuid;
    local *FakeOntap::get_volume_identity_by_uuid = sub {
        my $id = $identity->(@_);
        return $id ? { %$id, comment => $OTHER_MARK } : $id;
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
like($err, qr/\Qthe volume of the namespace found in 'p1_vm_100_disk_1' (UUID \E\S+\Q) is not\E
    \Q taken for the clone: it carries another comment, where the clone carries its mark '\E
    $mark_re\Q'\E/x,
    'a linked clone told by its namespace\'s place, another mark on that volume: fails')
    or diag($err);
is_deeply(calls_matching(qr/^map_namespace/), [], '... its namespace never mapped');

# -- an ONTAP that takes no comment: the volume of the name cannot be told
# from another's without its UUID, and is left

setup(refuse_comment => 1, lag => { get_volume_uuid => 5 });
($r, $err) = alloc();
like($err, qr/\Qwas accepted by ONTAP but not shown in time; it carries no mark of this create\E
    \Q (ONTAP took no comment), so it cannot be told from another volume of its name: left\E
    \Q alone\E/x, 'no mark, the volume not shown in time: left, said') or diag($err);
is_deeply(calls_matching(qr/^delete_/), [], '... nothing deleted');

setup(refuse_comment => 1, lag => { list_namespaces => 20, get_namespace_by_name => 20 });
($r, $err) = clone();
like($err, qr/cloned namespace not found/,
    'a linked clone without its mark, its namespace never listed (no UUID): fails');
is_deeply(calls_matching(qr/^(?:unmap_namespace|delete_)/), [],
    '... the volume of the name, which cannot be told from another\'s, never deleted');
like($warnings, qr/\Qwas left by its rollback. Check on ONTAP whose it is (the create could not\E
    \Q give it a mark to tell it by)\E/x, '... said left');

# -- the rollback of a consistency-group step: only the member of the
# operation's UUID is taken out, or its new group deleted

setup();
$rescan_hook = sub {
    # the name passed to another volume, which a storage of the prefix put
    # in the group of that name (the fake lists members by name, with the
    # UUID of the volume that name has now)
    replace_with_other('p1_vm_100_disk_1',
        ns => { uuid => 'ns-other', name => '/vol/p1_vm_100_disk_1/p1_vm_100_disk_1',
            maps => ['other'] });
    die "received interrupt\n";
};
($r, $err) = alloc();
is($err, "received interrupt\n", 'an allocation stopped at its last step: the abort');
is_deeply(calls_matching(qr/^remove_volume_from_consistency_group /), [],
    '... the member of the name, another volume by then, not taken out of the group');
ok(grep({ $_ eq 'p1_vm_100_disk_1' } @{ $ontap->cg('p1_pve_cg_vm_100')->{members} }),
    '... the group still lists it');
is(($ontap->vol('p1_vm_100_disk_1') // {})->{uuid}, 'vol-other', '... the other volume kept');
like($warnings, qr/^\QCG p1_pve_cg_vm_100 lists a volume 'p1_vm_100_disk_1' that is not the one\E
    \Q this rollback is for (UUID \E\S+\Q): left in the group - check on ONTAP whose it is\E$/mx,
    '... said');

setup();
$rescan_hook = sub {
    replace_with_other('p1_vm_300_disk_1',
        ns => { uuid => 'ns-other', name => '/vol/p1_vm_300_disk_1/p1_vm_300_disk_1',
            maps => ['other'] });
    die "received interrupt\n";
};
($r, $err) = alloc(300, 'vm-300-disk-1');
ok(scalar(@{ calls_matching(qr/^create_consistency_group p1_pve_cg_vm_300 p1_vm_300_disk_1$/) }),
    'an allocation that created its VM\'s group, stopped at its last step');
is_deeply(calls_matching(qr/^delete_consistency_group /), [],
    '... the group, whose only member is another volume by then, not deleted');
ok($ontap->cg('p1_pve_cg_vm_300'), '... it is still there');

# -- a linked clone told by its namespace's place: the volume of that UUID,
# read by it, must carry the clone's name and mark

sub clone_with_place_read {
    my ($read) = @_;
    setup();
    my $n = 0;
    no warnings 'redefine';
    my $orig = \&FakeOntap::get_volume_identity_by_uuid;
    local *FakeOntap::get_volume_identity_by_uuid = sub {
        my $id = $orig->(@_);
        return $read->($id, ++$n, @_);
    };
    use warnings 'redefine';
    return clone();
}

($r, $err) = clone_with_place_read(sub { my ($id) = @_; return { %$id, name => 'p1_vm_300_disk_7' } });
like($err, qr/\Qis not taken for the clone: it is volume 'p1_vm_300_disk_7', where the clone\E/,
    'the place\'s volume, of another name: not the clone');
is_deeply(calls_matching(qr/^map_namespace/), [], '... nothing mapped');

($r, $err) = clone_with_place_read(sub {
    my ($id, $n) = @_;
    return $n == 1 ? { %$id, comment => undef } : $id;
});
is($err, '', 'the place\'s volume showing its comment a read late: the clone done');
is(scalar(my @reads = $ontap->calls_of('get_volume_identity_by_uuid')), 2, '... read again once');

($r, $err) = clone_with_place_read(sub { my ($id, $n) = @_; return $n == 1 ? undef : $id });
is($err, '', 'the place\'s volume not shown at the first read by UUID: the clone done');
is(scalar(@reads = $ontap->calls_of('get_volume_identity_by_uuid')), 2, '... read again once');

# a namespace ONTAP gives no place: the volume of the name, looked up as
# after any create; never shown, though its namespace is
setup(lag => { get_volume_identity => 20 });
{
    no warnings 'redefine';
    my $list = \&FakeOntap::list_namespaces;
    local *FakeOntap::list_namespaces = sub {
        my $nss = $list->(@_);
        delete $_->{location} for @{$nss // []};
        return $nss;
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
like($err, qr/\Qclone 'p1_vm_100_disk_1' is not shown by ONTAP, though its namespace is\E/,
    'a namespace without its place, the clone not shown by its name: fails');
is_deeply(calls_matching(qr/^map_namespace/), [], '... nothing mapped');

# -- an allocation whose comment ONTAP shows only after the create's look:
# not taken, and its rollback, by the mark, deletes it once it shows
setup();
{
    my $n = 0;
    no warnings 'redefine';
    my $orig = \&FakeOntap::get_volume_identity;
    local *FakeOntap::get_volume_identity = sub {
        my $id = $orig->(@_);
        return $id && ++$n <= 3 ? { %$id, comment => undef } : $id;
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
like($err, qr/^\Qcannot confirm volume 'p1_vm_100_disk_1' after creating it: \E.*\Qwhether it is\E
    \Q the create's is not known: it carries no comment yet\E.*\Q; ONTAP showed it later, and it\E
    \Q is deleted\E/sx, 'an allocation whose comment shows late: fails, its volume deleted by mark')
    or diag($err);
ok(!$ontap->vol('p1_vm_100_disk_1'), '... gone');

# -- a Stop while an allocation waits to read its comment again: the volume
# not taken, its rollback by the mark, what is left said, then the abort
setup();
{
    my $stopped = 0;
    no warnings 'redefine';
    my $orig = \&FakeOntap::get_volume_identity;
    local *FakeOntap::get_volume_identity = sub {
        my $id = $orig->(@_);
        return $id ? { %$id, comment => undef } : $id;
    };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub {
        die "received interrupt\n" if !$stopped++;
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
is($err, "received interrupt\n", 'an allocation stopped while it reads its comment again: the abort');
is_deeply(calls_matching(qr/^(?:create_namespace|map_namespace|add_volume_to_consistency)/), [],
    '... the volume not taken');
like($warnings, qr/^\Qstorage 'ontaptest': volume 'p1_vm_100_disk_1' of the stopped allocation:\E/m,
    '... what is left said');

# -- without a mark, an abort while the new volume is looked for: said left
setup(refuse_comment => 1);
$ontap->fail('get_volume_uuid', "received interrupt\n");
($r, $err) = alloc();
is($err, "received interrupt\n", 'an allocation without its mark, stopped at its look: the abort');
like($warnings, qr/^\Qstorage 'ontaptest': volume 'p1_vm_100_disk_1' of the stopped allocation: it\E
    \Q carries no mark of this create\E/mx, '... the volume said left');
is_deeply(calls_matching(qr/^delete_/), [], '... nothing deleted');

# -- a group member ONTAP shows without its UUID goes by its name, as before
setup();
$rescan_hook = sub { die "received interrupt\n" };
{
    no warnings 'redefine';
    my $orig = \&FakeOntap::get_consistency_group;
    local *FakeOntap::get_consistency_group = sub {
        my $cg = $orig->(@_);
        return $cg if !$cg;
        return { %$cg, volumes => [map { { name => $_->{name} } } @{ $cg->{volumes} // [] }] };
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
is($err, "received interrupt\n", 'members shown without their UUID, an allocation stopped: the abort');
ok(scalar(@{ calls_matching(qr/^remove_volume_from_consistency_group \S+ p1_vm_100_disk_1$/) }),
    '... its volume taken out of the group by its name');

done_testing();
