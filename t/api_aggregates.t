#!/usr/bin/perl

# The client's aggregate checks used when a storage is added: whether the
# cluster has an aggregate (cluster-scoped), and which aggregates the SVM
# has assigned, read from /svm/svms (undef when ONTAP does not report them).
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
    return HTTP::Response->new($code, undef, ['Content-Type' => 'application/json'],
        encode_json($body));
}

my $api = PVE::Storage::OntapNvmeTcp::Api->new(
    mgmt_ip => '10.0.0.2', username => 'pve', password => 'pw', vserver => 'svm 1',
);

sub last_query { return $requests[-1]->uri->path_query }

@replies = (reply(200, { records => [{ name => 'aggr1' }], num_records => 1 }));
is($api->aggregate_exists('aggr1'), 1, 'aggregate found');
is(last_query(), '/api/storage/aggregates?name=aggr1&fields=name', '... by name');

@replies = (reply(200, { records => [], num_records => 0 }));
is($api->aggregate_exists('aggr 2'), 0, 'aggregate missing');
is(last_query(), '/api/storage/aggregates?name=aggr%202&fields=name', '... name escaped');

@replies = (reply(403, { error => { message => 'not authorized', code => '6' } }));
eval { $api->aggregate_exists('aggr1') };
like($@, qr/^ONTAP API error \(403\) on GET \/api\/storage\/aggregates/, 'refusal dies');

@replies = (reply(200, {
    records => [{ name => 'svm 1', aggregates => [{ name => 'aggr1' }, { name => 'aggr2' }] }],
}));
is_deeply($api->svm_aggregate_names(), ['aggr1', 'aggr2'], 'SVM aggregates');
is(last_query(), '/api/svm/svms?name=svm%201&fields=aggregates', '... from /svm/svms');

@replies = (reply(200, { records => [{ name => 'svm 1' }] }));
is($api->svm_aggregate_names(), undef, 'list not reported: undef');

@replies = (reply(200, { records => [{ name => 'svm 1', aggregates => [] }] }));
is_deeply($api->svm_aggregate_names(), [], 'empty list');

@replies = (reply(200, { records => [] }));
eval { $api->svm_aggregate_names() };
is($@, "SVM 'svm 1' not found\n", 'SVM missing dies');

done_testing();
