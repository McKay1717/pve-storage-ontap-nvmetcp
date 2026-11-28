#!/usr/bin/perl

# _api(): the storage's debug level reaches the REST client on every call,
# cached client included, without rebuilding it (debug is not part of the
# cache signature); a connection setting still rebuilds it. A storage
# without verify_ssl gets a client that checks the certificate. Needs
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

no warnings 'redefine';
local *PVE::Storage::Custom::OntapNvmeTcpPlugin::_read_password = sub { return 'pw' };
use warnings 'redefine';

my $api_for = \&PVE::Storage::Custom::OntapNvmeTcpPlugin::_api;
my $scfg = { type => 'ontapnvme', mgmt_ip => '10.0.0.2', username => 'pve', vserver => 'svm1' };

my $api = $api_for->({ %$scfg, debug => 3 }, 'ontaptest');
is($api->{debug}, 3, 'new client gets the debug level');

my $again = $api_for->({ %$scfg, debug => 1 }, 'ontaptest');
is($again, $api, 'debug change keeps the cached client');
is($api->{debug}, 1, 'debug level updated on the cached client');

$api_for->($scfg, 'ontaptest');
is($api->{debug}, 0, 'debug unset means 0');

my $other = $api_for->({ %$scfg, mgmt_ip => '10.0.0.3', debug => 2 }, 'ontaptest');
isnt($other, $api, 'connection setting change rebuilds the client');
is($other->{debug}, 2, 'rebuilt client gets the debug level');

# certificate checks: on for a storage without verify_ssl, off only with 0
is($api->{ua}->ssl_opts('SSL_verify_mode'), 1, 'no verify_ssl: certificate checked');
is($api->{ua}->ssl_opts('verify_hostname'), 1, '... and host name');
my $unchecked = $api_for->({ %$scfg, verify_ssl => 0 }, 'ontaptest');
is($unchecked->{ua}->ssl_opts('SSL_verify_mode'), 0, 'verify_ssl 0: certificate not checked');

# this plugin's own definition: properties() yields to another plugin of the
# node that defines 'debug' too (see plugin_property_clash.t)
my $props = PVE::Storage::Custom::OntapNvmeTcpPlugin::_own_properties();
is($props->{debug}{maximum}, 3, 'debug accepts level 3');
is($props->{debug}{minimum}, 0, 'debug minimum unchanged');

PVE::Storage::Custom::OntapNvmeTcpPlugin::_invalidate_api_cache('ontaptest');

done_testing();
