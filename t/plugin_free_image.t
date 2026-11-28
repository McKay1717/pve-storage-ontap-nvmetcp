#!/usr/bin/perl

# Freeing a disk without force_delete leaves its namespace inside the FlexVol
# that ONTAP keeps in its recovery queue, so that recovering the volume gives
# the disk back; the namespace is unmapped and the volume leaves its CG first.
# When ONTAP keeps the volume, what was undone is put back (online state, maps,
# CG); when it refuses a volume that holds a namespace, the namespace goes
# first, with a warning, but a delete that got no answer is not taken for that
# refusal. Once the volume is gone, a CG clean-up that fails only warns.
# force_delete deletes the namespace, then the volume, as before.
# list_images leaves out the namespaces of volumes waiting in the queue,
# should ONTAP list them. Runs against an in-memory ONTAP (t/lib/FakeOntap.pm);
# nothing touches ONTAP or /etc/pve.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use File::Temp ();
use HTTP::Response;
use JSON;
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
# no device of any namespace on this node (see _refuse_local_use)
$PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = File::Temp::tempdir(CLEANUP => 1);

my $ontap;
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
# the per-VM lock is had at once (see t/lib/NoPmxcfs.pm)
local *PVE::Cluster::cfs_lock_domain = \&NoPmxcfs::run_locked;
use warnings 'redefine';

my $scfg = { type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve' };

sub setup {
    $ontap = FakeOntap->new();
    for my $d (0, 1) {
        $ontap->add_volume("vm_100_disk_$d");
        $ontap->create_namespace("vm_100_disk_$d", "vm_100_disk_$d", 4096);
        $ontap->vol("vm_100_disk_$d")->{ns}{maps} = ['pve'];
    }
    $ontap->add_cg('pve_cg_vm_100', 'vm_100_disk_0', 'vm_100_disk_1');
    $ontap->{calls} = [];
}

sub free {
    my ($cfg, $volname) = @_;

    my $warn = '';
    local $SIG{__WARN__} = sub { $warn .= $_[0] };
    my $err = eval { $P->free_image('st1', $cfg // $scfg, $volname // 'vm-100-disk-0'); 1 }
        ? undef
        : $@;
    return ($err, $warn);
}

sub order {
    return [map { (split(/ /, $_))[0] } grep {
        /^(?:unmap_namespace_from_subsystem|delete_namespace|delete_volume|
            remove_volume_from_consistency_group|map_namespace_to_subsystem|
            add_volume_to_consistency_group)\b/x
    } @{$ontap->{calls}}];
}

sub kept {
    my ($what) = @_;

    my $v = $ontap->vol('vm_100_disk_0');
    ok($v && $v->{ns}, "$what: volume and namespace kept");
    is_deeply($v && $v->{ns}{maps}, ['pve'], '... mapped to its subsystem again');
    is_deeply($ontap->cg('pve_cg_vm_100')->{members}, ['vm_100_disk_1', 'vm_100_disk_0'],
        '... back in its consistency group');
}

# -- the recovery queue gets the disk ---------------------------------------------

setup();
my ($err, $warn) = free();
ok(!defined($err), 'freed') or diag($err);
is($warn, '', '... quietly');
ok(!$ontap->vol('vm_100_disk_0'), '... the volume is gone');
my ($queued) = @{$ontap->{queued} // []};
is($queued && $queued->{name}, 'vm_100_disk_0', '... into the recovery queue');
ok($queued && $queued->{ns}, '... with its namespace inside');
is_deeply($queued && $queued->{ns}{maps}, [], '... unmapped');
is_deeply(order(), [qw(remove_volume_from_consistency_group unmap_namespace_from_subsystem
    delete_volume)], '... out of its CG, unmapped, then deleted; the namespace not deleted');
like(($ontap->calls_of('delete_volume'))[0], qr/ 0$/, '... without force');
is_deeply($ontap->cg('pve_cg_vm_100')->{members}, ['vm_100_disk_1'], '... the CG keeps the other');

# -- force_delete: as before -------------------------------------------------------

setup();
($err) = free({ %$scfg, force_delete => 1 });
ok(!defined($err), 'force_delete: freed') or diag($err);
is_deeply(order(), [qw(remove_volume_from_consistency_group unmap_namespace_from_subsystem
    delete_namespace delete_volume)], '... the namespace, then the volume');
like(($ontap->calls_of('delete_volume'))[0], qr/ 1$/, '... with force');
ok(!@{$ontap->{queued} // []}, '... nothing queued');

# -- ONTAP refuses a volume holding a namespace ------------------------------------

setup();
$ontap->{refuse_ns_inside} = 1;
($err, $warn) = free();
ok(!defined($err), 'volume with a namespace refused: freed all the same') or diag($err);
like($warn, qr/^\QONTAP refused to delete volume 'vm_100_disk_0' with its namespace inside\E
    \Q (ONTAP API error (409) on DELETE \E.*\Qcontains NVMe namespaces. (code 917927)):\E
    \Q deleting the namespace first. The volume ONTAP keeps in its recovery queue then holds\E
    \Q no data: recovering it does not bring the disk back\E$/x, '... warning the queue is empty');
is_deeply(order(), [qw(remove_volume_from_consistency_group unmap_namespace_from_subsystem
    delete_volume delete_namespace delete_volume)], '... namespace deleted between two tries');
($queued) = @{$ontap->{queued} // []};
ok($queued && !$queued->{ns}, '... the queued volume is empty');

# -- ONTAP keeps the volume: what was undone is put back ---------------------------

setup();
my $busy = "ONTAP API error (409) on DELETE /api/storage/volumes/x at https://10.0.0.2:"
    . " volume is busy (code 13)\n";
$ontap->fail('delete_volume', $busy);
($err) = free();
is($err, "failed to delete volume 'vm_100_disk_0': $busy", 'refused delete: ONTAP\'s reason');
kept('refused delete');
is(scalar($ontap->calls_of('delete_namespace')), 0, '... its namespace never deleted');

# a base whose linked clones wait in the recovery queue: the template is whole
setup();
$ontap->vol('vm_100_disk_0')->{name} = 'base_100_disk_0';
$ontap->vol('base_100_disk_0')->{ns}{name} = '/vol/base_100_disk_0/vm_100_disk_0';
$ontap->{cgs} = {};
$ontap->fail('delete_volume', "ONTAP API error (409) on DELETE /api/storage/volumes/x at"
    . " https://10.0.0.2: Volume \"base_100_disk_0\" in Vserver \"svm1\" cannot be deleted"
    . " because it has one or more clones. (code 917536)\n");
($err) = free(undef, 'base-100-disk-0');
like($err, qr/^failed to delete volume 'base_100_disk_0': no live FlexClone depends on the/,
    'template held by queued clones: explained');
my $base = $ontap->vol('base_100_disk_0');
ok($base && $base->{ns}, '... the template keeps its namespace');
is_deeply($base->{ns}{maps}, ['pve'], '... and its mapping');

# the reply is lost after ONTAP deleted the volume
setup();
$ontap->fail('delete_volume', "cannot reach ONTAP API at https://10.0.0.2 on DELETE"
    . " /api/storage/volumes/x: read timeout\n", after => 1);
($err, $warn) = free();
ok(!defined($err), 'reply lost, volume gone: freed') or diag($err);
like($warn, qr/^\Qfailed to delete volume 'vm_100_disk_0': cannot reach ONTAP API at\E
    \Q https:\/\/10.0.0.2 on DELETE \/api\/storage\/volumes\/x: read timeout; but ONTAP no\E
    \Q longer shows volume 'vm_100_disk_0': taken as deleted\E$/x, '... saying so');
is(scalar($ontap->calls_of('map_namespace_to_subsystem')), 0, '... nothing put back');

# the volume is deleted, then its CG cannot be read: the disk is freed all the
# same, the CG left to the hourly sweep
setup();
{
    no warnings 'redefine';
    my $orig = \&FakeOntap::delete_volume;
    local *FakeOntap::delete_volume = sub {
        my $res = $orig->(@_);
        $_[0]->fail('get_consistency_group', "ONTAP API error (503) on GET"
            . " /api/application/consistency-groups at https://10.0.0.2: busy\n");
        return $res;
    };
    ($err, $warn) = free();
}
ok(!defined($err), 'deleted, its CG not readable after: freed') or diag($err);
is($warn, "volume 'vm_100_disk_0' deleted, but the consistency group of VM 100 could not be"
    . " cleaned up (pvestatd's hourly sweep removes it once empty): ONTAP API error (503) on"
    . " GET /api/application/consistency-groups at https://10.0.0.2: busy\n", '... warned');
ok(!$ontap->vol('vm_100_disk_0'), '... the volume is gone');

# ... nor after a delete whose reply was lost, the budget spent
setup();
$ontap->fail('delete_volume', "cannot reach ONTAP API at https://10.0.0.2 on DELETE"
    . " /api/storage/volumes/x: read timeout\n", after => 1);
{
    no warnings 'redefine';
    local *FakeOntap::get_consistency_group = sub {
        my ($self, $name) = @_;
        $self->_call('get_consistency_group', $name);
        die "ONTAP time budget exhausted, GET /api/application/consistency-groups not sent\n"
            if !$self->vol('vm_100_disk_0');
        my $c = $self->cg($name) // return undef;
        return $self->_cg_record($c);
    };
    ($err, $warn) = free();
}
ok(!defined($err), 'reply lost, volume gone, budget spent: freed') or diag($err);
like($warn, qr/\Q: taken as deleted\E\n\Qvolume 'vm_100_disk_0' deleted, but the consistency group\E
    \Q of VM 100 could not be cleaned up (pvestatd's hourly sweep removes it once empty): ONTAP\E
    \Q time budget exhausted, GET \E/x, '... both said');

# what cannot be put back is said
setup();
$ontap->fail('delete_volume', $busy);
$ontap->fail('map_namespace_to_subsystem', "ONTAP API error (500) on POST x: oops\n");
($err, $warn) = free();
like($err, qr/^failed to delete volume 'vm_100_disk_0': /, 'refused delete');
like($warn, qr/^\Qvolume 'vm_100_disk_0' was not deleted, but could not be given back its map to\E
    \Q subsystem 'pve' (ONTAP API error (500) on POST x: oops): until that is done on ONTAP,\E
    \Q the nodes do not see the disk ('vserver nvme subsystem map add -vserver <svm>\E
    \Q -subsystem <subsystem> -path \/vol\/vm_100_disk_0\/vm_100_disk_0')\E$/x,
    '... and the map that could not be restored, with its remedy only');
is_deeply($ontap->cg('pve_cg_vm_100')->{members}, ['vm_100_disk_1', 'vm_100_disk_0'],
    '... the CG membership was');

# a stranded volume without a namespace: only its CG membership is to put back
setup();
delete $ontap->vol('vm_100_disk_0')->{ns};
$ontap->fail('delete_volume', $busy);
$ontap->fail('add_volume_to_consistency_group', "ONTAP API error (500) on PATCH x: oops\n");
($err, $warn) = free();
like($err, qr/^failed to delete volume 'vm_100_disk_0': /, 'no namespace, refused delete');
is($warn, "volume 'vm_100_disk_0' was not deleted, but could not be given back its consistency"
    . " group membership (ONTAP API error (500) on PATCH x: oops): until that is done on ONTAP,"
    . " its VM's consistency-group snapshots leave it out (add it back to the VM's consistency"
    . " group)\n", '... the CG membership that could not be restored, and nothing about maps');

# The consistency group the volume left no longer exists: ONTAP deleted it
# with its last volume, as a lab's ONTAP 9.18.1 did when PVE freed the only
# disk of a VM whose creation failed (defect 29 of the lab run of 1.4-4).
# Said as it is, never with a remedy that names a group to add the volume
# back to.
my $cg404 = "ONTAP API error (404) on PATCH /api/application/consistency-groups/cg-1 at"
    . " https://10.0.0.2: A consistency group with UUID \"cg-1\" was not found. (code"
    . " 53411843)\n";
setup();
$ontap->cg('pve_cg_vm_100')->{members} = ['vm_100_disk_0'];
$ontap->fail('delete_volume', $busy);
{
    # ONTAP deletes the group once its last volume left it
    no warnings 'redefine';
    my $remove = \&FakeOntap::remove_volume_from_consistency_group;
    local *FakeOntap::remove_volume_from_consistency_group = sub {
        my ($self, $uuid) = @_;
        my $r = $remove->(@_);
        delete $self->{cgs}{$uuid} if !@{ $self->{cgs}{$uuid}{members} };
        return $r;
    };
    use warnings 'redefine';
    $ontap->fail('add_volume_to_consistency_group', $cg404);
    ($err, $warn) = free();
}
like($err, qr/^failed to delete volume 'vm_100_disk_0': /, 'its group gone: the refused delete');
is($warn, "volume 'vm_100_disk_0' was not deleted, and the consistency group it left no longer"
    . " exists (ONTAP deleted it with its last volume): the volume is in no consistency group\n",
    '... the group said gone, with no remedy naming it');
ok($ontap->vol('vm_100_disk_0')->{ns}{maps}[0], '... the map given back all the same');

# a 404 while ONTAP still shows the group (it may concern the volume): said as
# any refusal, with the remedy
setup();
$ontap->fail('delete_volume', $busy);
$ontap->fail('add_volume_to_consistency_group', $cg404);
($err, $warn) = free();
like($warn, qr/\Qcould not be given back its consistency group membership (ONTAP API error\E
    \Q (404) \E.*\Q(add it back to the VM's consistency group)\E$/x,
    'a 404 with the group still there: a membership not given back, as said before');
ok(scalar($ontap->calls_of('consistency_group_exists')), '... after looking the group up');

# both: each remedy
setup();
$ontap->fail('delete_volume', $busy);
$ontap->fail('map_namespace_to_subsystem', "ONTAP API error (500) on POST x: oops\n");
$ontap->fail('add_volume_to_consistency_group', "ONTAP API error (500) on PATCH x: oops\n");
($err, $warn) = free();
like($warn, qr/^\Qvolume 'vm_100_disk_0' was not deleted, but could not be given back its map to\E
    \Q subsystem 'pve' (ONTAP API error (500) on POST x: oops) and its consistency group\E
    \Q membership (ONTAP API error (500) on PATCH x: oops): until that is done on ONTAP, the\E
    \Q nodes do not see the disk ('vserver nvme subsystem map add -vserver <svm> -subsystem\E
    \Q <subsystem> -path \/vol\/vm_100_disk_0\/vm_100_disk_0'), and its VM's consistency-group\E
    \Q snapshots leave it out (add it back to the VM's consistency group)\E$/x,
    'map and CG membership not restored: both said');

# the client's own delete_volume: taking the volume offline is refused for the
# namespace inside, then the DELETE gets no answer (it may still run on
# ONTAP). That is not ONTAP refusing a volume with a namespace: the namespace
# is kept, and what was undone is put back
setup();
{
    my $real = PVE::Storage::OntapNvmeTcp::Api->new(
        mgmt_ip => '10.0.0.2', username => 'u', password => 'p', vserver => 'svm1',
    );
    my @replies = (
        HTTP::Response->new(409, undef, ['Content-Type' => 'application/json'], encode_json({
            error => { message => 'Volume contains NVMe namespaces that are online', code => '1' },
        })),
        HTTP::Response->new(500, 'read timeout', ['Client-Warning' => 'Internal response'],
            'read timeout'),
        HTTP::Response->new(200, undef, [], '{}'),
    );
    no warnings 'redefine';
    local *LWP::UserAgent::request = sub {
        my ($ua, $req) = @_;
        my $r = shift(@replies) // die "unexpected request " . $req->method . "\n";
        $r->request($req);
        return $r;
    };
    local *FakeOntap::delete_volume = sub {
        my ($self, $uuid, $force) = @_;
        $self->_call('delete_volume', $uuid, $force ? 1 : 0);
        return $real->delete_volume($uuid, $force);
    };
    ($err, $warn) = free();
    like($err, qr/^\Qfailed to delete volume 'vm_100_disk_0': cannot reach ONTAP API at\E\ \S+
        \Q on DELETE \E\S+\Q: read timeout (the request may still have reached ONTAP\E/x,
        'offline refused, delete unanswered: the delete\'s error');
    like($warn, qr/^taking volume \S+ offline before deleting it failed: ONTAP API error \(409\)/,
        '... the offline refusal warned');
    is(scalar($ontap->calls_of('delete_namespace')), 0, '... the namespace not deleted');
    is(scalar(@replies), 0, '... one DELETE, then back online');
}
kept('delete unanswered');

# only ONTAP's own refusal is taken for one of the namespace inside, never the
# names the error carries: a management host or an SVM named like a LUN
setup();
$ontap->fail('delete_volume', "ONTAP API error (409) on DELETE /api/storage/volumes/x at"
    . " https://ontap-lun.example.com: volume is busy (code 13)\n");
($err) = free();
like($err, qr/^failed to delete volume 'vm_100_disk_0': ONTAP API error \(409\) .*busy/,
    'busy refusal from a host named like a LUN: ONTAP\'s reason');
is(scalar($ontap->calls_of('delete_namespace')), 0, '... the namespace not deleted');
kept('host named like a LUN');

# the client's own delete_volume, for an SVM 'svm-lun' at 'svm-lun.example.com'
sub free_real {
    # an optional PVE volume name first, then ONTAP's replies
    my $volname = ref($_[0]) ? undef : shift;
    my (@replies) = @_;

    my $real = PVE::Storage::OntapNvmeTcp::Api->new(
        mgmt_ip => 'svm-lun.example.com', username => 'u', password => 'p',
        vserver => 'svm-lun',
    );
    no warnings 'redefine';
    local *LWP::UserAgent::request = sub {
        my ($ua, $req) = @_;
        my $r = shift(@replies) // die "unexpected request " . $req->method . "\n";
        $r->request($req);
        return $r;
    };
    local *FakeOntap::delete_volume = sub {
        my ($self, $uuid, $force) = @_;
        $self->_call('delete_volume', $uuid, $force ? 1 : 0);
        return $real->delete_volume($uuid, $force);
    };
    local *FakeOntap::delete_refused_for = sub { shift; return $real->delete_refused_for(@_) };
    my @res = free(undef, $volname);
    is(scalar(@replies), 0, '... every reply used');

    return @res;
}

sub json_reply {
    my ($code, $body) = @_;
    return HTTP::Response->new($code, undef, ['Content-Type' => 'application/json'],
        encode_json($body // {}));
}

sub ontap_refusal {
    my ($code, $msg, $ontap_code) = @_;
    return json_reply($code, { error => { message => $msg, code => $ontap_code } });
}

# refused for being busy, and left offline: the SVM's name in the note is not
# ONTAP's reason
setup();
($err, $warn) = free_real(json_reply(200), ontap_refusal(409, 'volume is busy', '13'),
    ontap_refusal(500, 'cannot online', '1'));
like($err, qr/^\Qfailed to delete volume 'vm_100_disk_0': ONTAP API error (409) on DELETE \E\S+
    \Q at https:\/\/svm-lun.example.com: volume is busy (code 13)\E\n\z/x,
    'SVM named like a LUN, busy, left offline: ONTAP\'s reason');
is(scalar($ontap->calls_of('delete_namespace')), 0, '... the namespace not deleted');
like(($ontap->{calls}[-1] // ''), qr/^add_volume_to_consistency_group /, '... the rest put back');
ok(scalar($ontap->calls_of('set_volume_online')), '... after bringing the volume online');

# refused for the namespace inside, and left offline: not deleted while the
# volume is offline, which the clean-up brings back online first
setup();
($err, $warn) = free_real(json_reply(200),
    ontap_refusal(409, 'Volume contains NVMe namespaces.', '917927'),
    ontap_refusal(500, 'cannot online', '1'));
like($err, qr/^\Qfailed to delete volume 'vm_100_disk_0': ONTAP API error (409) on DELETE \E\S+
    \Q at https:\/\/svm-lun.example.com: Volume contains NVMe namespaces. (code 917927)\E\n\z/x,
    'namespace refusal, left offline: not taken for one');
is(scalar($ontap->calls_of('delete_namespace')), 0, '... the namespace not deleted');
ok(scalar($ontap->calls_of('set_volume_online')), '... the volume brought back online');

# refused for the namespace inside, back online: the namespace goes first
setup();
($err, $warn) = free_real(json_reply(200),
    ontap_refusal(409, 'Volume contains NVMe namespaces.', '917927'), json_reply(200),
    json_reply(200), json_reply(200));
ok(!defined($err), 'namespace refusal through the client: freed all the same') or diag($err);
like($warn, qr/^\QONTAP refused to delete volume 'vm_100_disk_0' with its namespace inside\E/,
    '... with the warning');
is(scalar($ontap->calls_of('delete_namespace')), 1, '... the namespace deleted');

# refused for being busy, back online, ONTAP's message quoting the SVM named
# like a LUN: not taken for a refusal for the namespace inside
setup();
($err, $warn) = free_real(json_reply(200),
    ontap_refusal(409, 'Volume "vm_100_disk_0" in Vserver "svm-lun" is busy.', '13'),
    json_reply(200));
like($err, qr/^\Qfailed to delete volume 'vm_100_disk_0': ONTAP API error (409) on DELETE \E\S+
    \Q at https:\/\/svm-lun.example.com: Volume "vm_100_disk_0" in Vserver "svm-lun" is busy.\E
    \Q (code 13)\E\n\z/x, 'busy, ONTAP quoting an SVM named like a LUN: ONTAP\'s reason');
is(scalar($ontap->calls_of('delete_namespace')), 0, '... the namespace not deleted');
kept('busy, ONTAP quoting an SVM named like a LUN');

# a template whose clones wait in the recovery queue, ONTAP quoting the SVM
# named like a LUN: not taken for a refusal for the namespace inside, so the
# template keeps its namespace
setup();
$ontap->vol('vm_100_disk_0')->{name} = 'base_100_disk_0';
$ontap->vol('base_100_disk_0')->{ns}{name} = '/vol/base_100_disk_0/vm_100_disk_0';
$ontap->{cgs} = {};
($err) = free_real('base-100-disk-0', json_reply(200),
    ontap_refusal(409, 'Volume "base_100_disk_0" in Vserver "svm-lun" cannot be deleted'
        . ' because it has one or more clones.', '917536'),
    json_reply(200));
like($err, qr/^failed to delete volume 'base_100_disk_0': no live FlexClone depends on the/,
    'template held by queued clones, ONTAP quoting an SVM named like a LUN: explained');
is(scalar($ontap->calls_of('delete_namespace')), 0, '... the namespace not deleted');
$base = $ontap->vol('base_100_disk_0');
ok($base && $base->{ns}, '... the template keeps its namespace');

# the delete left the volume offline: it is brought back online first, and
# the error no longer says it is offline
my $left_offline = sub {
    my ($self, $uuid, $force) = @_;
    $self->_call('delete_volume', $uuid, $force ? 1 : 0);
    $self->{vols}{$uuid}{state} = 'offline';
    die "ONTAP time budget exhausted, DELETE /api/storage/volumes/$uuid not sent (volume left"
        . " offline: bring it back online on ONTAP with 'volume online -vserver svm1 -volume"
        . " <name>', or retry the delete)\n";
};
setup();
{
    no warnings 'redefine';
    local *FakeOntap::delete_volume = $left_offline;
    ($err, $warn) = free();
}
like($err, qr/^\Qfailed to delete volume 'vm_100_disk_0': ONTAP time budget exhausted,\E
    \Q DELETE \E\S+\Q not sent\E\n\z/x, 'left offline by the delete: the error without the note');
is($warn, '', '... nothing else to say');
is($ontap->vol('vm_100_disk_0')->{state}, 'online', '... the volume online again');
my @undo = grep {
    /^(?:set_volume_online|map_namespace_to_subsystem|add_volume_to_consistency_group)/
} @{$ontap->{calls}};
like($undo[0] // '', qr/^set_volume_online /, '... before anything else is put back');
kept('left offline');

# ... and cannot be brought back online: said, and kept out of its CG
setup();
$ontap->fail('set_volume_online', "ONTAP API error (500) on PATCH /api/storage/volumes/x: oops\n");
{
    no warnings 'redefine';
    local *FakeOntap::delete_volume = $left_offline;
    ($err, $warn) = free();
}
like($err, qr/\Q(volume left offline: bring it back online on ONTAP with 'volume online\E
    \Q -vserver svm1 -volume <name>', or retry the delete)\E\n\z/x,
    'still offline: the error says so');
like($warn, qr/^\Qvolume 'vm_100_disk_0' was not deleted, but is left offline (bringing it back\E
    \Q online failed: ONTAP API error (500) on PATCH \/api\/storage\/volumes\/x: oops): its disk\E
    \Q is unreachable until that is done on ONTAP ('volume online -vserver <svm> -volume\E
    \Q vm_100_disk_0')\E$/mx, '... warned with the remedy');
like($warn, qr/\Qcould not be given back its consistency group membership (not while it is\E
    \Q offline)\E/x, '... not put back into its CG while offline');
is($ontap->vol('vm_100_disk_0')->{state}, 'offline', '... offline');
is_deeply($ontap->vol('vm_100_disk_0')->{ns}{maps}, ['pve'], '... its map put back');
is_deeply($ontap->cg('pve_cg_vm_100')->{members}, ['vm_100_disk_1'], '... not its CG membership');

# an unmap that fails: the maps already removed come back
setup();
$ontap->vol('vm_100_disk_0')->{ns}{maps} = ['pve', 'other'];
{
    no warnings 'redefine';
    my $orig = \&FakeOntap::unmap_namespace_from_subsystem;
    local *FakeOntap::unmap_namespace_from_subsystem = sub {
        die "ONTAP API error (500) on DELETE /api/protocols/nvme/subsystem-maps: oops\n"
            if $_[1] eq 'subsys-other';
        return $orig->(@_);
    };
    local *FakeOntap::map_namespace_to_subsystem = sub {
        my ($self, $sub, $ns_uuid) = @_;
        (my $n = $sub) =~ s/^subsys-//;
        unshift @{$self->_ns_by_uuid($ns_uuid)->{maps}}, $n;
        return {};
    };
    ($err) = free();
}
like($err, qr/^ONTAP API error \(500\) on DELETE \/api\/protocols\/nvme\/subsystem-maps/,
    'failed unmap: ONTAP\'s reason');
is_deeply([sort @{$ontap->vol('vm_100_disk_0')->{ns}{maps}}], ['other', 'pve'],
    '... the map removed before it is back');
is(scalar($ontap->calls_of('delete_volume')), 0, '... nothing deleted');

# -- list_images: namespaces of queued volumes --------------------------------------

setup();
$ontap->add_volume('vm_100_state_s1_1234', hidden => 1, state => 'offline');
$ontap->create_namespace('vm_100_state_s1_1234', 'vm_100_state_s1', 4096);
$ontap->vol('vm_100_state_s1_1234')->{ns}{status} = { container_state => 'volume_offline' };
$ontap->add_volume('vm_100_state_s2', state => 'offline');
$ontap->create_namespace('vm_100_state_s2', 'vm_100_state_s2', 4096);
$ontap->vol('vm_100_state_s2')->{ns}{status} = { container_state => 'volume_offline' };
my $list = $P->list_images('st1', $scfg, undef, undef, {});
is_deeply([sort map { $_->{name} } @$list],
    ['vm-100-disk-0', 'vm-100-disk-1', 'vm-100-state-s2'],
    'list_images: a queued volume\'s namespace left out, an offline disk kept');

setup();
$list = $P->list_images('st1', $scfg, undef, undef, {});
is(scalar(@$list), 2, 'all online: listed');
is(scalar($ontap->calls_of('list_volumes_create_time')), 0, '... without a volume listing');

done_testing();
