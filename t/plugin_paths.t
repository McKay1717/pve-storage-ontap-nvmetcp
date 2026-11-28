#!/usr/bin/perl

# Activation connects each portal of the storage that has no path to the
# storage's subsystem, and only those: paths are read from sysfs and
# matched by the subsystem's NQN and the portal's address, a path the
# kernel is bringing back counts, a portal is tried again at most once a
# minute per storage on the node (whichever process), after a TCP probe,
# and the attempts of one activation stop after 10 s unless no path is up.
# Portals still without a path are warned about, hourly, and so are paths
# none of which is live for a minute while the kernel brings them back.
# sysfs is a tree in
# a temporary directory, nvme-cli and the probe are stand-ins, the stamps go
# to a temporary directory; nothing touches the network, a device or /run.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use File::Path qw(make_path remove_tree);
use File::Temp ();
use POSIX ();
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

my $NQN = 'nqn.1992-08.com.netapp:sn.aaa:subsystem.pve';
my $OTHER = 'nqn.1992-08.com.netapp:sn.aaa:subsystem.other';

my $tmp = File::Temp::tempdir(CLEANUP => 1);
my $sys = "$tmp/sys";
$PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = $sys;
$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$tmp/run";

my $seq = 0;
sub ctrl {
    my ($traddr, $state, $nqn) = @_;

    my $dir = "$sys/class/nvme/nvme" . $seq++;
    make_path($dir);
    my %attr = (
        transport => 'tcp', state => $state // 'live', subsysnqn => $nqn // $NQN,
        address => "traddr=$traddr,trsvcid=4420,src_addr=10.1.0.50",
    );
    PVE::Tools::file_set_contents("$dir/$_", "$attr{$_}\n") for keys %attr;
}

# what each portal does when connected to: the addresses whose path it brings
my (%offers, %unreachable, %refuses, @probes, @connects, $probe_secs);
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_portal_reachable = sub {
    my ($ip) = @_;
    push @probes, $ip;
    $NOW += $probe_secs if $probe_secs;
    return $unreachable{$ip} ? 0 : 1;
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub {
    my ($cmd, %o) = @_;
    my $line = join(' ', @$cmd);
    push @connects, $line;
    my ($ip) = $line =~ m{^nvme connect-all -t tcp -a (\S+)} or die "unexpected: $line\n";
    if ($refuses{$ip}) {
        $o{errfunc}->($_) for ('Failed to write to /dev/nvme-fabrics: Input/output error',
            'could not add new controller: failed to write to nvme-fabrics device');
        die "command '$line' failed: exit code 1\n";
    }
    ctrl($_) for @{ $offers{$ip} // [$ip] };
};
use warnings 'redefine';

my $scfg = { mgmt_ip => '10.0.0.1', vserver => 'svm1', subsystem => 'pve' };

sub reset_all {
    remove_tree("$sys/class/nvme", "$tmp/run");
    %offers = %unreachable = %refuses = ();
    $probe_secs = 0;
    $NOW += 86400;
}

# _nvme_ensure_connected for portals @$portals (configured) and the NQN
sub ensure {
    my ($portals, %o) = @_;

    (@probes, @connects) = ();
    my $cfg = { %$scfg, ontap_portal => $portals->[0] };
    $cfg->{ontap_portal2} = $portals->[1] if $portals->[1];
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_ensure_connected(
        $cfg, undef, $o{copts} // {}, 'st1', undef, exists($o{nqn}) ? $o{nqn} : $NQN, $o{force},
    );

    return join('', @warnings);
}

# what _nvme_ensure_connected tries in another process of the node
sub in_child {
    my ($code) = @_;

    my $pid = fork() // die "fork: $!\n";
    if (!$pid) {
        (@probes, @connects) = ();
        eval { $code->() };
        POSIX::_exit(scalar(@probes) + scalar(@connects));
    }
    waitpid($pid, 0);

    return $? >> 8;
}

my @two = ('10.1.0.1', '10.1.0.2');

# -- reached portals: nothing to do -----------------------------------------------

$NOW = 1_800_000_000;
reset_all();
ctrl('10.1.0.1');
ctrl('10.1.0.2', 'connecting');
my $warn = ensure(\@two);
is_deeply([@probes, @connects], [], 'both portals reached (one reconnecting): nothing to do');
is($warn, '', '... quietly');

reset_all();
ctrl('10.1.0.1');
ctrl('10.1.0.2', 'resetting');
ensure(\@two);
is_deeply(\@connects, [], 'resetting counts as reached');

# every portal reached, no path live: nothing to connect (the kernel brings
# them back, for ever with ctrl_loss_tmo -1), but once that lasts a minute in
# this process, a warning naming them, hourly
reset_all();
my @names = map { 'nvme' . ($seq + $_) } 0, 1;
ctrl('10.1.0.1', 'connecting');
ctrl('10.1.0.2', 'resetting');
$warn = ensure(\@two);
is_deeply([@probes, @connects], [], 'no path live, both coming back: nothing to connect');
is($warn, '', '... and no warning at first (a takeover resets them all for a moment)');
$NOW += 59;
is(ensure(\@two), '', '... nor after 59 s');
$NOW += 1;
is(ensure(\@two), "storage 'st1': no NVMe/TCP path to subsystem 'pve' is live on this node,"
    . " for 60s or more: $names[0] (10.1.0.1, connecting), $names[1] (10.1.0.2, resetting)."
    . " The kernel keeps reconnecting them and I/O to the storage's disks waits until one is"
    . " back. Check the network to the data LIFs and the LIFs on ONTAP. The path of a LIF"
    . " removed for good is removed with 'nvme disconnect -d nvmeN' (never 'nvme disconnect"
    . " -n', which removes every path of the subsystem)\n", '... after 60 s: warned');
$NOW += 1800;
is(ensure(\@two), '', '... then not again within the hour');

# a live path again: the minute starts over
remove_tree("$sys/class/nvme");
ctrl('10.1.0.1');
ctrl('10.1.0.2', 'connecting');
is(ensure(\@two), '', 'a path live again: no warning');
remove_tree("$sys/class/nvme", "$tmp/run");
ctrl('10.1.0.1', 'connecting');
ctrl('10.1.0.2', 'connecting');
$NOW += 7200;
is(ensure(\@two), '', '... all down again, an hour later: not warned at once');
$NOW += 60;
like(ensure(\@two), qr/^storage 'st1': no NVMe\/TCP path to subsystem 'pve' is live on this/,
    '... but a minute later');

# only what was seen without a break counts: a process that looked once, then
# not for an hour, starts counting again
reset_all();
ctrl('10.1.0.1', 'connecting');
ctrl('10.1.0.2', 'connecting');
is(ensure(\@two), '', 'no path live, seen once');
$NOW += 3600;
is(ensure(\@two), '', '... and again an hour later, not looked at between: not warned at once');
$NOW += 60;
like(ensure(\@two), qr/^\Qstorage 'st1': no NVMe\/TCP path to subsystem 'pve' is live on this\E
    \Q node, for 60s or more:\E/x, '... but after a minute of looking');

# a portal without a path does not keep the other paths from being said: one
# LIF unreachable, the other's path reconnecting
reset_all();
my $kept = 'nvme' . $seq;
ctrl('10.1.0.1', 'connecting');
$unreachable{'10.1.0.2'} = 1;
$warn = ensure(\@two);
like($warn, qr/^\Qstorage 'st1': no live NVMe\/TCP path to subsystem 'pve' on this node, none\E
    \Q through 10.1.0.2 (TCP port 8009 does not answer)\E/x,
    'one portal unreachable, the other\'s path reconnecting: the portal said');
unlike($warn, qr/is live on this node, for/, '... the reconnecting path not yet');
$NOW += 60;
like(ensure(\@two), qr/^\Qstorage 'st1': no NVMe\/TCP path to subsystem 'pve' is live on this\E
    \Q node, for 60s or more: $kept (10.1.0.1, connecting).\E/mx,
    '... a minute later, the reconnecting path too');

# -- a missing path is connected, that one only ---------------------------------------

reset_all();
ctrl('10.1.0.1');
$warn = ensure(\@two);
is_deeply(\@probes, ['10.1.0.2'], 'one portal without a path: probed');
is_deeply(\@connects, ['nvme connect-all -t tcp -a 10.1.0.2'], '... and connected, alone');
is($warn, '', '... quietly once connected');
ensure(\@two);
is_deeply([@probes, @connects], [], '... then reached');

for my $case (['deleting', 'deleted path'], ['dead', 'dead path']) {
    reset_all();
    ctrl('10.1.0.1');
    ctrl('10.1.0.2', $case->[0]);
    ensure(\@two);
    is_deeply(\@connects, ['nvme connect-all -t tcp -a 10.1.0.2'], "$case->[1]: connected");
}

reset_all();
ctrl('10.1.0.1');
ctrl('10.1.0.2', 'live', $OTHER);
ensure(\@two);
is_deeply(\@connects, ['nvme connect-all -t tcp -a 10.1.0.2'],
    'a path to another subsystem on the portal does not count');

reset_all();
ctrl('10.1.0.1');
ctrl('10.1.0.2', 'live', 'nqn.1992-08.com.netapp:sn.bbb:subsystem.pve');
ensure(\@two);
is_deeply(\@connects, ['nvme connect-all -t tcp -a 10.1.0.2'],
    '... nor one to a namesake subsystem of another cluster');
reset_all();
ctrl('10.1.0.1');
ctrl('10.1.0.2', 'live', 'nqn.1992-08.com.netapp:sn.bbb:subsystem.pve');
ensure(\@two, nqn => undef);
is_deeply(\@connects, [], '... unless the NQN is unknown (any subsystem of that name)');

reset_all();
ctrl('fd00:0:0:0::2');
ensure(['10.1.0.1', 'FD00::2']);
is_deeply(\@connects, ['nvme connect-all -t tcp -a 10.1.0.1'],
    'IPv6 address written differently: still reached');

# a discovery controller offers every LIF: one connect-all can bring them all
reset_all();
$offers{'10.1.0.1'} = ['10.1.0.1', '10.1.0.2'];
ensure(\@two);
is_deeply(\@connects, ['nvme connect-all -t tcp -a 10.1.0.1'], 'no path at all: first portal');
is_deeply(\@probes, ['10.1.0.1'], '... which brought the other one along');

# -- rate limit --------------------------------------------------------------------------

reset_all();
ctrl('10.1.0.1');
$unreachable{'10.1.0.2'} = 1;
$warn = ensure(\@two);
is_deeply(\@probes, ['10.1.0.2'], 'unreachable portal: probed');
is_deeply(\@connects, [], '... not handed to nvme-cli');
is($warn, "storage 'st1': 1 of 2 NVMe/TCP portals have no path to subsystem 'pve' on this"
    . " node: 10.1.0.2 (TCP port 8009 does not answer). VM I/O goes on over the other paths,"
    . " without failing over to these; they are tried again every 60s. If this node is not"
    . " meant to reach them, set ontap_portal (and ontap_portal2) to the LIFs it uses\n",
    '... warned');
$NOW += 59;
$warn = ensure(\@two);
is_deeply(\@probes, [], 'next poll within the minute: not tried');
is($warn, '', '... nor warned');
is(in_child(sub { ensure(\@two) }), 0, '... nor tried by another process');
$NOW += 1;
$warn = ensure(\@two);
is_deeply(\@probes, ['10.1.0.2'], 'a minute later: tried again');
is($warn, '', '... warned at most hourly');
$NOW += 60;
is(in_child(sub { ensure(\@two) }), 1, '... by whichever process comes first');
$NOW += 3600;
like(ensure(\@two), qr/^storage 'st1': 1 of 2 NVMe\/TCP portals have no path/,
    'an hour later: warned again');
$NOW += 1;
ensure(\@two, force => 1);
is_deeply(\@probes, ['10.1.0.2'], 'forced: tried within the minute');

reset_all();
ctrl('10.1.0.1');
$refuses{'10.1.0.2'} = 1;
$warn = ensure(\@two);
like($warn, qr/^\Qnvme connect-all to 10.1.0.2: command 'nvme connect-all -t tcp -a 10.1.0.2'\E
    \Q failed: exit code 1: Failed to write to \/dev\/nvme-fabrics: Input\/output error; could\E
    \Q not add new controller: failed to write to nvme-fabrics device\E$/mx,
    'refused connection: what nvme-cli said');
like($warn, qr/\Q: 10.1.0.2 (nvme connect-all failed). VM I\/O goes on\E/, '... summed up');

# the discovery controller does not offer the subsystem (no host entry for
# this node, say)
reset_all();
ctrl('10.1.0.1');
$offers{'10.1.0.2'} = [];
like(ensure(\@two), qr/\Q: 10.1.0.2 (nvme connect-all brought up no path to the subsystem: its\E
    \Q discovery did not offer it, or the subsystem refused this node). VM\E/x,
    'connected, no path came up: said, without saying which of the two');

# ... nor does a subsystem that refuses the node's DH-HMAC-CHAP secret: nvme
# connect-all ends with exit code 0, the kernel log alone says why
reset_all();
ctrl('10.1.0.1');
$offers{'10.1.0.2'} = [];
like(ensure(\@two, copts => { dhchap_secret => 'DHHC-1:00:' . ('A' x 48) . ':' }),
    qr/\Q or the subsystem refused this node (a refused DH-HMAC-CHAP secret is said in the\E
    \Q kernel log only, as 'authentication failed')). VM\E/x,
    '... with a host secret: where to find the refusal');
PVE::Storage::Custom::OntapNvmeTcpPlugin::_save_activation($scfg, 'st1', 'a' x 64, $NQN);
ok(-e "$tmp/run/st1", 'activation check recorded');
$NOW += 60;
ensure(\@two);
ok(-e "$tmp/run/st1", '... kept while another path is up');
reset_all();
$offers{$_} = [] for @two;
PVE::Storage::Custom::OntapNvmeTcpPlugin::_save_activation($scfg, 'st1', 'a' x 64, $NQN);
ensure(\@two);
is_deeply(\@connects, [map { "nvme connect-all -t tcp -a $_" } @two], 'no path comes up at all');
ok(!-e "$tmp/run/st1", '... the next activation checks the host entry on ONTAP');

# -- no path at all ------------------------------------------------------------------

reset_all();
%unreachable = ('10.1.0.1' => 1, '10.1.0.2' => 1);
$warn = ensure(\@two);
is_deeply(\@probes, \@two, 'no path: every portal tried');
is($warn, "storage 'st1': no live NVMe/TCP path to subsystem 'pve' on this node, none through"
    . " 10.1.0.1 (TCP port 8009 does not answer), 10.1.0.2 (TCP port 8009 does not answer)."
    . " Check the network to the data LIFs (TCP ports 8009 and 4420), this node's host entry"
    . " on the subsystem and the DH-HMAC-CHAP/TLS settings\n", '... warned');

# -- the budget ------------------------------------------------------------------------

my @four = map { "10.1.0.$_" } 1 .. 4;
my $ensure4 = sub {
    my (%o) = @_;
    my $cfg = { %$scfg };
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    (@probes, @connects) = ();
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_portals_cached = sub { [@four] };
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_ensure_connected(
        $cfg, undef, {}, 'st2', undef, $NQN);
};

reset_all();
ctrl('10.1.0.1');
%unreachable = map { ("10.1.0.$_" => 1) } 2 .. 4;
$probe_secs = 6;
$ensure4->();
is_deeply(\@probes, ['10.1.0.2', '10.1.0.3'], 'a path is up: stops after 10 s');
$NOW += 60;
$ensure4->();
is_deeply(\@probes, ['10.1.0.2', '10.1.0.3'], '... the rest within the minute');

reset_all();
%unreachable = map { ("10.1.0.$_" => 1) } 1 .. 4;
$probe_secs = 6;
$ensure4->();
is_deeply(\@probes, \@four, 'no path up: every portal tried, whatever the time');

done_testing();
