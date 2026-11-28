package TypeSchema;

# The properties a storage type has in a section config schema
# (PVE::Storage::Plugin->createSchema() or ->updateSchema()). Up to Proxmox VE
# 9.2 the schema lists the properties of all types in one 'properties' hash.
# Once a plugin isolates its properties (from 9.3, the in-tree 'nvmeof'), it is
# an 'allOf' of the common properties and a 'oneOf' with an entry for each
# type, marked by 'instance-type'. type_props() returns the type's own entry
# then, and the one hash before.

use strict;
use warnings;

use Exporter 'import';
our @EXPORT_OK = qw(type_props);

sub type_props {
    my ($schema, $type) = @_;

    return $schema->{properties} // {} if !$schema->{allOf} && !$schema->{oneOf};

    my @todo = ($schema);
    while (defined(my $s = shift @todo)) {
        next if ref($s) ne 'HASH';
        return $s->{properties} // {} if ($s->{'instance-type'} // '') eq $type;
        push @todo, @{ $s->{allOf} // [] }, @{ $s->{oneOf} // [] };
    }

    return {};
}

1;
