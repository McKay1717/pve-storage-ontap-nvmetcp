#!/usr/bin/perl

# Host registration is additive: activation creates a missing subsystem and
# adds this node's missing host entry with the configured auth, but never
# removes or re-creates an existing entry (that cut the node off every
# namespace of the subsystem, on every poll of every node). An entry whose
# auth is not the storage's (a controller secret it lacks included) gets an
# hourly warning with the per-node remedy, for each thing it lacks.
# The TLS PSK is only used with nvme_tls, as for the connection. The REST
# client is replaced by a stand-in; nothing touches ONTAP, nvme-cli or
# /etc/pve.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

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

package FakeHostApi {
    sub new { my ($class, %o) = @_; return bless { calls => [], %o }, $class }

    sub with_timeout { return $_[2]->() }
    sub with_deadline { return $_[2]->() }

    sub get_subsystem {
        my ($self, $name) = @_;
        push @{$self->{calls}}, "get_subsystem $name";
        return $self->{subsys};
    }

    sub create_subsystem {
        my ($self, $name) = @_;
        push @{$self->{calls}}, "create_subsystem $name";
        $self->{subsys} = { uuid => 's-1', name => $name, target_nqn => 'nqn.t:subsystem.pve' };
    }

    sub get_subsystem_host {
        my ($self, $uuid, $nqn, %want) = @_;
        push @{$self->{calls}}, "get_subsystem_host $uuid $nqn";
        $self->{want} = \%want;
        return $self->{host};
    }

    sub add_host_to_subsystem {
        my ($self, $uuid, $nqn, $auth) = @_;
        push @{$self->{calls}}, "add_host_to_subsystem $uuid $nqn";
        $self->{posted} = $auth;
    }

    sub remove_host_from_subsystem {
        my ($self) = @_;
        push @{$self->{calls}}, 'remove_host_from_subsystem';
    }
}

my $P = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $subsys = { uuid => 's-1', name => 'pve', target_nqn => 'nqn.t:subsystem.pve' };
my (%secrets, @inserted);

no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_auth = sub {
    return {
        dhchap_secret => $secrets{dhchap},
        dhchap_ctrl   => $secrets{dhchapc},
        tls_psk       => $secrets{tlspsk},
    };
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { return 'nqn.host1' };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_tls_keyring_insert = sub {
    push @inserted, [@_];
};
use warnings 'redefine';

my $n = 0;
sub ensure {
    my ($scfg, %api) = @_;

    @inserted = ();
    my $api = FakeHostApi->new(subsys => {%$subsys}, %api);
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    # a storage of its own per call, so that the hourly warning is not muted
    my $storeid = 'st' . ++$n;
    my ($got, $matches) = PVE::Storage::Custom::OntapNvmeTcpPlugin::_ensure_subsystem_and_host(
        $api, { vserver => 'svm1', subsystem => 'pve', %$scfg }, $storeid,
    );
    return ($api, $matches, join('', @warnings), $got, $storeid);
}

my $cleared = sub { %secrets = () };

# -- an entry is added when missing -------------------------------------------

$cleared->();
my ($api, $matches, $warn, $got) = ensure({});
is_deeply($api->{calls}, ['get_subsystem pve', 'get_subsystem_host s-1 nqn.host1',
    'add_host_to_subsystem s-1 nqn.host1'], 'missing entry: added');
is_deeply($api->{want}, { chap => 0, tls => 0 }, '... no auth field asked for');
ok(!$api->{posted}{dhchap_secret} && !$api->{posted}{tls_psk}, '... without auth');
is($matches, 1, '... matches');
is($got->{target_nqn}, 'nqn.t:subsystem.pve', '... subsystem returned');

($api, $matches) = ensure({}, subsys => undef);
is_deeply([@{$api->{calls}}[0 .. 2]], ['get_subsystem pve', 'create_subsystem pve',
    'get_subsystem pve'], 'missing subsystem: created and read back');
like($api->{calls}[-1], qr/^add_host_to_subsystem /, '... then the entry added');

%secrets = (dhchap => 'DHHC-1:00:a:', dhchapc => 'DHHC-1:00:b:');
($api, $matches) = ensure({});
is_deeply($api->{want}, { chap => 1, tls => 0 }, 'CHAP configured: its mode asked for');
is($api->{posted}{dhchap_secret}, 'DHHC-1:00:a:', '... added with the host secret');
is($api->{posted}{dhchap_ctrl}, 'DHHC-1:00:b:', '... and the controller secret');

%secrets = (tlspsk => 'NVMeTLSkey-1:01:k:');
($api, $matches) = ensure({});
is_deeply($api->{want}, { chap => 0, tls => 0 }, 'PSK without nvme_tls: TLS not asked for');
ok(!defined($api->{posted}{tls_psk}), '... the entry added without PSK');
is(scalar(@inserted), 0, '... nothing put in the keyring');

($api, $matches) = ensure({ nvme_tls => 1 });
is_deeply($api->{want}, { chap => 0, tls => 1 }, 'PSK with nvme_tls: TLS asked for');
is($api->{posted}{tls_psk}, 'NVMeTLSkey-1:01:k:', '... the entry added with the PSK');
is_deeply([map { [@$_[1 .. 4]] } @inserted],
    [['nqn.t:subsystem.pve', 'nqn.host1', 'NVMeTLSkey-1:01:k:', 1]],
    '... and the PSK put in the keyring, whatever it held');

($api, $matches) = ensure({ nvme_tls => 1 }, host => { nqn => 'nqn.host1',
    tls => { key_type => 'configured' } });
is_deeply([map { [@$_[1 .. 4]] } @inserted],
    [['nqn.t:subsystem.pve', 'nqn.host1', 'NVMeTLSkey-1:01:k:', 0]],
    'entry present: the PSK put in the keyring if it has none');

# -- an existing entry is never removed ---------------------------------------

$cleared->();
($api, $matches, $warn) = ensure({}, host => { nqn => 'nqn.host1' });
is_deeply($api->{calls}, ['get_subsystem pve', 'get_subsystem_host s-1 nqn.host1'],
    'entry present, no auth: nothing changed');
is($matches, 1, '... matches');
is($warn, '', '... silently');

%secrets = (dhchap => 'DHHC-1:00:a:', tlspsk => 'NVMeTLSkey-1:01:k:');
my $both = { nqn => 'nqn.host1', dh_hmac_chap => { mode => 'bidirectional' },
    tls => { key_type => 'configured' } };
($api, $matches, $warn) = ensure({ nvme_tls => 1 }, host => $both);
is($matches, 1, 'entry with CHAP and PSK: matches');
is($warn, '', '... silently');
is(scalar(grep { /add_host|remove_host/ } @{$api->{calls}}), 0, '... untouched');

my $storeid;
my $plain = { nqn => 'nqn.host1', dh_hmac_chap => { mode => 'none' },
    tls => { key_type => 'none' } };
($api, $matches, $warn, undef, $storeid) = ensure({ nvme_tls => 1 }, host => $plain);
is($matches, 0, 'entry without the configured auth: does not match');
is(scalar(grep { /add_host|remove_host/ } @{$api->{calls}}), 0,
    '... neither removed nor added again');
like($warn,
    qr/^storage '\Q$storeid\E': the host entry of this node \(nqn\.host1\) on subsystem 'pve'/,
    '... warned');
like($warn, qr/ lacks the DH-HMAC-CHAP secret and the TLS PSK the storage configures\. /,
    '... saying what it lacks');
like($warn, qr/'nvme disconnect -n nqn\.t:subsystem\.pve'/, '... remedy: disconnect');
like($warn,
    qr/'vserver nvme subsystem host remove -vserver svm1 -subsystem pve -host-nqn nqn\.host1'/,
    '... remove the entry on ONTAP');
like($warn, qr/\Q-host-nqn nqn.host1'), right after that run 'nvme disconnect -n\E/,
    '... the entry removed before the node disconnects');
like($warn, qr/\Qthen run 'pvesm status' on it until its paths are back (the first connect is\E
    \Q refused): activation adds the entry back\E/x, '... re-add');
is(($warn =~ tr/\n//), 1, '... on one line');

{
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    my ($again) = (PVE::Storage::Custom::OntapNvmeTcpPlugin::_ensure_subsystem_and_host(
        FakeHostApi->new(subsys => {%$subsys}, host => $plain),
        { vserver => 'svm1', subsystem => 'pve', nvme_tls => 1 }, $storeid,
    ))[1];
    is($again, 0, 'again: still does not match');
    is(scalar(@warnings), 0, '... warned at most hourly');
}

# -- hourly, per thing the entry lacks ------------------------------------------
# Muted per storage alone, the warning of a controller secret configured within
# the hour of a warning about the host secret went unsaid by pvestatd (defect
# 26 of the lab run of 1.4-3).

{
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    my $poll = sub {
        my ($host) = @_;
        @warnings = ();
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_ensure_subsystem_and_host(
            FakeHostApi->new(subsys => {%$subsys}, host => $host),
            { vserver => 'svm1', subsystem => 'pve' }, 'st-hourly',
        );
        return join('', @warnings);
    };
    local $NOW = 1_000_000;
    my %before = %secrets;
    my $none = { nqn => 'nqn.host1', dh_hmac_chap => { mode => 'none' } };
    my $uni = { nqn => 'nqn.host1', dh_hmac_chap => { mode => 'unidirectional' } };

    %secrets = (dhchap => 'DHHC-1:00:a:');
    like($poll->($none), qr/ lacks the DH-HMAC-CHAP secret the storage configures\. /,
        'entry without the host secret: warned');
    $NOW += 60;
    is($poll->($none), '', '... not again within the hour');

    %secrets = (dhchap => 'DHHC-1:00:a:', dhchapc => 'DHHC-1:00:b:');
    $NOW += 60;
    like($poll->($uni), qr/ lacks the DH-HMAC-CHAP controller secret the storage configures\. /,
        'then a controller secret it lacks, within the hour: warned at once');
    $NOW += 60;
    is($poll->($uni), '', '... not again within the hour');

    %secrets = (dhchap => 'DHHC-1:00:a:');
    $NOW += 60;
    is($poll->($none), '', 'the host secret again, within its hour: still muted');
    $NOW += 3600;
    like($poll->($none), qr/ lacks the DH-HMAC-CHAP secret the storage configures\. /,
        '... warned again an hour after');
    %secrets = (dhchap => 'DHHC-1:00:a:', dhchapc => 'DHHC-1:00:b:');
    is(($poll->($uni) =~ tr/\n//), 1, '... and the controller secret, an hour after its own');
    %secrets = %before;
}

($api, $matches, $warn) = ensure({ nvme_tls => 1 },
    host => { nqn => 'nqn.host1', dh_hmac_chap => { mode => 'unidirectional' } });
is($matches, 0, 'TLS key type not reported: does not match');
like($warn, qr/ may lack the TLS PSK the storage configures \(ONTAP does not report it;/,
    '... unknown, not taken for "none"');

($api, $matches, $warn) = ensure({ nvme_tls => 1 }, host => { nqn => 'nqn.host1',
    auth_unknown => 1, dh_hmac_chap => { mode => 'unidirectional' } });
is($matches, 0, 'fields refused by ONTAP: does not match');
like($warn, qr/ may lack the DH-HMAC-CHAP secret and the TLS PSK the storage configures \(ONTAP/,
    '... both unknown');
like($warn, qr/\(ONTAP does not report them; older ONTAP releases lack the fields\)/,
    '... in the plural');

%secrets = (dhchap => 'DHHC-1:00:a:');
($api, $matches, $warn) = ensure({}, host => { nqn => 'nqn.host1', dh_hmac_chap => 'none' });
is($matches, 0, 'malformed reply: does not match');
like($warn, qr/ may lack the DH-HMAC-CHAP secret/, '... unknown');

# -- the controller secret ---------------------------------------------------

%secrets = (dhchap => 'DHHC-1:00:a:', dhchapc => 'DHHC-1:00:b:');
($api, $matches, $warn) = ensure({},
    host => { nqn => 'nqn.host1', dh_hmac_chap => { mode => 'unidirectional' } });
is($matches, 0, 'controller secret, entry with the host secret only: does not match');
like($warn, qr/ lacks the DH-HMAC-CHAP controller secret the storage configures\. /,
    '... said');
is(scalar(grep { /add_host|remove_host/ } @{$api->{calls}}), 0, '... untouched');

($api, $matches, $warn) = ensure({},
    host => { nqn => 'nqn.host1', dh_hmac_chap => { mode => 'bidirectional' } });
is($matches, 1, '... bidirectional entry: matches');
is($warn, '', '... silently');

%secrets = (dhchapc => 'DHHC-1:00:b:');
($api, $matches, $warn) = ensure({}, host => { nqn => 'nqn.host1' });
is_deeply($api->{want}, { chap => 0, tls => 0 }, 'controller secret alone: not used');
is($matches, 1, '... matches');

done_testing();
