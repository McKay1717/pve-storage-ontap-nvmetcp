#!/usr/bin/perl

# on_delete_hook: an unreachable ONTAP still lets a dead storage be removed,
# but an ONTAP that answers and refuses the volume listing, fails it with a
# server error or is too busy, or a listing that does not finish within its
# time budget under PVE's lock, must not cost the storage its credentials;
# only a refusal blames the account. PVE's rollback of a failed 'pvesm add' (storage not
# in storage.cfg) always drops the secrets it just saved. Needs PVE::Storage;
# nothing touches ONTAP or /etc/pve.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use Test::More;

BEGIN {
    eval {
        require PVE::Storage;
        require PVE::Storage::Custom::OntapNvmeTcpPlugin;
        1;
    } or plan skip_all => 'needs PVE::Storage and the PVE modules it loads (a PVE node)';
}

use NoPmxcfs;

my $class = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $storeid = 'ontaptest';
my $scfg = { type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1' };

# @list_seq: what the listings answer in turn before $list_result does
my ($list_result, @list_seq, $list_calls, @deleted, $cfg_ids, $budget_left, $pauses);

no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::list_images = sub {
    $list_calls++;
    # the time the REST calls of the listing have (see lock_budget)
    my $end = $PVE::Storage::OntapNvmeTcp::Api::LOCK_END;
    $budget_left = defined($end) ? $end - time() : undef;
    my $r = @list_seq ? shift(@list_seq) : $list_result;
    die $r if !ref($r);
    return $r;
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { $pauses++ };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_delete_secret = sub {
    push @deleted, $_[1];
};
local *PVE::Storage::config = sub {
    die "pmxcfs not available\n" if !defined($cfg_ids);
    return { ids => $cfg_ids };
};
use warnings 'redefine';

sub run_hook {
    my ($result, $ids) = @_;

    ($list_result, $list_calls, $cfg_ids, $pauses) = ($result, 0, $ids, 0);
    @deleted = ();
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    my $ok = eval { $class->on_delete_hook($storeid, $scfg); 1 };
    return ($ok ? undef : $@, join('', @warnings));
}

my $configured = { $storeid => $scfg };
my $http401 = "ONTAP API error (401) on GET /api/storage/namespaces at https://10.0.0.2:"
    . " not authorized for that command (code 6); ONTAP authentication failed for 'pve',"
    . " or ...\n";
my $unreachable = "cannot reach ONTAP API at https://10.0.0.2 on GET"
    . " /api/storage/namespaces: Can't connect to 10.0.0.2:443 (Connection refused)\n";

my ($err, $warn) = run_hook($http401, $configured);
like($err, qr/^cannot remove storage 'ontaptest': ONTAP answered but refused/,
    'HTTP refusal: removal refused');
like($err, qr/\(ONTAP API error \(401\) on GET \/api\/storage\/namespaces/,
    'HTTP refusal: ONTAP error quoted');
like($err, qr{/etc/pve/storage\.cfg.*/etc/pve/priv/storage/ontaptest\.\{pw,dhchap,dhchapc,tlspsk\}},
    'HTTP refusal: says how to remove by hand');
is(scalar(@deleted), 0, 'HTTP refusal: secrets kept');

# a server error (takeover, overloaded gateway): refused too, the account not
# blamed
my $http503 = "ONTAP API error (503) on GET /api/storage/namespaces at https://10.0.0.2:"
    . " Service Unavailable\n";
($err) = run_hook($http503, $configured);
like($err, qr/^\Qcannot remove storage 'ontaptest': ONTAP answered the volume listing with a\E
    \Q server error, or as too busy to take it, so it is unknown whether disks remain on\E
    \Q ONTAP (ONTAP API error (503)\E.*\Q). Retry once its API answers normally again\E/x,
    'server error: removal refused, retry later');
unlike($err, qr/Fix the account/, '... the account not blamed');
like($err, qr{/etc/pve/storage\.cfg.*/etc/pve/priv/storage/ontaptest\.\{pw,dhchap,dhchapc,tlspsk\}},
    '... says how to remove by hand');
is(scalar(@deleted), 0, '... secrets kept');

# too busy (429): the same, ONTAP is there
($err) = run_hook("ONTAP API error (429) on GET /api/storage/namespaces at https://10.0.0.2:"
    . " busy (code 262160); ONTAP takes no more requests for now: ...\n", $configured);
like($err, qr/^\Qcannot remove storage 'ontaptest': ONTAP answered the volume listing with a\E
    \Q server error, or as too busy to take it, so it is unknown whether disks remain\E/x,
    'too busy (429): removal refused, retry later');
unlike($err, qr/Fix the account/, '... the account not blamed');
is(scalar(@deleted), 0, '... secrets kept');

# the listing runs under PVE's lock on storage.cfg (pmxcfs aborts its code
# after 60 s): it has 40 s, and one that ran out of them, or that the lock's
# alarm cut, refuses the removal
($err) = run_hook([], $configured);
ok(defined($budget_left) && $budget_left > 35 && $budget_left <= 40,
    'the listing has a time budget of 40 s') or diag($budget_left);
for my $c (
    ["ONTAP time budget exhausted, GET /api/storage/namespaces not sent\n", 'budget spent'],
    ["'file-storage_cfg'-locked command timed out - aborting\n", 'lock alarm'],
    ["cannot reach ONTAP API at https://10.0.0.2 on GET /api/storage/namespaces:"
        . " 'file-storage_cfg'-locked command timed out - aborting\n", 'lock alarm in LWP'],
) {
    ($err) = run_hook($c->[0], $configured);
    like($err, qr/^\Qcannot remove storage 'ontaptest': ONTAP did not finish the volume\E
        \Q listing in time, so it is unknown whether disks remain on ONTAP\E/x,
        "$c->[1]: removal refused");
    is(scalar(@deleted), 0, "... secrets kept ($c->[1])");
}

($err, $warn) = run_hook($unreachable, $configured);
ok(!defined($err), 'unreachable: removal allowed');
like($warn, qr/cannot verify storage 'ontaptest' is empty, removing it anyway: cannot reach/,
    'unreachable: warning');
is_deeply(\@deleted, [qw(pw dhchap dhchapc tlspsk)], 'unreachable: secrets dropped');
is($list_calls, 2, '... after asking again');
is($pauses, 1, '... a second later');

# a connection refused once (a LIF moving): the second listing decides
@list_seq = ($unreachable);
($err) = run_hook([{ volid => "$storeid:vm-100-disk-0" }], $configured);
like($err, qr/still has 1 volume/, 'unreachable once, then volumes: refused');
is(scalar(@deleted), 0, '... secrets kept');

# a connection opened, then no (whole) answer in time: ONTAP is there, refused
# (a slow listing ends in a read timeout once the budget cuts its wait)
for my $c (
    [': read timeout at /usr/share/perl5/Net/HTTP/Methods.pm line 274.', 'read timeout'],
    [': Server closed connection without sending any data back', 'connection closed'],
    [': connection lost while reading the reply: read failed', 'reply cut off'],
) {
    ($err) = run_hook("cannot reach ONTAP API at https://10.0.0.2 on GET"
        . " /api/storage/namespaces$c->[0]\n", $configured);
    like($err, qr/^\Qcannot remove storage 'ontaptest': ONTAP did not finish the volume\E
        \Q listing in time\E/x, "$c->[1]: removal refused");
    is(scalar(@deleted), 0, "... secrets kept ($c->[1])");
    is($list_calls, 1, "... not asked again ($c->[1])");
}

($err) = run_hook("password file not found for storage 'ontaptest'.\n", $configured);
ok(!defined($err), 'client not buildable: removal allowed as before');

($err) = run_hook([], $configured);
ok(!defined($err) && @deleted == 4, 'empty storage: removed');

($err) = run_hook([{ volid => "$storeid:vm-100-disk-0" }], $configured);
like($err, qr/still has 1 volume/, 'volumes left: refused');
is(scalar(@deleted), 0, 'volumes left: secrets kept');

($err) = run_hook($http401, {});
ok(!defined($err), 'add rollback: never refused');
is($list_calls, 0, 'add rollback: ONTAP not asked');
is(scalar(@deleted), 4, 'add rollback: secrets dropped');

($err) = run_hook($http401, undef);
like($err, qr/^cannot remove storage/, 'storage.cfg unreadable: treated as configured');

# What the node kept in /run/ontapnvme for the storage goes with it: a
# storage added again under the same ID starts with its sweeps and warnings
# due. The files of another storage stay, also one whose ID begins alike.
my $run = $PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR;
my @mine = ($storeid, map { "$storeid\@$_" }
    qw(capacity prefix stranded path-10.0.0.11 path-fd00::11 reconcile-pending password-proof));
my @others = ('ontaptest2', 'ontaptest2@capacity', 'other@prefix', "x$storeid\@prefix");
sub run_files {
    opendir(my $dh, $run) or return [];
    return [sort grep { !/\A\.\.?\z/ } readdir($dh)];
}
sub put_run_files {
    mkdir($run);
    PVE::Tools::file_set_contents("$run/$_", "1\n") for @mine, @others;
}

put_run_files();
($err) = run_hook([{ volid => "$storeid:vm-100-disk-0" }], $configured);
like($err, qr/still has 1 volume/, 'volumes left: refused');
is_deeply(run_files(), [sort @mine, @others], '... the run files kept');

($err) = run_hook([], $configured);
ok(!defined($err), 'empty storage: removed') or diag($err);
is_deeply(run_files(), [sort @others], '... its run files with it, the others kept');

put_run_files();
($err) = run_hook($http401, {});
ok(!defined($err), 'add rollback: done');
is_deeply(run_files(), [sort @others], '... the run files of the storage that was not added too');

done_testing();
