#!/usr/bin/perl

# A linked clone on a busy array: the map of its namespace is a write, sent
# only with write_floor() seconds of the 38 s budget left, so each request
# before it takes time the clone's POST could have had. The plugin makes no
# more requests before the map than 1.4-6 did (the base's namespace name is
# read only when the clone shows a namespace it must be told from), and a
# clone whose POST takes as long as 1.4-6 allowed is still done. The test
# clock counts each call: GETs $GET s, writes 1 s, the clone POST $POST s,
# the map 6 s. Runs against an in-memory ONTAP (t/lib/FakeOntap.pm).
use strict;
use warnings;
our $NOW;
BEGIN {
    *CORE::GLOBAL::time = sub () { return $main::NOW // CORE::time() };
    *CORE::GLOBAL::sleep = sub {
        return CORE::sleep($_[0]) if !defined($main::NOW);
        $main::NOW += $_[0];
        return $_[0];
    };
}
use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";
use Test::More;
BEGIN {
    eval { require PVE::Storage; require PVE::Storage::Custom::OntapNvmeTcpPlugin; 1 }
        or plan skip_all => 'needs PVE';
}
use FakeOntap;
use NoPmxcfs;
my $P = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $scfg = { type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve',
    snapshot_policy => 'hourly' };
my ($ontap, %COST, $GET);
{
    no warnings 'redefine';
    for my $m (grep { /^(?:create|delete|set|map|unmap|clone|get|list)_|^(?:add|remove)_.*consistency/ }
        sort keys %FakeOntap::)
    {
        next if $m =~ /^delete_(?:refused_for|left_state)\z/;
        my $orig = FakeOntap->can($m) or next;
        my $write = $m !~ /^(?:get|list)_/;
        no strict 'refs';
        *{"FakeOntap::$m"} = sub {
            if (defined($NOW)) {
                my $end = $PVE::Storage::OntapNvmeTcp::Api::LOCK_END;
                my $need = $write ? PVE::Storage::OntapNvmeTcp::Api::write_floor() : 1;
                die "ONTAP time budget exhausted, $m not sent\n"
                    if defined($end) && int($end - time()) < $need;
                $NOW += $COST{$m} // ($write ? 1 : $GET);
            }
            return $orig->(@_);
        };
    }
}
no warnings 'redefine';
local *PVE::Cluster::cfs_lock_domain = \&NoPmxcfs::run_locked;
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { sleep($_[0]) };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_rescan = sub { };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::find_free_diskname = sub { 'vm-100-disk-1' };
use warnings 'redefine';
my $warnings = '';
local $SIG{__WARN__} = sub { $warnings .= $_[0] };
for my $c ([1, 15, 0, 0], [2, 7, 0, 0], [2, 8, 0, 0], [2, 8, 1, 0], [2, 9, 0, 1], [2, 10, 0, 1]) {
    my ($get, $post, $autodelete, $lag) = @$c;
    local $scfg->{snapshot_autodelete} = $autodelete;
    # ONTAP listing the new clone one read late by its name: the clone is
    # not looked up by its name at all (its namespace's place names it, and
    # the volume of that place is read by its UUID), so no read is added
    $ontap = FakeOntap->new($lag ? (lag => { get_volume_uuid => $lag, get_volume_identity => $lag })
        : ());
    $ontap->add_volume('vm_100_disk_0');
    $ontap->add_cg('pve_cg_vm_100', 'vm_100_disk_0');
    $ontap->add_volume('base_900_disk_0',
        ns => { uuid => 'ns-base', name => '/vol/base_900_disk_0/vm_900_disk_0' });
    $ontap->put_snapshot('base_900_disk_0', 'pve_base');
    %COST = (clone_volume => $post, map_namespace_to_subsystem => 6);
    $GET = $get;
    $NOW = 1_800_000_000;
    my $r = eval { $P->clone_image($scfg, 'st1', 'base-900-disk-0', 100) };
    my $err = $@;
    $NOW = undef;
    my @before = ();
    for my $call (@{$ontap->{calls}}) { last if $call =~ /^map_namespace/; push @before, $call if $call =~ /^(?:get|list)_/ }
    is($r, 'base-900-disk-0/vm-100-disk-1', "GETs of ${get} s, a clone POST of ${post} s"
        . ($autodelete ? ', snapshot autodelete set' : '')
        . ($lag ? ', the clone listed one read late by its name' : '')
        . ': the linked clone is done') or diag("$err; warnings: $warnings");
    is(scalar(@before), 5, '... with 5 reads before the map, as 1.4-6 '
        . ($autodelete ? '(6 with the autodelete set)' : 'made'))
        or diag(join("\n", @before));
    $warnings = '';
}

# the clone's volume showing its comment one read late (by its namespace's
# place): one read and a 1 s pause more before the map, which the budget
# still affords for a moderately slow array
{
    $ontap = FakeOntap->new();
    $ontap->add_volume('vm_100_disk_0');
    $ontap->add_cg('pve_cg_vm_100', 'vm_100_disk_0');
    $ontap->add_volume('base_900_disk_0',
        ns => { uuid => 'ns-base', name => '/vol/base_900_disk_0/vm_900_disk_0' });
    $ontap->put_snapshot('base_900_disk_0', 'pve_base');
    %COST = (clone_volume => 8, map_namespace_to_subsystem => 6);
    $GET = 1;
    my $n = 0;
    no warnings 'redefine';
    my $timed = \&FakeOntap::get_volume_identity_by_uuid;
    local *FakeOntap::get_volume_identity_by_uuid = sub {
        my $id = $timed->(@_);
        return $id && !$n++ ? { %$id, comment => undef } : $id;
    };
    use warnings 'redefine';
    $NOW = 1_800_000_000;
    my $r = eval { $P->clone_image($scfg, 'st1', 'base-900-disk-0', 100) };
    my $err = $@;
    $NOW = undef;
    my @before = ();
    for my $call (@{$ontap->{calls}}) { last if $call =~ /^map_namespace/; push @before, $call if $call =~ /^(?:get|list)_/ }
    is($r, 'base-900-disk-0/vm-100-disk-1', 'GETs of 1 s, a clone POST of 8 s, the clone\'s'
        . ' comment shown one read late: the linked clone is done') or diag("$err; warnings: $warnings");
    is(scalar(@before), 6, '... with 6 reads before the map (one more)') or diag(join("\n", @before));
    $warnings = '';
}

done_testing();
