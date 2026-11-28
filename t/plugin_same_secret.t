#!/usr/bin/perl

# The current ONTAP password a user other than root@pam gives to prove a
# new mgmt_ip (or verify_ssl turned off) is compared with the stored one as
# the file holds it: UTF-8 for one set with pvesm, whose arguments are
# bytes, but Latin-1 for one set through the API with no character above
# U+00FF, which PVE's file_set_contents prints so. The API hands the given
# one over as characters: the bytes of either match, another password does
# not. The secrets go to an empty temporary directory (see NoPmxcfs);
# nothing touches ONTAP or /etc/pve.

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

my $P = 'PVE::Storage::Custom::OntapNvmeTcpPlugin';
my $same = $P->can('_same_secret');

# $password saved as the storage's, the way $how sets it, then read back
sub stored {
    my ($password, $how) = @_;

    my $v = $password;
    if ($how eq 'api') {
        utf8::upgrade($v);
    }
    else {
        utf8::encode($v);
    }
    {
        # a wide character, as file_set_contents prints one
        local $SIG{__WARN__} = sub { };
        PVE::Storage::Custom::OntapNvmeTcpPlugin::_save_password('st1', $v);
    }

    return PVE::Storage::Custom::OntapNvmeTcpPlugin::_read_password('st1');
}

# as the API hands it over: characters
sub given {
    my ($password) = @_;

    my $v = $password;
    utf8::upgrade($v);

    return $v;
}

for my $case (
    ['ASCII', 'Secret-123'],
    ['Latin-1 range', "p\x{e4}ssw\x{f6}rd"],
    ['wide', "p\x{20ac}ssword"],
) {
    my ($what, $pw) = @$case;
    for my $how (qw(api pvesm)) {
        my $stored = stored($pw, $how);
        is($same->($stored, given($pw)), 1, "$what, set with $how: the same password matches");
        is($same->($stored, given("${pw}x")), 0, '... another does not');
    }
}

is($same->(stored("p\x{e4}ss", 'api'), given('pass')), 0,
    'a Latin-1 password: its ASCII look-alike does not match');

done_testing();
