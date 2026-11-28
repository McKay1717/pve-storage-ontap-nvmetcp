#!/usr/bin/perl

# storage_prefix: its syntax is checked at 'pvesm add' (ONTAP volume names),
# it cannot be changed afterwards, and a second storage of the cluster with
# the prefix of another on the same SVM (by UUID) is refused, as is one whose
# namesake cannot be reached to tell. Volumes named like the new storage's
# that no storage claims are only a warning. Storages configured before only
# get a warning from status(), at most hourly. The REST clients are replaced
# by stand-ins; nothing touches ONTAP or /etc/pve.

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
use TypeSchema qw(type_props);

# SVM UUID by mgmt_ip (undef: unreachable), volumes of every SVM
our (%UUID, @VOLUMES);

package FakePrefixApi {
    our @asked;

    sub new { my ($class, %o) = @_; return bless {%o}, $class }
    sub with_deadline { return $_[2]->() }
    sub with_timeout { return $_[2]->() }

    sub get_svm_uuid {
        my ($self) = @_;
        push @asked, $self->{mgmt_ip};
        return $main::UUID{ $self->{mgmt_ip} }
            // die "cannot reach ONTAP API at https://$self->{mgmt_ip} on GET /api/svm/svms\n";
    }

    sub list_volumes_create_time {
        my ($self, $pattern) = @_;
        (my $re = quotemeta($pattern)) =~ s/\\\*/.*/g;
        return [map { { name => $_ } } grep { /^$re$/ } @main::VOLUMES];
    }

    sub aggregate_exists { return 1 }
    sub get_subsystem { return { uuid => 's1' } }
    sub get_subsystem_host { return { nqn => $_[2] } }
}

my $class = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my (@saved, @deleted, %ids);

no warnings 'redefine';
local *PVE::Storage::OntapNvmeTcp::Api::new = sub { shift; return FakePrefixApi->new(@_) };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub {
    my ($scfg) = @_;
    return FakePrefixApi->new(%$scfg);
};
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_save_secret = sub { push @saved, $_[1] };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_delete_secret = sub { push @deleted, $_[1] };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_host_nqn = sub { return 'nqn.host' };
local *PVE::Storage::config = sub { return { ids => \%ids } };
use warnings 'redefine';

# -- syntax ---------------------------------------------------------------

my $problem = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_prefix_problem;
for my $ok (undef, '', 'p1_', '_x', 'A9_b', 'x' x 64) {
    is($problem->($ok), undef, 'prefix ' . (defined($ok) ? "'$ok'" : 'unset') . ' accepted');
}
for my $bad ('1p_', 'p-1', 'p.1', 'p 1', "p\n") {
    like($problem->($bad), qr/must start with a letter or '_' and contain only letters, digits/,
        "prefix '" . ($bad =~ s/\n/\\n/r) . "' refused");
}
like($problem->('x' x 65), qr/is longer than 64 characters$/, '65 characters refused');

my %base = (
    type => 'ontapnvme', mgmt_ip => '10.0.0.1', username => 'pve', vserver => 'svm1',
    subsystem => 'pve', aggregate => 'aggr1',
);

sub add {
    my (%scfg) = @_;

    (@saved, @deleted, @FakePrefixApi::asked) = ();
    my $scfg = { %base, %scfg };
    $ids{new} = $scfg; # PVE has put the new storage in the config already
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    my $ok = eval { $class->on_add_hook('new', $scfg, password => 'pw'); 1 };
    delete $ids{new};
    return ($ok ? undef : $@, join('', @warnings));
}

my ($err, $warn) = add(storage_prefix => 'p-1');
is($err, "storage_prefix 'p-1' must start with a letter or '_' and contain only letters,"
    . " digits and '_' (ONTAP volume names cannot contain anything else)\n",
    'add: malformed prefix refused');
is(scalar(@saved), 0, '... before any secret is saved');

# -- fixed --------------------------------------------------------------

# PVE::Storage registers an installed plugin itself; one loaded from the
# sources is registered here
if (!eval { PVE::Storage::Plugin->lookup('ontapnvme') }) {
    $class->register();
    PVE::Storage::Plugin->init();
}
eval { $class->check_config('st1', { storage_prefix => 'p2_' }, 0, 1) };
like($@, qr/^can't change value of fixed parameter 'storage_prefix'/, 'prefix cannot change');
ok(type_props(PVE::Storage::Plugin->createSchema(), 'ontapnvme')->{storage_prefix},
    '... is in the create schema');
ok(!type_props(PVE::Storage::Plugin->updateSchema(), 'ontapnvme')->{storage_prefix},
    '... and is not in the update schema');
ok(eval { $class->check_config('st1', { %base, storage_prefix => 'p2_' }, 1, 1) },
    '... but is set at creation');

# -- a second storage with the prefix on the SVM ---------------------------

%UUID = ('10.0.0.1' => 'uuid-A', '10.0.0.2' => 'uuid-A', '10.0.0.3' => 'uuid-B');

%ids = (st1 => { %base, mgmt_ip => '10.0.0.2', vserver => 'SVM1', storage_prefix => 'p1_' });
($err) = add(storage_prefix => 'p1_');
is($err, "storage 'st1' already has storage_prefix 'p1_' on SVM 'svm1': two storages with"
    . " one prefix on one SVM see, and can delete, each other's volumes and share the VMs'"
    . " consistency groups. Choose another storage_prefix\n",
    'same prefix on the same SVM (another LIF, name case) refused');
# (the NVMe secret files an earlier storage of the ID may have left are
# cleared first, see on_add_hook)
is_deeply(\@deleted, [qw(dhchap dhchapc tlspsk pw dhchap dhchapc tlspsk)], '... secrets dropped');

$ids{st1}{disable} = 1;
($err) = add(storage_prefix => 'P1_');
like($err, qr/^storage 'st1' already has storage_prefix 'P1_'/, '... disabled one and case too');

%ids = (st1 => { %base, mgmt_ip => '10.0.0.3' });
($err) = add();
ok(!defined($err), 'same SVM name on another cluster: accepted') or diag($err);

%ids = (st1 => { %base, mgmt_ip => '10.0.0.9' });
($err) = add();
like($err, qr/^storage 'st1' also has no storage_prefix on an SVM named 'svm1', and whether/,
    'namesake unreachable: refused');
like($err, qr/\(cannot reach ONTAP API at https:\/\/10\.0\.0\.9 on GET \/api\/svm\/svms\): two/,
    '... saying why');

%ids = (
    st1 => { %base, storage_prefix => 'p2_' },
    st2 => { %base, vserver => 'svm2' },
    st3 => { %base, type => 'nfs' },
);
($err) = add();
ok(!defined($err), 'other prefix, other SVM name, other type: accepted') or diag($err);
is_deeply(\@FakePrefixApi::asked, ['10.0.0.1'], '... without asking them anything');
%ids = ();

# -- volumes nobody claims --------------------------------------------------

@VOLUMES = qw(p1_vm_100_disk_0 p1_base_101_disk_0 p1_vm_102_state_x p1_vm_100_disk_1_1234
    p1_other vm_100_disk_0 p2_vm_100_disk_0);
($err, $warn) = add(storage_prefix => 'p1_');
ok(!defined($err), 'volumes named like the storage\'s: accepted') or diag($err);
is($warn, "SVM 'svm1' already holds 3 volume(s) named like this storage's (p1_base_101_disk_0,"
    . " p1_vm_100_disk_0, p1_vm_102_state_x), which no other storage of this cluster with"
    . " storage_prefix 'p1_' claims: they are a removed storage's (fine if it is added again)"
    . " or another PVE cluster's. Two PVE clusters must not share a prefix on one SVM\n",
    '... with a warning');
($err, $warn) = add(storage_prefix => 'p3_');
is($warn, '', 'none: no warning');
@VOLUMES = ();

# -- storages configured before: a warning from status() --------------------

my $check = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_warn_prefix_collisions;
my @warnings;
local $SIG{__WARN__} = sub { push @warnings, $_[0] };

my $st1 = { %base, storage_prefix => 'p1_' };
%ids = (st1 => $st1, st2 => { %base, mgmt_ip => '10.0.0.2', storage_prefix => 'p1_' });
$check->(FakePrefixApi->new(%$st1), $st1, 'st1');
is(scalar(@warnings), 1, 'existing collision: warned');
like($warnings[0], qr/^storage 'st1': storage 'st2' has storage_prefix 'p1_' on the same SVM: /,
    '... naming both');
$check->(FakePrefixApi->new(%$st1), $st1, 'st1');
is(scalar(@warnings), 1, '... at most hourly');

$st1->{mgmt_ip} = '10.0.0.9'; # st1 unreachable from st2's activation
$check->(FakePrefixApi->new(%{ $ids{st2} }), $ids{st2}, 'st2');
$st1->{mgmt_ip} = '10.0.0.1';
like($warnings[1], qr/^storage 'st2': storage 'st1' has storage_prefix 'p1_' on an SVM named/,
    'cannot tell: warned too');
like($warnings[1], qr/\(whether it is the same could not be checked\)/, '... saying so');

my $st4 = { %base, mgmt_ip => '10.0.0.3', storage_prefix => 'p1_' };
%ids = (st1 => $st1, st4 => $st4, st6 => { %$st1, mgmt_ip => '10.0.0.9', disable => 1 });
@warnings = ();
@FakePrefixApi::asked = ();
$check->(FakePrefixApi->new(%$st4), $st4, 'st4');
is(scalar(@warnings), 0, 'another cluster\'s SVM of that name: no warning');
ok(!grep({ $_ eq '10.0.0.9' } @FakePrefixApi::asked), 'a disabled namesake is not asked');

my $st5 = { %base, mgmt_ip => '10.0.0.3', storage_prefix => 'p-5' };
PVE::Storage::Custom::OntapNvmeTcpPlugin::_warn_config_problems($st5, 'st5');
like($warnings[0], qr/^storage 'st5': storage_prefix 'p-5' must start with a letter or '_'/,
    'malformed prefix of an existing storage: warned');

done_testing();
