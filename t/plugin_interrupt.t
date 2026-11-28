#!/usr/bin/perl

# PVE stops a task (the GUI's Stop, Ctrl-C) by making it die with "received
# interrupt" (RESTEnvironment's fork_worker), or, in the tasks that install
# handlers of their own (clone, disk move, backup, restore, migration), with
# "interrupted by signal". The places that catch a failed request, command or
# lookup and go on (taking ONTAP for unreachable, looking again, warning,
# answering with a placeholder) let an abort through instead: it ends the
# operation, in PVE's words alone when it came from a command, whose line may
# hold a secret. An answer from ONTAP holding those words is no abort.
# Everything here is a stand-in: nothing runs, nothing is sent.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use File::Path ();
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

my $P = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $abort = "received interrupt\n";

# -- what counts as an abort -----------------------------------------------

my $is = \&PVE::Storage::OntapNvmeTcp::Api::is_interrupt;
ok($is->($abort), "PVE's own words: an abort");
ok($is->("cannot reach ONTAP API at https://10.0.0.2 on GET /api/storage/namespaces:"
    . " received interrupt\n"), '... also as the client reports a read LWP cut short');
ok($is->("cannot reach ONTAP API at https://10.0.0.2 on GET /api/storage/namespaces:"
    . " connection lost while reading the reply: received interrupt\n"),
    '... or a reply LWP stopped reading');
ok($is->("command 'nvme netapp ontapdevices -o json' failed: received interrupt\n"),
    '... or a command PVE ran');
ok(!$is->("ONTAP API error (500) on GET /api/cluster/jobs/j-1 at https://10.0.0.2:"
    . " received interrupt (code 1)\n"), 'an answer from ONTAP holding those words: none');
ok(!$is->("ONTAP job j-9 (PATCH /api/storage/volumes/v-1) could not be followed (its poll got"
    . " HTTP 500: job manager received interrupt request (code 1)): ONTAP accepted the request"
    . " and may still complete it; check whether it took effect before retrying\n"),
    '... nor a job this client could not follow, whose poll ONTAP answered so');
ok(!$is->("cannot reach ONTAP API at https://10.0.0.2 on GET /api/storage/namespaces:"
    . " connection lost while reading the reply: read timeout {\"m\": \"received interrupt\""),
    '... nor a reply cut short that holds them');
ok(!$is->(undef), 'no error: none');

my $unavailable = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_ontap_unavailable;
ok(!$unavailable->($abort), 'an abort is no outage of ONTAP');
ok(!$unavailable->("cannot reach ONTAP API at https://10.0.0.2 on GET /api/storage/namespaces:"
    . " received interrupt\n"), '... whatever words it comes in');
ok($unavailable->("cannot reach ONTAP API at https://10.0.0.2 on GET /api/storage/namespaces:"
    . " read timeout\n"), 'a read timeout is one, as before');

# -- a command (nvme-cli) cut short --------------------------------------

{
    my $died;
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub {
        my ($cmd, %o) = @_;
        $o{errfunc}->('Identify Controller failed (Interrupted system call)');
        die $died;
    };
    use warnings 'redefine';
    my $run = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_run_json_cmd;
    my $cmd = ['nvme', 'netapp', 'ontapdevices', '-o', 'json'];

    $died = "command 'nvme netapp ontapdevices -o json' failed: received interrupt\n";
    my $why;
    my $ok = eval { $run->($cmd, 30, \$why); 1 };
    is($ok ? '' : $@, $abort, 'nvme-cli cut short by an abort: the abort dies');
    is($why, undef, '... it is no failure of the command');

    $died = "command 'nvme netapp ontapdevices -o json' failed: interrupted by signal\n";
    $ok = eval { $run->($cmd, 30, \$why); 1 };
    is($ok ? '' : $@, "interrupted by signal\n",
        '... in the words of a task with handlers of its own: those words');

    $died = "command 'nvme netapp ontapdevices -o json' failed: exit code 1\n";
    is($run->($cmd, 30, \$why), undef, 'nvme-cli failing otherwise: undef, as before');
    like($why, qr/^exit code 1: Identify/, '... with what it failed with');
}

# -- a check made again --------------------------------------------------

{
    my ($calls, $pauses) = (0, 0);
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { $pauses++ };
    use warnings 'redefine';
    my $poll = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_poll_for;

    my $ok = eval { $poll->(5, 2, sub { $calls++; die $abort }); 1 };
    is($ok ? '' : $@, $abort, 'a check cut short by an abort: the wait ends with it');
    is_deeply([$calls, $pauses], [1, 0], '... at once');

    ($calls, $pauses) = (0, 0);
    is($poll->(3, 2, sub { $calls++; die "ONTAP API error (404) on GET x: not found\n" }), undef,
        'a check that fails otherwise: made again, as before');
    is($calls, 3, '... as many times as asked');
}

# -- connecting the portals, which only warns ----------------------------

{
    my $err;
    my @warn;
    local $SIG{__WARN__} = sub { push @warn, @_ };
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_ensure_connected = sub { die $err };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_connect_opts = sub { {} };
    use warnings 'redefine';
    my $connect = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_connect_missing;
    my $scfg = {
        type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve',
    };

    $err = $abort;
    my $ok = eval { $connect->($scfg, undef, 'st1', undef, 1); 1 };
    is($ok ? '' : $@, $abort, 'connecting cut short by an abort: the abort dies');
    is_deeply(\@warn, [], '... not taken for a connection that failed');

    $err = "nvme connect failed: exit code 1\n";
    is($connect->($scfg, undef, 'st1', undef, 1), 'nvme connect failed: exit code 1',
        'a connection that fails: warned about and returned, as before');
    is(scalar(@warn), 1, '... one warning');
}

# -- a device seen through another subsystem -----------------------------

{
    package FakeMapApi {
        our $die;
        sub with_timeout { die $die if $die; return $_[2]->() }
        sub get_namespace_subsystem_map { return [] }
    }
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_foreign_subsysnqn =
        sub { 'nqn.1992-08.com.netapp:sn.aaa:subsystem.other' };
    use warnings 'redefine';
    my $check = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_stale_dev_check;
    my $scfg = {
        type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve',
    };
    my $ns = { uuid => 'ns-1', name => '/vol/v/v' };

    local $FakeMapApi::die = $abort;
    my $ok = eval { $check->($scfg, 'st1', bless({}, 'FakeMapApi'), $ns, '/dev/nvme3n1'); 1 };
    is($ok ? '' : $@, $abort, 'the map lookup of a device cut short by an abort: the abort dies');

    local $FakeMapApi::die = "cannot reach ONTAP API at https://10.0.0.2 on GET x: read timeout\n";
    is($check->($scfg, 'st1', bless({}, 'FakeMapApi'), $ns, '/dev/nvme3n1'), '/dev/nvme3n1',
        'a map lookup that fails otherwise: the device kept, as before');
}

# -- path(), which answers with a placeholder for a device it cannot find ----
#
# PVE resolves a VM's cloud-init drive and RAM state through path() before it
# activates any volume: a placeholder there would let the start go on.

{
    package FakePathApi {
        our $die;
        sub with_timeout { return $_[2]->() }
        sub with_deadline { return $_[2]->() }
        sub get_namespace_by_name { die $die if $die; return undef }
        sub list_namespaces { return [] }
    }
    my $tmp = File::Temp::tempdir(CLEANUP => 1);
    local $PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = "$tmp/sys";
    local $PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$tmp/run";
    File::Path::make_path("$tmp/sys/class/nvme", "$tmp/run");
    my $api = bless {}, 'FakePathApi';
    my @warn;
    local $SIG{__WARN__} = sub { push @warn, @_ };
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { $api };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { 'nqn.host1' };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_auth = sub { {} };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub { };
    use warnings 'redefine';
    my $scfg = {
        type => 'ontapnvme', mgmt_ip => '10.0.0.1', vserver => 'svm1', subsystem => 'pve',
    };

    for my $words ('received interrupt', 'interrupted by signal') {
        local $FakePathApi::die = "$words\n";
        my $ok = eval { $P->path($scfg, 'vm-100-cloudinit', 'st1'); 1 };
        is($ok ? '' : $@, "$words\n", "path()'s lookup cut short ('$words'): the abort dies");
    }
    is_deeply(\@warn, [], '... no placeholder said');

    local $FakePathApi::die = "ONTAP API error (403) on GET /api/storage/namespaces\n";
    like(scalar($P->path($scfg, 'vm-100-cloudinit', 'st1')), qr{^/dev/ontapnvme-unavailable/},
        'a lookup refused: the placeholder, as before');
}

# -- 'nvme connect', whose line may hold a secret ----------------------------

{
    my $tmp = File::Temp::tempdir(CLEANUP => 1);
    local $PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = "$tmp/sys";
    local $PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$tmp/run";
    File::Path::make_path("$tmp/sys/class/nvme", "$tmp/run");
    my $secret = 'DHHC-1:00:' . ('A' x 48) . ':';
    my (@cmds, @warn);
    local $SIG{__WARN__} = sub { push @warn, @_ };
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { 'nqn.host1' };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_connect_opts =
        sub { { dhchap_secret => $secret } };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_portal_reachable = sub { 1 };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub {
        my ($cmd) = @_;
        push @cmds, "@$cmd";
        die "command '@$cmd' failed: interrupted by signal\n";
    };
    use warnings 'redefine';
    my $scfg = {
        type => 'ontapnvme', mgmt_ip => '10.0.0.1', vserver => 'svm1', subsystem => 'pve',
        ontap_portal => '10.1.0.1', ontap_portal2 => '10.1.0.2',
    };
    my $nqn = 'nqn.1992-08.com.netapp:sn.aaa:subsystem.pve';
    my $stamp = "$tmp/run/st1";
    PVE::Tools::file_set_contents($stamp, ('0' x 64) . " 1 -\n");

    my $ok = eval {
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_connect_missing(
            $scfg, undef, 'st1', $nqn, 1);
        1;
    };
    is($ok ? '' : $@, "interrupted by signal\n",
        'nvme connect-all cut short by an abort: the abort dies, in PVE\'s words alone');
    like($cmds[0] // '', qr/--dhchap-secret DHHC-1:/, '... the command held the secret');
    is(scalar(@cmds), 1, '... no other portal tried after it');
    is_deeply(\@warn, [], '... nothing warned about');
    ok(-e $stamp, '... the activation check kept, as for no failed connect');
}

# -- the other commands ------------------------------------------------------

{
    my ($err, @warn);
    local $SIG{__WARN__} = sub { push @warn, @_ };
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub { die $err };
    use warnings 'redefine';

    $err = "command 'nvme ns-rescan /dev/nvme0' failed: interrupted by signal\n";
    my $ok = eval { PVE::Storage::Custom::OntapNvmeTcpPlugin::_ns_rescan_ctrls('nvme0', 'nvme1'); 1 };
    is($ok ? '' : $@, "interrupted by signal\n", 'a namespace rescan cut short: the abort dies');
    is_deeply(\@warn, [], '... not warned about as a rescan that failed');
    $err = "command 'nvme ns-rescan /dev/nvme0' failed: exit code 1\n";
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_ns_rescan_ctrls('nvme0');
    is(scalar(@warn), 1, 'a rescan that fails otherwise: warned about, as before');

}

# -- the connection check, when no client can be built --------------------------

{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { die "no ONTAP password\n" };
    local *IO::Socket::IP::new = sub { die "interrupted by signal\n" };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_mark_api_down =
        sub { die "the API taken for down\n" };
    use warnings 'redefine';
    my $scfg = {
        type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve',
    };
    my $ok = eval { $P->check_connection('st1', $scfg); 1 };
    is($ok ? '' : $@, "interrupted by signal\n",
        'its TCP probe cut short by an abort: the abort dies, the API not taken for down');
}

done_testing();
