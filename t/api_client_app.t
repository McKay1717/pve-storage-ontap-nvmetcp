#!/usr/bin/perl

# Every request names the plugin and its release in X-Dot-Client-App, the
# unauthenticated probe included, and the release it names is the package's
# own: a version bump that forgets the client fails here. LWP is replaced by
# canned responses, nothing goes on the network.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/..";

use HTTP::Response;
use Test::More;

use PVE::Storage::OntapNvmeTcp::Api;

my @requests;
{
    no warnings 'redefine';
    *LWP::UserAgent::request = sub {
        my ($ua, $req) = @_;
        push @requests, $req;
        my $r = HTTP::Response->new(200, 'OK', ['Content-Type' => 'application/json'],
            '{"records":[],"num_records":0}');
        $r->request($req);
        return $r;
    };
}

# the version the package is built as: debian/changelog's first entry, which
# the Makefile's VERSION and PKGREL must match
sub package_version {
    my $root = "$FindBin::Bin/..";
    open(my $fh, '<', "$root/debian/changelog") or die "debian/changelog: $!\n";
    my $first = <$fh>;
    close($fh);
    my ($deb) = $first =~ /\Apve-storage-ontap-nvmetcp \(([^)]+)\)/
        or die "debian/changelog: no version on the first line\n";

    open($fh, '<', "$root/Makefile") or die "Makefile: $!\n";
    my %mk;
    while (defined(my $line = <$fh>)) {
        $mk{$1} = $2 if $line =~ /\A(VERSION|PKGREL)\s*=\s*(\S+)/;
    }
    close($fh);

    return ($deb, "$mk{VERSION}-$mk{PKGREL}");
}

my ($deb, $make) = package_version();
is($make, $deb, 'Makefile VERSION-PKGREL matches debian/changelog');

my $api = PVE::Storage::OntapNvmeTcp::Api->new(
    mgmt_ip => '10.0.0.2', username => 'pve', password => 'pw', vserver => 'svm1',
);

$api->_request('GET', '/storage/volumes?fields=name');
$api->_request('PATCH', '/storage/volumes/u-1', { size => 1 });
$api->probe();
is(scalar(@requests), 3, 'three requests sent');

for my $req (@requests) {
    my $what = $req->method . ' ' . $req->uri->path;
    is($req->header('X-Dot-Client-App'), "pve-storage-ontap-nvmetcp/$deb",
        "$what: X-Dot-Client-App names the plugin and the package version");
}
ok(!defined($requests[-1]->header('Authorization')), 'the probe still sends no credential');

done_testing();
