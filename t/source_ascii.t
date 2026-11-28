#!/usr/bin/perl

# The sources that produce messages hold ASCII only.
#
# PVE's fork_worker ends a failed task with
#     my $msg = "TASK ERROR: $err\n";
#     POSIX::write($resfh, $msg, length($msg));
# (PVE::RESTEnvironment), a number of characters taken for a number of bytes.
# The plugin's messages are byte strings. Joined to a decoded string (a
# parameter of the request, such as a snapshot name), a message becomes a
# character string, and each of its bytes above 127 a character of its own,
# which takes two bytes in the task log: a UTF-8 em dash (3 bytes) came out as
# 6 bytes of mojibake, and the message lost its last 3 bytes, in the output
# of qm, in the task log and in the task list of the GUI. With ASCII only,
# characters and bytes are the same count whatever PVE does with the string.
#
# The rule is on whole files, comments included: a comment is not a message,
# but a rule on whole files needs no parser. Runs anywhere, without PVE.

use strict;
use warnings;

use FindBin;
use Test::More;

my @sources = (
    'PVE/Storage/Custom/OntapNvmeTcpPlugin.pm',
    'PVE/Storage/OntapNvmeTcp/Api.pm',
    'bin/ontapnvme-move',
);

for my $rel (@sources) {
    my $path = "$FindBin::Bin/../$rel";
    open(my $fh, '<:raw', $path) or die "cannot open $path: $!\n";
    my @bad;
    while (my $line = <$fh>) {
        push @bad, $. if $line =~ /[^\x00-\x7F]/;
    }
    close($fh);
    is(scalar(@bad), 0, "$rel holds ASCII only")
        or diag("non-ASCII bytes on line(s) " . join(', ', @bad));
}

# What the rule buys, on the model of fork_worker: the count PVE passes to
# POSIX::write is the count of bytes it has to write.
sub task_error_counts {
    my ($message, $decoded) = @_;
    my $msg = "TASK ERROR: $message '$decoded'\n";
    my $chars = length($msg);
    utf8::encode($msg) if utf8::is_utf8($msg); # the bytes POSIX::write sees
    return ($chars, length($msg));
}

my $snapname = 'A1';
utf8::upgrade($snapname); # as a decoded request parameter

my ($chars, $bytes) = task_error_counts("can't rollback - an ONTAP restore would delete", $snapname);
is($bytes, $chars, 'an ASCII message joined to a decoded string: as many bytes as characters');

($chars, $bytes) = task_error_counts("can't rollback \xe2\x80\x94 an ONTAP restore would delete", $snapname);
is($bytes, $chars + 3, 'the same with a UTF-8 em dash: 3 bytes more than PVE would write');

done_testing();
