#!/usr/bin/perl

# get_subsystem_host asks for the host entry's auth fields only when the
# caller wants them (they do not exist on older ONTAP releases), and when
# ONTAP refuses the field list with HTTP 400 it reads the entry without them
# and says that its auth is unknown. list_subsystem_hosts lists the entries.
# LWP is replaced by canned responses, nothing goes on the network.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";

use HTTP::Response;
use JSON;
use Test::More;

use PVE::Storage::OntapNvmeTcp::Api;

my (@replies, @requests);
{
    no warnings 'redefine';
    *LWP::UserAgent::request = sub {
        my ($ua, $req) = @_;
        push @requests, $req;
        my $r = shift(@replies)
            // die "unexpected request " . $req->method . " " . $req->uri . "\n";
        $r->request($req);
        return $r;
    };
}

sub reply {
    my ($code, $body) = @_;

    return HTTP::Response->new(
        $code, undef, ['Content-Type' => 'application/json'], encode_json($body),
    );
}

sub fields_of {
    my ($req) = @_;

    return $req->uri =~ /[?&]fields=([^&]*)/ ? $1 : undef;
}

my $api = PVE::Storage::OntapNvmeTcp::Api->new(
    mgmt_ip => '10.0.0.2', username => 'pve', password => 'pw', vserver => 'svm1',
);
my $nqn = 'nqn.2014-08.org.nvmexpress:uuid:1234';
my $host = { nqn => $nqn };
my $refused = reply(400, {
    error => {
        message => 'The value "tls.key_type" is invalid for field "fields"',
        code => '262197', target => 'fields',
    },
});

@replies = (reply(200, { records => [$host] }));
is_deeply($api->get_subsystem_host('s-1', $nqn), $host, 'no auth wanted: entry');
is(fields_of($requests[-1]), 'nqn', '... only the NQN asked for');
like($requests[-1]->uri, qr{/api/protocols/nvme/subsystems/s-1/hosts\?nqn=nqn\.2014-08\.},
    '... filtered by NQN');

@requests = ();
@replies = (reply(200, { records => [{ %$host, dh_hmac_chap => { mode => 'none' } }] }));
my $got = $api->get_subsystem_host('s-1', $nqn, chap => 1, tls => 0);
is(fields_of($requests[-1]), 'nqn,dh_hmac_chap.mode', 'CHAP wanted: its mode asked for');
is($got->{dh_hmac_chap}{mode}, 'none', '... and returned');
ok(!$got->{auth_unknown}, '... auth known');

@replies = (reply(200, { records => [$host] }));
$api->get_subsystem_host('s-1', $nqn, tls => 1);
is(fields_of($requests[-1]), 'nqn,tls.key_type', 'TLS wanted: key type asked for');

@requests = ();
@replies = ($refused, reply(200, { records => [$host] }));
$got = $api->get_subsystem_host('s-1', $nqn, chap => 1, tls => 1);
is(scalar(@requests), 2, 'field list refused (400): asked again');
is(fields_of($requests[0]), 'nqn,dh_hmac_chap.mode,tls.key_type', '... first with the fields');
is(fields_of($requests[1]), 'nqn', '... then without');
is($got->{nqn}, $nqn, '... entry returned');
ok($got->{auth_unknown}, '... with its auth unknown');

@replies = ($refused, reply(200, { records => [] }));
is($api->get_subsystem_host('s-1', $nqn, chap => 1), undef, 'refused, then no entry: undef');

@requests = ();
@replies = (reply(403, { error => { message => 'not authorized', code => '6' } }));
my $err = eval { $api->get_subsystem_host('s-1', $nqn, chap => 1); 1 } ? undef : $@;
like($err, qr/^ONTAP API error \(403\) on GET \/api\/protocols\/nvme\/subsystems\/s-1\/hosts/,
    'other refusals are not retried');
is(scalar(@requests), 1, '... one request');

@replies = ($refused, $refused);
$err = eval { $api->get_subsystem_host('s-1', $nqn, tls => 1); 1 } ? undef : $@;
like($err, qr/^ONTAP API error \(400\)/, 'refused without the fields too: error kept');

@requests = ();
@replies = (reply(200, { records => [$host, { nqn => 'nqn.host2' }], num_records => 2 }));
is_deeply($api->list_subsystem_hosts('s-1'), [$host, { nqn => 'nqn.host2' }],
    'list_subsystem_hosts: the entries');
like($requests[-1]->uri, qr{/api/protocols/nvme/subsystems/s-1/hosts\?fields=nqn},
    '... of the subsystem, NQNs only');

is(scalar(@replies), 0, 'every canned reply used');

done_testing();
