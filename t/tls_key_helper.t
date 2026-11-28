#!/usr/bin/perl

# The ontapnvme-tls-key helper: --help prints the usage once, on stdout, and
# succeeds; a bad option or a wrong number of arguments print it on stderr
# and fail with 2. What it runs, tls_key_cli: an ontapnvme storage with
# nvme_tls and nvme_tls_psk, and a subsystem NQN, or it fails saying which
# is missing; the PSK loaded into the keyring as the activation loads it
# (see t/plugin_tls_keyring.t): its key's serial and identity said, never a
# key; a key of another PSK for this node and the subsystem left alone,
# listed, with exit code 3; the key nvme-cli 2.13 derived from this PSK
# replaced. An argument that looks like a key, given in the place of
# another, is not said back. The storage configuration, the secret, /proc/keys (a file in a
# temporary directory), keyctl and nvme-cli are stand-ins; nothing touches
# the keyring or /etc/pve. Needs PVE::Storage (a PVE node).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use File::Temp ();
use MIME::Base64 ();
use Test::More;

BEGIN {
    eval {
        require PVE::Storage;
        require PVE::Storage::Custom::OntapNvmeTcpPlugin;
        1;
    } or plan skip_all => 'needs PVE::Storage and the PVE modules it loads (a PVE node)';
}

use NoPmxcfs;

my $root = "$FindBin::Bin/..";
my $helper = "$root/bin/ontapnvme-tls-key";

sub run_helper {
    my (@args) = @_;

    my ($out, $err) = ('', '');
    my $rc = PVE::Tools::run_command(
        [$^X, "-I$root", $helper, @args],
        outfunc => sub { $out .= "$_[0]\n" },
        errfunc => sub { $err .= "$_[0]\n" },
        noerr => 1,
    );
    return ($rc, $out, $err);
}

sub usages { my ($text) = @_; return scalar(() = $text =~ /^usage: ontapnvme-tls-key /mg) }

for my $opt ('--help', '-h') {
    my ($rc, $out, $err) = run_helper($opt);
    is($rc, 0, "$opt succeeds");
    is(usages($out), 1, '... the usage once, on stdout');
    is($err, '', '... nothing on stderr');
}

for my $case ([], ['st1'], ['st1', 'nqn.x', 'more'], ['--bogus', 'nqn.x'], ['st1', '-n']) {
    my $what = @$case ? join(' ', @$case) : 'no arguments';
    my ($rc, $out, $err) = run_helper(@$case);
    is($rc, 2, "$what: fails with 2");
    is(usages($err), 1, '... the usage once, on stderr');
    is($out, '', '... nothing on stdout');
}

# another user than root: refused before anything is read (a copy of the
# helper that user can read; it loads no module before the check)
SKIP: {
    skip 'needs runuser and the user nobody', 3
        if !-x '/usr/sbin/runuser' || !defined(getpwnam('nobody'));
    my $dir = File::Temp::tempdir(CLEANUP => 1);
    chmod(0755, $dir);
    PVE::Tools::file_set_contents("$dir/helper", PVE::Tools::file_get_contents($helper), 0644);
    my ($out, $err) = ('', '');
    my $rc = PVE::Tools::run_command(
        ['/usr/sbin/runuser', '-u', 'nobody', '--', $^X, "$dir/helper", 'st1', 'nqn.x'],
        outfunc => sub { $out .= "$_[0]\n" },
        errfunc => sub { $err .= "$_[0]\n" },
        noerr => 1,
    );
    is($rc, 1, 'not root: fails with 1');
    is($err, "ontapnvme-tls-key: run it as root\n", '... saying so');
    is($out, '', '... nothing on stdout');
}

# -- tls_key_cli ------------------------------------------------------------------

my $HOST = 'nqn.2014-08.org.nvmexpress:uuid:0000-host1';
my $SUB = 'nqn.1992-08.com.netapp:sn.aaa:subsystem.pve';
# a PSK of bytes 0 to 31, its identity and TLS PSK for $HOST and $SUB (see
# t/plugin_tls_keyring.t), and its identity as nvme-cli 2.13 derives it
my $PSK = 'NVMeTLSkey-1:01:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh+KfiaR:';
my $V1 = "NVMe1R01 $HOST $SUB joUsEapvei1TaemOLcVDgAW5LF56NffdYXNIllqyu88=";
my $TLS = pack('H*', '461e5f6284cf3cb9d5df2f50ed576438f794b4cc9661a201e066d72bb632998e');
my $V1_COMPAT = "NVMe1R01 $HOST $SUB VqZHovUrbzte9uHK0K5zOT3ASGpKdhy0v1cUlSZSIVk=";
my $V1_OLD = "NVMe1R01 $HOST $SUB 0ldD1g3st0ldD1g3st0ldD1g3st0ldD1g3st0ldD1g3=";

my $tmp = File::Temp::tempdir(CLEANUP => 1);
$PVE::Storage::Custom::OntapNvmeTcpPlugin::PROC_KEYS = "$tmp/keys";

# the keyring: [id, description]
my @held;
sub keys_hold {
    my (@keys) = @_;

    @held = @keys;
    PVE::Tools::file_set_contents("$tmp/keys", join('',
        "0a1b2c3d I------     1 perm 3f030000     0     0 keyring   .nvme: "
            . (@held ? scalar(@held) : 'empty') . "\n",
        map { "$_->[0] $_->[1]     1 perm 3f010000     0     0 psk       $_->[2]: 32\n" }
            @held));
}

my %cfg = (ids => {
    st1   => { type => 'ontapnvme', nvme_tls => 1 },
    nopsk => { type => 'ontapnvme', nvme_tls => 1 },
    notls => { type => 'ontapnvme' },
    nfs1  => { type => 'nfs', nvme_tls => 1 },
});
my (@cmds, @added, $add_fails);
no warnings 'redefine';
local *PVE::Storage::config = sub { \%cfg };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_auth = sub {
    return { tls_psk => $_[0] eq 'nopsk' ? undef : $PSK };
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { $HOST };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub {
    my ($cmd, %o) = @_;
    my $line = join(' ', @$cmd);
    if ($cmd->[0] eq 'keyctl' && $cmd->[5] =~ /\bkeyctl revoke\b/) {
        my ($hit) = grep { hex($_->[0]) == $cmd->[-2] } @held;
        push @cmds, 'keyctl revoke ' . ($hit ? $hit->[2] : $cmd->[-2]);
        $hit->[1] = 'IR-Q---' if $hit;
        keys_hold(@held);
        return;
    }
    if ($cmd->[0] eq 'keyctl') {
        push @cmds, "keyctl add $cmd->[-2]";
        push @added, MIME::Base64::decode_base64($o{input});
        if ($add_fails) {
            $o{errfunc}->('add_key: Key was rejected by service');
            die "command '$line' failed: exit code 1\n";
        }
        $o{outfunc}->('205152046');
        keys_hold((grep { $_->[2] ne $cmd->[-2] } @held), ['0c3a5f2e', 'I--Q---', $cmd->[-2]]);
        return;
    }
    push @cmds, $line;
    die "unexpected command '$line'\n";
};
use warnings 'redefine';

sub cli {
    my (@args) = @_;

    @cmds = ();
    @added = ();
    my $out = '';
    open(my $fh, '>', \$out) or die;
    my $old = select($fh);
    my $rc = eval { PVE::Storage::Custom::OntapNvmeTcpPlugin::tls_key_cli(@args) };
    my $err = $@;
    select($old);
    close($fh);

    return ($rc, $out, $err);
}

keys_hold();
my ($rc, $out, $err) = cli('st1', $SUB);
is($err, '', 'the PSK not in the keyring');
is($rc, 0, '... exit code 0');
is($out, "loaded: key 0x0c3a5f2e, identity $V1\n", '... loaded, its serial and identity said');
is_deeply(\@cmds, ["keyctl add $V1"], '... added under its identity');
is(unpack('H*', $added[0]), unpack('H*', $TLS), '... the TLS PSK derived from it');

($rc, $out, $err) = cli('st1', $SUB);
is($rc, 0, 'the PSK there: exit code 0');
is($out, "already loaded: key 0x0c3a5f2e, identity $V1\n", '... said so');
is_deeply(\@cmds, [], '... nothing run');

keys_hold(['00000300', 'I--Q---', $V1_COMPAT]);
($rc, $out, $err) = cli('st1', $SUB);
is($rc, 0, 'the key nvme-cli 2.13 derived from the PSK: exit code 0');
is($out, "loaded: key 0x0c3a5f2e, identity $V1\n", '... the right one loaded');
is_deeply(\@cmds, ["keyctl add $V1", "keyctl revoke $V1_COMPAT"], '... that one revoked');

keys_hold(['00000300', 'I--Q---', $V1_OLD]);
($rc, $out, $err) = cli('st1', $SUB);
is($rc, 3, 'a key of another PSK: exit code 3');
is($out, "not loaded: the keyring holds a key of another PSK for this node and subsystem,"
    . " which its connections may be using; revoke it first if the host entry on ONTAP has"
    . " the storage's PSK now\n  $V1_OLD (0x00000300)\n", '... listed, left alone');
is_deeply(\@cmds, [], '... nothing run');

keys_hold();
$add_fails = 1;
($rc, $out, $err) = cli('st1', $SUB);
like($err, qr/^command 'keyctl session - sh -c .* sh \Q$V1\E 169552957' failed: exit code 1; /,
    'keyctl failed: the command');
like($err, qr/; add_key: Key was rejected by service\n\z/, '... and what keyctl said');
is($out, '', '... nothing printed');
$add_fails = 0;

for my $case (
    [['nfs1', $SUB], qr/^storage 'nfs1' is not an ontapnvme storage$/],
    [['notls', $SUB], qr/^storage 'notls' does not use NVMe\/TCP-TLS \(nvme_tls is not set\)$/],
    [['nopsk', $SUB], qr/^storage 'nopsk' has no NVMe\/TCP-TLS PSK \(nvme_tls_psk\)$/],
    [['none', $SUB], qr/^storage 'none' does not exist$/],
    [['st1', 'pve'], qr/^'pve' is not a subsystem NQN$/],
    [['st1', $PSK], qr/^'NVMeTLSkey-1:<redacted>' is not a subsystem NQN$/],
    [[$PSK, $SUB], qr/^'NVMeTLSkey-1:<redacted>' is not a storage ID$/],
    [['st 1', $SUB], qr/^'st 1' is not a storage ID$/],
    [['st1', "$SUB;reboot"], qr/^'\Q$SUB\E;reboot' is not a subsystem NQN$/],
    [['st1', "$SUB "], qr/is not a subsystem NQN$/],
) {
    my ($args, $re) = @$case;
    keys_hold();
    ($rc, $out, $err) = cli(@$args);
    like($err, $re, "refused: @$args");
    is_deeply(\@cmds, [], '... nothing run');
}

for my $text ($out, $err) {
    unlike($text, qr/NVMeTLSkey-1|AAECAwQF/, 'never the PSK');
}

# a task stopped while keyctl runs (as PVE's run_command says it): the abort
# ends the command in PVE's words alone
{
    my $run = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command;
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub {
        my ($cmd, %o) = @_;
        if ($cmd->[0] eq 'keyctl') {
            $o{errfunc}->('keyctl: some words');
            die "command '@$cmd' failed: interrupted by signal\n";
        }
        return $run->(@_);
    };
    use warnings 'redefine';
    keys_hold();
    ($rc, $out, $err) = cli('st1', $SUB);
    is($err, "interrupted by signal\n", 'the task stopped while keyctl runs: the abort dies');
}

done_testing();
