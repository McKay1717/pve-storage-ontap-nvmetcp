#!/usr/bin/perl -T

# Values derived from a storage ID or an SVM name end up in file names and
# pmxcfs lock names, which the daemons running under -T (pvedaemon, pveproxy,
# vzdump) refuse to use while they are tainted. Here the inputs are tainted
# on purpose: the secret file path and the consistency-group lock name must
# come back untainted, with the very same lock name as before, and malformed
# input is refused; so must the nvme-cli commands built from NQNs, secrets
# and the key serials of /proc/keys. Needs PVE::Storage; nothing touches
# ONTAP or /etc/pve.

use strict;
use warnings;

use FindBin;
BEGIN { ($FindBin::Bin) = $FindBin::Bin =~ m{\A(.*)\z} } # its own directory
use lib "$FindBin::Bin/..";

use File::Temp ();
use Scalar::Util qw(tainted);
use Test::More;

BEGIN {
    eval {
        require PVE::Storage;
        require PVE::Storage::Custom::OntapNvmeTcpPlugin;
        1;
    } or plan skip_all => 'needs PVE::Storage and the PVE modules it loads (a PVE node)';
}

my $plugin = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';

# an empty, tainted string: appended to a value, it taints the value
my $taint = substr($ENV{PATH} // '', 0, 0);
ok(tainted($taint), 'test input is tainted');

my $file = PVE::Storage::Custom::OntapNvmeTcpPlugin::_secret_file("ontap-1.a$taint", "pw$taint");
is($file, '/etc/pve/priv/storage/ontap-1.a.pw', 'secret file path');
ok(!tainted($file), 'secret file path untainted');

for my $bad ('a', '1abc', 'abc-', '../x', 'a/b', "ab\x00c", '', "ab\n") {
    eval { PVE::Storage::Custom::OntapNvmeTcpPlugin::_secret_file("$bad$taint", 'pw') };
    like($@, qr/^invalid storage id$/, "storage ID '" . ($bad =~ s/[^ -~]/?/gr) . "' refused");
}
eval { PVE::Storage::Custom::OntapNvmeTcpPlugin::_secret_file('ontap1', 'p.w') };
like($@, qr/^invalid secret kind$/, 'malformed secret kind refused');

my @locks;
no warnings 'redefine';
local *PVE::Cluster::cfs_lock_domain = sub {
    my ($domain, $timeout, $code) = @_;
    push @locks, $domain;
    $@ = undef;
    return $code->();
};
use warnings 'redefine';

my $res = PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock(
    { vserver => "svm 1/x.y-z$taint" }, "100$taint", sub { return 'done' },
);
is($res, 'done', 'locked code runs');
is($locks[0], 'ontapcg-svm_1_x.y-z-100', 'lock name unchanged');
ok(!tainted($locks[0]), 'lock name untainted');

PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock({}, 7, sub { });
is($locks[1], 'ontapcg-svm-7', 'lock name without vserver unchanged');

eval { PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock({ vserver => 's' }, '7;x', sub { }) };
like($@, qr/^invalid VMID '7;x'/, 'malformed VMID refused');
is(scalar(@locks), 2, '... before any lock is taken');

# the activation stamp (/run/ontapnvme/<storeid>) is written, read and
# removed under -T
my ($run) = File::Temp::tempdir(CLEANUP => 1) =~ m{\A(.*)\z};
$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$run/run";
my $stamp = PVE::Storage::Custom::OntapNvmeTcpPlugin::_activation_stamp("ontap-1.a$taint");
is($stamp, "$run/run/ontap-1.a", 'activation stamp path');
ok(!tainted($stamp), '... untainted');
is(PVE::Storage::Custom::OntapNvmeTcpPlugin::_activation_stamp("../x$taint"), undef,
    '... none for a malformed storage ID');
my $digest = 'a' x 64;
PVE::Storage::Custom::OntapNvmeTcpPlugin::_save_activation(
    { debug => 1 }, "ontap-1.a$taint", $digest, "nqn.1992-08.com.netapp:sn.1:subsystem.x$taint",
);
ok(-f $stamp, '... written');
ok(PVE::Storage::Custom::OntapNvmeTcpPlugin::_activation_verified("ontap-1.a$taint", $digest),
    '... read');
PVE::Storage::Custom::OntapNvmeTcpPlugin::_forget_activation("ontap-1.a$taint");
ok(!-e $stamp, '... removed');

# so is the stamp of a node-wide rate limit
ok(PVE::Storage::Custom::OntapNvmeTcpPlugin::_stamp_due("ontap-1.a$taint", "sweep$taint", 60),
    'rate-limit stamp: due');
ok(-f "$run/run/ontap-1.a\@sweep", '... written');

# nvme-cli runs with the subsystem NQN (from ONTAP's answer or sysfs) and the
# secrets (from /etc/pve/priv), which are tainted: its command is not
my @cmd;
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub { @cmd = @{ $_[0] } };
    my $err = PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_connect_portal(
        '10.1.0.1',
        {
            dhchap_secret => "DHHC-1:00:aG9zdA==:$taint",
            dhchap_ctrl   => "DHHC-1:00:Y3RybA==:$taint",
        },
        'ontap1', "nqn.1992-08.com.netapp:sn.1:subsystem.x$taint",
    );
    is($err, undef, 'connect with the controller secret');
}
is(join(' ', @cmd[0 .. 7]), 'nvme connect -t tcp -a 10.1.0.1 -s 4420', '... by name');
ok(!grep({ tainted($_) } @cmd), '... its command untainted');

# so is that of a TLS connect, which names the PSK by its key serial, read
# from /proc/keys
@cmd = ();
{
    my ($dir) = File::Temp::tempdir(CLEANUP => 1) =~ m{\A(.*)\z};
    my $s = 'nqn.1992-08.com.netapp:sn.1:subsystem.x';
    PVE::Tools::file_set_contents("$dir/keys",
        "0a000001 I--Q---     1 perm 3f010000     0     0 psk       NVMe1R01 nqn.host $s"
        . ' ' . ('b2xk' x 11) . ": 32\n");
    local $PVE::Storage::Custom::OntapNvmeTcpPlugin::PROC_KEYS = "$dir/keys";
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { "nqn.host$taint" };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub { @cmd = @{ $_[0] } };
    my $err = PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_connect_portal(
        '10.1.0.1', { tls => 1, tls_psk => "NVMeTLSkey-1:01:cHNr:$taint" },
        'ontap1', "$s$taint",
    );
    is($err, undef, 'TLS connect');
}
is(join(' ', @cmd[-3 .. -1]), '--tls --tls-key 0x0a000001', '... naming the key serial');
ok(!grep({ tainted($_) } @cmd), '... its command untainted');

# the key of the configured PSK, found by its identity among two of its hash
my $PSK = 'NVMeTLSkey-1:01:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh+KfiaR:';
@cmd = ();
{
    my ($dir) = File::Temp::tempdir(CLEANUP => 1) =~ m{\A(.*)\z};
    my $s = 'nqn.1992-08.com.netapp:sn.1:subsystem.x';
    my ($id) = PVE::Storage::Custom::OntapNvmeTcpPlugin::_tls_psk_derive($PSK, 'nqn.host', $s, 0);
    PVE::Tools::file_set_contents("$dir/keys", join('',
        map { "$_->[0] I--Q---     1 perm 3f010000     0     0 psk       $_->[1]: 32\n" }
            ['0a000001', "NVMe1R01 nqn.host $s " . ('b2xk' x 11)], ['0a000002', $id]));
    local $PVE::Storage::Custom::OntapNvmeTcpPlugin::PROC_KEYS = "$dir/keys";
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { "nqn.host$taint" };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub { @cmd = @{ $_[0] } };
    my $err = PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_connect_portal(
        '10.1.0.1', { tls => 1, tls_psk => "$PSK$taint" }, 'ontap1', "$s$taint",
    );
    is($err, undef, 'TLS connect, the key of the configured PSK there');
}
is(join(' ', @cmd[-3 .. -1]), '--tls --tls-key 0x0a000002', '... naming its serial');
ok(!grep({ tainted($_) } @cmd), '... its command untainted');

# so does the one that loads the TLS PSK into the keyring (host NQN from
# /etc/nvme/hostnqn), and the key it is given on its standard input
my $input;
@cmd = ();
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub {
        my ($c, %o) = @_;
        @cmd = @$c;
        $input = $o{input};
        $o{outfunc}->("205152046$taint");
    };
    my @warn;
    local $SIG{__WARN__} = sub { push @warn, @_ };
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_tls_keyring_insert(
        "ontap1$taint", "nqn.1992-08.com.netapp:sn.1:subsystem.x$taint", "nqn.host$taint",
        "$PSK$taint", 1,
    );
    is("@warn", '', 'TLS PSK insert: no failure');
}
is("@cmd[0 .. 2]", 'keyctl session -', '... with keyctl');
like($cmd[-2], qr/\ANVMe1R01 nqn\.host nqn\.1992-08\.com\.netapp:sn\.1:subsystem\.x \S{44}\z/,
    '... the identity its description');
is($cmd[-1], '%:.nvme', '... .nvme not listed in /proc/keys: by its name');
ok(!grep({ tainted($_) } @cmd), '... its command untainted');
ok(defined($input) && !tainted($input), '... its input too');

# and the one that revokes an older PSK, its serial read from /proc/keys,
# once the new key is listed there under its identity
my @cmds;
{
    my ($dir) = File::Temp::tempdir(CLEANUP => 1) =~ m{\A(.*)\z};
    my $s = 'nqn.1992-08.com.netapp:sn.1:subsystem.x';
    my ($id) = PVE::Storage::Custom::OntapNvmeTcpPlugin::_tls_psk_derive($PSK, 'nqn.host', $s, 0);
    PVE::Tools::file_set_contents("$dir/keys", join('',
        "0a1b2c3d I------     1 perm 3f030000     0     0 keyring   .nvme: 1\n",
        map { "$_->[0] I--Q---     1 perm 3f010000     0     0 psk       $_->[1]: 32\n" }
            ['00000300', "NVMe1R01 nqn.host $s " . ('b2xk' x 11)], ['0c3a5f2e', $id]));
    local $PVE::Storage::Custom::OntapNvmeTcpPlugin::PROC_KEYS = "$dir/keys";
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub {
        my ($c, %o) = @_;
        push @cmds, [@$c];
        $o{outfunc}->("205152046$taint") if $c->[-2] =~ /\ANVMe1R/;
    };
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_tls_keyring_insert(
        "ontap1$taint", "$s$taint", "nqn.host$taint", "$PSK$taint", 1,
    );
}
is(join(' ', @{ $cmds[1] // [] }[0 .. 4, 6 .. 8]), 'keyctl session - sh -c sh 768 169552957',
    'older TLS PSK revoked, by its serial, .nvme by the serial /proc/keys shows');
like($cmds[1][5], qr/\bkeyctl revoke\b/, '... with keyctl');
ok(!grep({ tainted($_) } @{ $cmds[1] // [] }), '... its command untainted');

# the placeholder path() answers with for a volume without a device, and the
# pending-reconcile file under /run, are built from the storage ID
my $ph = PVE::Storage::Custom::OntapNvmeTcpPlugin::_unavailable_path(
    "ontap-1.a$taint", "vm_100_disk_0$taint",
);
is($ph, '/dev/ontapnvme-unavailable/ontap-1.a/vm_100_disk_0', 'placeholder path');
ok(!tainted($ph), 'placeholder path untainted');

{
    my $run = File::Temp::tempdir(CLEANUP => 1);
    ($run) = $run =~ m{\A(.*)\z};
    local $PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = $run;
    my $ok = eval {
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_defer_reconciles(
            "ontap-1.a$taint", { snapshot_policy => "hourly$taint" },
        );
        1;
    };
    ok($ok, 'pending reconcile recorded for a tainted storage ID') or diag($@);
    ok(-e "$run/ontap-1.a\@reconcile-pending", '... in its file');
}

done_testing();
