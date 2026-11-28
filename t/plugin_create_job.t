#!/usr/bin/perl

# The create of a new disk's volume (an allocation, or a linked clone) that
# fails with an outcome left open: ONTAP had not finished its job when the
# wait for it was over, cut short by the operation's time budget, or its
# reply was lost. ONTAP made the volume after the operation failed, which
# nothing in PVE named, with no namespace in it: on a lab's array under its
# nightly load, a VM's second disk (defect 29 of the lab run of 1.4-4). The
# job is followed within the rollback's budget and the volume goes; one the
# rollback did not find is said, with its name and how to remove it, as
# ONTAP may still make it. A refusal by ONTAP, a failed job, a create the
# budget kept from being sent or that could not connect leaves nothing to
# undo, and a volume of that name is never taken for the create's. An
# explicit name taken already is refused before the create. The timing,
# through the real client, is t/plugin_create_undo_budget.t's. Runs against
# an in-memory ONTAP (t/lib/FakeOntap.pm); nothing touches ONTAP, a device
# or /etc/pve.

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

my ($ontap, $abort_follow);
no warnings 'redefine';
local *PVE::Cluster::cfs_lock_domain = \&NoPmxcfs::run_locked;
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::find_free_diskname = sub { 'vm-100-disk-1' };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { 'nqn.host1' };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_auth = sub { {} };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_ensure_connected = sub { () };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan = sub { };
local *Time::HiRes::sleep = sub { };
# the rollback's pauses between lookups take no time here (_pause waits on
# the monotonic clock, which would spin with Time::HiRes::sleep stubbed)
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { };
my $follow = \&FakeOntap::follow_job;
local *FakeOntap::follow_job = sub {
    die "interrupted by signal\n" if $abort_follow;
    return $follow->(@_);
};
use warnings 'redefine';

my $warnings = '';
$SIG{__WARN__} = sub { $warnings .= $_[0] };

# VM 100 with disk 0 in its CG; a base image 900 to clone from
sub setup {
    my (%opt) = @_;

    $ontap = FakeOntap->new(namespaces => 1, %opt);
    $ontap->add_volume('p1_vm_100_disk_0');
    $ontap->add_cg('p1_pve_cg_vm_100', 'p1_vm_100_disk_0');
    $ontap->add_volume('p1_base_900_disk_0',
        ns => { uuid => 'ns-base', name => '/vol/p1_base_900_disk_0/p1_vm_900_disk_0' });
    $ontap->put_snapshot('p1_base_900_disk_0', 'pve_base');
    $ontap->{calls} = [];
    $abort_follow = 0;
    $warnings = '';
}

sub alloc {
    my $r = eval { $P->alloc_image($storeid, $scfg, 100, 'raw', undef, 1024 * 1024) };
    return ($r, $@);
}

sub clone {
    my $r = eval { $P->clone_image($scfg, $storeid, 'base-900-disk-0', 100) };
    return ($r, $@);
}

# the job's wait cut short; the job ends while the rollback follows it
for my $op (['allocation', \&alloc], ['linked clone', \&clone]) {
    my ($what, $run) = @$op;
    setup(slow_create => 1);
    my ($r, $err) = $run->();
    like($err, qr/^ONTAP job \S+ \(POST \/api\/storage\/volumes\/\S+\) timed out: still/,
        "$what, its create's job not over: fails with the job's words");
    like($err, qr/; ONTAP may still complete it \(ONTAP made the volume after all; it is deleted\)\n\z/,
        '... and with what became of the volume');
    my ($followed) = $ontap->calls_of('follow_job');
    ok($followed, '... the job followed') or diag(join("\n", @{$ontap->{calls}}));
    my ($secs) = ($followed // '') =~ / ([0-9]+)\z/;
    ok(($secs // 0) >= 1 && $secs <= 58 - 8, '... within the rollback\'s budget, leaving the'
        . ' teardown its time') or diag($followed);
    ok(!$ontap->vol('p1_vm_100_disk_1'), '... the volume ONTAP made then deleted');
    is($warnings, '', '... nothing left to report') or diag($warnings);
    ok($ontap->vol('p1_vm_100_disk_0') && $ontap->vol('p1_base_900_disk_0'),
        '... the other volumes kept');
}

# the job still not over when the rollback has to stop following it: said,
# with the volume's name and how to remove it
for my $op (['allocation', \&alloc], ['linked clone', \&clone]) {
    my ($what, $run) = @$op;
    setup(slow_create => 1, outlive_follow => 1);
    my ($r, $err) = $run->();
    like($err, qr/^ONTAP job \S+ \(POST /, "$what, its job not over even then: fails");
    my ($data, $hourly, $ns) = $what eq 'allocation'
        ? ('with no data', ' (the hourly check for stranded objects reports it)',
            ' and it holds no namespace')
        : ('with no data of its own', '', ' and its namespace is mapped nowhere');
    like($warnings, qr/^\Qstorage 'ontaptest': volume 'p1_vm_100_disk_1' may still appear on\E
        \Q ONTAP, $data and nothing in PVE naming it: its create was given up on (its\E
        \Q job \E\S+\Q was not over), and the rollback did not find it$hourly. If its comment\E
        \Q on ONTAP is '\Epve-storage-ontap-nvmetcp\ create\ [0-9a-f]{16}\Q'$ns, it is the\E
        \Q create's: once ONTAP shows it, remove it with 'pvesm free ontaptest:vm-100-disk-1'\E$/mx,
        '... the volume ONTAP may still make said, with how to tell it and remove it')
        or diag($warnings);
    my ($job) = keys %{ $ontap->{jobs} };
    $ontap->finish_job($job);
    ok($ontap->vol('p1_vm_100_disk_1'), '... which ONTAP then makes (what the warning is for)');
}

# a reply lost after ONTAP made the volume: no job, the volume goes
setup();
$ontap->fail(create_volume => "cannot reach ONTAP API at https://10.0.0.2 on POST"
    . " /api/storage/volumes: connection lost while reading the reply\n", after => 1);
my ($r, $err) = alloc();
like($err, qr/connection lost while reading the reply/, 'a reply lost after the create: fails');
ok(!$ontap->calls_of('follow_job'), '... no job to follow');
ok(!$ontap->vol('p1_vm_100_disk_1'), '... the volume ONTAP made deleted');
is($warnings, '', '... quietly');

# a reply lost before ONTAP made the volume: the rollback does not find it,
# and says that ONTAP may still make it
setup();
$ontap->fail(create_volume => "cannot reach ONTAP API at https://10.0.0.2 on POST"
    . " /api/storage/volumes: read timeout (the request may still have reached ONTAP: check"
    . " whether it took effect before retrying)\n");
($r, $err) = alloc();
like($err, qr/read timeout/, 'a reply lost before ONTAP acted: fails');
like($warnings, qr/^\Qstorage 'ontaptest': volume 'p1_vm_100_disk_1' may still appear on\E
    \Q ONTAP, \E.*\Q(its answer was lost)\E/mx, '... the volume ONTAP may still make said');

# ONTAP's refusal, a create the budget did not send, one that could not
# connect: nothing to undo
for my $e ("ONTAP API error (400) on POST /api/storage/volumes: no space (code 917534)\n",
    "ONTAP time budget exhausted, POST /api/storage/volumes not sent\n",
    "cannot reach ONTAP API at https://10.0.0.2 on POST /api/storage/volumes: Can't connect to"
        . " 10.0.0.2:443 (Connection refused)\n")
{
    setup();
    $ontap->fail(create_volume => $e);
    ($r, $err) = alloc();
    is($err, $e, 'a create that cannot have acted: its error as it is');
    is_deeply([grep { /^(?:follow_job|get_volume_uuid|delete_volume)\b/ } @{$ontap->{calls}}],
        [], '... nothing followed, looked up or deleted');
    is($warnings, '', '... quietly');
}

# the job failed after all: ONTAP made no volume, nothing to report
setup(slow_create => 1);
{
    no warnings 'redefine';
    local *FakeOntap::follow_job = sub {
        my ($self, $job) = @_;
        $self->_call('follow_job', $job->{uuid});
        delete $self->{jobs}{ $job->{uuid} };
        die "ONTAP job $job->{uuid} (POST /api/storage/volumes/new) failed: no space"
            . " (code 917534)\n";
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
like($err, qr/timed out: still 'running'/, 'the job then failed: the allocation\'s error kept');
ok(!$ontap->vol('p1_vm_100_disk_1'), '... no volume');
is($warnings, '', '... and none said to come');
is_deeply([grep { /^(?:get_volume_uuid|delete_volume)\b/ } @{$ontap->{calls}}], [],
    '... nothing looked up or deleted');

# a failed job made no volume: one of that name that exists all the same is
# not the create's, and is left alone
setup(slow_create => 1);
{
    no warnings 'redefine';
    local *FakeOntap::follow_job = sub {
        my ($self, $job) = @_;
        $self->_call('follow_job', $job->{uuid});
        delete $self->{jobs}{ $job->{uuid} };
        $self->add_volume('p1_vm_100_disk_1');
        die "ONTAP job $job->{uuid} (POST /api/storage/volumes/new) failed: duplicate"
            . " (code 917527)\n";
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
ok($ontap->vol('p1_vm_100_disk_1'), 'a failed job, a volume of that name there: left alone');

# an explicit name taken already: refused before the create, whose rollback
# could otherwise take the volume there for its own
setup();
$r = eval { $P->alloc_image($storeid, $scfg, 100, 'raw', 'vm-100-disk-0', 1024 * 1024) };
is($@, "disk image 'vm-100-disk-0' already exists (volume 'p1_vm_100_disk_0' on ONTAP)\n",
    'an explicit name taken: refused');
ok(!$ontap->calls_of('create_volume'), '... before any create');
ok($ontap->vol('p1_vm_100_disk_0'), '... the volume there kept');

# the task stopped while the rollback follows the job: the teardown still
# runs, then the abort goes on
setup(slow_create => 1);
$abort_follow = 1;
($r, $err) = alloc();
is($err, "interrupted by signal\n", 'stopped while the job is followed: fails with the abort');
ok(scalar($ontap->calls_of('get_volume_uuid')), '... after the teardown looked for the volume');
like($warnings, qr/volume 'p1_vm_100_disk_1' may still appear on ONTAP/,
    '... the volume ONTAP may still make said');

# ONTAP lists the volume it made a little after making it (read-after-write
# lag): looked for again, found and deleted, for a clone (whose namespace
# shows first) as for an allocation
for my $op (['allocation', \&alloc], ['linked clone', \&clone]) {
    my ($what, $run) = @$op;
    setup(slow_create => 1, lag => { get_volume_uuid => 2 });
    ($r, $err) = $run->();
    like($err, qr/timed out: still 'running'/, "$what, ONTAP lists the volume late: fails");
    ok(!$ontap->vol('p1_vm_100_disk_1'), '... the volume ONTAP made found and deleted');
    is($warnings, '', '... nothing to report') or diag($warnings);
}

# a volume of that name that is not the create's: another UUID than the job
# names, or, for an allocation, a namespace inside: left alone, said
setup(slow_create => 1);
{
    no warnings 'redefine';
    my $follow2 = \&FakeOntap::follow_job;
    local *FakeOntap::follow_job = sub {
        my ($self, $job) = @_;
        my $res = $follow2->(@_);
        # ONTAP made the create's volume, then another took its name
        my $v = $self->vol('p1_vm_100_disk_1');
        delete $self->{vols}{ $v->{uuid} };
        $self->add_volume('p1_vm_100_disk_1');
        return $res;
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
ok($ontap->vol('p1_vm_100_disk_1'), 'a volume of the name that is not the create\'s: left alone');
like($warnings, qr/^\Qstorage 'ontaptest': volume 'p1_vm_100_disk_1' on ONTAP is not shown to\E
    \Q be the one this create asked for\E/mx, '... said');

# a reply lost (no UUID known), the volume of the name found with a namespace
# inside, which the FlexVol an allocation makes does not hold: the create's,
# but its teardown leaves it alone with the namespace, said
setup();
{
    no warnings 'redefine';
    my $create = \&FakeOntap::create_volume;
    local *FakeOntap::create_volume = sub {
        my ($self, $name) = @_;
        $create->(@_);
        $self->vol($name)->{ns} = { uuid => 'ns-9', name => "/vol/$name/$name" };
        my $lost = "cannot reach ONTAP API at https://10.0.0.2 on POST /api/storage/volumes:"
            . " read timeout (the request may still have reached ONTAP: check whether it took"
            . " effect before retrying)\n";
        $self->_unsettled('create_volume', $lost);
        die $lost;
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
my $kept = $ontap->vol('p1_vm_100_disk_1');
ok($kept && $kept->{ns} && $kept->{ns}{uuid} eq 'ns-9',
    'a reply lost, the volume found holding a namespace: left alone, with it');
ok(!grep({ /^(?:delete_namespace|delete_volume)\b/ } @{$ontap->{calls}}), '... nothing deleted');
like($warnings, qr/^\Qrollback of volume 'p1_vm_100_disk_1': a namespace is inside it, which the\E
    \Q operation rolled back did not make: left alone - check on ONTAP whose it is\E$/mx,
    '... said, as such');

# an abort before the create was sent (the client counted no write left open):
# nothing to undo
for my $op (['allocation', \&alloc, 'create_volume'], ['linked clone', \&clone, 'clone_volume']) {
    my ($what, $run, $method) = @$op;
    setup();
    {
        no warnings 'redefine';
        no strict 'refs';
        local *{"FakeOntap::$method"} = sub { die "received interrupt\n" };
        use warnings 'redefine';
        ($r, $err) = $run->();
    }
    is($err, "received interrupt\n", "$what stopped before its create was sent: the abort");
    is_deeply([grep { /^(?:follow_job|delete_volume|get_volume_uuid p1_vm_100_disk_1)\b/ }
        @{$ontap->{calls}}], [], '... nothing looked up or deleted');
    is($warnings, '', '... nothing said');
}

my $lost_reply = "cannot reach ONTAP API at https://10.0.0.2 on POST /api/storage/volumes:"
    . " read timeout (the request may still have reached ONTAP: check whether it took effect"
    . " before retrying)\n";

# a linked clone whose reply was lost (no UUID known): the volume of the name
# found is a clone of the base, which ONTAP made all the same: deleted
setup();
{
    no warnings 'redefine';
    my $clone_volume = \&FakeOntap::clone_volume;
    local *FakeOntap::clone_volume = sub {
        my ($self) = @_;
        $clone_volume->(@_);
        $self->_unsettled('clone_volume', $lost_reply);
        die $lost_reply;
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
like($err, qr/read timeout/, 'a linked clone whose reply was lost after ONTAP made it: fails');
ok(!$ontap->vol('p1_vm_100_disk_1'), '... the clone ONTAP made deleted');
is($warnings, '', '... quietly') or diag($warnings);
ok($ontap->vol('p1_base_900_disk_0'), '... the base kept');

# a linked clone whose reply was lost before ONTAP acted (no UUID known),
# while a volume of that name appeared that is not a clone of the base: a
# disk another storage with the same prefix on the SVM made between the
# choice of the name and the rollback. Not shown to be the create's: left
# alone, with its namespace, said
setup();
{
    no warnings 'redefine';
    local *FakeOntap::clone_volume = sub {
        my ($self, $new) = @_;
        $self->_call('clone_volume', $new);
        $self->add_volume($new, ns => { uuid => 'ns-other', name => "/vol/$new/$new" });
        $self->_unsettled('clone_volume', $lost_reply);
        die $lost_reply;
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
like($err, qr/read timeout/, 'a linked clone whose reply was lost before ONTAP acted: fails');
my $other = $ontap->vol('p1_vm_100_disk_1');
ok($other, '... the volume of that name another made meanwhile: left alone');
ok($other && $other->{ns} && $other->{ns}{uuid} eq 'ns-other', '... its namespace too');
is_deeply([grep { /^(?:delete_namespace|delete_volume)\b/ } @{$ontap->{calls}}], [],
    '... nothing deleted');
like($warnings, qr/^\Qstorage 'ontaptest': volume 'p1_vm_100_disk_1' on ONTAP is not shown to\E
    \Q be the one this create asked for\E/mx, '... said');

# the rollback deleted the volume its create made, but could not check it
# was gone, and a volume of that name appeared meanwhile: its second attempt
# leaves that one, which is not the create's, alone
setup(slow_create => 1);
{
    my ($ours, $deleted, $blinked);
    no warnings 'redefine';
    my $follow2 = \&FakeOntap::follow_job;
    local *FakeOntap::follow_job = sub {
        my $res = $follow2->(@_);
        $ours = $_[0]->vol('p1_vm_100_disk_1')->{uuid};
        return $res;
    };
    my $delete = \&FakeOntap::delete_volume;
    local *FakeOntap::delete_volume = sub {
        my ($self, $uuid) = @_;
        $deleted = 1 if defined($ours) && $uuid eq $ours;
        return $delete->(@_);
    };
    my $get = \&FakeOntap::get_volume_uuid;
    local *FakeOntap::get_volume_uuid = sub {
        my ($self, $name) = @_;
        if ($deleted && !$blinked++) {
            $self->_call('get_volume_uuid', $name);
            $self->add_volume($name, ns => { uuid => 'ns-other', name => "/vol/$name/$name" });
            die "ONTAP API error (503) on GET /api/storage/volumes: service unavailable\n";
        }
        return $get->(@_);
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
like($err, qr/timed out: still 'running'/, 'the check after the rollback\'s delete failed: fails');
$other = $ontap->vol('p1_vm_100_disk_1');
ok($other, '... the volume of that name that appeared meanwhile: left alone');
ok($other && $other->{ns} && $other->{ns}{uuid} eq 'ns-other', '... its namespace too');
is(scalar(grep { /^delete_namespace\b/ } @{$ontap->{calls}}), 0, '... no namespace deleted');
like($err, qr/\(ONTAP made the volume after all; it is deleted\)\n\z/,
    '... the create\'s own volume said deleted');
is($warnings, '', '... and the other not said to be left of it') or diag($warnings);

# the same once the create succeeded: an allocation whose namespace ONTAP
# refused, its volume deleted by the rollback, which could not check it was
# gone while a volume of that name appeared: the second attempt leaves that
# one alone (the rollback's volume is the one the name had at the first)
setup();
$ontap->fail(create_namespace => "ONTAP API error (500) on POST /api/storage/namespaces:"
    . " internal error\n");
{
    my ($ours, $deleted, $blinked);
    no warnings 'redefine';
    my $create = \&FakeOntap::create_volume;
    local *FakeOntap::create_volume = sub {
        my $res = $create->(@_);
        $ours = $_[0]->vol($_[1])->{uuid};
        return $res;
    };
    my $delete = \&FakeOntap::delete_volume;
    local *FakeOntap::delete_volume = sub {
        my ($self, $uuid) = @_;
        $deleted = 1 if defined($ours) && $uuid eq $ours;
        return $delete->(@_);
    };
    my $get = \&FakeOntap::get_volume_uuid;
    local *FakeOntap::get_volume_uuid = sub {
        my ($self, $name) = @_;
        if ($deleted && !$blinked++) {
            $self->_call('get_volume_uuid', $name);
            $self->add_volume($name, ns => { uuid => 'ns-other', name => "/vol/$name/$name" });
            die "ONTAP API error (503) on GET /api/storage/volumes: service unavailable\n";
        }
        return $get->(@_);
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
like($err, qr/^failed to create namespace p1_vm_100_disk_1: ONTAP API error \(500\)/,
    'an allocation whose namespace ONTAP refused: fails');
$other = $ontap->vol('p1_vm_100_disk_1');
ok($other && $other->{ns} && $other->{ns}{uuid} eq 'ns-other', '... the volume of that name'
    . ' that appeared after the rollback deleted its own: left alone, with its namespace');
is($warnings, '', '... nothing said of it') or diag($warnings);

# a linked clone whose reply was lost, what the volume of the name carries
# not readable: not shown to be the create's, left alone, said with how to
# tell and remove it
setup();
{
    no warnings 'redefine';
    my $clone_volume = \&FakeOntap::clone_volume;
    local *FakeOntap::clone_volume = sub {
        my ($self) = @_;
        $clone_volume->(@_);
        $self->_unsettled('clone_volume', $lost_reply);
        die $lost_reply;
    };
    local *FakeOntap::get_volume_identity = sub {
        die "ONTAP API error (503) on GET /api/storage/volumes: service unavailable\n";
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
ok($ontap->vol('p1_vm_100_disk_1'), 'a linked clone whose reply was lost, what the volume of'
    . ' the name carries not readable: left alone');
like($warnings, qr/^\Qstorage 'ontaptest': volume 'p1_vm_100_disk_1' may still appear on ONTAP,\E
    \Q with no data of its own and nothing in PVE naming it: its create was given up on (its\E
    \Q answer was lost), and the rollback could not look for it (ONTAP API error (503) on GET\E
    \Q \/api\/storage\/volumes: service unavailable). If its comment on ONTAP is\E
    \Q '\Epve-storage-ontap-nvmetcp\ create\ [0-9a-f]{16}\Q' and its namespace is mapped\E
    \Q nowhere, it is the create's: once ONTAP shows it, remove it with 'pvesm free\E
    \Q ontaptest:vm-100-disk-1'\E$/mx, '... said, with how to tell it and remove it');

# a linked clone whose reply was lost before ONTAP acted, while a clone of
# another base took the name: not shown to be the create's, left alone, said
setup();
{
    no warnings 'redefine';
    local *FakeOntap::clone_volume = sub {
        my ($self, $new) = @_;
        $self->_call('clone_volume', $new);
        $self->add_volume($new, clone_of => 'p1_base_901_disk_0', clone_of_snap => 'pve_base',
            ns => { uuid => 'ns-other', name => "/vol/$new/$new" });
        $self->_unsettled('clone_volume', $lost_reply);
        die $lost_reply;
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
$other = $ontap->vol('p1_vm_100_disk_1');
ok($other && $other->{ns}, 'a linked clone whose reply was lost, a clone of another base of the'
    . ' name with no comment: left alone, with its namespace');
like($warnings, qr/\Q(whether it is the create's is not known: it carries no comment yet, which\E
    \Q the create's would): left alone. If its comment on ONTAP is '\Epve-storage-ontap-nvmetcp
    \ create\ [0-9a-f]{16}\Q' and its namespace is mapped nowhere, it is the create's\E/x,
    '... said, as not known');

# a linked clone whose reply was lost, the volume of the name another between
# its lookup and the read of what it is (another UUID): not shown to be the
# create's, left alone, said
setup();
{
    no warnings 'redefine';
    my $clone_volume = \&FakeOntap::clone_volume;
    local *FakeOntap::clone_volume = sub {
        my ($self) = @_;
        $clone_volume->(@_);
        $self->_unsettled('clone_volume', $lost_reply);
        die $lost_reply;
    };
    local *FakeOntap::get_volume_identity = sub {
        my ($self, $name) = @_;
        $self->_call('get_volume_identity', $name);
        return { uuid => 'vol-other', comment => undef };
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
ok($ontap->vol('p1_vm_100_disk_1'), 'a linked clone whose reply was lost, the volume of the name'
    . ' another when read: left alone');
ok(!$ontap->calls_of('delete_volume'), '... nothing deleted');
like($warnings, qr/\Q(whether it is the create's is not known: it carries no comment yet, which\E
    \Q the create's would): left alone\E/x, '... said');
is(scalar(my @reads = $ontap->calls_of('get_volume_identity')), 3,
    '... read again for a comment, as ONTAP may list it late');

# -- the mark of an allocation's volume ------------------------------------------------

my $mark_re = qr/pve-storage-ontap-nvmetcp create [0-9a-f]{16}/;

# an allocation gives its volume a mark of its own, as its comment
setup();
($r, $err) = alloc();
is($err, '', 'an allocation: made');
like($ontap->vol('p1_vm_100_disk_1')->{comment} // '', qr/\A$mark_re\z/,
    '... its volume carries the mark of its create');

# a reply lost before ONTAP acted, while another allocation, of another
# storage with the same prefix, made an empty volume of the name: the volume
# found is not shown to be the create's (no mark), left alone, said
setup();
{
    no warnings 'redefine';
    local *FakeOntap::create_volume = sub {
        my ($self, $name) = @_;
        $self->_call('create_volume', $name);
        $self->add_volume($name, ns => undef, comment => 'pve-storage-ontap-nvmetcp create'
            . ' 0123456789abcdef');
        $self->_unsettled('create_volume', $lost_reply);
        die $lost_reply;
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
like($err, qr/read timeout/, 'an allocation whose reply was lost before ONTAP acted: fails');
ok($ontap->vol('p1_vm_100_disk_1'), '... the empty volume of that name another made: left alone');
ok(!$ontap->calls_of('delete_volume'), '... nothing deleted');
like($warnings, qr/\Q(it carries the mark of another create): left alone. It is not the\E
    \Q create's: check on ONTAP whose it is before removing it (the create's volume, if ONTAP\E
    \Q made it, carries the comment '\E$mark_re\Q')\E/x, '... said');

# runs $code with $method of the fake ONTAP taken for done by an SVM-scoped
# account that may not follow its job (see the client's _wait_for_job):
# acting ($act) or not
sub unfollowed {
    my ($method, $act, $code) = @_;

    no warnings 'redefine';
    no strict 'refs';
    my $orig = \&{"FakeOntap::$method"};
    local *{"FakeOntap::$method"} = sub {
        my ($self) = @_;
        my $res = $act ? $orig->(@_) : do { $self->_call($method, @_[1 .. $#_]); {} };
        $self->{unsettled_writes}++;
        return $res;
    };
    return $code->();
}

# ... while another volume of the name, a disk with its namespace, is there:
# ONTAP refused the create, which the account cannot see. The create does
# not take that volume: it fails, nothing created in it, mapped or deleted
for my $op (['allocation', \&alloc, 'create_volume'], ['linked clone', \&clone, 'clone_volume']) {
    my ($what, $run, $method) = @$op;
    setup(svm_scoped => 1);
    $ontap->add_volume('p1_vm_100_disk_1',
        ns => { uuid => 'ns-other', name => '/vol/p1_vm_100_disk_1/p1_vm_100_disk_1',
            maps => ['other'] });
    ($r, $err) = unfollowed($method, 0, $run);
    like($err, qr/^\Qstorage 'ontaptest': volume 'p1_vm_100_disk_1' on ONTAP is not shown to be\E
        \Q the one this create asked for (\E[^)]+\Q): left alone, nothing deleted. ONTAP\E
        \Q accepted the create, but this SVM-scoped account may not read its job\E/mx,
        "$what that an SVM-scoped account could not follow, another's volume of the name"
        . ' there: fails');
    my $v = $ontap->vol('p1_vm_100_disk_1');
    ok($v && $v->{ns} && $v->{ns}{uuid} eq 'ns-other', '... that volume left with its namespace');
    is_deeply($v && $v->{ns}{maps}, ['other'], '... mapped as it was');
    is_deeply([grep { /^(?:create_namespace|map_namespace|delete_namespace|delete_volume|unmap)/ }
        @{$ontap->{calls}}], [], '... nothing created in it, mapped or deleted');
}

# ... the create's own volume there: taken, as after a create followed
for my $op (['allocation', \&alloc, 'create_volume'], ['linked clone', \&clone, 'clone_volume']) {
    my ($what, $run, $method) = @$op;
    setup(svm_scoped => 1);
    ($r, $err) = unfollowed($method, 1, $run);
    is($err, '', "$what that an SVM-scoped account could not follow, its volume there: made")
        or diag($warnings);
    is($r, $what eq 'allocation' ? 'vm-100-disk-1' : 'base-900-disk-0/vm-100-disk-1',
        '... the disk returned');
}

# ... no volume of the name shown: fails, nothing deleted, said with the mark
# that tells the create's volume
setup(svm_scoped => 1);
($r, $err) = unfollowed('create_volume', 0, \&alloc);
like($err, qr/^\Qstorage 'ontaptest': volume 'p1_vm_100_disk_1' is not shown by ONTAP, nothing\E
    \Q deleted. \E.*\QIf its comment on ONTAP is '\E$mark_re\Q' and it holds no namespace, it is\E
    \Q the create's: once ONTAP shows it, remove it with 'pvesm free ontaptest:vm-100-disk-1'\E$/mx,
    'an allocation that could not be followed, no volume shown: fails, said with the mark');
ok(!$ontap->calls_of('delete_volume'), '... nothing deleted');

# the rollback's second attempt finding a namespace inside the volume it took
# for an allocation's, empty: left alone, said
setup();
{
    no warnings 'redefine';
    local *FakeOntap::create_volume = sub {
        my ($self) = @_;
        $self->_call('create_volume', $_[1]);
        my %opts = @_[3 .. $#_];
        $self->add_volume($_[1], ns => undef, comment => $opts{comment});
        $self->_unsettled('create_volume', $lost_reply);
        die $lost_reply;
    };
    my $delete = \&FakeOntap::delete_volume;
    my $refused;
    local *FakeOntap::delete_volume = sub {
        my ($self, $uuid) = @_;
        return $delete->(@_) if $refused++;
        $self->_call('delete_volume', $uuid, 1);
        my $v = $self->{vols}{$uuid};
        $v->{ns} = { uuid => 'ns-other', name => "/vol/$v->{name}/$v->{name}" } if $v;
        die "ONTAP API error (409) on DELETE /api/storage/volumes/$uuid: busy (code 1)\n";
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
$kept = $ontap->vol('p1_vm_100_disk_1');
ok($kept && $kept->{ns} && $kept->{ns}{uuid} eq 'ns-other',
    'a namespace inside the volume a rollback took for an allocation\'s at its second attempt:'
    . ' left alone, with the volume');
is(scalar(grep { /^delete_namespace\b/ } @{$ontap->{calls}}), 0, '... no namespace deleted');
like($warnings, qr/\Qrollback of volume 'p1_vm_100_disk_1': a namespace is inside it, which the\E
    \Q operation rolled back did not make: left alone - check on ONTAP whose it is\E/mx,
    '... said');

# -- linked clones carry the mark too ------------------------------------------------

# each create its own mark
my $m1 = PVE::Storage::Custom::OntapNvmeTcpPlugin::_create_mark();
my $m2 = PVE::Storage::Custom::OntapNvmeTcpPlugin::_create_mark();
like($m1, qr/\A$mark_re\z/, 'a create\'s mark: a random token');
isnt($m1, $m2, '... another for another create');

setup();
($r, $err) = clone();
is($err, '', 'a linked clone: made');
like($ontap->vol('p1_vm_100_disk_1')->{comment} // '', qr/\A$mark_re\z/,
    '... its volume carries the mark of its create');

# a clone of the same base under the name, not the create's (a deleted disk of
# the VMID recovered under its old name keeps its parent): a reply lost before
# ONTAP acted leaves it alone; a create that could not be followed does not
# take it, map its namespace or delete it
my $recovered = sub {
    $ontap->add_volume('p1_vm_100_disk_1', clone_of => 'p1_base_900_disk_0',
        clone_of_snap => 'pve_base', comment => 'pve-storage-ontap-nvmetcp create 00000000000000aa',
        ns => { uuid => 'ns-old', name => '/vol/p1_vm_100_disk_1/p1_vm_900_disk_0',
            maps => ['other'] });
};
setup();
{
    no warnings 'redefine';
    local *FakeOntap::clone_volume = sub {
        my ($self, $new) = @_;
        $self->_call('clone_volume', $new);
        $recovered->();
        $self->_unsettled('clone_volume', $lost_reply);
        die $lost_reply;
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
$other = $ontap->vol('p1_vm_100_disk_1');
ok($other && $other->{ns} && $other->{ns}{uuid} eq 'ns-old', 'a linked clone whose reply was'
    . ' lost, a recovered clone of the same base of the name: left alone, with its namespace');
is_deeply([grep { /^(?:delete_namespace|delete_volume|unmap)/ } @{$ontap->{calls}}], [],
    '... nothing deleted or unmapped');
like($warnings, qr/\Q(it carries the mark of another create): left alone\E/, '... said');

setup(svm_scoped => 1);
$recovered->();
($r, $err) = unfollowed('clone_volume', 0, \&clone);
like($err, qr/\Q(it carries the mark of another create): left alone, nothing deleted\E/,
    'a linked clone that could not be followed, a recovered clone of the same base of the'
    . ' name: fails');
$other = $ontap->vol('p1_vm_100_disk_1');
is_deeply($other && $other->{ns}{maps}, ['other'], '... its namespace mapped as it was');
is_deeply([grep { /^(?:map_namespace|delete_namespace|delete_volume|unmap)/ }
    @{$ontap->{calls}}], [], '... nothing mapped, unmapped or deleted');

# a create that could not be followed, the task stopped while its volume is
# looked for: the abort, after saying what ONTAP may still make
setup(svm_scoped => 1);
{
    no warnings 'redefine';
    local *FakeOntap::get_volume_identity = sub { die "received interrupt\n" };
    ($r, $err) = unfollowed('create_volume', 0, \&alloc);
}
is($err, "received interrupt\n", 'a create that could not be followed, stopped while its volume'
    . ' is looked for: the abort');
like($warnings, qr/^\Qstorage 'ontaptest': volume 'p1_vm_100_disk_1' was not looked for to the\E
    \Q end (the task was stopped), nothing deleted. \E.*\QIf its comment on ONTAP is '\E$mark_re/mx,
    '... said first, with how to tell what ONTAP may still make');

# a rollback after the create, its volume gone and another of the name there
# when it begins: the namespace is not looked for by the name, nothing deleted
setup();
$ontap->fail(create_namespace => "ONTAP API error (500) on POST /api/storage/namespaces:"
    . " internal error\n");
{
    no warnings 'redefine';
    my $create_ns = \&FakeOntap::create_namespace;
    local *FakeOntap::create_namespace = sub {
        my ($self, $vol) = @_;
        my $v = $self->vol($vol);
        delete $self->{vols}{ $v->{uuid} };
        $self->add_volume($vol, ns => { uuid => 'ns-other', name => "/vol/$vol/$vol" });
        return $create_ns->(@_);
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
like($err, qr/^failed to create namespace p1_vm_100_disk_1/, 'a create whose volume another took'
    . ' before its rollback: fails');
$other = $ontap->vol('p1_vm_100_disk_1');
ok($other && $other->{ns} && $other->{ns}{uuid} eq 'ns-other', '... that volume left, with its'
    . ' namespace');
is_deeply([grep { /^delete_namespace\b/ || /^delete_volume \Q$other->{uuid}\E\b/ }
    @{$ontap->{calls}}], [], '... nothing of it deleted');

# -- what a volume of the name is, read when it is told ---------------------------

# a linked clone whose reply was lost, the volume of the name not listed when
# what it carries is read: not told, left alone, said
setup();
{
    no warnings 'redefine';
    my $clone_volume = \&FakeOntap::clone_volume;
    local *FakeOntap::clone_volume = sub {
        my ($self) = @_;
        $clone_volume->(@_);
        $self->_unsettled('clone_volume', $lost_reply);
        die $lost_reply;
    };
    local *FakeOntap::get_volume_identity = sub {
        my ($self, $name) = @_;
        $self->_call('get_volume_identity', $name);
        return undef;
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
ok($ontap->vol('p1_vm_100_disk_1'), 'a linked clone whose reply was lost, its volume not listed'
    . ' when read: left alone');
ok(!$ontap->calls_of('delete_volume'), '... nothing deleted');
like($warnings, qr/\Qand the rollback did not find it. If its comment on ONTAP is '\E$mark_re\Q'\E
    \Q and its namespace is mapped nowhere, it is the create's: once ONTAP shows it, remove it\E
    \Q with 'pvesm free ontaptest:vm-100-disk-1'\E/x, '... said, with how to tell it');

# ... a clone that could not be followed, the volume of the name found with
# no comment yet, then not listed when what it carries is read again: not
# told, nothing done
setup(svm_scoped => 1);
{
    no warnings 'redefine';
    my $identity = \&FakeOntap::get_volume_identity;
    my $n = 0;
    local *FakeOntap::get_volume_identity = sub {
        my ($self, $name) = @_;
        my $id = $identity->(@_);
        return $n++ ? undef : $id && { %$id, comment => undef };
    };
    use warnings 'redefine';
    ($r, $err) = unfollowed('clone_volume', 1, \&clone);
}
like($err, qr/\Q(whether it is the create's is not known: ONTAP does not list it now): left\E
    \Q alone, nothing deleted\E/x, 'a linked clone that could not be followed, its volume not'
    . ' listed when what it carries is read again: fails');
ok(!grep({ /^(?:map_namespace|delete_volume)/ } @{$ontap->{calls}}), '... nothing mapped or'
    . ' deleted');

# ... ONTAP listing the comment a little after the volume: read again, the
# create's, deleted
setup();
{
    no warnings 'redefine';
    my $clone_volume = \&FakeOntap::clone_volume;
    local *FakeOntap::clone_volume = sub {
        my ($self) = @_;
        $clone_volume->(@_);
        $self->_unsettled('clone_volume', $lost_reply);
        die $lost_reply;
    };
    my $identity = \&FakeOntap::get_volume_identity;
    my $n = 0;
    local *FakeOntap::get_volume_identity = sub {
        my $id = $identity->(@_);
        return $id && ++$n == 1 ? { %$id, comment => undef } : $id;
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
ok(!$ontap->vol('p1_vm_100_disk_1'), 'a linked clone whose reply was lost, its comment listed'
    . ' late: the volume deleted');
is(scalar(my @read = $ontap->calls_of('get_volume_identity')), 2, '... what it carries read again');
is($warnings, '', '... nothing to report') or diag($warnings);

# a create that could not be followed, the task stopped while what its volume
# carries, no comment shown at first, is read again: the abort, after saying
# what ONTAP may still make
setup(svm_scoped => 1);
{
    no warnings 'redefine';
    my $identity = \&FakeOntap::get_volume_identity;
    my $n = 0;
    local *FakeOntap::get_volume_identity = sub {
        my $id = $identity->(@_);
        die "received interrupt\n" if $n++;
        return $id && { %$id, comment => undef };
    };
    use warnings 'redefine';
    ($r, $err) = unfollowed('create_volume', 1, \&alloc);
}
is($err, "received interrupt\n", 'a create that could not be followed, stopped while what its'
    . ' volume carries is read again: the abort');
like($warnings, qr/^\Qstorage 'ontaptest': volume 'p1_vm_100_disk_1' was not told from another\E
    \Q of its name (the task was stopped), nothing deleted. \E.*\QIf its comment on ONTAP is '\E
    $mark_re\Q' and it holds no namespace, it is the create's: once ONTAP shows it, remove it\E/mx,
    '... said first, with how to tell it');
ok($ontap->vol('p1_vm_100_disk_1'), '... its volume left');
ok(!$ontap->calls_of('create_namespace') && !$ontap->calls_of('delete_volume'),
    '... nothing made in it or deleted');

# -- what is left once the volume is made: its rollback keeps to it ----------------

# the last steps of an allocation or a linked clone cut by an abort, the
# volume gone and another of the name there, a disk with its namespace: that
# one is left alone
for my $op (['allocation', \&alloc], ['linked clone', \&clone]) {
    my ($what, $run) = @$op;
    setup();
    {
        no warnings 'redefine';
        local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan = sub {
            my $v = $ontap->vol('p1_vm_100_disk_1');
            delete $ontap->{vols}{ $v->{uuid} };
            $ontap->add_volume('p1_vm_100_disk_1', uuid => 'vol-other',
                ns => { uuid => 'ns-other', name => '/vol/p1_vm_100_disk_1/p1_vm_100_disk_1',
                    maps => ['other'] });
            die "received interrupt\n";
        };
        use warnings 'redefine';
        ($r, $err) = $run->();
    }
    is($err, "received interrupt\n", "$what cut at its last step, its volume replaced: the abort");
    $other = $ontap->vol('p1_vm_100_disk_1');
    ok($other && $other->{uuid} eq 'vol-other' && $other->{ns} && $other->{ns}{uuid} eq 'ns-other',
        '... the other volume left, with its namespace');
    is_deeply([grep { /^(?:delete_namespace|unmap)\b/ || /^delete_volume vol-other\b/ }
        @{$ontap->{calls}}], [], '... nothing of it deleted or unmapped');
}

# ONTAP refusing an allocation's namespace, another's namespace inside its new
# volume (made there meanwhile): the volume left alone with it, said. ONTAP
# deletes a volume with its namespace inside: the rollback looks first
setup();
{
    no warnings 'redefine';
    local *FakeOntap::create_namespace = sub {
        my ($self, $vol) = @_;
        $self->_call('create_namespace', $vol);
        $self->vol($vol)->{ns} = { uuid => 'ns-other', name => "/vol/$vol/$vol", maps => ['other'] };
        die "ONTAP API error (409) on POST /api/storage/namespaces: duplicate entry"
            . " (code 72090019)\n";
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
like($err, qr/^failed to create namespace p1_vm_100_disk_1: ONTAP API error \(409\)/,
    'an allocation\'s namespace ONTAP refused, another\'s inside its volume: fails');
$kept = $ontap->vol('p1_vm_100_disk_1');
ok($kept && $kept->{ns} && $kept->{ns}{uuid} eq 'ns-other', '... the volume left alone, with'
    . ' that namespace');
is_deeply([grep { /^(?:delete_namespace|delete_volume|unmap)\b/ } @{$ontap->{calls}}], [],
    '... nothing deleted or unmapped');
like($warnings, qr/^\Qrollback of volume 'p1_vm_100_disk_1': a namespace is inside it, which the\E
    \Q operation rolled back did not make: left alone - check on ONTAP whose it is\E$/mx,
    '... said');

# the reply to an allocation's namespace create lost after ONTAP made it: the
# rollback deletes it with the volume
setup();
{
    no warnings 'redefine';
    my $create_ns = \&FakeOntap::create_namespace;
    local *FakeOntap::create_namespace = sub {
        $create_ns->(@_);
        die "cannot reach ONTAP API at https://10.0.0.2 on POST /api/storage/namespaces: read"
            . " timeout (the request may still have reached ONTAP: check whether it took effect"
            . " before retrying)\n";
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
like($err, qr/^failed to create namespace p1_vm_100_disk_1: cannot reach ONTAP/,
    'an allocation whose namespace\'s reply was lost after ONTAP made it: fails');
ok(!$ontap->vol('p1_vm_100_disk_1'), '... the volume deleted');
ok(scalar($ontap->calls_of('delete_namespace')), '... its namespace first');

# -- linked clones on an ONTAP that takes no comment in their POST -------------------

setup(refuse_comment => 1);
($r, $err) = clone();
is($err, '', 'a linked clone, ONTAP refusing the comment in its POST: made');
is(scalar(@{$ontap->{clone_comments}}), 2, '... asked again');
like($ontap->{clone_comments}[0] // '', qr/\A$mark_re\z/, '... first with the mark');
ok(!defined($ontap->{clone_comments}[1]), '... then without it');
ok(!defined($ontap->vol('p1_vm_100_disk_1')->{comment}), '... its volume with no mark');

# ... its reply lost: the volume of the name cannot be told, left alone, said
setup(refuse_comment => 1);
{
    no warnings 'redefine';
    my $clone_volume = \&FakeOntap::clone_volume;
    local *FakeOntap::clone_volume = sub {
        my ($self) = @_;
        $clone_volume->(@_);
        $self->_unsettled('clone_volume', $lost_reply);
        die $lost_reply;
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
like($err, qr/read timeout/, 'a linked clone with no mark whose reply was lost: fails');
ok($ontap->vol('p1_vm_100_disk_1'), '... the volume of the name left alone');
ok(!$ontap->calls_of('delete_volume'), '... nothing deleted');
like($warnings, qr/\Q(whether it is the create's is not known: the create could not give it a\E
    \Q mark): left alone. Check on ONTAP whose it is (the create could not give it a mark to tell\E
    \Q it by): if it is the create's, with no data of its own and nothing in PVE naming it,\E
    \Q remove it with 'pvesm free ontaptest:vm-100-disk-1'\E$/mx, '... said, with what to do');

# the same for an allocation: made without the mark, which then cannot tell
# its volume from another of its name
setup(refuse_comment => 1);
($r, $err) = alloc();
is($err, '', 'an allocation, ONTAP refusing the comment in its POST: made');
is(scalar(@{$ontap->{create_comments}}), 2, '... asked again');
ok(!defined($ontap->{create_comments}[1]), '... then without the comment');
ok(!defined($ontap->vol('p1_vm_100_disk_1')->{comment}), '... its volume with no mark');

setup(refuse_comment => 1);
{
    no warnings 'redefine';
    my $create = \&FakeOntap::create_volume;
    local *FakeOntap::create_volume = sub {
        my ($self) = @_;
        $create->(@_);
        $self->_unsettled('create_volume', $lost_reply);
        die $lost_reply;
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
like($err, qr/read timeout/, 'an allocation with no mark whose reply was lost: fails');
ok($ontap->vol('p1_vm_100_disk_1'), '... the volume of the name left alone');
ok(!$ontap->calls_of('delete_volume'), '... nothing deleted');
like($warnings, qr/\Q(whether it is the create's is not known: the create could not give it a\E
    \Q mark): left alone. Check on ONTAP whose it is (the create could not give it a mark to tell\E
    \Q it by): if it is the create's, with no data and nothing in PVE naming it, remove it with\E
    \Q 'pvesm free ontaptest:vm-100-disk-1'\E$/mx, '... said, with what to do');

# ONTAP's refusal of the comment, in its own words only
my $refused = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_comment_refused;
ok($refused->("ONTAP API error (400) on POST /api/storage/volumes at https://10.0.0.2:"
    . " Unexpected argument \"comment\". (code 262179)\n"), 'the comment refused: told');
ok(!$refused->("ONTAP API error (400) on POST /api/storage/volumes at"
    . " https://comment.example.com: invalid snapshot (code 1)\n"),
    '... not from the management host\'s name');
ok(!$refused->("ONTAP API error (409) on POST /api/storage/volumes at https://10.0.0.2:"
    . " comment conflict (code 1)\n"), '... nor from another status');
ok(!$refused->($lost_reply), '... nor from no answer');

# ... another refusal, which names no comment: the clone fails at once
setup();
$ontap->fail(clone_volume => "ONTAP API error (400) on POST /api/storage/volumes: invalid"
    . " snapshot (code 1)\n");
($r, $err) = clone();
like($err, qr/invalid snapshot/, 'a linked clone ONTAP refuses for another reason: fails');
is(scalar(my @asked = $ontap->calls_of('clone_volume')), 1, '... asked once');

# -- namespaces another put in the volume an operation made ------------------------
# (another storage of the prefix on the SVM, with an older plugin, whose
# create of the name ONTAP refused, taking this volume for its own: its
# namespace made in it, and mapped)

sub adopt {
    my ($v) = @_;

    $v->{ns} = { uuid => 'ns-other', name => "/vol/$v->{name}/$v->{name}", maps => ['other'] };
}

sub other_ns_intact {
    my $v = $ontap->vol('p1_vm_100_disk_1');

    return $v && $v->{ns} && $v->{ns}{uuid} eq 'ns-other'
        && join(',', @{ $v->{ns}{maps} // [] }) eq 'other';
}

sub touched_other {
    return [grep { /^(?:unmap_namespace_from_subsystem subsys-other|delete_namespace ns-other)\b/ }
        @{$ontap->{calls}}];
}

# an allocation stopped while the autodelete of its volume is set, before it
# made a namespace: one inside is another's, left alone with the volume
setup();
{
    local $scfg->{snapshot_autodelete} = 1;
    no warnings 'redefine';
    local *FakeOntap::set_volume_snapshot_autodelete = sub {
        my ($self, $uuid) = @_;
        $self->_call('set_volume_snapshot_autodelete', $uuid, 1);
        adopt($self->{vols}{$uuid});
        die "received interrupt\n";
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
is($err, "received interrupt\n", 'an allocation stopped while its autodelete is set: the abort');
ok(other_ns_intact(), '... another\'s namespace inside its volume left, mapped as it was');
is_deeply(touched_other(), [], '... never unmapped or deleted');
ok(!$ontap->calls_of('delete_volume'), '... nor the volume deleted');

# its namespace's create, the reply lost, ONTAP having refused it (another's
# namespace of the path there, mapped): that one left alone, said
setup();
{
    no warnings 'redefine';
    local *FakeOntap::create_namespace = sub {
        my ($self, $vol, $ns) = @_;
        $self->_call('create_namespace', $vol, $ns);
        adopt($self->vol($vol));
        my $lost = "cannot reach ONTAP API at https://10.0.0.2 on POST /api/storage/namespaces:"
            . " read timeout (the request may still have reached ONTAP: check whether it took"
            . " effect before retrying)\n";
        $self->_unsettled('create_namespace', $lost);
        die $lost;
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
like($err, qr/^failed to create namespace p1_vm_100_disk_1: cannot reach ONTAP/,
    'an allocation whose namespace create\'s reply was lost, ONTAP refusing it: fails');
ok(other_ns_intact(), '... another\'s namespace of the path, mapped, left as it was');
is_deeply(touched_other(), [], '... never unmapped or deleted');
like($warnings, qr/^\Qrollback of volume 'p1_vm_100_disk_1': the namespace inside it is mapped,\E
    \Q which the operation rolled back did not do: left alone - check on ONTAP whose it is\E$/mx,
    '... said');

# a rollback whose first volume delete was refused, once it deleted the
# operation's namespace: one made in the volume since is another's, which the
# second attempt leaves alone with the volume
setup();
$ontap->fail(map_namespace_to_subsystem => "ONTAP API error (500) on POST"
    . " /api/protocols/nvme/subsystem-maps: internal error\n");
{
    no warnings 'redefine';
    my $delete = \&FakeOntap::delete_volume;
    my $n = 0;
    local *FakeOntap::delete_volume = sub {
        my ($self, $uuid) = @_;
        return $delete->(@_) if $n++;
        $self->_call('delete_volume', $uuid, 1);
        adopt($self->{vols}{$uuid});
        die "ONTAP API error (409) on DELETE /api/storage/volumes/$uuid: busy (code 1)\n";
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
like($err, qr/^failed to provision namespace p1_vm_100_disk_1/, 'an allocation whose map step'
    . ' fails, its volume delete refused once: fails');
ok(scalar(grep { /^delete_namespace (?!ns-other)/ } @{$ontap->{calls}}), '... its own namespace'
    . ' deleted at the first attempt');
ok(other_ns_intact(), '... another\'s made in the volume after that left, mapped as it was');
is_deeply(touched_other(), [], '... never unmapped or deleted by the second attempt');
like($warnings, qr/\Qa namespace is inside it, which the operation rolled back did not make: left\E
    \Q alone\E/x, '... said');

# a residual race, as it is: another's namespace made in the volume an
# allocation's rollback tells by its mark, which ONTAP does not list yet when
# the rollback looks, goes with the volume (the look cannot be one with the
# delete; a storage of the prefix with this plugin takes no volume of
# another's create)
setup(lag => { list_namespaces => 3, get_namespace_by_name => 3 });
{
    no warnings 'redefine';
    my $create = \&FakeOntap::create_volume;
    local *FakeOntap::create_volume = sub {
        my ($self, $name) = @_;
        $create->(@_);
        $self->create_namespace($name, $name, 4 * 1024 * 1024);
        $self->vol($name)->{ns}{maps} = ['other'];
        $self->_unsettled('create_volume', $lost_reply);
        die $lost_reply;
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
TODO: {
    local $TODO = 'a namespace ONTAP does not list yet goes with the volume (see _teardown_volume)';
    my $v = $ontap->vol('p1_vm_100_disk_1');
    ok($v && $v->{ns}, 'a namespace another made in the volume, not listed yet when the rollback'
        . ' looks: left with the volume');
}

# a linked clone ONTAP made, which neither its volume nor its namespace
# lookups show in time: it fails, and says what may still appear, with its
# mark
setup(lag => { get_volume_uuid => 20, get_volume_identity => 20, list_namespaces => 20,
    get_namespace_by_name => 20 });
($r, $err) = clone();
like($err, qr/^clone of 'base-900-disk-0' failed: cloned namespace not found/,
    'a linked clone ONTAP lists late: fails');
ok($ontap->vol('p1_vm_100_disk_1'), '... the clone ONTAP made still there');
like($warnings, qr/^\Qstorage 'ontaptest': volume 'p1_vm_100_disk_1' of the linked clone, which\E
    \Q ONTAP made, was not shown in time: it may still appear, with no data of its own and\E
    \Q nothing in PVE naming it. If its comment on ONTAP is '\E$mark_re\Q' and its namespace is\E
    \Q mapped nowhere, it is the create's: once ONTAP shows it, remove it with 'pvesm free\E
    \Q ontaptest:\E[^']+'$/mx, '... said, with its mark');

# a linked clone whose namespace, made by ONTAP with it, is mapped already
# (another storage's older plugin took the clone for its own): ONTAP refuses
# to map it again, the clone left alone, said
setup();
{
    no warnings 'redefine';
    my $clone_volume = \&FakeOntap::clone_volume;
    local *FakeOntap::clone_volume = sub {
        my ($self, $new) = @_;
        my $res = $clone_volume->(@_);
        $self->vol($new)->{ns}{maps} = ['other'];
        return $res;
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
like($err, qr/^\Qclone of 'base-900-disk-0' failed: ONTAP API error (409) on POST\E
    \Q \/api\/protocols\/nvme\/subsystem-maps: namespace already mapped\E/x,
    'a linked clone whose namespace another mapped: fails, ONTAP refusing its map');
my $c = $ontap->vol('p1_vm_100_disk_1');
ok($c && $c->{ns} && join(',', @{ $c->{ns}{maps} // [] }) eq 'other', '... the clone left, its'
    . ' namespace mapped as it was');
ok(!grep({ /^(?:unmap|delete_namespace|delete_volume)/ } @{$ontap->{calls}}),
    '... nothing unmapped or deleted');
like($warnings, qr/\Qthe namespace inside it is mapped, which the operation rolled back did not\E
    \Q do: left alone\E/x, '... said by its rollback');

# ... ONTAP placing the namespace of the clone's path in another volume: not
# mapped
setup();
{
    no warnings 'redefine';
    my $list = \&FakeOntap::list_namespaces;
    local *FakeOntap::list_namespaces = sub {
        my $nss = $list->(@_);
        $_->{location}{volume}{uuid} = 'vol-elsewhere' for @$nss;
        return $nss;
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
like($err, qr/\Qthe volume of the namespace found in 'p1_vm_100_disk_1' (UUID vol-elsewhere)\E
    \Q is not taken for the clone: ONTAP shows no volume of that UUID\E/x,
    'a linked clone whose namespace ONTAP places in another volume: fails');
ok(!grep({ /^map_namespace/ } @{$ontap->{calls}}), '... nothing mapped');

# ... the same for a clone an SVM-scoped account could not follow, its UUID
# known by its mark before its namespace is listed: the namespace's place
# must be that volume
setup(svm_scoped => 1);
{
    no warnings 'redefine';
    my $list = \&FakeOntap::list_namespaces;
    local *FakeOntap::list_namespaces = sub {
        my $nss = $list->(@_);
        $_->{location}{volume}{uuid} = 'vol-elsewhere' for @$nss;
        return $nss;
    };
    use warnings 'redefine';
    ($r, $err) = unfollowed('clone_volume', 1, \&clone);
}
like($err, qr/\Qthe namespace found in 'p1_vm_100_disk_1' is in another volume (UUID\E
    \Q vol-elsewhere, not \E\S+\Q): left alone\E/x,
    'an unfollowed clone whose namespace ONTAP places in another volume: fails');
ok(!grep({ /^map_namespace/ } @{$ontap->{calls}}), '... nothing mapped');

# -- the rollback keeps to the volume the operation made -------------------------------

# a reply lost after ONTAP made the volume, the volume of the name first found
# another, gone since: the one with the create's mark is the create's, deleted
setup();
{
    no warnings 'redefine';
    my $create = \&FakeOntap::create_volume;
    local *FakeOntap::create_volume = sub {
        my ($self) = @_;
        $create->(@_);
        $self->_unsettled('create_volume', $lost_reply);
        die $lost_reply;
    };
    my $n = 0;
    my $uuid_of = \&FakeOntap::get_volume_uuid;
    local *FakeOntap::get_volume_uuid = sub {
        my $u = $uuid_of->(@_);
        return $u && !$n++ ? 'vol-gone' : $u;
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
like($err, qr/\(ONTAP made the volume after all; it is deleted\)\n\z/, 'a reply lost, the volume'
    . ' of the name found first another, gone since: the create\'s, told by its mark');
ok(!$ontap->vol('p1_vm_100_disk_1'), '... deleted');
is($warnings, '', '... nothing to report') or diag($warnings);

# the volume replaced by another of the name (empty) before a rollback that
# knows its UUID: that one left alone, at each step that rolls back
my $replace = sub {
    my $v = $ontap->vol('p1_vm_100_disk_1');
    delete $ontap->{vols}{ $v->{uuid} } if $v;
    $ontap->add_volume('p1_vm_100_disk_1', uuid => 'vol-other', ns => undef);
};
my $replaced_kept = sub {
    my ($what) = @_;
    my $v = $ontap->vol('p1_vm_100_disk_1');
    ok($v && $v->{uuid} eq 'vol-other', "$what, the volume replaced before its rollback: the"
        . ' other left') or diag(join("\n", @{$ontap->{calls}}));
    ok(!grep({ /^delete_volume vol-other\b/ } @{$ontap->{calls}}), '... never deleted');
};
setup();
{
    local $scfg->{snapshot_autodelete} = 1;
    no warnings 'redefine';
    local *FakeOntap::set_volume_snapshot_autodelete = sub {
        my ($self, $uuid) = @_;
        $self->_call('set_volume_snapshot_autodelete', $uuid, 1);
        $replace->();
        die "received interrupt\n";
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
$replaced_kept->('an allocation stopped while its autodelete is set');
setup(no_records => 1);
{
    no warnings 'redefine';
    local *FakeOntap::get_namespace_by_name = sub {
        my ($self, $path) = @_;
        $self->_call('get_namespace_by_name', $path);
        $replace->();
        return undef;
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
like($err, qr/^failed to create namespace p1_vm_100_disk_1: ONTAP does not show it/,
    'an allocation whose namespace ONTAP does not show: fails');
$replaced_kept->('... its namespace not shown');
for my $op (['an allocation', \&alloc], ['a linked clone', \&clone]) {
    my ($what, $run) = @$op;
    setup();
    {
        no warnings 'redefine';
        local *FakeOntap::map_namespace_to_subsystem = sub {
            my ($self, @a) = @_;
            $self->_call('map_namespace_to_subsystem', @a);
            $replace->();
            die "ONTAP API error (500) on POST /api/protocols/nvme/subsystem-maps: internal"
                . " error\n";
        };
        use warnings 'redefine';
        ($r, $err) = $run->();
    }
    $replaced_kept->("$what whose map step fails");
}

# -- creates with no mark --------------------------------------------------------------

# a create an SVM-scoped account could not follow, ONTAP refusing the comment:
# the volume of the name cannot be told, the create fails with nothing
# deleted (it took it by the name before 1.4-7)
setup(svm_scoped => 1, refuse_comment => 1);
($r, $err) = unfollowed('create_volume', 1, \&alloc);
like($err, qr/^\Qstorage 'ontaptest': volume 'p1_vm_100_disk_1' on ONTAP is not shown to be the\E
    \Q one this create asked for (whether it is the create's is not known: the create could not\E
    \Q give it a mark): left alone, nothing deleted.\E/x,
    'a create with no mark an SVM-scoped account could not follow: fails');
ok($ontap->vol('p1_vm_100_disk_1'), '... the volume ONTAP made left');
ok(!$ontap->calls_of('create_namespace') && !$ontap->calls_of('delete_volume'),
    '... nothing made in it or deleted');

# a linked clone whose reply was lost, ONTAP having made it, its namespace
# mapped by another storage's older plugin, which took the clone for its own:
# the clone the create's (its mark), but left alone with that namespace
setup();
{
    no warnings 'redefine';
    my $clone_volume = \&FakeOntap::clone_volume;
    local *FakeOntap::clone_volume = sub {
        my ($self, $new) = @_;
        $clone_volume->(@_);
        $self->vol($new)->{ns}{maps} = ['other'];
        $self->_unsettled('clone_volume', $lost_reply);
        die $lost_reply;
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
$c = $ontap->vol('p1_vm_100_disk_1');
ok($c && $c->{ns} && join(',', @{ $c->{ns}{maps} // [] }) eq 'other', 'a linked clone whose'
    . ' reply was lost, its namespace mapped by another: left alone, mapped as it was');
ok(!grep({ /^(?:unmap|delete_namespace|delete_volume)/ } @{$ontap->{calls}}),
    '... nothing unmapped or deleted');
like($warnings, qr/the namespace inside it is mapped, which the operation rolled back did not do/,
    '... said');

# a step after the namespace is made fails, the namespace replaced meanwhile
# by another's, mapped: the rollback knows its own, and leaves the volume
# alone with that one
my $swap_ns = sub {
    my $v = $ontap->vol('p1_vm_100_disk_1');
    $v->{ns} = { uuid => 'ns-other', name => $v->{ns}{name}, maps => ['other'] } if $v;
};
setup();
{
    no warnings 'redefine';
    local *FakeOntap::map_namespace_to_subsystem = sub {
        my ($self, @a) = @_;
        $self->_call('map_namespace_to_subsystem', @a);
        $swap_ns->();
        die "ONTAP API error (500) on POST /api/protocols/nvme/subsystem-maps: internal error\n";
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
ok(other_ns_intact(), 'an allocation whose map step fails, its namespace replaced by another\'s:'
    . ' that one left, mapped as it was');
is_deeply(touched_other(), [], '... never unmapped or deleted');
for my $op (['an allocation', \&alloc], ['a linked clone', \&clone]) {
    my ($what, $run) = @$op;
    setup();
    {
        no warnings 'redefine';
        local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan = sub {
            $swap_ns->();
            die "received interrupt\n";
        };
        use warnings 'redefine';
        ($r, $err) = $run->();
    }
    ok(other_ns_intact(), "$what cut at its last step, its namespace replaced by another's: that"
        . ' one left, mapped as it was');
    is_deeply(touched_other(), [], '... never unmapped or deleted');
}

# an allocation whose namespace ONTAP does not show, the only one inside
# another's, mapped: left alone with the volume
setup(no_records => 1);
{
    no warnings 'redefine';
    local *FakeOntap::create_namespace = sub {
        my ($self, $vol, $ns) = @_;
        $self->_call('create_namespace', $vol, $ns);
        adopt($self->vol($vol));
        return {};
    };
    local *FakeOntap::get_namespace_by_name = sub {
        my ($self, $path) = @_;
        $self->_call('get_namespace_by_name', $path);
        return undef;
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
like($err, qr/^failed to create namespace p1_vm_100_disk_1: ONTAP does not show it/,
    'an allocation whose namespace ONTAP does not show, another\'s mapped inside: fails');
ok(other_ns_intact(), '... that one left, mapped as it was');
is_deeply(touched_other(), [], '... never unmapped or deleted');

# a linked clone with two namespaces inside (another put its own there, with
# the path a disk of the clone's name would have): none mapped, the clone
# left alone, said
setup();
{
    no warnings 'redefine';
    my $list = \&FakeOntap::list_namespaces;
    local *FakeOntap::list_namespaces = sub {
        my ($self, $pattern) = @_;
        my $nss = $list->(@_);
        my $v = $self->vol('p1_vm_100_disk_1');
        push @$nss, { uuid => 'ns-two', name => '/vol/p1_vm_100_disk_1/p1_vm_100_disk_1',
            location => { volume => { uuid => $v->{uuid}, name => $v->{name} } } }
            if $v && ($pattern // '') eq '/vol/p1_vm_100_disk_1/*';
        return $nss;
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
like($err, qr/\Qmore than one namespace is in clone 'p1_vm_100_disk_1', which ONTAP makes with\E
    \Q one: left alone\E/x, 'a linked clone with two namespaces inside: fails');
ok($ontap->vol('p1_vm_100_disk_1'), '... the clone left');
ok(!grep({ /^(?:map_namespace|unmap|delete_namespace|delete_volume)/ } @{$ontap->{calls}}),
    '... nothing mapped, unmapped or deleted');
like($warnings, qr/a namespace is inside it, which the operation rolled back did not make/,
    '... said by its rollback');

# ... ONTAP showing what the clone carries, not its namespace: the rollback
# tells it by its mark, and deletes it
setup(lag => { get_volume_uuid => 20, list_namespaces => 20, get_namespace_by_name => 20 });
($r, $err) = clone();
like($err, qr/^clone of 'base-900-disk-0' failed: cloned namespace not found/,
    'a linked clone whose volume and namespace lookups lag, not what it carries: fails');
ok(!$ontap->vol('p1_vm_100_disk_1'), '... the clone told by its mark, deleted');
is($warnings, '', '... nothing to report') or diag($warnings);

# -- what the clone's rollback knows of its own --------------------------------------

# a linked clone whose map's reply was lost after ONTAP mapped it: the
# map is the clone's, which its rollback (the CG step failing next) undoes
setup();
$ontap->fail(map_namespace_to_subsystem => "cannot reach ONTAP API at https://10.0.0.2 on POST"
    . " /api/protocols/nvme/subsystem-maps: read timeout (the request may still have reached"
    . " ONTAP: check whether it took effect before retrying)\n", after => 1);
($r, $err) = clone();
like($err, qr/read timeout/, 'a linked clone whose map reply was lost after ONTAP mapped: fails');
ok(!$ontap->vol('p1_vm_100_disk_1'), '... the clone, mapped by its own map, deleted')
    or diag($warnings);

# a linked clone whose CG step fails after its map, the clone's own
# namespace not listed when its rollback looks, another's (made in the clone
# by another storage's older plugin, path /vol/<clone>/<clone>) listed alone:
# the rollback knows the clone's namespace, and leaves that one alone
setup();
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_ensure_cg = sub {
        die "ONTAP API error (500) on POST /api/application/consistency-groups: internal\n";
    };
    my $list = \&FakeOntap::list_namespaces;
    my $n = 0;
    local *FakeOntap::list_namespaces = sub {
        my ($self, $pattern) = @_;
        my $nss = $list->(@_);
        return $nss if ($pattern // '') ne '/vol/p1_vm_100_disk_1/*' || !$n++;
        # the rollback's look: the clone's own not listed, another's listed
        my $v = $self->vol('p1_vm_100_disk_1');
        return [{ uuid => 'ns-other', name => '/vol/p1_vm_100_disk_1/p1_vm_100_disk_1',
            location => { volume => { uuid => $v->{uuid}, name => $v->{name} } } }];
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
like($err, qr/internal/, 'a linked clone whose CG step fails: fails');
ok(!$ontap->calls_of('delete_namespace ns-other'), '... another\'s namespace listed alone'
    . ' in the clone not taken for the clone\'s') or diag(join("\n", @{$ontap->{calls}}));

# a linked clone whose lookups by name lag: it is not looked up by its name
# at all (a read less on a slow array): its namespace's place names it, and
# the volume of that place is read once, by its UUID, for the clone's name
# and mark
setup(lag => { get_volume_uuid => 1, get_volume_identity => 1 });
($r, $err) = clone();
is($err, '', 'a linked clone, its lookups by name lagging: done');
ok(!$ontap->calls_of('get_volume_uuid p1_vm_100_disk_1')
    && !$ontap->calls_of('get_volume_identity p1_vm_100_disk_1'), '... never looked up by name');
is(scalar(my @by_uuid = $ontap->calls_of('get_volume_identity_by_uuid')), 1,
    '... its namespace\'s place read once, by that UUID');

# the rollback of a create that knows its volume's UUID, on an ONTAP
# that names no volume in its namespace records: the volume replaced by
# another of the name holding a namespace mapped nowhere (a new disk being
# made): the name check at the first attempt leaves it alone
setup();
{
    my $mine = $ontap->add_volume('p1_vm_100_disk_1', ns => undef);
    delete $ontap->{vols}{$mine};
    $ontap->add_volume('p1_vm_100_disk_1', uuid => 'vol-other',
        ns => { uuid => 'ns-other', name => '/vol/p1_vm_100_disk_1/p1_vm_100_disk_1' });
    no warnings 'redefine';
    my $list = \&FakeOntap::list_namespaces;
    local *FakeOntap::list_namespaces = sub {
        my $nss = $list->(@_);
        delete $_->{location} for @$nss;
        return $nss;
    };
    use warnings 'redefine';
    local $SIG{__WARN__} = sub { };
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_teardown_volume($ontap, 'p1_vm_100_disk_1',
        undef, undef, { uuid => $mine, unmapped => 1 });
}
ok(!$ontap->calls_of('delete_namespace ns-other'), 'a volume replaced by another of the name'
    . ' (no location in the namespace records): its namespace not deleted')
    or diag(join("\n", @{$ontap->{calls}}));

# -- maps and namespaces another storage's older plugin put there meanwhile ---------

sub calls_matching {
    my ($re) = @_;

    return [grep { $_ =~ $re } @{$ontap->{calls}}];
}

# -- the operation's map refused: another mapped the namespace first --------------
# Another storage of the prefix, with an older plugin, whose create of the name
# ONTAP refused and whose SVM-scoped account could not read the job, took the
# volume for its own and mapped the namespace it found there to its subsystem,
# between the plugin's look at the maps and its own map. ONTAP maps a
# namespace to one subsystem at most: it refuses the plugin's map. The
# operation mapped nothing; the rollback must not unmap the other's map.

for my $op (['linked clone', \&clone], ['allocation', \&alloc]) {
    my ($what, $run) = @$op;
    setup();
    {
        no warnings 'redefine';
        my $map = \&FakeOntap::map_namespace_to_subsystem;
        local *FakeOntap::map_namespace_to_subsystem = sub {
            my ($self, $sub, $ns_uuid) = @_;
            my $ns = $self->_ns_by_uuid($ns_uuid);
            $ns->{maps} = ['other'] if $ns;    # the other storage's map, first
            return $map->(@_);                 # ONTAP refuses this one (409)
        };
        use warnings 'redefine';
        ($r, $err) = $run->();
    }
    like($err, qr/already mapped/, "$what whose map ONTAP refused (another mapped first): fails");
    my $v = $ontap->vol('p1_vm_100_disk_1');
    ok($v && $v->{ns} && join(',', @{ $v->{ns}{maps} // [] }) eq 'other',
        "... the namespace another mapped is left, mapped as it was")
        or diag(join("\n", @{$ontap->{calls}}));
    is_deeply(calls_matching(qr/^(?:unmap_namespace_from_subsystem subsys-other|delete_namespace|delete_volume)\b/),
        [], '... the other\'s map never unmapped, nothing deleted');
}

# -- an allocation whose subsystem lookup fails, another having mapped its
# namespace meanwhile (as above): the operation mapped nothing

setup();
{
    no warnings 'redefine';
    my $get = \&FakeOntap::get_subsystem;
    local *FakeOntap::get_subsystem = sub {
        my ($self) = @_;
        my $v = $self->vol('p1_vm_100_disk_1');
        $v->{ns}{maps} = ['other'] if $v && $v->{ns};
        $self->_call('get_subsystem', $_[1]);
        die "ONTAP API error (503) on GET /api/protocols/nvme/subsystems: busy\n";
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
like($err, qr/^failed to provision namespace p1_vm_100_disk_1: ONTAP API error \(503\)/,
    'an allocation whose subsystem lookup fails before any map: fails');
my $v2 = $ontap->vol('p1_vm_100_disk_1');
ok($v2 && $v2->{ns} && join(',', @{ $v2->{ns}{maps} // [] }) eq 'other',
    '... the namespace another mapped meanwhile is left, mapped as it was')
    or diag(join("\n", @{$ontap->{calls}}));
is_deeply(calls_matching(qr/^unmap_namespace_from_subsystem subsys-other\b/), [],
    '... the other\'s map never unmapped');

# -- an allocation whose namespace create's reply is lost, ONTAP having
# refused it for another's namespace of the path, not mapped yet (the other
# storage maps it right after creating it): the only one inside, mapped
# nowhere, is taken for the operation's and deleted. Its size is not the one
# the allocation asked for.

setup();
{
    no warnings 'redefine';
    local *FakeOntap::create_namespace = sub {
        my ($self, $vol, $ns, $size) = @_;
        $self->_call('create_namespace', $vol, $ns, $size);
        $self->vol($vol)->{ns} = { uuid => 'ns-other', name => "/vol/$vol/$vol",
            space => { size => 64 * 1024 * 1024 * 1024 } };
        my $lost = "cannot reach ONTAP API at https://10.0.0.2 on POST /api/storage/namespaces:"
            . " read timeout (the request may still have reached ONTAP: check whether it took"
            . " effect before retrying)\n";
        $self->_unsettled('create_namespace', $lost);
        die $lost;
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
like($err, qr/^failed to create namespace p1_vm_100_disk_1: cannot reach ONTAP/,
    'an allocation whose namespace create\'s reply was lost, ONTAP refusing it: fails');
my $v3 = $ontap->vol('p1_vm_100_disk_1');
ok($v3 && $v3->{ns} && $v3->{ns}{uuid} eq 'ns-other',
    '... another\'s namespace of the path (64 GiB, not the 1 GiB asked for), unmapped yet, left')
    or diag(join("\n", @{$ontap->{calls}}));
is_deeply(calls_matching(qr/^delete_namespace ns-other\b/), [], '... never deleted');

# -- a linked clone whose own namespace ONTAP does not list yet, while
# another's is listed in it: the namespace an older plugin's allocation made
# in the clone it took for its own volume, with the path of a disk of the
# clone's name (/vol/<clone>/<clone>), where ONTAP's clone namespace has the
# base's name (/vol/<clone>/p1_vm_900_disk_0). The clone must not map it as
# its disk: that namespace is empty, and is the other's VM disk.

setup(lag => { list_namespaces => 1 });
{
    no warnings 'redefine';
    my $list = \&FakeOntap::list_namespaces;
    local *FakeOntap::list_namespaces = sub {
        my ($self, $pattern) = @_;
        my $nss = $list->(@_);
        my $v = $self->vol('p1_vm_100_disk_1');
        push @$nss, { uuid => 'ns-alloc-other', name => '/vol/p1_vm_100_disk_1/p1_vm_100_disk_1',
            location => { volume => { uuid => $v->{uuid}, name => $v->{name} } } }
            if $v && ($pattern // '') eq '/vol/p1_vm_100_disk_1/*';
        return $nss;
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
is_deeply(calls_matching(qr/^map_namespace_to_subsystem \S+ ns-alloc-other\b/), [],
    'a linked clone, its namespace listed late, another\'s listed: that one never mapped as'
    . ' the clone\'s disk') or diag("result: " . ($r // 'undef') . "; error: $err");

# -- a linked clone ONTAP made, whose volume lookups lag (its namespace
# listed), stopped at its last step: the rollback knows the clone's UUID from
# its namespace, takes a name ONTAP does not list yet for no sign it is gone,
# and deletes it once listed

setup(lag => { get_volume_identity => 1, get_volume_uuid => 2 });
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan = sub { die "received interrupt\n" };
    use warnings 'redefine';
    ($r, $err) = clone();
}
is($err, "received interrupt\n", 'a linked clone stopped at its last step, its volume lookups lagging: the abort');
ok(!$ontap->vol('p1_vm_100_disk_1'), '... the clone, its UUID read from its namespace\'s'
    . ' place, deleted once ONTAP lists it') or diag(join("\n", @{$ontap->{calls}}) . $warnings);

# -- an allocation stopped while its autodelete is set (its volume
# holds no namespace of the allocation), the namespace listing failing at both
# attempts: the volume is said left "with its namespace", to be cleaned up

setup();
{
    local $scfg->{snapshot_autodelete} = 1;
    no warnings 'redefine';
    local *FakeOntap::set_volume_snapshot_autodelete = sub { die "received interrupt\n" };
    local *FakeOntap::list_namespaces = sub {
        die "ONTAP API error (503) on GET /api/storage/namespaces: busy\n";
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
unlike($warnings, qr/still exists on ONTAP with its namespace/,
    'an empty volume whose look inside failed: not said left "with its namespace"')
    or diag($warnings);

# -- what the rollback is told, step by step ---------------------------------------------

# an allocation whose map's reply was lost (the map may have taken effect),
# the namespace mapped to another subsystem meanwhile: that map is not the
# allocation's, the volume left alone with it
setup();
{
    no warnings 'redefine';
    local *FakeOntap::map_namespace_to_subsystem = sub {
        my ($self, $sub, $ns_uuid) = @_;
        $self->_call('map_namespace_to_subsystem', $sub, $ns_uuid);
        my $ns = $self->_ns_by_uuid($ns_uuid);
        $ns->{maps} = ['other'] if $ns;
        die "cannot reach ONTAP API at https://10.0.0.2 on POST /api/protocols/nvme/subsystem-maps:"
            . " read timeout (the request may still have reached ONTAP: check whether it took"
            . " effect before retrying)\n";
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
$c = $ontap->vol('p1_vm_100_disk_1');
ok($c && $c->{ns} && join(',', @{ $c->{ns}{maps} // [] }) eq 'other', 'an allocation whose map'
    . ' reply was lost, the namespace mapped to another subsystem: left alone, mapped as it was');
is_deeply(calls_matching(qr/^(?:unmap_namespace_from_subsystem subsys-other|delete_namespace|delete_volume)\b/),
    [], '... nothing unmapped or deleted');

# an allocation whose namespace's create never reached ONTAP (no connection),
# a namespace of the path and size it asks for found inside, mapped nowhere:
# not the allocation's, left alone with the volume
setup();
{
    no warnings 'redefine';
    local *FakeOntap::create_namespace = sub {
        my ($self, $vol, $ns, $size) = @_;
        $self->_call('create_namespace', $vol, $ns, $size);
        $self->vol($vol)->{ns} = { uuid => 'ns-other', name => "/vol/$vol/$ns",
            space => { size => $size } };
        die "cannot reach ONTAP API at https://10.0.0.2 on POST /api/storage/namespaces: Can't"
            . " connect to 10.0.0.2:443 (Connection refused)\n";
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
$c = $ontap->vol('p1_vm_100_disk_1');
ok($c && $c->{ns} && $c->{ns}{uuid} eq 'ns-other', 'an allocation whose namespace create was'
    . ' not sent, a namespace like the one asked for inside: left alone, with the volume');
is_deeply(calls_matching(qr/^(?:delete_namespace|delete_volume)\b/), [], '... nothing deleted');

# the volume of the name replaced by another (no mark of this create) when
# the rollback first looks at it
my $swap_at_look = sub {
    my ($comment) = @_;
    my $identity = \&FakeOntap::get_volume_identity;
    my $swapped = 0;
    return sub {
        my ($self, $name) = @_;
        if (!$swapped++) {
            my $v = $self->vol($name);
            delete $self->{vols}{ $v->{uuid} } if $v;
            $self->add_volume($name, uuid => 'vol-other', ns => undef, comment => $comment);
        }
        return $identity->(@_);
    };
};

# an allocation whose volume ONTAP did not show (its 5 looks), another
# volume of the name there when its rollback looks: that one left alone
setup(lag => { get_volume_identity => 5 });
{
    no warnings 'redefine';
    my $identity = \&FakeOntap::get_volume_identity;
    my $swap = $swap_at_look->('pve-storage-ontap-nvmetcp create 00000000000000bb');
    my $k = 0;
    local *FakeOntap::get_volume_identity = sub { return $k++ < 5 ? $identity->(@_) : $swap->(@_) };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
$c = $ontap->vol('p1_vm_100_disk_1');
ok($c && $c->{uuid} eq 'vol-other', 'an allocation whose volume ONTAP did not show, another'
    . ' volume of the name there: left alone');
ok(!$ontap->calls_of('delete_volume'), '... never deleted');
like($warnings, qr/\Qit carries another comment, where the operation's has its mark '\E$mark_re\Q':\E
    \Q left alone\E/x, '... said');

# a linked clone whose namespace ONTAP did not list in time, its UUID not
# known, another volume of the name there when its rollback looks (no mark
# of this create): that one left alone
setup(lag => { get_volume_uuid => 20, list_namespaces => 20, get_namespace_by_name => 20 });
{
    no warnings 'redefine';
    local *FakeOntap::get_volume_identity = $swap_at_look->(undef);
    use warnings 'redefine';
    ($r, $err) = clone();
}
$c = $ontap->vol('p1_vm_100_disk_1');
ok($c && $c->{uuid} eq 'vol-other', 'a linked clone not shown in time, another volume of the'
    . ' name there: left alone');
ok(!$ontap->calls_of('delete_volume'), '... never deleted');

# a linked clone whose volume lookups by name and by what it carries lag:
# its UUID read from its namespace's place, the rollback after its last step
# deletes it once ONTAP lists it
setup(lag => { get_volume_uuid => 2, get_volume_identity => 3 });
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan = sub {
        die "received interrupt\n";
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
is($err, "received interrupt\n", 'a linked clone stopped at its last step, all its volume'
    . ' lookups lagging: the abort');
ok(!$ontap->vol('p1_vm_100_disk_1'), '... the clone, known by its namespace\'s place, deleted');

# a linked clone whose reply was lost, ONTAP having made it, its own
# namespace not listed yet when the rollback looks, another's (the path of a
# disk of the clone's name, mapped nowhere yet) listed alone: not the
# clone's, which has the base's name, left alone with the clone
setup();
{
    no warnings 'redefine';
    my $clone_volume = \&FakeOntap::clone_volume;
    local *FakeOntap::clone_volume = sub {
        my ($self) = @_;
        $clone_volume->(@_);
        $self->_unsettled('clone_volume', $lost_reply);
        die $lost_reply;
    };
    my $list = \&FakeOntap::list_namespaces;
    local *FakeOntap::list_namespaces = sub {
        my ($self, $pattern) = @_;
        return $list->(@_) if ($pattern // '') ne '/vol/p1_vm_100_disk_1/*';
        $self->_call('list_namespaces', $pattern);
        my $v = $self->vol('p1_vm_100_disk_1');
        return [] if !$v;
        return [{ uuid => 'ns-other', name => '/vol/p1_vm_100_disk_1/p1_vm_100_disk_1',
            location => { volume => { uuid => $v->{uuid}, name => $v->{name} } } }];
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
ok($ontap->vol('p1_vm_100_disk_1'), 'a linked clone whose reply was lost, another\'s namespace'
    . ' listed alone in it, of another name than the base\'s: the clone left alone');
is_deeply(calls_matching(qr/^(?:delete_namespace|delete_volume)\b/), [], '... nothing deleted');

# a map refused for a namespace another mapped first to the same subsystem
# (storages may share one): the operation mapped nothing, that map is left
for my $op (['an allocation', \&alloc], ['a linked clone', \&clone]) {
    my ($what, $run) = @$op;
    setup();
    {
        no warnings 'redefine';
        my $map = \&FakeOntap::map_namespace_to_subsystem;
        local *FakeOntap::map_namespace_to_subsystem = sub {
            my ($self, $sub, $ns_uuid) = @_;
            my $ns = $self->_ns_by_uuid($ns_uuid);
            $ns->{maps} = ['pve'] if $ns;
            return $map->(@_);
        };
        use warnings 'redefine';
        ($r, $err) = $run->();
    }
    like($err, qr/already mapped/, "$what whose map ONTAP refused, another having mapped the"
        . ' namespace to the same subsystem: fails');
    $c = $ontap->vol('p1_vm_100_disk_1');
    ok($c && $c->{ns} && join(',', @{ $c->{ns}{maps} // [] }) eq 'pve', '... that map left');
    is_deeply(calls_matching(qr/^(?:unmap_namespace_from_subsystem|delete_namespace|delete_volume)\b/),
        [], '... nothing unmapped or deleted');
}

# -- comments and deletes ONTAP shows late, the base's name unread -------------------

# what the volume carries listed a little after the volume (the code's own model,
# see _create_volume_doubt and _undo_volume_create): the first read of each
# volume's identity shows no comment yet
my $id_orig = FakeOntap->can('get_volume_identity');
sub comment_lag {
    my %seen;
    no warnings 'redefine';
    *FakeOntap::get_volume_identity = sub {
        my $r = $id_orig->(@_);
        return $r if !$r;
        return { %$r, comment => undef } if !$seen{ $r->{uuid} }++;
        return $r;
    };
}
sub no_comment_lag {
    no warnings 'redefine';
    *FakeOntap::get_volume_identity = $id_orig if $id_orig;
}

# an allocation whose followed create ONTAP lists only after the 5 lookups,
# and whose comment shows one read later than the volume
setup(lag => { get_volume_identity => 5 });
comment_lag();
($r, $err) = alloc();
no_comment_lag();
ok(!$ontap->vol('p1_vm_100_disk_1'), 'the volume ONTAP said it made, listed late, is deleted')
    or diag(join("\n", @{$ontap->{calls}}));
unlike($warnings, qr/where the operation's has its mark/, '... not said left for its mark');

# a linked clone whose clone UUID and namespace lookups miss (lag), and
# whose comment shows one read later than the volume
setup(lag => { get_volume_uuid => 2, list_namespaces => 5 });
comment_lag();
($r, $err) = clone();
no_comment_lag();
ok(!$ontap->vol('p1_vm_100_disk_1'), 'the clone ONTAP said it made is deleted')
    or diag(join("\n", @{$ontap->{calls}}));
unlike($warnings, qr/where the operation's has its mark/, '... not said left for its mark');

# a rollback whose volume DELETE's reply is lost after ONTAP deleted it
# (the client's online PATCH not telling 'gone'): the volume is gone
setup();
$ontap->fail(map_namespace_to_subsystem => "ONTAP API error (400) on POST"
    . " /api/protocols/nvme/subsystem-maps: invalid (code 1)\n");
$ontap->fail(delete_volume => "cannot reach ONTAP API at https://10.0.0.2 on DELETE"
    . " /api/storage/volumes/x: connection lost while reading the reply: reset\n", after => 1);
($r, $err) = alloc();
ok(!$ontap->vol('p1_vm_100_disk_1'), 'the volume is gone');
unlike($warnings, qr/could not be verified/, 'not said to be possibly left');

# the same with the DELETE's job not over when the wait for it was (a
# slow array), ONTAP finishing it right after
setup();
$ontap->fail(map_namespace_to_subsystem => "ONTAP API error (400) on POST"
    . " /api/protocols/nvme/subsystem-maps: invalid (code 1)\n");
$ontap->fail(delete_volume => "ONTAP job j-9 (DELETE /api/storage/volumes/x) timed out: still"
    . " 'running' after waiting 4s; ONTAP may still complete it\n", after => 1);
($r, $err) = alloc();
ok(!$ontap->vol('p1_vm_100_disk_1'), 'the volume is gone');
unlike($warnings, qr/could not be verified/, 'not said to be possibly left');

# a linked clone whose base namespace listing fails once (the leaf not
# read), its own namespace listed late while another's (an older plugin's
# allocation, path /vol/<clone>/<clone>) is listed: that one never mapped as the clone's disk: the clone fails
setup(lag => { list_namespaces => 1 });
{
    no warnings 'redefine';
    my $list = \&FakeOntap::list_namespaces;
    my $base_failed = 0;
    local *FakeOntap::list_namespaces = sub {
        my ($self, $pattern) = @_;
        if (($pattern // '') eq '/vol/p1_base_900_disk_0/*' && !$base_failed++) {
            $self->_call('list_namespaces', $pattern);
            die "ONTAP API error (503) on GET /api/storage/namespaces at https://10.0.0.2: busy\n";
        }
        my $nss = $list->(@_);
        my $v = $self->vol('p1_vm_100_disk_1');
        push @$nss, { uuid => 'ns-alloc-other', name => '/vol/p1_vm_100_disk_1/p1_vm_100_disk_1',
            location => { volume => { uuid => $v->{uuid}, name => $v->{name} } } }
            if $v && ($pattern // '') eq '/vol/p1_vm_100_disk_1/*';
        return $nss;
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
ok(!grep({ /^map_namespace_to_subsystem \S+ ns-alloc-other\b/ } @{$ontap->{calls}}),
    'another\'s namespace in the clone never mapped as the clone\'s disk (base listing failed)')
    or diag(join("\n", @{$ontap->{calls}}));
like($err, qr/\Qthe namespace of clone 'p1_vm_100_disk_1' cannot be told from another's there\E
    \Q (its base's name could not be read): left alone\E/x, '... the clone fails, saying why');

# a reply lost, the volume of the name found with no comment yet, the read
# after failing: what was found stays found, not told, left alone, said so
setup();
{
    no warnings 'redefine';
    my $create = \&FakeOntap::create_volume;
    local *FakeOntap::create_volume = sub {
        my ($self) = @_;
        $create->(@_);
        $self->_unsettled('create_volume', $lost_reply);
        die $lost_reply;
    };
    my $identity = \&FakeOntap::get_volume_identity;
    my $n = 0;
    local *FakeOntap::get_volume_identity = sub {
        my $id = $identity->(@_);
        die "ONTAP API error (503) on GET /api/storage/volumes: service unavailable\n" if $n++;
        return $id && { %$id, comment => undef };
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
ok($ontap->vol('p1_vm_100_disk_1'), 'a reply lost, the volume found with no comment, the read'
    . ' after failing: left alone');
like($warnings, qr/\Qis not shown to be the one this create asked for (whether it is the create's\E
    \Q is not known: it carries no comment yet\E/x, '... said found, not told')
    or diag($warnings);

# a linked clone whose reply was lost, ONTAP having made it, its base's
# namespace name not readable, the only namespace listed in it another's
# with the path of a disk of the clone's name (mapped nowhere yet): not the
# clone's, left alone with the clone
setup();
{
    no warnings 'redefine';
    my $clone_volume = \&FakeOntap::clone_volume;
    local *FakeOntap::clone_volume = sub {
        my ($self) = @_;
        $clone_volume->(@_);
        $self->_unsettled('clone_volume', $lost_reply);
        die $lost_reply;
    };
    my $list = \&FakeOntap::list_namespaces;
    local *FakeOntap::list_namespaces = sub {
        my ($self, $pattern) = @_;
        $pattern //= '';
        if ($pattern eq '/vol/p1_base_900_disk_0/*') {
            $self->_call('list_namespaces', $pattern);
            die "ONTAP API error (503) on GET /api/storage/namespaces: busy\n";
        }
        return $list->(@_) if $pattern ne '/vol/p1_vm_100_disk_1/*';
        $self->_call('list_namespaces', $pattern);
        my $v = $self->vol('p1_vm_100_disk_1');
        return [] if !$v;
        return [{ uuid => 'ns-other', name => '/vol/p1_vm_100_disk_1/p1_vm_100_disk_1',
            location => { volume => { uuid => $v->{uuid}, name => $v->{name} } } }];
    };
    use warnings 'redefine';
    ($r, $err) = clone();
}
ok($ontap->vol('p1_vm_100_disk_1'), 'a linked clone whose reply was lost, its base\'s namespace'
    . ' name not readable, another\'s of the clone\'s own path alone in it: the clone left alone');
is_deeply(calls_matching(qr/^(?:delete_namespace|delete_volume)\b/), [], '... nothing deleted');

# the task stopped while an allocation's namespace is made, or looked for:
# the abort, as it is, once the volume is rolled back
for my $c (['made', 'create_namespace'], ['looked for', 'get_namespace_by_name']) {
    my ($what, $method) = @$c;
    setup($method eq 'create_namespace' ? () : (no_records => 1));
    $ontap->fail($method => "received interrupt\n");
    ($r, $err) = alloc();
    is($err, "received interrupt\n", "an allocation stopped while its namespace is $what: the"
        . ' abort, as it is');
    ok(!$ontap->vol('p1_vm_100_disk_1'), '... after its volume is rolled back');
}

# a volume delete that did not take effect (its reply lost, the client
# having put the volume back online; or never sent, no connection), ONTAP
# missing the volume once in the lookup after it: not taken for gone, the
# volume deleted by the second attempt
for my $c (
    ['its reply lost, the volume put back online',
        "cannot reach ONTAP API at https://10.0.0.2 on DELETE /api/storage/volumes/x: connection"
        . " lost while reading the reply: reset\n", 'online'],
    ['never sent (no connection)',
        "cannot reach ONTAP API at https://10.0.0.2 on DELETE /api/storage/volumes/x: Can't"
        . " connect to 10.0.0.2:443 (Connection refused)\n", undef],
) {
    my ($what, $derr, $left) = @$c;
    setup();
    $ontap->fail(map_namespace_to_subsystem => "ONTAP API error (400) on POST"
        . " /api/protocols/nvme/subsystem-maps: invalid (code 1)\n");
    {
        no warnings 'redefine';
        my $delete = \&FakeOntap::delete_volume;
        my $n = 0;
        local *FakeOntap::delete_volume = sub {
            my ($self, $uuid) = @_;
            return $delete->(@_) if $n++;
            $self->_call('delete_volume', $uuid, 1);
            $self->{delete_left} = $left;
            die $derr;
        };
        my $uuid_of = \&FakeOntap::get_volume_uuid;
        my $missed = 0;
        local *FakeOntap::get_volume_uuid = sub {
            my ($self) = @_;
            my $u = $uuid_of->(@_);
            my @calls = @{$self->{calls}};
            return undef if @calls >= 2 && $calls[-2] =~ /^delete_volume / && !$missed++;
            return $u;
        };
        use warnings 'redefine';
        ($r, $err) = alloc();
    }
    ok(!$ontap->vol('p1_vm_100_disk_1'), "a rollback whose volume delete was $what, the volume"
        . ' missed once after it: deleted by the second attempt')
        or diag(join("\n", @{$ontap->{calls}}) . "\n$warnings");
}

# a create an SVM-scoped account could not follow, what its volume carries
# shown without comment at the lookup, with the mark at the read after: the
# create's, used
setup(svm_scoped => 1);
{
    no warnings 'redefine';
    my $identity = \&FakeOntap::get_volume_identity;
    my $n = 0;
    local *FakeOntap::get_volume_identity = sub {
        my $id = $identity->(@_);
        return $id && !$n++ ? { %$id, comment => undef } : $id;
    };
    use warnings 'redefine';
    ($r, $err) = unfollowed('create_volume', 1, \&alloc);
}
is($err, '', 'a create that could not be followed, its comment shown a read late: done');
is(scalar(my @reads = $ontap->calls_of('get_volume_identity')), 2, '... read again once');

# an allocation whose volume ONTAP did not show, its rollback unable to read
# what the volume of the name carries: not said to be the allocation's left
setup();
{
    no warnings 'redefine';
    my $k = 0;
    local *FakeOntap::get_volume_identity = sub {
        my ($self, $name) = @_;
        $self->_call('get_volume_identity', $name);
        # the allocation's 5 looks: not shown yet
        return undef if $k++ < 5;
        die "ONTAP API error (503) on GET /api/storage/volumes: service unavailable\n";
    };
    use warnings 'redefine';
    ($r, $err) = alloc();
}
ok($ontap->vol('p1_vm_100_disk_1'), 'an allocation not shown in time, what the volume of the'
    . ' name carries not readable: left alone');
like($warnings, qr/^\Qrollback of volume 'p1_vm_100_disk_1': the volume of the name was not told\E
    \Q by the operation's mark '\E$mark_re\Q': left alone - check on ONTAP whose it is\E$/mx,
    '... said not told, not left as the allocation\'s') or diag($warnings);
unlike($warnings, qr/incomplete|could not be verified/, '... nor said incomplete');

done_testing();
