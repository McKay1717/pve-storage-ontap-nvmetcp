#!/usr/bin/perl

# The ontapnvme-move helper itself: --help prints the usage once, on stdout,
# and succeeds; a bad option or missing arguments print it on stderr and
# fail. The VM's config lock is held from the checks to the config rewrite,
# so the ONTAP side never runs without it; a locked or running VM, and a
# target storage disabled or not available on this node, are refused before
# anything changes; a config write failing after the ONTAP side says that a
# re-run finishes it, which it does, without asking again for the volume
# move the first run started or saying that the data stayed on the source
# aggregate. A signal to stop, or a lost terminal, does not stop the
# handoff half-way, and Ctrl-Z does not suspend it. Runs the helper of this
# tree, in a child process, or in this one with the VM config, the storage
# config and ONTAP (t/lib/FakeOntap.pm) in memory. Needs qemu-server (the
# helper loads PVE::QemuConfig and PVE::QemuServer), so it is skipped off a
# PVE node; nothing touches ONTAP, the NVMe fabric, /etc/pve or the VM lock
# files.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use Test::More;

BEGIN {
    # the handoff's 2 s pause before it looks at the volume move's job
    *CORE::GLOBAL::sleep = sub (;$) { return $_[0] };
    eval {
        require PVE::QemuConfig;
        require PVE::QemuServer;
        require PVE::Storage;
        require PVE::Storage::Custom::OntapNvmeTcpPlugin;
        1;
    } or plan skip_all => 'needs qemu-server and PVE::Storage (a PVE node)';
}

use File::Path qw(make_path);
use File::Temp ();
use Storable ();

use PVE::Tools;

use FakeOntap;
use NoPmxcfs;

my $root = "$FindBin::Bin/..";
my $helper = "$root/bin/ontapnvme-move";

sub run_helper {
    my (@args) = @_;

    my ($out, $err) = ('', '');
    my $rc = PVE::Tools::run_command(
        [$^X, "-I$root", $helper, @args],
        outfunc => sub { $out .= "$_[0]\n" },
        errfunc => sub { $err .= "$_[0]\n" },
        noerr => 1,
    );
    return ($rc, $out, $err);
}

sub usages { my ($text) = @_; return scalar(() = $text =~ /^usage: ontapnvme-move /mg) }

for my $opt ('--help', '-h') {
    my ($rc, $out, $err) = run_helper($opt);
    is($rc, 0, "$opt succeeds");
    is(usages($out), 1, "... the usage once, on stdout");
    is($err, '', '... nothing on stderr');
}

for my $case (['--bogus'], [], ['100', 'scsi0']) {
    my $what = @$case ? join(' ', @$case) : 'no arguments';
    my ($rc, $out, $err) = run_helper(@$case);
    isnt($rc, 0, "$what fails");
    is(usages($err), 1, '... the usage once, on stderr');
    is($out, '', '... nothing on stdout');
}

# -- in this process: the lock and the checks ---------------------------

my $tmp = File::Temp::tempdir(CLEANUP => 1);
make_path("$tmp/sys/class/block", "$tmp/proc/self");
$PVE::Storage::Custom::OntapNvmeTcpPlugin::SYSFS = "$tmp/sys";
$PVE::Storage::Custom::OntapNvmeTcpPlugin::PROC = "$tmp/proc";

my ($ontap, $conf, $storecfg, $running, $lock_busy, $write_err, $locked, @events);

no warnings qw(redefine once);
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_api = sub { return $ontap };
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock = sub {
    push @events, 'ontap' . ($locked ? ' (VM locked)' : '');
    return $_[2]->();
};
local *PVE::Storage::config = sub { return $storecfg };
# the plugin's wall-clock pauses (_pause) through the sleep() mocked above
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause = sub { sleep($_[0]) };
local *PVE::INotify::nodename = sub { return 'node1' };
local *PVE::QemuServer::check_running = sub { return $running };
local *PVE::QemuConfig::lock_config = sub {
    my ($class, $id, $code, @param) = @_;

    die "can't lock file '/var/lock/qemu-server/lock-$id.conf' - got timeout\n" if $lock_busy;
    $locked = 1;
    my $res = eval { $code->(@param) };
    my $err = $@;
    $locked = 0;
    die $err if $err;
    return $res;
};
local *PVE::QemuConfig::load_config = sub { return Storable::dclone($conf) };
local *PVE::QemuConfig::write_config = sub {
    my ($class, $id, $new) = @_;

    push @events, 'write' . ($locked ? ' (VM locked)' : '');
    die $write_err if $write_err;
    $conf = $new;
};
use warnings qw(redefine once);

sub setup {
    my (%opt) = @_;

    $ontap = FakeOntap->new();
    $ontap->add_volume('p1_vm_100_disk_0');
    $ontap->create_namespace('p1_vm_100_disk_0', 'p1_vm_100_disk_0', 4096);
    $ontap->vol('p1_vm_100_disk_0')->{ns}{maps} = ['pve'];
    my %common = (type => 'ontapnvme', mgmt_ip => '10.0.0.2', vserver => 'svm1',
        subsystem => 'pve', aggregate => 'a1', content => { images => 1 });
    $storecfg = { ids => {
        st1 => { %common, storage_prefix => 'p1_' },
        st2 => { %common, storage_prefix => 'p2_', %{$opt{target} // {}} },
    } };
    $conf = {
        scsi0 => 'st1:vm-100-disk-0,size=4K',
        snapshots => { s1 => { scsi0 => 'st1:vm-100-disk-0,size=4K' } },
        %{$opt{conf} // {}},
    };
    ($running, $lock_busy, $write_err, $locked, @events) = (0, 0, undef, 0);
}

sub move {
    my (%opt) = @_;

    my $out = '';
    my $warn = '';
    open(my $out_fh, '>', \$out) or die "$!\n";
    my $stdout = select($out_fh);
    local @ARGV = ('100', 'scsi0', 'st2', $opt{relocate} ? () : '--no-relocate');
    local $SIG{__WARN__} = sub { $warn .= $_[0] if $_[0] !~ /^Subroutine \S+ redefined/ };
    do $helper;
    my $err = $@;
    select($stdout);
    close($out_fh);
    return ($err, $out, $warn);
}

# refused before anything changed
sub untouched {
    my ($what) = @_;

    ok($ontap->vol('p1_vm_100_disk_0') && !$ontap->vol('p2_vm_100_disk_0'),
        "$what: the volume keeps its name");
    is(scalar($ontap->calls_of('set_volume_name')), 0, "$what: nothing renamed");
    is($conf->{scsi0}, 'st1:vm-100-disk-0,size=4K', "$what: the config is unchanged");
    ok(!grep({ /^write/ } @events), "$what: nothing written");
}

setup();
my ($err, $out, $warn) = move();
is($err, '', 'handoff') or diag($err);
is($warn, '', '... without a warning');
is_deeply(\@events, ['ontap (VM locked)', 'write (VM locked)'],
    '... the ONTAP side and the rewrite under the VM\'s config lock');
is($conf->{scsi0}, 'st2:vm-100-disk-0,size=4K', '... the disk renamed in the config');
is($conf->{snapshots}{s1}{scsi0}, 'st2:vm-100-disk-0,size=4K', '... and in its snapshot');
ok($ontap->vol('p2_vm_100_disk_0'), '... and on ONTAP');
like($out, qr/^VM config updated: st1:vm-100-disk-0 -> st2:vm-100-disk-0$/m, '... and said');
like($out, qr/^no volume move requested \(--no-relocate\)$/m, '... with no volume move');

setup();
$lock_busy = 1;
($err) = move();
like($err, qr/^can't lock file/, 'config lock not acquired: refused');
untouched('config lock not acquired');
is_deeply(\@events, [], '... ONTAP not called');

for my $lock ('backup', 'migrate', 'snapshot') {
    setup(conf => { lock => $lock });
    ($err) = move();
    is($err, "VM is locked ($lock)\n", "VM locked ($lock): refused");
    untouched("VM locked ($lock)");
}

setup();
$running = 1;
($err) = move();
like($err, qr/^VM 100 is running/, 'VM running: refused');
untouched('VM running');

setup(target => { disable => 1 });
($err) = move();
is($err, "storage 'st2' is disabled\n", 'target storage disabled: refused');
untouched('target storage disabled');

setup(target => { nodes => { node2 => 1, node3 => 1 } });
($err) = move();
is($err, "storage 'st2' is not available on node 'node1'\n",
    'target storage not on this node: refused');
untouched('target storage not on this node');

setup(target => { nodes => { node1 => 1 } });
($err) = move();
is($err, '', 'target storage restricted to nodes including this one') or diag($err);

# the config write fails once ONTAP has the disk under the target's name: the
# error says so, and the same command run again finishes the rewrite
setup();
$write_err = "cfs-lock 'file-qemu_server' error: no quorum!\n";
($err) = move();
is($err, $write_err . "ONTAP has already handed 'st1:vm-100-disk-0' over to storage 'st2',"
    . " while VM 100's config still names it: fix the cause, then run the same"
    . " ontapnvme-move again, which finishes the config rewrite\n",
    'config write failed after the ONTAP side: said');
ok($ontap->vol('p2_vm_100_disk_0'), '... ONTAP has the disk under the target\'s name');
is($conf->{scsi0}, 'st1:vm-100-disk-0,size=4K', '... the config still names the source');
$write_err = undef;
($err) = move();
is($err, '', '... a re-run') or diag($err);
is($conf->{scsi0}, 'st2:vm-100-disk-0,size=4K', '... finishes the rewrite');

# ... with the volume move: the first run started it and said so before the
# failure; the re-run finds it under way and does not ask for another
setup(target => { aggregate => 'a2' });
$ontap->vol('p1_vm_100_disk_0')->{aggr} = 'a1';
$write_err = "cfs-lock 'file-qemu_server' error: no quorum!\n";
($err, $out) = move(relocate => 1);
like($err, qr/^\Q$write_err\E/, 'volume move, config write failed: said');
like($out, qr/^ONTAP volume move to aggregate 'a2' is running in the background/m,
    '... the move said running');
$write_err = undef;
($err, $out, $warn) = move(relocate => 1);
is($err, '', '... a re-run') or diag($err);
is($warn, '', '... without a warning');
like($out, qr/^ONTAP volume move to aggregate 'a2' was under way already \(state 'replicating'\)/m,
    '... says that the move goes on');
unlike($out, qr/not relocated|remains on/, '... not that the data stayed on the source');
is(scalar($ontap->calls_of('move_volume_aggregate')), 1, '... the move requested once');
is($conf->{scsi0}, 'st2:vm-100-disk-0,size=4K', '... the rewrite finished');

# ... the move paused meanwhile, or waiting for its cutover: the re-run says
# that it waits on ONTAP, not that it goes on
for my $state ('paused', 'cutover_wait') {
    setup(target => { aggregate => 'a2' });
    $ontap->vol('p1_vm_100_disk_0')->{aggr} = 'a1';
    $write_err = "cfs-lock 'file-qemu_server' error: no quorum!\n";
    move(relocate => 1);
    $ontap->vol('p2_vm_100_disk_0')->{move}{state} = $state;
    $write_err = undef;
    ($err, $out, $warn) = move(relocate => 1);
    is($err, '', "the move $state, a re-run") or diag($err);
    like($out, qr/^ONTAP volume move to aggregate 'a2' was under way already, and waits on ONTAP/m,
        '... says that the move waits on ONTAP');
    unlike($out, qr/goes on in the background/, '... not that it goes on');
    like($warn, $state eq 'paused' ? qr/'volume move resume / : qr/'volume move trigger-cutover /,
        '... and what to run there');
    is($conf->{scsi0}, 'st2:vm-100-disk-0,size=4K', '... the rewrite finished');
}

# stopped (Ctrl-C, kill) or its terminal lost during the handoff: the run goes
# on to the config rewrite, and says so; Ctrl-Z suspends neither the helper
# nor the commands it runs (nvme-cli), which are part of the same foreground
# job
setup();
my %sig_before = map { ($_ => $SIG{$_}) } qw(INT TERM QUIT HUP PIPE TSTP);
my ($said, $tstp, $tstp_cmd) = ('', '', '');
{
    open(my $err_fh, '>', \$said) or die "$!\n";
    local *STDERR = $err_fh;
    no warnings 'redefine';
    my $lock = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock;
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock = sub {
        kill($_, $$) for qw(INT HUP TERM);
        $tstp = $SIG{TSTP} // 'DEFAULT';
        PVE::Tools::run_command(
            [$^X, '-e', 'print $SIG{TSTP} // "DEFAULT"'],
            outfunc => sub { $tstp_cmd .= $_[0] },
        );
        return $lock->(@_);
    };
    use warnings 'redefine';
    ($err, $out, $warn) = move();
}
is($err, '', 'signals during the handoff: it goes on') or diag($err);
is($conf->{scsi0}, 'st2:vm-100-disk-0,size=4K', '... to the config rewrite');
ok($ontap->vol('p2_vm_100_disk_0'), '... ONTAP has the disk under the target\'s name');
like($said, qr/^got SIGINT: the handoff goes on to its end/m, '... SIGINT said at once');
like($said, qr/^got SIGTERM: /m, '... SIGTERM too');
unlike($said, qr/SIGHUP/, '... SIGHUP not (the terminal is gone)');
is($warn, "interrupted (SIGINT) during the handoff, which completed anyway\n",
    '... and at the end');
is($tstp, 'IGNORE', '... Ctrl-Z ignored during the handoff');
is($tstp_cmd, 'IGNORE', '... also by a command it runs');
is_deeply({ map { ($_ => $SIG{$_}) } keys %sig_before }, \%sig_before,
    '... the handlers put back after it');

# -- a slow ONTAP, and what the node keeps of a run ---------------------

# what the helper writes to the journal
my @journal;
{
    no warnings 'redefine';
    *PVE::SafeSyslog::syslog = sub { push @journal, "$_[0]: " . sprintf($_[1], @_[2 .. $#_]) };
}

# ONTAP too slow for one lock period (the rename is not sent for want of
# time): the handoff goes on in the next one, and the run ends as any other
setup();
@journal = ();
$ontap->fail('set_volume_name', "ONTAP time budget exhausted, PATCH /api/storage/volumes/v-1"
    . " not sent\n");
($err, $out, $warn) = move();
is($err, '', 'out of time in its first lock period: the run goes on') or diag($err);
is($conf->{scsi0}, 'st2:vm-100-disk-0,size=4K', '... to the config rewrite');
like($out, qr/^VM config updated: st1:vm-100-disk-0 -> st2:vm-100-disk-0$/m, '... saying so');
like($warn, qr/^the handoff goes on with a time budget of its own \(run 2 of 3\)$/m,
    '... and that it took a second period');
is(scalar(@journal), 2, '... the journal has two lines') or diag(join("\n", @journal));
like($journal[0] // '', qr/^\Qwarning: VM 100 scsi0: handoff of 'vm-100-disk-0' to storage 'st2':\E
    \Q ONTAP time budget exhausted, PATCH \/api\/storage\/volumes\/v-1 not sent the handoff goes\E
    \Q on with a time budget of its own (run 2 of 3)\E$/x,
    '... the second period, on one line: it would show nowhere with the terminal gone');
is($journal[1], "info: VM 100 scsi0 handed off, config updated: st1:vm-100-disk-0 ->"
    . " st2:vm-100-disk-0", '... then the outcome');

# a handoff that fails after a signal was noted: "goes on to its end" was
# said, so the end says that the signal is not why it stopped
setup();
@journal = ();
$ontap->fail('set_volume_name', "ONTAP API error (403) on PATCH /api/storage/volumes/v-1 at"
    . " https://10.0.0.2: not authorized for that command (code 6)\n");
{
    open(my $err_fh, '>', \$said) or die "$!\n";
    local *STDERR = $err_fh;
    no warnings 'redefine';
    my $lock = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock;
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_cg_lock = sub {
        kill('TERM', $$);
        return $lock->(@_);
    };
    use warnings 'redefine';
    ($err, $out, $warn) = move();
}
like($err, qr/ONTAP API error \(403\) on PATCH/, 'a handoff ONTAP refuses, after a SIGTERM: fails');
like($warn, qr/^the handoff did not stop for SIGTERM, it went on and failed for another reason:$/m,
    '... saying that the signal is not why');
is($conf->{scsi0}, 'st1:vm-100-disk-0,size=4K', '... the config untouched');
is(scalar(@journal), 1, '... one line in the journal');
is($journal[0], "err: handoff of VM 100 scsi0 to storage 'st2' did not complete:"
    . " ONTAP API error (403) on PATCH /api/storage/volumes/v-1 at https://10.0.0.2: not"
    . " authorized for that command (code 6) 'p1_vm_100_disk_0' was not renamed; nothing was"
    . " changed", '... with the error, on one line');

# refused before the handoff began: nothing to keep
setup();
@journal = ();
$running = 1;
($err) = move();
like($err, qr/^VM 100 is running/, 'a running VM: refused');
is_deeply(\@journal, [], '... nothing in the journal');

# the same move asked a second time, after it completed: refused as well,
# and no "did not complete" beside the line of the run that did
setup();
$running = 0;
($err) = move();
is($err, '', 'a move that completes') or diag($err);
@journal = ();
($err) = move();
is($err, "disk 'scsi0' (st2:vm-100-disk-0) is already on storage 'st2'\n",
    '... asked again: refused, the disk is there');
is_deeply(\@journal, [], '... nothing in the journal');

# what the plugin refuses before it asks anything of ONTAP but to be read
setup();
$conf->{scsi0} = 'st1:base-100-disk-0,size=4K';
@journal = ();
($err) = move();
like($err, qr/^only regular VM disks can be handed off/, 'a base image: refused by the plugin');
is_deeply(\@journal, [], '... nothing in the journal');

done_testing();
