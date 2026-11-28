#!/usr/bin/perl

# Activation runs on every pvestatd poll and VM start. Once it found the
# subsystem and this node's host entry as configured, every process of the
# node trusts that for 10 minutes (a stamp per storage under /run/ontapnvme)
# and asks ONTAP nothing more; the check is keyed on everything it depends
# on, a failure or a host entry without the configured auth is never
# remembered, and a failed connect or a storage update forgets it. The GETs
# activation sends wait at most 10 s each and share a budget. The REST client
# and nvme-cli are replaced by stand-ins, the stamps go to a temporary
# directory; nothing touches ONTAP, /run or /etc/pve.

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

package FakeActApi {
    our (@calls, @bounds, %fail, $host, $slow);
    our ($timeout, $deadline);

    sub new { return bless {}, shift }

    sub with_timeout {
        my ($self, $t, $code) = @_;
        local $timeout = $t;
        return $code->();
    }

    sub with_deadline {
        my ($self, $secs, $code) = @_;
        local $deadline = $secs;
        return $code->();
    }

    sub _call {
        my ($what) = @_;
        push @calls, $what;
        push @bounds, [$what, $timeout, $deadline];
        $main::NOW += $slow if $slow;
        die $fail{$what} if $fail{$what};
    }

    sub get_subsystem {
        _call('get_subsystem');
        return {
            uuid => 's-1', name => $_[1],
            target_nqn => 'nqn.1992-08.com.netapp:sn.1:subsystem.pve',
        };
    }
    sub get_subsystem_host { _call('get_subsystem_host'); return $host }
    sub add_host_to_subsystem { _call('add_host_to_subsystem') }
    sub get_nvme_lifs { _call('get_nvme_lifs'); return [{ ip => '10.1.0.1' }] }
}

my $P = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $dir = File::Temp::tempdir(CLEANUP => 1);
my $run = "$dir/run";
$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = $run;
# an empty sysfs: the node's own NVMe controllers and multipath setting
# must not change what activation does here
$PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = "$dir/sys";

my (%secrets, @connected, @swept, $preflight_err, @inserted);
my $api = FakeActApi->new();

no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $api };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_cli_installed = sub { 1 };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { 'nqn.host1' };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_auth = sub {
    return {
        dhchap_secret => $secrets{dhchap},
        dhchap_ctrl   => $secrets{dhchapc},
        tls_psk       => $secrets{tlspsk},
    };
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_tls_keyring_insert = sub {
    push @inserted, [@_];
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_tls_preflight = sub {
    die $preflight_err if $preflight_err;
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_ensure_connected = sub {
    push @connected, [@_];
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_stranded_objects = sub {
    push @swept, [$FakeActApi::timeout, $FakeActApi::deadline];
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_warn_prefix_collisions = sub {
    push @swept, 'prefix';
};
use warnings 'redefine';

my $scfg = {
    type => 'ontapnvme', mgmt_ip => '10.0.0.1', vserver => 'svm1', subsystem => 'pve',
    username => 'pve', aggregate => 'aggr1',
};
my $stamp = "$run/ontap1";

sub activate {
    my ($cfg) = @_;

    (@FakeActApi::calls, @FakeActApi::bounds, @connected, @swept) = ();
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    my $ok = eval { $P->activate_storage('ontap1', $cfg // $scfg, {}); 1 };
    return ($ok ? undef : $@, join('', @warnings));
}

sub rest_calls { return scalar(@FakeActApi::calls) }

$FakeActApi::host = { nqn => 'nqn.host1' };

# -- the first activation checks and records it --------------------------------

my ($err) = activate();
ok(!defined($err), 'first activation') or diag($err);
is_deeply(\@FakeActApi::calls, ['get_subsystem', 'get_subsystem_host'],
    '... checks subsystem and host entry');
is_deeply([map { $_->[1] } @FakeActApi::bounds], [10, 10], '... each GET waits at most 10 s');
ok(!grep({ !defined($_->[2]) || $_->[2] > 20 } @FakeActApi::bounds),
    '... within a budget of at most 20 s');
ok(-f $stamp, '... stamp written');
is((stat($run))[2] & 07777, 0700, '... in a directory of mode 0700');
is((stat($stamp))[2] & 07777, 0600, '... with mode 0600');
my $line = PVE::Tools::file_read_firstline($stamp);
like($line, qr/\A[0-9a-f]{64} [0-9]+ nqn\.1992-08\.com\.netapp:sn\.1:subsystem\.pve\z/,
    '... holding a digest, the time and the target NQN');
unlike($line, qr/svm1|10\.0\.0\.1|nqn\.host1/, '... none of the inputs in clear');
is(scalar(@connected), 1, '... connects');
is($connected[0][3], 'ontap1', '... this storage');
ok($connected[0][4] && $connected[0][4] <= time() + 20, '... within the same budget');
is_deeply(\@swept, [], '... no sweep, no search for shared prefixes (status() runs them)');

# -- later activations ask ONTAP nothing --------------------------------------

activate();
is(rest_calls(), 0, 'second activation: no REST call');
is(scalar(@connected), 1, '... still checks the connection');

my $digest = PVE::Storage::Custom::OntapNvmeTcpPlugin::_activation_digest(
    $scfg, 'ontap1', 'nqn.host1');
PVE::Storage::Custom::OntapNvmeTcpPlugin::_forget_activation('ontap1');
ok(!-e $stamp, 'forgotten: stamp removed');
PVE::Tools::file_set_contents($stamp, "$digest " . time() . " nqn.x\n");
activate();
is(rest_calls(), 0, 'stamp of another process: no REST call');

$NOW = time() + 599;
activate();
is(rest_calls(), 0, 'after 599 s: still trusted');
$NOW += 2;
activate();
is(rest_calls(), 2, 'after 601 s: checked again');
activate();
is(rest_calls(), 0, '... and trusted again');
$NOW = undef;

PVE::Storage::Custom::OntapNvmeTcpPlugin::_forget_activation('ontap1');
PVE::Tools::file_set_contents($stamp, "$digest " . (time() + 3600) . " nqn.x\n");
activate();
is(rest_calls(), 2, 'stamp from the future: checked');

for my $bad ('garbage', "$digest x nqn.x", "$digest 1 two words") {
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_forget_activation('ontap1');
    PVE::Tools::file_set_contents($stamp, "$bad\n");
    activate();
    is(rest_calls(), 2, "unreadable stamp '$bad': checked");
}

# -- the key: anything the check depends on ------------------------------------

for my $change (
    [mgmt_ip => '10.0.0.9'], [vserver => 'svm2'], [subsystem => 'other'], [nvme_tls => 1],
) {
    my ($k, $v) = @$change;
    activate();
    is(rest_calls(), 0, "before changing $k: trusted");
    activate({ %$scfg, $k => $v });
    is(rest_calls(), 2, "$k changed (on any node): checked again");
    activate();
    is(rest_calls(), 2, '... and again when it changes back');
}

for my $s (qw(dhchap dhchapc tlspsk)) {
    activate();
    $secrets{$s} = "secret-$s";
    activate();
    ok(rest_calls() >= 2, "$s secret set: checked again");
    $secrets{$s} = "secret-$s-rotated";
    activate();
    ok(rest_calls() >= 2, "$s secret rotated: checked again");
    delete $secrets{$s};
}

{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { 'nqn.host2' };
    activate();
    is(rest_calls(), 2, 'host NQN changed: checked again');
}

# -- what is not remembered ---------------------------------------------------

PVE::Storage::Custom::OntapNvmeTcpPlugin::_forget_activation('ontap1');
$FakeActApi::fail{get_subsystem_host} = "cannot reach ONTAP API at https://10.0.0.1\n";
($err) = activate();
like($err, qr/^cannot reach ONTAP API/, 'failed check: activation fails');
ok(!-e $stamp, '... nothing recorded');
delete $FakeActApi::fail{get_subsystem_host};
activate();
is(rest_calls(), 2, '... checked again next time');

# also re-arms the hourly warning, which the secrets above gave already
PVE::Storage::Custom::OntapNvmeTcpPlugin::_invalidate_api_cache('ontap1');
$secrets{dhchap} = 'DHHC-1:00:a:';
$FakeActApi::host = { nqn => 'nqn.host1', dh_hmac_chap => { mode => 'none' } };
my $warn;
($err, $warn) = activate();
ok(!defined($err), 'host entry without the configured auth: activation goes on');
like($warn, qr/lacks the DH-HMAC-CHAP secret the storage configures/, '... warned');
ok(!-e $stamp, '... not recorded');
activate();
is(rest_calls(), 2, '... checked again next time');
$FakeActApi::host = { nqn => 'nqn.host1', dh_hmac_chap => { mode => 'unidirectional' } };
activate();
ok(-e $stamp, 'entry fixed on ONTAP: recorded');
delete $secrets{dhchap};
$FakeActApi::host = { nqn => 'nqn.host1' };

# -- what forgets it ----------------------------------------------------------

activate();
ok(-e $stamp, 'verified');
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub {
        die "command 'nvme connect-all' failed: exit 1\n";
    };
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    like(PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_connect_portal('10.1.0.1', {}, 'ontap1'),
        qr/^command 'nvme connect-all' failed/, 'connect failure: reported');
    like($warnings[0], qr/^nvme connect-all to 10\.1\.0\.1: /, '... warned');
}
ok(!-e $stamp, '... check forgotten');
activate();
is(rest_calls(), 2, '... checked again next time');
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub { };
    is(PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_connect_portal('10.1.0.1', {}, 'ontap1'),
        undef, 'connect success: reported');
}
ok(-e $stamp, '... check kept');

PVE::Storage::Custom::OntapNvmeTcpPlugin::_invalidate_api_cache('ontap1');
ok(!-e $stamp, 'storage updated or removed: forgotten');

activate({ %$scfg, nvme_tls => 1 });
ok(-e $stamp, 'TLS storage verified');
$preflight_err = "storage 'ontap1': nvme_tls is enabled but no NVMe TLS PSK is present\n";
($err) = activate({ %$scfg, nvme_tls => 1 });
like($err, qr/no NVMe TLS PSK is present/, 'TLS preflight failed: activation fails');
ok(!-e $stamp, '... check (and with it the keyring insert) forgotten');
$preflight_err = undef;

# -- a TLS PSK rotated, applied per node as the README says ----------------------

# The node's host entry is removed on ONTAP first, the node disconnected
# right after: the activation that still trusts the check connects and is
# refused, which forgets the check, and the next one adds the entry back and
# loads the new PSK in place of the one in the keyring.
my $tls = { %$scfg, nvme_tls => 1 };
$secrets{tlspsk} = 'psk-old';
$FakeActApi::host = { nqn => 'nqn.host1', tls => { key_type => 'configured' } };
activate($tls);
$secrets{tlspsk} = 'psk-new';
activate($tls);
ok(-e $stamp, 'PSK rotated: the old entry still passes the check (its PSK is not shown)');

$FakeActApi::host = undef;
@inserted = ();
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_ensure_connected = sub {
        my ($cfg, $api, $copts, $storeid, $end, $nqn) = @_;
        local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub {
            die "command 'nvme connect' failed: exit 1\n";
        };
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_connect_portal(
            '10.1.0.1', $copts, $storeid, $nqn,
        );
    };
    ($err, $warn) = activate($tls);
}
is(rest_calls(), 0, 'entry removed, node disconnected: the check is still trusted');
like($warn, qr/^nvme connect to 10\.1\.0\.1: /m, '... the connect is refused');
ok(!-e $stamp, '... which forgets the check');
ok(!grep({ $_->[4] } @inserted), '... the keyring left as it is');

@inserted = ();
activate($tls);
is_deeply(\@FakeActApi::calls, ['get_subsystem', 'get_subsystem_host', 'add_host_to_subsystem'],
    'next activation: the entry added back');
is_deeply([map { [$_->[3], $_->[4]] } grep { $_->[4] } @inserted], [['psk-new', 1]],
    '... and the new PSK loaded in place of the old one');
ok(-e $stamp, '... the check recorded');
delete $secrets{tlspsk};
$FakeActApi::host = { nqn => 'nqn.host1' };

# -- the stamp's name -----------------------------------------------------------

my $name = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_activation_stamp;
is($name->('st.1-a_b'), "$run/st.1-a_b", 'storage id names the stamp');
is($name->($_), undef, "no stamp for '" . ($_ =~ s/\n/\\n/r) . "'")
    for ('../x', 'a/b', '.x', 'x.', '', "a\nb");

# -- the budget ---------------------------------------------------------------

PVE::Storage::Custom::OntapNvmeTcpPlugin::_forget_activation('ontap1');
$NOW = time();
$FakeActApi::slow = 15;
($err) = activate();
ok(!defined($err), 'slow ONTAP: activation still completes') or diag($err);
my @dl = map { $_->[2] } @FakeActApi::bounds;
ok($dl[0] <= 20 && $dl[1] <= 5, '... the second GET gets what is left of the budget')
    or diag(explain(\@dl));

PVE::Storage::Custom::OntapNvmeTcpPlugin::_forget_activation('ontap1');
$FakeActApi::slow = 25;
($err) = activate();
like($err, qr/^ONTAP time budget exhausted: ONTAP took longer to answer than the 20s/,
    'budget spent before the host lookup: activation fails');
is_deeply(\@FakeActApi::calls, ['get_subsystem'], '... no further request');
$FakeActApi::slow = 0;
$NOW = undef;

(@FakeActApi::calls, @FakeActApi::bounds) = ();
is_deeply(scalar(PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_portals({}, $api, time() + 20)),
    ['10.1.0.1'], 'LIF discovery');
is_deeply($FakeActApi::bounds[0], ['get_nvme_lifs', 10, 20], '... bounded too');

done_testing();
