#!/usr/bin/perl

# The rollback of a volume create whose outcome is open (see the plugin's
# _undo_volume_create), and the late DELETE of a volume taken offline too
# slowly (see the client's delete_volume), through the real REST client and
# its time budgets: ONTAP's answers come from a stand-in (_send) on a clock
# of the test's own; nothing touches ONTAP or /etc/pve.
#  - the job of a create the allocation gave up on is followed until 10 s
#    before the rollback's end, its polls included, and the volume, which
#    ONTAP may list late, looked for until 6 s before it, so that the
#    teardown still deletes the volume ONTAP made (defect 29 of the lab run
#    of 1.4-4), and only that one; the create and clone calls of the client
#    keep that job;
#  - a create whose reply was lost before ONTAP made the volume is said;
#  - a create that could not connect is not rolled back at all;
#  - a DELETE refused a write's usual margin once the volume is offline goes
#    out late, keeping the time of the PATCH that brings the volume back
#    online should it fail; so does the delete without 'force' that follows
#    an ONTAP before 9.12, however long that ONTAP took to refuse it;
#  - an abort of the task before the create's POST went out leaves nothing to
#    roll back; one while its answer was awaited does;
#  - an offline PATCH held for all of its time leaves the DELETE a write's
#    minimum.

use strict;
use warnings;

our ($NOW, $T0);
BEGIN {
    $NOW = 1_800_000_000;
    *CORE::GLOBAL::time = sub () { return int($main::NOW) };
    *CORE::GLOBAL::sleep = sub (;$) { $main::NOW += $_[0] // 0; return $_[0] };
}

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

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

my (@log, $handler);

sub answer {
    my ($req, $code, $body) = @_;

    my $resp = HTTP::Response->new($code, $code < 300 ? 'OK' : 'Error',
        ['Content-Type' => 'application/json'], encode_json($body));
    $resp->request($req);

    return $resp;
}

# what LWP makes of a request it could not make, or of an answer that did not come
sub internal {
    my ($req, $msg) = @_;

    my $resp = HTTP::Response->new(500, $msg, ['Client-Warning' => 'Internal response'],
        "$msg at /usr/share/perl5/LWP/Protocol/http.pm line 1.\n");
    $resp->request($req);

    return $resp;
}

no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { sleep($_[0]) };
local *PVE::Storage::OntapNvmeTcp::Api::_send = sub {
    my ($self, $req, $timeout) = @_;

    my $uri = URI->new($req->uri);
    push @log, {
        at => $NOW - $T0, method => $req->method, path => $uri->path,
        query => $uri->query // '', timeout => $timeout,
    };
    return $handler->($req, $uri, $timeout);
};
use warnings 'redefine';

my %vol;    # ONTAP's volumes: name => { uuid, offline, comment }

# ONTAP answering at once
# the mark of the create the rollbacks below are for (see the plugin's
# _create_mark): the volumes of the name carry it unless a test says not
my $MARK = 'pve-storage-ontap-nvmetcp create 0123456789abcdef';

sub ontap {
    my ($req, $uri) = @_;

    my ($m, $p) = ($req->method, $uri->path);
    $NOW += 0.05;
    return answer($req, 200, { records => [] }) if $m eq 'GET' && $p eq '/api/storage/namespaces';
    if ($m eq 'GET' && $p eq '/api/storage/volumes') {
        my %q = $uri->query_form;
        my $v = $vol{ $q{name} // '' };
        return answer($req, 200, {
            records => $v
                ? [{ uuid => $v->{uuid}, name => $q{name},
                    comment => exists($v->{comment}) ? $v->{comment} : $MARK }]
                : [],
        });
    }
    if ($p =~ m{^/api/storage/volumes/(.+)$}) {
        my $uuid = $1;
        my ($name) = grep { $vol{$_}{uuid} eq $uuid } keys %vol;
        return answer($req, 404, { error => { message => 'not found', code => '4' } })
            if !defined($name);
        if ($m eq 'DELETE') {
            delete $vol{$name};
            return answer($req, 200, {});
        }
        my $c = decode_json($req->content);
        $vol{$name}{offline} = ($c->{state} // '') eq 'offline' ? 1 : 0;
        return answer($req, 200, {});
    }
    die "unexpected $m $p\n";
}

my $api = PVE::Storage::OntapNvmeTcp::Api->new(
    mgmt_ip => '10.0.0.2', username => 'pve', password => 'pw', vserver => 'svm1',
);

my @w;
$SIG{__WARN__} = sub { push @w, $_[0] };

sub reset_clock {
    @log = ();
    @w = ();
    $T0 = $NOW = int($NOW) + 3600;
}

# the create gave up at the end of the allocation's budget (38 s), whose end
# alloc_image keeps for its whole scope: the rollback has 20 s of its own
sub undo {
    my ($job, $err) = @_;

    reset_clock();
    my $started = $NOW - 38;
    local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END = $started + 38;
    eval {
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_undo_volume_create(
            $api, {}, 'store', 'vm_100_disk_1', 'vm-100-disk-1', $started, $job, $err, 1, 1, { mark => $MARK },
        );
    };

    return $@;
}

my $timed_out = "ONTAP job job-1 (POST /api/storage/volumes/vol-1) timed out: still 'running'"
    . " after waiting 10s; ONTAP may still complete it\n";
my $job = { uuid => 'job-1', method => 'POST', path => '/storage/volumes' };

# -- following the job: its polls end where the teardown's time begins ---------------

# a poll that gets no answer is cut there: the teardown still deletes the
# volume ONTAP made meanwhile
%vol = (vm_100_disk_1 => { uuid => 'vol-1' });
$handler = sub {
    my ($req, $uri, $timeout) = @_;
    if ($uri->path =~ m{^/api/cluster/jobs/}) {
        $NOW += $timeout;
        return internal($req, 'read timeout');
    }
    return ontap(@_);
};
my $err = undo({ %$job }, $timed_out);
is($err, '', 'a job poll that gets no answer: the rollback goes on') or diag($err);
my ($poll) = grep { $_->{path} =~ m{/cluster/jobs/} } @log;
ok($poll && $poll->{at} + $poll->{timeout} <= 20 - 10,
    '... the poll cut 10 s before the rollback\'s end') or diag(explain($poll));
ok(!$vol{vm_100_disk_1}, '... the volume ONTAP made deleted all the same');
is(join('', @w), '', '... nothing to report');
ok($NOW - $T0 <= 20, '... within the rollback\'s 20 s') or diag($NOW - $T0);

# the job ends while followed: the volume goes
%vol = ();
my $polls = 0;
$handler = sub {
    my ($req, $uri) = @_;
    if ($uri->path =~ m{^/api/cluster/jobs/}) {
        $NOW += 1;
        return answer($req, 200, { state => 'running' }) if ++$polls < 3;
        $vol{vm_100_disk_1} = { uuid => 'vol-1' };
        return answer($req, 200, { state => 'success' });
    }
    return ontap(@_);
};
$err = undo({ %$job }, $timed_out);
ok(!$vol{vm_100_disk_1}, 'the job over while followed: the volume deleted');
is(join('', @w), '', '... nothing to report');

# -- what the rollback does not find, and what it does not touch --------------------

# the create's error naming no volume (its job not polled before the budget
# ended), the job's record naming the one ONTAP made: a volume of the name
# that is another is left alone, said
# (the job seen over by the follow's last poll, at its end, only)
%vol = (vm_100_disk_1 => { uuid => 'vol-2' });
$handler = sub {
    my ($req, $uri) = @_;
    if ($uri->path =~ m{^/api/cluster/jobs/}) {
        $NOW += 0.05;
        return answer($req, 200, { state => $NOW - $T0 < 7.5 ? 'running' : 'success',
            description => 'POST /api/storage/volumes/vol-1' });
    }
    return ontap(@_);
};
$err = undo({ %$job }, "ONTAP job job-1 (POST /api/storage/volumes) could not be followed (no"
    . " time was left to poll it): ONTAP accepted the request and may still complete it; check"
    . " whether it took effect before retrying\n");
ok($vol{vm_100_disk_1}, 'the job names another volume than the one of the name: left alone');
like(join('', @w), qr/^\Qstorage 'store': volume 'vm_100_disk_1' on ONTAP is not shown to be\E
    \Q the one this create asked for (UUID vol-2, not vol-1): left alone. It is not the\E
    \Q create's: check on ONTAP whose it is before removing it (the create's volume, if ONTAP\E
    \Q made it, carries the comment '$MARK')\E$/x, '... said');
my @polls = grep { $_->{path} =~ m{/cluster/jobs/} } @log;
ok(@polls > 1 && $polls[-1]{at} >= 7.5, '... the job seen over by a last poll at the follow\'s end')
    or diag(join(' ', map { $_->{at} } @polls));

# the job over 6 s into the rollback, ONTAP listing the volume only 12 s in:
# looked for while the teardown would still have its 10 s, then said, with
# nothing sent that could not finish
%vol = ();
$handler = sub {
    my ($req, $uri) = @_;
    if ($uri->path =~ m{^/api/cluster/jobs/}) {
        $NOW += 0.05;
        return answer($req, 200, { state => 'running' }) if $NOW - $T0 < 6;
        $vol{vm_100_disk_1} //= { uuid => 'vol-1' };
        return answer($req, 200, { state => 'success' });
    }
    if ($req->method eq 'GET' && $uri->path eq '/api/storage/volumes' && $NOW - $T0 < 12) {
        $NOW += 0.05;
        return answer($req, 200, { records => [] });
    }
    return ontap(@_);
};
$err = undo({ %$job }, $timed_out);
ok($vol{vm_100_disk_1}, 'ONTAP lists the volume too late to delete it: left');
is_deeply([map { $_->{method} } grep { $_->{method} ne 'GET' } @log], [],
    '... nothing sent that could not finish');
like(join('', @w), qr/^\Qstorage 'store': volume 'vm_100_disk_1' may still appear on ONTAP,\E
    .*\QONTAP made it, but did not show it in time to be deleted\E/mx, '... said')
    or diag(join('', @w));

# a reply lost before ONTAP made the volume: not found, said
%vol = ();
$handler = \&ontap;
$err = undo(undef, "cannot reach ONTAP API at https://10.0.0.2 on POST /api/storage/volumes:"
    . " read timeout (the request may still have reached ONTAP: check whether it took effect"
    . " before retrying)\n");
like(join('', @w), qr/^\Qstorage 'store': volume 'vm_100_disk_1' may still appear on ONTAP,\E
    .*\Q(its answer was lost)\E.*\Q'pvesm free store:vm-100-disk-1'\E/mx,
    'a reply lost, the volume not there: said, with how to remove it');

# a reply lost after ONTAP made the volume (no UUID known): found, holding no
# namespace, which is looked at in the rollback's time (the allocation's own
# is over), and deleted
%vol = (vm_100_disk_1 => { uuid => 'vol-9' });
$handler = \&ontap;
$err = undo(undef, "cannot reach ONTAP API at https://10.0.0.2 on POST /api/storage/volumes:"
    . " read timeout (the request may still have reached ONTAP: check whether it took effect"
    . " before retrying)\n");
is($err, '', 'a reply lost, ONTAP made the volume: the rollback goes on') or diag($err);
ok(!$vol{vm_100_disk_1}, '... the volume deleted')
    or diag(join("\n", map { "$_->{at} $_->{method} $_->{path}?$_->{query}" } @log));
ok(scalar(grep { $_->{path} eq '/api/storage/namespaces' } @log), '... once shown to be empty');
is(join('', @w), '', '... nothing to report') or diag(join('', @w));

# an abort of the task while the job is followed: the volume looked for once,
# deleted, then the abort
%vol = (vm_100_disk_1 => { uuid => 'vol-1' });
$handler = sub {
    my ($req, $uri) = @_;
    die "received interrupt\n" if $uri->path =~ m{^/api/cluster/jobs/};
    return ontap(@_);
};
$err = undo({ %$job }, $timed_out);
is($err, "received interrupt\n", 'an abort while the job is followed: the abort, after the teardown');
ok(!$vol{vm_100_disk_1}, '... the volume there deleted');
is(scalar(grep { $_->{method} eq 'GET' && $_->{path} eq '/api/storage/volumes' } @log), 2,
    '... looked for once (and once to check it is gone)')
    or diag(join("\n", map { "$_->{at} $_->{method} $_->{path}?$_->{query}" } @log));
%vol = ();
$err = undo({ %$job }, $timed_out);
is($err, "received interrupt\n", '... the abort, the volume not there');
is(scalar(grep { $_->{method} eq 'GET' && $_->{path} eq '/api/storage/volumes' } @log), 1,
    '... looked for once only');
ok($NOW - $T0 < 2, '... at once') or diag($NOW - $T0);

# a create that could not connect never reached ONTAP: nothing done
$handler = sub { die "nothing is to be sent\n" };
$err = undo(undef, "cannot reach ONTAP API at https://10.0.0.2 on POST /api/storage/volumes:"
    . " Can't connect to 10.0.0.2:443 (Connection refused)\n");
is(scalar(@log), 0, 'a create that could not connect: nothing sent');
is(join('', @w), '', '... nothing said');
is($NOW - $T0, 0, '... no time spent');

# -- the client keeps the job of a create the wait gave up on -------------------------

for my $call (['create_volume', sub { $api->create_volume('vm_100_disk_1', 1 << 30, job => $_[0]) }],
    ['clone_volume', sub { $api->clone_volume('vm_100_disk_1', 'base_900_disk_0', 'pve_base', $_[0]) }])
{
    my ($what, $code) = @$call;
    reset_clock();
    $handler = sub {
        my ($req, $uri) = @_;
        $NOW += 1;
        return answer($req, 202, { job => { uuid => 'j-7' } }) if $req->method eq 'POST';
        return answer($req, 200, { state => 'running' });
    };
    my $kept;
    $err = eval {
        PVE::Storage::OntapNvmeTcp::Api::lock_budget(20, sub { $code->(\$kept) });
        '';
    } // $@;
    like($err, qr/^ONTAP job j-7 timed out: still 'running'/,
        "$what: its job not over when the budget is: fails");
    is_deeply($kept, { uuid => 'j-7', method => 'POST', path => '/storage/volumes' },
        '... the job kept for the caller to follow');
}

# -- the late DELETE ------------------------------------------------------------------

# its job not over, or its answer not come: the volume brought back online with
# the time it kept
for my $case ('job', 'read timeout') {
    reset_clock();
    %vol = (v => { uuid => 'v-1' });
    my $n = 0;
    $handler = sub {
        my ($req, $uri, $timeout) = @_;
        $n++;
        if ($n == 1) {
            $NOW += 3;    # a slow offline PATCH
            return ontap(@_);
        }
        if ($req->method eq 'DELETE') {
            if ($case eq 'job') {
                my ($rt) = $uri->query =~ /return_timeout=([0-9]+)/;
                $NOW += $rt;
                return answer($req, 202, { job => { uuid => 'j-1' } });
            }
            $NOW += $timeout;
            return internal($req, 'read timeout');
        }
        if ($uri->path =~ m{/cluster/jobs/}) {
            $NOW += 0.2;
            return answer($req, 200, { state => 'running' });
        }
        return ontap(@_);
    };
    $err = eval {
        PVE::Storage::OntapNvmeTcp::Api::lock_budget(18, sub { $api->delete_volume('v-1', 1) });
        '';
    } // $@;
    ok($err, "late DELETE, $case: fails");
    my @patches = grep { $_->{method} eq 'PATCH' } @log;
    is(scalar(@patches), 2, '... the PATCH that brings the volume back online sent');
    is($api->delete_left_state(), 'online', '... the volume back online')
        or diag(join("\n", map { "$_->{at} $_->{method} $_->{path}?$_->{query}" } @log));
}

# an ONTAP before 9.12: the delete without 'force' goes late too
reset_clock();
%vol = (v => { uuid => 'v-1' });
my $api2 = PVE::Storage::OntapNvmeTcp::Api->new(
    mgmt_ip => '10.0.0.9', username => 'pve', password => 'pw', vserver => 'svm1',
);
my $first = 1;
$handler = sub {
    my ($req, $uri) = @_;
    if ($req->method eq 'PATCH' && $first) {
        $first = 0;
        $NOW += 3;
    }
    return answer($req, 400, { error => { message => 'Unexpected argument "force".',
        code => '262179', target => 'force' } })
        if $req->method eq 'DELETE' && ($uri->query // '') =~ /force=true/;
    return ontap(@_);
};
$err = eval {
    PVE::Storage::OntapNvmeTcp::Api::lock_budget(18, sub { $api2->delete_volume('v-1', 1) });
    '';
} // $@;
is($err, '', 'ONTAP before 9.12, a late DELETE: deleted without \'force\'') or diag($err);
ok(!$vol{v}, '... the volume gone');
like(join('', @w), qr/does not know the 'force' argument/, '... the missing argument said');

# an ONTAP before 9.12 slow to refuse 'force', the DELETE with it sent with a
# write's usual margin: the delete without it, which that margin no longer
# lets out, goes late
reset_clock();
%vol = (v => { uuid => 'v-1' });
my $api3 = PVE::Storage::OntapNvmeTcp::Api->new(
    mgmt_ip => '10.0.0.10', username => 'pve', password => 'pw', vserver => 'svm1',
);
$first = 1;
$handler = sub {
    my ($req, $uri) = @_;
    if ($req->method eq 'PATCH' && $first) {
        $first = 0;
        $NOW += 2;
    }
    if ($req->method eq 'DELETE' && ($uri->query // '') =~ /force=true/) {
        $NOW += 1;
        return answer($req, 400, { error => { message => 'Unexpected argument "force".',
            code => '262179', target => 'force' } });
    }
    return ontap(@_);
};
$err = eval {
    PVE::Storage::OntapNvmeTcp::Api::lock_budget(18, sub { $api3->delete_volume('v-1', 1) });
    '';
} // $@;
is($err, '', 'ONTAP before 9.12, slow to refuse \'force\': deleted without it') or diag($err);
ok(!$vol{v}, '... the volume gone');
is_deeply([map { $_->{query} =~ /force=true/ ? 'force' : 'plain' }
    grep { $_->{method} eq 'DELETE' } @log], [qw(force plain)],
    '... the DELETE with \'force\', then the one without')
    or diag(join("\n", map { "$_->{at} $_->{method} $_->{path}?$_->{query}" } @log));

# -- an abort of the task ----------------------------------------------------------------

# before the create's POST went out (here in the aggregate lookup of an
# encrypted volume): no write of it left open, nothing to roll back, and
# nothing said
reset_clock();
%vol = ();
my $api4 = PVE::Storage::OntapNvmeTcp::Api->new(
    mgmt_ip => '10.0.0.3', username => 'pve', password => 'pw', vserver => 'svm1',
);
$handler = sub {
    my ($req, $uri) = @_;
    die "received interrupt\n" if $uri->path eq '/api/storage/aggregates';
    die "POST sent\n" if $req->method eq 'POST';
    return ontap(@_);
};
my ($kept, $before) = (undef, $api4->unsettled_writes());
eval {
    $api4->create_volume('vm_100_disk_1', 1 << 30, aggregate => 'aggr1', encryption => 1,
        job => \$kept);
};
my $cerr = $@;
is($cerr, "received interrupt\n", 'an abort before the create\'s POST: the abort');
is($api4->unsettled_writes(), $before, '... no write left open');
@log = ();
eval {
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_undo_volume_create(
        $api4, {}, 'store', 'vm_100_disk_1', 'vm-100-disk-1', $NOW, $kept, $cerr,
        $api4->unsettled_writes() > $before, 1, { mark => $MARK },
    );
};
is(scalar(@log), 0, '... nothing looked up');
is(join('', @w), '', '... nothing said');

# while the POST's answer was awaited (10 s into the allocation): that write is
# left open; the rollback looks for the volume once, as PVE kills a stopped
# task 5 s later, says at once that it may still appear, then the abort
reset_clock();
$handler = sub {
    my ($req, $uri) = @_;
    $NOW += 10, die "received interrupt\n" if $req->method eq 'POST';
    return ontap(@_);
};
($kept, $before) = (undef, $api4->unsettled_writes());
my $t_create = $NOW;
eval { $api4->create_volume('vm_100_disk_1', 1 << 30, job => \$kept) };
$cerr = $@;
ok($api4->unsettled_writes() > $before, 'an abort while the POST was awaited: that write open');
my $t_stop = $NOW;
@log = ();
eval {
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_undo_volume_create(
        $api4, {}, 'store', 'vm_100_disk_1', 'vm-100-disk-1', $t_create, $kept, $cerr,
        $api4->unsettled_writes() > $before, 1, { mark => $MARK },
    );
};
is($@, "received interrupt\n", '... the rollback ends with the abort');
is(scalar(grep { $_->{method} eq 'GET' && $_->{path} eq '/api/storage/volumes' } @log), 1,
    '... the volume looked for once');
like(join('', @w), qr/may still appear on ONTAP.*\Q(the task was stopped meanwhile)\E/,
    '... and, not found, said to maybe appear still');
ok($NOW - $t_stop < 2, '... at once') or diag($NOW - $t_stop);

# -- what a lookup that fails is said to be ------------------------------------------------

# lookups that answer, the last one failing: the volume not found, said so
%vol = ();
my $looked = 0;
$handler = sub {
    my ($req, $uri) = @_;
    if ($req->method eq 'GET' && $uri->path eq '/api/storage/volumes' && ++$looked >= 3) {
        $NOW += 1;
        return internal($req, 'read timeout');
    }
    return ontap(@_);
};
$err = undo(undef, "cannot reach ONTAP API at https://10.0.0.2 on POST /api/storage/volumes:"
    . " read timeout (the request may still have reached ONTAP: check whether it took effect"
    . " before retrying)\n");
like(join('', @w), qr/\Qits create was given up on (its answer was lost), and the rollback did\E
    \Q not find it\E/x, 'a lookup failing after others answered: the volume said not found');

# none answering: said
$handler = sub {
    my ($req, $uri) = @_;
    if ($req->method eq 'GET' && $uri->path eq '/api/storage/volumes') {
        $NOW += 1;
        return internal($req, 'read timeout');
    }
    return ontap(@_);
};
$err = undo(undef, "cannot reach ONTAP API at https://10.0.0.2 on POST /api/storage/volumes:"
    . " read timeout (the request may still have reached ONTAP: check whether it took effect"
    . " before retrying)\n");
like(join('', @w), qr/\Qand the rollback could not look for it (cannot reach ONTAP API at\E/,
    '... no lookup answering: said, with why');

# ONTAP refusing the lookup (a role without the volumes): not made again, said
$handler = sub {
    my ($req, $uri) = @_;
    return answer($req, 403, { error => { message => 'not authorized for that command',
        code => '6' } })
        if $req->method eq 'GET' && $uri->path eq '/api/storage/volumes';
    return ontap(@_);
};
$err = undo(undef, "cannot reach ONTAP API at https://10.0.0.2 on POST /api/storage/volumes:"
    . " read timeout (the request may still have reached ONTAP: check whether it took effect"
    . " before retrying)\n");
is(scalar(grep { $_->{method} eq 'GET' && $_->{path} eq '/api/storage/volumes' } @log), 1,
    'a lookup ONTAP refuses: not made again');
like(join('', @w), qr/\Qand the rollback could not look for it (\E.*403/, '... said, with why');

# -- what tells a volume of the name from the create's ------------------------------------

# the follow timing out, its error naming the volume ONTAP is making (vol-1),
# the create's own error naming none: a volume of the name that is another
# (vol-2) is left alone
%vol = (vm_100_disk_1 => { uuid => 'vol-2' });
$handler = sub {
    my ($req, $uri) = @_;
    if ($uri->path =~ m{^/api/cluster/jobs/}) {
        $NOW += 0.05;
        return answer($req, 200,
            { state => 'running', description => 'POST /api/storage/volumes/vol-1' });
    }
    return ontap(@_);
};
$err = undo({ %$job }, "ONTAP job job-1 (POST /api/storage/volumes) could not be followed (no"
    . " time was left to poll it): ONTAP accepted the request and may still complete it; check"
    . " whether it took effect before retrying\n");
ok($vol{vm_100_disk_1}, 'the follow\'s error names another volume: the one of the name left alone');
like(join('', @w), qr/\Q(UUID vol-2, not vol-1): left alone\E/, '... said');

# the read of what a volume whose UUID is not known carries cut by an abort:
# left alone, with how to tell it and remove it, then the abort
%vol = (vm_100_disk_1 => { uuid => 'vol-9' });
$handler = sub {
    my ($req, $uri) = @_;
    die "received interrupt\n"
        if $uri->path eq '/api/storage/volumes' && ($uri->query // '') =~ /comment/;
    return ontap(@_);
};
$err = undo(undef, "cannot reach ONTAP API at https://10.0.0.2 on POST /api/storage/volumes:"
    . " read timeout (the request may still have reached ONTAP: check whether it took effect"
    . " before retrying)\n");
is($err, "received interrupt\n", 'an abort in the read of what the volume carries: the abort');
ok($vol{vm_100_disk_1}, '... the volume left alone');
like(join('', @w), qr/\Qand the rollback was stopped before it found it (the hourly check for\E
    \Q stranded objects reports it). If its comment on ONTAP is '$MARK' and it holds no\E
    \Q namespace, it is the create's: once ONTAP shows it, remove it with 'pvesm free\E
    \Q store:vm-100-disk-1'\E/x, '... said, with how');

# -- the mark of a volume whose UUID is not known: read in the look's time ----------------

# a reply lost (no UUID known), ONTAP listing the volume from $appear s into
# the rollback, its comment from the $from-th read of it on, every request
# taking $lat s and the offline PATCH all of its return_timeout: what the
# volume carries is read with it, by the look, which leaves the teardown its
# 10 s
my $lost_volume = "cannot reach ONTAP API at https://10.0.0.2 on POST /api/storage/volumes:"
    . " read timeout (the request may still have reached ONTAP: check whether it took effect"
    . " before retrying)\n";
sub marked_late {
    my ($appear, $from, $lat) = @_;

    %vol = ();
    my $reads = 0;
    $handler = sub {
        my ($req, $uri) = @_;
        my ($m, $p) = ($req->method, $uri->path);
        my %q = $uri->query_form;
        $NOW += $lat - 0.05;
        $vol{vm_100_disk_1} //= { uuid => 'vol-1', comment => undef }
            if $NOW - $T0 >= $appear && !grep { $_->{method} eq 'DELETE' } @log;
        if ($m eq 'GET' && $p eq '/api/storage/volumes' && $vol{ $q{name} // '' }) {
            $vol{vm_100_disk_1}{comment} = $MARK
                if ($q{fields} // '') =~ /comment/ && ++$reads >= $from;
        }
        if ($req->method eq 'PATCH' && decode_json($req->content)->{state} eq 'offline') {
            my ($rt) = ($uri->query // '') =~ /return_timeout=([0-9]+)/;
            $NOW += $rt // 0;
        }
        return ontap(@_);
    };

    return undo(undef, $lost_volume);
}

$err = marked_late(8.5, 1, 0.25);
is($err, '', 'a reply lost, the volume listed 8.5 s in with its mark: the rollback goes on');
ok(!$vol{vm_100_disk_1}, '... the volume deleted')
    or diag(join("\n", map { "$_->{at} $_->{method} $_->{path}?$_->{query}" } @log));
is(join('', @w), '', '... nothing to report') or diag(join('', @w));

$err = marked_late(8.5, 3, 0.25);
ok($vol{vm_100_disk_1}, 'the volume listed 8.5 s in, its comment from the third read on, past'
    . ' the look: left alone');
like(join('', @w), qr/\Q(whether it is the create's is not known: it carries no comment yet,\E
    \Q which the create's would): left alone\E/x, '... said');
ok(!grep({ $_->{method} ne 'GET' } @log), '... nothing sent to delete it')
    or diag(join("\n", map { "$_->{at} $_->{method} $_->{path}?$_->{query}" } @log));
ok(!grep({ $_->{at} > 10 } @log), '... nothing read past the look, which ends 10 s before the'
    . ' rollback') or diag(join("\n", map { "$_->{at} $_->{method} $_->{path}" } @log));

$err = marked_late(9.4, 1, 0.6);
is($err, '', 'the volume found by the look\'s last lookup, its mark read with it: the rollback'
    . ' goes on');
ok(!$vol{vm_100_disk_1}, '... the volume deleted')
    or diag(join("\n", map { "$_->{at} $_->{method} $_->{path}?$_->{query}" } @log));
ok($NOW - $T0 <= 20, '... within the rollback\'s 20 s') or diag($NOW - $T0);

# the job of an allocation's create over right after the rollback's last
# poll, ONTAP listing the volume from 8.2 s into the rollback, its namespace
# listing taking $ns_secs: with 4 s, the teardown has the time to look into
# the volume and delete it; with 6.7 s (an array that slow to list), its
# DELETE no longer fits in the time it keeps, and the volume is left, said
# (1.4-6 deleted it without looking inside, see _teardown_volume)
for my $c ([4, 1], [6.7, 0]) {
    my ($ns_secs, $deleted) = @$c;
    %vol = ();
    my $appeared = 0;
    $handler = sub {
        my ($req, $uri, $timeout) = @_;
        my ($m, $p) = ($req->method, $uri->path);
        if (!$appeared && $NOW - $T0 >= 8.2) {
            $vol{vm_100_disk_1} = { uuid => 'vol-1' };
            $appeared = 1;
        }
        if ($p =~ m{^/api/cluster/jobs/}) {
            $NOW += 0.05;
            return answer($req, 200, { state => 'running' });
        }
        if ($m eq 'GET' && $p eq '/api/storage/namespaces') {
            if ($ns_secs > $timeout) {
                $NOW += $timeout;
                return internal($req, 'read timeout');
            }
            $NOW += $ns_secs;
            return answer($req, 200, { records => [] });
        }
        return ontap(@_);
    };
    $err = undo({ %$job }, $timed_out);
    if ($deleted) {
        ok(!$vol{vm_100_disk_1}, "the volume found at the look's end, its namespace listing of"
            . " $ns_secs s: deleted")
            or diag(join("\n", map { "$_->{at} $_->{method} $_->{path}?$_->{query}" } @log));
    }
    else {
        ok($vol{vm_100_disk_1}, "the volume found at the look's end, its namespace listing of"
            . " $ns_secs s: left");
        like(join('', @w), qr/^\Qrollback of volume 'vm_100_disk_1' incomplete - it still exists\E
            \Q on ONTAP and must be cleaned up manually\E$/mx, '... said')
            or diag(join('', @w));
    }
    ok($NOW - $T0 <= 20, '... within the rollback\'s 20 s') or diag($NOW - $T0);
}

# -- the teardown of the volume ONTAP made -----------------------------------------------

# the create's job over while followed, on an array whose offline PATCH takes
# all of its return_timeout: the DELETE keeps a write's minimum, the volume
# goes
%vol = ();
$polls = 0;
$handler = sub {
    my ($req, $uri) = @_;
    if ($uri->path =~ m{^/api/cluster/jobs/}) {
        $NOW += 0.05;
        return answer($req, 200, { state => 'running' }) if ++$polls < 3;
        $vol{vm_100_disk_1} //= { uuid => 'vol-1' };
        return answer($req, 200, { state => 'success' });
    }
    if ($req->method eq 'PATCH' && decode_json($req->content)->{state} eq 'offline') {
        my ($rt) = ($uri->query // '') =~ /return_timeout=([0-9]+)/;
        $NOW += $rt // 0;
    }
    return ontap(@_);
};
$err = undo({ %$job }, $timed_out);
is($err, '', 'an offline PATCH held for all of its time: the rollback goes on') or diag($err);
ok(!$vol{vm_100_disk_1}, '... the volume deleted')
    or diag(join("\n", map { "$_->{at} $_->{method} $_->{path}?$_->{query}" } @log));
is(join('', @w), '', '... nothing to report');
ok($NOW - $T0 <= 20, '... within the rollback\'s 20 s') or diag($NOW - $T0);
my ($offline) = grep { $_->{method} eq 'PATCH' } @log;
ok($offline && $offline->{query} =~ /return_timeout=([0-9]+)/ && $1 >= 5,
    '... the offline PATCH given time of its own') or diag(explain($offline));

# the job over 6 s into the rollback, ONTAP listing the volume from 8 s in, its
# offline PATCH held for all of its time, every request taking 0.25 s: the
# volume found while the teardown keeps its time, its PATCH bounded, deleted;
# an allocation's volume is empty: a namespace inside, another's, looked for once
%vol = ();
my $listed = 0;
$handler = sub {
    my ($req, $uri) = @_;
    $NOW += 0.25;
    if ($uri->path =~ m{^/api/cluster/jobs/}) {
        return answer($req, 200, { state => $NOW - $T0 < 6 ? 'running' : 'success',
            description => 'POST /api/storage/volumes/vol-1' });
    }
    $vol{vm_100_disk_1} = { uuid => 'vol-1' } if $NOW - $T0 >= 8 && !$listed++;
    if ($req->method eq 'PATCH' && decode_json($req->content)->{state} eq 'offline') {
        my ($rt) = ($uri->query // '') =~ /return_timeout=([0-9]+)/;
        $NOW += $rt // 0;
    }
    return ontap(@_);
};
$err = undo({ %$job }, $timed_out);
is($err, '', 'listed 2 s after its job ended, a slow offline PATCH: the rollback goes on')
    or diag($err);
ok(!$vol{vm_100_disk_1}, '... the volume deleted')
    or diag(join("\n", map { "$_->{at} $_->{method} $_->{path}?$_->{query}" } @log));
is(join('', @w), '', '... nothing to report') or diag(join('', @w));
($offline) = grep { $_->{method} eq 'PATCH' } @log;
ok($offline && $offline->{at} >= 8 && $offline->{query} =~ /return_timeout=([0-9]+)/ && $1 < 8,
    '... found late, its offline PATCH bounded') or diag(explain($offline));
is(scalar(grep { $_->{path} eq '/api/storage/namespaces' } @log), 1,
    '... a namespace inside looked for once, right before');

# the same for a linked clone, whose FlexClone holds a namespace: deleted
# first, then the volume
%vol = ();
my %clone_ns;
$handler = sub {
    my ($req, $uri) = @_;
    my ($m, $p) = ($req->method, $uri->path);
    my %q = $uri->query_form;
    $NOW += 0.25;
    if ($p =~ m{^/api/cluster/jobs/}) {
        return answer($req, 200, { state => $NOW - $T0 < 6 ? 'running' : 'success',
            description => 'POST /api/storage/volumes/vol-1' });
    }
    if ($NOW - $T0 >= 8 && !$vol{vm_100_disk_1} && !%clone_ns && !grep { $_->{method} eq 'DELETE' } @log) {
        $vol{vm_100_disk_1} = { uuid => 'vol-1' };
        $clone_ns{'ns-1'} = '/vol/vm_100_disk_1/vm_900_disk_0';
    }
    if ($m eq 'GET' && $p eq '/api/storage/namespaces') {
        my $pat = $q{name} // '';
        my @r = grep { my $n = $clone_ns{$_}; $pat =~ /\*\z/
            ? index($n, substr($pat, 0, -1)) == 0 : $n eq $pat } keys %clone_ns;
        return answer($req, 200, { records => [map { { uuid => $_, name => $clone_ns{$_} } } @r] });
    }
    return answer($req, 200, { records => [] })
        if $m eq 'GET' && $p eq '/api/protocols/nvme/subsystem-maps';
    if ($m eq 'DELETE' && $p =~ m{^/api/storage/namespaces/(.+)$}) {
        delete $clone_ns{$1};
        return answer($req, 200, {});
    }
    return ontap(@_);
};
reset_clock();
{
    my $started = $NOW - 38;
    local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END = $started + 38;
    eval {
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_undo_volume_create(
            $api, {}, 'store', 'vm_100_disk_1', 'vm-100-disk-1', $started, { %$job },
            $timed_out, 1, 0, { mark => $MARK },
        );
    };
    $err = $@;
}
is($err, '', 'a linked clone listed 2 s after its job ended: the rollback goes on') or diag($err);
ok(!$vol{vm_100_disk_1} && !%clone_ns, '... the FlexClone deleted, its namespace too')
    or diag(join("\n", map { "$_->{at} $_->{method} $_->{path}?$_->{query}" } @log));
my @dels = map { $_->{path} } grep { $_->{method} eq 'DELETE' } @log;
like($dels[0] // '', qr{^/api/storage/namespaces/}, '... the namespace first');
is(join('', @w), '', '... nothing to report') or diag(join('', @w));

# -- end to end: an allocation whose create ONTAP finishes during its rollback -----------

# alloc_image on the real client, with the time budgets as they are on a node:
# ONTAP holds the create's POST for its return_timeout (23 s), and its job is
# not over at the end of the allocation's 38 s (the client gives up at 33 s,
# its next poll due too late); ONTAP makes the volume at 40 s, 7 s into the
# rollback, which finds it, holding no namespace, and deletes it
{
    my $e2e = PVE::Storage::OntapNvmeTcp::Api->new(
        mgmt_ip => '10.0.0.20', username => 'pve', password => 'pw', vserver => 'svm1',
    );
    my $scfg = {
        type => 'ontapnvme', mgmt_ip => '10.0.0.20', vserver => 'svm1', subsystem => 'pve',
        storage_prefix => 'p1_',
    };
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $e2e };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::find_free_diskname = sub { 'vm-100-disk-1' };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom = sub { };
    use warnings 'redefine';

    # ONTAP makes the volume 7 s after the allocation gave up (at 33 s), and,
    # as the lab saw, 12 s after; or 8, 10 and 14 s after
    our ($made_once, $posted);    # the comment the create's POST gave
    for my $done_at (40, 45, 41, 43, 47) {
        my $after = $done_at - 33;
        reset_clock();
        %vol = ();
        $made_once = 0;
        $posted = undef;
        $handler = sub {
            my ($req, $uri) = @_;
            my ($m, $p) = ($req->method, $uri->path);
            my $made = $NOW - $T0 >= $done_at;
            $vol{p1_vm_100_disk_1} = { uuid => 'vol-c', comment => $posted }
                if $made && !$made_once++;
            if ($m eq 'POST' && $p eq '/api/storage/volumes') {
                $posted = decode_json($req->content)->{comment};
                my ($rt) = ($uri->query // '') =~ /return_timeout=([0-9]+)/;
                $NOW += $rt // 0;
                return answer($req, 202, { job => { uuid => 'j-c' } });
            }
            if ($p eq '/api/cluster/jobs/j-c') {
                $NOW += 0.05;
                my $desc = 'POST /api/storage/volumes/vol-c';
                return answer($req, 200,
                    { state => $made ? 'success' : 'running', description => $desc });
            }
            return ontap(@_);
        };
        my $r = eval {
            PVE::Storage::Custom::OntapNvmeTcpPlugin->alloc_image('store', $scfg, 100, 'raw',
                undef, 1024 * 1024);
        };
        $err = $@;
        like($err, qr/^ONTAP job j-c \(POST \/api\/storage\/volumes\/vol-c\) timed out: still/,
            "an allocation whose create ONTAP finishes $after s after it gave up: fails with the"
            . " job's words") or diag($err);
        like($err, qr/\(ONTAP made the volume after all; it is deleted\)\n\z/,
            '... the volume ONTAP made during the rollback said deleted');
        like($posted // '', qr/\Apve-storage-ontap-nvmetcp create [0-9a-f]{16}\z/,
            '... the create gave its volume a mark');
        ok($made_once && !$vol{p1_vm_100_disk_1}, '... and deleted')
            or diag(join("\n", map { "$_->{at} $_->{method} $_->{path}?$_->{query}" } @log));
        is(join('', @w), '', '... nothing to report') or diag(join('', @w));
        ok($NOW - $T0 <= 58, '... within the allocation\'s 38 s and the rollback\'s 20 s')
            or diag($NOW - $T0);
        is(scalar(grep { $_->{path} eq '/api/storage/namespaces' } @log), 1,
            '... an empty volume: a namespace inside looked for once');
        my @at = map { $_->{at} } grep { $_->{path} =~ m{/cluster/jobs/} && $_->{at} > 34 } @log;
        my @gaps = map { $at[$_] - $at[$_ - 1] } 1 .. $#at;
        ok(!grep({ $_ > 2.2 } @gaps), '... its job polled every 2 s at most in the rollback')
            or diag("@at");
    }

    # the same for a linked clone, whose FlexClone holds the base's namespace
    # (named after the base's, unmapped), which the teardown deletes first
    reset_clock();
    %vol = (p1_base_900_disk_0 => { uuid => 'vol-base' });
    $made_once = 0;
    $posted = undef;
    my %ns;    # volume name => namespace uuid
    $handler = sub {
        my ($req, $uri) = @_;
        my ($m, $p) = ($req->method, $uri->path);
        my %q = $uri->query_form;
        my $made = $NOW - $T0 >= 40;
        if ($made && !$made_once++) {
            $vol{p1_vm_100_disk_1} = { uuid => 'vol-c', comment => $posted };
            $ns{p1_vm_100_disk_1} = 'ns-c';
        }
        if ($m eq 'GET' && $p eq '/api/storage/volumes/vol-base/snapshots') {
            $NOW += 0.05;
            return answer($req, 200, { records => [{ uuid => 's-1', name => 'pve_base' }] });
        }
        if ($m eq 'POST' && $p eq '/api/storage/volumes') {
            $posted = decode_json($req->content)->{comment};
            my ($rt) = ($uri->query // '') =~ /return_timeout=([0-9]+)/;
            $NOW += $rt // 0;
            return answer($req, 202, { job => { uuid => 'j-k' } });
        }
        if ($p eq '/api/cluster/jobs/j-k') {
            $NOW += 0.05;
            return answer($req, 200, { state => $made ? 'success' : 'running',
                description => 'POST /api/storage/volumes/vol-c' });
        }
        if ($m eq 'GET' && $p eq '/api/storage/namespaces') {
            $NOW += 0.05;
            my ($v) = ($q{name} // '') =~ m{\A/vol/([^/]+)/\*\z};
            return answer($req, 200, { records => defined($v) && $ns{$v}
                ? [{ uuid => $ns{$v}, name => "/vol/$v/p1_vm_900_disk_0" }] : [] });
        }
        if ($m eq 'GET' && $p eq '/api/protocols/nvme/subsystem-maps') {
            $NOW += 0.05;
            return answer($req, 200, { records => [] });
        }
        if ($m eq 'DELETE' && $p =~ m{\A/api/storage/namespaces/(.+)\z}) {
            my $uuid = $1;
            $NOW += 0.05;
            delete @ns{ grep { $ns{$_} eq $uuid } keys %ns };
            return answer($req, 200, {});
        }
        return ontap(@_);
    };
    my $r = eval {
        PVE::Storage::Custom::OntapNvmeTcpPlugin->clone_image($scfg, 'store', 'base-900-disk-0',
            100);
    };
    $err = $@;
    like($err, qr/^ONTAP job j-k \(POST \/api\/storage\/volumes\/vol-c\) timed out: still 'running'/,
        'a linked clone whose job outlives its time: fails with the job\'s words')
        or diag($err);
    like($err, qr/\(ONTAP made the volume after all; it is deleted\)\n\z/,
        '... the FlexClone ONTAP made during the rollback said deleted');
    like($posted // '', qr/\Apve-storage-ontap-nvmetcp create [0-9a-f]{16}\z/,
        '... the create gave its FlexClone a mark');
    ok(!$vol{p1_vm_100_disk_1} && !$ns{p1_vm_100_disk_1}, '... and deleted, its namespace first')
        or diag(join("\n", map { "$_->{at} $_->{method} $_->{path}?$_->{query}" } @log));
    ok($vol{p1_base_900_disk_0}, '... the base left as it was');
    is(join('', @w), '', '... nothing to report') or diag(join('', @w));
}

done_testing();
