#!/usr/bin/perl

# A snapshot or template delete ONTAP refuses because a FlexClone holds it
# fails with what holds it and how to release it (live clones are named; a
# clone deleted into the volume recovery queue is explained), followed by
# ONTAP's own text. Runs against an in-memory ONTAP (t/lib/FakeOntap.pm), and
# the client's clone listing against canned replies. Needs PVE::Storage;
# nothing touches ONTAP or /etc/pve.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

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

my $class = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $storeid = 'ontaptest';
my $scfg = { type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1' };

my $ontap;
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock = sub { return $_[2]->() };
use warnings 'redefine';

my $locked = "ONTAP API error (409) on DELETE /api/storage/volumes/x/snapshots/y at"
    . " https://10.0.0.2: Snapshot copy \"pve_snap_A\" of volume \"vm_100_disk_0\" on"
    . " Vserver \"svm1\" has not expired or is locked. (code 1638555)\n";

sub setup {
    $ontap = FakeOntap->new();
    $ontap->add_volume('vm_100_disk_0');
    $ontap->put_snapshot('vm_100_disk_0', 'pve_snap_A');
}

sub delete_snap {
    return eval { $class->volume_snapshot_delete($scfg, $storeid, 'vm-100-disk-0', 'A'); 1 }
        ? undef
        : $@;
}

# a clone an ONTAP admin made from the snapshot, and one PVE-named
setup();
$ontap->add_volume('restore_tmp', clone_of => 'vm_100_disk_0', clone_of_snap => 'pve_snap_A');
$ontap->add_volume('vm_105_disk_0', clone_of => 'vm_100_disk_0', clone_of_snap => 'pve_snap_A');
$ontap->add_volume('other', clone_of => 'vm_100_disk_0', clone_of_snap => 'pve_snap_Z');
$ontap->fail('delete_snapshot', $locked);
my $err = delete_snap();
is(
    $err,
    "failed to delete snapshot 'A': FlexClone volume(s) restore_tmp, vm_105_disk_0 (VM 105)"
        . " depend on snapshot 'pve_snap_A' and keep it locked: delete them, or split them off"
        . " ('volume clone split start -vserver svm1 -flexclone <clone>'), then retry. ONTAP"
        . " said: volume: $locked",
    'live clones named, with the remedy and ONTAP\'s text',
);

# no live clone: the recovery queue
setup();
$ontap->fail('delete_snapshot', $locked);
$err = delete_snap();
is(
    $err,
    "failed to delete snapshot 'A': no live FlexClone depends on snapshot 'pve_snap_A', but a"
        . " deleted one may: a clone deleted without force waits in the volume recovery queue,"
        . " still locking its parent, for the SVM's retention period. Wait for it to expire, or"
        . " have the ONTAP admin purge it ('volume recovery-queue show|purge -vserver svm1',"
        . " advanced privilege), then retry; with force_delete 1 the disks PVE deletes skip the"
        . " queue (ONTAP 9.12 or later). Other holders of a snapshot show in 'volume snapshot"
        . " show -vserver svm1"
        . " -snapshot pve_snap_A -fields owners'. ONTAP said: volume: $locked",
    'recovery queue explained',
);
is(($err =~ tr/\n//), 1, 'one line');

# the clones cannot be listed
setup();
$ontap->fail('delete_snapshot', $locked);
$ontap->fail('list_volume_clones', "ONTAP API error (403) on GET /api/storage/volumes: denied\n");
my $want = "failed to delete snapshot 'A': a FlexClone may depend on snapshot 'pve_snap_A'"
    . " (its clones could not be listed): a clone deleted";
like(delete_snap(), qr/^\Q$want\E/, 'unlisted clones: hedged');

# a refusal that is no hold, and a credential problem, stay as they were
setup();
$ontap->fail('delete_snapshot',
    "ONTAP API error (500) on DELETE /api/x at https://10.0.0.2: internal\n");
is(delete_snap(), "failed to delete snapshot 'A': volume: ONTAP API error (500) on DELETE /api/x"
    . " at https://10.0.0.2: internal\n", 'other errors unchanged');
setup();
$ontap->fail('delete_snapshot', "ONTAP API error (401) on DELETE /api/x at https://10.0.0.2:"
    . " User account is locked; ONTAP authentication failed for 'pve'\n");
like(delete_snap(), qr/^failed to delete snapshot 'A': volume: ONTAP API error \(401\)/,
    'a locked account is no clone hold');
is(scalar($ontap->calls_of('list_volume_clones')), 0, '... and nothing looked up');

# a CG snapshot: the clones of every member are looked for
$ontap = FakeOntap->new();
$ontap->add_volume("vm_100_disk_$_") for 0, 1;
$ontap->add_cg('pve_cg_vm_100', 'vm_100_disk_0', 'vm_100_disk_1');
$ontap->put_cg_snapshot('pve_cg_vm_100', 'pve_snap_A');
$ontap->add_volume('restore_d1', clone_of => 'vm_100_disk_1', clone_of_snap => 'pve_snap_A');
$ontap->fail('delete_cg_snapshot', $locked);
$err = delete_snap();
$want = "failed to delete snapshot 'A': FlexClone volume(s) restore_d1 depend on snapshot"
    . " 'pve_snap_A'";
like($err, qr/^\Q$want\E/, "CG snapshot: another member's clone named");
is_deeply(
    [$ontap->calls_of('list_volume_clones')],
    ['list_volume_clones vm_100_disk_0', 'list_volume_clones vm_100_disk_1'],
    '... each member once',
);

# a template whose linked clones wait in the recovery queue
$ontap = FakeOntap->new();
$ontap->add_volume('base_100_disk_0');
$ontap->fail('delete_volume', "ONTAP API error (409) on DELETE /api/storage/volumes/x at"
    . " https://10.0.0.2: Volume \"base_100_disk_0\" in Vserver \"svm1\" cannot be deleted"
    . " because it has one or more clones. (code 917536)\n");
$err = eval { $class->free_image($storeid, $scfg, 'base-100-disk-0', 1); 1 } ? undef : $@;
$want = "failed to delete volume 'base_100_disk_0': no live FlexClone depends on the volume,"
    . " but a deleted one may: a clone deleted without force waits in the volume recovery"
    . " queue,";
like($err, qr/^\Q$want\E/, 'template delete: recovery queue explained');
like($err, qr/\Q with force_delete 1 the disks PVE deletes skip the queue (ONTAP 9.12 or\E
    \Q later). ONTAP said: ONTAP API\E/x, '... ONTAP\'s text last');
unlike($err, qr/Other holders of a snapshot/, '... without the snapshot part');

# a volume ONTAP refuses to delete for another reason
$ontap = FakeOntap->new();
$ontap->add_volume('vm_100_disk_0');
my $busy = "ONTAP API error (409) on DELETE /api/storage/volumes/x at https://10.0.0.2:"
    . " volume is busy (code 13)\n";
$ontap->fail('delete_volume', $busy);
$err = eval { $class->free_image($storeid, $scfg, 'vm-100-disk-0'); 1 } ? undef : $@;
is($err, "failed to delete volume 'vm_100_disk_0': $busy", 'busy volume: ONTAP text only');

# the client's query
my @requests;
{
    no warnings 'redefine';
    *LWP::UserAgent::request = sub {
        my ($ua, $req) = @_;
        push @requests, $req;
        my $rec = { name => 'c1', clone => { parent_snapshot => { name => 's' } } };
        my $r = HTTP::Response->new(200, undef, ['Content-Type' => 'application/json'],
            encode_json({ records => [$rec] }));
        $r->request($req);
        return $r;
    };
}
my $api = PVE::Storage::OntapNvmeTcp::Api->new(
    mgmt_ip => '10.0.0.2', username => 'pve', password => 'pw', vserver => 'svm1',
);
my $kids = $api->list_volume_clones('vm_100_disk_0');
is($kids->[0]{name}, 'c1', 'clone listing returns the records');
is($requests[0]->uri->path_query,
    '/api/storage/volumes?svm.name=svm1&clone.parent_volume.name=vm_100_disk_0'
        . '&fields=name,clone.parent_snapshot.name',
    '... of the volumes cloned from the parent');

done_testing();
