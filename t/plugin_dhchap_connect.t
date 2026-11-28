#!/usr/bin/perl

# No nvme-cli release takes --dhchap-ctrl-secret on 'nvme connect-all': with
# a controller secret, each portal without a path is connected to the
# storage's subsystem by name ('nvme connect -n <NQN>' on port 4420), never
# without the controller secret; a connection that is already there counts
# as made. TLS connects the same way, as a discovery controller has no PSK,
# naming the PSK by its key serial when /proc/keys shows which one root
# holds for the node and the subsystem, the kernel's own lookup matching
# the start of a key's description only. Without a controller secret or
# TLS, connect-all stays. A failed connect
# is what path() reports, not a device that did not show up. sysfs is a tree
# in a temporary directory, nvme-cli, the probe and the REST client are
# stand-ins; nothing touches ONTAP, the network, a device or /run.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use File::Path qw(make_path remove_tree);
use File::Temp ();
use Test::More;

our $NOW;
BEGIN {
    *CORE::GLOBAL::time = sub () { return $main::NOW // CORE::time() };
    *CORE::GLOBAL::sleep = sub { $main::NOW += $_[0] if defined($main::NOW); return $_[0] };
}

BEGIN {
    eval {
        require PVE::Storage;
        require PVE::Storage::Custom::OntapNvmeTcpPlugin;
        1;
    } or plan skip_all => 'needs PVE::Storage and the PVE modules it loads (a PVE node)';
}

use NoPmxcfs;

package FakeAuthApi {
    our ($subsys, $ns, @calls);

    sub with_timeout { return $_[2]->() }
    sub with_deadline { return $_[2]->() }
    sub get_subsystem { push @calls, "get_subsystem $_[1]"; return $subsys }
    sub get_namespace_by_name { return $ns }
    sub list_namespaces { return [] }
    sub get_nvme_lifs { return [] }
}

my $P = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $NQN = 'nqn.1992-08.com.netapp:sn.aaa:subsystem.pve';
my $UUID = '00000001-1111-2222-3333-444444444444';
my $HOST = 'DHHC-1:00:aG9zdHNlY3JldA==:';
my $CTRL = 'DHHC-1:00:Y3RybHNlY3JldA==:';

my $tmp = File::Temp::tempdir(CLEANUP => 1);
my $sys = "$tmp/sys";
$PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = $sys;
$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$tmp/run";
$PVE::Storage::Custom::OntapNvmeTcpPlugin::PROC_KEYS = "$tmp/keys";

# /proc/keys with the 'psk' keys @keys: [id, description, owner's uid]
sub keys_hold {
    my (@keys) = @_;

    PVE::Tools::file_set_contents("$tmp/keys", join('',
        "0a1b2c3d I------     1 perm 3f030000     0     0 keyring   .nvme: 1\n",
        map { "$_->[0] I--Q---     1 perm 3f010000  @{[$_->[2] // 0]}  @{[$_->[2] // 0]}"
            . " psk       $_->[1]: 32\n" } @keys));
}
keys_hold();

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

# what nvme-cli does per portal: connect (the default), refuse, or find the
# controller there already (another process connected it a moment ago)
my (%refuses, %already, @cmds, @probes, %secrets);
my $api = bless {}, 'FakeAuthApi';
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { $api };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { 'nqn.host1' };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_auth = sub {
    return {
        dhchap_secret => $secrets{dhchap},
        dhchap_ctrl   => $secrets{dhchapc},
        tls_psk       => $secrets{tlspsk},
    };
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_portal_reachable = sub {
    push @probes, "$_[0]:" . ($_[1] // 8009);
    return 1;
};
local *Time::HiRes::sleep = sub { $NOW += $_[0] };
# the plugin's wall-clock pauses (_pause) through the sleep() mocked above
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { sleep($_[0]) };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub {
    my ($cmd, %o) = @_;
    my $line = join(' ', @$cmd);
    push @cmds, $line;
    return if $line =~ /^nvme ns-rescan /;
    die "command '$line' failed: exit code 1\n" if $line =~ /ontapdevices/;
    my ($ip) = $line =~ m{^nvme connect(?:-all)? -t tcp -a (\S+)} or die "unexpected: $line\n";
    if ($refuses{$ip}) {
        $o{errfunc}->($_) for ('Failed to write to /dev/nvme-fabrics: Input/output error',
            "could not add new controller: failed to write to nvme-fabrics device ($HOST)");
        die "command '$line' failed: exit code 1\n";
    }
    if ($already{$ip}) {
        ctrl($ip);
        $o{errfunc}->('already connected');
        die "command '$line' failed: exit code 1\n";
    }
    ctrl($ip);
};
use warnings 'redefine';

my $scfg = { mgmt_ip => '10.0.0.1', vserver => 'svm1', subsystem => 'pve',
    ontap_portal => '10.1.0.1', ontap_portal2 => '10.1.0.2' };

sub reset_all {
    remove_tree("$sys/class/nvme", "$sys/class/block", "$tmp/run");
    %refuses = %already = ();
    (@cmds, @probes, @FakeAuthApi::calls) = ();
    $FakeAuthApi::subsys = { uuid => 's-1', name => 'pve', target_nqn => $NQN };
    $NOW = ($NOW // 1_800_000_000) + 86400;
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_invalidate_api_cache('st1');
}

# _nvme_ensure_connected of storage st1, with the subsystem NQN $o{nqn}
sub ensure {
    my (%o) = @_;

    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    my @failed = PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_ensure_connected(
        $scfg, exists($o{api}) ? $o{api} : $api,
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_connect_opts('st1', $scfg),
        'st1', undef, $o{nqn}, 1,
    );

    return (join('', @warnings), @failed);
}

my $connect = sub {
    return "nvme connect -t tcp -a $_[0] -s 4420 -n $NQN --dhchap-secret $HOST"
        . " --dhchap-ctrl-secret $CTRL";
};

# -- without a controller secret: connect-all, as before -----------------------------

reset_all();
%secrets = (dhchap => $HOST);
ctrl('10.1.0.1');
my ($warn, @failed) = ensure(nqn => $NQN);
is_deeply(\@cmds, ["nvme connect-all -t tcp -a 10.1.0.2 --dhchap-secret $HOST"],
    'host secret only: connect-all with it');
is_deeply(\@probes, ['10.1.0.2:8009'], '... after a probe of the discovery port');
is_deeply([$warn, @failed], [''], '... quietly, nothing failed');

reset_all();
%secrets = (dhchapc => $CTRL);
ctrl('10.1.0.1');
ensure(nqn => $NQN);
is_deeply(\@cmds, ['nvme connect-all -t tcp -a 10.1.0.2'],
    'controller secret without a host secret: not used, as on ONTAP');

# -- with one: each portal by the subsystem's NQN ----------------------------------------

reset_all();
%secrets = (dhchap => $HOST, dhchapc => $CTRL);
($warn, @failed) = ensure(nqn => $NQN);
is_deeply(\@cmds, [map { $connect->($_) } '10.1.0.1', '10.1.0.2'],
    'controller secret: nvme connect to the subsystem, portal by portal');
ok(!grep({ /connect-all/ } @cmds), '... never connect-all');
is_deeply(\@probes, ['10.1.0.1:4420', '10.1.0.2:4420'], '... after a probe of the I/O port');
is_deeply([$warn, @failed], [''], '... quietly, nothing failed');
is_deeply(\@FakeAuthApi::calls, [], '... the NQN known: ONTAP not asked');

reset_all();
%secrets = (dhchap => $HOST, dhchapc => $CTRL);
$scfg->{nvme_tls} = 1;
$secrets{tlspsk} = 'NVMeTLSkey-1:01:cHNr:';
ctrl('10.1.0.1');
ensure(nqn => $NQN);
is_deeply(\@cmds, [$connect->('10.1.0.2') . ' --tls'], '... with TLS');
delete $scfg->{nvme_tls};
delete $secrets{tlspsk};

# -- TLS: each portal by the subsystem's NQN too ------------------------------------------
# nvme-cli gives --tls to the discovery controller of a connect-all, whose
# handshake needs a PSK for the discovery NQN, which no node has

$scfg->{nvme_tls} = 1;

reset_all();
%secrets = (tlspsk => 'NVMeTLSkey-1:01:cHNr:');
($warn, @failed) = ensure(nqn => $NQN);
is_deeply(\@cmds, [map { "nvme connect -t tcp -a $_ -s 4420 -n $NQN --tls" }
    '10.1.0.1', '10.1.0.2'], 'TLS alone: nvme connect to the subsystem, portal by portal');
ok(!grep({ /connect-all/ } @cmds), '... never connect-all');
is_deeply(\@probes, ['10.1.0.1:4420', '10.1.0.2:4420'], '... after a probe of the I/O port');
is_deeply([$warn, @failed], [''], '... quietly, nothing failed');

reset_all();
%secrets = (dhchap => $HOST, tlspsk => 'NVMeTLSkey-1:01:cHNr:');
ctrl('10.1.0.1');
($warn, @failed) = ensure(nqn => $NQN);
is_deeply(\@cmds, ["nvme connect -t tcp -a 10.1.0.2 -s 4420 -n $NQN --dhchap-secret $HOST --tls"],
    'TLS and a host secret: nvme connect with the host secret, no controller secret');
is_deeply([$warn, @failed], [''], '... quietly, nothing failed');

reset_all();
%secrets = (tlspsk => 'NVMeTLSkey-1:01:cHNr:');
ctrl('10.1.0.1');
$already{'10.1.0.2'} = 1;
($warn, @failed) = ensure(nqn => $NQN);
is_deeply([$warn, @failed], [''], 'TLS, already connected: taken for connected');

reset_all();
%secrets = (tlspsk => 'NVMeTLSkey-1:01:cHNr:');
($warn, @failed) = ensure(nqn => undef);
is_deeply(\@FakeAuthApi::calls, ['get_subsystem pve'], 'TLS, NQN unknown: asked of ONTAP');
is_deeply(\@cmds, [map { "nvme connect -t tcp -a $_ -s 4420 -n $NQN --tls" }
    '10.1.0.1', '10.1.0.2'], '... and used');

reset_all();
%secrets = (tlspsk => 'NVMeTLSkey-1:01:cHNr:');
$FakeAuthApi::subsys = undef;
($warn, @failed) = ensure(nqn => undef);
is_deeply(\@cmds, [], '... nowhere to be found: nothing run, no connect-all');
like($failed[0], qr/^10\.1\.0\.1: the subsystem's NQN is unknown, which a connect with TLS/,
    '... saying why');

# the PSK named by its key serial: the kernel's lookup takes the first key whose
# description starts with 'NVMe1R<hash> <host NQN> <subsystem NQN>', which a
# key of a subsystem whose NQN extends this one's matches too
my $D256 = 'vqJbBcMGzYRZKHbkVbwhBw2/5tPq3WoUM4Ae0Hy1Jjo=';
my $D384 = 'S' x 64;
for my $case (
    ['the PSK of this node and the subsystem', [['0a000001', "NVMe1R01 nqn.host1 $NQN $D256"]],
        '0x0a000001'],
    ['... next to one of a subsystem whose NQN extends it',
        [['0b000002', "NVMe1R02 nqn.host1 ${NQN}2 $D384"],
            ['0a000001', "NVMe1R01 nqn.host1 $NQN $D256"]], '0x0a000001'],
    ['... next to one of another hash: SHA-384 first, as the kernel takes them',
        [['0a000001', "NVMe1R01 nqn.host1 $NQN $D256"],
            ['0c000003', "NVMe1R02 nqn.host1 $NQN $D384"]], '0x0c000003'],
    ['two of one hash, which holds the configured PSK unknown: none named',
        [['0a000001', "NVMe1R01 nqn.host1 $NQN $D256"],
            ['0d000004', "NVMe1R01 nqn.host1 $NQN " . ('A' x 43) . '=']], undef],
    ['another user\'s key only: none named',
        [['0e000005', "NVMe1R01 nqn.host1 $NQN $D256", 1000]], undef],
    ['a key of another subsystem only: none named',
        [['0b000002', "NVMe1R02 nqn.host1 ${NQN}2 $D384"]], undef],
) {
    my ($what, $keys, $id) = @$case;
    reset_all();
    %secrets = (tlspsk => 'NVMeTLSkey-1:01:cHNr:');
    keys_hold(@$keys);
    ctrl('10.1.0.1');
    ($warn, @failed) = ensure(nqn => $NQN);
    is_deeply(\@cmds, ["nvme connect -t tcp -a 10.1.0.2 -s 4420 -n $NQN --tls"
        . (defined($id) ? " --tls-key $id" : '')], "TLS, $what");
}

# A key whose description is the identity of the configured PSK holds it
# (see _tls_psk_derive): it is the one named, whatever else is there (a key
# an earlier release had nvme-cli derive from it, which ONTAP refuses, keys
# loaded by hand). Without it, the rules above.
my $PSK = 'NVMeTLSkey-1:01:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh+KfiaR:';
my ($OURS) = PVE::Storage::Custom::OntapNvmeTcpPlugin::_tls_psk_derive($PSK, 'nqn.host1', $NQN, 0);
my ($COMPAT) =
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_tls_psk_derive($PSK, 'nqn.host1', $NQN, 1);
for my $case (
    ['the configured PSK\'s key next to the one nvme-cli 2.13 derived from it: named',
        [['0a000001', $COMPAT], ['0a000002', $OURS]], '0x0a000002'],
    ['... next to another of its hash', [['0a000002', $OURS], ['0d000004',
        "NVMe1R01 nqn.host1 $NQN " . ('A' x 43) . '=']], '0x0a000002'],
    ['... next to one of SHA-384', [['0c000003', "NVMe1R02 nqn.host1 $NQN $D384"],
        ['0a000002', $OURS]], '0x0a000002'],
    ['... another user\'s: the rules above', [['0a000001', $COMPAT],
        ['0e000005', $OURS, 1000]], '0x0a000001'],
    ['... not there: the same', [['0a000001', $COMPAT]], '0x0a000001'],
) {
    my ($what, $keys, $id) = @$case;
    reset_all();
    %secrets = (tlspsk => $PSK);
    keys_hold(@$keys);
    ctrl('10.1.0.1');
    ($warn, @failed) = ensure(nqn => $NQN);
    is_deeply(\@cmds, ["nvme connect -t tcp -a 10.1.0.2 -s 4420 -n $NQN --tls"
        . (defined($id) ? " --tls-key $id" : '')], "TLS, $what");
}
keys_hold();

# nvme_tls without a PSK is not TLS (see _connect_opts): connect-all, as before
reset_all();
%secrets = ();
ctrl('10.1.0.1');
ensure(nqn => $NQN);
is_deeply(\@cmds, ['nvme connect-all -t tcp -a 10.1.0.2'], 'nvme_tls without a PSK: connect-all');

delete $scfg->{nvme_tls};
%secrets = (dhchap => $HOST, dhchapc => $CTRL);

reset_all();
ctrl('10.1.0.1');
$already{'10.1.0.2'} = 1;
($warn, @failed) = ensure(nqn => $NQN);
is_deeply(\@cmds, [$connect->('10.1.0.2')], 'already connected: tried once');
is_deeply([$warn, @failed], [''], '... and taken for connected');

reset_all();
ctrl('10.1.0.1');
$refuses{'10.1.0.2'} = 1;
($warn, @failed) = ensure(nqn => $NQN);
like($warn, qr/^\Qnvme connect to 10.1.0.2: command 'nvme connect -t tcp -a 10.1.0.2 -s 4420 -n\E
    \Q $NQN --dhchap-secret <redacted> --dhchap-ctrl-secret <redacted>' failed: exit code 1:\E
    \Q Failed to write to \/dev\/nvme-fabrics: Input\/output error; could not add new\E
    \Q controller: failed to write to nvme-fabrics device (DHHC-1:<redacted>)\E$/mx,
    'refused: what nvme-cli said, secrets redacted');
like($warn, qr/\Q: 10.1.0.2 (nvme connect failed). VM I\/O goes on\E/, '... summed up');
is(scalar(@failed), 1, '... returned');
like($failed[0], qr/^10\.1\.0\.2: command 'nvme connect .* failed: exit code 1: Failed to write/,
    '... with the reason');
unlike(join('', $warn, @failed), qr/aG9zdHNlY3JldA|Y3RybHNlY3JldA/, '... never a secret');
is(scalar(grep { $_ eq $connect->('10.1.0.2') } @cmds), 1, '... never retried without it');

# -- an NQN no check recorded ----------------------------------------------------------

reset_all();
($warn, @failed) = ensure(nqn => undef);
is_deeply(\@FakeAuthApi::calls, ['get_subsystem pve'], 'NQN unknown: asked of ONTAP');
is_deeply(\@cmds, [map { $connect->($_) } '10.1.0.1', '10.1.0.2'], '... and used');

reset_all();
ctrl('10.1.0.1');
ensure(nqn => undef, api => undef);
is_deeply(\@cmds, [$connect->('10.1.0.2')],
    'management API down: the NQN of the live connection to the subsystem');

reset_all();
ctrl('10.1.0.1', 'live', 'nqn.1992-08.com.netapp:sn.bbb:subsystem.pve');
ctrl('10.1.0.1');
ensure(nqn => undef, api => undef);
is_deeply(\@cmds, [], '... not when two subsystems of that name are connected');

reset_all();
$FakeAuthApi::subsys = undef;
($warn, @failed) = ensure(nqn => undef);
is_deeply(\@cmds, [], 'NQN nowhere to be found: nothing run');
is(scalar(@failed), 2, '... both portals failed');
like($failed[0], qr/^10\.1\.0\.1: the subsystem's NQN is unknown, which a connect with TLS/,
    '... saying why');
like($warn, qr/no live NVMe\/TCP path to subsystem 'pve' on this node/, '... warned');

# -- activation: the failure, not a device that did not show up -------------------------

$FakeAuthApi::ns = { uuid => $UUID, name => '/vol/vm_100_disk_0/vm_100_disk_0',
    status => { state => 'online' } };
my $path = sub {
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    my $ok = eval { $P->activate_volume('st1', $scfg, 'vm-100-disk-0', undef, {}) };
    return ($@, $ok, join('', @warnings));
};

reset_all();
%refuses = ('10.1.0.1' => 1, '10.1.0.2' => 1);
my $start = $NOW;
my ($err) = $path->();
like($err, qr/^\QNVMe device for namespace '\/vol\/vm_100_disk_0\/vm_100_disk_0' (uuid=$UUID)\E
    \Q not visible: this node has no path to subsystem 'pve', and connecting failed:\E
    \Q 10.1.0.1: command 'nvme connect -t tcp -a 10.1.0.1 \E/x,
    'no path, connect refused: activation says so');
like($err, qr/; 10\.1\.0\.2: command 'nvme connect /, '... for each portal');
unlike($err, qr/aG9zdHNlY3JldA|Y3RybHNlY3JldA/, '... never a secret');
is($NOW, $start, '... without waiting for a device that cannot show up');
ok(!grep({ /ns-rescan/ } @cmds), '... nor rescanning');

reset_all();
ctrl('10.1.0.1');
$refuses{'10.1.0.2'} = 1;
$start = $NOW;
($err) = $path->();
like($err, qr/\Q not visible on this node after fabric rescan - connecting the portals without\E
    \Q a path failed: 10.1.0.2: command 'nvme connect \E/x,
    'another path up, the device does not show: waited, then the failure said too');
is($NOW - $start, 15, '... after the usual wait');

reset_all();
ctrl('10.1.0.1');
ctrl('10.1.0.2');
($err) = $path->();
like($err, qr/after fabric rescan - check NVMe\/TCP connectivity to the ONTAP data LIFs$/,
    'every portal reached, no device: as before');

# path() says the same, but answers (see plugin_path_lenient.t)
reset_all();
%refuses = ('10.1.0.1' => 1, '10.1.0.2' => 1);
my $warn_path = '';
{
    local $SIG{__WARN__} = sub { $warn_path .= $_[0] };
    my $dev = eval { scalar($P->path($scfg, 'vm-100-disk-0', 'st1')) };
    is($dev, '/dev/ontapnvme-unavailable/st1/vm_100_disk_0', 'path(): a placeholder');
}
like($warn_path, qr/\Qhas no device on this node (NVMe device for namespace\E.*\Q not visible:\E
    \Q this node has no path to subsystem 'pve', and connecting failed: 10.1.0.1: command\E/x,
    '... and the reason');

# -- redaction ----------------------------------------------------------------------------

is(PVE::Storage::Custom::OntapNvmeTcpPlugin::_redact(
    "Invalid key header '$HOST' --dhchap-secret $HOST x"),
    "Invalid key header 'DHHC-1:<redacted>' --dhchap-secret <redacted> x",
    'a key nvme-cli echoes is redacted too');
is(PVE::Storage::Custom::OntapNvmeTcpPlugin::_redact(
    "command 'nvme connect --dhchap-secret 'DHHC-1:00:aG9z+/dA==:' --dhchap-ctrl-secret"
    . " 'DHHC-1:00:Y3Ry+/bA==:'' failed"),
    "command 'nvme connect --dhchap-secret '<redacted>' --dhchap-ctrl-secret '<redacted>''"
    . " failed", '... as is one PVE::Cmd quoted, its quotes kept');

done_testing();
