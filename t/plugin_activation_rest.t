#!/usr/bin/perl

# Activation as ONTAP sees it, through the real REST client: whatever state
# the subsystem and this node's host entry are in, activation only reads and
# adds (GET, POST), never removes (no DELETE, no PATCH), and once a check
# found everything as configured the activations that follow send no request
# at all. LWP is replaced by a small router answering like ONTAP; nvme-cli,
# sysfs and the stamps are stand-ins or temporary directories; nothing goes
# on the network or touches /run or /etc/pve.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use File::Temp ();
use HTTP::Response;
use JSON;
use Test::More;
use URI;

BEGIN {
    eval {
        require PVE::Storage;
        require PVE::Storage::Custom::OntapNvmeTcpPlugin;
        1;
    } or plan skip_all => 'needs PVE::Storage and the PVE modules it loads (a PVE node)';
}

use NoPmxcfs;

my $P = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $HOSTNQN = 'nqn.2014-08.org.nvmexpress:uuid:00000000-0000-0000-0000-000000000001';
my $TARGET = 'nqn.1992-08.com.netapp:sn.0001:subsystem.pve';

my $tmp = File::Temp::tempdir(CLEANUP => 1);
$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR = "$tmp/run";
$PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = "$tmp/sys";

# -- ONTAP ----------------------------------------------------------------------

# the subsystem (undef: missing), this node's host entry (undef: missing),
# whether ONTAP knows the auth fields, what a host POST gets
our ($SUBSYS, $HOST, $OLD_ONTAP, $ADD_STATUS);
my @requests;

sub json_reply {
    my ($code, $body) = @_;

    return HTTP::Response->new($code, undef, ['Content-Type' => 'application/json'],
        encode_json($body));
}

sub records { return json_reply(200, { records => [@_], num_records => scalar(@_) }) }

sub route {
    my ($req) = @_;

    my $m = $req->method;
    my $uri = URI->new($req->uri);
    my $path = $uri->path;
    my %q = $uri->query_form;

    return records($SUBSYS ? ({ %$SUBSYS }) : ())
        if $m eq 'GET' && $path eq '/api/protocols/nvme/subsystems';
    if ($m eq 'POST' && $path eq '/api/protocols/nvme/subsystems') {
        $SUBSYS = { uuid => 's-1', name => 'pve', target_nqn => $TARGET };
        return json_reply(201, {});
    }
    if ($SUBSYS && $path eq "/api/protocols/nvme/subsystems/$SUBSYS->{uuid}/hosts") {
        if ($m eq 'GET') {
            return json_reply(400, { error => { message => 'Unexpected argument', code => '2' } })
                if $OLD_ONTAP && ($q{fields} // '') =~ /dh_hmac_chap|tls/;
            return records() if !$HOST || ($q{nqn} // '') ne $HOST->{nqn};
            my $h = { nqn => $HOST->{nqn} };
            for my $f (split(/,/, $q{fields} // '')) {
                my ($obj, $field) = split(/\./, $f);
                next if !$field || !defined($HOST->{$obj}{$field});
                $h->{$obj}{$field} = $HOST->{$obj}{$field};
            }
            return records($h);
        }
        if ($m eq 'POST') {
            return json_reply(409, { error => { message => 'duplicate entry', code => '1' } })
                if ($ADD_STATUS // 201) == 409;
            my $body = decode_json($req->content);
            $HOST = {
                nqn => $body->{nqn},
                dh_hmac_chap => { mode => $body->{dh_hmac_chap} ? 'unidirectional' : 'none' },
                tls => { key_type => $body->{tls} ? 'configured' : 'none' },
            };
            return json_reply(201, {});
        }
    }

    return json_reply(404, { error => { message => "no route for $m $path", code => '4' } });
}

{
    no warnings 'redefine';
    *LWP::UserAgent::request = sub {
        my ($ua, $req) = @_;
        my $uri = URI->new($req->uri);
        push @requests, $req->method . ' ' . $uri->path;
        my $res = route($req);
        $res->request($req);
        return $res;
    };
}

# -- the node -------------------------------------------------------------------

my (%AUTH, @connected);
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_cli_installed = sub { 1 };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_read_password = sub { 'pw' };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { $HOSTNQN };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_auth = sub { return {%AUTH} };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_current_secrets = sub { return {} };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_ensure_connected = sub {
    push @connected, $_[3];
    return ();
};
use warnings 'redefine';

my @warnings;
$SIG{__WARN__} = sub { push @warnings, $_[0] };

my $n = 0;

# a storage of its own per case: nothing cached from the one before
sub activate {
    my ($storeid, %opt) = @_;

    @requests = ();
    my $scfg = {
        type => 'ontapnvme', mgmt_ip => '10.0.0.2', username => 'pve', vserver => 'svm1',
        subsystem => 'pve', %opt,
    };
    my $ok = eval { $P->activate_storage($storeid, $scfg, {}) };

    return ($ok, $@);
}

sub setup {
    my (%o) = @_;

    $SUBSYS = exists($o{subsys}) ? $o{subsys}
        : { uuid => 's-1', name => 'pve', target_nqn => $TARGET };
    $HOST = $o{host};
    ($OLD_ONTAP, $ADD_STATUS) = ($o{old_ontap}, $o{add_status});
    %AUTH = %{ $o{auth} // {} };
    (@connected, @warnings) = ();

    return 'st' . ++$n;
}

my @all; # every request of every case

sub check {
    my ($what, $storeid, $want, %o) = @_;

    my ($ok, $err) = activate($storeid, %{ $o{scfg} // {} });
    ok($ok, "$what: activated") or diag($err);
    is_deeply([@requests], $want, "$what: requests") or diag(explain(\@requests));
    push @all, @requests;
    is_deeply(\@connected, [$storeid], "$what: connects");

    my ($again) = activate($storeid, %{ $o{scfg} // {} });
    push @all, @requests;
    ok($again, "$what: activated again");
    if ($o{cached} // 1) {
        is_deeply([@requests], [], "$what: verified, no request at all the next time");
    } else {
        ok(scalar(@requests), "$what: not verified, checked again the next time");
        ok(!grep({ /^(?:DELETE|PATCH) / } @requests), '... still adding nothing');
    }
}

my $subsys_get = 'GET /api/protocols/nvme/subsystems';
my $hosts = 'GET /api/protocols/nvme/subsystems/s-1/hosts';

# everything in place
my $id = setup(host => { nqn => $HOSTNQN });
check('subsystem and host entry in place', $id, [$subsys_get, $hosts]);
is_deeply(\@warnings, [], '... silently');

# the host entry is missing: added
$id = setup();
check('host entry missing', $id,
    [$subsys_get, $hosts, 'POST /api/protocols/nvme/subsystems/s-1/hosts']);
is($HOST->{nqn}, $HOSTNQN, '... added for this node');

# the subsystem is missing too: both created
$id = setup(subsys => undef);
check('subsystem missing', $id, [
    $subsys_get, 'POST /api/protocols/nvme/subsystems', $subsys_get, $hosts,
    'POST /api/protocols/nvme/subsystems/s-1/hosts',
]);

# another node added it meanwhile: ONTAP's 409 is no failure
$id = setup(add_status => 409);
check('host entry added by another node meanwhile', $id,
    [$subsys_get, $hosts, 'POST /api/protocols/nvme/subsystems/s-1/hosts']);

# a DH-HMAC-CHAP secret configured after the host entry was made: the entry
# lacks it, which is warned about, and the entry is left alone
my $secret = 'DHHC-1:00:' . ('A' x 43) . '=:';
$id = setup(host => { nqn => $HOSTNQN, dh_hmac_chap => { mode => 'none' } },
    auth => { dhchap_secret => $secret });
check('host entry without the configured secret', $id, [$subsys_get, $hosts], cached => 0);
is(scalar(grep { /lacks the DH-HMAC-CHAP secret the storage configures/ } @warnings), 1,
    '... warned about, with the remedy');
is($HOST->{dh_hmac_chap}{mode}, 'none', '... entry unchanged');

# an ONTAP that does not know the auth fields: asked again without them
$id = setup(host => { nqn => $HOSTNQN }, auth => { dhchap_secret => $secret },
    old_ontap => 1);
check('ONTAP without the auth fields', $id, [$subsys_get, $hosts, $hosts], cached => 0);
is(scalar(grep { /may lack the DH-HMAC-CHAP secret/ } @warnings), 1, '... warned about');

# the configured secret is on the entry: verified
$id = setup(host => { nqn => $HOSTNQN, dh_hmac_chap => { mode => 'unidirectional' } },
    auth => { dhchap_secret => $secret });
check('host entry with the configured secret', $id, [$subsys_get, $hosts]);

is_deeply([grep { /^(?:DELETE|PATCH) / } @all], [], 'no DELETE or PATCH, ever');
ok(scalar(@all) > 10, '... out of ' . scalar(@all) . ' requests');

done_testing();
