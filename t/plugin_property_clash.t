#!/usr/bin/perl

# Property names shared with other storage plugins: all plugins live in one
# section config, which dies on a property defined twice, and PVE::Storage
# then does not load at all. A property another plugin (or the core) also
# defines with the same type is left to that definition; one it isolates is
# not; one of another type stays ours. 'username' and 'password', borrowed
# from the core RBD and CIFS plugins, are defined only when nobody shares
# them. Runs the real section config of pve-common and pve-storage with
# stand-ins for third-party plugins; nothing touches ONTAP or /etc/pve.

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

# a third-party plugin: its properties, options and plugin data per test
package FakeThirdParty {
    use base qw(PVE::Storage::Plugin);
    our ($TYPE, $PROPS, $OPTS, $PDATA) = ('thirdparty', {}, {}, {});
    sub type { return $TYPE }
    sub plugindata { return { content => [{ images => 1 }, { images => 1 }], %$PDATA } }
    sub properties { return ref($PROPS) eq 'CODE' ? $PROPS->() : $PROPS }
    sub options { return $OPTS }
}

my $class = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $pdata = PVE::Storage::Plugin->private();
# PVE::Storage registers an installed plugin itself, and the other
# third-party plugins of the node: those would change what is shared, so
# this process's registry leaves them out
$class->register() if !$pdata->{plugins}{ontapnvme};
for my $type (keys %{ $pdata->{plugins} }) {
    next if $pdata->{plugins}{$type} !~ m/^PVE::Storage::Custom::/ || $type eq 'ontapnvme';
    delete $pdata->{plugins}{$type};
    delete $pdata->{plugindata}{$type};
}

my @logged;
my $real_log = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_log_property_yield;
no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_log_property_yield = sub { push @logged, "@_" };
use warnings 'redefine';

# register the stand-in as defined now, run the section config's init()
sub with_plugin {
    my (%p) = @_;

    ($FakeThirdParty::PROPS, $FakeThirdParty::OPTS, $FakeThirdParty::PDATA) =
        ($p{props}, $p{opts} // {}, $p{pdata} // {});
    delete $pdata->{plugins}{thirdparty};
    delete $pdata->{plugindata}{thirdparty};
    FakeThirdParty->register();
    @logged = ();
    return eval { PVE::Storage::Plugin->init(); 1 } ? undef : $@;
}

sub ours { return $class->properties() }

# the TrueNAS plugin's definitions
my %truenas = (
    debug => { type => 'integer', minimum => 0, maximum => 2, optional => 1 },
    nvme_dhchap_secret => { type => 'string', optional => 1 },
    nvme_dhchap_ctrl_secret => { type => 'string', optional => 1 },
    tn_api => { type => 'string', optional => 1 },
);
my %truenas_opts = map { $_ => { optional => 1 } } keys %truenas;

# -- nothing shared -------------------------------------------------------

my $err = with_plugin(props => { tn_api => { type => 'string' } }, opts => { tn_api => {} });
ok(!defined($err), 'no shared name: init works') or diag($err);
my $p = ours();
is($p->{debug}{maximum}, 3, 'own debug kept');
ok($p->{nvme_dhchap_secret} && $p->{nvme_tls_psk}, 'own NVMe secrets kept');
ok(!$p->{username} && !$p->{password}, 'username and password left to RBD and CIFS');
my ($declarer) = grep { (eval { $_->properties() } // {})->{username} }
    map { $pdata->{plugins}{$_} }
    grep { $pdata->{plugins}{$_} !~ m/^(?:PVE::Storage::Custom::|FakeThirdParty)/ }
    sort keys %{ $pdata->{plugins} };
ok($declarer, '... which an in-tree plugin defines');
is($pdata->{propertyList}{username}{description},
    $declarer ? $declarer->properties()->{username}{description} : undef,
    '... and the definition in force is its own');
is_deeply(\@logged, [], 'nothing logged');

# -- names shared with a third-party plugin ---------------------------------

$err = with_plugin(props => \%truenas, opts => \%truenas_opts);
ok(!defined($err), 'debug and DH-HMAC-CHAP names shared: init works') or diag($err);
$p = ours();
ok(!$p->{debug} && !$p->{nvme_dhchap_secret} && !$p->{nvme_dhchap_ctrl_secret},
    'shared names left to the other plugin');
ok($p->{nvme_tls_psk} && $p->{mgmt_ip}, 'the others kept');
is($pdata->{propertyList}{debug}{maximum}, 2, 'debug is the other plugin\'s definition');
my %seen;
is_deeply([sort grep { !$seen{$_}++ } @logged],
    ['debug thirdparty', 'nvme_dhchap_ctrl_secret thirdparty', 'nvme_dhchap_secret thirdparty'],
    'each one logged');
ok($pdata->{options}{ontapnvme}{debug}, 'our options still use debug');

ok(eval { PVE::Storage::Plugin->init(); 1 }, 'a second init() works too') or diag($@);

my $cfg = PVE::Storage::Plugin->parse_config('storage.cfg', <<'CFG');
ontapnvme: on1
	mgmt_ip 10.0.0.1
	username pve
	vserver svm1
	subsystem pve
	aggregate aggr1
	debug 1

thirdparty: tp1
	debug 2
CFG
is($cfg->{ids}{on1}{debug}, 1, 'storage.cfg: our debug parsed');
is($cfg->{ids}{tp1}{debug}, 2, 'storage.cfg: theirs too');

# -- what does not count ----------------------------------------------------

$err = with_plugin(
    props => { %truenas, debug => { type => 'boolean', optional => 1 } }, opts => \%truenas_opts,
);
like($err, qr/^duplicate property 'debug'/, 'debug of another type: still a clash');
is(ours()->{debug}{type}, 'integer', '... our debug is kept');

$err = with_plugin(
    props => \%truenas, opts => \%truenas_opts, pdata => { 'isolate-properties' => 1 },
);
ok(!defined($err), 'isolated plugin: init works') or diag($err);
is(ours()->{debug}{maximum}, 3, '... and our debug is kept');
ok(!ours()->{username}, '... username still RBD\'s');

$err = with_plugin(
    props => \%truenas,
    opts => \%truenas_opts,
    pdata => { 'isolate-properties' => 1, 'expose-properties' => { debug => 1 } },
);
ok(!defined($err), 'isolated plugin exposing debug: init works') or diag($err);
$p = ours();
ok(!$p->{debug} && $p->{nvme_dhchap_secret}, '... only debug left to it');

# -- username and password --------------------------------------------------

with_plugin(props => {}, opts => {});
{
    local $pdata->{plugindata}{rbd}{'isolate-properties'} = 1;
    local $pdata->{plugindata}{cifs}{'isolate-properties'} = 1;
    $p = ours();
}
is($p->{username}{description}, 'ONTAP REST API account.', 'username isolated by RBD: ours');
is($p->{password}{type}, 'string', '... password isolated by CIFS: ours');
ok(!ours()->{username}, 'shared again: RBD\'s');

{
    local $pdata->{propertyIsolation} = 1;
    with_plugin(props => \%truenas, opts => \%truenas_opts);
    $p = ours();
}
ok($p->{username} && $p->{password} && $p->{debug}{maximum} == 3,
    'global isolation: every property our own');

# -- robustness -------------------------------------------------------------

$err = with_plugin(props => sub { die "broken plugin\n" }, opts => {});
is_deeply(ours(), PVE::Storage::Custom::OntapNvmeTcpPlugin::_own_properties(),
    'a plugin whose properties() dies: our own properties, as before');

# a plugin that does the same and asks this one back
my $asked = 0;
$err = with_plugin(
    props => sub {
        $asked++;
        my $theirs = PVE::Storage::Custom::OntapNvmeTcpPlugin->properties();
        my %p = %truenas;
        delete $p{debug} if $theirs->{debug};
        return \%p;
    },
    opts => \%truenas_opts,
);
ok($asked < 10, 'asking back does not loop');
ok(ours()->{debug}, '... it gave way, ours is kept');
ok(!defined($err), '... and init works') or diag($err);

# the log line: to the system log, once per process and property
{
    require PVE::SafeSyslog;
    my @lines;
    no warnings 'redefine';
    local *PVE::SafeSyslog::syslog = sub { push @lines, [@_] };
    $real_log->('debug', 'thirdparty');
    $real_log->('debug', 'thirdparty');
    $real_log->('debug', 'core');
    is(scalar(@lines), 2, 'logged once per property and origin');
    is_deeply([@{ $lines[0] }[0, 1]], ['warning', '%s'], '... as a warning, never a format');
    is($lines[0][2], "ontapnvme storage plugin: property 'debug' is also defined by storage"
        . " plugin type 'thirdparty'; using that definition, as two would stop PVE::Storage"
        . " from loading. Values it does not accept are dropped when storage.cfg is read",
        '... saying what and why');
    like($lines[1][2], qr/is also defined by Proxmox VE itself;/, '... the core named as such');
}

# leave the registry as it was
delete $pdata->{plugins}{thirdparty};
delete $pdata->{plugindata}{thirdparty};
ok(eval { PVE::Storage::Plugin->init(); 1 }, 'registry restored');

done_testing();
