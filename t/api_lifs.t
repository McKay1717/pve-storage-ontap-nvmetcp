#!/usr/bin/perl

# The client's NVMe/TCP LIF discovery: the SVM's enabled NVMe/TCP data
# LIFs with their operational state and home node (undef when ONTAP leaves
# them out), and their addresses alone. LWP is replaced by canned responses,
# nothing goes on the network.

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
    return HTTP::Response->new($code, undef, ['Content-Type' => 'application/json'],
        encode_json($body));
}

my $api = PVE::Storage::OntapNvmeTcp::Api->new(
    mgmt_ip => '10.0.0.2', username => 'pve', password => 'pw', vserver => 'svm 1',
);

my $records = [
    { name => 'lif1', ip => { address => '10.1.0.1' }, enabled => JSON::true, state => 'up',
        location => { home_node => { name => 'n1' } } },
    { name => 'lif2', ip => { address => 'fd00::2' }, enabled => JSON::true, state => 'down',
        location => { home_node => { name => 'n2' } } },
    { name => 'lif3', ip => { address => '10.1.0.3' }, enabled => JSON::false, state => 'down',
        location => { home_node => { name => 'n2' } } },
    { name => 'lif4', ip => { address => '10.1.0.4' } },
    { name => 'lif5' },
];

@replies = (reply(200, { records => $records, num_records => 5 }));
is_deeply($api->get_nvme_lifs(), [
    { ip => '10.1.0.1', name => 'lif1', state => 'up', home_node => 'n1' },
    { ip => 'fd00::2', name => 'lif2', state => 'down', home_node => 'n2' },
    { ip => '10.1.0.4', name => 'lif4', state => undef, home_node => undef },
], 'enabled LIFs with an address, state and home node');
is($requests[-1]->uri->path_query, '/api/network/ip/interfaces?svm.name=svm%201'
    . '&services=data_nvme_tcp&fields=ip,name,enabled,state,location.home_node.name',
    '... asked for those fields');

@replies = (reply(200, { records => $records, num_records => 5 }));
is_deeply($api->get_nvme_lif_addresses(), ['10.1.0.1', 'fd00::2', '10.1.0.4'],
    'their addresses');

@replies = (reply(200, { records => [], num_records => 0 }));
is_deeply($api->get_nvme_lifs(), [], 'none');

done_testing();
