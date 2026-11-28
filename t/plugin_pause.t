#!/usr/bin/perl

# The pauses between the retries of a lookup last their length in real time,
# whatever signals arrive meanwhile. ontapnvme-move notes a Ctrl-C and goes
# on; a sleep that such a signal ends would cut the pause short, and a lookup
# ONTAP needs a moment to answer would give up after a fraction of its time
# (a handed-off disk's new CG not seen yet, which gave the disk a snapshot
# schedule of its own on top of the CG's). A signal whose handler dies (the
# pmxcfs lock's alarm) still ends a pause. Unlike the other tests, this one
# sleeps, for about 2 s, as the signals and the clock it is about are
# real; nothing touches ONTAP.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/lib";

use Test::More;
use Time::HiRes ();

BEGIN {
    eval {
        require PVE::Storage;
        require PVE::Storage::Custom::OntapNvmeTcpPlugin;
        1;
    } or plan skip_all => 'needs PVE::Storage and the PVE modules it loads (a PVE node)';
}

# $code run while a signal whose handler only counts it arrives every 0.1 s,
# as a Ctrl-C pressed again and again does to ontapnvme-move; returns its
# result, the seconds it took and the signals counted
sub under_signals {
    my ($code) = @_;

    my $signals = 0;
    local $SIG{ALRM} = sub { $signals++ };
    my $start = Time::HiRes::time();
    Time::HiRes::setitimer(Time::HiRes::ITIMER_REAL(), 0.1, 0.1);
    my $res = eval { $code->() };
    my $err = $@;
    Time::HiRes::setitimer(Time::HiRes::ITIMER_REAL(), 0);
    die $err if $err;

    return ($res, Time::HiRes::time() - $start, $signals);
}

# ONTAP shows the object 0.9 s after the first lookup: the second lookup,
# after a pause of 1 s, finds it
my $start;
my $lookup = sub { return Time::HiRes::time() - $start >= 0.9 ? 'found' : undef };

$start = Time::HiRes::time();
my ($res, $took, $signals) = under_signals(sub {
    return PVE::Storage::Custom::OntapNvmeTcpPlugin::_retry_lookup(
        undef, "consistency group 'p2_pve_cg_vm_100'", 2, $lookup,
    );
});
ok($signals >= 2, "signals during a lookup's retries ($signals)");
is($res, 'found', '... the object found at the second lookup');
ok($took >= 1, sprintf('... after a pause of a full second (%.2f s)', $took));

$start = Time::HiRes::time();
($res, $took, $signals) = under_signals(sub {
    return PVE::Storage::Custom::OntapNvmeTcpPlugin::_poll_for(2, 1, $lookup);
});
ok($signals >= 2, "signals while polling for an asynchronous operation ($signals)");
is($res, 'found', '... seen done at the second look');
ok($took >= 1, sprintf('... after a pause of a full second (%.2f s)', $took));

# the lock's alarm: its handler dies, which ends the pause at once
$start = Time::HiRes::time();
eval {
    local $SIG{ALRM} = sub { die "'ontapcg-svm1-100'-locked command timed out - aborting\n" };
    Time::HiRes::alarm(0.2);
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_pause(5);
};
$took = Time::HiRes::time() - $start;
Time::HiRes::alarm(0);
like($@, qr/-locked command timed out/, 'a handler that dies ends a pause');
ok($took < 2, sprintf('... at once (%.2f s)', $took));

done_testing();
