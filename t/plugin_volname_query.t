#!/usr/bin/perl

# A volume name never reaches ONTAP as a query pattern. ONTAP reads a query
# value as a pattern ('*' matches anything, '|' joins alternatives, '!'
# negates), and PVE lets a user who may edit a VM's disks attach any volume
# whose name parse_volname gives that VM as its owner. Up to 1.4-7 a VM state
# name took anything after vm-N-state-, so vm-100-state-x|*vm_200_disk_0 was
# VM 100's, and its lookups found VM 200's disk: path() handed it out and
# free_image deleted it. The in-memory ONTAP below answers like ONTAP does,
# operators included; LWP is replaced, nothing goes on the network.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use File::Path qw(make_path);
use File::Temp ();
use HTTP::Response;
use JSON;
use Test::More;
use URI;

BEGIN {
    eval { require PVE::Storage; require PVE::Storage::Custom::OntapNvmeTcpPlugin; 1 }
        or plan skip_all => 'needs PVE::Storage';
}
use NoPmxcfs;

my $class = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $storeid = 'ontaptest';
my $scfg = { type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1', subsystem => 'pve',
    username => 'pve', storage_prefix => 'p1_', ontap_portal => '10.0.0.9' };

my $NSV = '11111111-2222-3333-4444-555555555555';   # VM 200's namespace (the victim)
my $NSS = '99999999-8888-7777-6666-555555555555';   # VM 100's own RAM state
my %vols = (
    p1_vm_200_disk_0 => 'vol-victim-200',
    p1_vm_100_state_snap1 => 'vol-state-100',
);
my %nss = (
    '/vol/p1_vm_200_disk_0/p1_vm_200_disk_0' => { uuid => $NSV, size => 34359738368 },
    '/vol/p1_vm_100_state_snap1/p1_vm_100_state_snap1' => { uuid => $NSS, size => 4294967296 },
);

# ONTAP's query operators, as NetApp documents them for collection GETs
sub q_match {
    my ($query, $value) = @_;

    for my $alt (split(/\|/, $query, -1)) {
        my $neg = $alt =~ s/\A!//;
        my $re = join('.*', map { quotemeta } split(/\*/, $alt, -1));
        my $hit = $value =~ /\A$re\z/ ? 1 : 0;
        return 1 if $neg ? !$hit : $hit;
    }

    return 0;
}

my (@gets, @writes);
{
    no warnings 'redefine';
    *LWP::UserAgent::request = sub {
        my ($ua, $req) = @_;

        my $uri = URI->new($req->uri);
        my %q = $uri->query_form;
        my $path = $uri->path;
        my $body = { records => [] };
        if ($req->method ne 'GET') {
            push @writes, $req->method . " $path";
            $body = {};
        }
        else {
            push @gets, "$path" . (defined($q{name}) ? " name=$q{name}" : '');
        }
        if ($req->method eq 'GET' && $path eq '/api/storage/volumes') {
            $body = { records => [map { { name => $_, uuid => $vols{$_} } }
                grep { !defined($q{name}) || q_match($q{name}, $_) } sort keys %vols] };
        }
        elsif ($req->method eq 'GET' && $path eq '/api/storage/namespaces') {
            $body = { records => [map { { name => $_, uuid => $nss{$_}{uuid},
                space => { size => $nss{$_}{size}, used => 0 }, status => { state => 'online' } } }
                grep { !defined($q{name}) || q_match($q{name}, $_) } sort keys %nss] };
        }
        elsif ($req->method eq 'GET' && $path eq '/api/protocols/nvme/subsystem-maps') {
            $body = { records => [{ subsystem => { uuid => 'sub-pve', name => 'pve' },
                namespace => { uuid => $q{'namespace.uuid'} } }] };
        }
        my $r = HTTP::Response->new(200, 'OK', ['Content-Type' => 'application/json'],
            encode_json($body));
        $r->request($req);
        return $r;
    };
}

# sysfs: this node sees both namespaces through the storage's subsystem
my $sys = File::Temp::tempdir(CLEANUP => 1);
make_path("$sys/class/nvme");
for my $dev ([nvme7n1 => $NSV], [nvme8n1 => $NSS]) {
    make_path("$sys/class/block/$dev->[0]/device");
    open(my $fh, '>', "$sys/class/block/$dev->[0]/uuid") or die;
    print $fh "$dev->[1]\n";
    close($fh);
    open($fh, '>', "$sys/class/block/$dev->[0]/device/subsysnqn") or die;
    print $fh "nqn.1992-08.com.netapp:sn.abc:subsystem.pve\n";
    close($fh);
}
$PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = $sys;

PVE::Storage::Custom::OntapNvmeTcpPlugin::_save_password($storeid, 'not-a-real-password');
no warnings 'redefine';
local *PVE::Cluster::cfs_lock_domain = \&NoPmxcfs::run_locked;
use warnings 'redefine';

# -- the names PVE gives RAM state volumes still parse -------------------------

for my $ok ('vm-100-state-snap1', 'vm-100-state-suspend-2026-11-18', 'vm-100-state-Before_upgrade-2') {
    my @p = $class->parse_volname($ok);
    is_deeply([@p[0, 1, 2]], ['images', $ok, 100], "parse_volname('$ok'): VM 100's state");
}

# the fake answers an exact name like ONTAP does: VM 100's own state is found
@gets = ();
my ($path, $owner) = $class->path($scfg, 'vm-100-state-snap1', $storeid);
is($path, '/dev/nvme8n1', "path() of VM 100's own state: its device");
is($owner, 100, '... a volume of VM 100');

# -- a name holding a query operator is refused before anything reaches ONTAP --

my @evil = ('vm-100-state-x|*vm_200_disk_0', 'vm-100-state-*', 'vm-100-state-x|!y',
    "vm-100-state-snap1\n",
    'vm-100-state-a<b', 'vm-100-state-a>b', 'vm-100-state-1..9', 'vm-100-state-a b',
    "vm-100-state-a\nb", 'vm-100-state-a.b', 'vm-100-state-a/b', 'vm-100-state-');
for my $evil (@evil) {
    (my $shown = $evil) =~ s/\n/\\n/g;
    eval { $class->parse_volname($evil) };
    like($@, qr/\Aunable to parse ONTAP NVMe volume name/, "parse_volname('$shown'): refused");

    @gets = (); @writes = ();
    for my $call (
        [path => sub { $class->path($scfg, $evil, $storeid) }],
        [volume_size_info => sub { $class->volume_size_info($scfg, $storeid, $evil) }],
        [free_image => sub { $class->free_image($storeid, $scfg, $evil) }],
        [alloc_image => sub { $class->alloc_image($storeid, $scfg, 100, 'raw', $evil, 1024 * 1024) }],
    ) {
        my ($what, $sub) = @$call;
        eval { $sub->() };
        ok($@, "$what('$shown'): fails");
    }
    is_deeply(\@writes, [], '... no write sent');
    is_deeply([grep { / name=/ } @gets], [], '... no lookup by that name sent');
}

# the crafted name of 1.4-7's report, in full: VM 200's disk stays untouched
@writes = ();
eval { $class->free_image($storeid, $scfg, 'vm-100-state-x|*vm_200_disk_0') };
ok(!(grep { m{/storage/volumes/vol-victim-200|subsystem-maps/sub-pve/\Q$NSV\E} } @writes),
    "VM 200's volume and map: never touched");

# a rename to such a name is refused too
@writes = ();
eval { $class->rename_volume($scfg, $storeid, 'vm-100-state-snap1', 100,
    'vm-100-state-x|*vm_200_disk_0') };
like($@, qr/\Aunable to parse ONTAP NVMe volume name/, 'rename_volume to a crafted name: refused');
is_deeply(\@writes, [], '... before any write');
for my $t (['vm-200-disk-0', 'another VM\'s name'],
    ['base-900-disk-0/vm-100-disk-1', 'a linked clone\'s compound name'])
{
    @writes = ();
    eval { $class->rename_volume($scfg, $storeid, 'vm-100-state-snap1', 100, $t->[0]) };
    like($@, qr/\Ainvalid target volume name '\Q$t->[0]\E' for VM 100/,
        "rename_volume to $t->[1]: refused");
    is_deeply(\@writes, [], '... before any write');
}

# -- behind parse_volname: the lookups refuse such a name themselves ---------

my $api = PVE::Storage::Custom::OntapNvmeTcpPlugin::_api($scfg, $storeid);
@gets = ();
eval { PVE::Storage::Custom::OntapNvmeTcpPlugin::_find_ns_for_volume($api,
    'p1_vm_100_state_x|*vm_200_disk_0') };
like($@, qr/\Arefusing to look up the namespace of volume/,
    'the namespace lookup of such a volume name: refused');
is_deeply(\@gets, [], '... before any request');
eval { $api->get_volume_identity('p1_vm_100_state_x|*vm_200_disk_0') };
like($@, qr/\Arefusing to look up volume/, 'the client\'s volume lookup: refused');
is_deeply(\@gets, [], '... before any request');

done_testing();
