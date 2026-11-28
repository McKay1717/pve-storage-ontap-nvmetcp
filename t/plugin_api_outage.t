#!/usr/bin/perl

# VMs start while ONTAP's management API is down, on a node connected to the
# storage's subsystem: check_connection keeps the storage online only then,
# activation, activate_volume and status() send no REST request while the
# API is known down, and path() finds the device in-band ('nvme netapp
# ontapdevices': SVM and namespace path) with every check a wrong match would
# need to pass: SVM, volume, subsystem (a single one, or the NQN a check
# recorded) and a single namespace. A refusal by ONTAP (4xx) is never taken
# for an outage. sysfs is a tree in a temporary directory; the REST client
# and nvme-cli are stand-ins; nothing touches ONTAP, a device or /run.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use File::Path qw(make_path);
use File::Temp ();
use Test::More;

our $NOW;
BEGIN {
    *CORE::GLOBAL::time = sub () { return $main::NOW // CORE::time() };
}

BEGIN {
    eval {
        require PVE::Storage;
        require PVE::Storage::Custom::OntapNvmeTcpPlugin;
        1;
    } or plan skip_all => 'needs PVE::Storage and the PVE modules it loads (a PVE node)';
}

use NoPmxcfs;

package FakeOutageApi {
    # @deadlines: the seconds each with_deadline was given
    our ($alive, $why, @rest, %fail, $ns, @deadlines);

    sub new { return bless {}, shift }
    sub probe { return $alive }
    sub probe_error { return $alive ? undef : $why }
    sub with_timeout { return $_[2]->() }
    sub with_deadline { push @deadlines, $_[1]; return $_[2]->() }

    # $fail{<call>}: the error every such call dies with, or (an array
    # reference) the errors of the first ones, undef for one that answers
    sub _rest {
        my ($what) = @_;
        push @rest, $what;
        my $f = $fail{$what};
        $f = shift(@$f) if ref($f);
        die $f if $f;
    }

    sub get_subsystem {
        _rest('get_subsystem');
        return { uuid => 's-1', name => 'pve', target_nqn => $main::NQN_A };
    }
    sub get_subsystem_host { _rest('get_subsystem_host'); return { nqn => 'nqn.host1' } }
    sub get_namespace_by_name { _rest('get_namespace_by_name'); return $ns }
    sub list_namespaces { _rest('list_namespaces'); return [] }
    sub list_volume_autosize { _rest('list_volume_autosize'); return [] }
    sub get_aggregate_space {
        _rest('get_aggregate_space');
        return { total => 10, free => 4, used => 6 };
    }
    sub get_nvme_lifs { _rest('get_nvme_lifs'); return [{ ip => '10.1.0.1' }] }
}

my $P = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
our $NQN_A = 'nqn.1992-08.com.netapp:sn.aaa:subsystem.pve';
my $NQN_B = 'nqn.1992-08.com.netapp:sn.bbb:subsystem.pve';

my $tmp = File::Temp::tempdir(CLEANUP => 1);
my $sys = "$tmp/sys";
$PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = $sys;
$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$tmp/run";

sub put {
    my ($file, $value) = @_;

    (my $dir = $file) =~ s{/[^/]+\z}{};
    make_path($dir);
    PVE::Tools::file_set_contents($file, "$value\n");
}

sub ctrl {
    my ($name, %attr) = @_;

    put("$sys/class/nvme/$name/$_", $attr{$_}) for keys %attr;
}

sub blockdev {
    my ($name, $uuid, $nqn) = @_;

    put("$sys/class/block/$name/uuid", $uuid);
    put("$sys/class/block/$name/device/subsysnqn", $nqn);
}

my %U = map { $_ => sprintf('%08d-1111-2222-3333-444444444444', $_) } 1 .. 9;

ctrl('nvme0', transport => 'tcp', state => 'live', subsysnqn => $NQN_A,
    address => 'traddr=10.1.0.1,trsvcid=4420');
ctrl('nvme1', transport => 'tcp', state => 'connecting', subsysnqn => $NQN_A,
    address => 'traddr=10.1.0.2,trsvcid=4420');
ctrl('nvme2', transport => 'pcie', state => 'live', subsysnqn => 'nqn.local:subsystem.pve');
ctrl('nvme3', transport => 'tcp', state => 'live',
    subsysnqn => 'nqn.1992-08.com.netapp:sn.ccc:subsystem.other');
blockdev('nvme0n1', $U{1}, $NQN_A);
blockdev('nvme0n2', $U{2}, $NQN_A);
blockdev('nvme3n1', $U{3}, 'nqn.1992-08.com.netapp:sn.ccc:subsystem.other');

# what 'nvme netapp ontapdevices' prints ($ontapdevices), or why it printed
# nothing usable ($cmd_why, as _run_json_cmd says it), and the seconds it got
my (@cmds, @probes, $ontapdevices, $cmd_why, @cmd_secs, $api_built);
my $api = FakeOutageApi->new();
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { $api_built++; return $api };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_cli_installed = sub { 1 };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { 'nqn.host1' };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_auth = sub { {} };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_stranded_objects = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_warn_prefix_collisions = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub {
    my ($cmd, %o) = @_;
    push @cmds, join(' ', @$cmd);
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_portal_reachable = sub {
    push @probes, $_[0];
    return 0;
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_run_json_cmd = sub {
    my ($cmd, $timeout, $why) = @_;
    push @cmds, join(' ', @$cmd);
    push @cmd_secs, $timeout;
    $$why = $cmd_why if ref($why) && !defined($ontapdevices);
    return $ontapdevices;
};
use warnings 'redefine';

my $scfg = {
    type => 'ontapnvme', mgmt_ip => '10.0.0.1', vserver => 'svm1', subsystem => 'pve',
    username => 'pve', aggregate => 'aggr1',
};

sub reset_state {
    (@cmds, @probes, @FakeOutageApi::rest) = ();
    %FakeOutageApi::fail = ();
    $api_built = 0;
}

sub with_warnings {
    my ($code) = @_;

    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    my @res = eval { $code->() };
    return ($@, join('', @warnings), @res);
}

sub fresh {
    my ($id) = @_;

    PVE::Storage::Custom::OntapNvmeTcpPlugin::_invalidate_api_cache($id);
    reset_state();
}

# -- check_connection ---------------------------------------------------------

fresh('st1');
$FakeOutageApi::alive = 1;
is($P->check_connection('st1', $scfg), 1, 'API answers: online');
my ($err) = with_warnings(sub { $P->status('st1', $scfg) });
ok(!$err, '... status asks ONTAP') or diag($err);
ok(grep({ $_ eq 'get_aggregate_space' } @FakeOutageApi::rest), '... for the space');

fresh('st2');
$FakeOutageApi::alive = 0;
$FakeOutageApi::why = "Can't connect to 10.0.0.1:443 (Connection refused)";
my ($e, $warn, $online) = with_warnings(sub {
    $P->check_connection('st2', { %$scfg, subsystem => 'other2' })
});
is($online, 0, 'API down, no connection to the subsystem: offline');
is($warn, '', '... silently (PVE says it is not online)');

my $sc;
($e, $warn, $sc) = with_warnings(sub { $P->check_connection('st2', $scfg) });
is($sc, 1, 'API down, live connection to the subsystem: online');
like($warn, qr/^\Qstorage 'st2': the ONTAP management API at 10.0.0.1 does not answer\E
    \Q (Can't connect to 10.0.0.1:443 (Connection refused)); this node keeps using its live\E
    \Q NVMe\/TCP connections to subsystem 'pve': VMs keep running and can start\E/x,
    '... said why and what still works');
($e, $warn) = with_warnings(sub { $P->check_connection('st2', $scfg) });
is($warn, '', '... once per outage');

fresh('st3');
my ($c, $w, $r) = with_warnings(sub {
    $P->check_connection('st3', { %$scfg, subsystem => 'pv' })
});
is($r, 0, 'subsystem name is matched whole (pv is not pve)');

# only a live NVMe/TCP controller counts: nvme1 is connecting, nvme2 is PCIe
put("$sys/class/nvme/nvme0/state", 'resetting');
fresh('st3');
(undef, undef, $r) = with_warnings(sub { $P->check_connection('st3', $scfg) });
is($r, 0, 'no live NVMe/TCP controller: offline');
put("$sys/class/nvme/nvme0/state", 'live');

# a check recorded the subsystem's NQN: only that one counts
fresh('st4');
my $digest = PVE::Storage::Custom::OntapNvmeTcpPlugin::_activation_digest(
    $scfg, 'st4', 'nqn.host1');
make_path("$tmp/run");
PVE::Tools::file_set_contents("$tmp/run/st4", "$digest 1000 $NQN_B\n");
(undef, undef, $r) = with_warnings(sub { $P->check_connection('st4', $scfg) });
is($r, 0, 'recorded NQN not connected: offline, however old the record');
PVE::Tools::file_set_contents("$tmp/run/st4", "$digest 1000 $NQN_A\n");
(undef, undef, $r) = with_warnings(sub { $P->check_connection('st4', $scfg) });
is($r, 1, 'recorded NQN connected: online');

# -- nothing waits for ONTAP while it is known down ----------------------------

reset_state();
($err) = with_warnings(sub { $P->activate_storage('st2', $scfg, {}) });
ok(!$err, 'activate_storage') or diag($err);
is($api_built, 0, '... builds no API client');
is_deeply(\@FakeOutageApi::rest, [], '... sends no REST request');
is_deeply(\@cmds, [], '... no portal known: relies on the live connection');

reset_state();
($err) = with_warnings(sub {
    $P->activate_storage('st2', { %$scfg, ontap_portal => '10.1.0.1' }, {})
});
ok(!$err, 'with a configured portal') or diag($err);
is_deeply([@cmds, @probes], [], '... connected to it (sysfs): nothing more');
is_deeply(\@FakeOutageApi::rest, [], '... no REST');

reset_state();
$ontapdevices = { ONTAPdevices => [
    { Device => '/dev/nvme0n1', Vserver => 'svm1', Namespace_Path => '/vol/vm_100_disk_0/x',
        UUID => $U{1} },
] };
($err) = with_warnings(sub { $P->activate_volume('st2', $scfg, 'vm-100-disk-0', undef, {}) });
ok(!$err, 'activate_volume') or diag($err);
is($api_built + @FakeOutageApi::rest, 0, '... no API client, no REST');
is_deeply(\@cmds, ['nvme netapp ontapdevices -o json'], '... the device found in-band');
PVE::Storage::Custom::OntapNvmeTcpPlugin::_invalidate_api_cache('st2');
with_warnings(sub { $P->check_connection('st2', $scfg) });

reset_state();
($err) = with_warnings(sub { $P->status('st2', $scfg) });
like($err, qr/^\Qstorage 'st2': the ONTAP management API at 10.0.0.1 did not answer: free\E
    \Q space unknown. VMs keep running and can start\E/x,
    'status: inactive with the reason');
is(scalar(@FakeOutageApi::rest), 0, '... at once');

# -- path(): in-band ------------------------------------------------------------

my $dev = sub {
    my ($path, %o) = @_;
    return { Device => '/dev/nvme0n1', Vserver => 'svm1', Namespace_Path => $path,
        UUID => $U{1}, %o };
};

reset_state();
$ontapdevices = { ONTAPdevices => [
    $dev->('/vol/vm_100_disk_0/vm_100_disk_0', Vserver => 'svm2', Device => '/dev/nvme3n1',
        UUID => $U{3}),
    $dev->('/vol/vm_100_disk_00/vm_100_disk_00', Device => '/dev/nvme0n2', UUID => $U{2}),
    $dev->('/vol/vm_100_disk_0/vm_100_disk_0'),
] };
my ($path_err, $pw, $got) = with_warnings(sub { scalar $P->path($scfg, 'vm-100-disk-0', 'st2') });
is($got, '/dev/nvme0n1', 'path: found in-band by SVM, volume and subsystem') or diag($path_err);
is(scalar(@FakeOutageApi::rest) + $api_built, 0, '... without the API');
is_deeply(\@cmds, ['nvme netapp ontapdevices -o json'], '... from nvme-cli');

reset_state();
(undef, undef, $got) = with_warnings(sub { scalar $P->path($scfg, 'vm-100-disk-0', 'st2') });
is($got, '/dev/nvme0n1', '... and again');
is_deeply(\@cmds, [], '... then from the cache, by UUID in sysfs');

reset_state();
$ontapdevices = { ONTAPdevices => [ $dev->('/vol/vm_101_disk_0/vm_100_disk_0') ] };
(undef, undef, $got) = with_warnings(sub { scalar $P->path($scfg, 'vm-101-disk-0', 'st2') });
is($got, '/dev/nvme0n1', 'a clone whose namespace keeps its parent\'s name');

reset_state();
$ontapdevices = { ONTAPdevices => [
    $dev->('/vol/vm_102_disk_0/vm_102_disk_0', Device => '/dev/nvme3n1', UUID => $U{3}),
] };
($err) = with_warnings(sub { $P->activate_volume('st2', $scfg, 'vm-102-disk-0', undef, {}) });
like($err, qr/^\Qthe ONTAP management API does not answer, and volume 'vm_102_disk_0' cannot\E
    \Q be found on this node without it: no namespace of it on SVM 'svm1' is visible here\E$/x,
    'device of another subsystem: refused');
my ($perr, $pwarn, $placeholder) = with_warnings(sub {
    scalar $P->path($scfg, 'vm-102-disk-0', 'st2')
});
is($placeholder, '/dev/ontapnvme-unavailable/st2/vm_102_disk_0', '... path() answers all the same');
like($pwarn, qr/^\Qstorage 'st2': volume 'vm-102-disk-0' has no device on this node (the ONTAP\E
    \Q management API does not answer, and volume 'vm_102_disk_0' cannot be found on this\E/x,
    '... saying why');

$ontapdevices = { ONTAPdevices => [
    $dev->('/vol/vm_102_disk_0/a'), $dev->('/vol/vm_102_disk_0/b', UUID => $U{2}),
] };
($err) = with_warnings(sub { $P->activate_volume('st2', $scfg, 'vm-102-disk-0', undef, {}) });
like($err, qr/: several namespaces match \(\/vol\/vm_102_disk_0\/a, \/vol\/vm_102_disk_0\/b\)$/,
    'two namespaces in the volume: refused');

$ontapdevices = { ONTAPdevices => [ $dev->('/vol/vm_102_disk_0/a', UUID => ' ') ] };
($err) = with_warnings(sub { $P->activate_volume('st2', $scfg, 'vm-102-disk-0', undef, {}) });
like($err, qr/: no namespace of it on SVM 'svm1' is visible here$/, 'no UUID: refused');

($ontapdevices, $cmd_why) = (undef, 'exit code 1');
@cmd_secs = ();
($err) = with_warnings(sub { $P->activate_volume('st2', $scfg, 'vm-102-disk-0', undef, {}) });
like($err, qr/\Q: 'nvme netapp ontapdevices' failed (exit code 1): nvme-cli's NetApp plugin\E
    \Q is needed\E$/x, 'nvme-cli failing: refused, with what it failed with');
is_deeply(\@cmd_secs, [30], '... after the 30 s a VM start gives it');

# the command that ran out of time waits for a namespace that does not
# answer (one ONTAP is restoring): the plugin is not what is missing
$cmd_why = 'no answer within 30 s';
($err) = with_warnings(sub { $P->activate_volume('st2', $scfg, 'vm-102-disk-0', undef, {}) });
like($err, qr/^\Qthe ONTAP management API does not answer, and volume 'vm_102_disk_0' cannot\E
    \Q be found on this node without it: 'nvme netapp ontapdevices' gave no answer within\E
    \Q 30 s: it asks every NVMe namespace device of this node, and one of them does not\E
    \Q answer. Try again in a moment\E$/x, 'nvme-cli out of time: said so');
unlike($err, qr/plugin is needed/, '... the NetApp plugin not blamed');
$cmd_why = undef;

# two clusters with an SVM 'svm1' and a subsystem 'pve' each, both connected
ctrl('nvme4', transport => 'tcp', state => 'live', subsysnqn => $NQN_B);
blockdev('nvme4n1', $U{4}, $NQN_B);
$ontapdevices = { ONTAPdevices => [
    $dev->('/vol/vm_103_disk_0/vm_103_disk_0', Device => '/dev/nvme4n1', UUID => $U{4}),
] };
($err) = with_warnings(sub { $P->activate_volume('st2', $scfg, 'vm-103-disk-0', undef, {}) });
like($err, qr/\Q: live connections to several subsystems named 'pve' ($NQN_A, $NQN_B),\E
    \Q which one is this storage's cannot be told\E$/x,
    'namesake subsystems of two clusters: refused');

fresh('st4');
PVE::Tools::file_set_contents("$tmp/run/st4", "$digest 1000 $NQN_A\n");
with_warnings(sub { $P->check_connection('st4', $scfg) });
($err) = with_warnings(sub { $P->activate_volume('st4', $scfg, 'vm-103-disk-0', undef, {}) });
like($err, qr/: no namespace of it on SVM 'svm1' is visible here$/,
    '... with the NQN recorded: the other cluster\'s namespace is not this storage\'s');
$ontapdevices = { ONTAPdevices => [ $dev->('/vol/vm_103_disk_0/vm_103_disk_0') ] };
(undef, undef, $got) = with_warnings(sub { scalar $P->path($scfg, 'vm-103-disk-0', 'st4') });
is($got, '/dev/nvme0n1', '... and its own is found');
system('rm', '-r', "$sys/class/nvme/nvme4", "$sys/class/block/nvme4n1");

# -- path(): no usable answer from ONTAP -----------------------------------------

fresh('st5');
$FakeOutageApi::alive = 1;
$ontapdevices = { ONTAPdevices => [ $dev->('/vol/vm_100_disk_0/vm_100_disk_0') ] };
$FakeOutageApi::fail{get_namespace_by_name} =
    "cannot reach ONTAP API at https://10.0.0.1 on GET /api/storage/namespaces: read timeout\n";
(undef, undef, $got) = with_warnings(sub { scalar $P->path($scfg, 'vm-100-disk-0', 'st5') });
is($got, '/dev/nvme0n1', 'lookup unanswered: found in-band');
reset_state();
($err) = with_warnings(sub { $P->status('st5', $scfg) });
like($err, qr/did not answer: free space unknown/, '... and the API counts as down');

# An API that took the lookup and did not answer in time may only be slow
# (ONTAP right after a restore): with nothing found in-band either, it is
# asked once more before the start fails
my $timeout = "cannot reach ONTAP API at https://10.0.0.1 on GET /api/storage/namespaces:"
    . " read timeout\n";
fresh('st8');
$ontapdevices = { ONTAPdevices => [] };
$FakeOutageApi::fail{get_namespace_by_name} = [$timeout];
$FakeOutageApi::ns = { uuid => $U{1}, name => '/vol/vm_100_disk_0/vm_100_disk_0',
    status => { state => 'online' } };
@FakeOutageApi::deadlines = ();
(my $again_err, undef, $got) = with_warnings(sub {
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_volume_device($scfg, 'st8', 'vm_100_disk_0', 0, 1)
});
is($got, '/dev/nvme0n1', 'lookup unanswered, nothing in-band: ONTAP asked again, the device found')
    or diag($again_err);
is_deeply(\@FakeOutageApi::rest, ['get_namespace_by_name', 'get_namespace_by_name'],
    '... by a second lookup');
is_deeply(\@FakeOutageApi::deadlines, [30], '... given 30 s in all');
reset_state();
with_warnings(sub { $P->status('st8', $scfg) });
ok(scalar(@FakeOutageApi::rest), '... and the API no longer counts as down');

fresh('st8');
$FakeOutageApi::fail{get_namespace_by_name} = $timeout;
($err) = with_warnings(sub { $P->activate_volume('st8', $scfg, 'vm-100-disk-0', undef, {}) });
like($err, qr/\Q: no namespace of it on SVM 'svm1' is visible here (ONTAP: cannot reach ONTAP\E
    \Q API at https:\/\/10.0.0.1 on GET \/api\/storage\/namespaces: read timeout; asked again:\E
    \Q cannot reach ONTAP API at https:\/\/10.0.0.1 on GET \/api\/storage\/namespaces: read\E
    \Q timeout)\E$/x, 'unanswered twice: the three reasons');
is(scalar(grep { $_ eq 'get_namespace_by_name' } @FakeOutageApi::rest), 2, '... after two lookups');

# an abort of the task (the GUI's Stop, Ctrl-C) is no outage: the start ends
# with it, without looking in-band or asking ONTAP again. In PVE's words, as
# the client says an aborted read now, and in the client's words for a
# request it could not make, which made the lookup take ONTAP for
# unreachable before: in a task that dies with "interrupted by signal" too
for my $abort ("received interrupt\n", "cannot reach ONTAP API at https://10.0.0.1 on GET"
    . " /api/storage/namespaces: interrupted by signal\n")
{
    fresh('st8');
    $FakeOutageApi::fail{get_namespace_by_name} = $abort;
    ($err) = with_warnings(sub {
        $P->activate_volume('st8', $scfg, 'vm-100-disk-0', undef, {});
    });
    is($err, $abort, 'the lookup cut short by an abort: the start ends with it');
    is_deeply([@cmds, grep { $_ eq 'get_namespace_by_name' } @FakeOutageApi::rest],
        ['get_namespace_by_name'], '... no in-band lookup, no second one');
    reset_state();
    with_warnings(sub { $P->status('st8', $scfg) });
    ok(scalar(@FakeOutageApi::rest), '... and the API does not count as down');
}

fresh('st8');
$FakeOutageApi::fail{get_namespace_by_name} = $timeout;
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_run_json_cmd = sub {
        push @cmds, join(' ', @{ $_[0] });
        die "received interrupt\n";
    };
    use warnings 'redefine';
    ($err) = with_warnings(sub { $P->activate_volume('st8', $scfg, 'vm-100-disk-0', undef, {}) });
}
is($err, "received interrupt\n", 'the in-band lookup cut short by an abort: the start ends');
is(scalar(grep { $_ eq 'get_namespace_by_name' } @FakeOutageApi::rest), 1,
    '... without asking ONTAP again');

# one no connection opens to is not asked again
fresh('st8');
$FakeOutageApi::fail{get_namespace_by_name} = "cannot reach ONTAP API at https://10.0.0.1 on"
    . " GET /api/storage/namespaces: Can't connect to 10.0.0.1:443 (Connection refused)\n";
($err) = with_warnings(sub { $P->activate_volume('st8', $scfg, 'vm-100-disk-0', undef, {}) });
like($err, qr/is visible here \(ONTAP: cannot reach ONTAP API .*Connection refused\)\)$/,
    'no connection, nothing in-band: both reasons');
is(scalar(grep { $_ eq 'get_namespace_by_name' } @FakeOutageApi::rest), 1, '... after one lookup');
$FakeOutageApi::ns = undef;

fresh('st6');
$ontapdevices = { ONTAPdevices => [] };
$FakeOutageApi::fail{get_namespace_by_name} =
    "ONTAP API error (503) on GET /api/storage/namespaces at https://10.0.0.1: busy\n";
($err) = with_warnings(sub { $P->activate_volume('st6', $scfg, 'vm-100-disk-0', undef, {}) });
like($err, qr/\Q: no namespace of it on SVM 'svm1' is visible here (ONTAP: ONTAP API error\E
    \Q (503) on GET \/api\/storage\/namespaces at https:\/\/10.0.0.1: busy)\E$/x,
    'server error, nothing in-band: both reasons');

# ONTAP too busy to take the lookup (429) is no refusal: the outage fallback
fresh('st6');
$ontapdevices = { ONTAPdevices => [ $dev->('/vol/vm_100_disk_0/vm_100_disk_0') ] };
$FakeOutageApi::fail{get_namespace_by_name} = "ONTAP API error (429) on GET"
    . " /api/storage/namespaces at https://10.0.0.1: too many requests (code 262160)\n";
(undef, undef, $got) = with_warnings(sub { scalar $P->path($scfg, 'vm-100-disk-0', 'st6') });
is($got, '/dev/nvme0n1', 'ONTAP busy (429): found in-band, as in an outage');
reset_state();
($err) = with_warnings(sub { $P->status('st6', $scfg) });
like($err, qr/did not answer: free space unknown/, '... and the API counts as down');

fresh('st7');
$FakeOutageApi::fail{get_namespace_by_name} =
    "ONTAP API error (401) on GET /api/storage/namespaces at https://10.0.0.1: denied\n";
($err) = with_warnings(sub { $P->activate_volume('st7', $scfg, 'vm-100-disk-0', undef, {}) });
like($err, qr/^ONTAP API error \(401\)/, 'refused (401): reported as is');
ok(!grep({ /ontapdevices/ } @cmds), '... no in-band lookup');
reset_state();
with_warnings(sub { $P->status('st7', $scfg) });
ok(scalar(@FakeOutageApi::rest), '... and the API does not count as down');

# -- activation: the API answers the probe, not the requests ---------------------

fresh('st8');
$FakeOutageApi::alive = 1;
$FakeOutageApi::fail{get_subsystem} =
    "cannot reach ONTAP API at https://10.0.0.1 on GET /api/protocols/nvme/subsystems: timeout\n";
is($P->check_connection('st8', $scfg), 1, 'probe answered');
my ($aerr, $awarn) = with_warnings(sub { $P->activate_storage('st8', $scfg, {}) });
ok(!$aerr, 'activation check unanswered, live connection: activation goes on') or diag($aerr);
like($awarn, qr/^\Qstorage 'st8': cannot check subsystem 'pve' on ONTAP (cannot reach ONTAP API\E
    .*timeout\Q); going on with this node's live NVMe\/TCP connections to it\E$/mx,
    '... with a warning');
reset_state();
($err) = with_warnings(sub { $P->status('st8', $scfg) });
like($err, qr/did not answer/, '... the API counts as down');
reset_state();
is($P->check_connection('st8', $scfg), 1, 'next poll: probe answers');
with_warnings(sub { $P->activate_storage('st8', $scfg, {}) });
is_deeply(\@FakeOutageApi::rest, [], '... but the requests are not tried again at once');

$NOW = time() + 31;
reset_state();
$FakeOutageApi::fail{get_subsystem} = undef;
($err) = with_warnings(sub { $P->activate_storage('st8', $scfg, {}) });
ok(!$err, '31 s later: activation') or diag($err);
is_deeply(\@FakeOutageApi::rest, ['get_subsystem', 'get_subsystem_host', 'get_nvme_lifs'],
    '... asks ONTAP again');
$NOW = undef;

fresh('st9');
$FakeOutageApi::fail{get_subsystem} =
    "ONTAP API error (403) on GET /api/protocols/nvme/subsystems at https://10.0.0.1: no\n";
($err) = with_warnings(sub { $P->activate_storage('st9', $scfg, {}) });
like($err, qr/^ONTAP API error \(403\)/, 'refused (403): activation fails, connected or not');

fresh('st10');
$FakeOutageApi::fail{get_subsystem} =
    "cannot reach ONTAP API at https://10.0.0.1 on GET /api/protocols/nvme/subsystems: timeout\n";
($err) = with_warnings(sub { $P->activate_storage('st10', { %$scfg, subsystem => 'zz' }, {}) });
like($err, qr/^cannot reach ONTAP API/, 'unanswered, not connected: activation fails');

# -- volume_size_info: a VM start regenerating its cloud-init drive -------------

put("$sys/class/block/nvme0n1/size", 2048);
$ontapdevices = { ONTAPdevices => [ $dev->('/vol/vm_100_disk_0/vm_100_disk_0') ] };

fresh('st12');
$FakeOutageApi::alive = 0;
with_warnings(sub { $P->check_connection('st12', $scfg) });
reset_state();
my ($serr, undef, @size) = with_warnings(sub {
    $P->volume_size_info($scfg, 'st12', 'vm-100-disk-0', 3)
});
is_deeply(\@size, [1048576, 'raw', 0, undef], 'API down: size as this node sees it')
    or diag($serr);
is(scalar(@FakeOutageApi::rest), 0, '... without REST');
(undef, undef, my $one) = with_warnings(sub {
    scalar $P->volume_size_info($scfg, 'st12', 'vm-100-disk-0', 3)
});
is($one, 1048576, '... in scalar context too');

fresh('st13');
$FakeOutageApi::alive = 1;
$FakeOutageApi::fail{get_namespace_by_name} =
    "cannot reach ONTAP API at https://10.0.0.1 on GET /api/storage/namespaces: timeout\n";
(undef, undef, $one) = with_warnings(sub {
    scalar $P->volume_size_info($scfg, 'st13', 'vm-100-disk-0', 3)
});
is($one, 1048576, 'lookup unanswered: size as this node sees it');

fresh('st14');
$FakeOutageApi::fail{get_namespace_by_name} =
    "ONTAP API error (403) on GET /api/storage/namespaces at https://10.0.0.1: no\n";
($serr) = with_warnings(sub { $P->volume_size_info($scfg, 'st14', 'vm-100-disk-0', 3) });
like($serr, qr/^ONTAP API error \(403\)/, 'refused: reported');

fresh('st15');
$FakeOutageApi::ns = undef;
($serr) = with_warnings(sub { $P->volume_size_info($scfg, 'st15', 'vm-100-disk-0', 3) });
like($serr, qr/^namespace of volume 'vm-100-disk-0' not found on ONTAP/,
    'not found: still an error, never a size');

fresh('st12');
$FakeOutageApi::alive = 0;
with_warnings(sub { $P->check_connection('st12', $scfg) });
$ontapdevices = { ONTAPdevices => [] };
($serr) = with_warnings(sub { $P->volume_size_info($scfg, 'st12', 'vm-109-disk-0', 3) });
like($serr, qr/^the ONTAP management API does not answer, and volume 'vm_109_disk_0' cannot/,
    'API down, no device: the reason');
$FakeOutageApi::alive = 1;

# -- the marker -------------------------------------------------------------------

fresh('st11');
$FakeOutageApi::alive = 0;
with_warnings(sub { $P->check_connection('st11', $scfg) });
reset_state();
($err) = with_warnings(sub { $P->status('st11', { %$scfg, mgmt_ip => '10.0.0.9' }) });
ok(!$err, 'another mgmt_ip: not the one that did not answer') or diag($err);
$FakeOutageApi::alive = 1;

done_testing();
