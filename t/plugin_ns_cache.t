#!/usr/bin/perl

# A volume name can come to name another namespace while both live on: a
# disk reassigned to another VM is a renamed volume whose namespace keeps
# its UUID and its map, and a new disk of the old name gets a namespace of
# its own. A process that resolved the old name before must not hand out the
# reassigned disk: activate_volume always resolves the name again (by name
# in-band while the management API is down), path() trusts only what this
# very process resolved a moment ago, and a task forked from a process never
# trusts its parent's entries. sysfs is a tree in a temporary directory,
# ONTAP a stand-in for the namespace lookup; nothing touches a device.

use strict;
use warnings;

our $NOW;
BEGIN {
    *CORE::GLOBAL::time = sub () { return $main::NOW // CORE::time() };
}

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

use NoPmxcfs;

package FakeNsApi {
    sub with_timeout { return $_[2]->() }
    sub with_deadline { return $_[2]->() }
}

my $P = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $U1 = '0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0'; # the disk reassigned to VM 200
my $U2 = '11111111-2222-3333-4444-555555555555'; # the new disk of VM 100

my $tmp = File::Temp::tempdir(CLEANUP => 1);
my $sys = "$tmp/sys";
$PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = $sys;
$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$tmp/run";
for (['nvme0n1', $U1], ['nvme0n2', $U2]) {
    make_path("$sys/class/block/$_->[0]");
    PVE::Tools::file_set_contents("$sys/class/block/$_->[0]/uuid", "$_->[1]\n");
}

my $ns = sub {
    my ($vol, $uuid) = @_;
    return { uuid => $uuid, name => "/vol/$vol/$vol", status => { state => 'online' } };
};
my (%ontap, @lookups, @inband);
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { bless {}, 'FakeNsApi' };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_find_ns_for_volume = sub {
    push @lookups, $_[1];
    return $ontap{ $_[1] };
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_find_dev_inband = sub {
    my (undef, undef, $vol) = @_;
    push @inband, $vol;
    return $vol eq 'vm_100_disk_0' ? '/dev/nvme0n2' : '/dev/nvme0n1';
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_find_dev_by_ontapdevices = sub { undef };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_ensure_connected = sub { () };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_connect_opts = sub { {} };
use warnings 'redefine';

my $scfg = { type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve' };

# path() warns about a volume it has no device for
my @warnings;
$SIG{__WARN__} = sub { push @warnings, $_[0] };

# vm-100-disk-0 resolved by this process (namespace U1), then, elsewhere,
# reassigned to VM 200 and a new vm-100-disk-0 created (namespace U2)
sub resolved_then_reassigned {
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_invalidate_api_cache('st1');
    $NOW = ($NOW // 1_800_000_000) + 3600;
    %ontap = (vm_100_disk_0 => $ns->('vm_100_disk_0', $U1));
    is(scalar($P->path($scfg, 'vm-100-disk-0', 'st1')), '/dev/nvme0n1', 'resolved: U1');
    %ontap = (
        vm_200_disk_0 => $ns->('vm_200_disk_0', $U1),
        vm_100_disk_0 => $ns->('vm_100_disk_0', $U2),
    );
    (@lookups, @inband) = ();
}

sub activate {
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    my $ok = eval { $P->activate_volume('st1', $scfg, 'vm-100-disk-0', undef, {}) };
    return $@ // '';
}

# -- activation resolves the name again --------------------------------------------

resolved_then_reassigned();
$NOW += 5;
is(activate(), '', 'reassigned, then activated');
is_deeply(\@lookups, ['vm_100_disk_0'], '... the name resolved again on ONTAP');
is(scalar($P->path($scfg, 'vm-100-disk-0', 'st1')), '/dev/nvme0n2',
    '... path() then answers with the new disk, U2');
is_deeply(\@lookups, ['vm_100_disk_0'], '... from what activation found');

resolved_then_reassigned();
%ontap = (vm_200_disk_0 => $ns->('vm_200_disk_0', $U1));
like(activate(), qr/^namespace not found in volume 'vm_100_disk_0'$/,
    'reassigned, no new disk: activation fails, never hands out U1');
@warnings = ();
like(scalar($P->path($scfg, 'vm-100-disk-0', 'st1')), qr{^/dev/ontapnvme-unavailable/},
    '... and path() has no device for it either');
like($warnings[0] // '', qr/has no device on this node \(namespace not found in volume/,
    '... saying so');

resolved_then_reassigned();
$ontap{vm_100_disk_0}{status}{state} = 'offline';
like(activate(), qr/^namespace '\/vol\/vm_100_disk_0\/vm_100_disk_0' is offline on ONTAP/,
    'reassigned, the new disk offline: activation says so');
isnt(scalar($P->path($scfg, 'vm-100-disk-0', 'st1')), '/dev/nvme0n1', '... path() never U1');

# -- a volume this process restored ---------------------------------------------------

# A rollback sees the disk's namespace online again after the restore and
# notes it: the VM it then starts is activated without asking ONTAP, which
# can be slow to answer right after a restore
my $await = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_await_restored_namespace;
PVE::Storage::Custom::OntapNvmeTcpPlugin::_invalidate_api_cache('st1');
$NOW += 3600;
%ontap = (vm_100_disk_0 => $ns->('vm_100_disk_0', $U2));
(@lookups, @inband, @warnings) = ();
$await->('st1', bless({}, 'FakeNsApi'), 'vm_100_disk_0', 'st1:vm-100-disk-0', 100);
is_deeply(\@lookups, ['vm_100_disk_0'], 'restored: its namespace looked up, online');
@lookups = ();
$NOW += 240;
is(activate(), '', '... activated four minutes later');
is_deeply(\@lookups, [], '... without asking ONTAP again');
is(scalar($P->path($scfg, 'vm-100-disk-0', 'st1')), '/dev/nvme0n2', '... path(): its device');
is_deeply([@lookups, @inband, @warnings], [], '... from sysfs, nothing else');
$NOW += 61;
is(activate(), '', '... five minutes after the restore');
is_deeply(\@lookups, ['vm_100_disk_0'], '... the name is resolved again');

# offline when the wait is over: said, and nothing noted for the activation
PVE::Storage::Custom::OntapNvmeTcpPlugin::_invalidate_api_cache('st1');
$NOW += 3600;
$ontap{vm_100_disk_0}{status}{state} = 'offline';
(@lookups, @warnings) = ();
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { $NOW += $_[0] };
    $await->('st1', bless({}, 'FakeNsApi'), 'vm_100_disk_0', 'st1:vm-100-disk-0', 100);
}
is(scalar(@lookups), 60, 'restored, its namespace offline: looked up every 2 s for 120 s');
like($warnings[0] // '', qr/^\Q'st1:vm-100-disk-0' is restored, but its namespace is still\E
    \Q offline on ONTAP 120 s later: a VM started on it now may not find its disk\E$/x,
    '... then said');
@lookups = ();
like(activate(), qr/^namespace '\/vol\/vm_100_disk_0\/vm_100_disk_0' is offline on ONTAP/,
    '... and the activation asks ONTAP, which says it is offline');
is_deeply(\@lookups, ['vm_100_disk_0'], '... by a lookup of its own');

# a lookup that fails is tried again, and what it failed with is said
PVE::Storage::Custom::OntapNvmeTcpPlugin::_invalidate_api_cache('st1');
$NOW += 3600;
(@lookups, @warnings) = ();
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { $NOW += $_[0] };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_find_ns_for_volume = sub {
        push @lookups, $_[1];
        die "cannot reach ONTAP API at https://10.0.0.2 on GET /api/storage/namespaces:"
            . " read timeout\n";
    };
    $await->('st1', bless({}, 'FakeNsApi'), 'vm_100_disk_0', 'st1:vm-100-disk-0', 100);
}
is(scalar(@lookups), 60, 'restored, the lookups unanswered: made for 120 s');
like($warnings[0] // '', qr/^\Q'st1:vm-100-disk-0' is restored, but its namespace could not be\E
    \Q looked up (cannot reach ONTAP API at https:\/\/10.0.0.2 on GET\E
    \Q \/api\/storage\/namespaces: read timeout) 120 s later: a VM started\E/x, '... then said');
$ontap{vm_100_disk_0}{status}{state} = 'online';

# ONTAP's refusal of the lookup (the account, its role) would only be given
# again: said at once
PVE::Storage::Custom::OntapNvmeTcpPlugin::_invalidate_api_cache('st1');
$NOW += 3600;
(@lookups, @warnings) = ();
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { $NOW += $_[0] };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_find_ns_for_volume = sub {
        push @lookups, $_[1];
        die "ONTAP API error (403) on GET /api/storage/namespaces at https://10.0.0.2: not"
            . " authorized (code 6)\n";
    };
    $await->('st1', bless({}, 'FakeNsApi'), 'vm_100_disk_0', 'st1:vm-100-disk-0', 100);
}
is(scalar(@lookups), 1, 'restored, the lookup refused: not made again');
like($warnings[0] // '', qr/could not be looked up \(ONTAP API error \(403\)/, '... said');

# an abort of the task ends the wait at once, with its own error
PVE::Storage::Custom::OntapNvmeTcpPlugin::_invalidate_api_cache('st1');
(@lookups, @warnings) = ();
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { $NOW += $_[0] };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_find_ns_for_volume = sub {
        push @lookups, $_[1];
        die "received interrupt\n";
    };
    my $ok = eval {
        $await->('st1', bless({}, 'FakeNsApi'), 'vm_100_disk_0', 'st1:vm-100-disk-0', 100);
        1;
    };
    is($ok ? '' : $@, "received interrupt\n", 'aborted while waiting: the abort dies');
}
is_deeply([scalar(@lookups), scalar(@warnings)], [1, 0], '... at once, without a word');

# A VM of several disks: PVE starts it once all of them are rolled back. The
# note of each disk counts from the last one the rollback waited for, only
# among the disks of that VM.
my $wait_for = sub {
    my ($vol, $vmid) = @_;
    $await->('st1', bless({}, 'FakeNsApi'), $vol, "st1:$vol", $vmid);
};
PVE::Storage::Custom::OntapNvmeTcpPlugin::_invalidate_api_cache('st1');
$NOW += 3600;
%ontap = (
    vm_100_disk_0 => $ns->('vm_100_disk_0', $U2),
    vm_100_disk_1 => $ns->('vm_100_disk_1', $U1),
    vm_200_disk_0 => $ns->('vm_200_disk_0', $U1),
);
$wait_for->('vm_200_disk_0', 200);
$wait_for->('vm_100_disk_0', 100);
$NOW += 290;
$wait_for->('vm_100_disk_1', 100);
(@lookups, @warnings) = ();
$NOW += 250;
is(activate(), '', 'disk 0 of VM 100, restored 540 s ago, 250 s after its last disk: activated');
is_deeply(\@lookups, [], '... without asking ONTAP again');
my $other = eval { $P->activate_volume('st1', $scfg, 'vm-200-disk-0', undef, {}); 1 };
ok($other, 'the disk of VM 200, restored 540 s ago: activated') or diag($@);
is_deeply(\@lookups, ['vm_200_disk_0'], '... its name resolved again: another VM\'s disks do'
    . ' not count');
@lookups = ();
$NOW += 60;
is(activate(), '', 'disk 0 of VM 100, 310 s after the last disk');
is_deeply(\@lookups, ['vm_100_disk_0'], '... the name is resolved again');

# -- while the management API does not answer: by name, in-band --------------------

resolved_then_reassigned();
PVE::Storage::Custom::OntapNvmeTcpPlugin::_mark_api_down($scfg, 'st1');
is(activate(), '', 'API down: activated');
is_deeply(\@inband, ['vm_100_disk_0'], '... found in-band by name, not from the cache');
is_deeply(\@lookups, [], '... without REST');

# -- path() alone: what this process resolved a moment ago ---------------------------

resolved_then_reassigned();
$NOW += 59;
is(scalar($P->path($scfg, 'vm-100-disk-0', 'st1')), '/dev/nvme0n1',
    'path() within a minute of the lookup: from the cache');
is_deeply(\@lookups, [], '... no lookup');
$NOW += 1;
is(scalar($P->path($scfg, 'vm-100-disk-0', 'st1')), '/dev/nvme0n2',
    '... after a minute: resolved again, U2');
is_deeply(\@lookups, ['vm_100_disk_0'], '... by a lookup');

# -- a task forked from a process that resolved the name -----------------------------

sub in_child {
    my ($code) = @_;

    pipe(my $r, my $w) or die "pipe: $!\n";
    my $pid = fork() // die "fork: $!\n";
    if (!$pid) {
        close($r);
        my $res = eval { $code->() } // "died: $@";
        print $w $res;
        close($w);
        POSIX::_exit(0);
    }
    close($w);
    my $res = do { local $/; <$r> };
    waitpid($pid, 0);

    return $res;
}

resolved_then_reassigned();
my $res = in_child(sub {
    my $dev = $P->path($scfg, 'vm-100-disk-0', 'st1');
    return "$dev " . join(',', @lookups);
});
is($res, '/dev/nvme0n2 vm_100_disk_0',
    'forked task, path() at once: never the parent\'s entry, the name resolved again');

resolved_then_reassigned();
$res = in_child(sub {
    my $err = activate();
    my $dev = $P->path($scfg, 'vm-100-disk-0', 'st1');
    return "$err$dev " . join(',', @lookups);
});
is($res, '/dev/nvme0n2 vm_100_disk_0', 'forked task, activation then path(): U2, one lookup');

resolved_then_reassigned();
is(scalar($P->path($scfg, 'vm-100-disk-0', 'st1')), '/dev/nvme0n1',
    'the parent itself, a moment after its own lookup: still from its cache (no I/O on it)');

done_testing();
