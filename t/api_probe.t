#!/usr/bin/perl

# probe() tells an API that answers (any HTTP status) from one that does not,
# and keeps LWP's reason for the latter; is_budget_error recognizes a request
# a time budget kept from being sent. LWP is replaced by canned responses,
# nothing goes on the network.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";

use HTTP::Response;
use Test::More;

use PVE::Storage::OntapNvmeTcp::Api;

my @replies;
{
    no warnings 'redefine';
    *LWP::UserAgent::request = sub {
        my ($ua, $req) = @_;
        my $r = shift(@replies) // die "unexpected request\n";
        $r->request($req);
        return $r;
    };
}

sub internal {
    my ($msg) = @_;
    return HTTP::Response->new(500, $msg, ['Client-Warning' => 'Internal response'],
        "$msg at /usr/share/perl5/Net/HTTP/Methods.pm line 274.\n");
}

my $api = PVE::Storage::OntapNvmeTcp::Api->new(
    mgmt_ip => '10.0.0.2', username => 'pve', password => 'pw', vserver => 'svm1',
);

@replies = (HTTP::Response->new(401, 'Unauthorized', [], ''));
is($api->probe(), 1, 'HTTP 401: the API answers');
is($api->probe_error(), undef, '... no reason kept');

@replies = (internal("Can't connect to 10.0.0.2:443 (Connection refused)"));
is($api->probe(), 0, 'connection refused: no answer');
is($api->probe_error(), "Can't connect to 10.0.0.2:443 (Connection refused)",
    '... reason kept, on one line');

@replies = (HTTP::Response->new(200, 'OK', [], '{}'));
$api->probe();
is($api->probe_error(), undef, 'answering again: reason cleared');

my $budget = \&PVE::Storage::OntapNvmeTcp::Api::is_budget_error;
ok($budget->("ONTAP time budget exhausted, GET /api/svm/svms not sent\n"), 'client budget');
ok($budget->("ONTAP time budget exhausted: ONTAP took longer to answer than the 20s\n"),
    'activation budget');
ok(!$budget->("ONTAP API error (500) on GET /api/x at https://h: ONTAP time budget"
    . " exhausted\n"), 'an HTTP answer is not');
ok(!$budget->("cannot reach ONTAP API at https://h on GET /api/x: timeout\n"),
    'unreachable is not');
ok(!$budget->(undef), 'no error is not');

done_testing();
