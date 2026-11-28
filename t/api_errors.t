#!/usr/bin/perl

# Error reporting of the ONTAP REST client: every failed request names the
# method, the /api path and ONTAP's reason; redirects and non-JSON success
# replies are errors, and a redirect is never followed; certificate checks
# are on unless verify_ssl is 0; transport failures keep their own prefix;
# the not-found / already-exists classification ignores refusals and HTML
# text. LWP is replaced by canned responses, nothing goes on the network.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";

use HTTP::Response;
use JSON;
use Test::More;

use PVE::Storage::OntapNvmeTcp::Api;

my @replies;
my @requests;
# LWP's own request(), which follows redirects (see the redirect checks)
my $lwp_request = \&LWP::UserAgent::request;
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
    my ($code, $body, @headers) = @_;

    $body = encode_json($body) if ref($body);
    return HTTP::Response->new($code, undef, [@headers], $body // '');
}

sub ontap_error {
    my ($code, $msg, $ontap_code, $target) = @_;

    my $err = { message => $msg, code => $ontap_code };
    $err->{target} = $target if defined($target);
    return reply($code, { error => $err }, 'Content-Type' => 'application/json');
}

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

my $api = api();

# -- 401 / 403 --------------------------------------------------------

@replies = (ontap_error(401, 'not authorized for that command', '6'));
my $err = fails(sub { $api->get_svm_uuid() });
like($err, qr/^ONTAP API error \(401\) on GET \/api\/svm\/svms at https:\/\/10\.0\.0\.2: /,
    '401: prefix, method, path without query, endpoint');
like($err, qr/not authorized for that command \(code 6\)/, '401: ONTAP message and code kept');
like($err, qr/\Q(code 6); 'pve' was authenticated, but its role does not allow GET\E
    \Q \/api\/svm\/svms: grant it with 'security login rest-role create -vserver <cluster>\E
    \Q -role <role> -api \/api\/svm\/svms -access readonly'\E/x,
    '401, ONTAP code 6: a role refusal, naming the role path and its access');
like($err, qr/check with 'security login rest-role show'/, '... how to check the role');
unlike($err, qr/authentication failed|management LIF/,
    '... neither a failed login nor the wrong LIF claimed');
unlike($err, qr/name=|fields=|s3cr3t|Basic /, '401: no query string, no credential');
is(($err =~ tr/\n//), 1, '401: one line');
is(PVE::Storage::OntapNvmeTcp::Api::error_http_status($err), 401, 'error_http_status');
ok(!PVE::Storage::OntapNvmeTcp::Api::is_unreachable_error($err), '401 is not unreachable');
is(PVE::Storage::OntapNvmeTcp::Api::error_http_status("delete failed: $err"), 401,
    'error_http_status through a caller prefix');

@replies = (reply(401, '', 'Server' => 'Apache'));
$err = fails(sub { $api->get_svm_uuid() });
like($err, qr{\(401\) on GET /api/svm/svms at https://10\.0\.0\.2: Unauthorized \(server: Apache\)},
    '401 without body: reason phrase and server');
like($err, qr{\); ONTAP authentication failed for 'pve', or}, '401 without body: hint');

# ONTAP's failed login: not a role refusal
@replies = (ontap_error(401, 'User is not authorized.', '6691623'));
$err = fails(sub { $api->get_svm_uuid() });
like($err, qr/User is not authorized\. \(code 6691623\); ONTAP authentication failed for 'pve',/,
    '401 "User is not authorized.": authentication or LIF');

# a role refusal on a write of an SVM-scoped account, under a role path
$err = fails(sub {
    @replies = (ontap_error(403, 'not authorized for that command', '6'));
    api(svm_scoped => 1)->_request('POST',
        '/protocols/nvme/subsystems/s-1/hosts', { records => [{ nqn => 'h' }] });
});
like($err, qr/^\QONTAP API error (403) on POST \/api\/protocols\/nvme\/subsystems\/s-1\/hosts\E
    \Q at https:\/\/10.0.0.2: not authorized for that command (code 6); 'pve' was\E
    \Q authenticated, but its role does not allow POST \/api\/protocols\/nvme\/subsystems\/s-1\E
    \Q\/hosts: grant it with 'security login rest-role create -vserver svm1 -role <role> -api\E
    \Q \/api\/protocols\/nvme\/subsystems -access all'\E/x,
    '403, code 6, SVM-scoped: the SVM, the parent role path and its access');
unlike($err, qr{-api /api/protocols/nvme/subsystem-maps},
    '... not a path that only shares a prefix');

# a path no role of the README lists
@replies = (ontap_error(401, 'not authorized for that command', '6'));
$err = fails(sub { $api->_request('GET', '/security/login/whoami') });
like($err, qr/does not allow GET \/api\/security\/login\/whoami: grant that path to the account's/,
    'code 6 on a path no role lists: said so');

@replies = (ontap_error(403, 'access denied', '5', 'uuid'));
$err = fails(sub { $api->resize_volume('u-1', 1024) });
like($err, qr/^ONTAP API error \(403\) on PATCH \/api\/storage\/volumes\/u-1 at /,
    '403: method and path, return_timeout stripped');
like($err, qr/access denied \(code 5, target uuid\); refused for 'pve': the account's role/,
    '403: code, target and role hint');
unlike($err, qr/authentication failed/, '403 does not claim an authentication failure');
like($requests[-1]->uri, qr/\?return_timeout=30\z/, 'return_timeout still sent');

# -- 404 --------------------------------------------------------------

@replies = (ontap_error(404, 'entry doesn\'t exist', '4', 'uuid'));
$err = fails(sub { $api->_request('GET', '/storage/volumes/u-9?fields=name,uuid') });
is($err, "ONTAP API error (404) on GET /api/storage/volumes/u-9 at https://10.0.0.2: entry"
    . " doesn't exist (code 4, target uuid)\n", '404: message, code and target, no hint');
is(PVE::Storage::OntapNvmeTcp::Api::error_http_status($err), 404, '404: status');

@replies = (reply(404, '', 'Server' => 'Apache'));
$err = fails(sub { $api->_request('DELETE', '/storage/volumes/u-9') });
is($err, "ONTAP API error (404) on DELETE /api/storage/volumes/u-9 at https://10.0.0.2:"
    . " Not Found (server: Apache)\n", '404 without body: reason phrase and server');

# the credentials go in a header and never into an error, whatever it is
my $auth = $requests[-1]->header('Authorization');
like($auth, qr/^Basic \S+\z/, 'basic authentication sent');
(my $token = $auth) =~ s/^Basic //;
for my $c ([401, 'denied', '6'], [403, 'forbidden', '5'], [404, 'gone', '4'], [500, 'oops', '1'])
{
    @replies = (ontap_error(@$c));
    $err = fails(sub { $api->get_svm_uuid() });
    unlike($err, qr/\Q$token\E|s3cr3t|Basic /, "$c->[0]: no credential in the error");
}

# -- a platform without FlexVols (ASA r2) -----------------------------

@replies = (ontap_error(400, 'The specified operation on the volume endpoint is not supported'
    . ' on this platform.', '918701'));
$err = fails(sub { $api->_request('POST', '/storage/volumes', { name => 'vm_100_disk_0' }) });
is($err, "ONTAP API error (400) on POST /api/storage/volumes at https://10.0.0.2: The specified"
    . " operation on the volume endpoint is not supported on this platform. (code 918701); this"
    . " ONTAP system does not let volumes be created or deleted (an ASA r2 system provisions"
    . " storage units instead): this plugin needs a FlexVol for every disk and works on AFF, FAS"
    . " and ASA systems other than ASA r2\n", '918701: the platform named');

# -- non-JSON error bodies --------------------------------------------

my $apache400 = <<'EOF';
<!DOCTYPE HTML PUBLIC "-//IETF//DTD HTML 2.0//EN">
<html><head>
<title>400 Bad Request</title>
</head><body>
<h1>Bad Request</h1>
<p>Your browser sent a request that this server could not understand.<br />
</p>
</body></html>
EOF
my $fqdn = api(mgmt_ip => 'svm-nvme-01.25lams');
@replies = (reply(400, $apache400, 'Content-Type' => 'text/html; charset=iso-8859-1',
    'Server' => 'Apache', 'Client-Peer' => '10.20.2.10:443'));
$err = fails(sub { $fqdn->get_svm_uuid() });
is($err, "ONTAP API error (400) on GET /api/svm/svms at https://svm-nvme-01.25lams:"
    . " non-JSON reply: 400 Bad Request Bad Request Your browser sent a request that this"
    . " server could not understand. (server: Apache, peer: 10.20.2.10:443); ONTAP's web"
    . " server rejects a host name whose last label ('25lams') does not start with a letter:"
    . " use the LIF's IP address\n",
    'HTML 400: tags stripped, server and peer for a host name, Host-check hint');

for my $host ('svm1.example.com', '10.0.0.2', 'fd00::2') {
    @replies = (reply(400, $apache400));
    $err = fails(sub { api(mgmt_ip => $host)->get_svm_uuid() });
    unlike($err, qr/last label/, "no Host-check hint for $host");
}

@replies = (reply(502, '<html><body>' . ('x' x 1000) . '&amp;</body></html>',
    'Server' => 'nginx', 'Client-Peer' => '10.0.0.2:443'));
$err = fails(sub { $api->get_svm_uuid() });
like($err, qr/: non-JSON reply: x{300}\.\.\. \(server: nginx\)\n\z/,
    'long body capped, no peer for an IP literal');

# who answered: only the headers the reply has, each once
{
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    @replies = (reply(503, 'Service Unavailable'));
    $err = fails(sub { $api->get_svm_uuid() });
    is($err, "ONTAP API error (503) on GET /api/svm/svms at https://10.0.0.2: non-JSON reply:"
        . " Service Unavailable\n", 'non-JSON reply without a Server header: no server part');
    @replies = (reply(404, ''));
    $err = fails(sub { $api->_request('DELETE', '/storage/volumes/u-9') });
    is($err, "ONTAP API error (404) on DELETE /api/storage/volumes/u-9 at https://10.0.0.2:"
        . " Not Found\n", 'empty 404 without a Server header: the reason phrase alone');
    @replies = (reply(502, 'Bad Gateway', 'Server' => 'nginx'));
    $err = fails(sub { api(mgmt_ip => 'svm1.example.com')->get_svm_uuid() });
    is($err, "ONTAP API error (502) on GET /api/svm/svms at https://svm1.example.com: non-JSON"
        . " reply: Bad Gateway (server: nginx)\n", 'host name without a Client-Peer: no peer part');
    @replies = (reply(502, 'Bad Gateway', 'Server' => 'nginx', 'Server' => 'Apache'));
    $err = fails(sub { $api->get_svm_uuid() });
    like($err, qr/: non-JSON reply: Bad Gateway \(server: nginx, Apache\)\n\z/,
        'repeated Server header: both values');
    is_deeply(\@warnings, [], '... no warning');
}

# -- redirects ---------------------------------------------------------

for my $m (['GET', sub { $api->get_svm_uuid() }], ['POST', sub { $api->create_subsystem('s') }]) {
    @replies = (reply(302, '<a href="x">moved</a>',
        'Location' => 'https://user:pw@sso.example.com/login?token=abc#frag',
        'Server' => 'nginx'));
    $err = fails($m->[1]);
    like($err, qr/^ONTAP API error \(302\) on $m->[0] \/api\//, "302 is an error ($m->[0])");
    like($err, qr/redirect to 'https:\/\/sso\.example\.com\/login' refused \(server: nginx\);/,
        "302: Location without userinfo and query ($m->[0])");
    like($err, qr/point mgmt_ip directly at the ONTAP cluster or SVM management LIF\n\z/,
        "302: hint ($m->[0])");
    unlike($err, qr/token|abc|pw@/, "302: no token echoed ($m->[0])");
}

# ... and never followed. Here LWP's own request() runs, around a stand-in
# for the one exchange (simple_request): a client that followed a redirect
# would send a second request, to the Location's host, and with ONTAP's own
# host there with the Basic credential too
{
    my @sent;
    no warnings 'redefine';
    local *LWP::UserAgent::request = $lwp_request;
    local *LWP::UserAgent::simple_request = sub {
        my ($ua, $req) = @_;
        push @sent, $req;
        my $r = shift(@replies)
            // reply(200, { records => [] }, 'Content-Type' => 'application/json');
        $r->request($req);
        return $r;
    };
    use warnings 'redefine';

    for my $code (301, 302, 303, 307, 308) {
        for my $loc ('https://sso.example.com/login', 'https://10.0.0.2/api/other') {
            for my $m (
                ['GET', sub { $api->get_svm_uuid() }],
                ['POST', sub { $api->create_subsystem('s') }],
            ) {
                my $what = "$code to $loc ($m->[0])";
                @sent = ();
                @replies = (reply($code, '', 'Location' => $loc));
                $err = fails($m->[1]);
                like($err, qr/^ONTAP API error \($code\) on $m->[0] \/api\//, "$what: an error");
                like($err, qr/: redirect to '\Q$loc\E' refused/, '... the redirect refused');
                is(scalar(@sent), 1, "$what: not followed");
                is($sent[0]->uri->host, '10.0.0.2', '... the one request went to mgmt_ip');
            }
        }
    }
    @replies = ();
}

# -- client settings ---------------------------------------------------

# redirects are never followed (see above), certificates and host names are
# checked unless verify_ssl is 0; undefined is what the plugin passes for a
# storage without verify_ssl
for my $c (
    [[], 1, 'default'],
    [[verify_ssl => undef], 1, 'verify_ssl undefined'],
    [[verify_ssl => 1], 1, 'verify_ssl 1'],
    [[verify_ssl => 0], 0, 'verify_ssl 0'],
) {
    my ($opts, $on, $what) = @$c;
    my $ua = api(@$opts)->{ua};
    is($ua->max_redirect, 0, "$what: redirects not followed");
    is($ua->ssl_opts('verify_hostname'), $on, "$what: host name checked: $on");
    is($ua->ssl_opts('SSL_verify_mode'), $on, "$what: certificate checked: $on");
}

# -- 2xx bodies --------------------------------------------------------

@replies = (reply(200, "<html><body>Login</body></html>", 'Server' => 'portal'));
$err = fails(sub { $api->list_namespaces() });
like($err, qr{^ONTAP API error \(200\) on GET /api/storage/namespaces at https://10\.0\.0\.2:},
    'non-JSON 2xx is an error');
like($err, qr{: unexpected non-JSON reply: Login \(server: portal\); point mgmt_ip},
    'non-JSON 2xx: text, server and hint');

@replies = (reply(200, '{"records": [', 'Content-Type' => 'application/json'));
$err = fails(sub { $api->list_namespaces() });
like($err, qr/^ONTAP API error \(200\) .*unexpected non-JSON reply: \{"records": \[/,
    'truncated JSON is an error');

@replies = (reply(200, ''));
is_deeply($api->_request('DELETE', '/x/1'), {}, 'empty 2xx body is {}');
@replies = (reply(200, " \n"));
is_deeply($api->_request('PATCH', '/x/1', { a => 1 }), {}, 'blank 2xx body is {}');
@replies = (reply(201, { num_records => 1, records => [{ uuid => 'u' }] },
    'Location' => '/api/x/u'));
is($api->_request('POST', '/x', { a => 1 })->{records}[0]{uuid}, 'u', 'JSON 2xx decoded');

# -- transport failures ------------------------------------------------

my $internal = reply(500, "Can't connect to 10.0.0.2:443 (Connection refused)\n",
    'Client-Warning' => 'Internal response');
@replies = ($internal);
$err = fails(sub { $api->get_svm_uuid() });
like($err, qr{^cannot reach ONTAP API at https://10\.0\.0\.2 on GET /api/svm/svms: Can't conn},
    'transport failure prefix');
ok(PVE::Storage::OntapNvmeTcp::Api::is_unreachable_error($err), 'is_unreachable_error');
ok(!defined(PVE::Storage::OntapNvmeTcp::Api::error_http_status($err)),
    'no HTTP status for a transport failure');

@replies = (reply(200, '{"records": [',
    'X-Died' => 'read timeout at /usr/share/perl5/Net/HTTP/Methods.pm line 274.'));
$err = fails(sub { $api->list_namespaces() });
is($err, "cannot reach ONTAP API at https://10.0.0.2 on GET /api/storage/namespaces:"
    . " connection lost while reading the reply: read timeout\n",
    'reply cut mid-body is a transport failure');

# -- not found / already exists ---------------------------------------

my @unmap_ok = (
    [ontap_error(404, 'entry doesn\'t exist', '4'), '404 JSON'],
    [reply(404, '', 'Server' => 'x'), '404 without body'],
    [ontap_error(400, 'entry doesn\'t exist', '4'), 'ONTAP code 4'],
    [ontap_error(400, 'Subsystem map not found', '72090001'), 'English fallback'],
);
for my $c (@unmap_ok) {
    @replies = ($c->[0]);
    ok(!defined(fails(sub { $api->unmap_namespace_from_subsystem('s', 'n') })),
        "unmap tolerates: $c->[1]");
}
my @unmap_fail = (
    [ontap_error(401, 'entry not found', '6'), '401 whose text says not found'],
    [ontap_error(403, 'does not exist', '6'), '403 whose text says does not exist'],
    [reply(400, '<h1>Not Found</h1>'), 'HTML page saying Not Found'],
    [ontap_error(500, 'internal error', '1'), '500'],
    [reply(302, '', 'Location' => 'https://x/not-found'), 'redirect'],
    [$internal, 'unreachable'],
);
for my $c (@unmap_fail) {
    @replies = ($c->[0]);
    ok(defined(fails(sub { $api->unmap_namespace_from_subsystem('s', 'n') })),
        "unmap fails: $c->[1]");
}

my @add_ok = (
    [ontap_error(409, 'conflict', '72089705'), '409'],
    [ontap_error(400, 'duplicate entry', '1'), 'English fallback'],
);
for my $c (@add_ok) {
    @replies = ($c->[0]);
    ok(!defined(fails(sub { $api->add_host_to_subsystem('s', 'nqn.h') })),
        "add host tolerates: $c->[1]");
}
for my $c (
    [ontap_error(401, 'already exists', '6'), '401 whose text says already exists'],
    [reply(400, '<p>duplicate</p>'), 'HTML page saying duplicate'],
    [ontap_error(400, 'invalid NQN', '72089706'), 'other 400'],
) {
    @replies = ($c->[0]);
    ok(defined(fails(sub { $api->add_host_to_subsystem('s', 'nqn.h') })),
        "add host fails: $c->[1]");
}

# -- jobs ----------------------------------------------------------------

@replies = (
    reply(202, { job => { uuid => 'j-1' } }),
    reply(200, {
        uuid => 'j-1', state => 'failure', message => 'entry doesn\'t exist', code => 4,
        description => 'DELETE /api/protocols/nvme/subsystem-maps/s/n',
    }),
);
$err = fails(sub { $api->_request('DELETE', '/protocols/nvme/subsystem-maps/s/n') });
is($err, "ONTAP job j-1 (DELETE /api/protocols/nvme/subsystem-maps/s/n) failed:"
    . " entry doesn't exist (code 4)\n", 'job failure: description, message and code');
ok($api->_failed_with('not_found'), 'job failure classified by ONTAP code');

is(PVE::Storage::OntapNvmeTcp::Api::job_error(
    { message => 'top', code => 1, error => { message => 'inner', code => '917927' } }),
    'inner (code 917927)', 'job_error prefers the error object');
is(PVE::Storage::OntapNvmeTcp::Api::job_error({}), 'unknown error', 'job_error default');

# -- volume delete: the refusal to take it offline is kept ------------------------

@requests = ();
@replies = (
    ontap_error(400, 'Volume contains NVMe namespaces that are online', '917890'),
    ontap_error(409, 'Volume must be offline', '917891'),
    reply(200, {}),
);
$err = fails(sub { $api->delete_volume('v-1', 0) });
is($err, "ONTAP API error (409) on DELETE /api/storage/volumes/v-1 at https://10.0.0.2: Volume"
    . " must be offline (code 917891) (taking it offline first failed: ONTAP API error (400) on"
    . " PATCH /api/storage/volumes/v-1 at https://10.0.0.2: Volume contains NVMe namespaces that"
    . " are online (code 917890))\n", 'delete refused after a refused offline: both reasons');
is_deeply([map { $_->method } @requests], [qw(PATCH DELETE PATCH)], '... then back online');
is(PVE::Storage::OntapNvmeTcp::Api::error_http_status($err), 409,
    '... the status is the delete\'s');
is($api->delete_left_state(), 'online', '... online');

# nothing taken offline, nor brought back online: the volume as it was,
# which an earlier delete may have left offline
@replies = (
    ontap_error(400, 'Volume contains NVMe namespaces that are online', '917890'),
    ontap_error(409, 'Volume must be offline', '917891'),
    ontap_error(500, 'cannot online', '1'),
);
$err = fails(sub { $api->delete_volume('v-1', 0) });
ok(!PVE::Storage::OntapNvmeTcp::Api::is_left_offline_error($err),
    'offline and online refused: not left offline by this delete');
ok(!defined($api->delete_left_state()), '... the volume as it was');

@replies = (reply(200, {}), ontap_error(409, 'busy', '13'), reply(200, {}));
$err = fails(sub { $api->delete_volume('v-1', 1) });
is($err, "ONTAP API error (409) on DELETE /api/storage/volumes/v-1 at https://10.0.0.2: busy"
    . " (code 13)\n", 'delete refused after the offline worked: its reason alone');

# a delete ONTAP gave no HTTP answer to is classified on its own error: the
# offline refusal is only warned about
{
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    @requests = ();
    @replies = (
        ontap_error(409, 'Volume contains NVMe namespaces that are online', '917890'),
        reply(500, 'read timeout', 'Client-Warning' => 'Internal response'),
        reply(200, {}),
    );
    $err = fails(sub { $api->delete_volume('v-1', 0) });
    is($err, "cannot reach ONTAP API at https://10.0.0.2 on DELETE /api/storage/volumes/v-1:"
        . " read timeout (the request may still have reached ONTAP: check whether it took"
        . " effect before retrying)\n", 'delete unanswered after a refused offline: its error');
    ok(!defined(PVE::Storage::OntapNvmeTcp::Api::error_http_status($err)),
        '... no HTTP status taken from the offline refusal');
    ok(PVE::Storage::OntapNvmeTcp::Api::is_unreachable_error($err), '... unreachable');
    ok(!PVE::Storage::OntapNvmeTcp::Api::is_left_offline_error($err),
        '... the volume was not taken offline');
    is_deeply(\@warnings, ["taking volume v-1 offline before deleting it failed: ONTAP API"
        . " error (409) on PATCH /api/storage/volumes/v-1 at https://10.0.0.2: Volume contains"
        . " NVMe namespaces that are online (code 917890)\n"], '... the offline refusal warned');
    is_deeply([map { $_->method } @requests], [qw(PATCH DELETE PATCH)], '... then back online');
}

# taken offline, not deleted, not brought back online: said
@replies = (
    reply(200, {}),
    ontap_error(409, 'busy', '13'),
    ontap_error(500, 'cannot online', '1'),
);
$err = fails(sub { $api->delete_volume('v-1', 1) });
is($err, "ONTAP API error (409) on DELETE /api/storage/volumes/v-1 at https://10.0.0.2: busy"
    . " (code 13) (volume left offline: bring it back online on ONTAP with 'volume online"
    . " -vserver svm1 -volume <name>', or retry the delete)\n", 'left offline: said');
is($api->delete_left_state(), 'offline', '... offline');
ok(PVE::Storage::OntapNvmeTcp::Api::is_left_offline_error("failed to delete volume 'x': $err"),
    '... is_left_offline_error, also prefixed');
is(PVE::Storage::OntapNvmeTcp::Api::without_left_offline("failed to delete volume 'x': $err"),
    "failed to delete volume 'x': ONTAP API error (409) on DELETE /api/storage/volumes/v-1 at"
    . " https://10.0.0.2: busy (code 13)\n", '... without_left_offline');
is(PVE::Storage::OntapNvmeTcp::Api::error_http_status($err), 409, '... the delete\'s status');

# the offline PATCH ran as a job that failed: the volume stayed online, even
# when the PATCH back online then fails
@requests = ();
@replies = (
    reply(202, { job => { uuid => 'j-3' } }),
    reply(200, { uuid => 'j-3', state => 'failure', message => 'Volume busy', code => 13,
        description => 'PATCH /api/storage/volumes/v-1' }),
    ontap_error(409, 'Volume must be offline', '917891'),
    ontap_error(500, 'cannot online', '1'),
);
$err = fails(sub { $api->delete_volume('v-1', 0) });
is($err, "ONTAP API error (409) on DELETE /api/storage/volumes/v-1 at https://10.0.0.2: Volume"
    . " must be offline (code 917891) (taking it offline first failed: ONTAP job j-3 (PATCH"
    . " /api/storage/volumes/v-1) failed: Volume busy (code 13))\n",
    'offline job failed, delete and online refused: not said to be left offline');
ok(!PVE::Storage::OntapNvmeTcp::Api::is_left_offline_error($err), '... not left offline');
ok(!defined($api->delete_left_state()), '... the volume as it was');
is(PVE::Storage::OntapNvmeTcp::Api::error_http_status($err), 409, '... the delete\'s status');
is_deeply([map { $_->method } @requests], [qw(PATCH GET DELETE PATCH)],
    '... the job followed, then back online tried');

# a job poll that fails is not ONTAP's answer to the write it followed: the
# offline refusal stays out of an accepted delete's error, and an accepted
# offline PATCH may have taken the volume offline
{
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    @requests = ();
    @replies = (
        ontap_error(409, 'Volume contains NVMe namespaces that are online', '917890'),
        reply(202, { job => { uuid => 'j-1' } }),
        reply(503, 'Service Unavailable'),
        reply(200, {}),
    );
    $err = fails(sub { $api->delete_volume('v-1', 0) });
    is($err, "ONTAP job j-1 (DELETE /api/storage/volumes/v-1) could not be followed (its poll"
        . " got HTTP 503): ONTAP accepted the request and may still complete it; check whether"
        . " it took effect before retrying\n", 'delete accepted, its poll refused: said');
    ok(!defined(PVE::Storage::OntapNvmeTcp::Api::error_http_status($err)),
        '... no HTTP status');
    is(scalar(@warnings), 1, '... the offline refusal only warned about');

    @warnings = ();
    @replies = (
        reply(202, { job => { uuid => 'j-2' } }),
        reply(503, 'Service Unavailable'),
        ontap_error(409, 'busy', '13'),
        ontap_error(409, 'busy', '13'),
    );
    $err = fails(sub { $api->delete_volume('v-1', 0) });
    is($err, "ONTAP API error (409) on DELETE /api/storage/volumes/v-1 at https://10.0.0.2: busy"
        . " (code 13) (taking it offline first failed: ONTAP job j-2 (PATCH"
        . " /api/storage/volumes/v-1) could not be followed (its poll got HTTP 503): ONTAP"
        . " accepted the request and may still complete it; check whether it took effect before"
        . " retrying) (volume left offline: bring it back online on ONTAP with 'volume online"
        . " -vserver svm1 -volume <name>', or retry the delete)\n",
        'offline accepted, its poll refused: may be left offline');
    ok(PVE::Storage::OntapNvmeTcp::Api::is_left_offline_error($err), '... is_left_offline_error');
    is(PVE::Storage::OntapNvmeTcp::Api::error_http_status($err), 409, '... the delete\'s status');
}

# the delete took effect but its reply was lost: ONTAP no longer knows the
# volume, which is not left offline
@requests = ();
@replies = (
    reply(200, {}),
    reply(200, '{"job": {"uu', 'X-Died' => 'read timeout at /usr/share/perl5/x.pm line 1.'),
    ontap_error(404, 'entry doesn\'t exist', '4', 'uuid'),
);
$err = fails(sub { $api->delete_volume('v-1', 0) });
is($err, "cannot reach ONTAP API at https://10.0.0.2 on DELETE /api/storage/volumes/v-1:"
    . " connection lost while reading the reply: read timeout (ONTAP had answered HTTP 200: the"
    . " request was accepted and may have taken effect, check whether it did before retrying)"
    . " (ONTAP no longer knows the volume: the delete most likely took effect)\n",
    'delete reply lost, volume gone: said, not left offline');
ok(!PVE::Storage::OntapNvmeTcp::Api::is_left_offline_error($err),
    '... not is_left_offline_error');
is_deeply([map { $_->method } @requests], [qw(PATCH DELETE PATCH)], '... online tried');
is($api->delete_left_state(), 'gone', '... gone');

# a refused delete, and ONTAP's code 4 on the online PATCH without a 404
@replies = (
    reply(200, {}),
    ontap_error(500, 'internal error', '1'),
    ontap_error(400, 'entry doesn\'t exist', '4'),
);
$err = fails(sub { $api->delete_volume('v-1', 1) });
like($err, qr/: internal error \(code 1\) \(ONTAP no longer knows the volume: the delete most/,
    'online refused with code 4: the volume is gone');
ok(!PVE::Storage::OntapNvmeTcp::Api::is_left_offline_error($err), '... not left offline');

# an authorization refusal or a text that only says "not exist" proves nothing
for my $c (
    [ontap_error(403, 'entry doesn\'t exist', '4'), '403 with code 4'],
    [ontap_error(400, 'aggregate does not exist', '917504'), 'English text only'],
) {
    @replies = (reply(200, {}), ontap_error(409, 'busy', '13'), $c->[0]);
    $err = fails(sub { $api->delete_volume('v-1', 1) });
    ok(PVE::Storage::OntapNvmeTcp::Api::is_left_offline_error($err),
        "online refused ($c->[1]): left offline");
    unlike($err, qr/no longer knows/, '... not said to be gone');
}

# -- volume delete: what ONTAP refused it for ----------------------------------------

# decided on ONTAP's own messages, never on the error text, which names the
# SVM and the management host
{
    my $ns_re = qr/namespace|\bLUNs?\b/i;
    my $lun = api(mgmt_ip => 'svm-lun.example.com', vserver => 'svm-lun');
    local $SIG{__WARN__} = sub { };
    for my $c (
        [[reply(200, {}), ontap_error(409, 'volume is busy', '13'),
            ontap_error(500, 'cannot online', '1')], 0, 'busy, left offline, names like a LUN'],
        [[ontap_error(400, 'Volume contains NVMe namespaces that are online', '917890'),
            ontap_error(409, 'Volume must be offline', '917891'), reply(200, {})], 1,
            'offline refused for the namespaces, delete refused'],
        [[reply(200, {}), ontap_error(409, 'Volume contains NVMe namespaces.', '917927'),
            reply(200, {})], 1, 'delete refused for the namespaces'],
        [[reply(200, {}), reply(202, { job => { uuid => 'j-1' } }),
            reply(200, { uuid => 'j-1', state => 'failure', message => 'LUNs inside' }),
            reply(200, {})], 1, 'delete job failed for the LUNs'],
        [[reply(200, {}), ontap_error(403, 'namespace access denied', '6'), reply(200, {})], 0,
            'a 403 that speaks of namespaces'],
        [[ontap_error(409, 'Volume contains NVMe namespaces that are online', '917890'),
            reply(500, 'read timeout', 'Client-Warning' => 'Internal response'),
            reply(200, {})], 0, 'offline refused for the namespaces, delete unanswered'],
        [[ontap_error(409, 'Volume contains NVMe namespaces that are online', '917890'),
            reply(202, { job => { uuid => 'j-1' } }),
            reply(200, { uuid => 'j-1', state => 'failure', message => 'busy' }),
            reply(200, {})], 0, 'offline refused for the namespaces, delete job failed busy'],
    ) {
        my ($r, $want, $what) = @$c;
        @replies = @$r;
        ok(defined(fails(sub { $lun->delete_volume('v-1', 0) })), "$what: fails");
        is($lun->delete_refused_for($ns_re), $want, "... refused for the namespace: $want");
    }
    @replies = (reply(200, {}), reply(200, {}));
    ok(!defined(fails(sub { $lun->delete_volume('v-1', 0) })), 'the next delete works');
    is($lun->delete_refused_for($ns_re), 0, '... nothing refused any more');

    # nor on the names ONTAP's own message carries: the ones it quotes, as its
    # REST reference documents for a volume delete, and the SVM, the
    # management host and the caller's names where they stand unquoted
    my $keystore = 'Cannot create or delete volumes on Vserver "svm-lun" while the keystore'
        . ' is being initialized. Wait until the keystore is in the active state, and rerun'
        . ' the volume operation.';
    my $audit = 'Volume "vm_100_disk_0" in SVM "svm-lun" cannot be taken offline because it'
        . ' is configured to hold audit logs.';
    for my $c (
        [[reply(200, {}), ontap_error(409, 'Volume "v" in Vserver "svm-lun" is busy.', '13'),
            reply(200, {})], 0, 'busy, ONTAP quoting an SVM named like a LUN'],
        [[reply(200, {}),
            ontap_error(409, 'Volume "v" in Vserver "svm-lun" contains NVMe namespaces.',
                '917927'), reply(200, {})], 1, 'namespaces, ONTAP quoting the SVM'],
        [[reply(200, {}), ontap_error(409, $keystore, '65539430'), reply(200, {})], 0,
            'keystore being initialized, refused'],
        [[reply(200, {}), reply(202, { job => { uuid => 'j-1' } }),
            reply(200, { uuid => 'j-1', state => 'failure',
                error => { message => $keystore, code => '65539430' } }),
            reply(200, {})], 0, 'keystore being initialized, job failed'],
        [[ontap_error(409, $audit, '918667'), ontap_error(409, $audit, '918667'),
            reply(200, {})], 0, 'cannot be taken offline (audit logs), quoting the SVM'],
        [[reply(200, {}), ontap_error(409, 'Volume v in Vserver svm-lun is busy.', '13'),
            reply(200, {})], 0, 'busy, the SVM unquoted'],
        [[reply(200, {}),
            ontap_error(409, 'Volume lun_namespace_vm_100 is busy at svm-lun.example.com.',
                '13'), reply(200, {})], 0, 'busy, the volume and the host unquoted'],
    ) {
        my ($r, $want, $what) = @$c;
        @replies = @$r;
        ok(defined(fails(sub { $lun->delete_volume('v-1', 0) })), "$what: fails");
        is($lun->delete_refused_for($ns_re, 'lun_namespace_vm_100'), $want,
            "... refused for the namespace: $want");
    }

    # a name is left out as a whole word only: an SVM 'lun' leaves ONTAP's
    # 'LUNs' alone; and whole, the longest first
    for my $c (
        [{ vserver => 'lun' }, 'Volume contains LUNs.', 1],
        [{ vserver => 'lun' }, 'Volume in Vserver lun is busy.', 0],
        [{ vserver => 'svm', mgmt_ip => 'svm.lun.example.com' },
            'Volume is busy on svm.lun.example.com.', 0],
    ) {
        my ($o, $msg, $want) = @$c;
        my $svm = api(%$o);
        @replies = (reply(200, {}), ontap_error(409, $msg, '13'), reply(200, {}));
        ok(defined(fails(sub { $svm->delete_volume('v-1', 0) })), "SVM '$o->{vserver}', '$msg'");
        is($svm->delete_refused_for($ns_re), $want, "... refused for the namespace: $want");
    }
}

# -- a forced volume delete on an ONTAP without the 'force' argument (before 9.12) -------

sub queries { return [map { $_->method . ' ' . ($_->uri->query // '') } @requests] }

{
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    my $old = api(mgmt_ip => '10.0.0.3');
    @requests = ();
    @replies = (
        reply(200, {}),
        ontap_error(400, 'Unexpected argument "force".', '262179', 'force'),
        reply(200, {}),
    );
    ok(!fails(sub { $old->delete_volume('v-1', 1) }), 'force unknown: the delete goes through');
    like(join(' ', @{queries()}), qr/^PATCH \S+ DELETE force=true&\S+ DELETE return_timeout=\d+$/,
        '... offline, refused with force, deleted without it while still offline');
    is(scalar(@warnings), 1, '... said');
    like($warnings[0], qr/^\QONTAP at 10.0.0.3 does not know the 'force' argument of a volume\E
        \Q delete (it needs ONTAP 9.12): \E.*\Q wait in the volume recovery queue \E/x,
        '... the volumes wait in the recovery queue');

    @requests = ();
    @replies = (reply(200, {}), reply(200, {}));
    ok(!fails(sub { $old->delete_volume('v-2', 1) }), 'the next forced delete');
    like(join(' ', @{queries()}), qr/^PATCH \S+ DELETE return_timeout=\d+$/,
        '... does not ask for force again');
    @requests = ();
    @replies = (reply(200, {}), ontap_error(400, 'Unexpected argument "force".', '262179'),
        reply(200, {}));
    ok(!fails(sub { api(mgmt_ip => '10.0.0.3')->delete_volume('v-3', 1) }),
        'another client of that ONTAP: also through');
    is(scalar(@warnings), 1, '... said once per process');

    # another argument refused, or another 400: not taken for it
    for my $case (['Unexpected argument "return_timeout".', '262179'],
        ['Volume is busy, force it later', '917891'])
    {
        @requests = ();
        @replies = (reply(200, {}), ontap_error(400, @$case), reply(200, {}));
        $err = fails(sub { api()->delete_volume('v-1', 1) });
        like($err, qr/^ONTAP API error \(400\) on DELETE \/api\/storage\/volumes\/v-1 at/,
            "400 '$case->[0]': the delete fails");
        is_deeply([map { $_->method } @requests], [qw(PATCH DELETE PATCH)],
            '... not retried, back online');
    }
}

is(scalar(@replies), 0, 'every canned reply consumed');

done_testing();
