#!/usr/bin/perl

# rename_volume (qm disk move --target-vmid) of a linked clone returns PVE's
# compound volid base-B-disk-J/vm-V-disk-I, the one list_images reports, so
# the VM config and the storage agree. The base is read from ONTAP, which
# also repairs a volid that lost it; the parsed base stands in when ONTAP
# cannot tell. The copy-less handoff refuses a linked clone whose volid lost
# its base. Once ONTAP renamed the volume, a reassign (rename_volume to
# another VM) and a template conversion (create_base) return the new name
# whatever fails after: each step is warned about, none after the alarm of
# the lock. A reassign's detach from the source VM's CG and its rename are
# the handoff's: when either fails, ONTAP is asked what was done, and a disk
# renamed by neither goes back to its CG, unless ONTAP may still rename it.
# A template conversion and a delete that fail there say how to finish. Runs
# against an in-memory ONTAP (t/lib/FakeOntap.pm). Needs PVE::Storage;
# nothing touches ONTAP, the NVMe fabric or /etc/pve.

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

use FakeOntap;
use NoPmxcfs;

my $class = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $storeid = 'ontaptest';
my $scfg = {
    type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve',
    storage_prefix => 'p1_',
};

my $ontap;
no warnings qw(redefine once);
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock = sub { return $_[2]->() };
local *FakeOntap::get_svm_uuid = sub { return 'svm-uuid-1' };
use warnings qw(redefine once);

my @warnings;
$SIG{__WARN__} = sub { push @warnings, $_[0] };

sub setup {
    $ontap = FakeOntap->new();
    $ontap->add_volume('p1_base_100_disk_0');
    $ontap->create_namespace('p1_base_100_disk_0', 'p1_vm_100_disk_0', 4096);
    $ontap->put_snapshot('p1_base_100_disk_0', 'pve_base');
    $ontap->clone_volume('p1_vm_200_disk_0', 'p1_base_100_disk_0', 'pve_base');
    $ontap->add_cg('p1_pve_cg_vm_200', 'p1_vm_200_disk_0');
    $ontap->add_volume('p1_vm_200_disk_1');
    $ontap->create_namespace('p1_vm_200_disk_1', 'p1_vm_200_disk_1', 4096);
    push @{ $ontap->cg('p1_pve_cg_vm_200')->{members} }, 'p1_vm_200_disk_1';
}

sub listed {
    my ($vmid) = @_;
    return [sort map { $_->{volid} } @{ $class->list_images($storeid, $scfg, $vmid, undef, {}) }];
}

setup();
is_deeply(listed(200), ['ontaptest:base-100-disk-0/vm-200-disk-0', 'ontaptest:vm-200-disk-1'],
    'linked clone listed with its base');

my $volid = $class->rename_volume($scfg, $storeid, 'base-100-disk-0/vm-200-disk-0', 300);
is($volid, 'ontaptest:base-100-disk-0/vm-300-disk-0', 'renamed linked clone keeps its base');
is_deeply(listed(300), [$volid], '... the volid list_images reports');

# a volid that lost the base prefix in an earlier rename gets it back
setup();
$volid = $class->rename_volume($scfg, $storeid, 'vm-200-disk-0', 300);
is($volid, 'ontaptest:base-100-disk-0/vm-300-disk-0', 'base restored from ONTAP');

# a regular disk stays a plain volid
setup();
$volid = $class->rename_volume($scfg, $storeid, 'vm-200-disk-1', 300);
is($volid, 'ontaptest:vm-300-disk-0', 'regular disk: plain volid');
is_deeply(listed(300), [$volid], '... as listed');

# same name: nothing renamed, the volid still carries the base
setup();
$volid = $class->rename_volume(
    $scfg, $storeid, 'base-100-disk-0/vm-200-disk-0', 200, 'vm-200-disk-0',
);
is($volid, 'ontaptest:base-100-disk-0/vm-200-disk-0', 'unchanged name keeps its base');
is(scalar($ontap->calls_of('set_volume_name')), 0, '... nothing renamed');

# ONTAP cannot tell: the parsed base stands in
setup();
$ontap->fail('list_volume_clone_parents', "ONTAP API error (403) on GET /api/storage/volumes\n");
$volid = $class->rename_volume($scfg, $storeid, 'base-100-disk-0/vm-200-disk-0', 300);
is($volid, 'ontaptest:base-100-disk-0/vm-300-disk-0', 'lookup failed: parsed base kept');
ok($ontap->vol('p1_vm_300_disk_0'), '... and the volume renamed');

setup();
{
    no warnings 'redefine';
    local *FakeOntap::list_volume_clone_parents = sub { return [] }; # not visible yet
    $volid = $class->rename_volume($scfg, $storeid, 'base-100-disk-0/vm-200-disk-0', 300);
}
is($volid, 'ontaptest:base-100-disk-0/vm-300-disk-0', 'renamed volume not shown yet: parsed base');

# copy-less handoff of a linked clone whose volid lost its base
setup();
my $dst_scfg = { %$scfg, storage_prefix => 'p2_' };
eval {
    $class->ontap_handoff_volume($storeid, $scfg, 'ontap2', $dst_scfg, 'vm-200-disk-0', 0);
};
is($@, "'vm-200-disk-0' is a linked clone of base image 'base-100-disk-0' on ONTAP - base"
    . " images and linked clones must stay with their prefix family\n",
    'handoff of a linked clone refused');
ok($ontap->vol('p1_vm_200_disk_0'), '... nothing renamed');

my $res = $class->ontap_handoff_volume($storeid, $scfg, 'ontap2', $dst_scfg, 'vm-200-disk-1', 0);
is($res->{ontap_volume}, 'p2_vm_200_disk_1', 'handoff of a regular disk');

# -- once renamed, the new name is returned ---------------------------------------

# Run $code with every CG lookup after the rename failing with $err ($once:
# only the first one); returns its result and the warnings
sub after_rename {
    my ($err, $once, $code) = @_;

    my $renamed = 0;
    my $rename = \&FakeOntap::set_volume_name;
    my $get_cg = \&FakeOntap::get_consistency_group;
    no warnings 'redefine';
    local *FakeOntap::set_volume_name = sub { $renamed = 1; return $rename->(@_) };
    local *FakeOntap::get_consistency_group = sub {
        die $err if $renamed && !($once && $renamed++ > 1);
        return $get_cg->(@_);
    };
    use warnings 'redefine';
    @warnings = ();
    my $res = eval { $code->() };
    return ($@, $res, join('', @warnings));
}

my $busy = "ONTAP API error (503) on GET /api/application/consistency-groups: busy\n";
my $out_of_time = "ONTAP time budget exhausted, GET /api/application/consistency-groups not"
    . " sent\n";

setup();
my ($err, $warn);
($err, $volid, $warn) = after_rename($busy, 1,
    sub { $class->rename_volume($scfg, $storeid, 'vm-200-disk-1', 300) });
is($err, '', 'reassign, the target CG lookup fails after the rename: no error');
is($volid, 'ontaptest:vm-300-disk-0', '... the new volid returned');
is($warn, "volume 'p1_vm_200_disk_1' was reassigned as 'p1_vm_300_disk_0', but may be outside"
    . " consistency group 'p1_pve_cg_vm_300' of VM 300: its snapshots are then per-volume, not"
    . " atomic with the VM's other disks, until it is added to that group on ONTAP: ONTAP API"
    . " error (503) on GET /api/application/consistency-groups: busy\n", '... warned');
ok($ontap->vol('p1_vm_300_disk_0'), '... renamed');
is(scalar($ontap->calls_of('get_volume_snapshot_policy')), 1,
    '... its schedule checked all the same');

setup();
($err, $volid, $warn) = after_rename($out_of_time, 0,
    sub { $class->rename_volume($scfg, $storeid, 'vm-200-disk-1', 300) });
is($err, '', 'reassign, no time left after the rename: no error');
is($volid, 'ontaptest:vm-300-disk-0', '... the new volid returned');
my @w = split(/\n/, $warn);
is(scalar(@w), 3, '... each step warned about');
like($w[1], qr/^\Qvolume 'p1_vm_200_disk_1' was reassigned as 'p1_vm_300_disk_0', but its\E
    \Q snapshot schedule may not be the one its consistency group membership calls for:\E
    \Q running 'pvesm set ontaptest --snapshot_policy none' again reconciles it: ONTAP time\E
    \Q budget exhausted\E/x, '... the schedule');
like($w[2], qr/^\Qvolume 'p1_vm_200_disk_1' was reassigned as 'p1_vm_300_disk_0', but the\E
    \Q consistency group of VM 200 could not be cleaned up (pvestatd's hourly sweep removes\E
    \Q it once empty): ONTAP time budget exhausted\E/x, '... the source CG');

setup();
my $alarm = "cannot reach ONTAP API at https://10.0.0.2 on GET"
    . " /api/application/consistency-groups: 'pve-cg-x'-locked command timed out - aborting\n";
($err, $volid, $warn) = after_rename($alarm, 0,
    sub { $class->rename_volume($scfg, $storeid, 'vm-200-disk-1', 300) });
is($volid, 'ontaptest:vm-300-disk-0', 'reassign, the lock\'s alarm after the rename: new volid');
is(scalar(split(/\n/, $warn)), 1, '... one warning');
is(scalar($ontap->calls_of('get_volume_snapshot_policy')), 0, '... no step after it');

# -- the detach from the source VM's CG and the rename ------------------------------

sub members { return $ontap->cg('p1_pve_cg_vm_200')->{members} }

sub reassign {
    @warnings = ();
    my $res = eval { $class->rename_volume($scfg, $storeid, 'vm-200-disk-1', 300) };
    return ($@, $res);
}

# the rename itself still fails the call, the disk put back in its CG
setup();
my $rename_err = "ONTAP API error (500) on PATCH /api/storage/volumes/x: oops\n";
$ontap->fail('set_volume_name', $rename_err);
($err) = reassign();
is($err, $rename_err . "'p1_vm_200_disk_1' was not renamed, and is back in its consistency"
    . " group\n", 'reassign, the rename refused: fails, the disk back in its CG');
ok($ontap->vol('p1_vm_200_disk_1') && !$ontap->vol('p1_vm_300_disk_0'), '... not renamed');
is_deeply([sort @{ members() }], ['p1_vm_200_disk_0', 'p1_vm_200_disk_1'],
    '... in the CG of VM 200');
($err, $volid) = reassign();
is($volid, 'ontaptest:vm-300-disk-0', '... a re-run reassigns it') or diag($err);
is_deeply($ontap->cg('p1_pve_cg_vm_300') ? $ontap->cg('p1_pve_cg_vm_300')->{members} : undef,
    ['p1_vm_300_disk_0'], '... into the CG of VM 300');

# ... and putting it back fails too: a schedule of its own meanwhile
setup();
{
    local $scfg->{snapshot_policy} = 'hourly';
    $ontap->fail('set_volume_name', $rename_err);
    $ontap->fail('add_volume_to_consistency_group',
        "ONTAP API error (500) on PATCH /api/application/consistency-groups/c-1: busy\n");
    ($err) = reassign();
    is($err, $rename_err . "'p1_vm_200_disk_1' was not renamed, but is out of the consistency"
        . " group of VM 200 (adding it back failed: ONTAP API error (500) on PATCH"
        . " /api/application/consistency-groups/c-1: busy): the VM's consistency-group"
        . " snapshots leave it out, and it has snapshot policy 'hourly' of its own meanwhile,"
        . " until the same reassign to VM 300 run again ('qm disk move ... --target-vmid 300')"
        . " finishes it\n", '... adding it back fails too: said, with what it has');
    is($ontap->vol('p1_vm_200_disk_1')->{policy}, 'hourly', '... its own schedule given');
}

# a detach job ONTAP has not finished: the disk may still leave its CG
setup();
{
    no warnings 'redefine';
    local *FakeOntap::remove_volume_from_consistency_group = sub {
        die "ONTAP job j-1 (PATCH /api/application/consistency-groups/c-1) timed out: still"
            . " 'running' after waiting 21s; ONTAP may still complete it\n";
    };
    use warnings 'redefine';
    ($err) = reassign();
}
like($err, qr/\n\Q'p1_vm_200_disk_1' was not renamed and is still in its consistency group,\E
    \Q but ONTAP may still take it out: if it then shows it out of the consistency group of\E
    \Q VM 200, the same reassign to VM 300 run again\E/x,
    'reassign, a detach job still running: said that it may still leave its CG');
ok($ontap->vol('p1_vm_200_disk_1'), '... not renamed');

# the rename's answer lost after ONTAP did it: the disk is VM 300's
setup();
$ontap->fail('set_volume_name', "cannot reach ONTAP API at https://10.0.0.2 on PATCH"
    . " /api/storage/volumes/x: read timeout (the request may still have reached ONTAP)\n",
    after => 1);
($err, $volid) = reassign();
is($err, '', 'reassign, the rename answered too late: no error');
is($volid, 'ontaptest:vm-300-disk-0', '... the new volid returned');
is_deeply($ontap->cg('p1_pve_cg_vm_300') ? $ontap->cg('p1_pve_cg_vm_300')->{members} : undef,
    ['p1_vm_300_disk_0'], '... into the CG of VM 300');
is(scalar($ontap->calls_of('add_volume_to_consistency_group')), 0,
    '... not put back into the CG of VM 200');

# a rename ONTAP may still carry out once the disk left its CG: not put back,
# and what to do once it lands said, as a re-run would no longer find it
setup();
$ontap->fail('set_volume_name', "ONTAP job j-2 (PATCH /api/storage/volumes/x) could not be"
    . " followed (its poll got no answer: read timeout): ONTAP accepted the request and may"
    . " still complete it; check whether it took effect before retrying\n");
($err) = reassign();
like($err, qr/\n\Q'p1_vm_200_disk_1' is out of the consistency group of VM 200 and not renamed\E
    \Q yet, but ONTAP may still rename it, so it was not put back in its consistency group:\E
    \Q the VM's consistency-group snapshots leave it out; if it then shows\E
    \Q 'p1_vm_300_disk_0', it is a disk of VM 300 while the config of VM 200 still names\E
    \Q 'ontaptest:vm-200-disk-1': 'qm rescan --vmid 300' adds it to VM 300 as an unused disk,\E
    \Q and that entry is to be removed from the config of VM 200; otherwise, the same reassign\E
    \Q to VM 300 run again ('qm disk move ... --target-vmid 300') finishes it\E\n\z/x,
    'reassign, a rename that may still land: said, with what to do either way');
is(scalar($ontap->calls_of('add_volume_to_consistency_group')), 0,
    '... not put back into the CG of VM 200');
is_deeply(members(), ['p1_vm_200_disk_0'], '... out of it');

# too little of the lock's time left for both writes: nothing started
setup();
{
    local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END = time() + 19;
    ($err) = reassign();
}
is($err, "ONTAP time budget exhausted: not enough time left to take 'p1_vm_200_disk_1' out of"
    . " the consistency group of VM 200 and rename it (the wait for the VMs' locks and the"
    . " lookups before took most of it); nothing was changed: retry when the VMs' other"
    . " operations are done, or when ONTAP answers faster\n",
    'reassign, too little time left for both: refused');
is_deeply([sort @{ members() }], ['p1_vm_200_disk_0', 'p1_vm_200_disk_1'],
    '... the disk still in its CG');
is(scalar($ontap->calls_of('remove_volume_from_consistency_group')
    + $ontap->calls_of('set_volume_name')), 0, '... nothing sent');

# the template conversion: the disk is the template's, and a re-run finishes it
setup();
$ontap->fail('set_volume_name', $rename_err);
eval { $class->create_base($storeid, $scfg, 'vm-200-disk-1') };
is($@, $rename_err . "VM 200 is a template in its configuration already: once the cause is"
    . " fixed, 'qm template 200 --disk <disk>' for this disk finishes the conversion of"
    . " 'p1_vm_200_disk_1' (until then it may be out of the VM's consistency group, as a"
    . " template's disk is)\n", 'template, the rename refused: fails, saying how to finish');

# a disk delete whose detach has an unknown outcome
setup();
$ontap->fail('remove_volume_from_consistency_group', "ONTAP time budget exhausted, PATCH"
    . " /api/application/consistency-groups/c-1 not sent\n");
eval { $class->free_image($storeid, $scfg, 'vm-200-disk-1') };
like($@, qr/^\QONTAP time budget exhausted, PATCH \/api\/application\/consistency-groups\/c-1 not\E
    \Q sent; 'p1_vm_200_disk_1' was not deleted, but ONTAP may still take it out of the\E
    \Q consistency group of VM 200: deleting the disk again finishes it\E\n/x,
    'delete, the detach of unknown outcome: fails, saying what ONTAP may still do');
ok($ontap->vol('p1_vm_200_disk_1'), '... not deleted');

setup();
($err, my $base, $warn) = after_rename($busy, 1,
    sub { $class->create_base($storeid, $scfg, 'vm-200-disk-1') });
is($err, '', 'template, the CG clean-up fails after the rename: no error');
is($base, 'base-200-disk-1', '... the template returned');
is($warn, "volume 'p1_vm_200_disk_1' is template 'p1_base_200_disk_1' now, but the"
    . " consistency group of VM 200 could not be cleaned up (pvestatd's hourly sweep removes"
    . " it once empty): ONTAP API error (503) on GET /api/application/consistency-groups:"
    . " busy\n", '... warned');
ok(scalar($ontap->snap_names('p1_base_200_disk_1')), '... its base snapshot taken');

done_testing();
