#!/usr/bin/perl

# The warning before a FlexVol is full (_check_autosize_headroom, swept from
# status()): a volume that grows by itself is measured against its autosize
# ceiling, one that does not against its own size. ONTAP reports a ceiling
# for a volume whose autosize is off as well (120 % of its size): measured
# against it, a full volume stood at 83 % and the warning never came. A
# volume that does not grow is 105 % of its namespace: a disk written to
# its end leaves it nearly full too, and without a snapshot it cannot fill
# up, so that only a volume whose snapshots hold space is warned about; with
# a snapshot reserve, only when they hold more than it. Volumes that are not
# the storage's are left alone. Said once per volume and process, again
# after the volume recovered, or was replaced by a new one. The text
# says what a lab saw ONTAP 9.18.1 do with a full volume: it refuses the
# writes (NVMe "Write Fault", an I/O error in the guest) and keeps the
# namespace online. Needs PVE::Storage; nothing touches ONTAP.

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

package FakeFillApi {
    our (@vols, $pattern, $fail);

    sub with_timeout { return $_[2]->() }

    sub list_volume_autosize {
        $pattern = $_[1];
        die $fail if $fail;
        return [@vols];
    }
}

my $api = bless {}, 'FakeFillApi';
my $check = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_check_autosize_headroom;
my $scfg = { type => 'ontapnvme', vserver => 'svm1', storage_prefix => 'p1_' };

sub sweep {
    my (@vols) = @_;

    @FakeFillApi::vols = @vols;
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    $check->($api, $scfg, 'st1');
    return \@warnings;
}

my $GiB = 1024 * 1024 * 1024;
my $then = "once it is full, ONTAP refuses the writes to its namespace and the VM gets I/O errors";

# a volume that grows by itself, against its ceiling
sub growing {
    my ($used) = @_;
    return { name => 'p1_vm_100_disk_0', autosize => { mode => 'grow', maximum => 30 * $GiB },
        space => { used => $used, size => 12 * $GiB, available => 12 * $GiB - $used } };
}

is_deeply(sweep(growing(26 * $GiB)), [], 'growing, 86 % of its ceiling: nothing said');
is($FakeFillApi::pattern, 'p1_*', '... the volumes of the storage\'s prefix asked for');
is_deeply(sweep(growing(27 * $GiB)), ["volume 'p1_vm_100_disk_0' uses 90% of its autosize ceiling"
    . " (28991029248 of 32212254720 bytes): $then; raise the ceiling or free snapshot space\n"],
    '... 90 %: said, with what happens when it is full');
is_deeply(sweep(growing(29 * $GiB)), [], '... not said again while it lasts');
is_deeply(sweep(growing(20 * $GiB)), [], '... recovered: nothing');
is(scalar(@{ sweep(growing(28 * $GiB)) }), 1, '... and said again the next time');

# a volume that does not grow: the numbers of a lab's full volume, which ONTAP
# gave a ceiling of 120 % of its size all the same; what its snapshot held is
# what it used beyond its namespace's allocation
my %full = (name => 'p1_vm_101_disk_0', autosize => { mode => 'off', maximum => 10823319552 });

sub fixed {
    my ($used, $free, $held, $reserve_pct) = @_;
    my %space = (used => $used, size => 9019432960, available => $free);
    $space{snapshot}{used} = $held if defined($held);
    $space{snapshot}{reserve_percent} = $reserve_pct if defined($reserve_pct);
    return { %full, space => {%space} };
}

is_deeply(sweep(fixed(9018327040, 1105920, 1014448128, 0)), ["volume 'p1_vm_101_disk_0' has 0%"
    . " of its size left (1105920 of 9019432960 bytes), where snapshots hold 1014448128 bytes,"
    . " and does not grow by itself (autosize is off): $then; grow the volume or free snapshot"
    . " space\n"], 'autosize off, full at 83 % of ONTAP\'s ceiling: said');
is_deeply(sweep(fixed(9018327040, 1105920, 1014448128, 0)), [], '... once');
is_deeply(sweep(fixed(4 * $GiB, 5 * $GiB, $GiB)), [], 'autosize off, half of it free: nothing');
is(scalar(@{ sweep(fixed(8 * $GiB, 901943296, $GiB)) }), 1, '... a tenth of its size left: said');
is_deeply(sweep(fixed(4 * $GiB, 5 * $GiB, $GiB)), [], '... recovered: nothing');
is_deeply(sweep(fixed(8 * $GiB, 901943297, $GiB)), [],
    '... one byte more than a tenth left: nothing');

# a disk written to its end, no snapshot: 8 GiB in the 8.4 GiB of its volume
is_deeply(sweep(fixed(8 * $GiB, 429498368, 0)), [],
    'autosize off, 4 % left, no snapshot space: it cannot fill up, nothing said');
is_deeply(sweep(fixed(8 * $GiB + 4096, 429494272, 4096)), ["volume 'p1_vm_101_disk_0' has 4% of"
    . " its size left (429494272 of 9019432960 bytes), where snapshots hold 4096 bytes, and does"
    . " not grow by itself (autosize is off): $then; grow the volume or free snapshot space\n"],
    '... a snapshot holds a block: said');
is_deeply(sweep(fixed(8 * $GiB, 429498368, 0)), [], '... the snapshot gone: nothing');
is_deeply(sweep(fixed(8 * $GiB, 429498368)), ["volume 'p1_vm_101_disk_0' has 4% of its size left"
    . " (429498368 of 9019432960 bytes) and does not grow by itself (autosize is off): $then;"
    . " grow the volume or free snapshot space\n"],
    'autosize off, snapshot space not reported: said all the same');
sweep(fixed(4 * $GiB, 5 * $GiB, 0));

# With a snapshot reserve, snapshots fill it first: a volume of 10 GiB with a
# reserve of 20 % has 8 GiB outside it. What snapshots hold within the
# reserve takes nothing from the namespace.
my %reserved = (name => 'p1_vm_102_disk_0', autosize => { mode => 'off' });

sub reserved {
    my ($free, $held) = @_;
    return { %reserved, space => { size => 10 * $GiB, available => $free,
        snapshot => { used => $held, reserve_percent => 20 } } };
}

my $slack = 429496729; # what a disk written to its end leaves of those 8 GiB
is_deeply(sweep(reserved($slack, 4096)), [],
    'a reserve of 20 %, the disk written to its end, a snapshot block in the reserve: nothing');
is_deeply(sweep(reserved($slack, 2 * $GiB)), [], '... the reserve just full: nothing');
is_deeply(sweep(reserved($slack - 4096, 2 * $GiB + 4096)), ["volume 'p1_vm_102_disk_0' has 4%"
    . " of its space outside the snapshot reserve left (429492633 of 8589934592 bytes), where"
    . " snapshots hold 4096 bytes, and does not grow by itself (autosize is off): $then; grow"
    . " the volume or free snapshot space\n"], '... a block more than the reserve: said');
is_deeply(sweep(reserved(2 * $GiB, 3 * $GiB)), [],
    '... snapshots beyond their reserve, a quarter of the space left: nothing');

# the storage's own volumes only: without a prefix, the listing is that of
# the SVM
my %other = (autosize => { mode => 'off' }, space => { size => 100 * $GiB,
    available => 7 * $GiB, snapshot => { used => 2 * $GiB } });
is_deeply(sweep({ %other, name => 'p1_nas_home' }, { %other, name => 'p1_vm_x_disk_0' },
    { name => 'p1_data', autosize => { mode => 'grow', maximum => 10 * $GiB },
        space => { used => 9.5 * $GiB } }), [],
    'volumes that are not disks of the storage: not judged');
{
    local $scfg->{storage_prefix} = '';
    is_deeply(sweep({ %other, name => 'nas_home' }), [],
        'no storage_prefix, a volume of another workload on the SVM: not judged');
    is($FakeFillApi::pattern, undef, '... all volumes of the SVM having been asked for');
    my $own = sweep({ %other, name => 'vm_100_disk_0' }, { %other, name => 'base_9000_disk_0' });
    is(scalar(@$own), 2, '... the storage\'s disks and base images are');
    sweep();
}

# nothing is remembered of a volume that is gone: a new one may get its name
is(scalar(@{ sweep(fixed(8 * $GiB + 4096, 429494272, 4096)) }), 1, 'a volume warned about');
is_deeply(sweep(), [], '... deleted');
is(scalar(@{ sweep(fixed(8 * $GiB + 4096, 429494272, 4096)) }), 1,
    '... a new volume of that name, as full: warned about');

# what ONTAP does not report is not guessed
is_deeply(sweep({ name => 'p1_vm_102_disk_0', autosize => { maximum => 10 * $GiB },
    space => { used => 9.5 * $GiB } })->[0] =~ /uses 95% of its autosize ceiling/ ? 1 : 0, 1,
    'no autosize mode reported: measured against the ceiling, as before');
is_deeply(sweep(
    { name => 'p1_vm_103_disk_0', autosize => { mode => 'off' }, space => { used => 1 } },
    { name => 'p1_vm_104_disk_0', autosize => { mode => 'grow' }, space => { used => 1 } },
    { autosize => { mode => 'grow', maximum => 1 }, space => { used => 1 } },
), [], 'a size, a ceiling or a name missing: skipped');

$FakeFillApi::fail = "ONTAP API error (403) on GET /api/storage/volumes\n";
is_deeply(sweep(growing(29 * $GiB)), [], 'the listing refused: nothing said, nothing dies');

done_testing();
