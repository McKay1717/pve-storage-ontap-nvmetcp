#!/usr/bin/perl

# mgmt_ip host names ONTAP's management web server refuses: it checks the
# HTTP Host header strictly and answers '400 Bad Request' when the last label
# of a host name does not start with a letter, or when digits and dots are no
# valid IPv4 address. 'pvesm add' refuses them before saving anything; an
# existing storage only gets a warning, at most hourly per process. Needs
# PVE::Storage; nothing touches ONTAP or /etc/pve.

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
my $problem = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_mgmt_host_problem;

for my $ok (qw(10.0.0.2 192.0.2.10 fd00::2 2001:db8::1 ::1 ::ffff:192.0.2.10 ontap1
    svm1.example.com svm-1.lab.Example svm1.example.com. 25lab.example.com a.b-c a.b.example))
{
    is($problem->($ok), undef, "'$ok' accepted");
}

my %bad = (
    'SVM-25LAMS-NVME-01.25lams' => "('25lams') does not start with a letter",
    'svm.25lams' => "('25lams') does not start with a letter",
    'svm1.lab.1x' => "('1x') does not start with a letter",
    'svm1.lab.1x.' => "('1x') does not start with a letter",
    'svm1.123' => "('123') does not start with a letter",
    '10.0.0' => 'is made of digits and dots but is no valid IPv4 address',
    '010.0.0.1' => 'is made of digits and dots but is no valid IPv4 address',
    '1234' => 'is made of digits and dots but is no valid IPv4 address',
);
for my $host (sort keys %bad) {
    like($problem->($host), qr/\Q$bad{$host}\E$/, "'$host' refused");
}

# -- pvesm add ----------------------------------------------------------

my (@saved, $built);
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_save_secret = sub { push @saved, $_[1] };
local *PVE::Storage::OntapNvmeTcp::Api::new = sub { $built++; die "no client in this test\n" };
use warnings 'redefine';

my $scfg = {
    type => 'ontapnvme', mgmt_ip => 'svm1.25lab', username => 'pve', vserver => 'svm1',
    subsystem => 'pve', aggregate => 'aggr1',
};
eval { $class->on_add_hook('ontaptest', $scfg, password => 'pw') };
is($@, "mgmt_ip: the last label of host name 'svm1.25lab' ('25lab') does not start with a"
    . " letter. ONTAP's web server rejects such a name in the HTTP Host header with '400 Bad"
    . " Request' before the REST API sees the request: use the management LIF's IP address,"
    . " or a name whose top-level label starts with a letter\n", 'add refused with the remedy');
is(scalar(@saved), 0, '... before any secret is saved');
ok(!$built, '... and before ONTAP is asked');

# -- existing storage: a warning, hourly --------------------------------

my @warnings;
local $SIG{__WARN__} = sub { push @warnings, $_[0] };
my $check = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_warn_config_problems;
$check->($scfg, 'ontaptest');
$check->($scfg, 'ontaptest');
is(scalar(@warnings), 1, 'existing storage: warned once');
like($warnings[0], qr/^storage 'ontaptest': mgmt_ip: the last label of host name 'svm1\.25lab'/,
    '... naming the storage');
$check->({ %$scfg, mgmt_ip => '10.0.0.2' }, 'ontaptest2');
is(scalar(@warnings), 1, 'an IP literal: no warning');

done_testing();
