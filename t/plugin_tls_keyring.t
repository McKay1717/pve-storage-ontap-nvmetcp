#!/usr/bin/perl

# The NVMe/TCP-TLS PSK reaches the kernel keyring (.nvme) as the plugin
# derives it from the configured PSK and both NQNs, as the NVMe/TCP
# specification says (RFC 8446's HKDF-Expand-Label): the libnvme of Debian 13
# (1.13, behind nvme-cli 2.13) derives it with an older encoding, which ONTAP
# refuses (defect 24 of a lab run, its cause found by a hand-made key that
# ONTAP 9.18.1P5 took). The derivation is checked against libnvme's public
# identity vectors, and the TLS PSKs against a reference implementation of
# the specification outside this module (the one the lab's key came from
# gives the same). The key is added by keyutils' keyctl, in a session
# keyring of its own, from base64 on standard input: only when /proc/keys
# shows no usable version-1 PSK for this node's host NQN and the subsystem's
# NQN, or only the one libnvme 1.13 derived from this PSK (loaded by
# earlier releases), which is then replaced, or when the host entry was just
# added on ONTAP with it, older version-1 keys for them revoked then, each
# by its serial, with keyctl in a session that holds .nvme (as root may
# only view a key of .nvme it does not hold): the keys listed before the
# add, once the new one is listed. A key of another PSK is left alone. A
# failure is warned about, never with the key, at most hourly, with the
# command that loads it by hand (ontapnvme-tls-key); the TLS pre-flight
# wants a version-1 PSK for this host and subsystem. Only keys root owns
# count: a local user's key listed with such a description is neither
# taken for the PSK nor revoked. nvme_tls without a configured PSK is no TLS: its
# pre-flight is the one of releases before 1.4 (tlshd, and any NVMe PSK in
# the keyring, whoever's and of whatever version or subsystem), a failure
# says that the PSK is missing, and a pass is warned about.
# /proc/keys is a file in a temporary directory, keyctl, nvme-cli and
# systemctl are stand-ins; nothing touches the keyring, a device or /run.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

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

my $P = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $HOST = 'nqn.2014-08.org.nvmexpress:uuid:0000-host1';
my $SUB = 'nqn.1992-08.com.netapp:sn.aaa:subsystem.pve';
# a PSK of bytes 0 to 31, and its identity and TLS PSK for $HOST and $SUB
# as a reference implementation of the specification derives them, and as
# libnvme 1.13 does
my $PSK = 'NVMeTLSkey-1:01:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh+KfiaR:';
my $V1 = "NVMe1R01 $HOST $SUB joUsEapvei1TaemOLcVDgAW5LF56NffdYXNIllqyu88=";
my $TLS = pack('H*', '461e5f6284cf3cb9d5df2f50ed576438f794b4cc9661a201e066d72bb632998e');
my $V1_COMPAT = "NVMe1R01 $HOST $SUB VqZHovUrbzte9uHK0K5zOT3ASGpKdhy0v1cUlSZSIVk=";

my $tmp = File::Temp::tempdir(CLEANUP => 1);
$PVE::Storage::Custom::OntapNvmeTcpPlugin::PROC_KEYS = "$tmp/keys";
$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$tmp/run";

# a version-1 identity of an older PSK, and a version-0 one
my $V1_OLD = "NVMe1R01 $HOST $SUB 0ldD1g3st0ldD1g3st0ldD1g3st0ldD1g3st0ldD1g3=";
my $V0 = "NVMe0R01 $HOST $SUB";

# the .nvme keyring as the plugin is to name it to keyctl: its serial when
# /proc/keys lists it (keys_hold does, 0x0a1b2c3d), else its name
sub nvme_ring {
    my $keys = PVE::Tools::file_get_contents("$tmp/keys");
    return $keys =~ /^0a1b2c3d I------ .* keyring   \.nvme: (?:\d+|empty)$/m ? '169552957' : '%:.nvme';
}

# what the stand-in of keyctl was given: description and key of each add.
# The new key's serial is below 0x10000000: /proc/keys shows it with a
# leading 0 (8 hex digits).
my (@cmds, @added, $insert_fails, $revoke_fails, $tlshd_down, $loads, @held, $inserted, $meanwhile);
my $serial = 0x0c3a5f2e;
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { $HOST };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub {
    my ($cmd, %o) = @_;
    my $line = join(' ', @$cmd);
    if ($cmd->[0] eq 'systemctl') {
        push @cmds, $line;
        return $tlshd_down ? 3 : 0;
    }
    if ($cmd->[0] eq 'keyctl' && $cmd->[5] =~ /\bkeyctl revoke\b/) {
        # keyctl session - sh -c <script> sh <serial> <keyring>: revoked as
        # the kernel does, the key of that serial; the script holds .nvme,
        # of the serial /proc/keys shows
        die "unexpected command '$line'\n"
            if "@$cmd[1 .. 4]" ne 'session - sh -c' || $cmd->[5] !~ /\Akeyctl link "\$2" \@s /
            || $cmd->[-1] ne nvme_ring();
        my ($hit) = grep { hex($_->[0]) == $cmd->[-2] } @held;
        push @cmds, 'keyctl revoke ' . ($hit ? $hit->[2] : $cmd->[-2]);
        if ($revoke_fails) {
            # $revoke_fails 2: another process revoked it meanwhile
            $hit->[1] =~ s/^I-/IR/ if $hit && $revoke_fails == 2;
            keys_hold(@held);
            $o{errfunc}->($revoke_fails == 2
                ? 'keyctl_revoke: Key has been revoked' : 'keyctl_revoke: Permission denied');
            die "command '$line' failed: exit code 1\n";
        }
        $hit->[1] =~ s/^I-/IR/ if $hit;
        keys_hold(@held);
        return;
    }
    if ($cmd->[0] eq 'keyctl') {
        # keyctl session - sh -c <script> sh <description> <keyring>, the key
        # in base64 on stdin
        die "unexpected command '$line'\n" if $cmd->[-1] ne nvme_ring();
        my $desc = $cmd->[-2];
        push @cmds, "keyctl add $desc";
        push @added, [$desc, MIME::Base64::decode_base64($o{input} // '')];
        if ($insert_fails) {
            $o{errfunc}->('keyctl_read_alloc: Required key not available');
            die "command '$line' failed: exit code 1\n";
        }
        # what the kernel does: a key of the very same description in .nvme
        # is displaced by the new one ($inserted: one listed with another
        # description)
        my $new = $inserted // $desc;
        @held = grep { $_->[2] ne $new } @held;
        $o{outfunc}->($serial);
        # $meanwhile: a key another process adds while this one runs
        keys_hold(@held, [sprintf('%08x', $serial), 'I--Q---', $new], $meanwhile // ())
            if $loads;
        return;
    }
    push @cmds, $line;
    die "unexpected command '$line'\n";
};
use warnings 'redefine';

# /proc/keys with keys @keys: a description, or [id, flags, description,
# owner's uid (0 without it)]; a key of another user lets others view it, as
# root's /proc/keys then lists it
sub keys_hold {
    my (@keys) = @_;

    my $id = 0x200;
    @held = map { ref($_) ? [@$_] : [sprintf('%08x', $id++), 'I--Q---', $_] } @keys;
    # as the kernel lists a keyring: the keys it holds, or 'empty'
    my $text = "0a1b2c3d I------     1 perm 3f030000     0     0 keyring   .nvme: "
        . (@held ? scalar(@held) : 'empty') . "\n";
    for (@held) {
        my $uid = $_->[3] // 0;
        my $perm = $uid ? '3f3f0001' : '3f010000';
        $text .= "$_->[0] $_->[1]     1 perm $perm  $uid  $uid psk       $_->[2]: 32\n";
    }
    PVE::Tools::file_set_contents("$tmp/keys", $text);
}

sub insert {
    my ($replace, $psk) = @_;

    @cmds = ();
    @added = ();
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_tls_keyring_insert(
        'st1', $SUB, $HOST, $psk // $PSK, $replace,
    );

    return join('', @warnings);
}

my $insert_cmd = "keyctl add $V1";

# -- the derivation -----------------------------------------------------------------

my $derive = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_tls_psk_derive;
# libnvme's test vectors (test/psk.c): a key of 32 bytes (SHA-256) and one of
# 48 (SHA-384), the identities after its fix of July 2025 and before it
my $k32 = pack('H*', '5512DBB6737D0106F65975B773DFB011FFC344BCF442E2DD6D8BC4870B5D5B03');
my $k48 = $k32 . pack('H*', 'FFC344BCF442E2DD6D8BC4870B5D5B03');
my $text = sub {
    my ($hash, $key) = @_;
    return "NVMeTLSkey-1:$hash:" . MIME::Base64::encode_base64(
        $key . pack('V', PVE::Storage::Custom::OntapNvmeTcpPlugin::_crc32($key)), '') . ':';
};
is($text->('01', $k32), 'NVMeTLSkey-1:01:VRLbtnN9AQb2WXW3c9+wEf/DRLz0QuLdbYvEhwtdWwNf9LrZ:',
    'libnvme\'s SHA-256 key in interchange format');
for my $v (
    ['01', $k32, 0, 'iSbjiStwJ/1TrTvDlt2fjFmzvsytOJelidNnA+X5lEU=',
        '8fc3c0badfd4c0c66fa3ca33aadd0314f85536cc9bc47338b60f3e6e563786ca'],
    ['02', $k48, 0, 'QhW2+Rp6RzHlNtCslyRxMnwJ11tKKhz8JCAQpQ+XUD8f9td1VeH5h53yz2wKJG1a',
        'a2b2f943f479fc682555cec89857c80ed004ce92f32a973d5764155bb7e36b17a85368a0666d250a'
            . 'fac9282dda2e62ca'],
    ['01', $k32, 1, '66GuqV08TsAGII39teWUfwQwizjv06Jy8jOcX3NAAzM=',
        'b9f5ab2a41ba6e72a23a12066302a2f775fa6c0942c8e0b18ca8ac07edf305e2'],
    ['02', $k48, 1, 'RsKmYJ3nAn1ApjjMloJFbAkLPivONDAX/xW327YBUsn2eGShXSjCZvBaOxscLqmz',
        'fcefe2e2a2e682b1447dcabf1ec268f78f08c63cd075753abcc8bda2c5c34d48d3014aa8d76ad801'
            . '07e4f5c9f27e2149'],
) {
    my ($hash, $key, $compat, $digest, $tls) = @$v;
    my $what = ($compat ? 'libnvme before its fix' : 'RFC 8446') . ", hash $hash";
    my ($id, $psk) = $derive->($text->($hash, $key), 'nqn.psk-test-host', 'nqn.psk-test-subsys',
        $compat);
    is($id, "NVMe1R$hash nqn.psk-test-host nqn.psk-test-subsys $digest",
        "$what: libnvme's identity");
    is(unpack('H*', $psk), $tls, '... and the reference TLS PSK');
}
my ($id, $psk) = $derive->($PSK, $HOST, $SUB, 0);
is($id, $V1, 'this test\'s PSK: its identity');
is(unpack('H*', $psk), unpack('H*', $TLS), '... and its TLS PSK');
is(($derive->($PSK, $HOST, $SUB, 1))[0], $V1_COMPAT, '... and its identity before libnvme\'s fix');
for my $bad (
    ['NVMeTLSkey-1:00:' . substr($PSK, 16), qr/not an NVMe\/TCP-TLS PSK in interchange format/],
    ['NVMeTLSkey-1:02:' . substr($PSK, 16), qr/holds a key of 32 bytes where hash identifier 02/],
    ['NVMeTLSkey-1:01:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh+KfiaS:', qr/fails its checksum/],
) {
    my ($p, $re) = @$bad;
    eval { $derive->($p, $HOST, $SUB, 0) };
    like($@, $re, "refused: $p");
}

# -- when the key is loaded ------------------------------------------------------

$NOW = 1_800_000_000;
keys_hold();
my $warn = insert(0);
is_deeply(\@cmds, [$insert_cmd], 'keyring without the PSK: added under its identity');
is(unpack('H*', $added[0][1]), unpack('H*', $TLS),
    '... the TLS PSK derived from it, not the configured one');
is($warn, '', '... quietly');

keys_hold($V1);
insert(0);
is_deeply(\@cmds, [], 'version-1 PSK for the host and the subsystem there: left alone');

keys_hold($V0);
insert(0);
is_deeply(\@cmds, [$insert_cmd], 'version-0 PSK only (nvme-cli\'s default): inserted as version 1');

keys_hold(['00000300', 'IR-Q---', $V1]);
insert(0);
is_deeply(\@cmds, [$insert_cmd], 'a revoked version-1 PSK does not count');

PVE::Tools::file_set_contents("$tmp/keys", "00000300 I--Q---     1 expd 3f010000     0     0"
    . " psk       $V1: 32\n");
insert(0);
is_deeply(\@cmds, [$insert_cmd], '... nor an expired one');

keys_hold("NVMe1R01 $HOST nqn.1992-08.com.netapp:sn.aaa:subsystem.other abcd=",
    "NVMe1R01 nqn.host2 $SUB abcd=", "NVMe1R01 $HOST ${SUB}x abcd=");
insert(0);
is_deeply(\@cmds, [$insert_cmd], 'PSKs for other subsystems or hosts only: inserted');

keys_hold($V1);
insert(1);
is_deeply(\@cmds, [$insert_cmd], 'host entry just added: inserted, replacing what is there');

PVE::Tools::file_set_contents("$tmp/keys", "0a1b2c3d I------ 1 perm 3f030000 0 0 user"
    . " $V1: 32\n");
insert(0);
is_deeply(\@cmds, [$insert_cmd], 'a key of another type does not count');

# -- the key nvme-cli 2.13 derived: replaced -----------------------------------------
#
# Releases before 1.4-6 had nvme-cli load the key: the libnvme of Debian 13
# derives it with the encoding of before its fix, and ONTAP refuses it.
# When it is the only version-1 key for the host and the subsystem, the
# right one is loaded and it is revoked. A key of another PSK is left
# alone, even next to it: it may be the one the host entry on ONTAP holds
# while a PSK change is applied node by node.

$loads = 1;
keys_hold(['00000300', 'I--Q---', $V1_COMPAT]);
$warn = insert(0);
is_deeply(\@cmds, [$insert_cmd, "keyctl revoke $V1_COMPAT"],
    'the key nvme-cli 2.13 derived from this PSK: the right one loaded, that one revoked');
is($warn, '', '... quietly');
ok((grep { $_->[2] eq $V1 && $_->[1] !~ /R/ } @held), '... the new key left alone');
ok((grep { $_->[2] eq $V1_COMPAT && $_->[1] =~ /R/ } @held), '... the old one revoked');

keys_hold(['00000300', 'I--Q---', $V1_COMPAT]);
$revoke_fails = 1;
$warn = insert(0);
like($warn, qr/^\Qstorage 'st1': cannot revoke an older NVMe\/TCP-TLS PSK of this node\E/,
    '... its revoke failed: warned');
$revoke_fails = 0;

keys_hold(['00000300', 'I--Q---', $V1_COMPAT]);
$revoke_fails = 2;
$warn = insert(0);
is($warn, '', '... another process revoked it meanwhile: not warned');
$revoke_fails = 0;
keys_hold(['00000300', 'I--Q---', $V1_COMPAT]);
$revoke_fails = 1;
$warn = insert(0);
$revoke_fails = 0;
@cmds = ();
insert(0);
is_deeply(\@cmds, [], '... then the right one is there: nothing more');

keys_hold(['00000300', 'I--Q---', $V1_OLD]);
insert(0);
is_deeply(\@cmds, [], 'a key of another PSK: left alone, the PSK not loaded');

keys_hold(['00000300', 'I--Q---', $V1_COMPAT], ['00000301', 'I--Q---', $V1_OLD]);
insert(0);
is_deeply(\@cmds, [], '... even next to the key nvme-cli 2.13 derived from this PSK');

keys_hold(['00000300', 'I--Q---', $V1_COMPAT], ['00000301', 'I--Q---', $V1]);
insert(0);
is_deeply(\@cmds, [], 'the right key there, next to that one: nothing done (see the connect)');

keys_hold(['00000300', 'I--Q---', $V1_COMPAT]);
$warn = insert(1);
is_deeply(\@cmds, [$insert_cmd, "keyctl revoke $V1_COMPAT"], 'host entry just added: the same');

# only the keys checked before the add are revoked: not one of another PSK
# that another process loads meanwhile
keys_hold(['00000300', 'I--Q---', $V1_COMPAT]);
$meanwhile = ['00000301', 'I--Q---', $V1_OLD];
insert(0);
is_deeply(\@cmds, [$insert_cmd, "keyctl revoke $V1_COMPAT"],
    'a key of another PSK loaded meanwhile: left alone');
ok((grep { $_->[2] eq $V1_OLD && $_->[1] !~ /R/ } @held), '... not revoked');
$meanwhile = undef;
$loads = 0;

# -- the scripts that add and revoke a key ---------------------------------------------
#
# Run as they are, with a stand-in of keyctl that runs the script of
# 'session' in a session of its own, keeps what padd reads, says what it was
# asked, and refuses padd and revoke in a session that does not hold .nvme,
# as the kernel refuses root a key of .nvme it does not hold

{
    my $bin = "$tmp/bin";
    mkdir $bin;
    PVE::Tools::file_set_contents("$bin/keyctl", <<'EOF_KEYCTL', 0755);
#!/bin/sh
echo "$*" >> "$KEYCTL_DIR/log"
held() { [ -n "$KEYCTL_SESSION" ] && [ -e "$KEYCTL_DIR/holds.$KEYCTL_SESSION" ] ||
    { echo "keyctl_$1: Permission denied" >&2; exit 1; }; }
case "$1" in
session) shift 2; KEYCTL_SESSION=$$; export KEYCTL_SESSION; exec "$@" ;;
link) [ "$3" = '@s' ] && [ -n "$KEYCTL_SESSION" ] &&
    : > "$KEYCTL_DIR/holds.$KEYCTL_SESSION" && echo 1 ;;
padd) held add; cat > "$KEYCTL_DIR/padd"; [ -n "$KEYCTL_FAIL" ] && { echo 'add_key: Key was rejected by service' >&2; exit 1; }; echo 205152046 ;;
setperm) held setperm ;;
revoke) held revoke; [ -z "$KEYCTL_FAIL" ] || { echo 'keyctl_revoke: Key has been revoked' >&2; exit 1; } ;;
*) exit 1 ;;
esac
EOF_KEYCTL
    local $ENV{KEYCTL_DIR} = $tmp;
    local $ENV{PATH} = "$bin:$ENV{PATH}";
    local $ENV{KEYCTL_FAIL};
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = \&PVE::Tools::run_command;
    use warnings 'redefine';

    # the stand-in itself: what it refuses
    unlink("$tmp/log");
    PVE::Tools::run_command(['keyctl', 'revoke', '205152046'], noerr => 1,
        errfunc => sub { }, outfunc => sub { });
    PVE::Tools::run_command(['keyctl', 'session', '-', 'keyctl', 'revoke', '205152046'],
        noerr => 1, errfunc => sub { }, outfunc => sub { });
    is(PVE::Tools::file_get_contents("$tmp/log"),
        "revoke 205152046\nsession - keyctl revoke 205152046\nrevoke 205152046\n",
        'stand-in: asked to revoke without holding .nvme');
    ok(!glob("$tmp/holds.*"), '... and nothing held: refused');

    my $add = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_tls_add_key;
    unlink("$tmp/log");
    is($add->($V1, $TLS), '0c3a5f2e', 'keyctl: the serial padd tells, in hex as /proc/keys shows it');
    is(unpack('H*', PVE::Tools::file_get_contents("$tmp/padd")), unpack('H*', $TLS),
        '... padd given the TLS PSK itself');
    is(PVE::Tools::file_get_contents("$tmp/log"), "session - sh -c "
        . "keyctl link \"\$2\" \@s >/dev/null && s=\$(base64 -d | keyctl padd psk \"\$1\" \"\$2\")"
        . " && keyctl setperm \"\$s\" 0x3b010000 && echo \"\$s\" sh $V1 169552957\n"
        . "link 169552957 \@s\npadd psk $V1 169552957\nsetperm 205152046 0x3b010000\n",
        '... in a session of its own, .nvme (its serial in /proc/keys) linked there, the identity'
        . ' its description, the kernel\'s permissions for a psk key');

    # without .nvme in /proc/keys: keyctl's lookup by name
    my $keys = PVE::Tools::file_get_contents("$tmp/keys");
    PVE::Tools::file_set_contents("$tmp/keys", '');
    unlink("$tmp/log");
    $add->($V1, $TLS);
    like(PVE::Tools::file_get_contents("$tmp/log"), qr/\nlink %:\.nvme \@s\npadd psk \Q$V1\E %:\.nvme\n/,
        '... .nvme not listed: keyctl\'s lookup by name');
    # nor a keyring of that name another user owns, nor one revoked
    PVE::Tools::file_set_contents("$tmp/keys",
        "0a1b2c3e I------     1 perm 3f3f0000  1000  1000 keyring   .nvme: 1\n"
        . "0a1b2c3f IR-----     1 perm 3f030000     0     0 keyring   .nvme: 1\n");
    unlink("$tmp/log");
    $add->($V1, $TLS);
    like(PVE::Tools::file_get_contents("$tmp/log"), qr/\nlink %:\.nvme \@s\n/,
        '... another user\'s, or a revoked one: not taken for it');
    # empty, as after a boot: the kernel lists it as '.nvme: empty'
    PVE::Tools::file_set_contents("$tmp/keys",
        "0a1b2c3d I------     1 perm 3f030000     0     0 keyring   .nvme: empty\n");
    unlink("$tmp/log");
    $add->($V1, $TLS);
    like(PVE::Tools::file_get_contents("$tmp/log"), qr/\nlink 169552957 \@s\npadd psk \Q$V1\E 169552957\n/,
        '... empty, as after a boot: by its serial all the same');
    PVE::Tools::file_set_contents("$tmp/keys", $keys);

    unlink("$tmp/log");
    my $key = join('', map { chr } 0 .. 255) x 2;
    $add->($V1, $key);
    is(unpack('H*', PVE::Tools::file_get_contents("$tmp/padd")), unpack('H*', $key),
        'any bytes, newlines and NULs too');

    $ENV{KEYCTL_FAIL} = 1;
    unlink("$tmp/log");
    eval { $add->($V1, $TLS) };
    like($@, qr/^command 'keyctl session - sh -c '.*' sh '\Q$V1\E' 169552957' failed: exit code 1;/,
        'padd failed: the command, its arguments quoted');
    like($@, qr/; add_key: Key was rejected by service\n\z/, '... and what keyctl said');
    like(PVE::Tools::file_get_contents("$tmp/log"), qr/\npadd psk \Q$V1\E 169552957\n\z/,
        '... and no setperm');

    # the revoke, of the key of serial 0x00000300 (768)
    $ENV{KEYCTL_FAIL} = undef;
    unlink("$tmp/log");
    my @warn;
    {
        local $SIG{__WARN__} = sub { push @warn, @_ };
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_tls_revoke_keys('st1', [['00000300', $V1_OLD]]);
    }
    is("@warn", '', 'revoke: done');
    is(PVE::Tools::file_get_contents("$tmp/log"), "session - sh -c "
        . "keyctl link \"\$2\" \@s >/dev/null && keyctl revoke \"\$1\" sh 768 169552957\n"
        . "link 169552957 \@s\nrevoke 768\n",
        '... by its serial, in a session of its own that holds .nvme');

    $ENV{KEYCTL_FAIL} = 1;
    @warn = ();
    keys_hold(['00000300', 'I--Q---', $V1_OLD]);
    {
        local $SIG{__WARN__} = sub { push @warn, @_ };
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_tls_revoke_keys('st1', [['00000300', $V1_OLD]]);
    }
    like("@warn", qr/^\Qstorage 'st1': cannot revoke an older NVMe\/TCP-TLS PSK of this node from\E
        \Q the kernel keyring, key 0x00000300 ($V1_OLD): command 'keyctl session - sh -c\E
        .*\Q failed: exit code 1; keyctl_revoke: Key has been revoked. TLS connections may still\E
        \Q use it: revoke it by hand (package keyutils): keyctl session - sh -c 'keyctl link\E
        \Q 169552957 \E[@]\Qs && keyctl revoke 768'\E$/x,
        'revoke failed: warned, with the command, .nvme by the serial used');

    # the commands warned about work as given, from a shell that holds nothing
    $ENV{KEYCTL_FAIL} = undef;
    unlink("$tmp/log");
    my ($hand) = "@warn" =~ /by hand \(package keyutils\): (.*)$/m;
    PVE::Tools::run_command(['sh', '-c', $hand], outfunc => sub { }, errfunc => sub { });
    like(PVE::Tools::file_get_contents("$tmp/log"), qr/^link 169552957 \@s\nrevoke 768\n\z/m,
        '... and that command revokes it');
}

# -- replacing: older version-1 keys revoked -----------------------------------------

my $other = "NVMe1R01 $HOST ${SUB}2 0th3rSubsy5tem0th3rSubsy5tem0th3rSubsy5tem=";
$loads = 1;
keys_hold(['00000300', 'I--Q---', $V1_OLD], ['00000301', 'I--Q---', $V0],
    ['00000302', 'I--Q---', $other]);
$warn = insert(1);
is_deeply(\@cmds, [$insert_cmd, "keyctl revoke $V1_OLD"],
    'host entry just added, an older PSK there: the new one inserted, the old one revoked');
is($warn, '', '... quietly');
ok((grep { $_->[2] eq $V1 && $_->[1] !~ /R/ } @held), '... the new key left alone');
ok((grep { $_->[2] eq $V0 && $_->[1] !~ /R/ } @held), '... a version-0 key too');
ok((grep { $_->[2] eq $other && $_->[1] !~ /R/ } @held), '... and another subsystem\'s');

my $V1_384 = "NVMe1R02 $HOST $SUB " . ('S' x 63) . 'h';
keys_hold(['00000300', 'I--Q---', $V1_384]);
insert(1);
is_deeply(\@cmds, [$insert_cmd, "keyctl revoke $V1_384"],
    'an older PSK of the other hash there: revoked too');

keys_hold(['00000300', 'I--Q---', $V1]);
insert(1);
is_deeply(\@cmds, [$insert_cmd], 'the same PSK loaded again: nothing to revoke');

# each revoked by its serial: whatever its description, the start of the
# new key's included, the revoke takes that very key
my @odd = ("NVMe1R01 $HOST $SUB v",
    "NVMe1R01 $HOST $SUB vqJbBcMGzYRZKHbkVbwhBw2/5tPq3WoUM4Ae0Hy1Jjo",
    "NVMe1R02 $HOST $SUB " . ('S' x 44), substr($V1, 0, -1));
keys_hold(map { [sprintf('%08x', 0x300 + $_), 'I--Q---', $odd[$_]] } 0 .. $#odd);
insert(1);
is_deeply(\@cmds, [$insert_cmd, map { "keyctl revoke $_" } @odd],
    'root keys with a short digest, or the start of the new key\'s: revoked, each itself');
ok((grep { $_->[2] eq $V1 && $_->[1] !~ /R/ } @held), '... the new key left alone');

# the new key not listed under its identity: nothing revoked
$inserted = "${V1}x";
keys_hold(['00000300', 'I--Q---', $V1_OLD]);
$warn = insert(1);
is_deeply(\@cmds, [$insert_cmd], 'the new key listed under another description: nothing revoked');
is($warn, '', '... quietly');
$inserted = undef;

keys_hold($V1_OLD);
$loads = 0;
insert(1);
is_deeply(\@cmds, [$insert_cmd], 'the new key not in /proc/keys: nothing revoked');

$loads = 1;
$revoke_fails = 1;
keys_hold($V1_OLD);
$warn = insert(1);
like($warn, qr/^\Qstorage 'st1': cannot revoke an older NVMe\/TCP-TLS PSK of this node from\E
    \Q the kernel keyring, key 0x00000200 ($V1_OLD): command 'keyctl session - sh -c \E.*
    \Q failed: exit code 1; keyctl_revoke: Permission denied. TLS connections may still use\E
    \Q it: revoke it by hand (package keyutils): keyctl session - sh -c 'keyctl link 169552957\E
    \Q \E[@]\Qs && keyctl revoke 512'\E$/x, 'revoke failed: warned, with the command');
$revoke_fails = 0;
$loads = 0;

# -- keys of other users ----------------------------------------------------------

# any local user can add a 'psk' key to a keyring of their own and let others
# view it: root's /proc/keys lists it, the kernel's lookup in .nvme never
# finds it
my $FOREIGN = "NVMe1R01 $HOST $SUB v";
keys_hold(['00000400', 'I--Q---', $FOREIGN, 1000]);
ok(!PVE::Storage::Custom::OntapNvmeTcpPlugin::_tls_key_loaded($HOST, $SUB),
    'another user\'s key for the host and the subsystem: not loaded');
insert(0);
is_deeply(\@cmds, [$insert_cmd], '... the PSK inserted all the same');

keys_hold(['00000400', 'I--Q---', $V1, 1000]);
insert(0);
is_deeply(\@cmds, [$insert_cmd], '... even with the very description of the PSK');

$loads = 1;
keys_hold(map { ['0000040' . $_, 'I--Q---', "NVMe1R01 $HOST $SUB $_", 1000] } qw(v 0 Z));
$warn = insert(1);
is_deeply(\@cmds, [$insert_cmd], 'host entry just added, such keys there: none revoked');
is($warn, '', '... quietly');
ok((grep { $_->[2] eq $V1 && $_->[1] !~ /R/ } @held), '... the new key left alone');

keys_hold(['00000400', 'I--Q---', $V1_OLD, 1000]);
insert(1);
is_deeply(\@cmds, [$insert_cmd], '... nor one with a whole description');
$loads = 0;

# -- failures ---------------------------------------------------------------------

keys_hold();
$insert_fails = 1;
$warn = insert(0);
like($warn, qr/^\Qstorage 'st1': cannot load the NVMe\/TCP-TLS PSK into the kernel keyring:\E
    \Q command 'keyctl session - sh -c \E.*\Q sh $V1 169552957' failed: exit code 1; keyctl_read_alloc:\E
    \Q Required key not available. Load it by hand with 'ontapnvme-tls-key st1 $SUB' (keyutils\E
    \Q and a kernel with NVMe\/TCP-TLS support needed)\E$/x,
    'insert failed: what keyctl said, and the command to run by hand');
unlike($warn, qr/AAECAwQF|\Q@{[MIME::Base64::encode_base64($TLS, '')]}\E/, '... never a key');
is(($warn =~ tr/\n//), 1, '... on one line');
$NOW += 3599;
is(insert(0), '', '... warned at most hourly');
is_deeply(\@cmds, [$insert_cmd], '... though tried again');
$NOW += 1;
like(insert(0), qr/^storage 'st1': cannot load/, '... an hour later, warned again');
$insert_fails = 0;

$NOW += 3600;
$warn = insert(0, 'NVMeTLSkey-1:01:bad key:');
is_deeply(\@cmds, [], 'malformed PSK: nothing run');
like($warn, qr/^\Qstorage 'st1': cannot load the NVMe\/TCP-TLS PSK into the kernel keyring:\E
    \Q invalid NVMe\/TCP-TLS PSK format. Load it by hand\E/x, '... warned');
unlike($warn, qr/bad key/, '... without the key');

$NOW += 3600;
$warn = insert(0, 'NVMeTLSkey-1:01:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh+KfiaS:');
is_deeply(\@cmds, [], 'a PSK failing its checksum: nothing run');
like($warn, qr/^\Qstorage 'st1': cannot load the NVMe\/TCP-TLS PSK into the kernel keyring:\E
    \Q the NVMe\/TCP-TLS PSK fails its checksum. Load it by hand\E/x, '... warned');

# -- the pre-flight ------------------------------------------------------------------

sub preflight {
    my ($nqn, $scfg) = @_;

    @cmds = ();
    eval { PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_tls_preflight('st1', $nqn, 0, $scfg) };

    return $@;
}

keys_hold($V1);
is(preflight($SUB), '', 'pre-flight: PSK for this host and subsystem: passes');
is_deeply(\@cmds, ['systemctl is-active --quiet tlshd'], '... tlshd checked');

keys_hold("NVMe1R01 $HOST nqn.1992-08.com.netapp:sn.aaa:subsystem.other abcd=");
my $err = preflight($SUB);
like($err, qr/^\Qstorage 'st1': nvme_tls is enabled but the kernel keyring holds no NVMe TLS\E
    \Q PSK of identity version 1 for this node ($HOST) and subsystem $SUB - connections\E
    \Q would hang. Check the keyring warning in the log, or load the configured key by hand\E
    \Q with 'ontapnvme-tls-key st1 $SUB'.\E$/x,
    '... only for another subsystem: fails, saying how');
is(preflight(undef), '', '... any subsystem will do while its NQN is unknown');

keys_hold($V0);
like(preflight($SUB), qr/holds no NVMe TLS PSK of identity version 1/,
    'a version-0 PSK only: fails');

keys_hold();
like(preflight(undef), qr/\Q'ontapnvme-tls-key st1 <subsystem NQN>'\E/,
    'no PSK at all, NQN unknown, no configuration: a placeholder in the command');

# At boot, before the storage network is up, no activation check has told the
# subsystem's NQN: the message named it with a placeholder left as is, in the
# text and in the command (defect 27 of the lab run of 1.4-3).
$err = preflight(undef, { subsystem => 'pve-lab-x2', vserver => 'svm1' });
like($err, qr/^\Qstorage 'st1': nvme_tls is enabled but the kernel keyring holds no NVMe TLS\E
    \Q PSK of identity version 1 for this node ($HOST) - connections would hang. The\E
    \Q activation loads the configured key once the ONTAP management API answers: the key is\E
    \Q for the NQN of subsystem 'pve-lab-x2', which the API tells ('vserver nvme subsystem show\E
    \Q -vserver svm1 -subsystem pve-lab-x2 -fields target-nqn' on ONTAP). To load it by hand\E
    \Q before that: 'ontapnvme-tls-key st1 <NQN of subsystem pve-lab-x2>'.\E$/x,
    'no PSK at all, NQN unknown: the subsystem named, and when its key is loaded');
unlike($err, qr/<subsystem NQN>/, '... no placeholder for it left in the text');

keys_hold(['00000400', 'I--Q---', $V1, 1000]);
like(preflight($SUB), qr/holds no NVMe TLS PSK of identity version 1/,
    'another user\'s key only: fails');

{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { die "no hostnqn\n" };
    use warnings 'redefine';

    keys_hold($V1);
    is(preflight($SUB), '', 'host NQN unknown: a version-1 PSK of root\'s will do');

    keys_hold(['00000400', 'I--Q---', $V1, 1000]);
    like(preflight($SUB), qr/\Qfor this node (<host NQN>) and subsystem $SUB\E/,
        '... another user\'s does not');

    keys_hold(['00000300', 'IR-Q---', $V1]);
    like(preflight($SUB), qr/holds no NVMe TLS PSK/, '... nor a revoked one');
}

$tlshd_down = 1;
like(preflight($SUB), qr/the tlshd handshake daemon is not running/, 'tlshd down: fails');
$tlshd_down = 0;

# -- activation ----------------------------------------------------------------------

{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_auth = sub { { tls_psk => $PSK } };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_known_target_nqn = sub { $SUB };
    use warnings 'redefine';

    keys_hold();
    $loads = 1;
    @cmds = ();
    eval { PVE::Storage::Custom::OntapNvmeTcpPlugin::_activate_tls_preflight({}, 'st1') };
    is($@, '', 'activation, the PSK gone from the keyring: loaded again, pre-flight passes');
    is_deeply(\@cmds, [$insert_cmd, 'systemctl is-active --quiet tlshd'], '... in that order');

    @cmds = ();
    eval { PVE::Storage::Custom::OntapNvmeTcpPlugin::_activate_tls_preflight({}, 'st1') };
    is_deeply(\@cmds, ['systemctl is-active --quiet tlshd'], '... then left alone');
    $loads = 0;
}

# -- nvme_tls without nvme_tls_psk, configured before 'pvesm add' refused it ----------

{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_auth = sub { {} };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_known_target_nqn = sub { $SUB };
    use warnings 'redefine';

    my $no_psk = "storage 'st1': nvme_tls is set but nvme_tls_psk is not: connections use TLS"
        . " only with a configured PSK, which the host entry of each node on ONTAP then gets"
        . " too. Set nvme_tls_psk ('nvme gen-tls-key' makes one), or delete nvme_tls to connect"
        . " without TLS\n";
    my $activate = sub {
        @cmds = ();
        my @warnings;
        local $SIG{__WARN__} = sub { push @warnings, $_[0] };
        eval { PVE::Storage::Custom::OntapNvmeTcpPlugin::_activate_tls_preflight({}, 'st1') };
        return ($@, join('', @warnings));
    };

    keys_hold();
    my ($err, $warn) = $activate->();
    is($err, $no_psk, 'no PSK configured, none loaded: fails as before, saying what is missing');
    is_deeply(\@cmds, ['systemctl is-active --quiet tlshd'], '... nothing loaded');
    $tlshd_down = 1;
    ($err) = $activate->();
    is($err, $no_psk, '... tlshd down: the same');
    $tlshd_down = 0;

    keys_hold($V1);
    ($err, $warn) = $activate->();
    is($err, '', 'no PSK configured, one loaded by hand: activates, as before');
    is($warn, "storage 'st1': nvme_tls is set but nvme_tls_psk is not: connections are made"
        . " WITHOUT TLS (no NVMe TLS PSK in the kernel keyring is used). Set nvme_tls_psk"
        . " ('nvme gen-tls-key' makes one), or delete nvme_tls\n",
        '... warned that it connects without TLS');
    (undef, $warn) = $activate->();
    is($warn, '', '... hourly');
    $NOW += 3600;
    (undef, $warn) = $activate->();
    like($warn, qr/connections are made WITHOUT TLS/, '... an hour later, again');

    # what releases before 1.4 accepted, which a PSK-less storage never uses
    for my $case (
        [[$V0], "a version-0 key ('nvme gen-tls-key --insert')"],
        [["NVMe1R01 $HOST nqn.1992-08.com.netapp:sn.aaa:subsystem.other abcd="],
            'only another subsystem\'s key'],
        [["NVMe1R01 nqn.2014-08.org.nvmexpress:uuid:0000-host2 $SUB abcd="],
            'only another host\'s key'],
        [[['00000400', 'I--Q---', $V1, 1000]], 'only another user\'s key'],
        [[['00000300', 'IR-Q---', $V1]], 'only a revoked key'],
    ) {
        my ($keys, $what) = @$case;
        keys_hold(@$keys);
        $NOW += 3600;
        ($err, $warn) = $activate->();
        is($err, '', "no PSK configured, $what: activates, as before");
        like($warn, qr/connections are made WITHOUT TLS/, '... warned');
        is_deeply(\@cmds, ['systemctl is-active --quiet tlshd'], '... nothing loaded');
    }

    {
        no warnings 'redefine';
        local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn =
            sub { die "no hostnqn\n" };
        use warnings 'redefine';

        keys_hold($V0);
        ($err) = $activate->();
        is($err, '', '... the host NQN unknown: the same');
        keys_hold();
        ($err) = $activate->();
        is($err, $no_psk, '... none at all: fails');
    }

    keys_hold($V0);
    $tlshd_down = 1;
    ($err) = $activate->();
    is($err, $no_psk, 'no PSK configured, a key loaded, tlshd down: fails, as before');
    $tlshd_down = 0;
}

# -- a task stopped while a command runs ----------------------------------------------
#
# The abort ends what was under way, in PVE's words alone: the command line
# holds the PSK.

{
    my $abort_on;
    my $run = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command;
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub {
        my ($cmd, %o) = @_;
        my $line = join(' ', @$cmd);
        if ($line =~ $abort_on) {
            # as PVE's run_command: with noerr, it keeps the abort to itself
            return undef if $o{noerr};
            die "command '$line' failed: interrupted by signal\n";
        }
        return $run->(@_);
    };
    use warnings 'redefine';

    $abort_on = qr/^keyctl session /;
    keys_hold();
    my $err = eval { insert(0); 1 } ? '' : $@;
    is($err, "interrupted by signal\n", 'the PSK being loaded, the task stopped: the abort dies');

    $abort_on = qr/\bkeyctl revoke\b/;
    $loads = 1;
    keys_hold($V1_OLD);
    $err = eval { insert(1); 1 } ? '' : $@;
    is($err, "interrupted by signal\n",
        'an older PSK being revoked, the task stopped: the abort dies');
    $loads = 0;

    $abort_on = qr/^systemctl /;
    keys_hold($V1);
    is(preflight($SUB), "interrupted by signal\n",
        'tlshd being checked, the task stopped: the abort dies, not taken for tlshd down');

    # the activation loads a PSK missing from the keyring (after a reboot)
    # before its pre-flight, which only warns of a load that fails
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_auth = sub { { tls_psk => $PSK } };
    use warnings 'redefine';
    my $scfg = {
        type => 'ontapnvme', mgmt_ip => '10.0.0.1', vserver => 'svm1', subsystem => 'pve',
        nvme_tls => 1,
    };
    $abort_on = qr/^keyctl session /;
    keys_hold();
    $err = eval {
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_activate_tls_preflight($scfg, 'st1', $SUB);
        1;
    } ? '' : $@;
    is($err, "interrupted by signal\n", 'the activation loading the PSK, the task stopped: the'
        . ' abort dies, not taken for a keyring without the PSK');
}

# -- redaction ------------------------------------------------------------------------

is(PVE::Storage::Custom::OntapNvmeTcpPlugin::_redact(
    "nvme check-tls-key --keydata $PSK --insert; nvme connect --tls-key '$PSK' --tls"),
    "nvme check-tls-key --keydata <redacted> --insert; nvme connect --tls-key '<redacted>' --tls",
    '--keydata and --tls-key redacted');
my $failed = "command 'nvme connect -n $SUB --tls --tls-key 0x0a000001' failed: exit code 1";
is(PVE::Storage::Custom::OntapNvmeTcpPlugin::_redact($failed), $failed,
    '... a key\'s serial kept');
is(PVE::Storage::Custom::OntapNvmeTcpPlugin::_redact("--tls-key 0x0a000001ffff --tls"),
    '--tls-key <redacted> --tls', '... nothing longer');

done_testing();
