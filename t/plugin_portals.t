#!/usr/bin/perl

# The portals activation connects to are kept per process, keyed on what
# defines them (endpoint, SVM, configured portals, port): a 'pvesm set' made
# on another node applies at the next activation, without a daemon restart,
# and discovered LIFs are asked for again after 10 minutes. While the
# management API does not answer, the last known LIFs serve. Discovered LIFs
# that all depend on one ONTAP node are warned about, hourly. The REST
# client is a stand-in; nothing touches ONTAP or /run.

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

package FakePortalApi {
    our (@lifs, $fail, $asked);

    sub with_timeout { return $_[2]->() }
    sub with_deadline { return $_[2]->() }

    sub get_nvme_lifs {
        $asked++;
        die $fail if $fail;
        return [map { ref($_) ? $_ : { ip => $_ } } @lifs];
    }

    sub get_subsystem {
        die $fail if $fail;
        return { target_nqn => 'nqn.1992-08.com.netapp:sn.aaa:subsystem.pve' };
    }
}

$PVE::Storage::Custom::OntapNvmeTcpPlugin::ACTIVATE_RUN_DIR =
    File::Temp::tempdir(CLEANUP => 1) . '/run';

my $api = bless {}, 'FakePortalApi';
# the warnings of the last call
my @warnings;
my $cached = sub {
    my ($scfg, $with_api) = @_;

    $FakePortalApi::asked = 0;
    @warnings = ();
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    my $res = eval {
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_portals_cached(
            $scfg, ($with_api // 1) ? $api : undef, 'p1', time() + 20);
    };
    die $@ if $@;

    return $res;
};

my $scfg = { mgmt_ip => '10.0.0.1', vserver => 'svm1', subsystem => 'pve' };

$NOW = 1_800_000_000;
@FakePortalApi::lifs = ('10.1.0.1', '10.1.0.2');
is_deeply($cached->($scfg), ['10.1.0.1', '10.1.0.2'], 'LIFs discovered');
is($FakePortalApi::asked, 1, '... asking ONTAP');
@FakePortalApi::lifs = ('10.1.0.1', '10.1.0.3');
is_deeply($cached->($scfg), ['10.1.0.1', '10.1.0.2'], 'then kept');
is($FakePortalApi::asked, 0, '... without asking');

$NOW += 599;
$cached->($scfg);
is($FakePortalApi::asked, 0, 'after 599 s: still kept');
$NOW += 1;
is_deeply($cached->($scfg), ['10.1.0.1', '10.1.0.3'], 'after 600 s: discovered again');

for my $change ([mgmt_ip => '10.0.0.9'], [vserver => 'svm2']) {
    my ($k, $v) = @$change;
    @FakePortalApi::lifs = ('10.2.0.1');
    is_deeply($cached->({ %$scfg, $k => $v }), ['10.2.0.1'], "$k changed: discovered at once");
    @FakePortalApi::lifs = ('10.1.0.1', '10.1.0.3');
    is_deeply($cached->($scfg), ['10.1.0.1', '10.1.0.3'], '... and back');
}

is_deeply($cached->({ %$scfg, ontap_portal => '10.3.0.1' }), ['10.3.0.1'],
    'ontap_portal set (on any node): used at once');
is($FakePortalApi::asked, 0, '... without asking ONTAP');
is_deeply($cached->({ %$scfg, ontap_portal => '10.3.0.1', ontap_portal2 => '10.3.0.2' }),
    ['10.3.0.1', '10.3.0.2'], 'ontap_portal2 added: used at once');
is_deeply($cached->({ %$scfg, ontap_portal => '10.3.0.1' }, 0), ['10.3.0.1'],
    'API down: a configured portal is known');
is_deeply($cached->($scfg), ['10.1.0.1', '10.1.0.3'], 'ontap_portal removed: discovered again');

# -- the management API does not answer --------------------------------------------

$NOW += 3600;
is_deeply($cached->($scfg, 0), ['10.1.0.1', '10.1.0.3'], 'API down: the last LIFs, however old');
$FakePortalApi::fail = "cannot reach ONTAP API at https://10.0.0.1\n";
is_deeply($cached->($scfg), ['10.1.0.1', '10.1.0.3'], 'discovery failed: the last LIFs');
is($FakePortalApi::asked, 1, '... after asking');
is_deeply(\@warnings, ["storage 'p1': keeping the NVMe/TCP portals known so far: no NVMe/TCP"
    . " portals configured and auto-discovery failed: cannot reach ONTAP API at"
    . " https://10.0.0.1\n"],
    '... saying why, and for which storage');
$NOW += 59;
$cached->($scfg);
is($FakePortalApi::asked, 0, '... not asked again within a minute');
is_deeply(\@warnings, [], '... nor said again');
$NOW += 1;
$cached->($scfg);
is($FakePortalApi::asked, 1, '... asked again after it');
is(scalar(@warnings), 1, '... and said again');
$NOW += 60;
$FakePortalApi::fail = "received interrupt\n";
{
    my @warned;
    local $SIG{__WARN__} = sub { push @warned, $_[0] };
    eval {
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_portals_cached(
            $scfg, $api, 'p1', time() + 20);
    };
    is($@, "received interrupt\n", 'discovery cut short by an abort (PVE\'s Stop): the abort dies');
    is_deeply(\@warned, [], '... the LIFs known so far do not stand in for it');
}
$FakePortalApi::fail = undef;

eval {
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_portals_cached(
        { %$scfg, vserver => 'svm3' }, undef, 'p1');
};
is($@, "the ONTAP management API does not answer, the NVMe/TCP portals are unknown\n",
    'API down, nothing known for these settings: unknown');

$FakePortalApi::fail = "ONTAP API error (403) on GET /api/network/ip/interfaces\n";
{
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    eval {
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_portals_cached(
            { %$scfg, vserver => 'svm3' }, $api, 'p1', time() + 20);
    };
    is($@, "no NVMe/TCP portals configured and auto-discovery failed: ONTAP API error (403)"
        . " on GET /api/network/ip/interfaces\n", 'discovery refused, nothing known: fails');
    unlike($@, qr/ontap_portal/, '... with ONTAP\'s refusal, not the advice for an SVM without LIFs');
    is_deeply(\@warnings, [], '... said once, by the error');
}
$FakePortalApi::fail = undef;

{
    local @FakePortalApi::lifs = ();
    eval {
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_portals_cached(
            { %$scfg, vserver => 'svm4' }, $api, 'p1', time() + 20);
    };
    is($@, "no NVMe/TCP portals configured and auto-discovery found no NVMe/TCP data LIF on"
        . " the SVM. Set 'ontap_portal' or create NVMe/TCP data LIFs.\n",
        'an SVM without an NVMe/TCP LIF: the advice');
}

# -- LIFs that all depend on one ONTAP node ------------------------------------------

my $problem = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_lif_redundancy_problem;
my $lif = sub {
    my ($name, $node) = @_;
    return { ip => "10.9.0.$name", name => "lif$name", state => 'up', home_node => $node };
};

is($problem->([$lif->(1, 'n1'), $lif->(2, 'n2')]), undef, 'LIFs on two nodes: fine');
is($problem->([$lif->(1, 'n1'), $lif->(2, 'n1'), $lif->(3, 'n2')]), undef,
    '... with several on one');
is($problem->([$lif->(1, 'n1'), $lif->(2, 'n1')]),
    "all its NVMe/TCP LIFs (lif1, lif2) are homed on node 'n1'", 'all on one node');
is($problem->([$lif->(1, 'n1')]), "its only NVMe/TCP LIF (lif1) is homed on node 'n1'",
    'a single LIF');
is($problem->([$lif->(1, undef)]), 'it has a single NVMe/TCP LIF (lif1)',
    '... home node unknown');
is($problem->([$lif->(1, 'n1'), $lif->(2, undef)]), undef, 'a home node unknown: not judged');
is($problem->([$lif->(1, undef), $lif->(2, undef)]), undef, '... none known: not judged');
is($problem->([]), undef, 'no LIF: nothing said here (discovery fails)');

my $discover = sub {
    my (@lifs) = @_;

    @FakePortalApi::lifs = @lifs;
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    PVE::Storage::Custom::OntapNvmeTcpPlugin::_get_portals_cached(
        { %$scfg, vserver => 'svm4' }, $api, 'p2', time() + 20);
    $NOW += 600;

    return join('', @warnings);
};

my $warn = $discover->($lif->(1, 'n1'), $lif->(2, 'n1'));
is($warn, "storage 'p2': SVM 'svm4': all its NVMe/TCP LIFs (lif1, lif2) are homed on node"
    . " 'n1'. ONTAP does not move SAN LIFs to the HA partner: a takeover of their node (an"
    . " ONTAP upgrade, a panic) cuts every PVE node off this storage until giveback. Create"
    . " NVMe/TCP LIFs on its HA partner too, at least one per node\n",
    'discovered on one node: warned');
is($discover->($lif->(1, 'n1'), $lif->(2, 'n1')), '', '... not again within the hour');
$NOW += 2400;
like($discover->($lif->(1, 'n1'), $lif->(2, 'n1')), qr/^storage 'p2': SVM 'svm4': all its/,
    '... but after it');
$NOW += 3600;
is($discover->($lif->(1, 'n1'), $lif->(2, 'n2')), '', 'on two nodes: not warned');

# -- a node left without portals ----------------------------------------------------
#
# pvestatd logs what an activation dies with as it is, for every storage and
# every poll: the error names the storage. A caller that only warns names it
# once.

{
    my ($live, @warned) = (0);
    local $SIG{__WARN__} = sub { push @warned, $_[0] };
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_known_target_nqn = sub { undef };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_warn_paths_not_live = sub { };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_live_subsys_nqns =
        sub { $live ? ('nqn.1992-08.com.netapp:sn.aaa:subsystem.pve') : () };
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_connect_opts = sub { {} };
    use warnings 'redefine';
    my $ensure = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_ensure_connected;
    my $missing = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_nvme_connect_missing;
    my $cfg = { %$scfg, vserver => 'svm5' };
    my $unknown = 'the ONTAP management API does not answer, the NVMe/TCP portals are unknown';

    eval { $ensure->($cfg, undef, {}, 'p3') };
    is($@, "storage 'p3': $unknown\n",
        'API down, no portal known, no live path: the error names the storage');
    is_deeply(\@warned, [], '... nothing else said');

    is($missing->($cfg, undef, 'p3'), $unknown, '... a caller that only warns: returned unnamed');
    is_deeply(\@warned, ["storage 'p3': cannot connect to the NVMe/TCP portals: $unknown\n"],
        '... and warned about with the storage named once');

    $live = 1;
    @warned = ();
    local $FakePortalApi::fail = "ONTAP API error (403) on GET /api/network/ip/interfaces\n";
    is_deeply([$ensure->($cfg, $api, {}, 'p3')], [], 'discovery refused, a path live: goes on');
    is_deeply(\@warned, ["storage 'p3': cannot verify NVMe/TCP portals (portal discovery"
        . " failed); assuming existing connections are correct: no NVMe/TCP portals configured"
        . " and auto-discovery failed: ONTAP API error (403) on GET /api/network/ip/interfaces\n"],
        '... said for the storage, on one line');

    @warned = ();
    local $FakePortalApi::fail = "received interrupt\n";
    eval { $ensure->($cfg, $api, {}, 'p3') };
    is($@, "received interrupt\n", 'discovery cut short by an abort, a path live: the abort dies');
    is_deeply(\@warned, [], '... not taken for a failed discovery');
    eval { $missing->($cfg, $api, 'p3') };
    is($@, "received interrupt\n", '... through a caller that only warns too');
}

# -- the subsystem's NQN, for a connect that names it --------------------------------

{
    no warnings 'redefine';
    local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_live_subsys_nqns = sub { () };
    use warnings 'redefine';
    my $lookup = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_lookup_target_nqn;

    is($lookup->($scfg, $api, 'p3', time() + 20), 'nqn.1992-08.com.netapp:sn.aaa:subsystem.pve',
        'the NQN, from ONTAP');
    local $FakePortalApi::fail = "cannot reach ONTAP API at https://10.0.0.1: read timeout\n";
    is($lookup->($scfg, $api, 'p3', time() + 20), undef,
        'ONTAP does not answer, no live connection to tell: unknown, as before');
    local $FakePortalApi::fail = "received interrupt\n";
    my $ok = eval { $lookup->($scfg, $api, 'p3', time() + 20); 1 };
    is($ok ? '' : $@, "received interrupt\n", 'the lookup cut short by an abort: the abort dies');
}

done_testing();
