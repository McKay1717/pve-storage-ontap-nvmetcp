#!/usr/bin/perl

# 'pvesm set' of mgmt_ip, username, password, verify_ssl or svm_scoped: the
# new settings are tried on ONTAP (SVM and subsystem lookups) before anything
# is written, ONTAP's refusal is reported and nothing is saved. A new mgmt_ip
# must show the subsystem and, while the old one still answers, the same SVM;
# a new mgmt_ip or verify_ssl turned off needs the storage's current password
# given with it, unless root@pam makes the change: an endpoint the caller
# runs would take any. So only root@pam may save a password ONTAP could not
# check, and for anyone else a new mgmt_ip needs the old endpoint to show
# the same SVM with the stored password, or to be gone. A wrong current
# password is logged, and after 5 within 15 minutes none is compared. The
# password cannot be deleted. mgmt_ip and username are settable but stay
# required. The REST client is replaced by a stand-in; nothing touches
# ONTAP, /etc/pve or /run.

use strict;
use warnings;

our $NOW;
BEGIN { *CORE::GLOBAL::time = sub () { return $main::NOW // CORE::time() } }

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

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
use TypeSchema qw(type_props);

# endpoints by mgmt_ip: the SVM UUID they show, the subsystems they hold, or
# the error every request gets
our %ENDPOINT;

package FakeUpdApi {
    our @built;

    sub new {
        my ($class, %o) = @_;
        push @built, {%o};
        return bless {%o}, $class;
    }

    sub with_deadline { return $_[2]->() }
    sub with_timeout { return $_[2]->() }

    sub _ep {
        my ($self) = @_;
        my $ep = $main::ENDPOINT{ $self->{mgmt_ip} }
            // die "cannot reach ONTAP API at https://$self->{mgmt_ip} on GET /api/svm/svms:"
            . " Can't connect\n";
        die $ep->{err} if $ep->{err};
        die "ONTAP API error (401) on GET /api/svm/svms at https://$self->{mgmt_ip}: denied\n"
            if (!$ep->{any_pw} && ($ep->{pw} // 'newpw') ne $self->{password})
            || ($ep->{user} // 'pve') ne $self->{username};
        return $ep;
    }
    sub get_svm_uuid { return $_[0]->_ep()->{uuid} }
    sub get_subsystem { return $_[0]->_ep()->{subsys}{ $_[1] } ? { uuid => 's1' } : undef }
}

my $class = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $storeid = 'ontaptest';
my (@saved, @deleted, @reconciled, $stored_pw, @syslog);
my $run = File::Temp::tempdir(CLEANUP => 1);
$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = $run;

no warnings 'redefine';
local *PVE::Storage::OntapNvmeTcp::Api::new = sub { shift; return FakeUpdApi->new(@_) };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub {
    my ($scfg) = @_;
    return FakeUpdApi->new(%$scfg, password => $stored_pw);
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_read_password = sub {
    return $stored_pw // die "password file not found\n";
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_save_secret = sub { push @saved, $_[1] };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_delete_secret = sub { push @deleted, $_[1] };
require PVE::SafeSyslog;
local *PVE::SafeSyslog::syslog = sub { my ($lvl, $fmt, @a) = @_; push @syslog, sprintf($fmt, @a) };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_reconcile_snapshot_policy = sub {
    push @reconciled, $_[1];
};
use warnings 'redefine';

my $scfg = {
    type => 'ontapnvme', mgmt_ip => '10.0.0.1', username => 'pve', vserver => 'svm1',
    subsystem => 'pve', aggregate => 'aggr1',
};

sub update {
    my ($update, $delete, $sensitive) = @_;

    (@saved, @deleted, @reconciled, @FakeUpdApi::built) = ();
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    my $ok = eval {
        $class->on_update_hook_full($storeid, $scfg, $update, $delete, $sensitive // {});
        1;
    };
    return ($ok ? undef : $@, join('', @warnings));
}

sub reset_endpoints {
    $stored_pw = 'oldpw';
    %ENDPOINT = (
        '10.0.0.1' => { uuid => 'uuid-A', subsys => { pve => 1 }, pw => 'oldpw' },
        '10.0.0.9' => { uuid => 'uuid-A', subsys => { pve => 1 }, pw => 'oldpw' },
        '10.0.0.7' => { uuid => 'uuid-B', subsys => { pve => 1 }, pw => 'oldpw' },
        '10.0.0.6' => { uuid => 'uuid-A', subsys => {}, pw => 'oldpw' },
    );
}

# -- mgmt_ip ------------------------------------------------------------

reset_endpoints();
my ($err, $warn) = update({ mgmt_ip => '10.0.0.9' });
ok(!defined($err), 'new mgmt_ip reaching the same SVM accepted') or diag($err);
is($FakeUpdApi::built[0]{mgmt_ip}, '10.0.0.9', '... checked with the new mgmt_ip');
is($FakeUpdApi::built[0]{password}, 'oldpw', '... and the stored password');
is_deeply(\@saved, [], '... nothing to save');

($err) = update({ mgmt_ip => '10.0.0.7' });
like($err, qr/^mgmt_ip 10\.0\.0\.7 reaches SVM 'svm1' with UUID uuid-B, the current mgmt_ip/,
    'another SVM of that name refused');
like($err, qr/edit mgmt_ip in \/etc\/pve\/storage\.cfg$/, '... saying how to force it');

delete $ENDPOINT{'10.0.0.1'};
($err) = update({ mgmt_ip => '10.0.0.7' });
ok(!defined($err), 'old endpoint gone: the new SVM is accepted (disaster recovery)');
reset_endpoints();

($err) = update({ mgmt_ip => '10.0.0.6' });
is($err, "subsystem 'pve' not found in SVM 'svm1' at 10.0.0.6 as 'pve': not the storage"
    . " system this storage was set up on? Nothing was changed\n", 'subsystem missing: refused');

($err) = update({ mgmt_ip => '10.0.0.8' });
is($err, "cannot use the new settings (SVM 'svm1' at 10.0.0.8 as 'pve'), nothing was"
    . " changed: cannot reach ONTAP API at https://10.0.0.8 on GET /api/svm/svms: Can't"
    . " connect\n", 'unreachable new mgmt_ip refused');

($err) = update({ mgmt_ip => 'svm1.25lab' });
like($err, qr/^mgmt_ip: the last label of host name 'svm1\.25lab' \('25lab'\)/,
    'host name ONTAP rejects refused');
is(scalar(@FakeUpdApi::built), 0, '... before ONTAP is asked');

# -- account and password -----------------------------------------------

$ENDPOINT{'10.0.0.1'}{user} = 'vsadmin';
$ENDPOINT{'10.0.0.1'}{pw} = 'newpw';
($err) = update({ username => 'vsadmin' }, undef, { password => 'wrong' });
like($err, qr/^cannot use the new settings \(SVM 'svm1' at 10\.0\.0\.1 as 'vsadmin'\), nothing was/,
    'refused account change');
like($err, qr/ONTAP API error \(401\) on GET \/api\/svm\/svms at https:\/\/10\.0\.0\.1: denied$/,
    '... with ONTAP\'s error');
is_deeply(\@saved, [], '... password not saved');

($err) = update({ username => 'vsadmin' }, undef, { password => 'newpw' });
ok(!defined($err), 'account change accepted') or diag($err);
is_deeply(\@saved, ['pw'], '... password saved');
reset_endpoints();

$ENDPOINT{'10.0.0.1'}{subsys} = {};
($err, $warn) = update({ username => 'pve' });
ok(!defined($err), 'same endpoint, subsystem missing: accepted');
like($warn, qr/^subsystem 'pve' not found in SVM 'svm1' at 10\.0\.0\.1 as 'pve' \(activating/,
    '... with a warning');
reset_endpoints();

$ENDPOINT{'10.0.0.1'}{pw} = 'newpw';
($err) = update({}, undef, { password => 'newpw' });
ok(!defined($err) && "@saved" eq 'pw', 'new password checked and saved');
($err) = update({}, undef, { password => 'nope' });
like($err, qr/ONTAP API error \(401\)/, 'wrong new password refused');
is_deeply(\@saved, [], '... not saved');

delete $ENDPOINT{'10.0.0.1'};
($err, $warn) = update({}, undef, { password => 'newpw' });
ok(!defined($err), 'ONTAP unreachable: a new password alone is saved');
is_deeply(\@saved, ['pw'], '... indeed');
like($warn, qr/^cannot check the new password on ONTAP, saving it anyway: cannot reach/,
    '... with a warning');
reset_endpoints();

($err) = update({}, ['password'], { password => undef });
is($err, "the ONTAP password of storage 'ontaptest' cannot be deleted, the storage cannot"
    . " be managed without it; set a new one with 'pvesm set ontaptest --password'\n",
    'password deletion refused');
is_deeply(\@deleted, [], '... nothing deleted');

($err) = update({}, undef, { password => '' });
is($err, "the ONTAP password cannot be empty\n", 'empty password refused');

# -- who may send the stored password elsewhere ----------------------------
# a storage update needs only Datastore.Allocate on /storage; the password is
# root's: a new mgmt_ip, or verify_ssl turned off, needs it given along,
# unless root@pam makes the change, and nothing is sent before. Only the
# stored password will do: an endpoint the caller runs accepts any, and the
# nodes would then send it the storage's NVMe secrets with their host entries

package FakeRpcEnv {
    sub get_user { return $_[0]->{user} }
}

{
    my $user;
    no warnings 'redefine';
    local *PVE::RPCEnvironment::get = sub { return bless { user => $user }, 'FakeRpcEnv' };
    use warnings 'redefine';

    $user = 'alice@pve';
    reset_endpoints();

    # switching the account is root@pam's: with an account of their own on
    # the cluster, the caller would know the password stored with it, which
    # would then prove a new mgmt_ip of theirs
    ($err) = update({ username => 'alice-ontap' }, undef, { password => 'alice-own' });
    is($err, "only root\@pam can change the ONTAP account (username) of storage 'ontaptest':"
        . " its password is what proves a later change of mgmt_ip or verify_ssl\n",
        'delegated user, another ONTAP account: refused');
    is(scalar(@FakeUpdApi::built), 0, '... before anything is sent');
    is_deeply(\@saved, [], '... nothing saved');
    ($err) = update({}, ['username']);
    like($err, qr/^only root\@pam can change the ONTAP account/, '... deleting it too');
    ($err) = update({ username => 'pve' });
    ok(!defined($err), '... the same account given again: accepted') or diag($err);
    # the second step of the swap: the password of the account it would
    # have stored is not the stored one
    ($err) = update({ mgmt_ip => '10.6.6.6' }, undef, { password => 'alice-own' });
    like($err, qr/^\Qchanging mgmt_ip sends the stored ONTAP password to 10.6.6.6: the password\E
        \Q given with --password is not the storage's current ONTAP password\E/x,
        '... so a new mgmt_ip with that account\'s password: refused');
    is(scalar(@FakeUpdApi::built), 0, '... before anything is sent');
    reset_endpoints();

    ($err) = update({ mgmt_ip => '10.0.0.9' });
    my $how = "give the storage's current ONTAP password with --password together with this"
        . " change (root\@pam need not); to set a new password too, set it first";
    is($err, "changing mgmt_ip sends the stored ONTAP password to 10.0.0.9: $how\n",
        'delegated user, new mgmt_ip without --password: refused');
    is(scalar(@FakeUpdApi::built), 0, '... before anything is sent');

    ($err) = update({ mgmt_ip => '10.0.0.9', verify_ssl => 0 });
    like($err, qr/^changing mgmt_ip sends the stored ONTAP password to 10\.0\.0\.9: give/,
        '... with verify_ssl off too');
    is(scalar(@FakeUpdApi::built), 0, '... nothing sent');

    ($err) = update({ verify_ssl => 0 });
    is($err, "turning verify_ssl off sends the stored ONTAP password without checking ONTAP's"
        . " certificate: $how\n", 'delegated user, verify_ssl off: refused');
    is(scalar(@FakeUpdApi::built), 0, '... nothing sent');
    ($err) = update({}, ['verify_ssl']);
    ok(!defined($err), '... deleting it while it is not set changes nothing: accepted')
        or diag($err);
    {
        local $scfg->{verify_ssl} = 0;
        ($err) = update({}, ['verify_ssl']);
        ok(!defined($err), '... turning it back on: accepted') or diag($err);
    }
    {
        local $scfg->{verify_ssl} = 1;
        ($err) = update({}, ['verify_ssl']);
        ok(!defined($err), '... deleting it when on (the default is on): accepted') or diag($err);
    }

    ($err) = update({ mgmt_ip => '10.0.0.9' }, undef, { password => 'oldpw' });
    ok(!defined($err), '... with --password: accepted') or diag($err);
    is($FakeUpdApi::built[0]{password}, 'oldpw', '... checked with the password given');

    ($err) = update({ mgmt_ip => '10.0.0.9' }, undef, { password => 'guess' });
    is($err, "changing mgmt_ip sends the stored ONTAP password to 10.0.0.9: the password"
        . " given with --password is not the storage's current ONTAP password; $how. Nothing"
        . " was changed\n", '... another one refused');
    is(scalar(@FakeUpdApi::built), 0, '... before anything is sent');

    # an endpoint of the caller's: it accepts any password and shows the SVM
    # UUID the subsystem NQN gives away
    $ENDPOINT{'10.6.6.6'} = { uuid => 'uuid-A', subsys => { pve => 1 }, any_pw => 1 };
    ($err) = update({ mgmt_ip => '10.6.6.6' }, undef, { password => 'alice-own' });
    like($err, qr/^\Qchanging mgmt_ip sends the stored ONTAP password to 10.6.6.6: the password\E
        \Q given with --password is not the storage's current ONTAP password\E/x,
        'an endpoint that takes any password: refused all the same');
    is(scalar(@FakeUpdApi::built), 0, '... before anything is sent');
    is_deeply(\@saved, [], '... nothing saved');
    ($err) = update({ verify_ssl => 0 }, undef, { password => 'guess' });
    like($err, qr/^turning verify_ssl off .*: the password given with --password is not the/,
        '... verify_ssl off with another password: refused');
    is(scalar(@FakeUpdApi::built), 0, '... before anything is sent');
    ($err) = update({ verify_ssl => 0 }, undef, { password => 'oldpw' });
    ok(!defined($err), '... with the stored one: accepted') or diag($err);

    $ENDPOINT{'10.0.0.1'}{pw} = $ENDPOINT{'10.0.0.9'}{pw} = 'newpw';
    ($err) = update({ mgmt_ip => '10.0.0.9' }, undef, { password => 'newpw' });
    like($err, qr/is not the storage's current ONTAP password; .* set it first/,
        '... a move with a new password: refused');
    ($err) = update({}, undef, { password => 'newpw' });
    ok(!defined($err), '... the new password set first: accepted') or diag($err);
    $stored_pw = 'newpw';
    ($err) = update({ mgmt_ip => '10.0.0.9' }, undef, { password => 'newpw' });
    ok(!defined($err), '... then the move with it: accepted') or diag($err);
    reset_endpoints();

    $stored_pw = undef;
    ($err) = update({ mgmt_ip => '10.0.0.9' }, undef, { password => 'oldpw' });
    is($err, "changing mgmt_ip sends the stored ONTAP password to 10.0.0.9: no ONTAP"
        . " password is stored for storage 'ontaptest', only root\@pam can make this"
        . " change\n", '... no password stored: refused');
    is(scalar(@FakeUpdApi::built), 0, '... before anything is sent');
    reset_endpoints();

    $ENDPOINT{'10.0.0.1'}{uuid} = 'uuid-secret';
    ($err) = update({ mgmt_ip => '10.0.0.9' }, undef, { password => 'oldpw' });
    like($err, qr/^\Qmgmt_ip 10.0.0.9 reaches SVM 'svm1' with UUID uuid-A, the current mgmt_ip\E
        \Q 10.0.0.1 another one: two SVMs\E/x, 'another SVM: refused');
    unlike($err, qr/uuid-secret/, '... without naming the current SVM\'s UUID');
    reset_endpoints();

    $ENDPOINT{'10.0.0.1'}{user} = 'vsadmin';
    ($err) = update({ username => 'vsadmin' });
    like($err, qr/^only root\@pam can change the ONTAP account \(username\)/,
        '... another account on the same endpoint: root@pam\'s');
    is(scalar(@FakeUpdApi::built), 0, '... before anything is sent');
    reset_endpoints();

    # a password ONTAP did not accept would pass for the stored one: set it
    # while ONTAP cannot be reached, then move the storage to an endpoint of
    # the caller's with it
    delete $ENDPOINT{'10.0.0.1'};
    ($err) = update({}, undef, { password => 'alice-own' });
    like($err, qr/^\Qcannot check the new password on ONTAP (SVM 'svm1' at 10.0.0.1 as 'pve'),\E
        \Q nothing was changed: only root\E\@\Qpam can save a password ONTAP has not accepted;\E
        \Q retry when ONTAP answers: cannot reach ONTAP API\E/x,
        'delegated user, ONTAP unreachable: a new password alone is refused');
    is_deeply(\@saved, [], '... not saved');
    reset_endpoints();

    # the old endpoint refuses the stored password (set by root, or changed
    # on ONTAP since): it cannot confirm the SVM
    $ENDPOINT{'10.6.6.6'} = { uuid => 'uuid-A', subsys => { pve => 1 }, any_pw => 1 };
    $stored_pw = 'alice-own';
    ($err) = update({ mgmt_ip => '10.6.6.6' }, undef, { password => 'alice-own' });
    is($err, "the current mgmt_ip 10.0.0.1 answers, but cannot confirm that 10.6.6.6 reaches"
        . " the same SVM (ONTAP API error (401) on GET /api/svm/svms at https://10.0.0.1:"
        . " denied): only root\@pam can make this change while it does. Nothing was changed\n",
        'delegated user, the old endpoint refuses the stored password: refused');
    is_deeply(\@saved, [], '... nothing saved');
    $ENDPOINT{'10.0.0.1'}{err} = "ONTAP API error (503) on GET /api/svm/svms: busy\n";
    ($err) = update({ mgmt_ip => '10.6.6.6' }, undef, { password => 'alice-own' });
    like($err, qr/^the current mgmt_ip 10\.0\.0\.1 answers, but cannot confirm/,
        '... or answers with another error: refused');
    delete $ENDPOINT{'10.0.0.1'};
    ($err) = update({ mgmt_ip => '10.6.6.6' }, undef, { password => 'alice-own' });
    ok(!defined($err), '... the old endpoint gone: accepted (its password was root\'s)')
        or diag($err);
    reset_endpoints();
    delete $ENDPOINT{'10.6.6.6'};

    # the stored password is compared on the node, where ONTAP's lockout
    # and audit log do not see it: each wrong one is logged, and after 5
    # within 15 minutes, none is compared on this node until they end
    {
        local $NOW = 1_800_000_000;
        @syslog = ();
        for my $i (1 .. 5) {
            ($err) = update({ mgmt_ip => '10.0.0.9' }, undef, { password => "guess$i" });
            like($err, qr/is not the storage's current ONTAP password/, "wrong proof $i: refused");
            $NOW += 60;
        }
        is(scalar(@syslog), 5, '... each logged');
        is($syslog[0], "ontapnvme storage plugin: storage 'ontaptest': user 'alice\@pve' gave a"
            . " wrong current ONTAP password with a change that needs it (changing mgmt_ip"
            . " sends the stored ONTAP password to 10.0.0.9); 1 of 5 allowed on this node within"
            . " 15 minutes", '... with the user and the change');
        ok(-s "$run/ontaptest\@password-proof", '... counted for the node');
        @syslog = ();
        ($err) = update({ mgmt_ip => '10.0.0.9' }, undef, { password => 'oldpw' });
        is($err, "changing mgmt_ip sends the stored ONTAP password to 10.0.0.9: 5 wrong"
            . " passwords were given for storage 'ontaptest' on this node within 15 minutes, so"
            . " no more are compared for 10 minute(s): retry then, or have root\@pam make the"
            . " change. Nothing was changed\n", 'then even the right one: refused');
        is(scalar(@FakeUpdApi::built) + @syslog, 0, '... before anything is sent or logged');
        ($err) = update({ verify_ssl => 0 }, undef, { password => 'oldpw' });
        like($err, qr/^turning verify_ssl off .*: 5 wrong passwords were given/,
            '... for verify_ssl off too');
        $user = 'root@pam';
        ($err) = update({ mgmt_ip => '10.0.0.9' });
        ok(!defined($err), '... not for root@pam') or diag($err);
        $user = 'alice@pve';
        ($err) = update({}, undef, { password => 'oldpw' });
        ok(!defined($err), '... nor for a password alone, which ONTAP checks') or diag($err);

        # 15 minutes after the first
        $NOW = 1_800_000_000 + 900;
        ($err) = update({ mgmt_ip => '10.0.0.9' }, undef, { password => 'guess6' });
        like($err, qr/is not the storage's current ONTAP password/,
            'the window over: compared again');
        ($err) = update({ mgmt_ip => '10.0.0.9' }, undef, { password => 'oldpw' });
        ok(!defined($err), '... the right one: accepted') or diag($err);
        ok(!-e "$run/ontaptest\@password-proof", '... and the count dropped');
        for my $i (1 .. 4) {
            update({ mgmt_ip => '10.0.0.9' }, undef, { password => "guess$i" });
        }
        ($err) = update({ mgmt_ip => '10.0.0.9' }, undef, { password => 'oldpw' });
        ok(!defined($err), '... 4 wrong ones then: the right one still accepted') or diag($err);
    }
    reset_endpoints();

    $user = 'root@pam!automation';
    ($err) = update({ mgmt_ip => '10.0.0.9' });
    like($err, qr/^changing mgmt_ip sends the stored ONTAP password/, 'a token of root@pam: refused');

    $user = 'root@pam';
    ($err) = update({ mgmt_ip => '10.0.0.9' });
    ok(!defined($err), 'root@pam, new mgmt_ip: accepted') or diag($err);
    is($FakeUpdApi::built[0]{password}, 'oldpw', '... checked with the stored password');
    $ENDPOINT{'10.0.0.9'}{pw} = 'newpw';
    ($err) = update({ mgmt_ip => '10.0.0.9' }, undef, { password => 'newpw' });
    ok(!defined($err), '... with a new password at once: accepted') or diag($err);
    reset_endpoints();
    ($err) = update({ mgmt_ip => '10.0.0.7' });
    like($err, qr/^mgmt_ip 10\.0\.0\.7 reaches SVM 'svm1' with UUID uuid-B/,
        '... still only the same SVM');
    ($err) = update({ verify_ssl => 0 });
    ok(!defined($err), 'root@pam, verify_ssl off: accepted') or diag($err);
    delete $ENDPOINT{'10.0.0.1'};
    ($err, $warn) = update({}, undef, { password => 'newpw' });
    ok(!defined($err), 'root@pam, ONTAP unreachable: a new password alone is saved')
        or diag($err);
    like($warn, qr/^cannot check the new password on ONTAP, saving it anyway: cannot reach/,
        '... with a warning');
    reset_endpoints();
    $ENDPOINT{'10.0.0.1'}{pw} = 'changed-on-ontap';
    ($err) = update({ mgmt_ip => '10.0.0.9' });
    ok(!defined($err), 'root@pam, the old endpoint refuses the stored password: accepted')
        or diag($err);
    reset_endpoints();
}

# -- what is not checked --------------------------------------------------

unlink("$run/$storeid\@reconcile-pending");
($err) = update({ snapshot_policy => 'hourly' });
ok(!defined($err), 'other options: accepted');
is(scalar(@FakeUpdApi::built), 0, '... without asking ONTAP');
# the reconcile the hook did is left to pvestatd, which checks it once the
# update is saved
my $pending = PVE::Storage::Custom::OntapNvmeTcpPlugin::_pending_reconciles($storeid);
is_deeply([ @{ $pending->{snapshot_policy} // {} }{qw(value maybe)} ], ['hourly', 0],
    '... the snapshot_policy reconcile done left to pvestatd to check');

($err) = update({ mgmt_ip => '10.0.0.9', snapshot_policy => 'hourly' });
is($reconciled[0]{mgmt_ip}, '10.0.0.9', 'a reconcile in the same update uses the new mgmt_ip');

# -- svm_capacity, which on_add_hook requires of an svm_scoped storage -------

my $no_capacity = "svm_scoped mode requires svm_capacity (set a conservative logical capacity"
    . " in GiB - leave headroom for snapshots and other SVMs)\n";
reset_endpoints();
($err) = update({ svm_scoped => 1 });
is($err, $no_capacity, 'svm_scoped turned on without svm_capacity: refused');
is(scalar(@FakeUpdApi::built), 0, '... before ONTAP is asked');
($err) = update({ svm_scoped => 1, svm_capacity => 2048 });
ok(!defined($err), '... with svm_capacity in the same update: accepted') or diag($err);
($err) = update({ svm_scoped => 0 });
ok(!defined($err), 'svm_scoped 0 without svm_capacity: accepted') or diag($err);
{
    local $scfg->{svm_scoped} = 1;
    local $scfg->{svm_capacity} = 2048;
    ($err) = update({}, ['svm_capacity']);
    is($err, $no_capacity, 'svm_capacity deleted from an svm_scoped storage: refused');
    is(scalar(@FakeUpdApi::built), 0, '... before ONTAP is asked');
    ($err) = update({}, ['svm_capacity', 'svm_scoped']);
    ok(!defined($err), '... together with svm_scoped: accepted') or diag($err);
    ($err) = update({ svm_scoped => 0 }, ['svm_capacity']);
    ok(!defined($err), '... with svm_scoped turned off: accepted') or diag($err);
    ($err) = update({ svm_capacity => 4096 });
    ok(!defined($err), 'svm_capacity changed: accepted') or diag($err);
}
{
    # an svm_scoped storage added before on_add_hook required svm_capacity
    local $scfg->{svm_scoped} = 1;
    ($err) = update({ snapshot_policy => 'hourly' });
    ok(!defined($err), 'svm_scoped storage without svm_capacity: other changes accepted')
        or diag($err);
    ($err) = update({ svm_scoped => 1 });
    ok(!defined($err), '... svm_scoped set again: accepted') or diag($err);
    ($err) = update({}, ['svm_capacity']);
    ok(!defined($err), '... svm_capacity deleted while not set: accepted') or diag($err);
    ($err) = update({}, ['svm_scoped']);
    ok(!defined($err), '... svm_scoped deleted: accepted') or diag($err);
}

# -- storage API < 13: on_update_hook -------------------------------------

{
    no warnings 'redefine';
    local *PVE::Storage::config = sub { return { ids => { $storeid => $scfg } } };
    @FakeUpdApi::built = ();
    eval { $class->on_update_hook($storeid, { mgmt_ip => '10.0.0.7' }) };
    like($@, qr/^mgmt_ip 10\.0\.0\.7 reaches SVM 'svm1' with UUID uuid-B/,
        'legacy hook: checked against the current configuration');
    eval { $class->on_update_hook($storeid, {}, password => undef) };
    like($@, qr/^the ONTAP password of storage 'ontaptest' cannot be deleted/,
        'legacy hook: password deletion refused');
    @FakeUpdApi::built = ();
    eval { $class->on_update_hook($storeid, { svm_scoped => 1 }) };
    is($@, $no_capacity, 'legacy hook: svm_scoped turned on without svm_capacity refused');
    is(scalar(@FakeUpdApi::built), 0, '... before ONTAP is asked');
}

# -- schema ---------------------------------------------------------------

# PVE::Storage registers an installed plugin itself; one loaded from the
# sources is registered here
if (!eval { PVE::Storage::Plugin->lookup('ontapnvme') }) {
    $class->register();
    PVE::Storage::Plugin->init();
}
my $opts = $class->check_config($storeid, { mgmt_ip => '10.0.0.9', username => 'vsadmin' }, 0, 1);
is_deeply([@$opts{qw(mgmt_ip username)}], ['10.0.0.9', 'vsadmin'], 'mgmt_ip and username settable');
my $o = $class->private()->{options}{ontapnvme};
ok(!$o->{mgmt_ip}{optional} && !$o->{username}{optional}, '... and still required');
ok(type_props(PVE::Storage::Plugin->updateSchema(), 'ontapnvme')->{mgmt_ip},
    'mgmt_ip in the update schema');

done_testing();
