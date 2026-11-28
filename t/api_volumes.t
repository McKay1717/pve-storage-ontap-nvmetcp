#!/usr/bin/perl

# The volume requests a disk's sizing depends on: the body create_volume
# POSTs (snapshot reserve, the volume's own policy, aggregate, guarantee,
# autosize ceiling, encryption, QoS, tiering), the fields get_volume_space
# and list_volume_snapshot_autodelete ask for and what they return, and
# snapshot_reserve_percent, which both the body and the plugin's FlexVol
# sizing use; and the fields get_volume_location asks for before a handoff's
# volume move. The plugin tests' in-memory ONTAP (t/lib/FakeOntap.pm) stands
# in for these requests, so they are checked here. LWP is replaced by canned
# responses, nothing goes on the network.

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
    mgmt_ip => '10.0.0.2', username => 'pve', password => 'pw', vserver => 'svm1',
);

sub last_query { return $requests[-1]->uri->path_query }

# -- the snapshot reserve of a new volume ------------------------------------

my $pct = \&PVE::Storage::OntapNvmeTcp::Api::snapshot_reserve_percent;
for my $c (
    [[], 0, 'nothing said: none'],
    [[snapshot_policy => 'none'], 0, 'no policy: none'],
    [[snapshot_policy => 'default'], 5, 'a policy of its own, schedule not said: 5 %'],
    [[schedule_active => 1, snapshot_policy => 'none'], 5,
        'a schedule (the CG\'s), the volume without one: 5 %'],
    [[schedule_active => 0, snapshot_policy => 'default'], 0,
        'no schedule, whatever the volume\'s policy: none'],
    [[snapshot_reserve => 20, schedule_active => 0], 20, 'snapshot_reserve set: it'],
    [[snapshot_reserve => 0, schedule_active => 1], 0, '... 0 included'],
    [[snapshot_reserve => '12.7'], 12, '... in whole percent'],
) {
    my ($opts, $want, $what) = @$c;
    is($pct->(@$opts), $want, "reserve: $what");
}

# -- create_volume ----------------------------------------------------------

my $GiB = 1024 * 1024 * 1024;

# the body of a create_volume call with %opts
sub created {
    my (%opts) = @_;

    @replies = (reply(201, {}));
    @requests = ();
    $api->create_volume('vm_100_disk_0', 2 * $GiB, %opts);
    is(scalar(@requests), 1, 'one request');
    my $req = $requests[0];
    is($req->method . ' ' . $req->uri->path, 'POST /api/storage/volumes', '... a volume POST');

    return decode_json($req->content);
}

# what the plugin passes for a disk of a storage with a snapshot policy (see
# its _vol_create_opts): the schedule is the CG's, the volume has none
my %disk = (
    aggregate            => 'aggr1',
    snapshot_policy      => 'none',
    schedule_active      => 1,
    encryption           => undef,
    space_reserve        => 'none',
    qos_policy           => undef,
    adaptive_qos_policy  => undef,
    snapshot_reserve     => undef,
    tiering_policy       => undef,
    autosize             => 1,
    autosize_max_percent => undef,
);
is_deeply(created(%disk), {
    name            => 'vm_100_disk_0',
    svm             => { name => 'svm1' },
    size            => 2 * $GiB,
    guarantee       => { type => 'none' },
    snapshot_policy => { name => 'none' },
    space           => { snapshot => { reserve_percent => 5 } },
    aggregates      => [{ name => 'aggr1' }],
    autosize        => { mode => 'grow', maximum => 6 * $GiB },
}, 'disk of a scheduled storage: 5 % reserve, no policy of its own, aggregate, 300 % ceiling');

my $body = created(%disk, schedule_active => 0);
is($body->{space}{snapshot}{reserve_percent}, 0, 'no schedule: no reserve');
is($body->{snapshot_policy}{name}, 'none', '... no policy');

$body = created(%disk, schedule_active => 0, snapshot_reserve => 20);
is($body->{space}{snapshot}{reserve_percent}, 20, 'snapshot_reserve 20: 20 %');

$body = created(snapshot_policy => 'default', schedule_active => 0);
is($body->{space}{snapshot}{reserve_percent}, 0, 'own policy, no schedule: no reserve');
is($body->{snapshot_policy}{name}, 'default', '... the policy sent');
ok(!exists($body->{aggregates}), '... no aggregate when none is set');
ok(!exists($body->{autosize}), '... nor an autosize without autosize');
ok(!exists($body->{encryption}), '... nor encryption when not configured');

$body = created(%disk, comment => 'pve-storage-ontap-nvmetcp create 0123456789abcdef');
is($body->{comment}, 'pve-storage-ontap-nvmetcp create 0123456789abcdef',
    'the mark of the create: the volume\'s comment');
ok(!exists(created(%disk)->{comment}), '... none without one');

# -- clone_volume: a linked clone carries its create's mark too -------------

@replies = (reply(201, {}));
@requests = ();
$api->clone_volume('p1_vm_100_disk_1', 'p1_base_900_disk_0', 'pve_base', undef,
    'pve-storage-ontap-nvmetcp create 0123456789abcdef');
is_deeply(decode_json($requests[0]->content), {
    name    => 'p1_vm_100_disk_1',
    svm     => { name => 'svm1' },
    clone   => { parent_volume => { name => 'p1_base_900_disk_0' }, is_flexclone => JSON::true,
        parent_snapshot => { name => 'pve_base' } },
    comment => 'pve-storage-ontap-nvmetcp create 0123456789abcdef',
}, 'a FlexClone POST: the base, its snapshot and the create\'s mark');
@replies = (reply(201, {}));
@requests = ();
$api->clone_volume('p1_vm_100_disk_1', 'p1_base_900_disk_0', 'pve_base');
ok(!exists(decode_json($requests[0]->content)->{comment}), '... no comment without one');

# -- get_volume_identity: what tells a volume from another of its name ------

@replies = (reply(200, {
    records => [{ uuid => 'u-1', name => 'p1_vm_100_disk_1',
        comment => 'pve-storage-ontap-nvmetcp create 0123456789abcdef' }],
    num_records => 1,
}));
is_deeply($api->get_volume_identity('p1_vm_100_disk_1'),
    { uuid => 'u-1', comment => 'pve-storage-ontap-nvmetcp create 0123456789abcdef' },
    'a volume\'s UUID and comment');
is(last_query(), '/api/storage/volumes?name=p1_vm_100_disk_1&svm.name=svm1'
    . '&fields=uuid,name,comment', '... asked for by its name, with the name');
@replies = (reply(200, { records => [{ uuid => 'u-2', name => 'p1_vm_100_disk_1' }],
    num_records => 1 }));
is_deeply($api->get_volume_identity('p1_vm_100_disk_1'),
    { uuid => 'u-2', comment => undef }, '... no comment: undef');
@replies = (reply(200, { records => [], num_records => 0 }));
is($api->get_volume_identity('p1_vm_100_disk_1'), undef, '... no volume of the name: undef');

# -- get_volume_identity_by_uuid: a volume's name and comment, by its UUID ---

@replies = (reply(200, { uuid => 'u-1', name => 'p1_vm_100_disk_1', comment => 'c' }));
is_deeply($api->get_volume_identity_by_uuid('u-1'),
    { uuid => 'u-1', name => 'p1_vm_100_disk_1', comment => 'c' }, 'a volume read by its UUID');
is(last_query(), '/api/storage/volumes/u-1?fields=uuid,name,comment', '... with its name and comment');
@replies = (reply(404, { error => { message => 'entry doesn\'t exist', code => '4' } }));
is($api->get_volume_identity_by_uuid('u-2'), undef, '... none of that UUID: undef');
@replies = (reply(500, { error => { message => 'internal', code => '1' } }));
eval { $api->get_volume_identity_by_uuid('u-3') };
like($@, qr/ONTAP API error \(500\)/, '... another failure: said');
my $n = scalar(@requests);
eval { $api->get_volume_identity_by_uuid('u-1?x=1') };
like($@, qr/^no volume UUID to read/, '... a UUID with anything else in it: refused');
is(scalar(@requests), $n, '... before any request');

# -- a lookup by name takes only the record of that very name ---------------
# ONTAP reads a query value as a pattern ('*', '|', '!', '<', '>', '..'): a
# name holding one never reaches it, and a record of another name is not
# taken for the one asked for

@replies = (reply(200, { records => [{ uuid => 'u-9', name => 'p1_vm_200_disk_0' }],
    num_records => 1 }));
is($api->get_volume_identity('p1_vm_100_disk_1'), undef,
    'a record of another name: not the volume asked for');
@replies = (reply(200, { records => [{ uuid => 'u-9', name => 'p1_vm_200_disk_0' },
    { uuid => 'u-1', name => 'p1_vm_100_disk_1' }], num_records => 2 }));
is($api->get_volume_uuid('p1_vm_100_disk_1'), 'u-1', '... the record of the name among others');
is(last_query(), '/api/storage/volumes?name=p1_vm_100_disk_1&svm.name=svm1'
    . '&fields=uuid,name', '... the name asked for with the UUID');
for my $bad ('p1_vm_100_state_x|*vm_200_disk_0', 'p1_vm_100_state_*', 'p1_vm_!x',
    'p1_vm_<x', 'p1_vm_>x', 'p1_vm_1..9', 'p1 vm', "p1\nvm", '')
{
    my $n = scalar(@requests);
    for my $call (
        [get_volume_uuid => sub { $api->get_volume_uuid($bad) }],
        [get_volume_identity => sub { $api->get_volume_identity($bad) }],
        [get_volume_space => sub { $api->get_volume_space($bad) }],
        [get_volume_snapshot_policy => sub { $api->get_volume_snapshot_policy($bad) }],
        # (an empty name makes /vol//, a path without an operator)
        ($bad ne '' ? [get_namespace_by_name => sub { $api->get_namespace_by_name("/vol/$bad/$bad") }]
            : ()),
    ) {
        my ($what, $sub) = @$call;
        eval { $sub->() };
        like($@, qr/\Arefusing to look up (volume|namespace) .* on ONTAP: it holds characters/s,
            "$what('" . ($bad =~ s/\n/\\n/r) . "'): refused");
    }
    is(scalar(@requests), $n, '... before any request');
}
eval { $api->get_volume_uuid(undef) };
like($@, qr/\Arefusing to look up volume \(none\)/, 'no name: refused');
@replies = (reply(200, { records => [{ uuid => 'n-9', name => '/vol/p1_vm_200_disk_0/p1_vm_200_disk_0' }],
    num_records => 1 }));
is($api->get_namespace_by_name('/vol/p1_vm_100_disk_1/p1_vm_100_disk_1'), undef,
    'a namespace of another name: not the one asked for');

$body = created(%disk, autosize_max_percent => 150);
is($body->{autosize}{maximum}, int(2 * $GiB * 1.5), 'autosize ceiling: autosize_max_percent');
$body = created(%disk, autosize_max_percent => 50);
is($body->{autosize}{maximum}, int(2 * $GiB * 105 / 100), '... at least 105 %');

$body = created(%disk, space_reserve => 'volume', qos_policy => 'gold',
    tiering_policy => 'snapshot-only', encryption => 0);
is($body->{guarantee}{type}, 'volume', 'space_reserve: the guarantee');
is_deeply($body->{qos}, { policy => { name => 'gold' } }, 'QoS policy');
is($body->{tiering}{policy}, 'snapshot-only', 'tiering policy');
ok(JSON::is_bool($body->{encryption}{enabled}) && !$body->{encryption}{enabled},
    'encryption 0: disabled explicitly');
$body = created(adaptive_qos_policy => 'extreme', encryption => 1);
is_deeply($body->{qos}, { policy => { name => 'extreme' } }, 'adaptive QoS policy');
ok(JSON::is_bool($body->{encryption}{enabled}) && $body->{encryption}{enabled},
    'encryption 1 without an aggregate to check: requested');

# -- get_volume_space -------------------------------------------------------

my $rec = {
    uuid     => 'u-1',
    name     => 'vm_100_disk_0',
    space    => { size => 3 * $GiB, snapshot => { reserve_percent => 7 } },
    autosize => { maximum => 9 * $GiB },
};
@replies = (reply(200, { records => [$rec], num_records => 1 }));
is_deeply($api->get_volume_space('vm_100_disk_0'), $rec,
    'volume space: size, reserve and ceiling as ONTAP gives them');
is(last_query(), '/api/storage/volumes?name=vm_100_disk_0&svm.name=svm1'
    . '&fields=uuid,name,space.size,space.snapshot.reserve_percent,autosize.maximum',
    '... asked for by name, with those fields');

@replies = (reply(200, { records => [], num_records => 0 }));
is($api->get_volume_space('vm_100_disk_9'), undef, '... none for a missing volume');

# -- list_volume_autosize ---------------------------------------------------

# what the fill warning needs: a volume that does not grow by itself is
# measured against its size, what is left of it and what snapshots hold, not
# against the ceiling ONTAP reports for it all the same
@replies = (reply(200, { records => [], num_records => 0 }));
$api->list_volume_autosize('p1_*');
is(last_query(), '/api/storage/volumes?svm.name=svm1&fields=name,space.used,autosize.maximum,'
    . 'autosize.mode,space.size,space.available,space.snapshot.used,'
    . 'space.snapshot.reserve_percent&name=p1_%2A',
    'list_volume_autosize: used space and ceiling, autosize mode, size, what is left, snapshots');

# a field this ONTAP does not know: what the volumes that grow by themselves
# are judged by is asked for alone
@requests = ();
@replies = (
    reply(400, { error => { message => 'Unexpected argument "space.snapshot.used".',
        code => '262179' } }),
    reply(200, { records => [{ name => 'p1_vm_100_disk_0' }], num_records => 1 }),
);
is_deeply($api->list_volume_autosize('p1_*'), [{ name => 'p1_vm_100_disk_0' }],
    '... a field ONTAP refuses: the listing is asked for again');
is(scalar(@requests), 2, '... in a second request');
is(last_query(), '/api/storage/volumes?svm.name=svm1&fields=name,space.used,autosize.maximum'
    . '&name=p1_%2A', '... with the used space and the ceiling alone');
@requests = ();
@replies = (reply(403, { error => { message => 'not authorized', code => '6' } }));
like(eval { $api->list_volume_autosize(); 1 } ? '' : $@, qr/^ONTAP API error \(403\) on GET/,
    '... another refusal is the listing\'s error');
is(scalar(@requests), 1, '... without a second request');

# -- get_volume_location ----------------------------------------------------

my $loc = {
    uuid       => 'u-1',
    aggregates => [{ name => 'aggr1' }],
    movement   => { state => 'replicating', destination_aggregate => { name => 'aggr2' } },
};
@replies = (reply(200, $loc));
is_deeply($api->get_volume_location('u-1'), $loc,
    'volume location: aggregates and volume move as ONTAP gives them');
is(last_query(), '/api/storage/volumes/u-1?fields=aggregates.name,movement.state,'
    . 'movement.destination_aggregate.name', '... asked for by UUID, with those fields');

# -- list_volume_snapshot_autodelete -------------------------------------------

my $ad = { enabled => JSON::true, prefix => 'pve_defer_', defer_delete => 'prefix' };
@replies = (reply(200, {
    records => [{ uuid => 'u-1', name => 'vm_100_disk_0', space => { snapshot => {
        autodelete => $ad } } }],
    num_records => 1,
}));
my $list = $api->list_volume_snapshot_autodelete('p1_*');
is_deeply([map { $_->{space}{snapshot}{autodelete} } @$list], [$ad],
    'autodelete settings as ONTAP gives them');
is(last_query(), '/api/storage/volumes?svm.name=svm1&fields=uuid,name,'
    . 'space.snapshot.autodelete.enabled,space.snapshot.autodelete.prefix,'
    . 'space.snapshot.autodelete.defer_delete&name=p1_%2A',
    '... asked for with those fields, by name pattern (escaped)');

done_testing();
