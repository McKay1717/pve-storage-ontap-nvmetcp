#!/usr/bin/perl

# NVMe secrets: 'pvesm add' and 'pvesm set' refuse a DH-HMAC-CHAP secret or
# TLS PSK nvme-cli and the kernel would refuse (format, hash identifier, key
# length, CRC-32), a controller secret without a host secret, nvme_tls left
# without a PSK, and a secret both set and deleted by the same update;
# secrets saved earlier only get an hourly warning, and
# nvme_tls without a PSK from before keeps its other updates. Changing or
# removing a secret (or nvme_tls with a PSK) on a storage whose subsystem
# has host entries warns that those entries were NOT changed, with the
# per-node procedure; nothing is changed on ONTAP. The REST client is a
# stand-in and the priv files are in a temporary directory
# (t/lib/NoPmxcfs.pm); nothing touches ONTAP or /etc/pve.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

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

package FakeSecretApi {
    our ($subsys, $hosts, $fail, @calls);

    sub with_deadline { return $_[2]->() }
    sub with_timeout { return $_[2]->() }

    sub get_subsystem {
        push @calls, "get_subsystem $_[1]";
        die $fail if $fail;
        return $subsys;
    }

    sub list_subsystem_hosts {
        push @calls, "list_subsystem_hosts $_[1]";
        return $hosts;
    }
}

my $class = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $storeid = 'ontaptest';
my $crc32 = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_crc32;

# a key in the interchange format: $len bytes, their CRC-32, base64
sub key {
    my ($prefix, $hash, $len, $seed) = @_;

    my $raw = join('', map { chr(($_ * 7 + ($seed // 1)) % 256) } 1 .. $len);
    my $b64 = MIME::Base64::encode_base64($raw . pack('V', $crc32->($raw)), '');

    return "$prefix:$hash:$b64:";
}

# the priv files: in the test's own directory, where only what the test
# saves exists, whatever the node has in /etc/pve/priv/storage
{
    my $dir = $PVE::Storage::Custom::OntapNvmeTcpPlugin::PRIV_DIR;
    isnt($dir, '/etc/pve/priv/storage', 'priv files: not the node\'s');
    is(PVE::Storage::Custom::OntapNvmeTcpPlugin::_secret_file($storeid, 'dhchap'),
        "$dir/$storeid.dhchap", '... but in the test\'s directory');
    is(PVE::Storage::Custom::OntapNvmeTcpPlugin::_read_secret($storeid, 'dhchap'), undef,
        '... where none is saved');
    my $secret = key('DHHC-1', '00', 32);
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_save_secret($storeid, 'dhchap', $secret);
    is((stat("$dir/$storeid.dhchap"))[2] & 07777, 0600, 'secret saved, for root only');
    is(PVE::Storage::Custom::OntapNvmeTcpPlugin::_read_secret($storeid, 'dhchap'), $secret,
        '... read back');
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_delete_secret($storeid, 'dhchap');
    ok(!-e "$dir/$storeid.dhchap", '... deleted');
}

my %stored; # the priv files, from here on: kind => value
my (@saved, @deleted);
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_read_secret = sub { $stored{ $_[1] } };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_save_secret = sub {
    push @saved, $_[1];
    $stored{ $_[1] } = $_[2];
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_delete_secret = sub {
    push @deleted, $_[1];
    delete $stored{ $_[1] };
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { bless {}, 'FakeSecretApi' };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { 'nqn.host1' };
local *PVE::Storage::OntapNvmeTcp::Api::new = sub { die "no client expected\n" };
local *PVE::Storage::config = sub { return { ids => {} } };
use warnings 'redefine';

# -- formats ----------------------------------------------------------------------

is($crc32->('123456789'), 0xcbf43926, 'CRC-32 check value');

my $problem = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_secret_problem;
for my $c (['00', 32], ['00', 48], ['00', 64], ['01', 32], ['02', 48], ['03', 64]) {
    is($problem->('nvme_dhchap_secret', key('DHHC-1', @$c)), undef,
        "DH-HMAC-CHAP secret, hash $c->[0], $c->[1] bytes: accepted");
}
is($problem->('nvme_dhchap_ctrl_secret', key('DHHC-1', '01', 32)), undef,
    '... as controller secret too');
for my $c (['01', 32], ['02', 48]) {
    is($problem->('nvme_tls_psk', key('NVMeTLSkey-1', @$c)), undef,
        "TLS PSK, hash $c->[0], $c->[1] bytes: accepted");
}

my $good = key('DHHC-1', '01', 32);
(my $flipped = $good) =~ s/^(DHHC-1:01:.{5})(.)/$1 . ($2 eq 'A' ? 'B' : 'A')/e;
my $psk = key('NVMeTLSkey-1', '01', 32);
for my $c (
    ['nvme_dhchap_secret', 'garbage',
        qr/^is not a DH-HMAC-CHAP secret \('DHHC-1:<hash>:<base64>:'\)$/],
    ['nvme_dhchap_secret', substr($good, 0, -1), qr/^is not a DH-HMAC-CHAP secret/],
    ['nvme_dhchap_secret', $psk, qr/^is not a DH-HMAC-CHAP secret/],
    ['nvme_dhchap_secret', key('DHHC-1', '04', 32), qr/^has hash identifier 04, not one of 00, 01/],
    ['nvme_dhchap_secret', key('DHHC-1', '01', 48),
        qr/^holds a key of 48 bytes where hash identifier 01 needs 32$/],
    ['nvme_dhchap_secret', key('DHHC-1', '00', 40),
        qr/^holds a key of 40 bytes where hash identifier 00 needs 32 or 48 or 64$/],
    ['nvme_dhchap_secret', $flipped, qr/^fails its checksum: characters were lost or changed/],
    ['nvme_tls_psk', $good, qr/^is not an NVMe\/TCP-TLS PSK in interchange format/],
    ['nvme_tls_psk', key('NVMeTLSkey-1', '00', 32),
        qr/^has hash identifier 00, not one of 01, 02$/],
    ['nvme_tls_psk', key('NVMeTLSkey-1', '02', 32), qr/^holds a key of 32 bytes where/],
    ['nvme_tls_psk', 'NVMeTLSkey-1:01:AAAA:', qr/^holds a key of 0 bytes where/],
) {
    my ($prop, $value, $re) = @$c;
    my $got = $problem->($prop, $value);
    like($got, $re, "$prop: refused (" . ($got // 'accepted') . ')');
    unlike($got // '', qr/\Q$value\E/, '... without quoting it');
}

# -- pvesm add ------------------------------------------------------------------------

my %scfg = (
    type => 'ontapnvme', mgmt_ip => '10.0.0.1', username => 'pve', vserver => 'svm1',
    subsystem => 'pve', aggregate => 'aggr1',
);

sub add {
    my (%param) = @_;

    (@saved, @deleted) = ();
    eval { $class->on_add_hook($storeid, {%scfg}, password => 'pw', %param) };

    return $@;
}

my $err = add(nvme_tls_psk => $flipped);
like($err, qr/^\Qnvme_tls_psk is not an NVMe\/TCP-TLS PSK in interchange format\E
    \Q ('NVMeTLSkey-1:<hash>:<base64>:'); 'nvme gen-tls-key' makes one\E$/x,
    'add: malformed PSK refused');
is_deeply(\@saved, [], '... before anything is saved');
$err = add(nvme_dhchap_secret => $flipped);
like($err, qr/^nvme_dhchap_secret fails its checksum: .*; 'nvme gen-dhchap-key' makes one$/,
    'add: secret failing its checksum refused');
$err = add(nvme_dhchap_ctrl_secret => $good);
like($err, qr/^nvme_dhchap_ctrl_secret needs nvme_dhchap_secret: the controller secret is the/,
    'add: controller secret alone refused');
is_deeply(\@saved, [], '... before anything is saved');
$err = add(nvme_dhchap_secret => $good, nvme_dhchap_ctrl_secret => key('DHHC-1', '01', 32, 9));
like($err, qr/^no client expected/, 'add: both secrets well-formed: past the checks');

# a new storage has only the secrets given with it: the files a storage of
# that ID left (taken out of storage.cfg by hand) are deleted first, those
# given then saved
{
    my @order;
    no warnings 'redefine';
    my ($save, $delete) = (\&PVE::Storage::Custom::OntapNvmeTcpPlugin::_save_secret,
        \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_delete_secret);
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_save_secret = sub {
        push @order, "save $_[1]";
        return $save->(@_);
    };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_delete_secret = sub {
        push @order, "delete $_[1]";
        return $delete->(@_);
    };
    use warnings 'redefine';
    # (the add goes no further here: what it saved is then dropped, after)
    add(nvme_dhchap_secret => $good);
    is_deeply([@order[0 .. 4]], ['save pw', 'delete dhchap', 'delete dhchapc', 'delete tlspsk',
        'save dhchap'],
        'add: the secret files of an earlier storage of the ID deleted, then the one given saved');
    @order = ();
    add();
    is_deeply([@order[0 .. 3]], ['save pw', 'delete dhchap', 'delete dhchapc', 'delete tlspsk'],
        'add without secrets: none left from an earlier storage of the ID');
}

# nvme_tls without a PSK would connect without TLS (see _connect_opts)
sub add_tls {
    my (%param) = @_;

    (@saved, @deleted) = ();
    eval { $class->on_add_hook($storeid, {%scfg, nvme_tls => 1}, password => 'pw', %param) };

    return $@;
}
$err = add_tls();
is($err, "nvme_tls needs nvme_tls_psk: without a PSK, connections are made without TLS. Set"
    . " nvme_tls_psk ('nvme gen-tls-key' makes one), or delete nvme_tls\n",
    'add: nvme_tls without a PSK refused');
is_deeply(\@saved, [], '... before anything is saved');
like(add_tls(nvme_tls_psk => $psk), qr/^no client expected/, 'add: nvme_tls with a PSK: past'
    . ' the checks');

# -- pvesm set: checks ----------------------------------------------------------------

my (@warnings);
sub update {
    my ($update, $delete, $sensitive, $cfg) = @_;

    (@saved, @deleted, @FakeSecretApi::calls, @warnings) = ();
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    my $ok = eval {
        $class->on_update_hook_full($storeid, $cfg // {%scfg}, $update // {}, $delete,
            $sensitive // {});
        1;
    };

    return ($ok ? undef : $@, join('', @warnings));
}

sub reset_ontap {
    $FakeSecretApi::subsys = { uuid => 's-1', name => 'pve', target_nqn => 'nqn.t:subsystem.pve' };
    $FakeSecretApi::hosts = [{ nqn => 'nqn.host1' }, { nqn => 'nqn.host2' }];
    $FakeSecretApi::fail = undef;
}
reset_ontap();

%stored = ();
($err) = update({}, undef, { nvme_dhchap_secret => 'DHHC-1:00:short:' });
like($err, qr/^nvme_dhchap_secret holds a key of \d+ bytes/, 'set: malformed secret refused');
is_deeply([@saved, @deleted], [], '... nothing written');

($err) = update({}, undef, { nvme_dhchap_ctrl_secret => $good });
like($err, qr/^nvme_dhchap_ctrl_secret needs nvme_dhchap_secret/,
    'set: controller secret without a stored host secret refused');

%stored = (dhchap => $good, dhchapc => key('DHHC-1', '01', 32, 9));
($err) = update({}, ['nvme_dhchap_secret'], { nvme_dhchap_secret => undef });
like($err, qr/^nvme_dhchap_ctrl_secret needs nvme_dhchap_secret: .* Set both, or delete both$/,
    'set: host secret deleted, controller secret kept: refused');
is_deeply([@saved, @deleted], [], '... nothing written');

($err) = update({}, [qw(nvme_dhchap_secret nvme_dhchap_ctrl_secret)],
    { nvme_dhchap_secret => undef, nvme_dhchap_ctrl_secret => undef });
ok(!defined($err), 'set: both deleted: accepted') or diag($err);
is_deeply([sort @deleted], [qw(dhchap dhchapc)], '... both deleted');

# a secret given and deleted in the same update (PVE passes it as set, and in
# the deletions too): refused before anything is written or asked
for my $k (qw(nvme_dhchap_secret nvme_tls_psk password)) {
    %stored = (dhchap => $good);
    ($err) = update({}, [$k], { $k => $k eq 'nvme_tls_psk' ? $psk : $good });
    is($err, "cannot set and delete property '$k' at the same time\n",
        "set: $k both set and deleted: refused");
    is_deeply([@saved, @deleted, @FakeSecretApi::calls], [], '... nothing written or asked');
}
($err) = update({}, ['nvme_dhchap_ctrl_secret'], { nvme_dhchap_ctrl_secret => '' });
is($err, "cannot set and delete property 'nvme_dhchap_ctrl_secret' at the same time\n",
    'set: an empty value with its deletion: refused too');

# -- pvesm set: the host entries on ONTAP are not changed -----------------------------

%stored = (dhchap => $good);
my $new = key('DHHC-1', '01', 32, 5);
my $warn;
($err, $warn) = update({}, undef, { nvme_dhchap_secret => $new });
ok(!defined($err), 'host secret changed: accepted') or diag($err);
is_deeply(\@saved, ['dhchap'], '... saved');
is_deeply(\@FakeSecretApi::calls, ['get_subsystem pve', 'list_subsystem_hosts s-1'],
    '... the subsystem\'s host entries asked for, nothing changed on ONTAP');
like($warn, qr/^\Qstorage 'ontaptest': nvme_dhchap_secret changed, but the 2 host entries of\E
    \Q subsystem 'pve' on ONTAP were NOT changed: each keeps the secrets and TLS PSK it was\E
    \Q added with. \E/x, '... warned that the 2 entries were NOT changed');
like($warn, qr/\Q against an entry that does not have them: it can be refused, or go without\E
    \Q the authentication now configured. To re-create the entries, one node at a time:\E
    \Q migrate its VMs away, remove its entry on ONTAP ('vserver nvme subsystem host remove\E
    \Q -vserver svm1 -subsystem pve -host-nqn <its host NQN>'), right after that run 'nvme\E
    \Q disconnect -n nqn.t:subsystem.pve' on it, then run 'pvesm status' on it until its\E
    \Q paths are back (the first connect is refused): activation adds the entry back\E/x,
    '... with the per-node procedure');
is(($warn =~ tr/\n//), 1, '... on one line');
unlike($warn, qr/\Q$good\E|\Q$new\E/, '... never a secret');

$FakeSecretApi::hosts = [{ nqn => 'nqn.host1' }];
($err, $warn) = update({}, undef, { nvme_dhchap_secret => $good });
like($warn, qr/ but the 1 host entry of subsystem 'pve' on ONTAP was NOT changed/,
    '... in the singular');

$FakeSecretApi::hosts = [];
($err, $warn) = update({}, undef, { nvme_dhchap_secret => $new });
is($warn, '', 'no host entry yet: no warning');

$FakeSecretApi::subsys = undef;
($err, $warn) = update({}, undef, { nvme_dhchap_secret => $good });
is($warn, '', 'no subsystem yet: no warning');
reset_ontap();

$FakeSecretApi::fail = "cannot reach ONTAP API at https://10.0.0.1\n";
($err, $warn) = update({}, undef, { nvme_dhchap_secret => $new });
ok(!defined($err), 'ONTAP unreachable: accepted');
like($warn, qr/^\Qstorage 'ontaptest': nvme_dhchap_secret changed, but whether subsystem 'pve'\E
    \Q has host entries could not be checked on ONTAP (cannot reach ONTAP API at\E
    \Q https:\/\/10.0.0.1); any it has were NOT changed\E/x, '... warned anyway');
like($warn, qr/'nvme disconnect -n <NQN of subsystem pve>'/, '... the NQN a placeholder');
reset_ontap();

($err, $warn) = update({}, undef, { nvme_dhchap_secret => $new });
is_deeply([$warn, @FakeSecretApi::calls], [''], 'same value again: nothing asked, no warning');
($err, $warn) = update({}, undef, { nvme_dhchap_secret => '' });
is_deeply([$warn, @saved, @deleted], [''], 'empty value: nothing changed');
($err, $warn) = update({ debug => 1 });
is_deeply([$warn, @FakeSecretApi::calls], [''], 'other options: nothing asked');

($err, $warn) = update({}, undef, { nvme_dhchap_ctrl_secret => $good });
like($warn, qr/^storage 'ontaptest': nvme_dhchap_ctrl_secret changed, but the 2 host/,
    'controller secret added: warned');

%stored = (tlspsk => $psk);
($err, $warn) = update({}, ['nvme_tls_psk'], { nvme_tls_psk => undef }, { %scfg, nvme_tls => 1 });
like($err, qr/^nvme_tls needs nvme_tls_psk: without a PSK, connections are made without TLS/,
    'PSK deleted, nvme_tls kept: refused');
is_deeply([@saved, @deleted], [], '... nothing written');
($err, $warn) = update({}, [qw(nvme_tls nvme_tls_psk)], { nvme_tls_psk => undef },
    { %scfg, nvme_tls => 1 });
ok(!defined($err), 'PSK deleted with nvme_tls: accepted') or diag($err);
like($warn, qr/^storage 'ontaptest': nvme_tls_psk, nvme_tls changed, but the 2 host entries/,
    '... warned');

%stored = (tlspsk => $psk);
($err, $warn) = update({ nvme_tls => 1 });
like($warn, qr/^storage 'ontaptest': nvme_tls changed, but the 2 host entries/,
    'nvme_tls turned on with a PSK: warned');
($err, $warn) = update({}, ['nvme_tls'], {}, { %scfg, nvme_tls => 1 });
like($warn, qr/^storage 'ontaptest': nvme_tls changed/, '... turned off: warned');
%stored = ();
($err, $warn) = update({ nvme_tls => 1 });
like($err, qr/^nvme_tls needs nvme_tls_psk/, 'nvme_tls turned on without a PSK: refused');
is_deeply([$warn, @saved, @deleted], [''], '... nothing written');
($err, $warn) = update({ nvme_tls => 1 }, undef, { nvme_tls_psk => $psk });
ok(!defined($err), '... with a PSK set at the same time: accepted') or diag($err);
is_deeply(\@saved, ['tlspsk'], '... the PSK saved');
%stored = ();
($err, $warn) = update({ debug => 1 }, undef, {}, { %scfg, nvme_tls => 1 });
ok(!defined($err), 'nvme_tls without a PSK from before: other updates accepted') or diag($err);

%stored = (dhchap => $good, tlspsk => $psk);
($err, $warn) = update({}, undef,
    { nvme_dhchap_secret => $new, nvme_tls_psk => key('NVMeTLSkey-1', '02', 48) });
like($warn, qr/^storage 'ontaptest': nvme_dhchap_secret, nvme_tls_psk changed, but/,
    'several at once: named together');

# -- storage API < 13: on_update_hook --------------------------------------------------

{
    no warnings 'redefine';
    local *PVE::Storage::config = sub { return { ids => { $storeid => {%scfg} } } };
    %stored = (dhchap => $good);
    @warnings = ();
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    eval { $class->on_update_hook($storeid, {}, nvme_dhchap_secret => $flipped) };
    like($@, qr/^nvme_dhchap_secret fails its checksum/, 'legacy hook: malformed secret refused');
    @deleted = ();
    eval { $class->on_update_hook($storeid, {}, nvme_dhchap_secret => undef) };
    is($@, '', 'legacy hook: secret deleted');
    like(join('', @warnings), qr/^storage 'ontaptest': nvme_dhchap_secret changed, but the 2/,
        '... warned');
    is_deeply([\@deleted, exists($stored{dhchap})], [['dhchap'], ''], '... its file deleted');

    %stored = (dhchap => $good, dhchapc => key('DHHC-1', '01', 32, 9), tlspsk => $psk);
    @deleted = ();
    eval {
        $class->on_update_hook($storeid, {}, nvme_dhchap_ctrl_secret => undef,
            nvme_tls_psk => undef);
    };
    is($@, '', 'legacy hook: controller secret and PSK deleted');
    is_deeply([sort @deleted], [qw(dhchapc tlspsk)], '... their files deleted');
    is_deeply([sort keys %stored], ['dhchap'], '... the host secret kept');

    %stored = ();
    eval { $class->on_update_hook($storeid, { nvme_tls => 1 }) };
    like($@, qr/^nvme_tls needs nvme_tls_psk/, 'legacy hook: nvme_tls set without a PSK: refused');
    # it is not told whether nvme_tls is deleted along with the PSK
    local *PVE::Storage::config = sub {
        return { ids => { $storeid => {%scfg, nvme_tls => 1} } };
    };
    %stored = (tlspsk => $psk);
    @warnings = ();
    eval { $class->on_update_hook($storeid, {}, nvme_tls_psk => undef) };
    is($@, '', 'legacy hook: PSK deleted, nvme_tls perhaps too: accepted');
    like(join('', @warnings), qr/^\Qstorage 'ontaptest': nvme_tls_psk is deleted, and this PVE\E
        \Q release (storage API 12) does not tell the plugin whether nvme_tls is deleted with\E
        \Q it. If nvme_tls stays, the storage connects WITHOUT TLS\E.*
        \Q run 'pvesm set ontaptest --nvme_tls 0', or set nvme_tls_psk again\E$/mx,
        '... warned that it connects without TLS if nvme_tls stays');
    %stored = (tlspsk => $psk);
    @warnings = ();
    eval { $class->on_update_hook($storeid, { nvme_tls => 0 }, nvme_tls_psk => undef) };
    is($@, '', 'legacy hook: PSK deleted, nvme_tls turned off: accepted');
    unlike(join('', @warnings), qr/nvme_tls_psk is deleted/, '... without that warning');
}

# -- secrets saved before: warned about -----------------------------------------------

%stored = (dhchap => $flipped, dhchapc => $good, tlspsk => key('NVMeTLSkey-1', '00', 32));
{
    my @w;
    local $SIG{__WARN__} = sub { push @w, $_[0] };
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_warn_config_problems({%scfg}, 'st9');
    my $w = join('', @w);
    like($w, qr/^\Qstorage 'st9': the saved nvme_dhchap_secret fails its checksum: characters\E
        \Q were lost or changed when it was copied: nvme-cli and the kernel refuse it. Set it\E
        \Q again ('nvme gen-dhchap-key' makes one)\E$/mx,
        'saved secret failing its checksum: warned');
    like($w, qr/^storage 'st9': the saved nvme_tls_psk has hash identifier 00/m, '... PSK too');
    unlike($w, qr/\Q$flipped\E/, '... never the secret');
    @w = ();
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_warn_config_problems({%scfg}, 'st9');
    is(scalar(@w), 0, '... hourly');
    %stored = (dhchapc => $good);
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_warn_config_problems({%scfg}, 'st8');
    like(join('', @w), qr/^storage 'st8': nvme_dhchap_ctrl_secret is not used without/,
        'saved controller secret alone: warned');
}

done_testing();
