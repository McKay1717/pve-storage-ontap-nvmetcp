#!/usr/bin/perl

# The rollback of a half-provisioned volume (_teardown_volume) only takes a
# lookup that answers without the volume for "gone": a lookup that fails
# leaves it unknown, is retried, and is reported with what to check. The
# reasons its steps failed are reported, no longer swallowed, and so is what
# is known of a volume left behind (its namespace, an offline volume). Runs
# against an in-memory ONTAP (t/lib/FakeOntap.pm); nothing sleeps, nothing
# touches ONTAP.

use strict;
use warnings;

our @SLEPT;
BEGIN {
    *CORE::GLOBAL::sleep = sub (;$) { push @main::SLEPT, $_[0]; return $_[0] };
}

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

use FakeOntap;
use NoPmxcfs;

no warnings 'redefine';
# the plugin's wall-clock pauses (_pause) through the sleep() mocked above
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { sleep($_[0]) };
use warnings 'redefine';

my $unreachable = "cannot reach ONTAP API at https://10.0.0.2 on GET /api/storage/volumes:"
    . " read timeout\n";

# get_volume_uuid answers normally for its first $ok calls, then dies
my ($ontap, $ok, $calls);
{
    no warnings 'redefine';
    my $orig = \&FakeOntap::get_volume_uuid;
    *FakeOntap::get_volume_uuid = sub {
        die $unreachable if defined($ok) && ++$calls > $ok;
        return $orig->(@_);
    };
}

sub setup {
    $ontap = FakeOntap->new();
    $ontap->add_volume('vm_100_disk_0');
    $ontap->create_namespace('vm_100_disk_0', 'vm_100_disk_0', 4096);
    ($ok, $calls, @SLEPT) = (undef, 0);
}

sub teardown {
    my $warn = '';
    local $SIG{__WARN__} = sub { $warn .= $_[0] };
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_teardown_volume($ontap, 'vm_100_disk_0');
    return $warn;
}

setup();
is(teardown(), '', 'volume and namespace removed: nothing to say');
ok(!$ontap->vol('vm_100_disk_0'), '... gone');
is_deeply(\@SLEPT, [], '... at the first attempt');

# the delete is refused: both attempts, then the manual clean-up, with why
setup();
{
    no warnings 'redefine';
    local *FakeOntap::delete_volume = sub {
        die "ONTAP API error (500) on DELETE /api/storage/volumes/x: busy\n";
    };
    my $warn = teardown();
    like($warn, qr/^\Qrollback of volume 'vm_100_disk_0' (attempt 1): volume delete: ONTAP\E
        \Q API error (500) on DELETE \/api\/storage\/volumes\/x: busy\E$/mx,
        'refused delete: the reason is reported');
    like($warn, qr/\(attempt 2\): volume delete:/, '... for each attempt');
    like($warn, qr/^rollback of volume 'vm_100_disk_0' incomplete - it still exists on ONTAP/m,
        '... then the manual clean-up');
    is_deeply(\@SLEPT, [2], '... after one pause');
}

# the namespace delete is refused too: the volume is left with its namespace
setup();
{
    no warnings 'redefine';
    local *FakeOntap::delete_volume = sub {
        die "ONTAP API error (500) on DELETE /api/storage/volumes/x: busy\n";
    };
    local *FakeOntap::delete_namespace = sub {
        die "ONTAP API error (500) on DELETE /api/storage/namespaces/x: busy\n";
    };
    my $warn = teardown();
    like($warn, qr/^\Qrollback of volume 'vm_100_disk_0' incomplete - it still exists on ONTAP\E
        \Q with its namespace and must be cleaned up manually\E$/mx,
        'namespace kept: said');
}

# the delete left the volume offline: said, as the hourly sweep skips it
setup();
{
    no warnings 'redefine';
    local *FakeOntap::delete_volume = sub {
        die "ONTAP time budget exhausted, DELETE /api/storage/volumes/x not sent (volume left"
            . " offline: bring it back online on ONTAP with 'volume online -vserver svm1"
            . " -volume <name>', or retry the delete)\n";
    };
    my $warn = teardown();
    like($warn, qr/^\Qrollback of volume 'vm_100_disk_0' incomplete - it still exists on ONTAP\E
        \Q (its namespace is deleted), offline (the hourly check for stranded objects skips\E
        \Q it) and must be cleaned up manually\E$/mx, 'volume left offline: said');
}

# the first delete left the volume offline; the second neither took it
# offline nor brought it back (as the client reports it): still offline. A
# second one that brought it back online before its DELETE could be sent: no
# longer
for my $c (
    [undef, "ONTAP API error (409) on DELETE /api/storage/volumes/x: busy\n", 1,
        'refused, the volume as it was'],
    ['online', "ONTAP time budget exhausted, DELETE /api/storage/volumes/x not sent\n", 0,
        'not sent, the volume back online'],
) {
    my ($left, $err, $offline, $what) = @$c;
    setup();
    no warnings 'redefine';
    my $n = 0;
    local *FakeOntap::delete_volume = sub {
        my ($self) = @_;
        $self->{delete_left} = ++$n == 1 ? 'offline' : $left;
        die "ONTAP API error (409) on DELETE /api/storage/volumes/x: busy (volume left"
            . " offline: bring it back online on ONTAP with 'volume online -vserver svm1"
            . " -volume <name>', or retry the delete)\n"
            if $n == 1;
        die $err;
    };
    use warnings 'redefine';
    my $warn = teardown();
    is($n, 2, "second delete $what: made");
    my $said = $warn =~ /^rollback of volume 'vm_100_disk_0' incomplete - .*, offline \(/m;
    is($said ? 1 : 0, $offline, '... ' . ($offline ? 'said offline' : 'not said offline'));
}

# everything was removed, but the check cannot reach ONTAP: unknown, not gone
setup();
$ok = 1;
my $warn = teardown();
ok(!$ontap->vol('vm_100_disk_0'), 'removed at the first attempt');
like($warn, qr/^\Qrollback of volume 'vm_100_disk_0' could not be verified (cannot reach ONTAP\E
    \Q API at https:\/\/10.0.0.2 on GET \/api\/storage\/volumes: read timeout) - it may still\E
    \Q exist on ONTAP (its namespace is deleted): check and clean it up manually\E$/mx,
    'unanswered check: reported as unknown, with what to check (its namespace is gone)');
is_deeply(\@SLEPT, [2], '... after a second attempt');
unlike($warn, qr/incomplete/, '... not as a volume known to be there');

# the check fails once, then answers: done
setup();
{
    no warnings 'redefine';
    my $n = 0;
    my $orig = \&FakeOntap::get_volume_uuid;
    local *FakeOntap::get_volume_uuid = sub {
        die $unreachable if ++$n == 2;
        return $orig->(@_);
    };
    $warn = teardown();
}
is($warn, '', 'check unanswered once, then the volume is gone: nothing to report');
is_deeply(\@SLEPT, [2], '... after the retry');

# the lookups of the attempt itself fail: reported, and the check decides
setup();
$ontap->fail('list_namespaces', $unreachable);
$warn = teardown();
like($warn, qr/^rollback of volume 'vm_100_disk_0' \(attempt 1\): cannot reach ONTAP API/m,
    'failed lookup: reported');
ok(!$ontap->vol('vm_100_disk_0'), '... and the second attempt removed the volume');
unlike($warn, qr/incomplete|could not be verified/, '... so nothing is left to check');

# -- the volume the rollback is for, not another of the name -----------------------

# runs the teardown of what the caller knows of the volume, $known: its result
# and what it said
sub teardown_of {
    my ($known) = @_;

    my $said = '';
    local $SIG{__WARN__} = sub { $said .= $_[0] };
    my $res = PVE::Storage::Custom::OntapNvmeTcpPlugin::_teardown_volume(
        $ontap, 'vm_100_disk_0', undef, undef, $known);

    return ($res, $said);
}

# the namespace records of an ONTAP that names no volume they are in: the
# name, then, says whose a namespace is
sub no_location {
    my ($code) = @_;

    no warnings 'redefine';
    my $by_name = \&FakeOntap::get_namespace_by_name;
    my $list = \&FakeOntap::list_namespaces;
    local *FakeOntap::get_namespace_by_name = sub {
        my $ns = $by_name->(@_);
        delete $ns->{location} if $ns;
        return $ns;
    };
    local *FakeOntap::list_namespaces = sub {
        my $nss = $list->(@_);
        delete $_->{location} for @$nss;
        return $nss;
    };
    use warnings 'redefine';

    return $code->();
}

# another volume of the name, a disk with its namespace mapped
sub replace_volume {
    my $v = $ontap->vol('vm_100_disk_0');
    delete $ontap->{vols}{ $v->{uuid} } if $v;
    $ontap->add_volume('vm_100_disk_0', uuid => 'vol-other',
        ns => { uuid => 'ns-other', name => '/vol/vm_100_disk_0/vm_100_disk_0', maps => ['other'] });
}

sub other_kept {
    my $v = $ontap->vol('vm_100_disk_0');

    return $v && $v->{uuid} eq 'vol-other' && $v->{ns} && $v->{ns}{uuid} eq 'ns-other'
        && !grep({ /^(?:delete_namespace ns-other|delete_volume vol-other|unmap)/ }
            @{$ontap->{calls}});
}

# the volume of the name at the first lookup is the rollback's: its delete
# refused, the check after it unanswered, the name then another volume's,
# which the second attempt leaves alone
setup();
{
    no warnings 'redefine';
    local *FakeOntap::delete_volume = sub {
        my ($self, $uuid) = @_;
        $self->_call('delete_volume', $uuid);
        die "ONTAP API error (409) on DELETE /api/storage/volumes/$uuid: busy (code 1)\n";
    };
    my $orig = \&FakeOntap::get_volume_uuid;
    my $n = 0;
    local *FakeOntap::get_volume_uuid = sub {
        if (++$n == 2) {
            replace_volume();
            die $unreachable;
        }
        return $orig->(@_);
    };
    use warnings 'redefine';
    my ($res, $said) = no_location(sub { teardown_of(undef) });
    ok(other_kept(), 'another volume taking the name between two attempts: left alone, with its'
        . ' namespace') or diag(join("\n", @{$ontap->{calls}}));
    is(scalar(my @d = $ontap->calls_of('delete_volume')), 1, '... one delete, the first attempt\'s');
    is($res, 1, '... the rollback\'s volume gone');
    unlike($said, qr/incomplete|could not be verified/, '... nothing said left') or diag($said);
}

# the name another volume's between the attempt's lookup of it and of the
# namespaces: the namespace, in that other volume, is left alone
setup();
{
    no warnings 'redefine';
    my $orig = \&FakeOntap::list_namespaces;
    local *FakeOntap::list_namespaces = sub {
        replace_volume();
        return $orig->(@_);
    };
    use warnings 'redefine';
    my ($res, $said) = teardown_of(undef);
    ok(other_kept(), 'the name another volume\'s once the namespace is looked for: that volume'
        . ' left alone, with its namespace') or diag(join("\n", @{$ontap->{calls}}));
    ok(!$ontap->calls_of('delete_volume'), '... nothing deleted');
    is($res, 1, '... the rollback\'s volume gone');
    is($said, '', '... nothing to say');
}

# an empty volume the caller knows (an allocation's, made before its
# namespace): a namespace inside is another's, the volume left alone with it,
# as ONTAP deletes a volume with what it holds; with its UUID known or not
for my $c ([1, 'its UUID known'], [0, 'its UUID not known']) {
    my ($with_uuid, $what) = @$c;
    setup();
    my $uuid = $ontap->vol('vm_100_disk_0')->{uuid};
    my ($res, $said) = teardown_of({ ($with_uuid ? (uuid => $uuid) : ()), empty => 1 });
    my $v = $ontap->vol('vm_100_disk_0');
    ok($v && $v->{uuid} eq $uuid && $v->{ns}, "an empty volume, $what, a namespace inside: left"
        . ' alone, with it');
    ok(!grep({ /^(?:delete_namespace|delete_volume|unmap)/ } @{$ontap->{calls}}),
        '... nothing deleted or unmapped');
    is($res, undef, '... said left');
    like($said, qr/^\Qrollback of volume 'vm_100_disk_0': a namespace is inside it, which the\E
        \Q operation rolled back did not make: left alone - check on ONTAP whose it is\E\n\z/x,
        '... with why');
}

# ... its UUID known, the volume holding nothing: one look for a namespace,
# then the delete
setup();
{
    my $uuid = $ontap->vol('vm_100_disk_0')->{uuid};
    $ontap->vol('vm_100_disk_0')->{ns} = undef;
    $ontap->{calls} = [];
    my ($res, $said) = teardown_of({ uuid => $uuid, empty => 1 });
    ok(!$ontap->vol('vm_100_disk_0'), 'an empty volume, its UUID known, nothing inside: deleted');
    is_deeply([map { (split / /)[0] } @{$ontap->{calls}}],
        [qw(list_namespaces delete_volume get_volume_uuid)],
        '... looked into once, deleted, then shown gone');
    is($res, 1, '... said gone');
    is($said, '', '... nothing to say');
}

# ... gone, and the name another volume's, a disk with its namespace: that
# one left alone, nothing said
setup();
{
    my $uuid = $ontap->vol('vm_100_disk_0')->{uuid};
    replace_volume();
    my ($res, $said) = teardown_of({ uuid => $uuid, empty => 1 });
    ok(other_kept(), 'an empty volume gone, the name another\'s: that one left alone, with its'
        . ' namespace');
    ok(!$ontap->calls_of('delete_volume'), '... nothing deleted');
    is($res, 1, '... the rollback\'s volume gone');
    is($said, '', '... nothing to say');
}

# -- the operation's namespace, not another's -------------------------------------------

# the namespace the caller knows is not the one inside: that one is
# another's, the volume left alone with it
setup();
{
    my $v = $ontap->vol('vm_100_disk_0');
    my ($res, $said) = teardown_of({ uuid => $v->{uuid}, ns => 'ns-mine' });
    ok($ontap->vol('vm_100_disk_0') && $ontap->vol('vm_100_disk_0')->{ns}, 'another namespace'
        . ' inside than the operation\'s: the volume left alone, with it');
    ok(!grep({ /^(?:delete_namespace|delete_volume|unmap)/ } @{$ontap->{calls}}),
        '... nothing deleted or unmapped');
    is($res, undef, '... said left');
    like($said, qr/^\Qrollback of volume 'vm_100_disk_0': a namespace is inside it, which the\E
        \Q operation rolled back did not make: left alone - check on ONTAP whose it is\E\n\z/x,
        '... with why');
}

# the operation's namespace not known: two inside cannot be told apart
setup();
{
    no warnings 'redefine';
    my $list = \&FakeOntap::list_namespaces;
    local *FakeOntap::list_namespaces = sub {
        my ($self) = @_;
        my $nss = $list->(@_);
        my $v = $self->vol('vm_100_disk_0');
        push @$nss, { uuid => 'ns-two', name => '/vol/vm_100_disk_0/two',
            location => { volume => { uuid => $v->{uuid}, name => $v->{name} } } } if $v;
        return $nss;
    };
    use warnings 'redefine';
    my ($res, $said) = teardown_of(undef);
    ok($ontap->vol('vm_100_disk_0'), 'two namespaces inside, the operation\'s not known: the'
        . ' volume left alone');
    ok(!grep({ /^(?:delete_namespace|delete_volume|unmap)/ } @{$ontap->{calls}}),
        '... nothing deleted or unmapped');
    like($said, qr/a namespace is inside it, which the operation rolled back did not make/,
        '... said');
}

# a namespace mapped where the operation mapped none: not the operation's
setup();
{
    my $v = $ontap->vol('vm_100_disk_0');
    $v->{ns}{maps} = ['other'];
    my ($res, $said) = teardown_of({ uuid => $v->{uuid}, unmapped => 1 });
    ok($ontap->vol('vm_100_disk_0') && join(',', @{ $v->{ns}{maps} }) eq 'other', 'the only'
        . ' namespace inside mapped, the operation having mapped none: left alone, mapped');
    ok(!grep({ /^(?:delete_namespace|delete_volume|unmap)/ } @{$ontap->{calls}}),
        '... nothing deleted or unmapped');
    like($said, qr/^\Qrollback of volume 'vm_100_disk_0': the namespace inside it is mapped,\E
        \Q which the operation rolled back did not do: left alone - check on ONTAP whose it is\E
        \n\z/x, '... said');
}

# ... mapped nowhere: the operation's, deleted with the volume
setup();
{
    my $v = $ontap->vol('vm_100_disk_0');
    my ($res, $said) = teardown_of({ uuid => $v->{uuid}, unmapped => 1 });
    ok(!$ontap->vol('vm_100_disk_0'), 'the only namespace inside mapped nowhere: deleted, with'
        . ' the volume');
    ok(scalar($ontap->calls_of('delete_namespace')), '... the namespace first');
    is($said, '', '... nothing to say');
}

# the operation's namespace, taken at a first attempt for the only one inside
# (mapped nowhere), deleted, the volume delete refused: one made since, even
# mapped nowhere, is another's, which the second attempt leaves alone
setup();
{
    my $v = $ontap->vol('vm_100_disk_0');
    my $uuid = $v->{uuid};
    no warnings 'redefine';
    my $n = 0;
    local *FakeOntap::delete_volume = sub {
        my ($self, $u) = @_;
        $self->_call('delete_volume', $u, 1);
        if (!$n++) {
            $self->{vols}{$u}{ns} = { uuid => 'ns-new', name => '/vol/vm_100_disk_0/new' };
        }
        die "ONTAP API error (409) on DELETE /api/storage/volumes/$u: busy (code 1)\n";
    };
    use warnings 'redefine';
    my ($res, $said) = teardown_of({ uuid => $uuid, unmapped => 1 });
    my $left = $ontap->vol('vm_100_disk_0');
    ok($left && $left->{ns} && $left->{ns}{uuid} eq 'ns-new', 'a namespace made in the volume'
        . ' after the operation\'s was deleted: left alone, with the volume')
        or diag(join("\n", @{$ontap->{calls}}));
    is(scalar(my @d = $ontap->calls_of('delete_namespace')), 1, '... one namespace deleted, the'
        . ' operation\'s');
    like($said, qr/a namespace is inside it, which the operation rolled back did not make/,
        '... said');
}

# a delete whose reply is lost after ONTAP deleted the volume, as the client
# finds it: gone, nothing to say
setup();
{
    my $v = $ontap->vol('vm_100_disk_0');
    no warnings 'redefine';
    local *FakeOntap::delete_volume = sub {
        my ($self, $u) = @_;
        $self->_call('delete_volume', $u, 1);
        delete $self->{vols}{$u};
        $self->{delete_left} = 'gone';
        die "cannot reach ONTAP API at https://10.0.0.2 on DELETE /api/storage/volumes/$u: read"
            . " timeout (the request may still have reached ONTAP: check whether it took effect"
            . " before retrying)\n";
    };
    use warnings 'redefine';
    my ($res, $said) = teardown_of({ uuid => $v->{uuid}, ns => $v->{ns}{uuid} });
    is($res, 1, 'a delete whose reply was lost, the volume gone as the client found: gone');
    unlike($said, qr/could not be verified|incomplete/, '... nothing said left') or diag($said);
}

done_testing();
