package FakeOntap;

# In-memory stand-in for PVE::Storage::OntapNvmeTcp::Api, covering what the
# plugin's allocation, resize, snapshot, rollback and consistency-group code
# calls: FlexVols with their sizes, namespaces and snapshots, CGs with member
# volumes and CG snapshots, and the SnapRestore semantics the plugin guards
# against. What ONTAP does is modelled on its documentation, not observed:
#  - a CG snapshot also puts a same-named snapshot on every member volume;
#  - a volume restore deletes the volume's snapshots created after the
#    restored one, a CG restore does so on every member and deletes later CG
#    snapshots; by creation order, not create_time, which has a resolution
#    of one second (a snapshot of the restored one's second may be newer);
#  - a CG with snapshots cannot be deleted;
#  - a CG without members is returned without a 'volumes' field;
#  - adding a member makes the CG's older snapshots partial (is_partial;
#    with the option partial_on_add => 0, ONTAP is taken not to report it),
#    removing one makes all of them invalid for a CG restore; the
#    same-named volume snapshots stay valid.
# Every call is logged in {calls} as "method arg ...". $fake->fail(method =>
# $err) makes the next call of a method die with $err (before acting), and
# fail(method => $err, after => 1) after acting, as a reply lost on the way.
# A write that fails so with an error that leaves its outcome open is
# counted as the client counts it (unsettled_writes, settle_writes).
# With the option lag => { lookup => N }, the lookups named there
# (get_volume_uuid, get_namespace_by_name, list_namespaces,
# get_consistency_group, get_snapshot_by_name) miss an object the client
# just created for their first N calls, as a read closely following a create
# may on a busy cluster; with no_records => 1, create_namespace answers
# without the new namespace's record.
# With namespaces => 1, add_volume gives the volume its namespace, as a disk
# PVE allocated has one. A restore takes the namespaces of what it restores
# offline for the next N lookups of each (restore_offline => N), as ONTAP
# has them offline while it restores. With slow_restore => 1, a restore is
# a job that is not over when the client stops waiting for it: the call
# dies as the client then does, the job in its last argument, and
# follow_job ends it; the restore takes effect then. With slow_create => 1,
# so is the create of a volume or a FlexClone (create_volume's option job,
# clone_volume's last argument): the volume exists once the job is over.
# With outlive_follow => 1, follow_job gives up on such a job as the client
# does when it is still not over: the job stays, for a test to end
# (finish_job).

use strict;
use warnings;

use POSIX ();

# object ids are unique across instances, as ONTAP's UUIDs are
my $SEQ = 0;

sub new {
    my ($class, %opt) = @_;

    my $self = {
        vols  => {},
        cgs   => {},
        clock => 1_790_000_000,
        calls => [],
        fail  => {},
        svm_scoped => 0,
        partial_on_add => 1,
        lag => {},
        lagging => {},
        no_records => 0,
        namespaces => 0,
        restore_offline => 0,
        slow_restore => 0,
        jobs => {},
        offline => {},
        %opt,
    };

    return bless $self, $class;
}

# -- test setup and inspection -----------------------------------------

sub _id {
    my ($self, $kind) = @_;

    return sprintf('%s-%04d', $kind, ++$SEQ);
}

# a create_time one minute after the previous one, as ONTAP formats it
sub _now {
    my ($self) = @_;

    $self->{clock} += 60;

    return POSIX::strftime('%Y-%m-%dT%H:%M:%S+00:00', gmtime($self->{clock}));
}

sub _glob {
    my ($pattern) = @_;

    my $re = join('', map { $_ eq '*' ? '.*' : quotemeta($_) } split(/(\*)/, $pattern));

    return qr/^$re$/;
}

sub _call {
    my ($self, $method, @args) = @_;

    push @{$self->{calls}}, join(' ', $method, map { $_ // 'undef' } @args);
    my $f = $self->{fail}{$method} // return undef;
    return $f if $f->{after};
    delete $self->{fail}{$method};
    $self->_unsettled($method, $f->{err});
    die $f->{err};
}

# as the client: a write that failed with neither a refusal nor a time
# budget error has an outcome that is not known
sub _unsettled {
    my ($self, $method, $err) = @_;

    return if $method =~ /^(?:get|list|is)_/;
    $self->{unsettled_writes}++
        if PVE::Storage::OntapNvmeTcp::Api::write_may_have_acted($err);
}

sub unsettled_writes { return $_[0]->{unsettled_writes} // 0 }

sub settle_writes {
    my ($self, $count) = @_;

    $self->{unsettled_writes} = $count if $self->unsettled_writes() > $count;
    return;
}

# after acting: die if the failure was meant to come after the work is done
sub _done {
    my ($self, $method, $res) = @_;

    my $f = $self->{fail}{$method};
    if ($f && $f->{after}) {
        delete $self->{fail}{$method};
        $self->_unsettled($method, $f->{err});
        die $f->{err};
    }

    return $res;
}

sub fail {
    my ($self, $method, $err, %opt) = @_;

    $self->{fail}{$method} = { err => $err, after => $opt{after} };
}

# object $id was just created by a client call: hide it from the first N
# calls of each of @lookups the option lag names
sub _arm_lag {
    my ($self, $id, @lookups) = @_;

    for my $m (@lookups) {
        my $n = $self->{lag}{$m} or next;
        $self->{lagging}{"$m $id"} = $n;
    }
}

# does lookup $method still miss object $id? Uses up one miss.
sub _lagging {
    my ($self, $method, $id) = @_;

    my $key = "$method $id";
    return 0 if !$self->{lagging}{$key};
    $self->{lagging}{$key}--;

    return 1;
}

sub calls_of {
    my ($self, $method) = @_;

    return grep { /^\Q$method\E(?: |$)/ } @{$self->{calls}};
}

sub add_volume {
    my ($self, $name, %opt) = @_;

    my $uuid = delete($opt{uuid}) // $self->_id('vol');
    $self->{vols}{$uuid} = {
        uuid => $uuid,
        name => $name,
        state => 'online',
        policy => 'none',
        snaps => [],
        create_time => $self->_now(),
        ($self->{namespaces}
            ? (ns => { uuid => $self->_id('ns'), name => "/vol/$name/$name" })
            : ()),
        %opt,
    };

    return $uuid;
}

sub vol {
    my ($self, $name) = @_;

    for my $v (values %{$self->{vols}}) {
        return $v if $v->{name} eq $name;
    }

    return undef;
}

sub snap_names {
    my ($self, $vol_name) = @_;

    my $v = $self->vol($vol_name) // return [];

    return [map { $_->{name} } @{$v->{snaps}}];
}

sub add_cg {
    my ($self, $name, @members) = @_;

    my $uuid = $self->_id('cg');
    $self->{cgs}{$uuid} = {
        uuid => $uuid,
        name => $name,
        members => [@members],
        policy => 'none',
        snaps => [],
    };

    return $uuid;
}

sub cg {
    my ($self, $name) = @_;

    for my $c (values %{$self->{cgs}}) {
        return $c if $c->{name} eq $name;
    }

    return undef;
}

sub cg_snap_names {
    my ($self, $cg_name) = @_;

    my $c = $self->cg($cg_name) // return [];

    return [map { $_->{name} } @{$c->{snaps}}];
}

# a volume snapshot taken directly (a schedule, an admin, a leftover)
sub put_snapshot {
    my ($self, $vol_name, $snap_name, %opt) = @_;

    my $v = $self->vol($vol_name) // die "no volume $vol_name";
    my $s = { uuid => $self->_id('snap'), name => $snap_name, create_time => $self->_now(), %opt };
    push @{$v->{snaps}}, $s;

    return $s;
}

# a CG snapshot taken directly, with its copy on every member (a
# create_time given applies to the copies too)
sub put_cg_snapshot {
    my ($self, $cg_name, $snap_name, %opt) = @_;

    my $c = $self->cg($cg_name) // die "no CG $cg_name";
    my $time = exists($opt{create_time}) ? $opt{create_time} : $self->_now();
    my $s = {
        uuid => $self->_id('cgsnap'),
        name => $snap_name,
        create_time => $time,
        volumes => [@{$c->{members}}],
        %opt,
    };
    push @{$c->{snaps}}, $s;
    for my $m (@{$c->{members}}) {
        my $v = $self->vol($m) // next;
        push @{$v->{snaps}},
            { uuid => $self->_id('snap'), name => $snap_name, create_time => $time };
    }

    return $s;
}

# -- client methods ----------------------------------------------------

sub is_svm_scoped { return $_[0]->{svm_scoped} }

sub get_svm_uuid { return 'svm-uuid-1' }

# the time limits of the real client do not apply to a fake that answers at
# once
sub with_timeout { return $_[2]->() }
sub with_deadline { return $_[2]->() }

sub get_volume_uuid {
    my ($self, $name) = @_;

    $self->_call('get_volume_uuid', $name);
    my $v = $self->vol($name);

    return ($v && !$self->_lagging('get_volume_uuid', $v->{uuid})) ? $v->{uuid} : undef;
}

# a volume's UUID, comment (a create's mark) and FlexClone parent, as the
# client's get_volume_identity; hidden as get_volume_uuid while it lags
# ONTAP's refusal of a field it does not take in a volume's POST, as the
# client words it (management host included)
sub _comment_refusal {
    return "ONTAP API error (400) on POST /api/storage/volumes at https://comment.example.com:"
        . " Unexpected argument \"comment\". (code 262179)\n";
}

sub get_volume_identity {
    my ($self, $name) = @_;

    $self->_call('get_volume_identity', $name);
    my $v = $self->vol($name);
    return undef if !$v || $self->_lagging('get_volume_identity', $v->{uuid});

    return { uuid => $v->{uuid}, comment => $v->{comment} };
}

# a volume's name and comment read by its UUID, as the client's
# get_volume_identity_by_uuid: a read by UUID does not lag as a read by name
sub get_volume_identity_by_uuid {
    my ($self, $uuid) = @_;

    $self->_call('get_volume_identity_by_uuid', $uuid);
    my $v = $self->{vols}{$uuid} // return undef;

    return { uuid => $v->{uuid}, name => $v->{name}, comment => $v->{comment} };
}

sub list_volumes_create_time {
    my ($self, $pattern) = @_;

    $self->_call('list_volumes_create_time', $pattern);
    my $re = _glob($pattern // '*');

    # a volume added with hidden => 1 is one /storage/volumes does not list
    # (a deleted one in the recovery queue), while its namespace is listed
    return [
        map { { %$_{qw(uuid name create_time state)} } }
            sort { $a->{name} cmp $b->{name} }
            grep { $_->{name} =~ $re && !$_->{hidden} } values %{$self->{vols}}
    ];
}

sub get_volume_snapshot_policy {
    my ($self, $name) = @_;

    $self->_call('get_volume_snapshot_policy', $name);
    my $v = $self->vol($name) // return undef;

    return { uuid => $v->{uuid}, name => $v->{policy} };
}

sub list_volume_snapshot_policies {
    my ($self, $pattern) = @_;

    $self->_call('list_volume_snapshot_policies', $pattern);
    my $re = _glob($pattern // '*');

    return [
        map { { %$_{qw(uuid name)}, snapshot_policy => { name => $_->{policy} } } }
            sort { $a->{name} cmp $b->{name} }
            grep { $_->{name} =~ $re } values %{$self->{vols}}
    ];
}

sub set_volume_snapshot_policy {
    my ($self, $uuid, $policy) = @_;

    $self->_call('set_volume_snapshot_policy', $uuid, $policy);
    $self->{vols}{$uuid}{policy} = $policy;

    return $self->_done('set_volume_snapshot_policy', {});
}

# a volume's snapshot autodelete settings are in {autodelete} (unset: unknown)
sub set_volume_snapshot_autodelete {
    my ($self, $uuid, $enabled, $prefix) = @_;

    $self->_call('set_volume_snapshot_autodelete', $uuid, $enabled ? 1 : 0);
    $self->{vols}{$uuid}{autodelete} = $enabled
        ? { enabled => 1, prefix => $prefix, defer_delete => 'prefix' }
        : { enabled => 0 };

    return $self->_done('set_volume_snapshot_autodelete', {});
}

sub list_volume_snapshot_autodelete {
    my ($self, $pattern) = @_;

    $self->_call('list_volume_snapshot_autodelete', $pattern);
    my $re = _glob($pattern // '*');

    return [
        map {
            {
                %$_{qw(uuid name)},
                ($_->{autodelete}
                    ? (space => { snapshot => { autodelete => { %{$_->{autodelete}} } } })
                    : ()),
            }
        }
            sort { $a->{name} cmp $b->{name} }
            grep { $_->{name} =~ $re && !$_->{hidden} } values %{$self->{vols}}
    ];
}

sub list_snapshots {
    my ($self, $uuid, $filter) = @_;

    $self->_call('list_snapshots', $uuid, $filter);
    my $v = $self->{vols}{$uuid}
        // die "ONTAP API error (404) on GET /api/storage/volumes/$uuid/snapshots\n";
    my $re = _glob($filter // '*');

    return [map { { %$_ } } grep { $_->{name} =~ $re } @{$v->{snaps}}];
}

sub get_snapshot_by_name {
    my ($self, $uuid, $name) = @_;

    my $snaps = $self->list_snapshots($uuid, $name);

    return (@$snaps && !$self->_lagging('get_snapshot_by_name', $snaps->[0]{uuid}))
        ? $snaps->[0]
        : undef;
}

sub create_snapshot {
    my ($self, $uuid, $name, $comment) = @_;

    $self->_call('create_snapshot', $uuid, $name);
    my $v = $self->{vols}{$uuid} // die "no volume $uuid";
    die "ONTAP API error (409) on POST /api/storage/volumes/$uuid/snapshots: duplicate\n"
        if grep { $_->{name} eq $name } @{$v->{snaps}};
    my $s = { uuid => $self->_id('snap'), name => $name, create_time => $self->_now() };
    push @{$v->{snaps}}, $s;
    $self->_arm_lag($s->{uuid}, 'get_snapshot_by_name');

    return $self->_done('create_snapshot', {});
}

sub delete_snapshot {
    my ($self, $uuid, $snap_uuid) = @_;

    $self->_call('delete_snapshot', $uuid, $snap_uuid);
    my $v = $self->{vols}{$uuid};
    $v->{snaps} = [grep { $_->{uuid} ne $snap_uuid } @{$v->{snaps}}];

    return $self->_done('delete_snapshot', {});
}

sub _time_of {
    my ($s) = @_;

    my ($y, $mo, $d, $h, $mi, $sec) = $s->{create_time} =~ /^(\d+)-(\d+)-(\d+)T(\d+):(\d+):(\d+)/
        or return 0;

    return POSIX::mktime($sec, $mi, $h, $d, $mo - 1, $y - 1900);
}

# What a restore to snapshot $s leaves of @$snaps, a list in creation order:
# the snapshots before the one $match picks, and that one. A list without it
# (a member whose copy was deleted on its own) keeps those whose create_time
# is not later than $s's.
sub _kept_by_restore {
    my ($snaps, $match, $s) = @_;

    for my $i (0 .. $#$snaps) {
        return [@{$snaps}[0 .. $i]] if $match->($snaps->[$i]);
    }
    my $t = _time_of($s);

    return [grep { _time_of($_) <= $t } @$snaps];
}

sub restore_snapshot {
    my ($self, $uuid, $snap_uuid, $job) = @_;

    $self->_call('restore_snapshot', $uuid, $snap_uuid);
    my $v = $self->{vols}{$uuid};
    my ($s) = grep { $_->{uuid} eq $snap_uuid } @{$v->{snaps}};
    die "no snapshot $snap_uuid" if !$s;
    $self->_restore($job, "/storage/volumes/$uuid", sub {
        $v->{snaps} = _kept_by_restore($v->{snaps}, sub { $_[0]->{uuid} eq $snap_uuid }, $s);
        $v->{restored_to} = $s->{name};
        $self->{offline}{ $v->{ns}{uuid} } = $self->{restore_offline} if $v->{ns};
    });

    return $self->_done('restore_snapshot', {});
}

# Carry out the restore $act, now, or as a job that is not over when the
# client stops waiting for it (slow_restore): the job is left in $$job for
# follow_job, which carries it out, and the call dies as the client does.
sub _restore {
    my ($self, $job, $path, $act) = @_;

    return $act->() if !$self->{slow_restore};

    my $uuid = $self->_id('job');
    $self->{jobs}{$uuid} = $act;
    $$job = { uuid => $uuid, method => 'PATCH', path => $path } if ref($job);
    die "ONTAP job $uuid (PATCH /api$path) timed out: still 'running' after waiting 20s;"
        . " ONTAP may still complete it\n";
}

sub follow_job {
    my ($self, $job, $secs) = @_;

    $self->_call('follow_job', $job->{uuid}, $secs);
    die "ONTAP job $job->{uuid} ($job->{method} /api$job->{path}) timed out: still"
        . " 'running' after waiting ${secs}s; ONTAP may still complete it\n"
        if $self->{outlive_follow} && $self->{jobs}{ $job->{uuid} };
    my $act = delete($self->{jobs}{ $job->{uuid} }) // die "no job $job->{uuid}";
    $act->();

    return $self->_done('follow_job', {
        state => 'success', description => $self->{job_desc}{ $job->{uuid} } // '',
    });
}

# ONTAP ends job $uuid on its own, after the client gave up on it
sub finish_job {
    my ($self, $uuid) = @_;

    my $act = delete($self->{jobs}{$uuid}) // die "no job $uuid";
    $act->();
}

# Carry out the create $act of a volume, given the UUID ONTAP gives it, now,
# or as a job that is not over when the client stops waiting for it
# (slow_create): as _restore. The job's description, which the client's
# error quotes, names the new volume's UUID, as ONTAP's does.
sub _create {
    my ($self, $job, $act) = @_;

    my $vuuid = $self->_id('vol');
    return $act->($vuuid) if !$self->{slow_create};

    my $uuid = $self->_id('job');
    $self->{jobs}{$uuid} = sub { $act->($vuuid) };
    $self->{job_desc}{$uuid} = "POST /api/storage/volumes/$vuuid";
    $$job = { uuid => $uuid, method => 'POST', path => '/storage/volumes' } if ref($job);
    my $err = "ONTAP job $uuid (POST /api/storage/volumes/$vuuid) timed out: still 'running'"
        . " after waiting 10s; ONTAP may still complete it\n";
    $self->_unsettled('create_volume', $err);
    die $err;
}

sub _cg_record {
    my ($self, $c) = @_;

    my $r = { uuid => $c->{uuid}, name => $c->{name}, snapshot_policy => { name => $c->{policy} } };
    if (@{$c->{members}} && !$self->{cg_hide_volumes}) {
        $r->{volumes} =
            [map { { name => $_, uuid => ($self->vol($_) // {})->{uuid} } } @{$c->{members}}];
    }

    return $r;
}

sub get_consistency_group {
    my ($self, $name) = @_;

    $self->_call('get_consistency_group', $name);
    my $c = $self->cg($name) // return undef;
    return undef if $self->_lagging('get_consistency_group', $c->{uuid});

    return $self->_cg_record($c);
}

sub list_consistency_groups {
    my ($self, $pattern) = @_;

    $self->_call('list_consistency_groups', $pattern);
    my $re = _glob($pattern // '*');

    return [map { $self->_cg_record($_) } sort { $a->{name} cmp $b->{name} }
        grep { $_->{name} =~ $re } values %{$self->{cgs}}];
}

sub create_consistency_group {
    my ($self, $name, $vols, $policy) = @_;

    $self->_call('create_consistency_group', $name, @{$vols // []});
    my $uuid = $self->add_cg($name, @{$vols // []});
    $self->{cgs}{$uuid}{policy} = $policy // 'none';
    $self->_arm_lag($uuid, 'get_consistency_group');

    return $self->_done('create_consistency_group', {});
}

sub set_consistency_group_snapshot_policy {
    my ($self, $uuid, $policy) = @_;

    $self->_call('set_consistency_group_snapshot_policy', $uuid, $policy);
    $self->{cgs}{$uuid}{policy} = $policy;

    return {};
}

sub add_volume_to_consistency_group {
    my ($self, $uuid, $vol) = @_;

    $self->_call('add_volume_to_consistency_group', $uuid, $vol);
    push @{$self->{cgs}{$uuid}{members}}, $vol;
    if ($self->{partial_on_add}) {
        $_->{is_partial} = 1 for @{$self->{cgs}{$uuid}{snaps}};
    }

    return $self->_done('add_volume_to_consistency_group', {});
}

sub remove_volume_from_consistency_group {
    my ($self, $uuid, $vol) = @_;

    $self->_call('remove_volume_from_consistency_group', $uuid, $vol);
    my $c = $self->{cgs}{$uuid};
    $c->{members} = [grep { $_ ne $vol } @{$c->{members}}];
    $_->{invalid} = 1 for @{$c->{snaps}};

    return $self->_done('remove_volume_from_consistency_group', {});
}

sub consistency_group_exists {
    my ($self, $uuid) = @_;

    $self->_call('consistency_group_exists', $uuid);

    return $self->_done('consistency_group_exists', $self->{cgs}{$uuid} ? 1 : 0);
}

sub delete_consistency_group {
    my ($self, $uuid) = @_;

    $self->_call('delete_consistency_group', $uuid);
    die "ONTAP API error (409) on DELETE /api/application/consistency-groups/$uuid:"
        . " the consistency group has snapshots\n"
        if @{$self->{cgs}{$uuid}{snaps}};
    delete $self->{cgs}{$uuid};

    return {};
}

sub create_cg_snapshot {
    my ($self, $uuid, $name, $comment) = @_;

    $self->_call('create_cg_snapshot', $uuid, $name);
    my $c = $self->{cgs}{$uuid};
    die "ONTAP API error (409) on POST /api/application/consistency-groups/$uuid/snapshots:"
        . " duplicate\n"
        if grep { $_->{name} eq $name } @{$c->{snaps}};
    for my $m (@{$c->{members}}) {
        die "ONTAP API error (409) on POST /api/application/consistency-groups/$uuid/snapshots:"
            . " snapshot $name already exists on volume $m\n"
            if grep { $_->{name} eq $name } @{($self->vol($m) // {})->{snaps} // []};
    }
    $self->put_cg_snapshot($c->{name}, $name);

    return $self->_done('create_cg_snapshot', {});
}

sub list_cg_snapshots {
    my ($self, $uuid, $filter) = @_;

    $self->_call('list_cg_snapshots', $uuid, $filter);
    my $c = $self->{cgs}{$uuid} // return [];
    my $re = _glob($filter // '*');

    return [map { { uuid => $_->{uuid}, name => $_->{name}, create_time => $_->{create_time} } }
        grep { $_->{name} =~ $re } @{$c->{snaps}}];
}

sub get_cg_snapshot_by_name {
    my ($self, $uuid, $name) = @_;

    my $snaps = $self->list_cg_snapshots($uuid, $name);

    return @$snaps ? $snaps->[0] : undef;
}

sub get_cg_snapshot_detail {
    my ($self, $uuid, $name) = @_;

    $self->_call('get_cg_snapshot_detail', $uuid, $name);
    my $c = $self->{cgs}{$uuid} // return undef;
    my ($s) = grep { $_->{name} eq $name } @{$c->{snaps}};
    return undef if !$s;

    return {
        uuid => $s->{uuid},
        name => $s->{name},
        create_time => $s->{create_time},
        is_partial => $s->{is_partial} ? 1 : 0,
        ($self->{hide_snapshot_volumes} ? () : (
            snapshot_volumes => [map { { volume => { name => $_ } } } @{$s->{volumes}}],
        )),
    };
}

sub delete_cg_snapshot {
    my ($self, $uuid, $snap_uuid) = @_;

    $self->_call('delete_cg_snapshot', $uuid, $snap_uuid);
    my $c = $self->{cgs}{$uuid};
    my ($s) = grep { $_->{uuid} eq $snap_uuid } @{$c->{snaps}};
    $c->{snaps} = [grep { $_->{uuid} ne $snap_uuid } @{$c->{snaps}}];
    for my $m (@{$s->{volumes} // []}) {
        my $v = $self->vol($m) // next;
        $v->{snaps} = [grep { $_->{name} ne $s->{name} } @{$v->{snaps}}];
    }

    return $self->_done('delete_cg_snapshot', {});
}

sub restore_cg_snapshot {
    my ($self, $uuid, $snap_uuid, $job) = @_;

    $self->_call('restore_cg_snapshot', $uuid, $snap_uuid);
    my $c = $self->{cgs}{$uuid};
    my ($s) = grep { $_->{uuid} eq $snap_uuid } @{$c->{snaps}};
    die "no CG snapshot $snap_uuid" if !$s;
    die "ONTAP API error (400) on PATCH /api/application/consistency-groups/$uuid:"
        . " snapshot $s->{name} is not valid for a restore of the consistency group\n"
        if $s->{invalid};
    $self->_restore($job, "/application/consistency-groups/$uuid", sub {
        $c->{snaps} = _kept_by_restore($c->{snaps}, sub { $_[0]->{uuid} eq $snap_uuid }, $s);
        for my $m (@{$c->{members}}) {
            my $v = $self->vol($m) // next;
            $v->{snaps} =
                _kept_by_restore($v->{snaps}, sub { $_[0]->{name} eq $s->{name} }, $s);
            $v->{restored_to} = $s->{name};
            $self->{offline}{ $v->{ns}{uuid} } = $self->{restore_offline} if $v->{ns};
        }
    });

    return $self->_done('restore_cg_snapshot', {});
}

# the aggregate's space as a test sets it in {aggr_space} ({ total, used,
# free }), else none found, which skips the space check of an allocation
sub get_aggregate_space {
    my ($self, $aggr) = @_;

    $self->_call('get_aggregate_space', $aggr);

    return $self->{aggr_space};
}

sub create_volume {
    my ($self, $name, $size, %opts) = @_;

    my $job = delete $opts{job};
    $self->_call('create_volume', $name, $size);
    # the comment each POST carried; an ONTAP that takes none, as the plugin
    # allows for
    push @{$self->{create_comments}}, $opts{comment};
    die _comment_refusal() if $self->{refuse_comment} && defined($opts{comment});
    die "ONTAP API error (409) on POST /api/storage/volumes: duplicate\n" if $self->vol($name);
    $self->_create($job, sub {
        my ($vuuid) = @_;
        # the reserve is the one the real client puts in the POST body (which
        # t/api_volumes.t checks); a new FlexVol holds no namespace
        my $uuid = $self->add_volume(
            $name,
            uuid => $vuuid,
            ns => undef,
            size => $size,
            policy => $opts{snapshot_policy} // 'none',
            reserve => PVE::Storage::OntapNvmeTcp::Api::snapshot_reserve_percent(%opts),
            comment => $opts{comment},
        );
        $self->{vols}{$uuid}{create_opts} = {%opts};
        $self->_arm_lag($uuid, 'get_volume_uuid', 'get_volume_identity');
    });

    return $self->_done('create_volume', {});
}

# a volume's size, snapshot reserve and autosize ceiling (volume_resize); a
# volume added without {reserve} reports none, as the fields of an older
# ONTAP may lack it
sub get_volume_space {
    my ($self, $name) = @_;

    $self->_call('get_volume_space', $name);
    my $v = $self->vol($name) // return undef;

    return {
        uuid => $v->{uuid},
        name => $v->{name},
        space => {
            size => $v->{size},
            (defined($v->{reserve}) ? (snapshot => { reserve_percent => $v->{reserve} }) : ()),
        },
        (defined($v->{autosize_max}) ? (autosize => { maximum => $v->{autosize_max} }) : ()),
    };
}

sub resize_volume {
    my ($self, $uuid, $size) = @_;

    $self->_call('resize_volume', $uuid, $size);
    my $v = $self->{vols}{$uuid} // die "ONTAP API error (404) on PATCH /api/storage/volumes\n";
    $v->{size} = $size;

    return $self->_done('resize_volume', {});
}

sub set_volume_autosize {
    my ($self, $uuid, $max) = @_;

    $self->_call('set_volume_autosize', $uuid, $max);
    my $v = $self->{vols}{$uuid} // die "ONTAP API error (404) on PATCH /api/storage/volumes\n";
    $v->{autosize_max} = $max;

    return $self->_done('set_volume_autosize', {});
}

sub resize_namespace {
    my ($self, $ns_uuid, $size) = @_;

    $self->_call('resize_namespace', $ns_uuid, $size);
    my $ns = $self->_ns_by_uuid($ns_uuid)
        // die "ONTAP API error (404) on PATCH /api/storage/namespaces\n";
    $ns->{space}{size} = $size;

    return $self->_done('resize_namespace', {});
}

sub set_volume_name {
    my ($self, $uuid, $name) = @_;

    $self->_call('set_volume_name', $uuid, $name);
    my $v = $self->{vols}{$uuid};
    # the namespace path follows the volume, its own name does not
    $v->{ns}{name} =~ s{^/vol/[^/]+/}{/vol/$name/} if $v->{ns};
    $v->{name} = $name;

    return $self->_done('set_volume_name', {});
}

sub set_volume_online {
    my ($self, $uuid) = @_;

    $self->_call('set_volume_online', $uuid);
    my $v = $self->{vols}{$uuid}
        // die "ONTAP API error (404) on PATCH /api/storage/volumes/$uuid\n";
    $v->{state} = 'online';

    return $self->_done('set_volume_online', {});
}

# Without force, the volume goes to the recovery queue {queued} (no longer
# listed), its namespace inside; {refuse_ns_inside} makes a delete of a
# volume that holds a namespace fail the way ONTAP might. A delete that
# fails keeps ONTAP's refusal as the client does (see delete_refused_for);
# what it left the volume in is unknown (see delete_left_state), unless a
# test that replaces it sets {delete_left}.
sub delete_volume {
    my ($self, $uuid, $force) = @_;

    $self->{delete_refusal} = undef;
    $self->{delete_left} = undef;
    $self->_call('delete_volume', $uuid, $force ? 1 : 0);
    my $f = $self->{fail}{delete_volume};
    if ($f && !$f->{after}) {
        delete $self->{fail}{delete_volume};
        $self->{delete_refusal} = _delete_refusal($f->{err});
        die $f->{err};
    }
    my $v = $self->{vols}{$uuid};
    if ($self->{refuse_ns_inside} && $v && $v->{ns}) {
        my $msg = "Volume \"$v->{name}\" contains NVMe namespaces.";
        $self->{delete_refusal} =
            { delete => { status => 409, code => '917927', message => $msg } };
        die "ONTAP API error (409) on DELETE /api/storage/volumes/$uuid at https://10.0.0.2:"
            . " $msg (code 917927)\n";
    }
    delete $self->{vols}{$uuid};
    push @{$self->{queued}}, $v if $v && !$force;

    return $self->_done('delete_volume', {});
}

# What the client keeps of ONTAP's refusal of a delete that dies with $err, as
# a test writes it: ONTAP's message after the request and endpoint, of an
# HTTP refusal or a failed job; nothing for any other error
sub _delete_refusal {
    my ($err) = @_;

    my $code = qr/(?: \(code ([0-9]+)\))?\n?\z/;
    return { delete => { status => $1, message => $2, code => $3 } }
        if $err =~ /\AONTAP API error \(([0-9]{3})\) on \S+ \S+(?: at \S+)?: (.*?)$code/s;
    return { delete => { status => undef, message => $1, code => $2 } }
        if $err =~ /\AONTAP job \S+(?: \([^()]*\))? failed: (.*?)$code/s;

    return undef;
}

# the client's own decision on what delete_volume kept
sub delete_refused_for {
    return PVE::Storage::OntapNvmeTcp::Api::delete_refused_for(@_);
}

sub delete_left_state {
    return $_[0]->{delete_left};
}

sub create_namespace {
    my ($self, $vol, $ns, $size) = @_;

    $self->_call('create_namespace', $vol, $ns, $size);
    my $v = $self->vol($vol) // die "no volume $vol";
    # ONTAP refuses a path a namespace has already (this fake holds one per
    # volume)
    die "ONTAP API error (409) on POST /api/storage/namespaces at https://10.0.0.2: duplicate"
        . " entry (code 72089705)\n"
        if $v->{ns} && $v->{ns}{name} eq "/vol/$vol/$ns";
    $v->{ns} = { uuid => $self->_id('ns'), name => "/vol/$vol/$ns", space => { size => $size } };
    $self->_arm_lag($v->{ns}{uuid}, 'get_namespace_by_name', 'list_namespaces');

    return $self->{no_records} ? {} : { records => [{ uuid => $v->{ns}{uuid} }] };
}

sub get_namespace_by_name {
    my ($self, $path) = @_;

    $self->_call('get_namespace_by_name', $path);
    for my $v (values %{$self->{vols}}) {
        next if !$v->{ns} || $v->{ns}{name} ne $path;
        return undef if $self->_lagging('get_namespace_by_name', $v->{ns}{uuid});
        # offline while ONTAP restores its volume, for so many lookups
        my $offline = ($self->{offline}{ $v->{ns}{uuid} } // 0) > 0
            && $self->{offline}{ $v->{ns}{uuid} }--;
        return { %{$v->{ns}}, _ns_location($v),
            ($offline ? (status => { state => 'offline' }) : ()) };
    }

    return undef;
}

# the volume a namespace is in, as ONTAP names it in the namespace's record
sub _ns_location {
    my ($v) = @_;

    return (location => { volume => { name => $v->{name}, uuid => $v->{uuid} } });
}

sub list_namespaces {
    my ($self, $pattern) = @_;

    $self->_call('list_namespaces', $pattern);
    my $re = _glob($pattern // '*');

    return [map { { %{$_->{ns}}, _ns_location($_) } } grep {
        $_->{ns} && $_->{ns}{name} =~ $re
            && !$self->_lagging('list_namespaces', $_->{ns}{uuid})
    } values %{$self->{vols}}];
}

# the subsystem maps of a namespace, as ONTAP lists them
sub get_namespace_subsystem_map {
    my ($self, $ns_uuid) = @_;

    $self->_call('get_namespace_subsystem_map', $ns_uuid);
    my $ns = $self->_ns_by_uuid($ns_uuid) // return [];

    return [map { { subsystem => { uuid => "subsys-$_", name => $_ } } } @{$ns->{maps} // []}];
}

sub _ns_by_uuid {
    my ($self, $ns_uuid) = @_;

    for my $v (values %{$self->{vols}}) {
        return $v->{ns} if $v->{ns} && $v->{ns}{uuid} eq $ns_uuid;
    }

    return undef;
}

sub unmap_namespace_from_subsystem {
    my ($self, $sub_uuid, $ns_uuid) = @_;

    $self->_call('unmap_namespace_from_subsystem', $sub_uuid, $ns_uuid);
    my $ns = $self->_ns_by_uuid($ns_uuid);
    (my $name = $sub_uuid) =~ s/^subsys-//;
    $ns->{maps} = [grep { $_ ne $name } @{$ns->{maps} // []}] if $ns;

    return $self->_done('unmap_namespace_from_subsystem', {});
}

sub delete_namespace {
    my ($self, $ns_uuid) = @_;

    $self->_call('delete_namespace', $ns_uuid);
    for my $v (values %{$self->{vols}}) {
        delete $v->{ns} if $v->{ns} && $v->{ns}{uuid} eq $ns_uuid;
    }

    return {};
}

# every subsystem exists, unless listed in {no_subsystem}; its UUID is
# subsys-<name>
sub get_subsystem {
    my ($self, $name) = @_;

    $self->_call('get_subsystem', $name);
    return undef if $self->{no_subsystem}{$name};

    return { uuid => "subsys-$name", name => $name, target_nqn => "nqn.test:subsystem.$name" };
}

# ONTAP maps a namespace to one subsystem at most
sub map_namespace_to_subsystem {
    my ($self, $sub, $ns_uuid) = @_;

    $self->_call('map_namespace_to_subsystem', $sub, $ns_uuid);
    my $ns = $self->_ns_by_uuid($ns_uuid);
    (my $name = $sub) =~ s/^subsys-//;
    if ($ns) {
        die "ONTAP API error (409) on POST /api/protocols/nvme/subsystem-maps: namespace"
            . " already mapped\n"
            if @{$ns->{maps} // []};
        $ns->{maps} = [$name];
    }

    return $self->_done('map_namespace_to_subsystem', {});
}

sub clone_volume {
    my ($self, $new, $parent, $snap, $job, $comment) = @_;

    $self->_call('clone_volume', $new, $parent, $snap);
    # the comment each POST carried; an ONTAP that takes none in a
    # FlexClone's POST, as the plugin allows for
    push @{$self->{clone_comments}}, $comment;
    die _comment_refusal() if $self->{refuse_comment} && defined($comment);
    my $p = $self->vol($parent) // die "no volume $parent";
    die "ONTAP API error (404) on POST /api/storage/volumes: snapshot $snap not found\n"
        if !grep { $_->{name} eq $snap } @{$p->{snaps}};
    $self->_create($job, sub {
        my ($vuuid) = @_;
        my $uuid = $self->add_volume($new, uuid => $vuuid, clone_of => $parent,
            clone_of_snap => $snap, comment => $comment);
        my $v = $self->{vols}{$uuid};
        $v->{snaps} = [map { { %$_ } } @{$p->{snaps}}];
        # the clone's namespace is a new one, mapped nowhere (ONTAP documents
        # this for the LUNs of a FlexClone; clone_image assumes it for
        # namespaces)
        $v->{ns} = { %{$p->{ns} // {}}, uuid => $self->_id('ns'), maps => [] } if $p->{ns};
        $v->{ns}{name} =~ s{^/vol/[^/]+/}{/vol/$new/} if $v->{ns};
        $self->_arm_lag($uuid, 'get_volume_uuid', 'get_volume_identity');
        $self->_arm_lag($v->{ns}{uuid}, 'get_namespace_by_name', 'list_namespaces')
            if $v->{ns};
    });

    return {};
}

sub list_volume_clone_parents {
    my ($self, $pattern) = @_;

    $self->_call('list_volume_clone_parents', $pattern);
    my $re = _glob($pattern // '*');

    return [map {
            {
                name => $_->{name},
                ($_->{clone_of} ? (clone => { parent_volume => { name => $_->{clone_of} } }) : ()),
            }
        }
        sort { $a->{name} cmp $b->{name} }
        grep { $_->{name} =~ $re } values %{$self->{vols}}];
}

sub list_volume_clones {
    my ($self, $parent) = @_;

    $self->_call('list_volume_clones', $parent);

    return [map {
            { name => $_->{name}, clone => { parent_snapshot => { name => $_->{clone_of_snap} } } }
        }
        sort { $a->{name} cmp $b->{name} }
        grep { ($_->{clone_of} // '') eq $parent } values %{$self->{vols}}];
}

# -- volume move (ontapnvme-move) ---------------------------------------
# A volume is on aggregate {aggr} ('aggr1' unless a test sets it). A move
# started is {move} = { state, to } and stays 'replicating', as ONTAP's runs
# in the background, until a test changes it; its job record is {move_job}
# (state 'running' unless a test sets it). ONTAP is taken to refuse a move of
# a volume with one under way, or to the aggregate it is on (not checked on
# ONTAP).

sub get_volume_location {
    my ($self, $uuid) = @_;

    $self->_call('get_volume_location', $uuid);
    my $v = $self->{vols}{$uuid}
        // die "ONTAP API error (404) on GET /api/storage/volumes/$uuid\n";

    return {
        uuid => $uuid,
        aggregates => [{ name => $v->{aggr} // 'aggr1' }],
        ($v->{move}
            ? (movement => {
                state => $v->{move}{state},
                destination_aggregate => { name => $v->{move}{to} },
            })
            : ()),
    };
}

sub move_volume_aggregate {
    my ($self, $uuid, $aggr) = @_;

    $self->_call('move_volume_aggregate', $uuid, $aggr);
    my $v = $self->{vols}{$uuid}
        // die "ONTAP API error (404) on PATCH /api/storage/volumes/$uuid\n";
    die "ONTAP API error (400) on PATCH /api/storage/volumes/$uuid: a volume move is already"
        . " in progress\n"
        if $v->{move} && $v->{move}{state} !~ /^(?:success|failed|aborted)$/;
    die "ONTAP API error (400) on PATCH /api/storage/volumes/$uuid: the volume is already in"
        . " aggregate $aggr\n"
        if ($v->{aggr} // 'aggr1') eq $aggr;
    $v->{move} = { state => 'replicating', to => $aggr };
    my $job = $self->_id('job');
    $self->{jobs}{$job} = { uuid => $job, %{$self->{move_job} // { state => 'running' }} };

    return $self->_done('move_volume_aggregate', $job);
}

sub get_job {
    my ($self, $job) = @_;

    $self->_call('get_job', $job);

    return $self->{jobs}{$job} // die "ONTAP API error (404) on GET /api/cluster/jobs/$job\n";
}

1;
