#!/usr/bin/perl

# Transport behaviour of the ONTAP REST client: HTTP timeout vs return_timeout,
# following 202 jobs (cluster and svm_scoped), the single GET retry, the
# pagination guard, with_deadline, the debug trace and the per-process
# connection cache. LWP::UserAgent::request is replaced by canned responses
# and the clock by a fake one: nothing goes on the network, nothing sleeps.

use strict;
use warnings;

our $NOW;
our @SLEPT;
# a die of the next pause, as PVE's worker dies from its handler of SIGTERM
our $DIE_IN_SLEEP;

BEGIN {
    $NOW = 1_000_000;
    *CORE::GLOBAL::time = sub () { $main::NOW };
    *CORE::GLOBAL::sleep = sub (;$) {
        if (defined(my $die = $main::DIE_IN_SLEEP)) {
            $main::DIE_IN_SLEEP = undef;
            die $die;
        }
        push @main::SLEPT, $_[0];
        $main::NOW += $_[0];
        return $_[0];
    };
}

use FindBin;
use lib "$FindBin::Bin/..";

use HTTP::Response;
use JSON;
use Test::More;

use PVE::Storage::OntapNvmeTcp::Api;

my @replies;
my @requests; # [ method, uri, HTTP timeout in effect ]
{
    no warnings 'redefine';
    *LWP::UserAgent::request = sub {
        my ($ua, $req) = @_;
        push @requests, [$req->method, $req->uri->as_string, $ua->timeout];
        my $r = shift(@replies)
            // die "unexpected request " . $req->method . " " . $req->uri . "\n";
        $r = $r->($req) if ref($r) eq 'CODE';
        $r->request($req);
        return $r;
    };
}

sub reply {
    my ($code, $body, @headers) = @_;

    $body = encode_json($body) if ref($body);
    return HTTP::Response->new($code, undef, [@headers], $body // '');
}

# what LWP synthesizes for a transport failure: the die text as body, its
# first line without file and line as reason phrase
sub internal {
    my ($msg) = @_;
    return HTTP::Response->new(500, $msg, ['Client-Warning' => 'Internal response'],
        "$msg at /usr/share/perl5/Net/HTTP/Methods.pm line 274.\n");
}

my $refused = "Can't connect to 10.0.0.2:443 (Connection refused)";

sub api {
    my (%o) = @_;
    return PVE::Storage::OntapNvmeTcp::Api->new(
        mgmt_ip  => '10.0.0.2',
        username => 'pve',
        password => 's3cr3t-pw',
        vserver  => 'svm1',
        %o,
    );
}

sub fails {
    my ($code) = @_;
    my $res = eval { $code->(); 1 };
    return $res ? undef : $@;
}

sub reset_log { @requests = (); @SLEPT = (); }

my @warnings;
$SIG{__WARN__} = sub { push @warnings, $_[0] };

my $api = api();

# -- timeouts ----------------------------------------------------------

reset_log();
@replies = (reply(200, { records => [{ uuid => 'svm-u' }] }));
$api->get_svm_uuid();
is($requests[0][2], 30, 'GET: default HTTP timeout');
unlike($requests[0][1], qr/return_timeout/, 'GET: no return_timeout');

reset_log();
@replies = (reply(200, ''));
$api->resize_volume('v-1', 1024);
like($requests[0][1], qr{/storage/volumes/v-1\?return_timeout=30\z}, 'write: return_timeout=30');
is($requests[0][2], 45, 'write: HTTP timeout raised above return_timeout');
is($api->{ua}->timeout, 30, 'HTTP timeout restored after the write');

reset_log();
@replies = (reply(200, { records => [] }), reply(201, ''));
$api->with_timeout(10, sub {
    $api->list_namespaces();
    $api->create_subsystem('s1');
});
is($requests[0][2], 10, 'with_timeout: GET keeps the lowered timeout');
is($requests[1][2], 45, 'with_timeout: a write still outlives its return_timeout');
like($requests[1][1], qr/\?return_timeout=30\z/, 'with_timeout: write return_timeout');
is($api->{ua}->timeout, 30, 'with_timeout restores the timeout');
ok(!$api->{bounded}, 'with_timeout restores the bounded flag');

reset_log();
@replies = (reply(202, { job => { uuid => 'mv-1' } }));
is($api->move_volume_aggregate('v-1', 'aggr2'), 'mv-1', 'volume move returns its job');
like($requests[0][1], qr/\?return_timeout=0\z/, 'no_job_follow: return_timeout=0');
is(scalar(@requests), 1, 'no_job_follow: job not polled');

# -- with_deadline -------------------------------------------------------

reset_log();
@replies = (reply(200, { records => [] }), reply(200, ''));
$api->with_deadline(20, sub {
    $api->list_namespaces();
    $api->resize_volume('v-1', 1);
});
is($requests[0][2], 20, 'with_deadline: GET timeout cut to the budget');
is($requests[1][2], 20, 'with_deadline: write timeout cut to the budget');
like($requests[1][1], qr/\?return_timeout=5\z/, 'with_deadline: return_timeout keeps the margin');
ok(!defined($api->{deadline}), 'with_deadline: budget cleared afterwards');

reset_log();
my $err = fails(sub { $api->with_deadline(10, sub { $api->resize_volume('v-1', 1) }) });
is($err, "ONTAP time budget exhausted, PATCH /api/storage/volumes/v-1 not sent\n",
    'with_deadline: a write is not started without time to wait for it');
is(scalar(@requests), 0, 'nothing sent');

reset_log();
@replies = (sub { $NOW += 8; reply(200, { records => [] }) }, reply(200, { records => [] }));
$api->with_deadline(30, sub {
    $api->with_deadline(10, sub { $api->list_namespaces() });
    $api->list_namespaces();
});
is($requests[0][2], 10, 'nested budget: the earlier end wins');
is($requests[1][2], 22, 'outer budget restored after the inner one');

reset_log();
@replies = (sub { $NOW += 6; reply(200, { records => [] }) });
$err = fails(sub {
    $api->with_deadline(5, sub { $api->list_namespaces(); $api->list_namespaces() });
});
like($err, qr/^ONTAP time budget exhausted, GET \/api\/storage\/namespaces not sent/,
    'with_deadline: no request once the budget is spent');
ok(!defined($api->{deadline}), 'budget cleared after a die');

# -- lock_budget: the time a pmxcfs lock leaves, for every client -------------

my $api2 = api();
reset_log();
@replies = (sub { $NOW += 8; reply(200, { records => [] }) }, reply(200, { records => [] }));
PVE::Storage::OntapNvmeTcp::Api::lock_budget(30, sub {
    $api->list_namespaces();
    $api2->list_namespaces();
});
is($requests[0][2], 30, 'lock_budget: GET timeout cut to the budget');
is($requests[1][2], 22, '... for another client too, from the same end');
ok(!defined($PVE::Storage::OntapNvmeTcp::Api::LOCK_END), '... cleared afterwards');

reset_log();
@replies = (reply(200, { records => [] }), reply(200, { records => [] }));
$api->with_deadline(10, sub {
    PVE::Storage::OntapNvmeTcp::Api::lock_budget(30, sub { $api->list_namespaces() });
});
PVE::Storage::OntapNvmeTcp::Api::lock_budget(30, sub {
    $api->with_deadline(12, sub { $api->list_namespaces() });
});
is_deeply([map { $_->[2] } @requests], [10, 12], 'the earlier of both ends wins');

reset_log();
@replies = (sub { $NOW += 25; reply(200, { records => [] }) }, reply(200, ''));
$err = fails(sub {
    PVE::Storage::OntapNvmeTcp::Api::lock_budget(30, sub {
        $api->list_namespaces();
        $api->resize_volume('v-1', 1);
    });
});
is($err, "ONTAP time budget exhausted, PATCH /api/storage/volumes/v-1 not sent\n",
    'lock_budget: no write without time to wait for it');
is(scalar(@requests), 1, '... not sent');

reset_log();
@replies = (reply(200, ''));
PVE::Storage::OntapNvmeTcp::Api::lock_budget(5, sub {
    PVE::Storage::OntapNvmeTcp::Api::lock_budget(20, sub { $api->resize_volume('v-1', 1) }, 1);
});
is($requests[0][2], 20, 'a fresh budget (clean-up) ignores the spent one around it');

# a clean-up's smaller write margin: its writes go out until close to the end
reset_log();
@replies = (reply(200, ''));
PVE::Storage::OntapNvmeTcp::Api::lock_budget(6, sub {
    local $PVE::Storage::OntapNvmeTcp::Api::WRITE_MARGIN = 3;
    $api->resize_volume('v-1', 1);
});
is($requests[0][2], 6, 'clean-up margin: a write sent with 6 s left');
like($requests[0][1], qr/\?return_timeout=3\z/, '... ONTAP asked to answer within 3 s');
reset_log();
$err = fails(sub {
    PVE::Storage::OntapNvmeTcp::Api::lock_budget(3, sub {
        local $PVE::Storage::OntapNvmeTcp::Api::WRITE_MARGIN = 3;
        $api->resize_volume('v-1', 1);
    });
});
like($err, qr/^ONTAP time budget exhausted, PATCH /, '... not with less than 4 s');
is(PVE::Storage::OntapNvmeTcp::Api::write_floor(), 16, 'the operations\' margin otherwise');
is(scalar(PVE::Storage::OntapNvmeTcp::Api::lock_budget(30, sub { (7, 8) })), 8,
    'lock_budget: the caller\'s context');

# a volume delete takes the volume offline only with time left for the
# DELETE once that PATCH has answered; when the DELETE fails or is not sent,
# the PATCH bringing the volume back online goes out with what is left
reset_log();
$err = fails(sub {
    PVE::Storage::OntapNvmeTcp::Api::lock_budget(17, sub { $api->delete_volume('v-1', 1) });
});
is($err, "ONTAP time budget exhausted, DELETE /api/storage/volumes/v-1 not sent\n",
    'volume delete: refused before going offline without time for the DELETE');
is(scalar(@requests), 0, '... nothing sent');
ok(!defined($api->delete_left_state()), '... the volume as it was');

reset_log();
@replies = (reply(200, ''), reply(200, ''));
PVE::Storage::OntapNvmeTcp::Api::lock_budget(18, sub { $api->delete_volume('v-1', 1) });
is_deeply([map { $_->[0] } @requests], [qw(PATCH DELETE)], 'volume delete: offline, deleted');

# a write's usual margin keeps the DELETE its time: the offline PATCH gets
# ONTAP's usual return_timeout (38 s, less the margin of 15)
reset_log();
@replies = (reply(200, ''), reply(200, ''));
PVE::Storage::OntapNvmeTcp::Api::lock_budget(38, sub { $api->delete_volume('v-1', 1) });
like($requests[0][1], qr{/storage/volumes/v-1\?return_timeout=23\z},
    'volume delete: the offline PATCH given its usual return_timeout');

# the margin of 3 s of a clean-up's writes does not: the offline PATCH leaves
# the DELETE a write's minimum (18 s: 13 for the PATCH, 10 of them ONTAP's),
# which ONTAP holding the PATCH for all of its time does not take
reset_log();
@replies = (sub {
        my ($rt) = $_[0]->uri =~ /return_timeout=([0-9]+)/;
        $NOW += $rt;
        reply(200, '');
    }, reply(200, ''));
{
    local $PVE::Storage::OntapNvmeTcp::Api::WRITE_MARGIN = 3;
    $err = fails(sub {
        PVE::Storage::OntapNvmeTcp::Api::lock_budget(18, sub { $api->delete_volume('v-1', 1) });
    });
}
is($err, undef, 'volume delete, a clean-up\'s margin: an offline PATCH held for all of its time');
like($requests[0][1], qr{\?return_timeout=10\z}, '... the PATCH bounded');
is_deeply([map { $_->[0] } @requests], [qw(PATCH DELETE)], '... the volume deleted');

# once the volume is offline, a DELETE the operation's margin would not send
# goes out with what is left, as the PATCH bringing it back online would: on
# a lab's array under its nightly load the offline PATCH took the time kept
# for the DELETE, and undoing it cost the clean-up the rest
reset_log();
@replies = (sub { $NOW += 3; reply(200, '') }, reply(200, ''));
$err = fails(sub {
    PVE::Storage::OntapNvmeTcp::Api::lock_budget(18, sub { $api->delete_volume('v-1', 1) });
});
is($err, undef, 'volume delete: slow offline PATCH: deleted all the same');
is_deeply([map { $_->[0] } @requests], [qw(PATCH DELETE)],
    '... its DELETE sent with the time left, not the volume brought back online');
like($requests[1][1], qr/\?force=true&return_timeout=11\z/,
    '... ONTAP asked to answer within it, but the 3 s the online PATCH would need');

# such a DELETE refused by ONTAP: the volume is brought back online with what
# is left, as before
reset_log();
@replies = (sub { $NOW += 3; reply(200, '') },
    reply(409, { error => { message => 'busy', code => '13107' } }), reply(200, ''));
$err = fails(sub {
    PVE::Storage::OntapNvmeTcp::Api::lock_budget(18, sub { $api->delete_volume('v-1', 1) });
});
like($err, qr/^ONTAP API error \(409\) on DELETE \/api\/storage\/volumes\/v-1\b/,
    'volume delete: the late DELETE refused: ONTAP\'s refusal');
is_deeply([map { $_->[0] } @requests], [qw(PATCH DELETE PATCH)],
    '... the volume brought back online after it');
is($api->delete_left_state(), 'online',
    '... which the client tells apart from a delete refused before going offline');

reset_log();
@replies = (sub { $NOW += 17; reply(200, '') });
$err = fails(sub {
    PVE::Storage::OntapNvmeTcp::Api::lock_budget(18, sub { $api->delete_volume('v-1', 1) });
});
is($err, "ONTAP time budget exhausted, DELETE /api/storage/volumes/v-1 not sent (volume left"
    . " offline: bring it back online on ONTAP with 'volume online -vserver svm1 -volume"
    . " <name>', or retry the delete)\n", 'volume delete: no time left to bring it back: said');
is(scalar(@requests), 1, '... only the offline PATCH sent');
ok(PVE::Storage::OntapNvmeTcp::Api::is_left_offline_error($err), '... is_left_offline_error');
ok(PVE::Storage::OntapNvmeTcp::Api::is_budget_error($err), '... still a budget error');
is($api->delete_left_state(), 'offline', '... left offline');

# the offline PATCH accepted as a job still running when the budget ends: the
# volume may go offline, which the error says when it cannot be brought back
reset_log();
@warnings = ();
@replies = (sub { $NOW += 23; reply(202, { job => { uuid => 'j-1' } }) },
    map({ job('running') } 1 .. 5),
    sub { $NOW += 5; internal('read timeout') });
$err = fails(sub {
    PVE::Storage::OntapNvmeTcp::Api::lock_budget(38, sub { $api->delete_volume('v-1', 1) });
});
is($err, "ONTAP time budget exhausted, DELETE /api/storage/volumes/v-1 not sent (volume left"
    . " offline: bring it back online on ONTAP with 'volume online -vserver svm1 -volume"
    . " <name>', or retry the delete)\n", 'volume delete: offline job outlived the budget');
ok(PVE::Storage::OntapNvmeTcp::Api::is_left_offline_error($err), '... is_left_offline_error');
is_deeply([map { $_->[0] } @requests], [qw(PATCH GET GET GET GET GET PATCH)],
    '... no poll refused, the volume asked back online');
like($warnings[0] // '', qr/^\Qtaking volume v-1 offline before deleting it failed: ONTAP job\E
    \Q j-1 timed out: still 'running'\E/x, '... the offline job warned about');
@replies = ();

reset_log();
@replies = (internal($refused));
ok(defined(fails(sub {
    PVE::Storage::OntapNvmeTcp::Api::lock_budget(30, sub { $api->list_namespaces() })
})), 'lock_budget: refused GET fails');
is(scalar(@requests), 1, '... without the retry after a pause');
is_deeply(\@SLEPT, [], '... and without sleeping');

# -- jobs, cluster-scoped ----------------------------------------------

sub job { my ($state, %o) = @_; return reply(200, { uuid => 'j-1', state => $state, %o }); }

reset_log();
@replies = (reply(202, { job => { uuid => 'j-1' } }), job('running'), job('running'),
    job('success'));
is($api->_request('DELETE', '/storage/volumes/v-1')->{state}, 'success', 'job followed to success');
is_deeply([map { "$_->[0] $_->[1]" } @requests[1 .. 3]],
    [('GET https://10.0.0.2/api/cluster/jobs/j-1') x 3], 'job polled by uuid');
is_deeply(\@SLEPT, [1, 2], 'polls slow down');

reset_log();
@replies = (reply(202, { job => { uuid => 'j-1' } }),
    map { job('running', description => 'DELETE /api/storage/volumes/v-1') } 1 .. 40);
my $t0 = $NOW;
$err = fails(sub { $api->_request('DELETE', '/storage/volumes/v-1') });
like($err, qr/^ONTAP job j-1 \(DELETE \/api\/storage\/volumes\/v-1\) timed out: still 'running'/,
    'job still running at the deadline');
like($err, qr/ONTAP may still complete it\n\z/, 'timeout says the outcome is open');
ok($NOW - $t0 <= 120, 'job wait bounded by wall-clock time');
ok(@requests < 35, 'job polled ' . scalar(@requests) . ' times, not 120');
@replies = ();

# a poll that fails is never taken for ONTAP's answer to the write it
# accepted: no HTTP status, no budget refusal, no "failed: " in the error.
# ONTAP's refusal of the poll is told all the same, with what the role needs
# to follow a job when it is a 401 or 403
reset_log();
@replies = (reply(202, { job => { uuid => 'j-1' } }),
    reply(403, { error => { message => 'not authorized', code => '6' } }));
$err = fails(sub { $api->_request('POST', '/storage/volumes', { a => 1 }) });
is($err, "ONTAP job j-1 (POST /api/storage/volumes) could not be followed (its poll got HTTP"
    . " 403: not authorized (code 6); 'pve' was authenticated, but the account's role needs"
    . " /api/cluster/jobs (readonly) to follow a job, see 'security login rest-role show'): ONTAP"
    . " accepted the request and may still complete it; check whether it took effect before"
    . " retrying\n",
    'cluster mode: a refused job poll is an error, the role refusal (code 6) told as such');
ok(!defined(PVE::Storage::OntapNvmeTcp::Api::error_http_status($err)),
    '... not taken for a refusal of the write');
ok(!defined($api->{last_error}), '... nor left as the last error');

reset_log();
@replies = (reply(202, { job => { uuid => 'j-1' } }),
    reply(401, { error => { message => 'login failed: bad credentials', code => '6691623' } }));
$err = fails(sub { $api->_request('PATCH', '/storage/volumes/v-1', { a => 1 }) });
is($err, "ONTAP job j-1 (PATCH /api/storage/volumes/v-1) could not be followed (its poll got"
    . " HTTP 401: login failed, bad credentials (code 6691623); ONTAP authentication failed for"
    . " 'pve', or the account's role needs /api/cluster/jobs (readonly) to follow a job, see"
    . " 'security login rest-role show'): ONTAP accepted the request and may still complete it;"
    . " check whether it took effect before retrying\n",
    'cluster mode: a job poll refused with 401: ONTAP\'s words, both causes');
ok(!defined(PVE::Storage::OntapNvmeTcp::Api::error_http_status($err)), '... no HTTP status');
unlike($err, qr/\bfailed: /, '... and no "failed: "');
ok(!defined($api->{last_error}), '... nor left as the last error');

reset_log();
@replies = (reply(202, { job => { uuid => 'j-1' } }), reply(503, 'Service Unavailable'));
$err = fails(sub { $api->_request('DELETE', '/storage/volumes/v-1') });
is($err, "ONTAP job j-1 (DELETE /api/storage/volumes/v-1) could not be followed (its poll got"
    . " HTTP 503): ONTAP accepted the request and may still complete it; check whether it took"
    . " effect before retrying\n", 'job poll answered 503: the write may still complete');
ok(!defined(PVE::Storage::OntapNvmeTcp::Api::error_http_status($err)), '... no HTTP status');

reset_log();
@replies = (reply(202, { job => { uuid => 'j-1' } }),
    internal('Status read failed: Connection reset by peer'),
    internal('Status read failed: Connection reset by peer'));
$err = fails(sub { $api->_request('DELETE', '/storage/volumes/v-1') });
is($err, "ONTAP job j-1 (DELETE /api/storage/volumes/v-1) could not be followed (its poll got"
    . " no answer: Status read failed, Connection reset by peer): ONTAP accepted the request"
    . " and may still complete it; check whether it took effect before retrying\n",
    'job poll not answered: its reason, without "failed: "');
ok(!PVE::Storage::OntapNvmeTcp::Api::is_unreachable_error($err),
    '... not taken for the write not reaching ONTAP');

# pmxcfs's alarm cutting the poll short is still recognisable as such
reset_log();
@replies = (reply(202, { job => { uuid => 'j-1' } }),
    internal('locked command timed out - aborting'));
$err = fails(sub {
    PVE::Storage::OntapNvmeTcp::Api::lock_budget(20, sub {
        $api->_request('DELETE', '/storage/volumes/v-1');
    });
});
like($err, qr/could not be followed \(its poll got no answer: locked command timed out - abort/,
    'job poll cut by the lock\'s alarm: said');

# ... whole, however long the management host, the job's UUID and the lock's
# id, whether the alarm cut the request or the reading of its reply (LWP's
# X-Died); the plugin looks for /locked command timed out/
{
    my $uuid = '0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0';
    my $alarm = "'domain-ontapcg-svm_prod_nvme-1234'-locked command timed out - aborting";
    my $fqdn = api(mgmt_ip => 'ontap-cluster01-mgmt.datacenter-paris.example.com');
    for my $c (
        [$fqdn, HTTP::Response->new(500, $alarm, ['Client-Warning' => 'Internal response'],
            "$alarm\n"), $alarm, 'a long host name'],
        [$api, reply(200, '{"uuid": "', 'X-Died' => $alarm),
            "connection lost while reading the reply: $alarm", 'the reply cut off'],
    ) {
        my ($client, $poll, $why, $what) = @$c;
        reset_log();
        @replies = (reply(202, { job => { uuid => $uuid } }), $poll);
        $err = fails(sub { $client->_request('PATCH', '/storage/volumes/v-1', { a => 1 }) });
        like($err, qr/\Q could not be followed (its poll got no answer: $why): ONTAP accepted\E/,
            "lock's alarm in a job poll, $what: kept whole");
        like($err, qr/locked command timed out/, '... as the plugin looks for it');
        is(scalar(@requests), 2, '... the poll not retried');
    }

    # any other reason is capped, once the poll's request is cut from it
    reset_log();
    @replies = (reply(202, { job => { uuid => $uuid } }), internal('x' x 300));
    $err = fails(sub { $fqdn->_request('PATCH', '/storage/volumes/v-1', { a => 1 }) });
    like($err, qr/\(its poll got no answer: x{200}\.\.\.\): ONTAP accepted/,
        'a long reason of a job poll: capped');
}

# under a time budget: the polls stop a second before its end, where the
# client would refuse one; the write is reported as still running
reset_log();
@replies = (sub { $NOW += 23; reply(202, { job => { uuid => 'j-1' } }) },
    map { job('running', description => 'PATCH /api/storage/volumes/v-1') } 1 .. 10);
$t0 = $NOW;
$err = fails(sub {
    PVE::Storage::OntapNvmeTcp::Api::lock_budget(38, sub {
        $api->_request('PATCH', '/storage/volumes/v-1', { state => 'offline' });
    });
});
is($err, "ONTAP job j-1 (PATCH /api/storage/volumes/v-1) timed out: still 'running' after"
    . " waiting 10s; ONTAP may still complete it\n", 'job outliving the budget: timed out');
ok(!PVE::Storage::OntapNvmeTcp::Api::is_budget_error($err), '... not a budget refusal');
is(scalar(@requests), 6, '... after 5 polls, none refused');
ok($NOW - $t0 <= 37, '... within the budget (' . ($NOW - $t0) . ' s)');
@replies = ();

for my $secs (16, 20, 25, 30) {
    reset_log();
    @replies = (sub { $NOW += $secs - 15; reply(202, { job => { uuid => 'j-1' } }) },
        map { job('running') } 1 .. 10);
    my $start = $NOW;
    $err = fails(sub {
        PVE::Storage::OntapNvmeTcp::Api::lock_budget($secs, sub {
            $api->_request('PATCH', '/storage/volumes/v-1', { state => 'offline' });
        });
    });
    like($err, qr/^ONTAP job j-1 timed out: still 'running'/,
        "budget of $secs s: the job reported as still running");
    ok($NOW - $start < $secs, "... the last poll before the budget's end");
    @replies = ();
}

# with no time left for even one poll: not a budget refusal of the write
reset_log();
@replies = (sub { $NOW += 20; reply(202, { job => { uuid => 'j-1' } }) });
$err = fails(sub {
    PVE::Storage::OntapNvmeTcp::Api::lock_budget(20, sub {
        $api->_request('PATCH', '/storage/volumes/v-1', { state => 'offline' });
    });
});
is($err, "ONTAP job j-1 (PATCH /api/storage/volumes/v-1) could not be followed (no time was"
    . " left to poll it): ONTAP accepted the request and may still complete it; check whether"
    . " it took effect before retrying\n", 'no time left to poll: said');
ok(!PVE::Storage::OntapNvmeTcp::Api::is_budget_error($err), '... not a budget refusal');
is(scalar(@requests), 1, '... no poll sent');

reset_log();
@replies = (reply(202, { job => {} }));
$err = fails(sub { $api->_request('POST', '/storage/volumes', { a => 1 }) });
is($err, "ONTAP accepted POST /api/storage/volumes as a job but gave no job uuid\n",
    'job without uuid');

# -- a job followed further by the caller ------------------------------

# A restore still running when the wait for it ends leaves its job to the
# caller, which follows it once it has the time (see follow_job)
{
    my $jr = sub {
        my ($state, %o) = @_;
        return reply(200, { uuid => 'j-9', state => $state,
            description => 'PATCH /api/application/consistency-groups/cg-1', %o });
    };

    reset_log();
    my $job = 'unset';
    @replies = (reply(200, {}));
    $api->restore_cg_snapshot('cg-1', 's-1', \$job);
    is($job, 'unset', 'a restore answered inline: no job left to follow');

    reset_log();
    @replies = (reply(202, { job => { uuid => 'j-9' } }), $jr->('running'), $jr->('success'));
    $api->restore_snapshot('v-1', 's-1', \$job);
    is($job, undef, 'a restore whose job ended within the wait: none left either');

    # under a lock's budget of 40 s: the PATCH takes 25 of them, the job is
    # still running at the end
    reset_log();
    @replies = (sub { $NOW += 25; reply(202, { job => { uuid => 'j-9' } }) },
        map { $jr->('running') } 1 .. 10);
    $err = fails(sub {
        PVE::Storage::OntapNvmeTcp::Api::lock_budget(40, sub {
            $api->restore_cg_snapshot('cg-1', 's-1', \$job);
        });
    });
    like($err, qr/^ONTAP job j-9 \(PATCH \/api\/application\/consistency-groups\/cg-1\) timed out:/,
        'a restore still running when the budget ends: timed out');
    is_deeply($job, { uuid => 'j-9', method => 'PATCH',
        path => '/application/consistency-groups/cg-1' }, '... its job left to the caller');
    @replies = ();

    # followed outside the budget, for as long as the caller says
    reset_log();
    @replies = (map({ $jr->('running') } 1 .. 30), $jr->('success'));
    my $t1 = $NOW;
    is($api->follow_job($job, 600)->{state}, 'success', 'follow_job: followed to its end');
    ok($NOW - $t1 > 120, '... past the two minutes a write waits for its job ('
        . ($NOW - $t1) . ' s)');
    is_deeply([map { "$_->[0] $_->[1]" } @requests[0, -1]],
        [('GET https://10.0.0.2/api/cluster/jobs/j-9') x 2], '... by polls only');

    reset_log();
    @replies = (map { $jr->('running') } 1 .. 200);
    $t1 = $NOW;
    $err = fails(sub { $api->follow_job($job, 300) });
    like($err, qr/^\QONTAP job j-9 (PATCH \/api\/application\/consistency-groups\/cg-1) timed\E
        \Q out: still 'running' after waiting \E[0-9]+\Qs; ONTAP may still complete it\E\n\z/x,
        'follow_job: a job not over when its time is: timed out');
    ok($NOW - $t1 <= 300 && $NOW - $t1 > 290, '... after the time given (' . ($NOW - $t1) . ' s)');
    @replies = ();

    # for a caller whose time is short (the rollback of a create): polls 2 s
    # apart at most, and a last one at the end of the time given
    reset_log();
    my @at;
    @replies = (map { sub { push @at, $NOW; $jr->('running') } } 1 .. 20);
    $t1 = $NOW;
    $err = fails(sub { $api->follow_job($job, 12, max_delay => 2, to_the_end => 1) });
    like($err, qr/timed out: still 'running' after waiting 12s/,
        'follow_job, max_delay and to_the_end: a job not over: timed out at the end');
    my @gaps = map { $at[$_] - $at[$_ - 1] } 1 .. $#at;
    ok(@at > 1 && !grep({ $_ > 2 } @gaps), '... polls 2 s apart at most') or diag("@gaps");
    is($at[-1] - $t1, 12, '... the last at the end of the time given') or diag("@at");
    @replies = ();

    reset_log();
    @replies = ($jr->('running'), $jr->('failure', message => 'snapshot is busy', code => 917));
    $err = fails(sub { $api->follow_job($job, 600) });
    like($err, qr/^ONTAP job j-9 \(PATCH [^)]+\) failed: .*snapshot is busy/,
        'follow_job: a job that fails: its failure');

    # a poll that gets no answer, or a 5xx, says nothing of the job: made again
    reset_log();
    @replies = (internal('read timeout'), reply(503, 'Service Unavailable'),
        internal('read timeout'), $jr->('running'), $jr->('success'));
    is($api->follow_job($job, 600)->{state}, 'success',
        'follow_job: polls without an answer or with a 503 are made again');
    is(scalar(@requests), 5, '... each once');

    # ... while there is time
    reset_log();
    @replies = (map { internal('read timeout') } 1 .. 100);
    $err = fails(sub { $api->follow_job($job, 60) });
    like($err, qr/^\QONTAP job j-9 (PATCH \/api\/application\/consistency-groups\/cg-1) could\E
        \Q not be followed (its poll got no answer: read timeout)\E/x,
        'follow_job: polls unanswered to the end: could not be followed');
    @replies = ();

    # a refusal of the poll is no reason to make it again
    reset_log();
    @replies = (reply(403, { error => { message => 'not authorized', code => '6' } }));
    $err = fails(sub { $api->follow_job($job, 600) });
    like($err, qr/could not be followed \(its poll got HTTP 403/,
        'follow_job: a refused poll ends it');
    is(scalar(@requests), 1, '... at once');

    $err = fails(sub { $api->follow_job(undef, 600) });
    is($err, "no ONTAP job to follow\n", 'follow_job: nothing to follow');

    # a restore whose job fails within the wait leaves nothing to follow
    reset_log();
    $job = 'unset';
    @replies = (reply(202, { job => { uuid => 'j-9' } }),
        $jr->('failure', message => 'snapshot is busy', code => 917));
    $err = fails(sub { $api->restore_cg_snapshot('cg-1', 's-1', \$job) });
    like($err, qr/^ONTAP job j-9 \(PATCH [^)]+\) failed: /,
        'a restore whose job fails: its failure');
    is($job, undef, '... no job left to follow');

    # an account that may not read the job is not taken to have seen it end
    reset_log();
    @warnings = ();
    @replies = (reply(403, { error => { message => 'not authorized', code => '6' } }));
    $err = fails(sub {
        api(svm_scoped => 1)->follow_job({ uuid => 'j-9', method => 'PATCH',
            path => '/storage/volumes/v-1' }, 600);
    });
    like($err, qr/^\QONTAP job j-9 (PATCH \/api\/storage\/volumes\/v-1) outlived return_timeout\E
        \Q and this SVM-scoped account may not read it (HTTP 403): ONTAP may still be\E/x,
        'follow_job, svm_scoped: a job the account may not read fails it');
    is_deeply(\@warnings, [], '... not assumed to be in progress');
}

# the wait under the lock is as before: a poll without an answer ends it,
# and leaves the job to a caller that asked for it
{
    reset_log();
    my $job;
    @replies = (reply(202, { job => { uuid => 'j-9' } }), internal('read timeout'));
    $err = fails(sub { $api->restore_snapshot('v-1', 's-1', \$job) });
    like($err, qr/^ONTAP job j-9 \(PATCH \/api\/storage\/volumes\/v-1\) could not be followed/,
        'a restore whose poll gets no answer: could not be followed');
    is($job->{uuid}, 'j-9', '... its job left to the caller');
    is($job->{path}, '/storage/volumes/v-1', '... with the request it is the job of');
    @replies = ();
}

# ONTAP too busy to take a poll (429) for longer than the client's own two
# retries of it: a followed job is polled again
{
    my $busy = reply(429, { error => { message => 'too many requests', code => '262160' } });
    my $jr = sub {
        reply(200, { uuid => 'j-9', state => $_[0],
            description => 'PATCH /api/application/consistency-groups/cg-1' });
    };
    reset_log();
    @replies = ($jr->('running'), ($busy) x 6, $jr->('running'), $jr->('success'));
    my $res = eval {
        $api->follow_job({ uuid => 'j-9', method => 'PATCH',
            path => '/application/consistency-groups/cg-1' }, 600);
    };
    is(($res // {})->{state}, 'success', 'follow_job: ONTAP too busy for a while (429): polled'
        . ' again until the job ends') or diag($@);
    @replies = ();
}

# An abort of the task (PVE's worker dies with "received interrupt" on
# SIGTERM) ends the wait for a job at once, and leaves nothing to follow:
# during a pause between polls...
{
    my $jr = sub {
        reply(200, { uuid => 'j-9', state => $_[0],
            description => 'PATCH /api/application/consistency-groups/cg-1' });
    };
    reset_log();
    my $job;
    @replies = (reply(202, { job => { uuid => 'j-9' } }), $jr->('running'));
    local $DIE_IN_SLEEP = "received interrupt\n";
    $err = fails(sub { $api->restore_cg_snapshot('cg-1', 's-1', \$job) });
    is($err, "received interrupt\n", 'aborted in a pause of the wait for a job: the abort dies');
    is($job, undef, '... no job left to follow');

    # ... during a poll, which LWP turns into a reply of its own
    reset_log();
    @replies = (reply(202, { job => { uuid => 'j-9' } }), internal('received interrupt'));
    $err = fails(sub { $api->restore_cg_snapshot('cg-1', 's-1', \$job) });
    is($err, "received interrupt\n", 'aborted during a poll: the abort dies');
    is($job, undef, '... no job left to follow');
    is(scalar(@requests), 2, '... the poll not sent again');

    # ... and while the job is followed, with patience for polls that fail
    reset_log();
    @replies = ($jr->('running'), internal('received interrupt'), map { $jr->('running') } 1 .. 5);
    $err = fails(sub {
        $api->follow_job({ uuid => 'j-9', method => 'PATCH',
            path => '/application/consistency-groups/cg-1' }, 600);
    });
    is($err, "received interrupt\n", 'aborted while a job is followed: the abort dies');
    is(scalar(@requests), 2, '... at once');
    @replies = ();

    # a GET cut short so is not sent again after a pause either
    reset_log();
    @replies = (internal('received interrupt'), reply(200, { records => [] }));
    $err = fails(sub { $api->list_namespaces() });
    is($err, "received interrupt\n", 'a read aborted: the abort dies');
    is_deeply([scalar(@requests), \@SLEPT], [1, []], '... without the retry after a pause');
    @replies = ();

    # ... nor while the body of a reply is read (LWP says so in X-Died)
    reset_log();
    @replies = (reply(200, '{"records": [', 'X-Died' => 'received interrupt'));
    $err = fails(sub { $api->list_namespaces() });
    is($err, "received interrupt\n", 'aborted while a reply is read: the abort dies');
    @replies = ();

    # ONTAP's own words are never taken for one: a body cut short that holds
    # them, a 500 that says them
    reset_log();
    @replies = (reply(200, '{"message": "received interrupt", "records": [',
        'X-Died' => 'read timeout'), reply(200, { records => [] }));
    $err = fails(sub { $api->list_namespaces() });
    unlike($err // '', qr/^received interrupt$/, 'a body cut short holding those words: no abort')
        or diag($err);
    @replies = ();

    reset_log();
    @warnings = ();
    my $said = reply(500, { error => { message => 'received interrupt', code => '1' } });
    @replies = ($jr->('running'), ($said) x 3, $jr->('success'));
    my $res = eval {
        $api->follow_job({ uuid => 'j-9', method => 'PATCH',
            path => '/application/consistency-groups/cg-1' }, 600);
    };
    is(($res // {})->{state}, 'success', 'a 500 whose message holds those words: a 5xx, polled'
        . ' again') or diag($@);
    @replies = ();

    # ... nor under the lock, where a 500 ends the wait: the job is left to
    # follow, as for any poll that failed
    reset_log();
    @warnings = ();
    $job = undef;
    @replies = (reply(202, { job => { uuid => 'j-9' } }),
        reply(500, { error => { message => 'job manager received interrupt request',
            code => '1' } }));
    $err = fails(sub { $api->restore_cg_snapshot('cg-1', 's-1', \$job) });
    like($err, qr/could not be followed \(its poll got HTTP 500: job manager received/,
        'a 500 whose message holds those words, under the lock: the poll failed');
    is(($job // {})->{uuid}, 'j-9', '... the job left to follow');
    is_deeply(\@warnings, [], '... and not said to be stopped');
    @replies = ();

    # the probe of the API: an abort says nothing of it
    reset_log();
    @replies = (internal('received interrupt'));
    $err = fails(sub { $api->probe() });
    is($err, "received interrupt\n", 'the probe aborted: the abort dies, the API not judged');
    @replies = ();

    # the tasks that install handlers of their own die in other words (clone,
    # disk move, backup, restore, migration; a live restore): the abort ends
    # in those words, as they came, which PVE's code may match (a
    # migration's cleanup stops at /^interrupted by signal$/)
    for my $words ('interrupted by signal', 'got signal (Interrupted system call) - abort') {
        reset_log();
        @replies = (internal($words), reply(200, { records => [] }));
        $err = fails(sub { $api->list_namespaces() });
        is($err, "$words\n", "a read aborted with '$words': the abort dies in those words");
        is(scalar(@requests), 1, '... the read not sent again');
        reset_log();
        @replies = (reply(200, '{"records": [', 'X-Died' => $words));
        $err = fails(sub { $api->list_namespaces() });
        is($err, "$words\n", '... nor when it comes while the reply is read');
    }
    @replies = ();

    # a write keeps the client's words, which say it may have reached ONTAP;
    # an abort all the same
    reset_log();
    $job = undef;
    @replies = (internal('interrupted by signal'));
    $err = fails(sub { $api->restore_snapshot('v-1', 's-1', \$job) });
    like($err, qr{\A\Qcannot reach ONTAP API at https://10.0.0.2 on PATCH\E
        \Q /api/storage/volumes/v-1: interrupted by signal (the request may still\E}x,
        'a write aborted: the client\'s words, which say so');
    ok(PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err), '... and an abort');
    is(scalar(@requests), 1, '... not sent again');
    @replies = ();

    # the creation of an encrypted volume looks at its aggregate first: an
    # abort there ends it before its POST, which a failed lookup does not
    reset_log();
    @replies = (internal('interrupted by signal'));
    $err = fails(sub {
        $api->create_volume('vm_100_disk_0', 1 << 30, aggregate => 'aggr1', encryption => 1);
    });
    is($err, "interrupted by signal\n", 'the aggregate looked at for encryption, aborted: the'
        . ' abort dies');
    is_deeply([map { $_->[0] } @requests], ['GET'], '... the volume not asked for');
    @replies = ();

    # what ONTAP goes on with is said
    reset_log();
    @warnings = ();
    @replies = (reply(202, { job => { uuid => 'j-9' } }), $jr->('running'));
    local $DIE_IN_SLEEP = "received interrupt\n";
    fails(sub { $api->restore_snapshot('v-1', 's-1', \$job) });
    is_deeply(\@warnings, ["stopped while ONTAP job j-9 (PATCH /api/storage/volumes/v-1) was not"
        . " over: ONTAP goes on with it\n"], 'aborted during the wait: the job ONTAP goes on with'
        . ' is said');
    @replies = ();
}

# What PVE's tasks die with when they are stopped, and what holds those words
# without being one.
{
    my $words = \&PVE::Storage::OntapNvmeTcp::Api::interrupt_words;
    my $host = 'cannot reach ONTAP API at https://10.0.0.2';
    for my $w ('received interrupt', 'interrupted by signal', 'got interrupted by signal',
        'got signal (Interrupted system call) - abort')
    {
        is($words->("$w\n"), $w, "'$w': an abort, in those words");
        is($words->("command 'nvme list-subsys -o json' failed: $w\n"), $w,
            '... also from a command PVE ran');
        is($words->("cfs-lock 'domain-ontapcg-svm1-100' error: $w\n"), $w,
            '... or from a cluster lock PVE waited for');
        is($words->("error with cfs lock 'domain-ontapcg-svm1-100': $w\n"), $w,
            '... in the words of PVE 8 too');
        is($words->("$host on GET /api/storage/namespaces: $w\n"), $w,
            '... from a read this client could not make');
        is($words->("$host on POST /api/storage/volumes: connection lost while reading the"
            . " reply: $w (the request may still have reached ONTAP)\n"), $w,
            '... or finish');
    }
    is($words->("interrupted by signal Broken pipe\n"), 'interrupted by signal',
        'a SIGPIPE handler\'s words (an import): an abort');
    is($words->("command 'qemu-img convert' failed: got signal 15\n"), undef,
        'a command killed by a signal: none');
    is($words->("got timeout\n"), undef, 'a timeout: none');
    is($words->("cfs-lock 'domain-ontapcg-svm1-100' error: got lock request timeout\n"), undef,
        '... nor a cluster lock not had in time');
    is($words->("ONTAP API error (500) on GET /api/cluster/jobs/j-1 at https://10.0.0.2:"
        . " interrupted by signal (code 1)\n"), undef, 'ONTAP\'s answer holding the words: none');
    is($words->("$host on GET /api/storage/namespaces: read timeout {\"m\": \"interrupted by"
        . " signal\"}\n"), undef, '... nor a reply cut short that holds them');
    is($words->(undef), undef, 'no error: none');
}

# -- jobs, svm_scoped ----------------------------------------------------

my $svm = api(svm_scoped => 1);

reset_log();
@warnings = ();
@replies = (reply(202, { job => { uuid => 'j-2' } }), job('running'), job('success'));
is($svm->_request('POST', '/storage/volumes', { a => 1 })->{state}, 'success',
    'svm_scoped: own job followed');
is(scalar(@warnings), 0, 'svm_scoped: no warning when the job can be read');

for my $status (401, 403, 404) {
    reset_log();
    @warnings = ();
    @replies = (reply(202, { job => { uuid => 'j-2' } }),
        reply($status, { error => { message => 'denied', code => '6' } }));
    my $res = $svm->_request('POST', '/storage/volumes', { a => 1 });
    is($res->{job}{uuid}, 'j-2', "svm_scoped: job poll $status falls back to the 202 body");
    is($warnings[0] // '', "ONTAP job j-2 (POST /api/storage/volumes) outlived return_timeout"
        . " and this SVM-scoped account may not read it (HTTP $status); assuming it is"
        . " still in progress\n", "svm_scoped: job poll $status warns");
    ok(!defined($svm->{last_error}), "svm_scoped: poll refusal $status not left as last error");
}

# a restore is confirmed, never assumed done: the VM may be started on it
for my $status (403, 404) {
    reset_log();
    @warnings = ();
    @replies = (reply(202, { job => { uuid => 'j-3' } }),
        reply($status, { error => { message => 'denied', code => '6' } }));
    my $job = 'unset';
    $err = fails(sub { $svm->restore_cg_snapshot('cg-1', 's-1', \$job) });
    is($job, undef, "svm_scoped: job poll $status of a restore: no job left to follow");
    is($err, "ONTAP job j-3 (PATCH /api/application/consistency-groups/cg-1) outlived"
        . " return_timeout and this SVM-scoped account may not read it (HTTP $status): ONTAP"
        . " may still be running it, and whether it succeeds is unknown. Check on ONTAP that"
        . " it finished before relying on its result; with /api/cluster/jobs (readonly) in"
        . " its role the account can follow it\n", "svm_scoped restore: job poll $status fails it");
    is_deeply(\@warnings, [], '... instead of the best-effort warning');
    ok(!defined(PVE::Storage::OntapNvmeTcp::Api::error_http_status($err)),
        '... not taken for a refusal of the restore');
    ok(!defined($svm->{last_error}), '... nor left as the last error');
}

reset_log();
@replies = (reply(202, { job => { uuid => 'j-3' } }), job('running'), job('success'));
is($svm->restore_snapshot('v-1', 's-1')->{state}, 'success',
    'svm_scoped restore: a job it may read is followed');

# under a time budget, an SVM-scoped account does not start a restore it may
# not be able to follow with little time left for ONTAP to finish it
reset_log();
$err = fails(sub {
    PVE::Storage::OntapNvmeTcp::Api::lock_budget(29, sub { $svm->restore_snapshot('v-1', 's-1') });
});
is($err, "ONTAP time budget exhausted, PATCH /api/storage/volumes/v-1 not sent: ONTAP would"
    . " have 14s to finish it, and this SVM-scoped account may not be able to follow its job"
    . " after that\n", 'svm_scoped restore: refused with less than 15 s for ONTAP');
is(scalar(@requests), 0, '... nothing sent');
ok(PVE::Storage::OntapNvmeTcp::Api::is_budget_error($err), '... a budget error');

reset_log();
@replies = (reply(200, ''));
PVE::Storage::OntapNvmeTcp::Api::lock_budget(30, sub { $svm->restore_cg_snapshot('cg-1', 's-1') });
like($requests[0][1], qr/\?return_timeout=15\z/, 'svm_scoped restore: sent with 15 s');

reset_log();
@replies = (reply(200, ''));
PVE::Storage::OntapNvmeTcp::Api::lock_budget(17, sub { $svm->resize_volume('v-1', 1) });
like($requests[0][1], qr/\?return_timeout=2\z/, 'svm_scoped: other writes keep no minimum');

reset_log();
@replies = (reply(200, ''));
PVE::Storage::OntapNvmeTcp::Api::lock_budget(17, sub { $api->restore_snapshot('v-1', 's-1') });
like($requests[0][1], qr/\?return_timeout=2\z/,
    'cluster account: a restore it can follow by its job keeps no minimum');

reset_log();
@replies = (reply(202, { job => { uuid => 'j-2' } }), reply(500, { error => { message => 'x' } }));
$err = fails(sub { $svm->_request('POST', '/storage/volumes', { a => 1 }) });
like($err, qr/^\QONTAP job j-2 (POST \/api\/storage\/volumes) could not be followed (its poll\E
    \Q got HTTP 500: x)\E/x, 'svm_scoped: other poll errors are errors');
ok(!defined(PVE::Storage::OntapNvmeTcp::Api::error_http_status($err)),
    '... not taken for a refusal of the write');

reset_log();
@replies = (reply(202, { job => { uuid => 'j-2' } }),
    job('failure', message => 'no space', code => 917927));
$err = fails(sub { $svm->_request('POST', '/storage/volumes', { a => 1 }) });
is($err, "ONTAP job j-2 failed: no space (code 917927)\n", 'svm_scoped: job failure reported');

# -- retry ----------------------------------------------------------------

reset_log();
@replies = (internal($refused), reply(200, { records => [{ uuid => 'u', name => 'v' }] }));
is($api->get_volume_uuid('v'), 'u', 'GET retried after a refused connection');
is(scalar(@requests), 2, 'two attempts');
is_deeply(\@SLEPT, [1], 'one pause before the retry');

for my $msg (
    "Can't connect to 10.0.0.2:443 (Connection timed out)",
    "Can't connect to 10.0.0.2:443 (No route to host)",
    "Can't connect to [fd00::2]:443 (Network is unreachable)",
    'Server closed connection without sending any data back',
    'Status read failed: Connection reset by peer',
) {
    reset_log();
    @replies = (internal($msg), reply(200, { records => [] }));
    ok(!defined(fails(sub { $api->list_namespaces() })), "GET retried: $msg");
}

reset_log();
@replies = (internal($refused), internal($refused));
$err = fails(sub { $api->get_volume_uuid('v') });
like($err, qr/^cannot reach ONTAP API at https:\/\/10\.0\.0\.2 on GET \/api\/storage\/volumes:/,
    'GET fails after one retry');
is(scalar(@requests), 2, 'only one retry');

for my $c (
    ['read timeout', 'read timeout'],
    ["Can't connect to 10.0.0.2:443 (certificate verify failed)", 'certificate failure'],
    ["Can't connect to ontap.invalid:443 (Name or service not known)", 'name resolution'],
    ["'storage-x'-locked command timed out - aborting", 'lock alarm'],
) {
    reset_log();
    @replies = (internal($c->[0]));
    ok(defined(fails(sub { $api->list_namespaces() })), "GET not retried: $c->[1]");
    is(scalar(@requests), 1, "one attempt: $c->[1]");
}

reset_log();
@replies = (reply(503, '<h1>Service Unavailable</h1>'));
ok(defined(fails(sub { $api->list_namespaces() })), 'HTTP 503 is an answer, not retried');
is(scalar(@requests), 1, 'one attempt on 503');

# ONTAP too busy to take a request: 429 (any method) or a JSON 503 with
# code 7 (GET only), sent again after 1 s then 2 s, at most twice
sub busy {
    my ($status, $code, @headers) = @_;
    return reply($status, { error => { message => 'busy', code => $code } },
        'Content-Type' => 'application/json', @headers);
}

reset_log();
@replies = (busy(429, '262160'), busy(429, '262160'), reply(200, { records => [] }));
ok(!defined(fails(sub { $api->list_namespaces() })), '429 twice: GET sent again');
is(scalar(@requests), 3, '... three attempts');
is_deeply(\@SLEPT, [1, 2], '... after 1 s, then 2 s');

reset_log();
@replies = (busy(429, '7'), reply(201, { records => [{ uuid => 's-1' }] }));
ok(!defined(fails(sub { $api->_request('POST', '/protocols/nvme/subsystems', { a => 1 }) })),
    '429: a write is sent again too (ONTAP did not take it)');
is_deeply([map { $_->[0] } @requests], [qw(POST POST)], '... the same POST twice');

reset_log();
@replies = (busy(429, '262160'), busy(429, '262160'), busy(429, '262160'));
$err = fails(sub { $api->list_namespaces() });
is(scalar(@requests), 3, '429 three times: two retries, no more');
is($err, "ONTAP API error (429) on GET /api/storage/namespaces at https://10.0.0.2: busy (code"
    . " 262160); ONTAP takes no more requests for now: retry later, run fewer operations against"
    . " it at once, or check its limits ('system services web show': per-address limit, wait"
    . " queue)\n", '... then the error says ONTAP is busy');
unlike($err, qr/role|authentication/, '... no account hint');

reset_log();
@replies = (busy(429, '262160', 'Retry-After' => '4'), reply(200, { records => [] }));
$api->list_namespaces();
is_deeply(\@SLEPT, [4], '429 with Retry-After: 4 s waited');

reset_log();
@replies = (busy(429, '262160', 'Retry-After' => '120'), reply(200, { records => [] }));
$api->list_namespaces();
is_deeply(\@SLEPT, [5], '... capped at 5 s');

reset_log();
@replies = (busy(503, '7'), reply(200, { records => [] }));
ok(!defined(fails(sub { $api->list_namespaces() })), 'JSON 503 code 7: GET sent again');
is(scalar(@requests), 2, '... two attempts');

reset_log();
@replies = (busy(503, '7'));
$err = fails(sub { $api->_request('PATCH', '/storage/volumes/v-1', { a => 1 }) });
is(scalar(@requests), 1, 'JSON 503 code 7: a write is not sent again');
like($err, qr/; ONTAP takes no more requests for now:/, '... and the error says ONTAP is busy');

for my $c ([busy(503, '8'), 'JSON 503 code 8 (resource in use)'],
    [reply(503, '<h1>Service Unavailable</h1>'), 'HTML 503'],
    [busy(500, '7'), '500'])
{
    reset_log();
    @replies = ($c->[0]);
    $err = fails(sub { $api->list_namespaces() });
    is(scalar(@requests), 1, "$c->[1]: not sent again");
    unlike($err, qr/takes no more requests/, "$c->[1]: no busy hint");
}

# a busy answer does not take the retry of a connection that then fails: the
# kept-alive connection closed during the pause is resent at once
reset_log();
@replies = (busy(429, '262160'), internal('Server closed connection without sending any data'
    . ' back'), reply(200, { records => [] }));
{
    my $ka = api();
    $ka->{ua}->conn_cache->deposit('https', '10.0.0.2:443', FakeConn->new('kept'));
    ok(!defined(fails(sub { $ka->list_namespaces() })),
        '429, then the kept-alive connection closed: GET resent all the same');
}
is(scalar(@requests), 3, '... three attempts');
is_deeply(\@SLEPT, [1], '... the busy pause only, the resend at once');

# a write answered 503 code 7 is not sent again: its error says it may have
# started
reset_log();
@replies = (busy(503, '7'));
$err = fails(sub { $api->_request('POST', '/storage/volumes', { a => 1 }) });
like($err, qr/\Q; it may have started this request: check whether it took effect before\E
    \Q retrying\E\n\z/x, 'write answered 503 code 7: may have started, said');
reset_log();
@replies = (busy(429, '7'), busy(429, '7'), busy(429, '7'));
$err = fails(sub { $api->_request('POST', '/storage/volumes', { a => 1 }) });
unlike($err, qr/may have started/, '... not for a 429, which ONTAP turned away');

reset_log();
@replies = (busy(429, '262160'));
ok(defined(fails(sub { $api->with_timeout(10, sub { $api->list_namespaces() }) })),
    'with_timeout: 429 fails at once');
is(scalar(@requests), 1, '... one attempt');
is_deeply(\@SLEPT, [], '... no pause');

reset_log();
@replies = (busy(429, '262160'));
ok(defined(fails(sub { $api->with_deadline(30, sub { $api->list_namespaces() }) })),
    'with_deadline: 429 fails at once');
is(scalar(@requests), 1, '... one attempt');
is_deeply(\@SLEPT, [], '... no pause');

reset_log();
@replies = (internal($refused));
$err = fails(sub { $api->create_subsystem('s1') });
is(scalar(@requests), 1, 'POST never retried');
unlike($err, qr/may still have reached/, 'refused write: nothing was sent');

reset_log();
@replies = (internal('read timeout'));
$err = fails(sub { $api->resize_volume('v-1', 1) });
is($err, "cannot reach ONTAP API at https://10.0.0.2 on PATCH /api/storage/volumes/v-1:"
    . " read timeout (the request may still have reached ONTAP: check whether it took effect"
    . " before retrying)\n",
    'write timing out after it was sent: outcome flagged as unknown, LWP\'s source line left out');

# What LWP really gives for a connection it could not open: the reason, a
# blank line, then the socket's error again, with the place in LWP's source.
reset_log();
@replies = (HTTP::Response->new(500, $refused, ['Client-Warning' => 'Internal response'],
    "$refused\n\nConnection refused at /usr/share/perl5/LWP/Protocol/http.pm line 49.\n"));
$err = fails(sub { $api->create_subsystem('s1') });
is($err, "cannot reach ONTAP API at https://10.0.0.2 on POST /api/protocols/nvme/subsystems:"
    . " Can't connect to 10.0.0.2:443 (Connection refused)\n",
    'refused connection: said once, without the repeat nor the source line');

# a second paragraph that says more than the first line is kept
reset_log();
my $tls = "Can't connect to 10.0.0.2:443 (certificate verify failed)";
@replies = (HTTP::Response->new(500, $tls, ['Client-Warning' => 'Internal response'],
    "$tls\n\nSSL connect attempt failed error:0A000086:SSL routines::certificate verify failed"
        . " at /usr/share/perl5/LWP/Protocol/http.pm line 49.\n"));
$err = fails(sub { $api->get_nvme_lifs() });
like($err, qr/\Q: Can't connect to 10.0.0.2:443 (certificate verify failed) SSL connect attempt\E
    \Q failed error:0A000086:SSL routines::certificate verify failed (TLS verification failed:\E/x,
    'certificate refused: OpenSSL\'s detail kept, the source line left out');

# a write whose reply broke off after the status line: ONTAP had it
reset_log();
@replies = (reply(202, '{"job":', 'X-Died' => 'read failed: Connection reset by peer at'
    . ' /usr/share/perl5/Net/HTTP/Methods.pm line 274.'));
$err = fails(sub { $api->resize_volume('v-1', 1) });
is($err, "cannot reach ONTAP API at https://10.0.0.2 on PATCH /api/storage/volumes/v-1:"
    . " connection lost while reading the reply: read failed: Connection reset by peer (ONTAP"
    . " had answered HTTP 202: the request was accepted and may have taken effect, check"
    . " whether it did before retrying)\n", 'write reply cut off: status and outcome said');
ok(PVE::Storage::OntapNvmeTcp::Api::is_unreachable_error($err), '... still unreachable');
ok(!defined(PVE::Storage::OntapNvmeTcp::Api::error_http_status($err)),
    '... not taken for an answer from ONTAP');
is(scalar(@requests), 1, '... not resent');

reset_log();
@replies = (reply(409, '{"error":', 'X-Died' => 'read timeout'));
$err = fails(sub { $api->resize_volume('v-1', 1) });
like($err, qr/: read timeout \(ONTAP had answered HTTP 409\)\n\z/,
    'write refusal cut off: the status, no claim it took effect');

reset_log();
@replies = (internal($refused));
ok(defined(fails(sub { $api->with_timeout(10, sub { $api->list_namespaces() }) })),
    'with_timeout: refused GET fails');
is(scalar(@requests), 1, 'with_timeout: no retry');
is_deeply(\@SLEPT, [], 'with_timeout: no pause');

reset_log();
@replies = (internal($refused));
ok(defined(fails(sub { $api->with_deadline(30, sub { $api->list_namespaces() }) })),
    'with_deadline: refused GET fails');
is(scalar(@requests), 1, 'with_deadline: no retry');

# -- kept-alive connection -------------------------------------------------

{
    package FakeConn;
    our @destroyed;
    sub new { my ($c, $n) = @_; return bless { n => $n }, $c; }
    sub timeout { return 1; }
    sub DESTROY { push @destroyed, $_[0]{n}; }
}

my $ka = api();
my $cc = $ka->{ua}->conn_cache;
isa_ok($cc, 'LWP::ConnCache', 'keep-alive enabled');
is($cc->total_capacity, 1, 'one cached connection');
is($ka->{pid}, $$, 'owner pid recorded');

# a connection the server had closed: GET resent at once, without a pause
reset_log();
@FakeConn::destroyed = ();
$cc->deposit('https', '10.0.0.2:443', FakeConn->new('stale'));
@replies = (internal('Server closed connection without sending any data back'),
    reply(200, { records => [] }));
ok(!defined(fails(sub { $ka->with_timeout(5, sub { $ka->list_namespaces() }) })),
    'stale kept-alive connection: GET resent');
is(scalar(@requests), 2, 'stale connection: two attempts, even under with_timeout');
is_deeply(\@SLEPT, [], 'stale connection: no pause');
is_deeply(\@FakeConn::destroyed, ['stale'], 'connection dropped after the transport failure');

# LWP had already replaced the cached connection and the new connect failed:
# that is the API failing, not a stale connection, so no retry under
# with_timeout (a connect timeout would double the bound)
reset_log();
$cc->deposit('https', '10.0.0.2:443', FakeConn->new('replaced'));
@replies = (internal("Can't connect to 10.0.0.2:443 (Connection timed out)"));
ok(defined(fails(sub { $ka->with_timeout(5, sub { $ka->list_namespaces() }) })),
    'connect failure after a cached connection: GET fails under with_timeout');
is(scalar(@requests), 1, 'connect failure after a cached connection: no retry');

reset_log();
$cc->deposit('https', '10.0.0.2:443', FakeConn->new('fresh'));
@replies = (internal('Server closed connection without sending any data back'));
ok(defined(fails(sub { $ka->resize_volume('v-1', 1) })), 'stale connection: write fails');
is(scalar(@requests), 1, 'stale connection: write not resent');

# idle limits: 3 s is fine for a GET, too long for a write
@FakeConn::destroyed = ();
$cc->deposit('https', '10.0.0.2:443', FakeConn->new('idle3'));
$NOW += 3;
@replies = (reply(200, { records => [] }));
$ka->list_namespaces();
is_deeply(\@FakeConn::destroyed, [], 'GET reuses a connection idle for 3 s');
@replies = (reply(200, ''));
$ka->resize_volume('v-1', 1);
is_deeply(\@FakeConn::destroyed, ['idle3'], 'write does not reuse it');
$cc->deposit('https', '10.0.0.2:443', FakeConn->new('idle9'));
$NOW += 9;
@replies = (reply(200, { records => [] }));
$ka->list_namespaces();
is_deeply(\@FakeConn::destroyed, ['idle3', 'idle9'], 'GET does not reuse one idle for 9 s');

# fork guard: a child gets a cache of its own, the inherited one is kept as is
@FakeConn::destroyed = ();
$cc->deposit('https', '10.0.0.2:443', FakeConn->new('parent'));
$ka->{pid} = $$ + 1; # as seen from a forked child
@replies = (reply(200, { records => [] }));
$ka->list_namespaces();
my $own = $ka->{ua}->conn_cache;
isnt($own, $cc, 'child: new connection cache');
is($own->total_capacity, 1, 'child: capacity 1');
is($ka->{pid}, $$, 'child: owner pid updated');
is_deeply([map { $_->{n} } $cc->get_connections], ['parent'],
    "child: parent's connection left in the inherited cache");
is($ka->{inherited_conn_caches}[0], $cc, 'child: inherited cache kept referenced');
is_deeply(\@FakeConn::destroyed, [], "child: parent's connection not touched");
@replies = (reply(200, { records => [] }));
$ka->list_namespaces();
is($ka->{ua}->conn_cache, $own, 'same process: cache not replaced again');

# -- pagination ------------------------------------------------------------

sub page {
    my ($name, $next) = @_;
    my $body = { records => [{ name => $name }] };
    $body->{_links} = { next => { href => $next } } if defined($next);
    return reply(200, $body);
}

reset_log();
@replies = (page('a', '/api/x?start=2'), page('b', '/api/x?start=3'), page('c'));
is_deeply([map { $_->{name} } @{$api->_get_all_records('/x?fields=name')}], [qw(a b c)],
    'pages concatenated');
is_deeply([map { $_->[1] } @requests], [
    'https://10.0.0.2/api/x?fields=name', 'https://10.0.0.2/api/x?start=2',
    'https://10.0.0.2/api/x?start=3',
], 'next links followed');

reset_log();
@replies = (page('a', '/api/x?start=2'), page('b', '/api/x?start=2'));
$err = fails(sub { $api->_get_all_records('/x?fields=name') });
is($err, "ONTAP listing GET /api/x repeated a next-page link; refusing to return a partial"
    . " list\n", 'repeated next link fails');

reset_log();
my $page = 0;
@replies = map {
    sub {
        $page++;
        reply(200, { records => [{}], _links => { next => { href => "/api/x?start=$page" } } });
    }
} 1 .. 1000;
$err = fails(sub { $api->_get_all_records('/x') });
is($err, "ONTAP listing GET /api/x did not end after 1000 pages; refusing to return a"
    . " partial list\n", 'endless listing fails');
is(scalar(@requests), 1000, 'stops at the page cap');

# -- debug trace -------------------------------------------------------------

my $dbg = api(debug => 3);
is($dbg->{debug}, 3, 'debug level from new()');

reset_log();
@warnings = ();
@replies = (reply(200, { records => [{ uuid => 's' }] }, 'Client-Response-Num' => 1),
    reply(200, '', 'Client-Response-Num' => 2));
$dbg->get_svm_uuid();
$dbg->resize_volume('v-1', 1);
is(scalar(@warnings), 2, 'one trace line per call');
like($warnings[0], qr{^ontapnvme :: REST GET /api/svm/svms at 10\.0\.0\.2 -> 200 in [0-9]+ ms},
    'GET traced');
like($warnings[0], qr{ ms \(new connection\)\n\z}, 'GET traced: new connection');
like($warnings[1], qr{^ontapnvme :: REST PATCH /api/storage/volumes/v-1 at 10\.0\.0\.2 -> 200 in},
    'write traced');
like($warnings[1], qr{ in [0-9]+ ms \(reused connection\)\n\z}, 'write traced: reused connection');
unlike(join('', @warnings), qr/\?|name=|return_timeout|s3cr3t|Basic|pve\b/,
    'trace: no query string, no credential');

reset_log();
@warnings = ();
@replies = (internal($refused), reply(403, { error => { message => 'denied', code => '6' } }));
fails(sub { $dbg->list_namespaces() });
is(scalar(@warnings), 2, 'trace: retry traced too');
like($warnings[0], qr/-> no reply \(Can't connect to 10\.0\.0\.2:443 \(Connection refused\)\) in /,
    'trace: transport failure');
like($warnings[1], qr/-> 403 in [0-9]+ ms \(retry\)\n\z/, 'trace: retry marked');

reset_log();
@warnings = ();
@replies = (reply(200, '', 'X-Died' => 'read failed: Connection reset by peer'));
fails(sub { $dbg->resize_volume('v-1', 1) });
like($warnings[0], qr/-> 200 \(reply cut off\) in /, 'trace: reply cut off');

for my $level (undef, 0, 2, 'x') {
    $dbg->set_debug($level);
    reset_log();
    @warnings = ();
    @replies = (reply(200, { records => [] }));
    $dbg->list_namespaces();
    is(scalar(@warnings), 0, 'no trace at debug ' . ($level // 'undef'));
}
$dbg->set_debug(3);
is($dbg->{debug}, 3, 'set_debug');

# -- writes whose outcome is not known ---------------------------------------

# The client counts them, for a caller that would otherwise ask ONTAP for the
# same thing again: not a write that was done, refused, kept back by the time
# budget or whose job failed, nor any GET
{
    my $c = api();
    is($c->unsettled_writes(), 0, 'unsettled writes: none on a new client');

    reset_log();
    @replies = (reply(200, {}));
    $c->_request('PATCH', '/storage/volumes/v-1', { a => 1 });
    @replies = (reply(409, { error => { message => 'busy', code => '917' } }));
    fails(sub { $c->_request('PATCH', '/storage/volumes/v-1', { a => 1 }) });
    @replies = (reply(202, { job => { uuid => 'j-1' } }),
        job('failure', message => 'no space', code => 5));
    fails(sub { $c->_request('POST', '/storage/volumes', { a => 1 }) });
    my $late = fails(sub {
        $c->with_deadline(1, sub { $c->_request('DELETE', '/storage/volumes/v-1') });
    });
    like($late, qr/^ONTAP time budget exhausted, DELETE [^\n]* not sent/, '... a write not sent');
    @replies = (internal('read timeout'));
    fails(sub { $c->_request('GET', '/storage/volumes/v-1') });
    @replies = ();
    is($c->unsettled_writes(), 0,
        '... done, refused, a job that failed, not sent, a GET without answer: none');

    # a reply that did not come, one cut off, a job that outlived its wait,
    # one whose poll failed, one without an identifier
    for my $case (
        ['no reply', sub { @replies = (internal('read timeout')) }],
        ['a reply cut off after a 202',
            sub { @replies = (reply(202, '{"job":', 'X-Died' => 'read failed')) }],
        ['a job still running at the deadline', sub {
            @replies = (reply(202, { job => { uuid => 'j-1' } }), map { job('running') } 1 .. 40);
        }],
        ['a job whose poll is refused', sub {
            @replies = (reply(202, { job => { uuid => 'j-1' } }),
                reply(403, { error => { message => 'not authorized', code => '6' } }));
        }],
        ['a job without an identifier', sub { @replies = (reply(202, { job => {} })) }],
    ) {
        my ($what, $arm) = @$case;
        my $before = $c->unsettled_writes();
        reset_log();
        $arm->();
        ok(defined(fails(sub { $c->_request('PATCH', '/storage/volumes/v-1', { a => 1 }) })),
            "unsettled writes, $what: the write fails");
        is($c->unsettled_writes(), $before + 1, '... and is counted');
        @replies = ();
    }

    # what the caller has seen done on ONTAP is settled; the count only goes down
    my $count = $c->unsettled_writes();
    $c->settle_writes($count - 2);
    is($c->unsettled_writes(), $count - 2, 'settle_writes: back to the count given');
    $c->settle_writes($count + 5);
    is($c->unsettled_writes(), $count - 2, '... never up');

    # an SVM-scoped account that may not read its job: the write returns, its
    # job left running
    my $s = api(svm_scoped => 1);
    reset_log();
    @warnings = ();
    @replies = (reply(202, { job => { uuid => 'j-2' } }),
        reply(403, { error => { message => 'denied', code => '6' } }));
    is($s->_request('POST', '/storage/volumes', { a => 1 })->{job}{uuid}, 'j-2',
        'unsettled writes, SVM-scoped: a job that cannot be read is left running');
    is($s->unsettled_writes(), 1, '... and counted');
    @replies = (reply(202, { job => { uuid => 'j-2' } }), job('success'));
    $s->_request('POST', '/storage/volumes', { a => 1 });
    is($s->unsettled_writes(), 1, '... not one that was followed to its end');
    @warnings = ();
}

# what the plugin asks of an error: may the write have acted?
my $acted = \&PVE::Storage::OntapNvmeTcp::Api::write_may_have_acted;
ok($acted->(''), 'write_may_have_acted: a write that succeeded');
ok(!$acted->("ONTAP API error (409) on PATCH /api/x at https://10.0.0.2: busy (code 917)\n"),
    '... not one ONTAP refused');
ok(!$acted->("ONTAP time budget exhausted, PATCH /api/x not sent\n"), '... nor one not sent');
ok(!$acted->("ONTAP job j-1 (PATCH /api/x) failed: no space (code 5)\n"),
    '... nor one whose job failed');
ok($acted->("ONTAP job j-1 (PATCH /api/x) timed out: still 'running' after waiting 14s; ONTAP"
    . " may still complete it\n"), '... a job that outlived its wait: yes');
ok($acted->("cannot reach ONTAP API at https://10.0.0.2 on PATCH /api/x: read timeout\n"),
    '... a reply that did not come: yes');

is(scalar(@replies), 0, 'every canned reply consumed');

done_testing();
