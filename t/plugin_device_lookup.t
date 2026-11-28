#!/usr/bin/perl

# A namespace is found by its UUID in sysfs first, which costs no device I/O;
# 'nvme netapp ontapdevices' (admin commands to every NVMe device of the node)
# only runs when sysfs has no match, and matches by UUID only: the namespace
# path it reports is not unique across SVMs and storages. Partitions and the
# hidden per-path nodes of native multipath never match. sysfs is a tree in a
# temporary directory and nvme-cli a stand-in; nothing touches a device.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use File::Path qw(make_path);
use File::Temp ();
use Test::More;

BEGIN {
    eval {
        require PVE::Storage;
        require PVE::Storage::Custom::OntapNvmeTcpPlugin;
        1;
    } or plan skip_all => 'needs PVE::Storage and the PVE modules it loads (a PVE node)';
}

use NoPmxcfs;

my $sys = File::Temp::tempdir(CLEANUP => 1);
$PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = $sys;

sub attr {
    my ($dev, $name, $value) = @_;

    make_path("$sys/class/block/$dev");
    PVE::Tools::file_set_contents("$sys/class/block/$dev/$name", "$value\n");
}

my $u1 = '0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0';
my $u2 = '11111111-2222-3333-4444-555555555555';
my $u3 = '99999999-8888-7777-6666-555555555555';
(my $u2_hex = $u2) =~ s/-//g;

attr('nvme0n1', 'nguid', '00000000000000000000000000000000');
attr('nvme0n1', 'uuid', $u1);
attr('nvme1n2', 'uuid', uc($u2_hex)); # case and dashes do not matter
attr('nvme1n2p1', 'uuid', $u3);       # a partition
attr('nvme2c2n1', 'uuid', $u3);       # a hidden per-path node

# the runner of 'nvme netapp ontapdevices' itself, before its stand-in
my $run_json = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_run_json_cmd;

my (@cmds, @secs, $json);
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_run_json_cmd = sub {
    my ($cmd, $timeout) = @_;
    push @cmds, join(' ', @$cmd);
    push @secs, $timeout;
    return $json;
};
use warnings 'redefine';

my $find = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_find_nvme_device_for_namespace;

is($find->($u1), '/dev/nvme0n1', 'found in sysfs by uuid');
is($find->($u2), '/dev/nvme1n2', '... whatever the case and dashes');
is(scalar(@cmds), 0, '... without running nvme-cli');

$json = {
    ONTAPdevices => [
        # the volume path of the namespace looked for, but another UUID: no match
        { Device => '/dev/nvme5n1', Vserver => 'svm2', UUID => $u1,
            Namespace_Path => '/vol/vm_100_disk_0/vm_100_disk_0' },
        { Device => '/dev/nvme6n1;x', UUID => $u3 },
        { Device => '/dev/nvme7n1', UUID => $u3, Namespace_Path => '/vol/v/v' },
    ],
};
is($find->($u3), '/dev/nvme7n1', 'not in sysfs: found by nvme-cli, by UUID');
is_deeply(\@cmds, ['nvme netapp ontapdevices -o json'], '... ontapdevices only, no nvme list');

@cmds = ();
is($find->('aaaaaaaa-0000-0000-0000-000000000000'), undef, 'nowhere: undef');
is(scalar(@cmds), 1, '... after one nvme-cli run');

$json = [{ Device => '/dev/nvme7n1', UUID => $u3 }];
is($find->($u3), undef, 'reply without ONTAPdevices: ignored');
$json = undef;
is($find->($u3), undef, 'nvme-cli failing: undef');
is($find->(''), undef, 'no UUID: undef');
is_deeply([grep { $_ != 15 } @secs], [], 'nvme-cli gets 15 s each time');

# -- why the command gave nothing usable ---------------------------------

# what run_command does with it: its output lines and those on stderr, or
# the error it dies with
my ($out, $err_lines, $died, %ran);
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::run_command = sub {
        my ($cmd, %o) = @_;
        %ran = (cmd => join(' ', @$cmd), timeout => $o{timeout});
        $o{errfunc}->($_) for @{ $err_lines // [] };
        die $died if defined($died);
        $o{outfunc}->($_) for @{ $out // [] };
        return 0;
    };

    my $why;
    my $cmd = ['nvme', 'netapp', 'ontapdevices', '-o', 'json'];
    $out = ['{"ONTAPdevices":', '[]}'];
    is_deeply($run_json->($cmd, 30, \$why), { ONTAPdevices => [] }, 'output read as JSON');
    is($why, undef, '... nothing to say');
    is_deeply(\%ran, { cmd => 'nvme netapp ontapdevices -o json', timeout => 30 },
        '... run with the timeout given');
    $run_json->($cmd);
    is($ran{timeout}, 10, '... 10 s without one');

    $died = "command 'nvme netapp ontapdevices -o json' failed: got timeout\n";
    is($run_json->($cmd, 30, \$why), undef, 'out of time: undef');
    is($why, 'no answer within 30 s', '... said');

    $died = "command 'nvme netapp ontapdevices -o json' failed: exit code 1\n";
    is($run_json->($cmd, 30, \$why), undef, 'failing: undef');
    is($why, 'exit code 1', '... with what it failed with');
    is($run_json->($cmd, 30), undef, '... for a caller that does not ask why too');

    ($died, $out) = (undef, []);
    $run_json->($cmd, 30, \$why);
    is($why, 'it printed nothing', 'no output: said');
    $out = ['No ONTAP devices found'];
    is($run_json->($cmd, 30, \$why), undef, 'output that is not JSON: undef');
    is($why, 'its output is not JSON', '... said');

    # the last line on stderr goes with the reason: nvme-cli 2.x succeeds
    # without output when no ONTAP namespace device answers its Identify
    ($out, $err_lines) = ([], ['', 'No ontapdevices detected', '  ']);
    is($run_json->($cmd, 30, \$why), undef, 'no output, a line on stderr: undef');
    is($why, 'it printed nothing: No ontapdevices detected', '... said, with that line');
    ($died, $err_lines) = ("command 'nvme netapp ontapdevices -o json' failed: exit code 22\n",
        ['NetApp: unknown command', 'Invalid sub-command']);
    $run_json->($cmd, 30, \$why);
    is($why, 'exit code 22: Invalid sub-command', 'failing: what it failed with and its last line');
    $err_lines = undef;
    $died = undef;
}

# what a VM start says of each case (see _find_dev_inband)
my $failure = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_ontapdevices_failure;
like($failure->('no answer within 30 s'),
    qr/^\Q'nvme netapp ontapdevices' gave no answer within 30 s: it asks every NVMe namespace\E
    \Q device of this node, and one of them does not answer.\E/x,
    'out of time: a device that does not answer, not the plugin');
is($failure->('it printed nothing: No ontapdevices detected'),
    "'nvme netapp ontapdevices' found no ONTAP namespace device that answers on this node"
        . " (it printed nothing: No ontapdevices detected)",
    'nothing printed: no ONTAP namespace device that answers, not the plugin');
is($failure->('exit code 22: Invalid sub-command'),
    "'nvme netapp ontapdevices' failed (exit code 22: Invalid sub-command): nvme-cli's NetApp"
        . " plugin is needed", 'failed: the plugin');
is($failure->(undef),
    "'nvme netapp ontapdevices' failed (no reason known): nvme-cli's NetApp plugin is needed",
    'no reason: the plugin');

done_testing();
