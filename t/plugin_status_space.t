#!/usr/bin/perl

# status() warns, hourly per storage and node, while the aggregate (cluster
# mode) or the svm_capacity budget (svm_scoped) is at least 90% used. In
# svm_scoped mode it reuses the volume listing it sums for a minute, as long
# as the inputs stay the same, and never keeps a failed read. The REST
# client is a stand-in, the stamps go to a temporary directory; nothing
# touches ONTAP, /run or /etc/pve.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use File::Temp ();
use Test::More;

our $NOW;
BEGIN {
    *CORE::GLOBAL::time = sub () { return $main::NOW // CORE::time() };
}

BEGIN {
    eval {
        require PVE::Storage;
        require PVE::Storage::Custom::OntapNvmeTcpPlugin;
        1;
    } or plan skip_all => 'needs PVE::Storage and the PVE modules it loads (a PVE node)';
}

use NoPmxcfs;

package FakeSpaceApi {
    our ($aggr, $vols, $fail, @calls);

    sub with_timeout { return $_[2]->() }
    sub with_deadline { return $_[2]->() }

    sub get_aggregate_space {
        push @calls, 'get_aggregate_space';
        return $aggr;
    }

    sub get_svm_volume_space {
        push @calls, 'get_svm_volume_space';
        die $fail if $fail;
        return $vols;
    }
}

my $P = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR =
    File::Temp::tempdir(CLEANUP => 1) . '/run';

my $api = bless {}, 'FakeSpaceApi';
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { $api };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_housekeeping = sub { };
use warnings 'redefine';

sub status {
    my ($id, $scfg) = @_;

    @FakeSpaceApi::calls = ();
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    my @res = eval { $P->status($id, $scfg) };
    die $@ if $@;

    return (join('', @warnings), @res);
}

my %cluster = (
    type => 'ontapnvme', mgmt_ip => '10.0.0.1', vserver => 'svm1', subsystem => 'pve',
    aggregate => 'aggr1',
);
my %svm = (%cluster, svm_scoped => 1, storage_prefix => 'p1_');
my $GiB = 1024 * 1024 * 1024;

# -- cluster mode: the aggregate ------------------------------------------------

$NOW = 1_800_000_000;
$FakeSpaceApi::aggr = { total => 1000, free => 101, used => 899 };
my ($warn, @res) = status('f1', \%cluster);
is_deeply(\@res, [1000, 101, 899, 1], 'aggregate 89.9% used');
is($warn, '', '... no warning');

$FakeSpaceApi::aggr = { total => 1000, free => 100, used => 900 };
($warn) = status('f1', \%cluster);
is($warn, "storage 'f1': aggregate 'aggr1' is 90% full (900 of 1000 bytes): once it is"
    . " full, ONTAP refuses writes to every thin volume on it and VMs get I/O errors. Free"
    . " space on it or grow it\n", '90%: warned');
($warn) = status('f1', \%cluster);
is($warn, '', '... once an hour');
$NOW += 3599;
($warn) = status('f1', \%cluster);
is($warn, '', '... not before');
$NOW += 1;
($warn) = status('f1', \%cluster);
like($warn, qr/^storage 'f1': aggregate 'aggr1' is 90% full/, '... and again after it');

$FakeSpaceApi::aggr = { total => 0, free => 0, used => 0 };
($warn) = status('f2', \%cluster);
is($warn, '', 'empty aggregate figures: no warning');

# -- svm_scoped: the svm_capacity budget ------------------------------------------

$FakeSpaceApi::vols = { provisioned => 100 * $GiB, used => 95 * $GiB };
($warn, @res) = status('s1', { %svm, svm_capacity => 100 });
is_deeply(\@res, [100 * $GiB, 5 * $GiB, 95 * $GiB, 1], 'svm_scoped: 95% of svm_capacity');
is($warn, "storage 's1': 95% of its svm_capacity (100 GiB) is used: new disks are refused once"
    . " it is used up. This account cannot see how full the aggregate itself is: watch it on"
    . " ONTAP\n", '... warned');

($warn, @res) = status('s2', \%svm);
is_deeply(\@res, [100 * $GiB, 5 * $GiB, 95 * $GiB, 1], 'svm_scoped without svm_capacity');
is($warn, '', '... no warning (the total is only the volumes\' sizes)');

# -- svm_scoped: the volume listing is reused for a minute ---------------------

$NOW += 7200;
$FakeSpaceApi::vols = { provisioned => 100 * $GiB, used => 10 * $GiB };
(undef, @res) = status('c1', \%svm);
is_deeply(\@FakeSpaceApi::calls, ['get_svm_volume_space'], 'first poll lists the volumes');
$FakeSpaceApi::vols = { provisioned => 100 * $GiB, used => 20 * $GiB };
my (undef, @again) = status('c1', \%svm);
is_deeply(\@FakeSpaceApi::calls, [], 'next poll: no REST call');
is_deeply(\@again, \@res, '... same figures');
$NOW += 59;
status('c1', \%svm);
is(scalar(@FakeSpaceApi::calls), 0, '59 s later: still reused');
$NOW += 1;
(undef, @res) = status('c1', \%svm);
is_deeply(\@FakeSpaceApi::calls, ['get_svm_volume_space'], '60 s later: listed again');
is($res[2], 20 * $GiB, '... new figures');

(undef, @res) = status('c1', { %svm, svm_capacity => 50 });
is_deeply(\@FakeSpaceApi::calls, ['get_svm_volume_space'], 'svm_capacity changed: listed again');
is($res[0], 50 * $GiB, '... reported');

$FakeSpaceApi::fail = "cannot reach ONTAP API at https://10.0.0.1\n";
$NOW += 60;
(undef, @res) = status('c1', \%svm);
is_deeply(\@res, [0, 0, 0, 0], 'listing failed: inactive');
(undef, @res) = status('c1', \%svm);
is_deeply(\@FakeSpaceApi::calls, ['get_svm_volume_space'], '... not kept: asked again');
$FakeSpaceApi::fail = undef;

{
    # the pre-allocation check never takes the kept figures
    $FakeSpaceApi::vols = { provisioned => 100 * $GiB, used => 10 * $GiB };
    status('c2', { %svm, svm_capacity => 100 });
    $FakeSpaceApi::vols = { provisioned => 100 * $GiB, used => 99 * $GiB };
    @FakeSpaceApi::calls = ();
    eval {
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom(
            $api, { %svm, svm_capacity => 100 }, 2 * $GiB);
    };
    like($@, qr/^not enough space on storage/, 'pre-allocation check reads afresh');

    # ... skips a reading that fails, but not an API it cannot connect to
    my $check = sub {
        return eval {
            PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_alloc_headroom(
                $api, { %svm, svm_capacity => 100 }, 2 * $GiB);
            1;
        } ? '' : $@;
    };
    $FakeSpaceApi::fail = "cannot reach ONTAP API at https://10.0.0.1 on GET"
        . " /api/storage/volumes: read timeout\n";
    is($check->(), '', 'pre-allocation check, the listing without a reply: skipped');
    $FakeSpaceApi::fail = "ONTAP API error (403) on GET /api/storage/volumes at"
        . " https://10.0.0.1: not authorized for that command (code 6)\n";
    is($check->(), '', '... refused: skipped');
    $FakeSpaceApi::fail = "cannot reach ONTAP API at https://10.0.0.1 on GET"
        . " /api/storage/volumes: Can't connect to 10.0.0.1:443 (Connection timed out)\n";
    is($check->(), $FakeSpaceApi::fail, '... no connection to the API: the allocation fails on it');
    $FakeSpaceApi::fail = undef;
}

done_testing();
