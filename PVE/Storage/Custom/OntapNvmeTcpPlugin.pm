package PVE::Storage::Custom::OntapNvmeTcpPlugin;

# Copyright (C) 2026 Nicolas I. (McKay1717) <https://github.com/McKay1717>
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU Affero General Public License as published
# by the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU Affero General Public License for more details.
#
# You should have received a copy of the GNU Affero General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

use strict;
use warnings;

use Digest::SHA ();
use Fcntl qw(:flock O_CREAT O_RDWR);
use HTTP::Date qw(str2time);
use IO::Socket::IP;
use JSON;
use MIME::Base64 ();
use Socket ();
use POSIX qw(strftime);
use Time::HiRes ();

use PVE::Cluster;
use PVE::INotify;
use PVE::JSONSchema;
use PVE::RESTEnvironment;
use PVE::Tools qw(run_command file_read_firstline);

use PVE::Storage::OntapNvmeTcp::Api;

use base qw(PVE::Storage::Plugin);

# architecture: 1 VM disk = 1 NVMe namespace = 1 FlexVol volume
# multi-disk VMs are grouped in ONTAP consistency groups

my $SNAP_PREFIX = 'pve_snap_';
my $CG_PREFIX = 'pve_cg_vm_';
# what may follow vm-N-state- in a VM state volume's name (see parse_volname)
my $STATE_SUFFIX_RE = qr/[A-Za-z0-9_-]+/;
# the characters of the ONTAP volume names this plugin makes, and checks a
# name against before it goes into a query (see _ontap_vol_name_ok)
my $ONTAP_VOL_NAME_RE = qr/\A[A-Za-z0-9_]+\z/;
my $BASE_SNAP = 'pve_base'; # snapshot on a base image that linked clones spawn from
# common stem of pve_snap_* and pve_base: snapshot autodelete defers everything
# the plugin manages to last resort, sacrificing scheduled snapshots first
my $SNAP_DEFER_PREFIX = 'pve_';
my $VOL_OVERHEAD = 1.05; # WAFL metadata headroom
# 20 MiB is ONTAP's minimum size of a FlexVol, not of a namespace (documented
# minimum: 4096 bytes). A namespace gets the requested size, and 4 MiB at
# least. PVE takes a TPM state to have 4 MiB or more on any storage
# (TPMSTATE_DISK_SIZE in qemu-server), but a restore asks for the size of the
# archived device: for a state that was a file, the few KiB swtpm had
# written so far, a store swtpm cannot grow on a block device (it then fails
# at the VM's first stop and makes a new TPM at the next start). 4 MiB is
# also what the vma reader tolerates above the archived size, so a tpmstate
# restored from a .vma passes its size check whatever its size in the
# archive.
my $MIN_VOL_BYTES = 20 * 1024 * 1024;
my $MIN_NS_BYTES = 4 * 1024 * 1024;
# The sizes PVE asks for the variables of an EFI disk, in KiB (OVMF_VARS.fd
# and OVMF_VARS_4M.fd of pve-edk2-firmware): left as asked, below that
# minimum. The EFI disk of a running VM is moved or cloned by a mirror, and
# QEMU wants its target to have the size of its source, which is the size of
# the variables whatever the disk under them. Only for a machine version of
# 10.0 or later does qemu-server give QEMU that size for a larger target
# (its bug #3227): for an older one, a VM not restarted since PVE 9 or a
# Windows guest, the mirror onto a 4 MiB namespace fails with "Source and
# target image have different sizes". A TPM state archived at one of these
# very sizes would get no more either; swtpm 0.8 was seen to write 8704 to
# 16896 bytes.
my %EFIVARS_KIB = (128 => 1, 528 => 1);
my $NS_ALIGN = 4096; # namespace block_size (see the client's create_namespace)

# lookups of an object ONTAP has just created (see _retry_lookup)
my $LOOKUP_TRIES = 5;
my $LOOKUP_TRIES_SVM = 12;

# pmxcfs aborts the code run under one of its locks (PVE's storage lock
# around allocations, deletes and clones, the per-VM lock of _cg_lock) with
# an alarm after 60 s. The REST calls made under such a lock share
# $LOCK_BUDGET seconds (see the client's lock_budget); the rollback of an
# operation that failed, or ran out of time, gets $CLEANUP_BUDGET seconds of
# its own, so both end before the alarm, or what is left of the two after
# the operation's start if that is more (an operation that failed early).
# So does the restore of a snapshot rollback, which leaves nothing to roll
# back (see volume_snapshot_rollback).
# An operation's write is only sent with at least 16 s of its budget left
# (see the client's _request), which would leave a rollback a few seconds
# for its writes: they are sent until $CLEANUP_WRITE_MARGIN seconds before
# its end (see the client's $WRITE_MARGIN), as its lookup then checks what
# they did. pmxcfs suspends that alarm while a nested lock is held: an
# allocation or linked clone gives the work it does under the per-VM lock a
# budget of its own, started once that lock is held, but ending at the latest
# $LOCK_HOLD_SECS seconds after the operation started, so that with its
# rollback PVE's storage lock is released before pmxcfs's 120 s lock
# lifetime runs out.
my $LOCK_BUDGET = 38;
my $CLEANUP_BUDGET = 20;
my $CLEANUP_WRITE_MARGIN = 3;
my $LOCK_HOLD_SECS = 95;

# how long an operation waits for PVE's storage lock (see
# cluster_lock_storage)
my $STORAGE_LOCK_WAIT = 90;

# A restore that ONTAP accepted and has not finished when the time of the
# per-VM lock is up is followed after the lock, for $RESTORE_WAIT seconds
# (see volume_snapshot_rollback): the restore of a consistency group of four
# small disks that took 1 s in the afternoon took a lab's array 64 s under
# its nightly load. ONTAP has the namespace of a volume it restores offline
# meanwhile (46 of those 64 s): the rollback returns once it is online
# again, which it waits $RESTORE_SETTLE seconds for.
my $RESTORE_WAIT = 600;
my $RESTORE_SETTLE = 120;

# The seconds a rollback gets (see $CLEANUP_BUDGET) of an operation that
# started at $started, or with no start known
sub _cleanup_secs {
    my ($started) = @_;

    my $secs = $CLEANUP_BUDGET;
    if (defined($started)) {
        my $rest = $started + $LOCK_BUDGET + $CLEANUP_BUDGET - time();
        $secs = $rest if $rest > $secs;
    }

    return $secs;
}

# The rollback of a new disk whose consistency-group step failed first takes
# it back out of the CG (see _undo_cg_join), in at most $CG_UNDO_SECS
# seconds of the rollback's budget, the wait for the VM's lock (at most
# $CG_UNDO_LOCK_WAIT seconds) included: the volume's teardown that follows
# keeps the rest.
my $CG_UNDO_SECS = 8;
my $CG_UNDO_LOCK_WAIT = 3;

# The rollback of a volume create whose outcome is open follows its job, then
# looks for the volume, until $CREATE_UNDO_TEARDOWN seconds before the end of
# the rollback's budget, which the volume's teardown keeps: enough for the
# delete of an empty volume to take it offline without taking the DELETE's
# time (see _undo_volume_create and the client's delete_volume). A linked
# clone's FlexClone, whose namespace goes first, may not fit in it on an
# array slow to answer: what is left is then said, as is a volume ONTAP
# makes too late for the rollback to find.
my $CREATE_UNDO_TEARDOWN = 10;

# PVE's volume_size_info timeouts are sized for a local stat or qemu-img: a
# REST lookup gets at least this many seconds (see volume_size_info)
my $SIZE_INFO_MIN_TIMEOUT = 10;

# how long volume_resize waits for this node's kernel to see the new size,
# and after how long without the change it forces a namespace rescan
my $HOST_RESIZE_WAIT = 15;
my $HOST_RESIZE_RESCAN_AFTER = 2;

# how long a handoff that moves a namespace to another subsystem waits for
# this node's device of it to go, and the seconds it allows its unmap: with
# the time its map to the other subsystem needs (see _handoff_subsystem_map)
my $HANDOFF_DEV_WAIT = 5;
my $HANDOFF_UNMAP_SECS = 2;
# How many lock periods a handoff may take, each with a time budget of its
# own (see ontap_handoff_volume). 'our': the tests of a single period set 1.
our $HANDOFF_PERIODS = 3;

# how long the lookup of a volume's device waits for a device of its
# namespace left under a subsystem ONTAP no longer maps it to, to go after
# its controllers rescanned (see _stale_dev_check)
my $STALE_DEV_WAIT = 3;

# where the kernel shows block devices and NVMe controllers ('our': tests
# point it at a tree of their own)
our $SYSFS = '/sys';

# the kernel's list of keys (see _tls_key_loaded); 'our': tests point it
# elsewhere
our $PROC_KEYS = '/proc/keys';

# where the kernel shows processes, mounts and swap (see _local_users);
# 'our': tests point it elsewhere
our $PROC = '/proc';

# Deleting a disk is refused while it is in use on the node that deletes it
# (see _refuse_local_use). A user that is gone within $IN_USE_SETTLE seconds
# (udev or blkid probing the device) does not count; the search of the
# processes' open files stops after $IN_USE_SCAN_SECS seconds. Taking down
# idle guest LVM volumes the host activated on it (see
# _release_idle_guest_lvm) gets $IN_USE_RELEASE_SECS seconds in all.
my $IN_USE_SETTLE = 1.5;
my $IN_USE_SCAN_SECS = 2;
my $IN_USE_RELEASE_SECS = 10;

# LVM's reporting and scanning commands open every block device of the node
# to read its label, and nothing else: the namespaces too, unless a filter
# keeps host LVM off them. pvestatd runs 'vgs' for each LVM storage of the
# node every ten seconds. Such a command does not use the disk and loses
# nothing when it goes, so it does not refuse a delete; and it keeps the
# devices of its scan open until the scan is over, for minutes when one of
# them does not answer (a namespace ONTAP is restoring, the flush of a large
# copy), which no wait of $IN_USE_SETTLE seconds outlasts. Commands that
# change or activate something (vgchange, lvcreate, pvscan, which activates
# volumes with --cache -aay, 'lvm' itself) are not in the list.
my %LVM_SCAN = map { $_ => 1 }
    qw(vgs pvs lvs vgscan lvscan vgdisplay pvdisplay lvdisplay);

# Activation runs on every pvestatd poll and before every VM start. When it
# asks ONTAP, each GET waits at most $ACTIVATE_GET_TIMEOUT seconds for an
# answer and all of them together get $ACTIVATE_BUDGET seconds; a write keeps
# its own, longer timeout (cutting one short turns a slow success into a
# failure), but is not started once the budget is spent. The activation of
# 'pvesm add', under PVE's lock on storage.cfg, is bounded by the add's time
# as well, its writes included (see %ADD_LOCK_END).
my $ACTIVATE_GET_TIMEOUT = 10;

# What 'nvme netapp ontapdevices' gets to answer (see _ontapdevices): for
# the device of one namespace that sysfs does not show, and for a volume
# looked up without the management API (see _find_dev_inband), which a VM
# start then has nothing else to go by.
my $ONTAPDEVICES_TIMEOUT = 15;
my $INBAND_TIMEOUT = 30;
my $ACTIVATE_BUDGET = 20;

# Housekeeping runs from status(), pvestatd's poll, never from activation,
# which every VM start, migration and task runs: node-wide, the sweep for
# objects stranded by interrupted operations at most every
# $STRANDED_SWEEP_SECS seconds, with $SWEEP_BUDGET seconds for its REST
# calls, and the autosize-ceiling sweep every $CAPACITY_SWEEP_SECS seconds
# (see _stamp_due, _housekeeping)
my $STRANDED_SWEEP_SECS = 3600;
my $SWEEP_BUDGET = 20;
my $CAPACITY_SWEEP_SECS = 300;
# how long the stranded-object sweep waits for a VM's lock
my $SWEEP_LOCK_WAIT = 5;

# status() warns hourly while the space it reports is this many percent used
# (see _warn_fill)
my $FILL_WARN_PCT = 90;

# The update hooks run inside PVE's lock on storage.cfg, which every other
# storage change of the cluster waits for and whose code pmxcfs aborts after
# 60 s: they are done with ONTAP $UPDATE_HOOK_SECS seconds after they start.
# A reconcile of the existing objects with a changed option gets what is
# left, at most $RECONCILE_SECS seconds, and pvestatd finishes it outside
# the lock, at most every $RECONCILE_RETRY_SECS seconds, starting on objects
# for $RECONCILE_SECS seconds, each write with the time ONTAP has to answer
# it (see _resume_reconciles). A reconcile pending for more than
# $RECONCILE_STUCK_SECS seconds is warned about hourly. The value it was left
# for must be in the configuration pvestatd works from: one that is not, for
# $RECONCILE_COMMIT_SECS seconds (pvestatd reads storage.cfg once per cycle,
# possibly before the update was saved; it takes far less than that), was
# not saved or was replaced since.
my $UPDATE_HOOK_SECS = 45;
# on_delete_hook runs in that lock too: its volume listing gets this many
# seconds (see _check_empty_before_delete)
my $DELETE_CHECK_SECS = 40;
my $RECONCILE_SECS = 20;
my $RECONCILE_RETRY_SECS = 60;
my $RECONCILE_STUCK_SECS = 1800;
my $RECONCILE_COMMIT_SECS = 300;

# 'pvesm add' runs on_add_hook, then this node's activation, inside that same
# lock: on_add_hook is done with ONTAP $ADD_HOOK_SECS seconds after it
# starts, so that the activation's own budget (see $ACTIVATE_BUDGET) still
# ends before pmxcfs's alarm. Its checks that only warn when ONTAP gives no
# answer (the aggregate, the volumes already named like the storage's) share
# at most $ADD_CHECK_SECS seconds, and leave the subsystem and host entry
# steps that follow what they need (see _add_checks); with less than
# $ADD_CHECK_MIN_SECS seconds for them, they are skipped.
my $ADD_HOOK_SECS = 35;
my $ADD_CHECK_SECS = 10;
my $ADD_CHECK_MIN_SECS = 3;

# The end of the lock time of the 'pvesm add' of a storage that this process
# runs, by storage ID: on_add_hook's $ADD_HOOK_SECS and the activation's
# $ACTIVATE_BUDGET after the start of the hook's requests. The activation
# that follows takes it, so that its REST calls end then, its writes
# included: a host entry on_add_hook left to it is a write, which the
# activation budget alone does not bound (see _ensure_subsystem_and_host).
my %ADD_LOCK_END;

# A check that found the subsystem and this node's host entry as configured
# is trusted for $ACTIVATE_VERIFY_TTL seconds (see _verify_activation), by
# every process of the node: each storage has a stamp file under
# $ACTIVATE_RUN_DIR, a tmpfs gone at reboot like the connections and keyring
# entries the check vouches for. The node-wide rate limits keep their stamps
# there too (see _stamp_due). 'our': tests point it elsewhere.
my $ACTIVATE_VERIFY_TTL = 600;
our $ACTIVATE_RUN_DIR = '/run/ontapnvme';

# this process's copy of those checks, storeid => { digest, time, target_nqn }
my %ACTIVATE_VERIFIED;

# per-process cache of API clients, keyed by storeid. Reused across calls so
# the LWP handle and the resolved SVM UUID survive within a daemon worker.
# Invalidated on storage update/delete (see hooks).
my %API_CACHE;

# per-process cache of each storage's NVMe/TCP portals, storeid => { sig,
# time, portals }, so that pvestatd's polls do not pay a LIF discovery GET.
# Keyed on everything that defines the portal set (see _portal_sig): a
# 'pvesm set' on any node reaches the daemons of every node at their next
# activation, where the update hooks only reach the process they run in. A
# list older than $PORTAL_TTL seconds is asked for again, which picks up a
# LIF added, removed or re-addressed on ONTAP and a portal host name's new
# address.
my %PORTAL_CACHE;
my $PORTAL_TTL = 600;

# NVMe/TCP discovery port: the portals are discovery controllers ('nvme
# connect-all' asks them), which on ONTAP are the data LIFs themselves
my $NVME_DISCOVERY_PORT = 8009;

# NVMe/TCP I/O port, which a connect naming the subsystem goes to directly
# (with bidirectional DH-HMAC-CHAP or TLS, see _nvme_connect_portal): the
# IANA port and nvme-cli's default for I/O controllers, assumed to be the one
# ONTAP's NVMe/TCP LIFs take them on
my $NVME_IO_PORT = 4420;

# A portal without a path to the storage's subsystem is connected again at
# most every $HEAL_INTERVAL seconds per storage on the node, after a TCP
# probe of the port it is connected on of at most $PROBE_TIMEOUT seconds; the
# attempts of one activation stop after $HEAL_BUDGET seconds unless no path
# is up at all. Portals still without a path are warned about at most every
# $PATH_WARN_INTERVAL seconds (see _nvme_ensure_connected).
my $HEAL_INTERVAL = 60;
my $PROBE_TIMEOUT = 2;
my $HEAL_BUDGET = 10;
my $PATH_WARN_INTERVAL = 3600;

# Paths that all stay down while the kernel brings them back are warned about
# at most every $PATH_WARN_INTERVAL seconds too, once this process has seen
# none of them live for $NOT_LIVE_WARN_AFTER seconds, looking at least that
# often (see _warn_paths_not_live): storeid => { since, seen }, when it
# first and last did.
my $NOT_LIVE_WARN_AFTER = 60;
my %NOT_LIVE;

# controller states (sysfs) of a path that is up, or that the kernel is
# bringing (back) up by itself: another connection must not race it
my %PATH_STATES = map { $_ => 1 } qw(live connecting resetting new);

# per-process cache "storeid/ontap_name" => { uuid, name, pid, time,
# created } of resolved namespaces. Lets path() match a namespace that
# activation just resolved to its device by UUID (see
# _find_nvme_device_for_namespace) without asking ONTAP again: a VM start
# activates its volumes first, and path() then finds them here. An entry
# can go stale while both namespaces live on: a rename (a disk reassigned
# to another VM, create_base, ontapnvme-move) keeps the namespace's UUID
# and its map, and a new volume of the old name gets another namespace;
# only the process that renamed drops its entry. So an entry is trusted
# only by the process that wrote it ('pid': never by a task forked from it,
# like the API client), for $NS_CACHE_TTL seconds ('time'), and never by
# activate_volume, which always resolves the name again (see
# _volume_device), with the ONTAP-side offline check, and refreshes it.
# While the management API is down, the device is found in-band instead,
# by name (see _find_dev_inband). 'created' is when this process created
# the namespace (see $FRESH_SECS), 'restored' when it saw it online again
# after restoring its volume (see _await_restored_namespace).
my %NS_CACHE;
my $NS_CACHE_TTL = 60;

# path() answers for a volume without a device on this node with a path in
# $UNAVAILABLE_DIR, which nothing creates (see _unavailable_path); this
# process's answers, path => why there was no device
my $UNAVAILABLE_DIR = '/dev/ontapnvme-unavailable';
my %UNAVAILABLE;

# A namespace this process created less than $FRESH_SECS seconds ago is
# about to be written to, by whoever allocated it, often without activating
# it first (a restore, a RAM-state save): path() stays strict for it.
my $FRESH_SECS = 300;

# when path() last forced connecting the portals without a path of a storage
# in this process (see _path_force)
my %PATH_FORCED;

# The management API of a storage did not answer, storeid => { time,
# mgmt_ip }: set when check_connection's probe fails or activation or path()
# get no usable answer, and trusted for $API_DOWN_SECS seconds. PVE calls
# activate_storage, activate_volume, status and path() right after
# check_connection, in the same process: none of them then waits for ONTAP.
my %API_DOWN;
my $API_DOWN_SECS = 30;

# storages whose unanswering management API this process warned about, until
# it answers again
my %API_DOWN_WARNED;

# volumes this process warned about nearing their autosize ceiling
# (re-armed on recovery)
my %CAPACITY_WARNED;

# storages whose aggregate status() could not find (warned once, see status)
my %AGGR_MISSING_WARNED;

# the space figures an svm_scoped status() last read, storeid => { sig,
# time, space => [total, free, used] }, reused for $SVM_SPACE_TTL seconds
# (see _svm_scoped_status)
my %SVM_SPACE_CACHE;
my $SVM_SPACE_TTL = 60;

# per-storage timestamp of the last check of the configuration itself (see
# _warn_config_problems)
my %CONFIG_CHECK_TS;

# per storage, then per problem: timestamp of the last warning about this
# node's host entry (see _warn_host_auth)
my %HOST_AUTH_WARNED;

# longest storage_prefix accepted at 'pvesm add' (see _prefix_problem)
my $PREFIX_MAX = 64;

# consistency groups this process restored, "vmid/snap" => { CG UUID => 1 }.
# A VM rollback restores the CG for its first member disk, which reverts the
# other members with it (see volume_snapshot_rollback). Dropped when the
# process takes a new snapshot of that VM. The CG, not the storage, tells
# which disks a restore covered: storages that share a prefix on one SVM
# (unsupported, but existing ones keep working) share the VM's CG, and a
# VM's disks on two ONTAP systems are in two CGs.
my %CG_RESTORED;

# rollback warnings this process already gave (see _warn_rollback_foreign)
my %ROLLBACK_WARNED;

# Whether every disk of a CG has its own copy of a CG snapshot, to be
# restored from disk by disk (see _member_copies), as this process looked it
# up: "vmid/snap" => { CG UUID => { members => the disks looked at, missing
# => those without a copy, time => when } }. volume_rollback_is_possible,
# which PVE calls for every disk before it stops the VM and again right
# before each disk's rollback, looks it up outside any lock; the rollback,
# under the VM's lock, uses what it found instead of spending the lock's
# time on it. Looked up again once $COPIES_CHECK_TTL seconds old, or for
# other disks; dropped when the process takes a new snapshot of that VM, or
# deletes that snapshot. A check volume_rollback_is_possible made or
# accepted for a disk ({ vouched => { volume UUID => when } }) stays good
# for that disk's rollback for $COPIES_CHECK_TTL seconds from then: PVE
# calls the rollback right after it, and the lookups the rollback makes
# under the lock before the restore must not age it out of use.
my %COPIES_CHECKED;
my $COPIES_CHECK_TTL = 60;

# CG snapshots this process took, "vmid/snap" => { CG UUID => 1 }. PVE
# snapshots a VM disk by disk, one volume_snapshot call each in the same
# worker: the CG snapshot taken for the first member covers the others, which
# reuse it, also when they are on another storage that shares the CG (see
# %CG_RESTORED). Any other snapshot already carrying the name is a leftover of
# an older point in time and is refused (see _refuse_stale_snapshot).
my %CG_SNAP_TAKEN;

# -- password management -----------------------------------------------
# sensitive properties live in /etc/pve/priv/storage/<storeid>.pw

# the directory of those files ('our': tests point it at one of their own)
our $PRIV_DIR = '/etc/pve/priv/storage';

sub _secret_file {
    my ($storeid, $kind) = @_;

    # defence in depth: PVE validates storage IDs, but never build a filesystem
    # path from an id (or kind) that could escape the priv directory. The
    # rule is PVE's own for storage IDs (JSONSchema parse_id), so no
    # configured storage is refused; the path is built from the captures,
    # which also untaints it for the daemons running under -T (checking a
    # value, or s/// on it, leaves it tainted: only a capture does not).
    my ($id) = ($storeid // '') =~ m{\A([a-z][a-z0-9\-_.]*[a-z0-9])\z}i
        or die "invalid storage id\n";
    my ($k) = ($kind // '') =~ m{\A([a-z]+)\z}
        or die "invalid secret kind\n";

    return "$PRIV_DIR/${id}.${k}";
}

sub _password_file { return _secret_file($_[0], 'pw'); }

sub _read_secret {
    my ($storeid, $kind) = @_;

    my $f = _secret_file($storeid, $kind);
    return undef if !-f $f;
    my $v = file_read_firstline($f);
    chomp $v if defined($v);
    return (defined($v) && $v ne '') ? $v : undef;
}

sub _save_secret {
    my ($storeid, $kind, $value) = @_;

    my $f = _secret_file($storeid, $kind);
    mkdir $PRIV_DIR, 0700 if !-d $PRIV_DIR;
    # apply 0600 atomically (the mode is set on the temp file before the rename)
    # so the secret is never briefly readable with default perms
    PVE::Tools::file_set_contents($f, "$value\n", 0600);
}

sub _delete_secret {
    my ($storeid, $kind) = @_;

    my $f = _secret_file($storeid, $kind);
    unlink $f if -f $f;
}

sub _read_password {
    my ($storeid) = @_;

    my $pw = _read_secret($storeid, 'pw');
    die "password file not found for storage '$storeid'. Set the password"
        . " with 'pvesm set $storeid --password'.\n"
        if !defined($pw);

    return $pw;
}

sub _save_password { return _save_secret($_[0], 'pw', $_[1]); }

# NVMe in-band auth / TLS secrets for a storage, read back from the priv dir
sub _nvme_auth {
    my ($storeid) = @_;

    return {} if !$storeid;
    return {
        dhchap_secret => _read_secret($storeid, 'dhchap'),
        dhchap_ctrl   => _read_secret($storeid, 'dhchapc'),
        tls_psk       => _read_secret($storeid, 'tlspsk'),
    };
}

# The NVMe secret properties, with the kind of their file in the priv dir
# and the format of their value
my @NVME_SECRETS = (
    ['nvme_dhchap_secret',      'dhchap',  'dhchap'],
    ['nvme_dhchap_ctrl_secret', 'dhchapc', 'dhchap'],
    ['nvme_tls_psk',            'tlspsk',  'tls'   ],
);

# The formats 'nvme gen-dhchap-key' and 'nvme gen-tls-key' print, which
# nvme-cli, libnvme and the kernel check: '<prefix>:<hash>:<base64>:', the
# base64 of the key and of its CRC-32 (little-endian). The hash fixes the
# key's length in bytes; a DH-HMAC-CHAP secret without one (00) may have any
# of the three. A PSK without one is refused: nvme-cli makes none, and
# ONTAP's documentation shows none.
my %SECRET_FORMATS = (
    dhchap => {
        what    => 'a DH-HMAC-CHAP secret',
        prefix  => 'DHHC-1',
        lengths => { '00' => [32, 48, 64], '01' => [32], '02' => [48], '03' => [64] },
        tool    => 'nvme gen-dhchap-key',
    },
    tls => {
        what    => 'an NVMe/TCP-TLS PSK in interchange format',
        prefix  => 'NVMeTLSkey-1',
        lengths => { '01' => [32], '02' => [48] },
        tool    => 'nvme gen-tls-key',
    },
);

# CRC-32 of $data, the one of zlib (reflected polynomial 0xedb88320)
sub _crc32 {
    my ($data) = @_;

    my $crc = 0xffffffff;
    for my $byte (unpack('C*', $data)) {
        $crc ^= $byte;
        $crc = ($crc >> 1) ^ ($crc & 1 ? 0xedb88320 : 0) for 1 .. 8;
    }

    return $crc ^ 0xffffffff;
}

# What keeps $value from being NVMe secret property $prop (see
# %SECRET_FORMATS), or undef. Never quotes the value.
sub _secret_problem {
    my ($prop, $value) = @_;

    my ($format) = map { $_->[2] } grep { $_->[0] eq $prop } @NVME_SECRETS;
    my $f = $SECRET_FORMATS{ $format // return undef };
    my ($hash, $b64) = ($value // '') =~ m{\A\Q$f->{prefix}\E:([0-9]{2}):([A-Za-z0-9+/]+={0,2}):\z}
        or return "is not $f->{what} ('$f->{prefix}:<hash>:<base64>:')";
    my $lengths = $f->{lengths}{$hash}
        // return "has hash identifier $hash, not one of "
        . join(', ', sort keys %{ $f->{lengths} });
    my $raw = MIME::Base64::decode_base64($b64);
    my $len = length($raw) - 4;
    return "holds a key of " . ($len < 0 ? 0 : $len) . " bytes where hash identifier $hash"
        . " needs " . join(' or ', @$lengths)
        if !grep { $_ == $len } @$lengths;
    return "fails its checksum: characters were lost or changed when it was copied"
        if unpack('V', substr($raw, $len)) != _crc32(substr($raw, 0, $len));

    return undef;
}

# Refuse a new NVMe secret that nvme-cli or the kernel would refuse at the
# first connection (see _secret_problem), and a controller secret without a
# host secret, which neither ONTAP nor nvme-cli would ever be given.
# $sensitive holds the new values (undef: deleted, '': left as it is),
# $have the current ones.
sub _check_new_secrets {
    my ($sensitive, $have) = @_;

    for my $s (@NVME_SECRETS) {
        my $value = $sensitive->{ $s->[0] };
        next if !defined($value) || $value eq '';
        my $problem = _secret_problem($s->[0], $value) // next;
        die "$s->[0] $problem; '$SECRET_FORMATS{ $s->[2] }{tool}' makes one\n";
    }

    my @pair = qw(nvme_dhchap_secret nvme_dhchap_ctrl_secret);
    return if !grep { exists($sensitive->{$_}) } @pair;
    my ($host, $ctrl) = map {
        my $v = $sensitive->{$_};
        !exists($sensitive->{$_}) || (defined($v) && $v eq '') ? $have->{$_} : $v;
    } @pair;
    die "nvme_dhchap_ctrl_secret needs nvme_dhchap_secret: the controller secret is the"
        . " second half of bidirectional DH-HMAC-CHAP, and is never used without the host"
        . " secret. Set both, or delete both\n"
        if defined($ctrl) && $ctrl ne '' && (!defined($host) || $host eq '');
}

# Refuse a configuration that an add or update leaves with nvme_tls on and
# no nvme_tls_psk: TLS is only used with a PSK (see _connect_opts), and the
# storage would connect without it while its configuration says nvme_tls.
# One configured so before stays as it is (see _activate_tls_preflight) and
# keeps its other updates. $scfg is the current configuration ({} for an
# add), $update the options set, $delete those deleted (undef: not known,
# storage API 12, where only an update that sets nvme_tls is checked),
# $sensitive the new secrets (undef: deleted, '': kept) and $have the
# current ones.
sub _check_tls_psk {
    my ($scfg, $update, $delete, $sensitive, $have) = @_;

    return if !defined($delete) && !exists($update->{nvme_tls});
    my %deleted = map { $_ => 1 } @{$delete // []};
    my $tls_was = $scfg->{nvme_tls} ? 1 : 0;
    my $tls_is = exists($update->{nvme_tls}) ? ($update->{nvme_tls} ? 1 : 0)
        : $deleted{nvme_tls} ? 0 : $tls_was;
    my $psk_was = ($have->{nvme_tls_psk} // '') ne '' ? 1 : 0;
    my $v = $sensitive->{nvme_tls_psk};
    my $psk_is = (defined($v) && $v ne '') ? 1
        : ($deleted{nvme_tls_psk} || (exists($sensitive->{nvme_tls_psk}) && !defined($v))) ? 0
        : $psk_was;
    return if !$tls_is || $psk_is || ($tls_was && !$psk_was);

    die "nvme_tls needs nvme_tls_psk: without a PSK, connections are made without TLS. Set"
        . " nvme_tls_psk ('nvme gen-tls-key' makes one), or delete nvme_tls\n";
}

# -- API client factory ------------------------------------------------

sub _api {
    my ($scfg, $storeid) = @_;

    # the credentials are found by storage ID: without one the client would
    # die with a misleading "password required"
    die "internal error: ONTAP API client requested without a storage ID\n"
        if !defined($storeid) || $storeid eq '';

    my $password = _read_password($storeid);

    # Rebuild the cached client when any connection-relevant field changed.
    # The password is included because it is synced cluster-wide via pmxcfs:
    # a password change on one node must invalidate the cached client on every
    # other node's long-lived daemons (e.g. pvestatd), not just locally.
    my $sig = join('|', map { $_ // '' }
        @{$scfg}{qw(mgmt_ip username vserver verify_ssl svm_scoped)}, $password);

    my $cached = $API_CACHE{$storeid};
    if ($cached && $cached->{sig} eq $sig) {
        # debug is deliberately not in the signature: changing it must not
        # cost the client its connection, but must apply to the cached one
        $cached->{api}->set_debug($scfg->{debug});
        return $cached->{api};
    }

    my $api = PVE::Storage::OntapNvmeTcp::Api->new(
        mgmt_ip    => $scfg->{mgmt_ip},
        username   => $scfg->{username},
        password   => $password,
        vserver    => $scfg->{vserver},
        verify_ssl => $scfg->{verify_ssl},
        svm_scoped => $scfg->{svm_scoped},
        debug      => $scfg->{debug},
    );

    $API_CACHE{$storeid} = { sig => $sig, api => $api };

    return $api;
}

sub _invalidate_api_cache {
    my ($storeid) = @_;

    return if !defined($storeid);
    delete $API_CACHE{$storeid};
    delete $PORTAL_CACHE{$storeid};
    delete $HOST_AUTH_WARNED{$storeid};
    delete @NS_CACHE{ grep { m{^\Q$storeid\E/} } keys %NS_CACHE };
    delete $API_DOWN{$storeid};
    delete $API_DOWN_WARNED{$storeid};
    delete $SVM_SPACE_CACHE{$storeid};
    _forget_activation($storeid);
}

# -- cluster-wide per-VM lock ------------------------------------------

# All consistency-group mutations (snapshot create/rollback/delete, membership
# changes, CG cleanup) are check-then-act sequences against a shared ONTAP
# object, racing the same code on other cluster nodes - or on another storage
# of the same SVM. Serialize them on a pmxcfs lock keyed by SVM + VMID.
# Like any pmxcfs write this needs cluster quorum, which PVE requires for VM
# operations anyway. The 60s timeout bounds the lock acquisition; pmxcfs also
# bounds the locked code's runtime (~60s) - fine here, ONTAP snapshot
# operations are metadata-level and fast - and a waiter behind a long holder
# fails loudly with a lock timeout instead of racing. The locked code's REST
# calls end within $LOCK_BUDGET seconds, or sooner when an enclosing lock
# leaves less. $timeout (optional) shortens the wait for the lock. With
# $until (see $LOCK_HOLD_SECS), they get a budget of their own instead, which
# ends at $until at the latest, and the lock is not waited for past the time
# a write would still need.
sub _cg_lock {
    my ($scfg, $vmid, $code, $timeout, $until) = @_;

    # The lock name is a cluster-wide key: nodes running different releases
    # must derive the same one, so it stays exactly what it was. The captures
    # only untaint it (pmxcfs makes a directory of that name, which -T
    # refuses for a tainted one): s/// does not untaint.
    my $svm = $scfg->{vserver} // 'svm';
    $svm =~ s/[^A-Za-z0-9.-]/_/g;
    ($svm) = $svm =~ m{\A([A-Za-z0-9._-]*)\z};
    my ($id) = ($vmid // '') =~ m{\A([0-9]+)\z}
        or die "invalid VMID '" . ($vmid // '') . "' for a consistency-group lock\n";
    $timeout //= 60;
    if (defined($until)) {
        my $wait = int($until - time()) - PVE::Storage::OntapNvmeTcp::Api::write_floor();
        $timeout = $wait if $wait < $timeout;
        $timeout = 1 if $timeout < 1;
    }
    my $res = PVE::Cluster::cfs_lock_domain(
        "ontapcg-${svm}-${id}", $timeout,
        sub {
            return PVE::Storage::OntapNvmeTcp::Api::lock_budget($LOCK_BUDGET, $code)
                if !defined($until);
            my $secs = $until - time();
            $secs = $LOCK_BUDGET if $secs > $LOCK_BUDGET;
            return PVE::Storage::OntapNvmeTcp::Api::lock_budget($secs, $code, 1);
        },
    );
    die $@ if $@;

    return $res;
}

# A pause of $secs seconds of real time, for a wait whose length counts (a
# retry that gives up after so many attempts). A signal whose handler
# returns ends a sleep at once, and a caller may note a signal and go on, as
# ontapnvme-move does with a Ctrl-C during a handoff: each such signal would
# otherwise cut a pause short. A handler that dies (a task's abort, the
# pmxcfs lock's alarm) still ends it. Measured on the monotonic clock, which
# a step of the system time does not move.
sub _pause {
    my ($secs) = @_;

    my $clock = Time::HiRes::CLOCK_MONOTONIC();
    my $until = Time::HiRes::clock_gettime($clock) + $secs;
    while ((my $left = $until - Time::HiRes::clock_gettime($clock)) > 0) {
        Time::HiRes::sleep($left);
    }
}

# retry $check every $delay seconds up to $tries times; returns the first
# truthy result. Used to confirm ONTAP async operations whose job cannot be
# polled (an SVM-scoped account whose role may not read the job gets the 202
# back, see the client's _wait_for_job). Under a lock's time budget, no
# pause is made that leaves no time for the next lookup (see
# _lookup_time_after).
sub _poll_for {
    my ($tries, $delay, $check) = @_;

    for (my $i = 0; $i < $tries; $i++) {
        if ($i) {
            last if !_lookup_time_after($delay);
            _pause($delay);
        }
        my $res = eval { $check->() };
        # a failed check is made again; an abort of the task ends the wait
        die $@ if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($@);
        return $res if $res;
    }

    return undef;
}

# Is there time, under the lock's time budget if any (see the client's
# $LOCK_END), for a lookup after a pause of $pause seconds? The client sends
# a GET only with a second of the budget left: a pause past that would only
# make the operation, and the rollback that follows with a budget of its
# own, end later, past the alarm of the pmxcfs lock both run under.
sub _lookup_time_after {
    my ($pause) = @_;

    my $end = $PVE::Storage::OntapNvmeTcp::Api::LOCK_END;

    return (!defined($end) || $end - time() >= $pause + 1) ? 1 : 0;
}

# Look up an object ONTAP has just created, retrying while it is not found: a
# read that closely follows the create can miss the new object on a busy
# cluster (read-after-write lag), and an SVM-scoped account may be handed a
# 202 whose job it cannot follow while the object is still being created.
# Up to $tries attempts, pausing 1, 2, 3, 4 and then 5 s between them; returns
# the first true result, or undef. Unlike _poll_for an error is not retried
# but propagates, so a refused request (credentials, a missing privilege) is
# never turned into "not found" after a delay. Under a lock's time budget, a
# pause that would leave no time for the next lookup is not made: it dies as
# the client does for a request the budget refuses (see _lookup_time_after).
# $scfg (optional) only enables the debug trace of the retries.
sub _retry_lookup {
    my ($scfg, $what, $tries, $lookup) = @_;

    for my $attempt (1 .. $tries) {
        my $res = $lookup->();
        return $res if $res;
        last if $attempt >= $tries;
        _debug($scfg, 1, "$what not visible on ONTAP yet (attempt $attempt/$tries)")
            if $scfg;
        my $pause = $attempt < 5 ? $attempt : 5;
        die "ONTAP time budget exhausted: $what is not visible on ONTAP yet, and no time is"
            . " left to look again\n"
            if !_lookup_time_after($pause);
        _pause($pause);
    }

    return undef;
}

# The mark of the volume a create asks for, which it carries as its comment on
# ONTAP (see the client's create_volume and get_volume_identity): a random
# token, which tells it from another volume of the name, one made meanwhile by
# another storage with the same prefix on the SVM, or a deleted disk an
# administrator recovered under its old name
sub _create_mark {
    my $hex = '';
    if (open(my $fh, '<', '/dev/urandom')) {
        my $n = sysread($fh, my $bytes, 8);
        close($fh);
        $hex = unpack('H*', $bytes) if ($n // 0) == 8;
    }
    $hex = sprintf('%08x%08x', int(rand(2**32)), (time() ^ ($$ << 12)) & 0xffffffff)
        if $hex eq '';

    return "pve-storage-ontap-nvmetcp create $hex";
}

# attempts for confirming an object just created by a volume POST: longer for
# an SVM-scoped account, whose job may have been left running (see the
# client's _wait_for_job) after already outliving return_timeout
sub _create_lookup_tries {
    my ($api) = @_;

    return $api->is_svm_scoped() ? $LOOKUP_TRIES_SVM : $LOOKUP_TRIES;
}

# -- debug logging -----------------------------------------------------

sub _debug {
    my ($scfg, $level, $msg) = @_;

    my $debug = $scfg->{debug} // 0;
    return if $debug < $level;

    warn "ontapnvme :: $msg\n";
}

# A warning the task it is given in must not end "OK" with: PVE counts it and
# ends the task "WARNINGS: <n>", in the task list of the GUI too, while a
# plain warn is only a line of the task's log, which nobody opens after a
# task that says OK. For what a successful operation did that the operator
# did not ask for. Outside a task it is printed and logged.
sub _task_warn {
    my ($msg) = @_;

    PVE::RESTEnvironment::log_warn($msg);
}

# -- host NQN ----------------------------------------------------------

sub _get_host_nqn {
    my $nqn = file_read_firstline('/etc/nvme/hostnqn');
    chomp $nqn if $nqn;
    die "cannot read host NQN from /etc/nvme/hostnqn\n" if !$nqn;

    return $nqn;
}

# -- naming conventions ------------------------------------------------
# PVE volname:  vm-<vmid>-disk-<idx>  (hyphens)
# ONTAP name:   vm_<vmid>_disk_<idx>  (underscores, ONTAP forbids -)
# ONTAP CG:     pve_cg_vm_<vmid>
# Also: base-<vmid>-disk-<idx> (templates), vm-<vmid>-cloudinit,
# vm-<vmid>-state-<name> (RAM state) and vm-<vmid>-fleece-<n> (backup
# fleecing images), each under the storage's prefix.

sub _prefix {
    my ($scfg) = @_;

    return $scfg->{storage_prefix} // '';
}

sub _pve_to_ontap {
    my ($pve_name, $prefix) = @_;

    $prefix //= '';
    (my $ontap_name = $pve_name) =~ s/-/_/g;

    return "${prefix}${ontap_name}";
}

# Whether $vol_name is made only of the characters of the ONTAP volume names
# this plugin makes (letters, digits, '_'): a name with anything else would
# be read by ONTAP as a query pattern ('*', '|', '!', ...) and could match
# another volume, so lookups refuse it (see parse_volname)
sub _ontap_vol_name_ok {
    my ($vol_name) = @_;

    return defined($vol_name) && $vol_name =~ $ONTAP_VOL_NAME_RE ? 1 : 0;
}

sub _ontap_to_pve {
    my ($ontap_name, $prefix) = @_;

    $prefix //= '';
    my $pve_name = $ontap_name;
    $pve_name =~ s/^\Q$prefix\E// if $prefix;
    $pve_name =~ s/^vm_([0-9]+)_disk_([0-9]+)$/vm-$1-disk-$2/;
    $pve_name =~ s/^base_([0-9]+)_disk_([0-9]+)$/base-$1-disk-$2/;
    $pve_name =~ s/^vm_([0-9]+)_cloudinit$/vm-$1-cloudinit/;
    $pve_name =~ s/^vm_([0-9]+)_state_(.+)$/vm-$1-state-$2/;
    $pve_name =~ s/^vm_([0-9]+)_fleece_([0-9]+)$/vm-$1-fleece-$2/;

    return $pve_name;
}

# Is ONTAP volume $vol_name a backup fleecing image (vm-N-fleece-M)? vzdump
# allocates one per disk for the duration of a backup and frees it after:
# scratch data, never snapshotted or kept.
sub _is_fleece {
    my ($vol_name, $prefix) = @_;

    my $n = $vol_name // '';
    $n =~ s/^\Q$prefix\E// if length($prefix // '');

    return $n =~ m/^vm_[0-9]+_fleece_[0-9]+$/ ? 1 : 0;
}

# The PVE name of the base image a volume is a linked clone of, given the
# ONTAP name of its FlexClone parent: base-B-disk-J for one of this storage's
# base volumes, undef for any other parent (or none). PVE names a linked
# clone base-B-disk-J/vm-V-disk-I; list_images and rename_volume both build
# that name from here, so that they cannot disagree.
sub _linked_clone_base {
    my ($parent_vol, $prefix) = @_;

    $prefix //= '';
    return undef
        if !defined($parent_vol)
        || $parent_vol !~ m/^\Q$prefix\Ebase_[0-9]+_disk_[0-9]+$/;

    return _ontap_to_pve($parent_vol, $prefix);
}

sub _ontap_name {
    my ($vmid, $disk_idx, $prefix) = @_;

    $prefix //= '';

    return "${prefix}vm_${vmid}_disk_${disk_idx}";
}

sub _parse_ontap_disk_name {
    my ($name, $prefix) = @_;

    $prefix //= '';
    $name =~ s/^\Q$prefix\E// if $prefix;

    return ($1, 'cloudinit') if $name =~ m/^vm_([0-9]+)_cloudinit$/;
    return ($1, $2) if $name =~ m/^vm_([0-9]+)_disk_([0-9]+)$/;
    return ();
}

sub _cg_name {
    my ($vmid, $prefix) = @_;

    $prefix //= '';

    return "${prefix}${CG_PREFIX}${vmid}";
}

sub _snap_name {
    my ($snap) = @_;

    return "${SNAP_PREFIX}${snap}";
}

sub _parse_snap_name {
    my ($name) = @_;

    return $1 if $name =~ m/^\Q$SNAP_PREFIX\E(.+)$/;
    return undef;
}

# ONTAP returns snapshot create_time as an RFC3339 string; PVE expects the
# snapshot timestamp as seconds since the epoch. Returns 0 on anything we
# cannot parse.
sub _snap_epoch {
    my ($ts) = @_;

    return 0 if !$ts;
    return int($ts) if $ts =~ /^[0-9]+$/; # already epoch (defensive)

    # ONTAP create_time is an RFC3339 string; let HTTP::Date (a libwww
    # dependency) do the parsing rather than rolling our own date math.
    my $epoch = str2time($ts);

    return defined($epoch) ? int($epoch) : 0;
}

# The same for ordering snapshots, where an unknown time must not pass for the
# oldest one: undef when create_time is missing or cannot be parsed, and the
# fractional seconds ONTAP may report are kept.
sub _snap_time {
    my ($ts) = @_;

    return undef if !defined($ts) || $ts eq '';
    return $ts + 0 if $ts =~ /^[0-9]+(?:\.[0-9]+)?$/;

    return str2time($ts);
}

# -- volume creation options -------------------------------------------

# $no_snapshots: for a volume no schedule ever snapshots (see _cg_exempt),
# which needs no snapshot reserve: it gets none from a schedule, but an
# explicit snapshot_reserve of the storage still applies (alloc_image drops
# it for fleecing images only)
sub _vol_create_opts {
    my ($scfg, $no_snapshots) = @_;

    my $policy = $no_snapshots ? 'none' : ($scfg->{snapshot_policy} || 'none');

    return (
        aggregate            => $scfg->{aggregate},
        # The scheduled-snapshot policy belongs to the VM's consistency group
        # (atomic across its disks); the member volume must carry 'none' or it
        # would be snapshotted twice - once by the CG, once by its own policy.
        # Create it with 'none' from the start so there is never a window, nor
        # a path, where both fire. schedule_active still sizes the snapshot
        # reserve because the CG's snapshots consume space on this volume.
        # (_apply_snapshot_schedule sets a per-volume policy only as the
        # ONTAP < 9.12.1 fallback, where the disk could not join the CG.)
        snapshot_policy      => 'none',
        schedule_active      => ($policy ne 'none') ? 1 : 0,
        encryption           => $scfg->{encryption},
        space_reserve        => $scfg->{space_reserve} || 'none',
        qos_policy           => $scfg->{qos_policy},
        adaptive_qos_policy  => $scfg->{adaptive_qos_policy},
        snapshot_reserve     => $scfg->{snapshot_reserve},
        tiering_policy       => $scfg->{tiering_policy},
        autosize             => $scfg->{autosize} // 1,
        autosize_max_percent => $scfg->{autosize_max_percent},
    );
}

# the snapshot reserve percent create_volume gives this storage's new volumes
sub _snapshot_reserve_pct {
    my ($scfg, $no_snapshots) = @_;

    return PVE::Storage::OntapNvmeTcp::Api::snapshot_reserve_percent(
        _vol_create_opts($scfg, $no_snapshots),
    );
}

# Namespace and FlexVol sizes in bytes for a disk of $kib KiB. The namespace
# gets the requested size, rounded up to whole 4 KiB blocks, and never less
# than 4 MiB (see $MIN_NS_BYTES) unless it is that of an EFI disk's
# variables (see %EFIVARS_KIB): the FlexVol minimum must not leak into it,
# or a restored efidisk or tpmstate exceeds the size the vma reader accepts.
# The FlexVol gets the namespace plus WAFL headroom in its active space, i.e.
# outside the snapshot reserve of $reserve_pct percent (without that, a 5 %
# reserve and 1.05 overhead left 0.9975 times the namespace to write it
# into), rounded up to whole blocks and never below ONTAP's 20 MiB FlexVol
# minimum.
sub _size_plan {
    my ($kib, $reserve_pct) = @_;

    my $ns = POSIX::ceil(($kib // 0) * 1024 / $NS_ALIGN) * $NS_ALIGN;
    $ns = $MIN_NS_BYTES if $ns < $MIN_NS_BYTES && !$EFIVARS_KIB{ $kib // 0 };

    # ONTAP caps the snapshot reserve at 90 % (so does the storage schema)
    my $pct = $reserve_pct // 0;
    $pct = 0 if $pct < 0;
    $pct = 90 if $pct > 90;

    my $vol = POSIX::ceil($ns * $VOL_OVERHEAD / (1 - $pct / 100) / $NS_ALIGN)
        * $NS_ALIGN;
    $vol = $MIN_VOL_BYTES if $vol < $MIN_VOL_BYTES;

    return ($ns, $vol);
}

# -- namespace lookup --------------------------------------------------

sub _find_ns_for_volume {
    my ($api, $vol_name) = @_;

    # the name goes into a pattern below: nothing in it may be an operator
    die "refusing to look up the namespace of volume '$vol_name': not a volume"
        . " name this storage makes\n"
        if !_ontap_vol_name_ok($vol_name);

    my $ns = $api->get_namespace_by_name(
        "/vol/$vol_name/$vol_name",
    );
    return $ns if $ns;

    # fallback: namespace name may differ from volume name
    my $nss = $api->list_namespaces("/vol/$vol_name/*");

    return ($nss && @$nss) ? $nss->[0] : undef;
}

# The UUID of the volume namespace record $ns is in, as ONTAP gives it
# (fields=location), or undef
sub _ns_volume_uuid {
    my ($ns) = @_;

    my $loc = ref($ns) eq 'HASH' ? $ns->{location} : undef;

    return ref($loc) eq 'HASH' && ref($loc->{volume}) eq 'HASH' ? $loc->{volume}{uuid} : undef;
}

# Map the namespace $ns_uuid an operation made to subsystem $subsys_uuid.
# $$mapped is set from the start, and cleared when ONTAP refused the map or
# it was not sent: the namespace is then mapped nowhere by the operation
# (see _teardown_volume). Returns 1, or dies with the map's error, $$mapped
# left as it is.
sub _map_new_namespace {
    my ($api, $subsys_uuid, $ns_uuid, $mapped) = @_;

    my $dummy;
    $mapped //= \$dummy;
    $$mapped = 1;
    eval { $api->map_namespace_to_subsystem($subsys_uuid, $ns_uuid) };
    if (my $err = $@) {
        $$mapped = 0 if !PVE::Storage::OntapNvmeTcp::Api::write_may_have_acted($err)
            || PVE::Storage::OntapNvmeTcp::Api::write_not_sent($err);
        die $err;
    }

    return 1;
}

# Is namespace record $ns what an operation asked for, of path
# $known->{ns_name} (not $known->{not_ns_name}) and size $known->{size}
# where it says them (see _teardown_volume)? ONTAP may round a size: by less
# than a MiB
sub _ns_is_asked {
    my ($ns, $known) = @_;

    return 0 if defined($known->{ns_name}) && ($ns->{name} // '') ne $known->{ns_name};
    return 0 if defined($known->{not_ns_name}) && ($ns->{name} // '') eq $known->{not_ns_name};
    my $size = ref($ns->{space}) eq 'HASH' ? $ns->{space}{size} : undef;
    return 0 if defined($known->{size}) && defined($size)
        && abs($size - $known->{size}) > 1024 * 1024;

    return 1;
}

# -- NVMe/TCP portal discovery -----------------------------------------

# resolve one portal (an IPv4/IPv6 literal or a FQDN) to one or more IP
# literals, preferring IPv6. A FQDN may carry A and/or AAAA records; literals
# pass through unchanged.
sub _resolve_portal {
    my ($host) = @_;

    return ($host)
        if $host =~ /\A[0-9.]+\z/          # IPv4 literal
        || $host =~ /\A[0-9a-fA-F:]+\z/;   # IPv6 literal

    my ($err, @res) = Socket::getaddrinfo(
        $host, '', { socktype => Socket::SOCK_STREAM() },
    );
    if ($err) {
        warn "cannot resolve NVMe/TCP portal '$host': $err\n";
        return ();
    }

    my (@v6, @v4);
    for my $ai (@res) {
        my ($e, $ip) = Socket::getnameinfo(
            $ai->{addr}, Socket::NI_NUMERICHOST(), Socket::NIx_NOSERV(),
        );
        next if $e;
        if ($ai->{family} == Socket::AF_INET6()) {
            push @v6, $ip;
        }
        else {
            push @v4, $ip;
        }
    }
    return (@v6, @v4); # IPv6 first
}

# The storage's NVMe/TCP portals as IP literals: the configured ones, else the
# SVM's NVMe/TCP data LIFs, asked within the activation budget ending at $end
# (by default a budget of its own). In list context also the LIFs as
# get_nvme_lifs describes them, when they were asked for.
sub _get_portals {
    my ($scfg, $api, $end) = @_;

    my (@raw, $lifs);
    if ($scfg->{ontap_portal}) {
        @raw = ($scfg->{ontap_portal});
        push @raw, $scfg->{ontap_portal2} if $scfg->{ontap_portal2};
    }
    else {
        eval {
            $lifs = _activation_get(
                $api, $end // time() + $ACTIVATE_BUDGET,
                sub { $api->get_nvme_lifs() },
            );
            @raw = map { $_->{ip} } @$lifs if $lifs;
        };
        # A request that failed or was refused (a wrong password, a role
        # without the LIFs' path, an API that does not answer) is said as it
        # is: setting 'ontap_portal' is the remedy for an SVM whose LIFs
        # cannot be listed, not for that.
        if (my $err = $@) {
            # an abort of the task is no failed discovery: it ends the
            # activation, whatever portals are known
            die $err if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
            chomp($err);
            die "no NVMe/TCP portals configured and auto-discovery failed: $err\n";
        }
        die "no NVMe/TCP portals configured and auto-discovery found no NVMe/TCP data"
            . " LIF on the SVM. Set 'ontap_portal' or create NVMe/TCP data LIFs.\n"
            if !@raw;
    }

    # a portal field may be a FQDN, IPv4 or IPv6; resolve FQDNs (preferring
    # IPv6), keep IPv6 ahead of IPv4 overall, and untaint each to an IP literal
    # for the nvme exec (pvedaemon -T) - a FQDN never reaches the command line.
    my (%seen, @clean);
    for my $ip (map { _resolve_portal($_) } @raw) {
        next if $ip !~ /\A([0-9a-fA-F.:]+)\z/;
        next if $seen{$1}++;
        push @clean, $1;
    }
    @clean = sort { ($b =~ /:/ ? 1 : 0) <=> ($a =~ /:/ ? 1 : 0) } @clean;

    die "no usable NVMe/TCP portal address\n" if !@clean;
    return wantarray ? (\@clean, $lifs) : \@clean;
}

# What makes the NVMe/TCP LIFs @$lifs of an SVM a single point of failure,
# or undef: a single LIF, or all of them homed on one node. ONTAP does not
# move SAN LIFs, NVMe/TCP ones included, to the HA partner on a takeover:
# those of the node taken over (an ONTAP upgrade, a panic) go down with it
# until giveback, every path through them with them. LIFs whose home node
# ONTAP does not report (an account that may not see it) are not judged;
# nor is whether the HA pair owning the aggregate has LIFs of its own, on a
# cluster of several pairs, which takes more than the LIF list.
sub _lif_redundancy_problem {
    my ($lifs) = @_;

    return undef if ref($lifs) ne 'ARRAY' || !@$lifs;
    my @names = map { $_->{name} // $_->{ip} } @$lifs;
    my %nodes = map { ($_->{home_node} // '') => 1 } @$lifs;
    my $node = $lifs->[0]{home_node};

    if (@$lifs == 1) {
        return length($node // '')
            ? "its only NVMe/TCP LIF ($names[0]) is homed on node '$node'"
            : "it has a single NVMe/TCP LIF ($names[0])";
    }
    return undef if keys %nodes != 1 || !length($node // '');

    return "all its NVMe/TCP LIFs (" . join(', ', @names) . ") are homed on node '$node'";
}

# The warning for LIFs that _lif_redundancy_problem finds wanting, hourly
# per storage on the node.
sub _warn_lif_redundancy {
    my ($scfg, $storeid, $lifs) = @_;

    my $problem = _lif_redundancy_problem($lifs) // return;
    return if !_stamp_due($storeid, 'lif-ha', 3600);

    warn "storage '$storeid': SVM '" . ($scfg->{vserver} // '') . "': $problem. ONTAP does"
        . " not move SAN LIFs to the HA partner: a takeover of their node (an ONTAP upgrade,"
        . " a panic) cuts every PVE node off this storage until giveback. Create NVMe/TCP"
        . " LIFs on its HA partner too, at least one per node\n";
}

# what defines the portal set of a storage (see %PORTAL_CACHE): the
# configured portals, else the LIFs of the SVM behind the endpoint, and the
# port the portals are asked on
sub _portal_sig {
    my ($scfg) = @_;

    return join("\0",
        (map { $_ // '' } @{$scfg}{qw(mgmt_ip vserver ontap_portal ontap_portal2)}),
        $NVME_DISCOVERY_PORT,
    );
}

# The storage's portals for the activation path (see %PORTAL_CACHE). A
# configured portal needs no API. Without $api (the management API does not
# answer), the LIFs discovered last serve, however old; a refresh that fails
# keeps them too, and is tried again a minute later: an API outage or a DNS
# hiccup must not leave the node without the portals it knew.
sub _get_portals_cached {
    my ($scfg, $api, $storeid, $end) = @_;

    my $sig = _portal_sig($scfg);
    my $now = time();
    my $c = defined($storeid) ? $PORTAL_CACHE{$storeid} : undef;
    $c = undef if $c && $c->{sig} ne $sig;
    return $c->{portals} if $c && $c->{time} <= $now && $now - $c->{time} < $PORTAL_TTL;

    if (!$api && !$scfg->{ontap_portal}) {
        return $c->{portals} if $c;
        die "the ONTAP management API does not answer, the NVMe/TCP portals are unknown\n";
    }

    my ($portals, $lifs) = eval { _get_portals($scfg, $api, $end) };
    if (my $err = $@) {
        # an abort of the task is no failed discovery
        die $err if !$c || PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
        # said at every try, a minute apart: a discovery that keeps failing
        # (a role that lost the LIFs' path, a wrong password) must not hide
        # behind the portals known so far
        warn "storage '$storeid': keeping the NVMe/TCP portals known so far: $err";
        $c->{time} = $now - $PORTAL_TTL + 60;
        return $c->{portals};
    }
    $PORTAL_CACHE{$storeid} = { sig => $sig, time => $now, portals => $portals }
        if defined($storeid);
    eval { _warn_lif_redundancy($scfg, $storeid, $lifs) } if $lifs;

    return $portals;
}

# -- NVMe/TCP connection management ------------------------------------

sub _untaint_nvme_key {
    my ($k) = @_;

    return undef if !defined($k);
    # DH-HMAC-CHAP (DHHC-1:...) and TLS (NVMeTLSkey-1:...) keys: base64 payload
    # plus structural chars only - no shell metacharacters, \z-anchored
    return $k =~ m{\A([A-Za-z0-9:+/=._-]+)\z} ? $1 : undef;
}

# redact NVMe secrets from a command/error string before it reaches a log:
# the values of the options that take one, and any key nvme-cli echoes back
sub _redact {
    my ($m) = @_;
    $m //= '';
    # an argument PVE::Cmd quoted keeps its quotes; a key's serial ('0x' and
    # its hex, see _tls_pinned_key) is no secret
    $m =~ s/(--(?:dhchap-secret|dhchap-ctrl-secret|keydata|tls-key|psk))\s+('?)
        (?!0x[0-9a-fA-F]{1,8}\b)[^\s']+\2
        /$1 $2<redacted>$2/gx;
    $m =~ s{\b(DHHC-1|NVMeTLSkey-1):[A-Za-z0-9+/=:]*}{$1:<redacted>}g;
    return $m;
}

# resolve per-storage connect options (in-band auth + TLS) from the priv dir
sub _connect_opts {
    my ($storeid, $scfg) = @_;

    my $auth = _nvme_auth($storeid);
    my $tls = ($scfg->{nvme_tls} && $auth->{tls_psk}) ? 1 : 0;
    return {
        dhchap_secret => $auth->{dhchap_secret},
        dhchap_ctrl   => $auth->{dhchap_ctrl},
        tls           => $tls,
        # which key in the keyring holds it (see _tls_pinned_key)
        tls_psk       => $tls ? $auth->{tls_psk} : undef,
    };
}

# Does $copts ask for bidirectional DH-HMAC-CHAP? A controller secret goes
# with a host secret only: without one, neither ONTAP nor nvme-cli is given it.
sub _mutual_auth {
    my ($copts) = @_;

    return $copts->{dhchap_secret} && $copts->{dhchap_ctrl} ? 1 : 0;
}

# Does $copts need each portal connected to the storage's subsystem by its
# NQN ('nvme connect -n'), never through the portal's discovery controller
# ('nvme connect-all')? With bidirectional DH-HMAC-CHAP, as connect-all
# takes no controller secret; with TLS, as nvme-cli gives --tls to the
# discovery controller too, whose handshake needs a PSK for this node and
# the discovery NQN, which neither ONTAP nor the node has (the PSK is set
# for the subsystem's NQN only).
sub _connect_by_nqn {
    my ($copts) = @_;

    return _mutual_auth($copts) || $copts->{tls} ? 1 : 0;
}

# Connect this node to portal $portal with the DH-HMAC-CHAP secrets and TLS
# of $copts. Without a controller secret or TLS, to everything the portal's
# discovery controller offers ('nvme connect-all'). With either, to the
# storage's subsystem, NQN $nqn, on the portal's I/O port ('nvme connect',
# see _connect_by_nqn): no nvme-cli release takes --dhchap-ctrl-secret on
# connect-all, which refuses the option before connecting anything, so
# bidirectional authentication never connected; and the kernel finds no PSK
# for a TLS connection to a discovery controller, so TLS never did either.
# Never without the controller secret or TLS instead, which would drop the
# protection the storage asks for. A connection that is already there counts
# as made.
# With TLS, the PSK is named by its key serial when it is known which one the
# TLS pre-flight found (see _tls_pinned_key).
# Returns undef, or what failed, in nvme-cli's words (redacted), also warned
# about: then storage $storeid's activation check is forgotten, so the next
# activation checks the subsystem and this node's host entry on ONTAP again
# (one removed there is a likely cause).
sub _nvme_connect_portal {
    my ($portal, $copts, $storeid, $nqn) = @_;
    $copts //= {};

    my $mutual = _mutual_auth($copts);
    my $direct = _connect_by_nqn($copts);
    my @cmd = ('nvme', $direct ? 'connect' : 'connect-all', '-t', 'tcp', '-a', $portal);
    my $n;
    if ($direct) {
        # untainted by capture for the daemons running under -T
        ($n) = ($nqn // '') =~ m{\A([A-Za-z0-9:._-]+)\z}
            or return "the subsystem's NQN is unknown, which a connect with TLS or the"
            . " DH-HMAC-CHAP controller secret names";
        push @cmd, '-s', $NVME_IO_PORT, '-n', $n;
    }
    if ($copts->{dhchap_secret}) {
        my $s = _untaint_nvme_key($copts->{dhchap_secret})
            // die "invalid DH-HMAC-CHAP host secret format\n";
        push @cmd, '--dhchap-secret', $s;
    }
    if ($mutual) {
        my $c = _untaint_nvme_key($copts->{dhchap_ctrl})
            // die "invalid DH-HMAC-CHAP controller secret format\n";
        push @cmd, '--dhchap-ctrl-secret', $c;
    }
    if ($copts->{tls}) {
        push @cmd, '--tls';
        my $key = _tls_pinned_key($n, $copts->{tls_psk});
        push @cmd, '--tls-key', $key if defined($key);
    }

    # what nvme-cli says tells a refused connection (host entry, DH-HMAC-CHAP,
    # TLS) from an unreachable one
    my @err;
    eval {
        run_command(
            \@cmd,
            outfunc => sub { },
            errfunc => sub { push @err, shift; shift @err if @err > 3 },
            timeout => 30,
        );
    };
    return undef if !$@;
    # an abort of the task is no failed connect: it ends the activation (see
    # _die_if_interrupt), and leaves the activation check as it was
    _die_if_interrupt($@);
    # 'nvme connect' fails for a controller it finds there, as does the
    # kernel for one it has, and says so
    return undef if $direct && grep { /already connected/i } @err;

    my $why = "$@";
    chomp $why;
    $why .= ': ' . join('; ', @err) if @err;
    $why = _redact($why);
    warn "nvme $cmd[1] to $portal: $why\n";
    _forget_activation($storeid);

    return $why;
}

# The NQN of the storage's subsystem when no activation check recorded it
# (see _known_target_nqn), for a connect that names it: from ONTAP when its
# management API answers ($api), else from this node's live connections to
# a single subsystem of that name (see _live_subsys_nqns). undef when
# neither tells. Its GET is bounded by the activation budget ending at $end,
# or by one GET's time.
sub _lookup_target_nqn {
    my ($scfg, $api, $storeid, $end) = @_;

    my $subsys;
    if ($api) {
        $subsys = eval {
            _activation_get(
                $api, $end // time() + $ACTIVATE_GET_TIMEOUT,
                sub { $api->get_subsystem($scfg->{subsystem}) },
            );
        };
        # an abort of the task is not to be gone on from
        die $@ if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($@);
    }
    my @nqns = ref($subsys) eq 'HASH' && $subsys->{target_nqn}
        ? ($subsys->{target_nqn})
        : _live_subsys_nqns($scfg, $storeid);
    return undef if @nqns != 1;
    my ($nqn) = $nqns[0] =~ m{\A([A-Za-z0-9:._-]+)\z};

    return $nqn;
}

# Connect this node to each of the storage's portals that has no path to the
# storage's subsystem (target NQN $nqn, by default the one an activation
# check recorded): the configured portals, else the SVM's NVMe/TCP LIFs.
# Paths are read from sysfs, which costs no nvme-cli run: the common case,
# every portal reached, ends there. A path the kernel is bringing back
# (connecting, resetting) counts: it retries by itself. Only a path the
# kernel gave up on (deleted after ctrl_loss_tmo), never had (a LIF down at
# the first connect, added later) or lost to a manual disconnect is
# connected again, portal by portal, and each one at most every
# $HEAL_INTERVAL seconds per storage on the node (see _stamp_due): a dead
# LIF does not cost a connect attempt on every pvestatd poll. A TCP probe of
# the portal comes first, as nvme-cli waits much longer for an address that
# does not answer, and the attempts of a call stop after $HEAL_BUDGET
# seconds once a path is up. $force (a device that activation or path()
# cannot find, see _volume_device) skips the per-portal interval. Without
# $api the management API does not answer (see _api_down): only configured
# or already discovered portals are known then, and without them this node's
# live connections to the storage's subsystem have to do. With
# bidirectional DH-HMAC-CHAP or TLS, each portal is connected to the
# subsystem by its NQN (see _connect_by_nqn), looked up when no check
# recorded it.
# Returns why each portal this call tried is still without a path
# ("<portal>: <why>"), so that a caller waiting for a device can tell what
# failed.
sub _nvme_ensure_connected {
    my ($scfg, $api, $copts, $storeid, $end, $nqn, $force) = @_;

    # paths that are all down while the kernel brings them back are said,
    # whatever is found about the portals below
    $nqn //= _known_target_nqn($scfg, $storeid);
    _warn_paths_not_live($scfg, $storeid, $nqn);

    # this storage's portal set, cached (see %PORTAL_CACHE) so the common
    # already-connected case costs no REST round-trip
    my $portals = eval { _get_portals_cached($scfg, $api, $storeid, $end) };
    my $portal_err = $@;
    # an abort of the task is not to be gone on from
    die $portal_err if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($portal_err);

    if (!$portals) {
        # no portals (discovery failed, or the API is down): go on with the
        # existing connections when one to the storage's subsystem is live,
        # otherwise surface the discovery error. Both name the storage:
        # pvestatd logs an activation's error as it is, for every storage,
        # every poll.
        my $who = defined($storeid) ? "storage '$storeid': " : '';
        chomp(my $why = $portal_err || 'no NVMe/TCP portals available');
        if (_live_subsys_nqns($scfg, $storeid)) {
            warn "${who}cannot verify NVMe/TCP portals (portal discovery failed);"
                . " assuming existing connections are correct: $why\n"
                if $api;
            return ();
        }
        die "$who$why\n";
    }

    my @missing = _portals_without_path($scfg, $nqn, $portals);
    return () if !@missing;

    my $direct = _connect_by_nqn($copts // {});
    # 'nvme connect' goes to the I/O port, 'nvme connect-all' to discovery
    my $port = $direct ? $NVME_IO_PORT : $NVME_DISCOVERY_PORT;
    my $verb = $direct ? 'connect' : 'connect-all';

    my $start = time();
    my (%why, %detail, $tried);
    for my $portal (@missing) {
        # a connect-all to another portal may have brought this one along:
        # each discovery controller offers every LIF of the SVM
        next if !_portals_without_path($scfg, $nqn, [$portal]);
        last if $tried && time() - $start >= $HEAL_BUDGET && _live_paths($scfg, $nqn);
        next if !_stamp_due($storeid, "path-$portal", $force ? 0 : $HEAL_INTERVAL);
        # looked up once, and only for a portal that is tried
        $nqn //= _lookup_target_nqn($scfg, $api, $storeid, $end) if $direct && !$tried;
        $tried++;
        if ($direct && !defined($nqn)) {
            $why{$portal} = "the subsystem's NQN is unknown, which a connect with TLS or the"
                . " DH-HMAC-CHAP controller secret names";
            next;
        }
        if (!_portal_reachable($portal, $port)) {
            $why{$portal} = "TCP port $port does not answer";
            next;
        }
        if (defined(my $err = _nvme_connect_portal($portal, $copts, $storeid, $nqn))) {
            $why{$portal} = "nvme $verb failed";
            $detail{$portal} = $err;
        }
        elsif (_portals_without_path($scfg, $nqn, [$portal])) {
            # 'nvme connect-all' says nothing of a subsystem its discovery
            # offered and it could not connect to: a refused DH-HMAC-CHAP
            # secret ends with exit code 0, and only the kernel log says
            # "authentication failed"
            $why{$portal} = $direct
                ? 'connected, but no path to the subsystem came up'
                : "nvme connect-all brought up no path to the subsystem: its discovery did not"
                    . " offer it, or the subsystem refused this node"
                    . ($copts->{dhchap_secret}
                        ? " (a refused DH-HMAC-CHAP secret is said in the kernel log only, as"
                            . " 'authentication failed')"
                        : '');
            # with no path at all, the likeliest cause is this node's host
            # entry: the next activation checks it on ONTAP again
            _forget_activation($storeid) if !_live_paths($scfg, $nqn);
        }
    }
    return () if !$tried;

    _warn_missing_paths($scfg, $storeid, $nqn, $portals, \%why);

    return map { "$_: " . ($detail{$_} // $why{$_}) }
        grep { $why{$_} } _portals_without_path($scfg, $nqn, $portals);
}

# The portals of @$portals that no path of the storage's subsystem (see
# _subsys_ctrls) reaches, live or being brought up by the kernel.
sub _portals_without_path {
    my ($scfg, $nqn, $portals) = @_;

    my %reached = map { _addr_key($_->{traddr}) => 1 }
        grep { $PATH_STATES{ $_->{state} } } _subsys_ctrls($scfg, $nqn);

    return grep { !$reached{ _addr_key($_) } } @$portals;
}

# number of this node's live paths to the storage's subsystem
sub _live_paths {
    my ($scfg, $nqn) = @_;

    return scalar(grep { $_->{state} eq 'live' } _subsys_ctrls($scfg, $nqn));
}

# This node's paths to the storage's subsystem when it has some and none of
# them is live, each as "nvmeN (<address>, <state>)"; else none. Such paths
# count as up (see %PATH_STATES): the kernel is bringing them back, and
# nvme-cli's udev rule for ONTAP (71-nvmf-netapp.rules) sets ctrl_loss_tmo to
# -1, so it never gives up and no connect is tried. Meanwhile I/O to the
# storage's disks waits.
sub _paths_not_live {
    my ($scfg, $nqn) = @_;

    my @ctrls = _subsys_ctrls($scfg, $nqn);
    return () if !@ctrls || grep { $_->{state} eq 'live' } @ctrls;

    return map { "$_->{name} (" . ($_->{traddr} || 'address unknown') . ", $_->{state})" }
        sort { $a->{name} cmp $b->{name} } @ctrls;
}

# Warn that no path of the storage's subsystem is live on this node (see
# _paths_not_live), once this process has found none for
# $NOT_LIVE_WARN_AFTER seconds: a takeover or a network blip briefly resets
# them all, which is no reason for a warning. Only what it saw without a
# break counts: a process that did not look for that long (a pvedaemon
# worker asked once in a while) starts counting again.
sub _warn_paths_not_live {
    my ($scfg, $storeid, $nqn) = @_;

    my @paths = _paths_not_live($scfg, $nqn);
    if (!@paths) {
        delete $NOT_LIVE{$storeid};
        return;
    }
    my $now = time();
    my $seen = $NOT_LIVE{$storeid};
    $seen = $NOT_LIVE{$storeid} = { since => $now }
        if !$seen || $seen->{seen} > $now || $now - $seen->{seen} > $NOT_LIVE_WARN_AFTER;
    $seen->{seen} = $now;
    my $since = $seen->{since};
    return if $now - $since < $NOT_LIVE_WARN_AFTER
        || !_stamp_due($storeid, 'paths-not-live', $PATH_WARN_INTERVAL);

    warn "storage '$storeid': no NVMe/TCP path to subsystem '"
        . ($scfg->{subsystem} // '') . "' is live on this node, for "
        . ($now - $since) . "s or more: " . join(', ', @paths) . ". The kernel keeps"
        . " reconnecting them and I/O to the storage's disks waits until one is back. Check"
        . " the network to the data LIFs and the LIFs on ONTAP. The path of a LIF removed for"
        . " good is removed with 'nvme disconnect -d nvmeN' (never 'nvme disconnect -n', which"
        . " removes every path of the subsystem)\n";
}

# An address as a key that compares equal for every spelling of it: ONTAP's
# discovery log and its REST API need not write an IPv6 address alike.
sub _addr_key {
    my ($addr) = @_;

    $addr = lc($addr // '');
    return $addr if $addr !~ /:/;
    my $bin = Socket::inet_pton(Socket::AF_INET6(), $addr);

    return defined($bin) ? unpack('H*', $bin) : $addr;
}

# Does portal $ip take a TCP connection on port $port (by default the NVMe/TCP
# discovery port) within $PROBE_TIMEOUT seconds? nvme-cli leaves the wait to
# the kernel: seconds for an address that does not answer, up to its
# run_command timeout for one that takes the connection and stalls. No
# alarm(): this also runs under the pmxcfs lock of an allocation, whose own
# alarm it would cancel.
sub _portal_reachable {
    my ($ip, $port) = @_;

    my $sock = IO::Socket::IP->new(
        PeerHost => $ip,
        PeerPort => $port // $NVME_DISCOVERY_PORT,
        Timeout  => $PROBE_TIMEOUT,
        Type     => IO::Socket::IP::SOCK_STREAM(),
    );
    return 0 if !$sock;
    close($sock);

    return 1;
}

# After an attempt to connect them: the portals still without a path, with
# the reason when this call tried them, at most every $PATH_WARN_INTERVAL
# seconds per storage on the node.
sub _warn_missing_paths {
    my ($scfg, $storeid, $nqn, $portals, $why) = @_;

    my @still = _portals_without_path($scfg, $nqn, $portals);
    return if !@still || !_stamp_due($storeid, 'paths', $PATH_WARN_INTERVAL);

    my $subsys = $scfg->{subsystem} // '';
    my $list = join(', ', map { $_ . ($why->{$_} ? " ($why->{$_})" : '') } @still);
    if (!_live_paths($scfg, $nqn)) {
        warn "storage '$storeid': no live NVMe/TCP path to subsystem '$subsys' on this node,"
            . " none through $list. Check the network to the data LIFs (TCP ports"
            . " $NVME_DISCOVERY_PORT and 4420), this node's host entry on the subsystem and"
            . " the DH-HMAC-CHAP/TLS settings\n";
        return;
    }
    warn "storage '$storeid': " . scalar(@still) . " of " . scalar(@$portals) . " NVMe/TCP"
        . " portals have no path to subsystem '$subsys' on this node: $list. VM I/O goes on"
        . " over the other paths, without failing over to these; they are tried again every"
        . " ${HEAL_INTERVAL}s. If this node is not meant to reach them, set ontap_portal (and"
        . " ontap_portal2) to the LIFs it uses\n";
}

# _nvme_ensure_connected for a caller that must go on whatever happens:
# its failure is only a warning. Returns what failed, or undef.
sub _nvme_connect_missing {
    my ($scfg, $api, $storeid, $nqn, $force) = @_;

    my @failed = eval {
        _nvme_ensure_connected(
            $scfg, $api, _connect_opts($storeid, $scfg), $storeid, undef, $nqn, $force,
        );
    };
    if (my $err = $@) {
        # an abort of the task is not to be gone on from
        die $err if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
        chomp $err;
        # named once: _nvme_ensure_connected names the storage already
        $err =~ s/\Astorage '\Q$storeid\E': // if defined($storeid);
        warn "storage '$storeid': cannot connect to the NVMe/TCP portals: $err\n";
        return $err;
    }

    return @failed ? join('; ', @failed) : undef;
}

# Is a path of the storage's subsystem (see _subsys_ctrls) up, or being
# brought up by the kernel?
sub _paths_up {
    my ($scfg, $nqn) = @_;

    return scalar(grep { $PATH_STATES{ $_->{state} } } _subsys_ctrls($scfg, $nqn));
}

# Make namespace $ns_uuid, which this node just mapped to the storage's
# subsystem, show up here: connect the portals without a path, give ONTAP's
# change notification a second to bring the namespace up (it does on every
# node), and only then have the subsystem's controllers rescan (see
# _nvme_ns_rescan). Only warns: it runs after provisioning, which a failure
# here must not undo; activation and path() wait for the device anyway.
sub _nvme_rescan {
    my ($scfg, $api, $storeid, $nqn, $ns_uuid) = @_;

    $nqn //= _known_target_nqn($scfg, $storeid);
    _nvme_connect_missing($scfg, $api, $storeid, $nqn);
    for (1 .. 5) {
        return if defined($ns_uuid) && _find_dev_by_sysfs($ns_uuid);
        Time::HiRes::sleep(0.2);
    }
    _nvme_ns_rescan($scfg, $nqn);
}

# Have each live controller of the storage's subsystem (see _subsys_ctrls)
# rescan its namespaces. 'nvme connect-all' only adds the controllers that
# are missing and leaves the connected ones alone: on those, a namespace
# mapped meanwhile only shows up through ONTAP's change notification, and
# stays missing when that was lost. Each scan revalidates every namespace of
# the controller and briefly holds its I/O: only when a namespace this node
# mapped does not show up, or a volume's device cannot be found (see
# _volume_device), never for a device that is there. Returns the number of
# controllers asked.
sub _nvme_ns_rescan {
    my ($scfg, $nqn) = @_;

    my @ctrls = map { $_->{name} } grep { $_->{state} eq 'live' } _subsys_ctrls($scfg, $nqn);
    _ns_rescan_ctrls(@ctrls);

    return scalar(@ctrls);
}

# -- NVMe device resolution --------------------------------------------
# maps an ONTAP namespace, by its UUID, to the local /dev/nvmeXnY

sub _normalize_uuid {
    my ($uuid) = @_;

    my $clean = lc($uuid // '');
    $clean =~ s/-//g;

    return $clean;
}

# The JSON a command prints, or undef, with the reason in $$why (optional):
# 'no answer within <n> s' when it was stopped for taking longer (a command
# stuck in the kernel can take longer still to stop), 'it printed nothing'
# when it succeeded without output, else what it failed with or what its
# output lacks. The last line it wrote to stderr follows, after ': '.
sub _run_json_cmd {
    my ($cmd, $timeout, $why) = @_;

    $timeout //= 10;
    my $said_last;
    my $fail = sub {
        my ($reason) = @_;
        $reason .= ': ' . PVE::Storage::OntapNvmeTcp::Api::_one_line($said_last, 100)
            if defined($said_last);
        $$why = $reason if ref($why);
        return undef;
    };

    my @lines;
    eval {
        run_command(
            $cmd,
            outfunc => sub { push @lines, shift; },
            errfunc => sub {
                my ($line) = @_;
                $said_last = $line if defined($line) && $line =~ /\S/;
            },
            timeout => $timeout,
        );
    };
    if (my $err = $@) {
        # the task is aborted: that is no failure of the command to report
        _die_if_interrupt($err);
        return $fail->("no answer within $timeout s") if $err =~ /\bgot timeout\b/;
        my ($said) = $err =~ /\bfailed: (.+?)\s*\z/s;
        return $fail->(PVE::Storage::OntapNvmeTcp::Api::_one_line($said // $err, 100));
    }

    my $raw = join('', @lines);
    return $fail->('it printed nothing') if !$raw;

    my $data = eval { decode_json($raw) };

    return $@ ? $fail->('its output is not JSON') : $data;
}

# The namespace IDs the kernel shows in sysfs come first: reading them costs
# no device I/O. 'nvme netapp ontapdevices' sends admin commands (Identify, a
# vendor log page) to every NVMe namespace device of the node, local drives
# and other arrays' included, and waits for a stuck controller: it only runs
# when sysfs has no match.
sub _find_nvme_device_for_namespace {
    my ($ns_uuid) = @_;

    return _find_dev_by_sysfs($ns_uuid) || _find_dev_by_ontapdevices($ns_uuid);
}

# The ONTAP namespaces 'nvme netapp ontapdevices' reports, each a hash with
# the keys nvme-cli 1.16 to 2.13 use (Device, Vserver, Namespace_Path, UUID,
# ...), or undef when it fails, with the reason in $$why (see
# _run_json_cmd). The command asks every NVMe namespace device of the node
# and waits for one that does not answer: 1.5 s for 31 devices on a lab
# node, 10 to 16 s while ONTAP restored the volume of one of them. It gets
# $ONTAPDEVICES_TIMEOUT seconds, or $timeout.
sub _ontapdevices {
    my ($timeout, $why) = @_;

    my $data = _run_json_cmd(
        ['nvme', 'netapp', 'ontapdevices', '-o', 'json'],
        $timeout // $ONTAPDEVICES_TIMEOUT, $why,
    );
    return undef if !defined($data);
    my $devices = ref($data) eq 'HASH' ? $data->{ONTAPdevices} : undef;
    if (ref($devices) ne 'ARRAY') {
        $$why = 'its output has no list of ONTAP devices' if ref($why);
        return undef;
    }

    return [grep { ref($_) eq 'HASH' } @$devices];
}

# What 'nvme netapp ontapdevices' giving nothing usable means, from $why (see
# _ontapdevices). The NetApp plugin of nvme-cli is not what is missing when
# the command ran out of time: it waits for a namespace device that does not
# answer, such as one whose volume ONTAP is restoring. Nor when it succeeded
# without output: nvme-cli 2.x then says "No ontapdevices detected", for a
# node with no ONTAP namespace device, or none that answered its Identify.
sub _ontapdevices_failure {
    my ($why) = @_;

    $why //= 'no reason known';
    return "'nvme netapp ontapdevices' gave $why: it asks every NVMe namespace device of"
        . " this node, and one of them does not answer. Try again in a moment"
        if $why =~ /^no answer within /;
    return "'nvme netapp ontapdevices' found no ONTAP namespace device that answers on this"
        . " node ($why)"
        if $why =~ /^it printed nothing\b/;

    return "'nvme netapp ontapdevices' failed ($why): nvme-cli's NetApp plugin is needed";
}

# By UUID only: the namespace path nvme-cli also reports names the volume,
# which another storage without prefix, another SVM or another cluster can
# have too.
sub _find_dev_by_ontapdevices {
    my ($ns_uuid) = @_;

    my $target = _normalize_uuid($ns_uuid);
    return undef if $target eq '';

    for my $dev (@{ _ontapdevices() // [] }) {
        # untaint device path (from external JSON - taint mode)
        my ($path) = ($dev->{Device} // '') =~ m{\A(/dev/nvme[0-9]+n[0-9]+)\z} or next;
        return $path if _normalize_uuid($dev->{UUID}) eq $target;
    }

    return undef;
}

sub _match_sysfs_uuid {
    my ($dev_name, $target_uuid) = @_;

    for my $attr ('nguid', 'uuid') {
        my $f = "$SYSFS/class/block/$dev_name/$attr";
        next if !-f $f;
        my $val = file_read_firstline($f) // '';
        chomp $val;
        return 1 if _normalize_uuid($val) eq $target_uuid;
    }

    return 0;
}

# namespace devices only: partitions (nvmeXnYpZ) and the hidden per-path
# nodes of native multipath (nvmeXcYnZ) do not match
sub _find_dev_by_sysfs {
    my ($ns_uuid) = @_;

    my ($dev) = _find_devs_by_sysfs($ns_uuid);

    return $dev;
}

# Every namespace device of namespace $ns_uuid, as _find_dev_by_sysfs finds
# the first: one, with native multipath; one per controller without it
# (nvme_core.multipath=N), each path a device of its own.
sub _find_devs_by_sysfs {
    my ($ns_uuid) = @_;

    my $target = _normalize_uuid($ns_uuid);
    return () if $target eq '';

    my @devs;
    for my $sys (glob("$SYSFS/class/block/nvme*n*")) {
        my ($name) = $sys =~ m{/(nvme[0-9]+n[0-9]+)\z} or next;
        push @devs, "/dev/$name" if _match_sysfs_uuid($name, $target);
    }

    return @devs;
}

# -- in use on this node -----------------------------------------------

# Namespace devices @names (nvmeXnY) and their partitions
sub _with_partitions {
    my @devs;
    for my $name (@_) {
        push @devs, $name;
        for my $part (glob("$SYSFS/class/block/$name/${name}p*")) {
            push @devs, $1 if $part =~ m{/(\Q$name\Ep[0-9]+)\z};
        }
    }

    return @devs;
}

# The users of namespace devices @names (nvmeXnY) and of their partitions on
# this node, each as a phrase naming the device: a device stacked on it
# (device-mapper of an LVM volume group or of multipath, md), a mount of this
# mount namespace, swap, a process with the device open. Read from sysfs and
# /proc only: nothing opens the device, which could hang on a namespace
# without a path. /proc is read once for all of them.
sub _local_users {
    my @devs = _with_partitions(@_);
    my %is_dev = map { $_ => 1 } @devs;

    my (@users, %devnum);
    for my $d (@devs) {
        for my $h (glob("$SYSFS/class/block/$d/holders/*")) {
            my ($holder) = $h =~ m{/([^/]+)\z} or next;
            my $dm = eval { file_read_firstline("$SYSFS/class/block/$holder/dm/name") };
            push @users, "$d is held by $holder"
                . (defined($dm) && $dm =~ /\S/ ? " ($dm)" : '');
        }
        my $num = eval { file_read_firstline("$SYSFS/class/block/$d/dev") } // '';
        $devnum{$1} = $d if $num =~ m{\A\s*([0-9]+:[0-9]+)\s*\z};
    }

    # "<id> <parent id> <major:minor> <root> <mount point> ..."
    if (open(my $fh, '<', "$PROC/self/mountinfo")) {
        while (defined(my $line = <$fh>)) {
            my (undef, undef, $num, undef, $mnt) = split(/ /, $line);
            next if !defined($mnt) || !$devnum{$num};
            push @users, "$devnum{$num} is mounted on $mnt";
        }
        close($fh);
    }
    if (open(my $fh, '<', "$PROC/swaps")) {
        while (defined(my $line = <$fh>)) {
            my ($file) = $line =~ m{\A/dev/(\S+)\s} or next;
            push @users, "$file is used as swap" if $is_dev{$file};
        }
        close($fh);
    }

    return (@users, _device_openers(\%is_dev));
}

# The processes, this one aside, that have one of the devices named in
# %$is_dev (under /dev) open, each as "<device> is open in <command>[<pid>]",
# from the links in /proc/<pid>/fd: readlink only, nothing is opened or
# stat()ed. An LVM command that only scans (see %LVM_SCAN) is left out.
# Gives up after $IN_USE_SCAN_SECS seconds with what it found.
sub _device_openers {
    my ($is_dev) = @_;

    my $end = Time::HiRes::time() + $IN_USE_SCAN_SECS;
    my (@found, %seen);
    opendir(my $proc, $PROC) or return ();
    while (defined(my $pid = readdir($proc))) {
        next if $pid !~ m{\A[0-9]+\z} || $pid == $$;
        last if Time::HiRes::time() > $end;
        opendir(my $fds, "$PROC/$pid/fd") or next;
        while (defined(my $fd = readdir($fds))) {
            my $target = readlink("$PROC/$pid/fd/$fd") // next;
            my ($dev) = $target =~ m{\A/dev/([^/]+)\z} or next;
            next if !$is_dev->{$dev} || $seen{"$pid/$dev"}++;
            my $comm = eval { file_read_firstline("$PROC/$pid/comm") } // '?';
            next if $LVM_SCAN{$comm};
            push @found, "$dev is open in $comm\[$pid]";
        }
        closedir($fds);
    }
    closedir($proc);

    return @found;
}

# Refuse to free volume $volname while its namespace $ns is in use on this
# node: a VM running here, a mount or swap, device-mapper or md stacked on it
# (a guest's LVM volume group the host activated). Deleting it would pull the
# disk from under them, and a stale device-mapper table goes on failing I/O.
# Runs before anything is changed, so a refused delete leaves the disk as it
# was. Only this node is looked at: a VM running, or a mount, on another node
# is not seen. A namespace without a device here is not in use here. Every
# device of it is looked at: without native multipath (nvme_core.multipath=N)
# each path is a device of its own, and a VM, a mount or host LVM may use any
# of them. With $release, guest LVM volumes the host activated on it and
# nothing uses are taken down first (see _release_idle_guest_lvm): a delete,
# 'qm destroy' included, is then not refused only because host LVM scanned
# the namespace.
sub _refuse_local_use {
    my ($ns, $volname, $release) = @_;

    my @names = map { m{\A/dev/(nvme[0-9]+n[0-9]+)\z} ? $1 : () }
        _find_devs_by_sysfs($ns->{uuid});
    return if !@names;

    my @users = _local_users(@names);
    my $end = Time::HiRes::time() + $IN_USE_SETTLE;
    while (@users && Time::HiRes::time() < $end) {
        Time::HiRes::sleep(0.25);
        @users = _local_users(@names);
    }
    return if !@users;

    # what is left after the attempt (a removal that failed part-way) refuses
    # the delete, named as it is now
    if ($release) {
        my @gone = _release_idle_guest_lvm(@names);
        warn "volume '$volname': took down " . join(', ', map { "'$_'" } @gone)
            . ", guest LVM volume(s) the host had activated on it and nothing used\n"
            if @gone;
        @users = _local_users(@names);
        return if !@users;
    }

    # a guest's VG the host activated (host LVM scans the namespaces) is
    # deactivated by UUID: by name, the command could hit a host VG of that
    # name, such as 'pve'. When no holder is known to be an LVM volume (none
    # is, or its device-mapper UUID cannot be read), the hint says how to find
    # the UUID.
    my @vgs = _lvm_holder_vgs(@names);
    my $vgchange = 'by UUID, never by name, which a host VG may share: ' . (@vgs
        ? join(', ', map { "'vgchange -an --select vg_uuid=$_'" } @vgs)
        : "'vgs -o vg_name,vg_uuid,pv_name', then 'vgchange -an --select vg_uuid=<uuid>'");
    die "volume '$volname' is in use on this node: " . join('; ', @users) . ". Stop what"
        . " uses it (shut down the VM, or detach the disk from it), unmount it, or"
        . " deactivate the volume group on it ($vgchange), then retry"
        . (@vgs
            ? ". Host LVM activated the guest's volume group: to keep it off the storage's"
                . " namespaces, see 'Host LVM and the guests' volume groups' in the plugin's"
                . " README"
            : '')
        . "\n";
}

# The UUIDs, as LVM prints them, of the LVM volume groups whose
# device-mapper volumes hold one of devices @names (nvmeXnY) or of their
# partitions (device-mapper UUID 'LVM-<VG UUID><LV UUID>', without the
# dashes), each once: host LVM sees a VG on every path's device of a
# namespace without native multipath
sub _lvm_holder_vgs {
    my %vgs;
    for my $d (_with_partitions(@_)) {
        for my $h (glob("$SYSFS/class/block/$d/holders/*")) {
            my ($holder) = $h =~ m{/([^/]+)\z} or next;
            my $uuid = eval { file_read_firstline("$SYSFS/class/block/$holder/dm/uuid") };
            my ($vg) = ($uuid // '') =~ m{\ALVM-([A-Za-z0-9]{32})} or next;
            $vgs{ join('-', unpack('A6 A4 A4 A4 A4 A4 A6', $vg)) } = 1;
        }
    }

    return sort keys %vgs;
}

# Take down the guest LVM volumes the host activated on namespace devices
# @names (nvmeXnY) and their partitions, when that is all that holds them and
# nothing uses those volumes. Host LVM activates a guest's volume group it
# finds on a namespace (PVE's default filter does not exclude NVMe devices);
# such a volume is a host-side mapping nothing needs, and it would otherwise
# make every delete of the disk refused. Done only when every holder is a
# device-mapper volume with an LVM UUID that has no holder of its own and is
# neither mounted, swap nor open in a process; 'dmsetup remove' without
# --force also refuses a volume something else still has open. Returns the
# names of the volumes taken down, as the kernel shows them gone: none when a
# holder is anything else or one is in use (the delete is then refused as
# before), those gone when a removal failed or ran out of time (what still
# holds the disk then refuses it). No LVM command runs: those scan every
# device, which can hang on a namespace without a path.
sub _release_idle_guest_lvm {
    my %dm;
    for my $d (_with_partitions(@_)) {
        for my $h (glob("$SYSFS/class/block/$d/holders/*")) {
            my ($holder) = $h =~ m{/(dm-[0-9]+)\z} or return ();
            my $uuid = eval { file_read_firstline("$SYSFS/class/block/$holder/dm/uuid") } // '';
            # LVM-<VG UUID><LV UUID>, without the -real/-cow/-tdata layers of
            # snapshots and thin pools, which are stacked and stay refused
            return () if $uuid !~ m{\ALVM-[A-Za-z0-9]{64}\s*\z};
            my $name = eval { file_read_firstline("$SYSFS/class/block/$holder/dm/name") } // '';
            my ($untainted) = $name =~ m{\A([A-Za-z0-9+_.][A-Za-z0-9+_.-]*)\s*\z} or return ();
            $dm{$holder} = $untainted;
        }
    }
    return () if !%dm;
    for my $holder (sort keys %dm) {
        # in list context: in scalar context glob iterates, and its next call
        # would answer from this one's list
        my @held = glob("$SYSFS/class/block/$holder/holders/*");
        return () if @held;
    }
    # in list context: every kind of user counts, not only the last one
    my @busy = _local_users(sort keys %dm);
    return () if @busy;

    my $end = Time::HiRes::time() + $IN_USE_RELEASE_SECS;
    for my $holder (sort keys %dm) {
        my $left = int($end - Time::HiRes::time());
        last if $left < 1;
        eval {
            run_command(
                ['dmsetup', 'remove', '--', $dm{$holder}],
                outfunc => sub { },
                errfunc => sub { },
                timeout => $left,
            );
        };
        next if !$@;
        # an abort of the task ends the delete it came in, before anything
        # changes on ONTAP
        _die_if_interrupt($@);
        last;
    }

    # what the kernel no longer has, whatever dmsetup said: one killed while
    # it waited for udev may have removed its volume
    return map { $dm{$_} } grep { !-e "$SYSFS/class/block/$_" } sort keys %dm;
}

# -- host-side namespace size ------------------------------------------

# size in bytes the kernel reports for block device <name> (nvmeXnY), or undef
# when it cannot be read
sub _host_dev_bytes {
    my ($name) = @_;

    my $sectors = eval { file_read_firstline("$SYSFS/class/block/$name/size") };

    return (defined($sectors) && $sectors =~ /\A\s*([0-9]+)\s*\z/)
        ? $1 * 512
        : undef;
}

# The live NVMe controllers (nvmeN) namespace device <name> is reached
# through. With native NVMe multipath the device is the head node of its
# subsystem (its 'device' link names nvme-subsysS) and every controller of
# that subsystem is one path to it; without, it hangs off one controller.
# That subsystem is the ONTAP one serving the namespace, so only this
# storage's controllers come back, never another array's or a PCIe drive's.
sub _nvme_ctrls_for_dev {
    my ($name) = @_;

    my $link = readlink("$SYSFS/class/block/$name/device") // return ();
    my @ctrls;
    if ($link =~ m{(?:\A|/)(nvme-subsys[0-9]+)\z}) {
        my $subsys = $1;
        for my $entry (glob("$SYSFS/class/nvme-subsystem/$subsys/nvme*")) {
            # the subsystem also lists its head nodes (nvmeXnY): skip them
            push @ctrls, $1 if $entry =~ m{/(nvme[0-9]+)\z};
        }
    }
    elsif ($link =~ m{(?:\A|/)(nvme[0-9]+)\z}) {
        @ctrls = ($1);
    }

    return grep {
        my $state = eval { file_read_firstline("$SYSFS/class/nvme/$_/state") };
        ($state // '') eq 'live';
    } @ctrls;
}

# The live NVMe/TCP controllers of subsystem NQN $nqn on this node, with
# those namespace device <name> (optional) is reached through: without
# native multipath, the device hangs off one controller of the subsystem,
# while the namespace's devices through its other controllers are other
# devices.
sub _subsys_nqn_ctrls {
    my ($nqn, $name) = @_;

    my %seen;

    return grep { !$seen{$_}++ } (
        (map { $_->{name} } grep { $_->{state} eq 'live' && $_->{nqn} eq $nqn } _tcp_ctrls()),
        (defined($name) ? _nvme_ctrls_for_dev($name) : ()),
    );
}

# Queue a namespace rescan on the controllers of namespace device <name>.
# The kernel does the scan asynchronously, but each scan revalidates every
# namespace of the controller and briefly holds its I/O: this is a fallback
# for a change notification that did not arrive, not a routine step.
sub _nvme_ns_rescan_dev {
    my ($name) = @_;

    _ns_rescan_ctrls(_nvme_ctrls_for_dev($name));
}

# queue a namespace rescan on each of the controllers (nvmeN) given; the
# kernel scans asynchronously
sub _ns_rescan_ctrls {
    for my $ctrl (@_) {
        eval {
            run_command(
                ['nvme', 'ns-rescan', "/dev/$ctrl"],
                outfunc => sub { },
                errfunc => sub { },
                timeout => 10,
            );
        };
        next if !$@;
        _die_if_interrupt($@);
        warn "nvme ns-rescan /dev/$ctrl: $@";
    }
}

# After a namespace resize, wait until this node's kernel reports at least
# $want bytes for the namespace's device: qemu-server sends QEMU's
# block_resize right after volume_resize returns, and QEMU refuses to grow
# past the size of the host device ("Cannot grow device files"). The kernel
# learns the new size from ONTAP's namespace-change notification, normally
# within moments; without it after $HOST_RESIZE_RESCAN_AFTER seconds, a
# namespace rescan is forced on this storage's controllers. Gives up after
# $HOST_RESIZE_WAIT seconds: an error for a VM running here (its block_resize
# would fail anyway, less clearly), a warning otherwise. Does nothing when
# the namespace has no device on this node or its size cannot be read; other
# nodes catch up through the same notification. Without native multipath
# (nvme_core.multipath=N) each path is a device of its own, and the VM may
# have been given any of them: each is waited for, and the controller of each
# one that lags is asked to rescan.
sub _host_wait_ns_size {
    my ($ns, $want, $running, $vmid) = @_;

    my @names = map { m{\A/dev/(nvme[0-9]+n[0-9]+)\z} ? $1 : () }
        _find_devs_by_sysfs($ns->{uuid});
    if (!@names) {
        my $dev = _find_dev_by_ontapdevices($ns->{uuid}) // '';
        push @names, $1 if $dev =~ m{\A/dev/(nvme[0-9]+n[0-9]+)\z};
    }
    return if !@names;

    my $start = Time::HiRes::time();
    my (@lag, %have, %rescanned);
    while (1) {
        %have = ();
        for my $name (@names) {
            my $bytes = _host_dev_bytes($name);
            $have{$name} = $bytes if defined($bytes) && $bytes < $want;
        }
        @lag = grep { defined($have{$_}) } @names;
        return if !@lag;
        my $elapsed = Time::HiRes::time() - $start;
        last if $elapsed >= $HOST_RESIZE_WAIT;
        if ($elapsed >= $HOST_RESIZE_RESCAN_AFTER) {
            _nvme_ns_rescan_dev($_) for grep { !$rescanned{$_}++ } @lag;
        }
        Time::HiRes::sleep(0.2);
    }

    my $shows = @lag == 1
        ? "/dev/$lag[0] on this node still shows $have{$lag[0]} bytes, less than"
        : join(', ', map { "/dev/$_ ($have{$_} bytes)" } @lag)
            . " on this node still show less than";
    my $msg = "namespace '$ns->{name}' was grown on ONTAP, but $shows the $want"
        . " requested, after ${HOST_RESIZE_WAIT}s";
    die "$msg. The guest cannot be grown before the device shows the new"
        . " size; once it does, run 'qm rescan --vmid $vmid' to record it and"
        . " restart the VM\n"
        if $running;
    warn "$msg; until the device shows the new size, a VM started on this"
        . " node sees the old one ('nvme ns-rescan' on the device's controllers"
        . " updates it)\n";
}

# -- consistency group management --------------------------------------

# Volumes that never join the VM's consistency group nor get a snapshot
# schedule: the RAM state of a snapshot or of a hibernated VM (vm-N-state-*),
# the cloud-init drive (vm-N-cloudinit), and backup fleecing images
# (vm-N-fleece-M, see _is_fleece). PVE never snapshots or rolls them back (a
# cloud-init drive is a CD-ROM drive, its image written again at every VM
# start), and as CG members RAM-state volumes were added after every
# snapshot older than their own, as was a cloud-init drive added or
# re-created after a snapshot, so the CG restore guard refused those.
# Earlier releases did add RAM state and cloud-init drives: the guard and
# the rollback cope with such members. Takes the ONTAP volume name.
sub _cg_exempt {
    my ($vol_name, $prefix) = @_;

    my $n = $vol_name // '';
    $n =~ s/^\Q$prefix\E// if length($prefix // '');

    return ($n =~ m/^vm_[0-9]+_(?:state_|cloudinit\z)/ || _is_fleece($n)) ? 1 : 0;
}

# What a volume _cg_exempt exempts holds, for messages: 'RAM-state',
# 'cloud-init' or 'fleecing'. Takes the ONTAP volume name, prefix included.
sub _exempt_kind {
    my ($vol_name) = @_;

    my $n = $vol_name // '';

    return $n =~ m/vm_[0-9]+_state_/ ? 'RAM-state'
        : $n =~ m/vm_[0-9]+_cloudinit\z/ ? 'cloud-init'
        : $n =~ m/vm_[0-9]+_fleece_[0-9]+\z/ ? 'fleecing'
        : 'RAM-state';
}

sub _cg_member {
    my ($cg, $vol_name) = @_;

    return 0 if !$cg;
    return (grep { ($_->{name} // '') eq $vol_name } @{$cg->{volumes} // []})
        ? 1
        : 0;
}

# Is a CG that reports no member volumes really empty? The 'volumes' field
# alone cannot tell: ONTAP leaves it out of an empty CG, but a reply missing
# it, or lagging behind a membership change, looks the same, and taking a
# live VM's CG for empty purges every one of its snapshots. A second, separate
# signal decides: whether the VM still has a disk of its own under this prefix
# (the volume being added, $exclude, aside). Its RAM-state volumes do not
# count, they no longer join CGs (see _cg_exempt). Its cloud-init drive,
# which no longer joins either, keeps a CG from being deleted, but with
# $disks_only (adopting a CG for a new disk) it does not count: a cloud-init
# drive allocated before the VM's first disk (ide2 comes before scsi0) would
# otherwise make a CG an earlier owner of the VMID left look like this VM's
# own, and keep that owner's snapshots. Returns 'members' (the CG reports
# some), 'empty', 'in use' (the VM has disks) or 'unverified' (they could not
# be listed), the last two with the reason.
sub _cg_emptiness {
    my ($api, $cg, $vmid, $prefix, $exclude, $disks_only) = @_;

    return ('members') if @{$cg->{volumes} // []};

    $prefix //= '';
    my $vols = eval { $api->list_volumes_create_time("${prefix}vm_${vmid}_*") };
    if (my $err = $@) {
        die $err if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
        $err =~ s/\s+\z//;
        return ('unverified', "the volumes of VM $vmid could not be listed ($err)");
    }
    # any state: an offline disk is still a disk; a deleted one waiting in
    # the recovery queue was renamed (<name>_<id>) and does not match
    my $kinds = $disks_only ? 'disk_[0-9]+' : '(?:disk_[0-9]+|cloudinit)';
    my @live = grep {
        $_ ne ($exclude // '')
            && m/^\Q$prefix\Evm_\Q$vmid\E_$kinds$/
    } map { $_->{name} // '' } @{$vols // []};
    return ('in use', "VM $vmid still has volume(s) " . join(', ', @live))
        if @live;

    return ('empty');
}

# delete all of our (pve_snap_*) snapshots on a CG. Used before deleting an
# empty CG (ONTAP refuses to delete a CG that still has snapshots) and when
# adopting a stale CG left behind by a previous owner of the same VMID - the
# new owner must not be able to list or restore the old tenant's snapshots.
sub _purge_cg_snapshots {
    my ($api, $cg) = @_;

    my $snaps = eval {
        $api->list_cg_snapshots($cg->{uuid}, "${SNAP_PREFIX}*");
    } // [];
    die $@ if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($@);
    for my $s (@$snaps) {
        eval { $api->delete_cg_snapshot($cg->{uuid}, $s->{uuid}); };
        next if !$@;
        die $@ if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($@);
        warn "could not delete stale CG snapshot '$s->{name}': $@\n";
    }
}

# May a write that died with $err (false: it succeeded) have taken effect?
# The client's rule (see its write_may_have_acted).
sub _write_may_have_acted {
    my ($err) = @_;

    return PVE::Storage::OntapNvmeTcp::Api::write_may_have_acted($err);
}

# Put volume $vol_name in the consistency group of VM $vmid, creating it if
# needed, and keep the CG's policy at $snap_policy. Best-effort: a disk that
# cannot join keeps per-volume snapshots, with a warning. With $strict (a
# new disk, which has a rollback to fall back on, or a handoff, which goes
# on in a lock period of its own), a step the time budget did not let be
# sent fails instead: the disk would be left out of the CG for no reason
# ONTAP gave, and nothing would put it back. $sent (a hash reference,
# optional) records the membership requests that may have taken effect, for
# that rollback (see _undo_cg_join), also when a later step dies: {create}
# when ONTAP was asked to create the CG with the volume, {add} when it was
# asked to add the volume. {unsettled} comes with one of them when ONTAP did
# what it was asked, or accepted it, and does not list the CG or the
# membership yet: a caller that would ask again must not do so then (see
# ontap_handoff_volume). What a request that failed without a refusal may
# still do is the client's to count (see its unsettled_writes), until the
# read-back here shows the volume in the CG.
sub _ensure_cg {
    my ($api, $vmid, $vol_name, $prefix, $snap_policy, $strict, $sent) = @_;

    $prefix //= '';
    $snap_policy //= 'none';
    my $cgname = _cg_name($vmid, $prefix);
    my $cg = $api->get_consistency_group($cgname);

    if (!$cg) {
        my $open = $api->unsettled_writes();
        eval {
            $api->create_consistency_group($cgname, [$vol_name], $snap_policy);
        };
        my $err = $@;
        $sent->{create} = 1 if $sent && _write_may_have_acted($err);
        # an abort of the task ends the join: the caller undoes what may
        # have been done (see $sent)
        die $err if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
        if ($err) {
            die $err if $strict && PVE::Storage::OntapNvmeTcp::Api::is_budget_error($err);
            # another node may have created the CG concurrently (check-then-
            # create race): converge on the winner's CG instead of silently
            # leaving this disk outside it - fall through so membership and
            # policy are reconciled below
            $cg = $api->get_consistency_group($cgname);
            if (!$cg) {
                warn "failed to create CG $cgname - this disk falls back to"
                    . " per-volume (non-atomic) snapshots: $err\n";
                return undef;
            }
            # ONTAP shows what the request was to do: it is over
            $api->settle_writes($open) if _cg_member($cg, $vol_name);
        }
        else {
            # a read-back that misses the new CG would let the caller give
            # the disk a per-volume schedule on top of the CG's
            $sent->{unsettled} = 1 if $sent;
            my $new = _retry_lookup(
                undef, "consistency group '$cgname'", $LOOKUP_TRIES,
                sub { $api->get_consistency_group($cgname) },
            );
            delete $sent->{unsettled} if $sent && $new;
            $api->settle_writes($open) if _cg_member($new, $vol_name);
            return $new;
        }
    }

    # adopting an existing CG with no member volumes: it was left behind by a
    # previous owner of this VMID (CG deletion fails while snapshots exist) -
    # purge its stale snapshots so they cannot leak to the new owner. Safe
    # against a concurrent creator: _ensure_cg always runs under the per-VM
    # lock, and a freshly created CG cannot carry pve_snap_* snapshots
    # (volume_snapshot only snapshots CGs the disk is a member of). A CG that
    # only looks empty while the VM has disks is presumably this VM's own:
    # it keeps its snapshots and the disk joins it as usual. A cloud-init
    # drive is no such disk here: with no disk left, the CG's snapshots cover
    # none of this VM's disks, whoever took them.
    my ($state, $why) = _cg_emptiness($api, $cg, $vmid, $prefix, $vol_name, 1);
    if ($state eq 'empty') {
        warn "adopting empty CG $cgname - purging its stale snapshots\n";
        _purge_cg_snapshots($api, $cg);
    }
    elsif ($state ne 'members') {
        warn "CG $cgname reports no member volumes, but $why - not treating"
            . " it as empty, its snapshots are kept\n";
    }

    # keep the CG's scheduled-snapshot policy in sync with the storage config so
    # scheduled snapshots stay atomic across the VM's disks; this also upgrades a
    # CG created before the policy was applied at the CG level.
    my $have = $cg->{snapshot_policy}{name} // '';
    if ($have ne $snap_policy) {
        eval {
            $api->set_consistency_group_snapshot_policy(
                $cg->{uuid}, $snap_policy,
            );
        };
        if (my $err = $@) {
            die $err if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
            die $err if $strict && PVE::Storage::OntapNvmeTcp::Api::is_budget_error($err);
            warn "could not set snapshot policy '$snap_policy' on CG $cgname: $err\n";
        }
    }

    if (!_cg_member($cg, $vol_name)) {
        my $open = $api->unsettled_writes();
        eval {
            $api->add_volume_to_consistency_group(
                $cg->{uuid}, $vol_name,
            );
        };
        my $err = $@;
        $sent->{add} = 1 if $sent && _write_may_have_acted($err);
        die $err if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
        if ($err) {
            die $err if $strict && PVE::Storage::OntapNvmeTcp::Api::is_budget_error($err);
            # only ONTAP's refusal can be its release: not a request that
            # never reached it, or was not sent
            my $hint = defined(PVE::Storage::OntapNvmeTcp::Api::error_http_status($err))
                ? ' (modifying CG membership needs ONTAP 9.12.1+)'
                : '';
            warn "failed to add $vol_name to CG $cgname$hint; this disk"
                . " will be excluded from atomic CG snapshots: $err\n";
        }
        elsif ($api->is_svm_scoped()) {
            # the membership PATCH may have returned 202 with a job this
            # account cannot poll: confirm the volume actually joined before
            # trusting CG snapshots to cover it
            my $joined = _poll_for(
                5, 2,
                sub {
                    _cg_member($api->get_consistency_group($cgname), $vol_name);
                },
            );
            warn "could not confirm that '$vol_name' joined CG $cgname -"
                . " CG snapshots may not cover this disk; verify the"
                . " membership on ONTAP\n"
                if !$joined;
        }
        $cg = $api->get_consistency_group($cgname);
        if (_cg_member($cg, $vol_name)) {
            # ONTAP shows what the request was to do: it is over
            $api->settle_writes($open);
        }
        elsif (!$err) {
            $sent->{unsettled} = 1 if $sent;
        }
    }

    return $cg;
}

# Delete the VM's CG, snapshots included, once it is empty - confirmed by
# _cg_emptiness, never by the CG's own member list alone. $scfg (optional)
# only enables the debug trace of a CG kept because the VM still has disks.
sub _cleanup_cg_if_empty {
    my ($api, $vmid, $prefix, $scfg) = @_;

    $prefix //= '';
    my $cgname = _cg_name($vmid, $prefix);
    my $cg = $api->get_consistency_group($cgname);
    return if !$cg;

    my ($state, $why) = _cg_emptiness($api, $cg, $vmid, $prefix);
    if ($state eq 'unverified') {
        warn "cannot confirm that CG $cgname is empty, keeping it and its"
            . " snapshots: $why\n";
        return;
    }
    if ($state eq 'in use') {
        # a disk that is no member (or that the CG lists late) keeps the CG
        _debug($scfg, 1, "CG $cgname reports no member volumes, but $why: kept")
            if $scfg;
        return;
    }
    return if $state ne 'empty';

    # ONTAP refuses to delete a CG that still has snapshots; purge ours
    # first so the cleanup actually completes (a stale CG would otherwise
    # be adopted - snapshots included - by a future VM reusing this VMID)
    _purge_cg_snapshots($api, $cg);
    eval { $api->delete_consistency_group($cg->{uuid}); };
    warn "failed to delete empty CG $cgname: $@\n" if $@;
}

# Apply (or remove) ONTAP snapshot autodelete on one of our volumes per the
# storage's snapshot_autodelete option. Best-effort: a disk must not fail to
# provision because its space-pressure valve could not be armed - but warn, the
# operator opted into the protection.
sub _apply_snapshot_autodelete {
    my ($api, $scfg, $vol_name, $vuuid) = @_;

    return if !$scfg->{snapshot_autodelete};
    eval {
        $vuuid //= $api->get_volume_uuid($vol_name);
        die "volume not found\n" if !$vuuid;
        $api->set_volume_snapshot_autodelete($vuuid, 1, $SNAP_DEFER_PREFIX);
    };
    return if !$@;
    # an abort of the task ends the creation it came in
    die $@ if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($@);
    warn "could not enable snapshot autodelete on '$vol_name': $@\n";
}

# Push the storage's snapshot_autodelete setting to all existing prefixed
# volumes at once, from the update hooks - so toggling the option protects (or
# un-protects) the fleet at once, not just volumes created afterwards - and
# from pvestatd for what the hooks left (see _run_update_reconciles). Only the
# volumes whose settings differ are PATCHed, so a run that stopped short goes
# further each time. Starts on no object after $end (epoch seconds, by
# default $RECONCILE_SECS from now), and its REST calls end by $rest_end (by
# default $end; see _resume_reconciles). Returns 1 when every volume was
# looked at, failures (warned about, as for _reconcile_snapshot_policy)
# included, and 0 when it stopped short or ONTAP did not answer the listing.
# $changed (a scalar reference, optional) counts the volumes changed. $still
# (optional) runs before each write, and dies to stop the reconcile short
# (see _resume_reconciles).
sub _reconcile_snapshot_autodelete {
    my ($storeid, $scfg, $end, $rest_end, $changed, $still) = @_;

    my $api = eval { _api($scfg, $storeid) };
    return 1 if !$api;
    $end //= time() + $RECONCILE_SECS;
    $rest_end //= $end;
    return 0 if $end - time() < 1;

    my $prefix = _prefix($scfg);
    my $enable = $scfg->{snapshot_autodelete} ? 1 : 0;

    return PVE::Storage::OntapNvmeTcp::Api::lock_budget($rest_end - time(), sub {
        my $get = sub {
            my ($code) = @_;
            return $api->with_timeout($ACTIVATE_GET_TIMEOUT, $code);
        };
        my $vols = eval { $get->(sub { $api->list_volume_snapshot_autodelete("${prefix}*") }) };
        # refused (an older ONTAP may not know the fields): every volume
        $vols = eval {
            $get->(sub { $api->list_volume_snapshot_policies("${prefix}*") });
        } if !$vols && !_ontap_unavailable($@);
        if (my $err = $@) {
            return 0 if _ontap_unavailable($err);
            warn "snapshot autodelete reconcile for '$storeid': cannot list its volumes: $err";
            return 1;
        }

        my (@failed, $left);
        my @vols = grep { ($_->{name} // '') =~ m/^\Q$prefix\E(?:vm|base)_[0-9]+_/ } @$vols;
        while (my $v = shift @vols) {
            if (time() >= $end) {
                $left = 1 + scalar(@vols);
                last;
            }
            next if _autodelete_as_wanted($v, $enable);
            eval {
                $still->() if $still;
                $api->set_volume_snapshot_autodelete(
                    $v->{uuid}, $enable, $SNAP_DEFER_PREFIX,
                );
                $$changed++ if $changed;
            };
            if (my $err = $@) {
                if (_reconcile_cut_short($err)) {
                    $left = 1 + scalar(@vols);
                    last;
                }
                warn "autodelete reconcile: volume '$v->{name}': $err";
                push @failed, $v->{name};
            }
        }
        warn "snapshot autodelete reconcile for '$storeid': " . scalar(@failed)
            . " volume(s) not updated (" . join(', ', @failed) . ")\n"
            if @failed;

        return $left ? 0 : 1;
    });
}

# Does volume record $v already have the snapshot autodelete settings
# set_volume_snapshot_autodelete gives it for $enable? Unknown (a field not
# in the record) counts as no.
sub _autodelete_as_wanted {
    my ($v, $enable) = @_;

    my $ad = ref($v->{space}) eq 'HASH' && ref($v->{space}{snapshot}) eq 'HASH'
        ? $v->{space}{snapshot}{autodelete}
        : undef;
    return 0 if ref($ad) ne 'HASH' || !defined($ad->{enabled});
    return !$ad->{enabled} ? 1 : 0 if !$enable;

    return $ad->{enabled}
        && ($ad->{prefix} // '') eq $SNAP_DEFER_PREFIX
        && ($ad->{defer_delete} // '') eq 'prefix'
        ? 1
        : 0;
}

# What a pass of pvestatd dies with before a write when the configuration
# saved since it started has another value than the one it brings the
# objects to (see _resume_reconciles)
my $RECONCILE_REPLACED = 'replaced in the configuration during the reconcile';

# Did a reconcile step fail because the reconcile ran out of time, its own
# budget or the alarm of the lock it runs under, or because the value it
# applies was replaced in the configuration meanwhile, rather than for the
# object? Then it stops: what is left is for the next run.
sub _reconcile_cut_short {
    my ($err) = @_;

    return PVE::Storage::OntapNvmeTcp::Api::is_budget_error($err) || _lock_alarm($err)
        || ($err // '') =~ /\Q$RECONCILE_REPLACED\E/
        ? 1
        : 0;
}

# Is $err the alarm with which pmxcfs aborts the code run under one of its
# locks, as the request it cut short reports it? Nothing may go on after it
# as if it were ONTAP's answer: the code then runs with no alarm left, and
# the lock may be gone.
sub _lock_alarm {
    my ($err) = @_;

    return ($err // '') =~ /locked command timed out/ ? 1 : 0;
}

# Did REST error $err come from a connection to the management API that
# could not be opened at all (refused, timed out, no route, a name that does
# not resolve, a TLS handshake that failed), rather than from one that was
# opened and then went without a (whole) answer?
sub _no_connection {
    my ($err) = @_;

    return PVE::Storage::OntapNvmeTcp::Api::is_unreachable_error($err)
        && "$err" =~ /\bcannot reach ONTAP API\b.*?: Can't connect to /s ? 1 : 0;
}

# Reconcile a member volume's own snapshot schedule with the configured policy.
# Scheduled snapshots are owned by the consistency group (atomic across the VM's
# disks), so a volume that is part of its CG must carry no schedule of its own
# ('none') or it would be snapshotted twice. A disk that could not join the CG
# (ONTAP < 9.12.1 cannot modify CG membership) keeps a per-volume schedule as a
# best-effort fallback, so it stays protected - just not crash-consistent with
# its siblings. The reconcile runs in both directions (it also clears a stale
# per-volume schedule, e.g. after the policy is lowered to 'none' or a disk is
# moved) but PATCHes only when the volume is not already at the wanted policy, so
# the common no-policy case costs no write. A PATCH that fails is warned about,
# so as not to fail the disk operation it follows; with $strict (the policy
# reconcile) it dies instead: a write the client refused for want of time is
# work left for the next run, not a volume done. With $strict 'budget' (a
# handoff, which then goes on in a lock period of its own) only such a write
# dies. $before_write (optional) runs just before the PATCH, and may die to
# stop it. Returns 1 when it changed the volume's schedule.
sub _apply_snapshot_schedule {
    my ($api, $scfg, $vmid, $vol_name, $prefix, $strict, $before_write) = @_;

    my $policy = $scfg->{snapshot_policy} || 'none';

    # RAM state and cloud-init drives are never snapshotted (see _cg_exempt):
    # this also clears the schedule the fallback gave such a volume when it
    # could not join the CG
    my $want = 'none';
    if (!_cg_exempt($vol_name, $prefix)) {
        my $cg = _get_cg_for_vm($api, $vmid, $prefix);
        $want = _cg_member($cg, $vol_name) ? 'none' : $policy;
    }

    my $info = $api->get_volume_snapshot_policy($vol_name);
    return 0 if !$info || !$info->{uuid};
    return 0 if $info->{name} eq $want; # already correct: avoid a redundant PATCH

    $before_write->() if $before_write;
    eval { $api->set_volume_snapshot_policy($info->{uuid}, $want); };
    if (my $err = $@) {
        die $err if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
        die $err
            if $strict
            && ($strict ne 'budget' || PVE::Storage::OntapNvmeTcp::Api::is_budget_error($err));
        warn "could not set snapshot policy '$want' on volume '$vol_name': $err\n";
        return 0;
    }

    return 1;
}

# A new disk is in place, but _apply_snapshot_schedule failed with $err: its
# own schedule may not be the one the CG membership calls for
sub _warn_schedule_left {
    my ($storeid, $scfg, $vol_name, $err) = @_;

    my $policy = $scfg->{snapshot_policy} || 'none';
    warn "could not check the snapshot schedule of new volume '$vol_name'; running"
        . " 'pvesm set $storeid --snapshot_policy $policy' again reconciles it: $err";
}

# Push the storage's current snapshot_policy to all of its existing ONTAP objects
# at once. Called from the update hooks when the policy changes, so the new
# schedule takes effect at once instead of only on the next disk operation,
# and from pvestatd for what the hooks left (see _run_update_reconciles).
# Every CG gets the policy; its member volumes are cleared to 'none' (the CG
# owns the schedule); an active disk not in any CG (ONTAP < 9.12.1 fallback)
# gets the policy per-volume; base templates carry none. Only the objects
# the listings show with another policy than they should have are looked
# at: each is re-read and patched under its VM's cluster lock (PATCH only on
# a real difference), so the work a run did costs the next one nothing and a
# run that stopped short goes further each time. The sweep is best-effort
# (never dies - a storage-config update must not fail because ONTAP is
# briefly unreachable). Starts on no object after $end (epoch seconds, by
# default $RECONCILE_SECS from now), its REST calls end by $rest_end (by
# default $end; see _resume_reconciles), and waits at most 5 s for a VM's
# lock. Returns 1 when every object was looked at, failures included, and 0
# when it stopped short or ONTAP did not answer. $changed (a scalar
# reference, optional) counts the objects changed. $still (optional) runs
# before each write, under the VM's lock where there is one, and dies to
# stop the reconcile short (see _resume_reconciles).
sub _reconcile_snapshot_policy {
    my ($storeid, $scfg, $end, $rest_end, $changed, $still) = @_;

    my $api = eval { _api($scfg, $storeid) };
    return 1 if !$api;
    $end //= time() + $RECONCILE_SECS;
    $rest_end //= $end;
    return 0 if $end - time() < 1;

    my $prefix = _prefix($scfg);
    my $policy = $scfg->{snapshot_policy} || 'none';
    my $get = sub {
        my ($code) = @_;
        return $api->with_timeout($ACTIVATE_GET_TIMEOUT, $code);
    };
    my $lock_wait = sub {
        my $left = int($end - time());
        return $left < 1 ? 1 : $left > 5 ? 5 : $left;
    };

    my (@failed, $short);
    PVE::Storage::OntapNvmeTcp::Api::lock_budget($rest_end - time(), sub {
        eval {
            # each CG is re-read and patched under its VM's lock so the sweep
            # cannot interleave with a concurrent disk operation on another
            # node
            my $cgs = $get->(sub {
                $api->list_consistency_groups("${prefix}${CG_PREFIX}*")
            }) // [];
            # the CG members by volume name, from the same listing: they
            # carry no schedule of their own
            my %member = map { (($_->{name} // '') => 1) }
                map { @{ $_->{volumes} // [] } } grep { ref($_->{volumes}) eq 'ARRAY' } @$cgs;
            for my $cg (@$cgs) {
                my ($vmid) = (($cg->{name} // '') =~ m/\Q$CG_PREFIX\E([0-9]+)$/);
                next if !defined($vmid);
                # already so in the listing: nothing to lock or re-read
                next if ($cg->{snapshot_policy}{name} // '') eq $policy;
                if (time() >= $end) {
                    $short = 1;
                    return;
                }
                eval {
                    _cg_lock(
                        $scfg, $vmid,
                        sub {
                            my $fresh = $get->(sub {
                                $api->get_consistency_group($cg->{name})
                            });
                            return if !$fresh;
                            return
                                if ($fresh->{snapshot_policy}{name} // '')
                                eq $policy;
                            $still->() if $still;
                            $api->set_consistency_group_snapshot_policy(
                                $fresh->{uuid}, $policy,
                            );
                            $$changed++ if $changed;
                        },
                        $lock_wait->(),
                    );
                };
                if (my $err = $@) {
                    if (_reconcile_cut_short($err)) {
                        $short = 1;
                        return;
                    }
                    warn "reconcile: CG '$cg->{name}': $err";
                    push @failed, "cg:$cg->{name}";
                }
            }

            # member volumes go through _apply_snapshot_schedule under the
            # same per-VM lock - it re-reads CG membership itself, so the
            # decision is never based on a stale listing. Base images belong
            # to no CG and are simply kept schedule-free.
            if (time() >= $end) {
                $short = 1;
                return;
            }
            my $vols = $get->(sub {
                $api->list_volume_snapshot_policies("${prefix}*")
            }) // [];
            for my $v (@$vols) {
                my $vn = $v->{name} // next;
                my $base = $vn =~ m/^\Q$prefix\Ebase_[0-9]+_disk_[0-9]+$/;
                my ($vmid) = ($vn =~ m/^\Q$prefix\Evm_([0-9]+)_/);
                next if !$base && !defined($vmid);
                # what _apply_snapshot_schedule would give it, by the
                # listings: a volume already so is not locked and re-read
                my $want = $base || _cg_exempt($vn, $prefix) || $member{$vn}
                    ? 'none'
                    : $policy;
                next if ($v->{snapshot_policy}{name} // '') eq $want;
                if (time() >= $end) {
                    $short = 1;
                    return;
                }
                eval {
                    if ($base) {
                        $still->() if $still;
                        $api->set_volume_snapshot_policy($v->{uuid}, 'none');
                        $$changed++ if $changed;
                    }
                    else {
                        _cg_lock(
                            $scfg, $vmid,
                            sub {
                                $$changed++ if _apply_snapshot_schedule(
                                    $api, $scfg, $vmid, $vn, $prefix, 1, $still,
                                ) && $changed;
                            },
                            $lock_wait->(),
                        );
                    }
                };
                if (my $err = $@) {
                    if (_reconcile_cut_short($err)) {
                        $short = 1;
                        return;
                    }
                    warn "reconcile: volume '$vn': $err";
                    push @failed, "vol:$vn";
                }
            }
        };
        if (my $err = $@) {
            $short = 1 if _reconcile_cut_short($err) || _ontap_unavailable($err);
            warn "snapshot policy reconcile for '$storeid' incomplete: $err" if !$short;
        }
    });

    # one actionable summary instead of scattered per-object warnings: the
    # listed objects still run the previous schedule
    warn "snapshot policy reconcile for '$storeid': " . scalar(@failed)
        . " object(s) still on the previous policy (" . join(', ', @failed)
        . ") - fix connectivity and re-run 'pvesm set --snapshot_policy'\n"
        if @failed;

    return $short ? 0 : 1;
}

# best-effort full teardown of a volume (unmap + delete namespace, delete
# volume), used to roll back a partially provisioned disk of an operation
# that started at $started (see _cleanup_secs), or by $end (epoch seconds)
# when the caller started that rollback already (see _undo_cg_join). Retried
# once after a short pause, while there is still time to send its writes - a
# transient ONTAP hiccup during cleanup would otherwise silently leave a
# mapped namespace and a space-leaking volume behind. Only a lookup that
# answers without the volume shows it gone: one that fails says nothing
# about it, and is retried, then reported, like a volume still there. The
# reasons the steps failed are reported with each attempt, and what is known
# of a volume left behind: whether its namespace is gone, and whether its
# delete left it offline, where the hourly check for stranded objects does
# not look. Returns 1 when the volume is gone after it was found, 0 when it
# was never found, undef when it is left or could not be verified. The
# volume is the one of the UUID the caller knows ($known->{uuid}), or else
# the one the name has at the first lookup (the operation rolled back made
# it, and holds the name), which must carry the operation's mark when the
# caller gives one ($known->{mark}, see _create_mark). Each attempt first
# checks that the name is still that volume's: once that volume is gone, a
# volume of the name is another's, made since, which no attempt, nor the
# check after each, deletes or counts as left. A volume of a known UUID
# that ONTAP does not list by its name, not deleted by this rollback, is
# not taken for gone: ONTAP may list a new volume late. Each attempt then
# lists the namespaces inside, right before the delete, as ONTAP deletes a
# volume with what it holds, and deletes the operation's only: the one the
# caller knows ($known->{ns}), or the one an earlier attempt took for it;
# else the only one inside, if it has the path and the size the operation
# asked for ($known->{ns_name}, $known->{size}), unless it is mapped while
# the operation mapped none ($known->{unmapped}); none in a volume that
# holds no namespace of the operation's ($known->{empty}: an allocation
# that failed before making one, or ONTAP refusing it). A namespace mapped
# to another subsystem than the operation's ($known->{subsys}) is not the
# operation's either. With any other inside, the volume is left alone,
# said. A namespace another makes inside between the look and the delete,
# or that ONTAP does not list yet, goes with the volume: the look cannot
# be one with the delete.
sub _teardown_volume {
    my ($api, $vol_name, $started, $end, $known) = @_;

    $known = { %{ $known // {} } };

    # runs when the operation failed, maybe for want of time: a budget of
    # its own, with writes sent until shortly before its end (see
    # $CLEANUP_BUDGET)
    local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END =
        $end // PVE::Storage::OntapNvmeTcp::Api::lock_end(_cleanup_secs($started), 1);
    local $PVE::Storage::OntapNvmeTcp::Api::WRITE_MARGIN = $CLEANUP_WRITE_MARGIN;
    my $pause = 2;

    # the volume this rollback is for: the caller's (found by it, so once
    # there), or else the one the name has at the first lookup
    my ($ns_gone, $offline, $verr, $kept, $deleted, $unlisted) = (0, 0, '', '', 0, 0);
    my $seen = defined($known->{uuid}) ? 1 : 0;
    for my $attempt (1, 2) {
        my (@errs, $failed);
        my $step = sub {
            my ($what, $code) = @_;
            eval { $code->() };
            $failed = $@;
            push @errs, "$what: " . ($@ =~ s/\s+\z//r) if $@;
            return !$@;
        };
        eval {
            # the namespaces go by the volume's name: first, that the name is
            # the volume's; gone, or another's now, there is nothing left of
            # it to delete. The first attempt for an empty volume the caller
            # knows does without (time counts on a slow array): the
            # namespaces listed there say whose the name is
            if (!($attempt == 1 && $known->{empty} && defined($known->{uuid}))) {
                my ($now, $id);
                if (!defined($known->{uuid}) && defined($known->{mark})) {
                    # a comment not shown yet read again, twice at most, as
                    # ONTAP may list it a little after the volume
                    for my $try (1 .. 3) {
                        $id = $api->get_volume_identity($vol_name);
                        last if !$id || ($id->{comment} // '') ne '' || $try == 3
                            || !_lookup_time_after(1);
                        # an abort ends the pause, not the rollback
                        eval { _pause(1) };
                    }
                    $now = $id ? $id->{uuid} : undef;
                }
                else {
                    $now = $api->get_volume_uuid($vol_name);
                }
                $unlisted = !defined($now) && defined($known->{uuid}) && !$deleted ? 1 : 0;
                if (!defined($now) || (defined($known->{uuid}) && $now ne $known->{uuid})) {
                    $ns_gone = 1 if !$unlisted;
                    return;
                }
                if ($id && ($id->{comment} // '') ne $known->{mark}) {
                    $kept = (($id->{comment} // '') eq '' ? 'it shows no comment yet'
                        : 'it carries another comment')
                        . ", where the operation's has its mark '$known->{mark}'";
                    return;
                }
                $known->{uuid} //= $now;
                $seen = 1;
            }
            # what is inside: the namespaces of the volume's path that ONTAP
            # does not place in another volume
            my $listed = $api->list_namespaces("/vol/$vol_name/*") // [];
            my @in = grep {
                my $in = _ns_volume_uuid($_);
                !defined($in) || $in eq $known->{uuid}
            } @$listed;
            if (@$listed && !@in) {
                # the name passed to another volume meanwhile
                $ns_gone = 1;
                return;
            }
            my ($ns, @others);
            if ($known->{empty}) {
                @others = @in;
            }
            elsif (defined($known->{ns})) {
                ($ns) = grep { $_->{uuid} eq $known->{ns} } @in;
                @others = grep { $_->{uuid} ne $known->{ns} } @in;
            }
            elsif (@in > 1) {
                @others = @in;
            }
            elsif (@in && !_ns_is_asked($in[0], $known)) {
                # not the path, or not the size, the operation asked for
                @others = @in;
            }
            else {
                $ns = $in[0];
            }
            if (@others) {
                # not this rollback's to delete, nor is the volume
                $kept = 'a namespace is inside it, which the operation rolled back did not make';
                return;
            }
            if ($ns) {
                $ns_gone = 0;
                my $maps = $api->get_namespace_subsystem_map($ns->{uuid});
                if (($known->{unmapped} && @$maps) || (defined($known->{subsys})
                    && grep { ($_->{subsystem}{uuid} // '') ne $known->{subsys} } @$maps))
                {
                    $kept = 'the namespace inside it is mapped, which the operation rolled back'
                        . ' did not do';
                    return;
                }
                # the operation's, for a second attempt
                $known->{ns} = $ns->{uuid};
                for my $map (@$maps) {
                    my $sub_uuid = $map->{subsystem}{uuid} // next;
                    $step->('unmap', sub {
                        $api->unmap_namespace_from_subsystem($sub_uuid, $ns->{uuid});
                    });
                }
                $ns_gone = 1
                    if $step->('namespace delete', sub { $api->delete_namespace($ns->{uuid}) });
            }
            else {
                $ns_gone = 1;
            }
            my $vuuid = $known->{uuid};
            # force: a seconds-old, half-provisioned volume holds no data
            # worth parking in the recovery queue. A failed delete says what
            # it left the volume in when it knows; otherwise the volume is as
            # it was, which an earlier attempt may have left offline. Not
            # read from its error: a DELETE the budget refused once the
            # volume was offline, which then went back online, reads like
            # one never sent.
            if ($step->('volume delete', sub { $api->delete_volume($vuuid, 1) })) {
                $deleted = 1;
            }
            else {
                my $state = $api->delete_left_state() // '';
                $state = 'offline'
                    if PVE::Storage::OntapNvmeTcp::Api::is_left_offline_error($errs[-1]);
                if ($state eq 'offline') {
                    $offline = 1;
                }
                elsif ($state eq 'online' || $state eq 'gone') {
                    $offline = 0;
                }
                # ONTAP deleted it all the same, or may have (a reply lost
                # after it acted, a job not over; not one never sent, nor one
                # the client put back online): not listed then is gone
                $deleted = 1 if $state eq 'gone'
                    || ($state ne 'online'
                        && PVE::Storage::OntapNvmeTcp::Api::write_may_have_acted($failed)
                        && !PVE::Storage::OntapNvmeTcp::Api::write_not_sent($failed));
            }
        };
        push @errs, $@ =~ s/\s+\z//r if $@;
        warn "rollback of volume '$vol_name' (attempt $attempt): " . join('; ', @errs) . "\n"
            if @errs;
        if ($kept ne '') {
            warn "rollback of volume '$vol_name': $kept: left alone - check on ONTAP whose it is\n";
            return undef;
        }

        # one bounded GET: an API that does not answer must not cost the
        # rollback two full timeouts
        my $left = eval {
            $api->with_timeout(
                $ACTIVATE_GET_TIMEOUT, sub { $api->get_volume_uuid($vol_name) },
            );
        };
        $verr = $@ =~ s/\s+\z//r;
        # another volume of the name: this one is gone
        my $other = $left && defined($known->{uuid}) && $left ne $known->{uuid};
        $left = undef if $other;
        # a volume of a known UUID that ONTAP does not list by its name, not
        # deleted by this rollback: not shown gone
        $verr = "ONTAP does not list it by its name, nor shows it gone (UUID $known->{uuid})"
            if !defined($left) && !$other && $verr eq '' && defined($known->{uuid})
            && !$deleted;
        return $seen if !$left && $verr eq '';

        # a second attempt only with the time to send a write after the pause
        my $end = $PVE::Storage::OntapNvmeTcp::Api::LOCK_END;
        last if $attempt == 2
            || $end - time() < $pause + PVE::Storage::OntapNvmeTcp::Api::write_floor() + 1;
        # a second abort of the task (each Stop sends one) ends the pause,
        # not the rollback, which goes on to its second attempt
        eval { _pause($pause) };
    }

    # a volume of the name never shown to be the operation's (by its mark):
    # not said to be the operation's left
    if (!defined($known->{uuid}) && defined($known->{mark})) {
        warn "rollback of volume '$vol_name': the volume of the name was not told by the"
            . " operation's mark '$known->{mark}'" . ($verr ne '' ? " ($verr)" : '')
            . ": left alone - check on ONTAP whose it is\n";
        return undef;
    }

    my $what = $known->{empty} || $unlisted ? ''
        : $ns_gone ? ' (its namespace is deleted)' : ' with its namespace';
    $what .= ', offline (the hourly check for stranded objects skips it)' if $offline;
    if ($verr ne '') {
        warn "rollback of volume '$vol_name' could not be verified ($verr) - it may"
            . " still exist on ONTAP$what: check and clean it up manually\n";
    }
    else {
        warn "rollback of volume '$vol_name' incomplete - it still exists on"
            . " ONTAP$what and must be cleaned up manually\n";
    }

    return undef;
}

# remove a volume from the VM's consistency group if it is currently a member
# ($cg: the VM's CG, when the caller has read it already). ONTAP's refusal (an
# HTTP error, as ONTAP before 9.12.1 cannot modify CG membership, or a failed
# job) leaves it a member, with a warning. Any other failure dies: a request
# the time budget did not let be sent, a job that outlived the budget or
# could not be followed, a reply that never came; whether the volume left is
# then unknown, and nothing relying on it may follow (a rename). Returns the
# UUID of the CG it left, or undef.
sub _detach_from_cg {
    my ($api, $vmid, $vol_name, $prefix, $cg) = @_;

    $cg = _get_cg_for_vm($api, $vmid, $prefix) if @_ < 5;
    return undef if !_cg_member($cg, $vol_name);

    eval {
        $api->remove_volume_from_consistency_group(
            $cg->{uuid}, $vol_name,
        );
    };
    if (my $err = $@) {
        my $status = PVE::Storage::OntapNvmeTcp::Api::error_http_status($err);
        die $err if !defined($status) && $err !~ /\bONTAP job [0-9A-Za-z-]+\b[^\n]*? failed: /;
        my $hint = defined($status) ? ' (ONTAP 9.12.1+ required to modify CG membership)' : '';
        warn "failed to remove $vol_name from CG$hint: $err\n";
        return undef;
    }

    return $cg->{uuid};
}

# The rollback of new disk $vol_name whose consistency-group step died (see
# alloc_image) takes it back out of the CG of VM $vmid before the volume is
# deleted, as free_image does: the CG must not keep naming a deleted volume,
# which would never let it be seen as empty, and would keep the VM's CG
# snapshots from being restored, even disk by disk (see _cg_restore_split).
# Only when _ensure_cg sent a membership request that may have taken effect
# ($sent, see there). A CG it asked ONTAP to create that lists this volume
# alone is deleted instead: no membership change, which ONTAP before 9.12.1
# cannot make, and ONTAP may refuse for a CG's only volume. ONTAP's REST
# documentation says deleting a CG leaves its volumes in place (assumed, not
# checked here); the rollback deletes this one anyway. Best-effort and
# brief (see $CG_UNDO_SECS), within the rollback's budget that ends at $end.
# A membership ONTAP does not show cannot be undone (the job of the request
# may still be running): warned about, as is any failure.
sub _undo_cg_join {
    my ($scfg, $api, $vmid, $vol_name, $prefix, $sent, $end, $vol_uuid) = @_;

    return if !$sent || !%$sent;

    my $cgname = _cg_name($vmid, $prefix);
    my $undo_end = time() + $CG_UNDO_SECS;
    $undo_end = $end if defined($end) && $end < $undo_end;
    local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END = $undo_end;
    local $PVE::Storage::OntapNvmeTcp::Api::WRITE_MARGIN = $CLEANUP_WRITE_MARGIN;

    my $asked; # an undo request was sent
    my $undo = sub {
        _cg_lock(
            $scfg, $vmid,
            sub {
                my $cg = $api->get_consistency_group($cgname);
                return 'unseen' if !_cg_member($cg, $vol_name);
                # the member of the name is the operation's volume only with
                # its UUID ($vol_uuid): the name may have passed to another
                # volume, which another storage of the prefix put in the group
                # of that name; it is neither taken out nor deleted with it. A
                # member ONTAP shows without its UUID goes by its name, as
                # before: left in the group, a deleted volume would keep the
                # group's snapshots from being restored
                my ($member) = grep { ($_->{name} // '') eq $vol_name } @{$cg->{volumes}};
                return 'other'
                    if defined($member->{uuid})
                    && (!defined($vol_uuid) || $member->{uuid} ne $vol_uuid);
                my @others = grep { ($_->{name} // '') ne $vol_name } @{$cg->{volumes}};
                $asked = 1;
                if ($sent->{create} && !@others) {
                    eval { $api->delete_consistency_group($cg->{uuid}) };
                    my $err = $@ or return 'undone';
                    # only ONTAP's refusal leaves the CG as it was
                    die $err
                        if !defined(PVE::Storage::OntapNvmeTcp::Api::error_http_status($err));
                    warn "could not delete CG $cgname, created for '$vol_name': $err";
                }
                return _detach_from_cg($api, $vmid, $vol_name, $prefix, $cg)
                    ? 'undone'
                    : 'kept';
            },
            $CG_UNDO_LOCK_WAIT,
        );
    };
    my $res = eval { $undo->() };
    my $err = $@;
    # a second abort of the task (each Stop sends one) cut the undo short:
    # once more, while the volume is still there to take out
    if ($err && PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err)) {
        $res = eval { $undo->() };
        $err = $@;
        # the volume no longer shown in the CG after an undo was asked for:
        # that one took effect
        return if !$err && $res eq 'unseen' && $asked;
    }
    return if !$err && $res eq 'undone';
    if (!$err && $res eq 'other') {
        warn "CG $cgname lists a volume '$vol_name' that is not the one this rollback is for"
            . (defined($vol_uuid) ? " (UUID $vol_uuid)" : ' (its UUID is not known)')
            . ": left in the group - check on ONTAP whose it is\n";
        return;
    }

    my $why = $err ? ': ' . ($err =~ s/\s+\z//r)
        : $res eq 'unseen' ? ' (ONTAP was asked to put it there and does not show it as a'
            . ' member: the job of that request may still be running)'
        : '';
    warn "CG $cgname may keep listing volume '$vol_name', which this rollback deletes$why"
        . " - check the group's members on ONTAP and remove the volume from it there\n";
}

# -- subsystem registration --------------------------------------------

# -- NVMe/TCP-TLS PSK ------------------------------------------------------
#
# The kernel's TLS handshake (tlshd) takes from the .nvme keyring the TLS PSK
# that the NVMe/TCP specification derives from the configured PSK
# (interchange format, 'NVMeTLSkey-1:<hash>:<base64>:') and both NQNs, under
# an identity of version 1 that names them. The plugin derives it itself
# and adds it with keyutils' keyctl: libnvme derived it with an encoding of
# HKDF-Expand-Label that does not follow RFC 8446 until its fix of July
# 2025, and the libnvme of Debian 13 (1.13, with nvme-cli 2.13) is older. A
# lab found that ONTAP 9.18.1P5 refuses the key it derives ('binder does not
# verify') and takes the one derived as the specification says.

# HMAC with key $key of $data, over SHA-256 (hash identifier 1) or SHA-384 (2)
sub _tls_hmac {
    my ($hash, $key, $data) = @_;

    return $hash == 1
        ? Digest::SHA::hmac_sha256($data, $key)
        : Digest::SHA::hmac_sha384($data, $key);
}

# HKDF-Extract (RFC 5869) without a salt: one of HashLen zero bytes
sub _tls_hkdf_extract {
    my ($hash, $ikm) = @_;

    return _tls_hmac($hash, "\0" x ($hash == 1 ? 32 : 48), $ikm);
}

# HKDF-Expand (RFC 5869): $len bytes from pseudorandom key $prk and $info
sub _tls_hkdf_expand {
    my ($hash, $prk, $info, $len) = @_;

    my ($out, $t) = ('', '');
    for (my $i = 1; length($out) < $len; $i++) {
        $t = _tls_hmac($hash, $prk, $t . $info . chr($i));
        $out .= $t;
    }

    return substr($out, 0, $len);
}

# The info HKDF-Expand-Label (RFC 8446, section 7.1) gives HKDF-Expand for
# $len bytes, label $label and context $context: the length in 16 bits,
# network order, then 'tls13 ' and the label, then the context, each led by
# its length in a byte. With $compat, what libnvme gave it before its fix
# of July 2025: the length little-endian, nothing before the label nor the
# context.
sub _tls_hkdf_label {
    my ($len, $label, $context, $compat) = @_;

    my $l = "tls13 $label";
    return pack('v', $len) . $l . $context if $compat;
    die "context of " . length($context) . " bytes, more than HKDF-Expand-Label takes\n"
        if length($context) > 255;

    return pack('n', $len) . pack('C/a*', $l) . pack('C/a*', $context);
}

# The identity of version 1 and the TLS PSK for configured PSK $text
# (interchange format) between host NQN $hostnqn and subsystem NQN
# $subsysnqn, as the NVMe/TCP specification derives them: the retained PSK
# from the configured one and the host NQN, the PSK digest from the
# retained PSK and both NQNs, the TLS PSK from the retained PSK and the
# digest, each by HKDF-Expand-Label (see _tls_hkdf_label; $compat: with the
# encoding of libnvme before its fix, for the key it loads, see
# _tls_load_key). The identity, 'NVMe1R<hash> <hostnqn> <subsysnqn>
# <digest>', is the key's description in the keyring; the digest goes in
# clear in the TLS handshake. Dies on a PSK that is not one (see
# _secret_problem).
sub _tls_psk_derive {
    my ($text, $hostnqn, $subsysnqn, $compat) = @_;

    my ($hash, $b64) = ($text // '') =~ m{\ANVMeTLSkey-1:(0[12]):([A-Za-z0-9+/]+={0,2}):\z}
        or die "not an NVMe/TCP-TLS PSK in interchange format with hash identifier 01 or 02\n";
    my $raw = MIME::Base64::decode_base64($b64);
    my $len = length($raw) - 4;
    my $want = $hash eq '01' ? 32 : 48;
    die "the NVMe/TCP-TLS PSK holds a key of " . ($len < 0 ? 0 : $len) . " bytes where hash"
        . " identifier $hash needs $want\n"
        if $len != $want;
    my $psk = substr($raw, 0, $len);
    die "the NVMe/TCP-TLS PSK fails its checksum\n"
        if unpack('V', substr($raw, $len)) != _crc32($psk);
    my $h = $hash + 0;
    my $retained = _tls_hkdf_expand(
        $h, _tls_hkdf_extract($h, $psk), _tls_hkdf_label($len, 'HostNQN', $hostnqn, $compat),
        $len,
    );
    my $digest = MIME::Base64::encode_base64(
        _tls_hmac($h, $retained, "$hostnqn $subsysnqn NVMe-over-Fabrics"), '',
    );
    my $tls = _tls_hkdf_expand(
        $h, _tls_hkdf_extract($h, $retained),
        _tls_hkdf_label($len, 'nvme-tls-psk', "$hash $digest", $compat), $len,
    );

    return ("NVMe1R$hash $hostnqn $subsysnqn $digest", $tls);
}

# What adds a TLS PSK to the .nvme keyring, with keyutils' keyctl, in a
# session keyring of its own that holds .nvme while it runs: root, which
# owns the keys of .nvme, may only view one it does not hold through its
# session keyring. Its description is the script's first argument, the
# keyring its second (see _nvme_keyring_id); the key comes on standard
# input in base64 (PVE's run_command takes an input that starts with '<&'
# for a file descriptor to dup, which a key in bytes can), and gets the
# permissions the kernel gives a 'psk' key (possessor: view, read, search,
# link, setattr; owner: view), set here whatever a kernel's default. The
# script prints the new key's serial, in decimal.
my $TLS_ADD_SCRIPT = 'keyctl link "$2" @s >/dev/null'
    . ' && s=$(base64 -d | keyctl padd psk "$1" "$2")'
    . ' && keyctl setperm "$s" 0x3b010000 && echo "$s"';

# What revokes the key of the serial given as its first argument (decimal),
# with keyctl, holding the keyring given as its second (.nvme) as
# $TLS_ADD_SCRIPT does: revoking takes it. A revoke run alone from a shell
# or a daemon whose session keyring does not hold .nvme fails with
# 'Permission denied', as nvme-cli's did on a lab once nothing had linked
# it there since a reboot.
my $TLS_REVOKE_SCRIPT = 'keyctl link "$2" @s >/dev/null && keyctl revoke "$1"';

# The .nvme keyring for keyctl: its serial (decimal), from /proc/keys, the
# keyring of that name root owns (no process can make a keyring whose name
# begins with '.'), listed as '.nvme: <keys it holds>' or, as after a boot,
# '.nvme: empty'; else '%:.nvme', keyctl's lookup by name. That lookup
# reads /proc/keys with libkeyutils, which crashes on a line longer than
# 1024 bytes, as any local user can make one (a key of theirs with a long
# description that others may view).
sub _nvme_keyring_id {
    my $keys = eval { PVE::Tools::file_get_contents($PROC_KEYS) } // '';
    for my $line (split(/\n/, $keys)) {
        my ($id, $flags, $uid, $type, $desc) = (split(' ', $line, 9))[0, 1, 5, 7, 8];
        next if ($type // '') ne 'keyring' || ($uid // '') ne '0';
        next if ($flags // '') =~ /[RDNi]/ || ($desc // '') !~ /\A\.nvme(?:: (?:\d+|empty))?\z/;
        # untainted by capture for the daemons running under -T
        my ($hex) = $id =~ m{\A([0-9a-fA-F]{1,8})\z} or next;
        return hex($hex);
    }

    return '%:.nvme';
}

# Add TLS PSK $key under description $desc to the .nvme keyring (see
# $TLS_ADD_SCRIPT). Returns the new key's serial in hex, as /proc/keys shows
# it (8 digits); dies with what failed, never the key. A key of the same
# description in .nvme is replaced there.
sub _tls_add_key {
    my ($desc, $key) = @_;

    my ($serial, @err);
    my $ring = _nvme_keyring_id();
    eval {
        run_command(
            ['keyctl', 'session', '-', 'sh', '-c', $TLS_ADD_SCRIPT, 'sh', $desc, $ring],
            input   => MIME::Base64::encode_base64($key, ''),
            outfunc => sub { $serial = $1 if $_[0] =~ /\A\s*([0-9]+)\s*\z/ },
            errfunc => sub { push @err, shift; shift @err if @err > 3 },
            timeout => 10,
        );
    };
    if (my $err = $@) {
        _die_if_interrupt($err);
        chomp $err;
        die join('; ', $err, @err) . "\n";
    }
    die "keyctl did not tell the serial of the key it added\n" if !defined($serial);

    return sprintf('%08x', $serial);
}

# Load the TLS PSK of configured PSK $k for host NQN $h and subsystem NQN
# $s into the .nvme keyring (see _tls_psk_derive), unless it is there: then
# 'present'. A version-1 key of another PSK for them is left alone, as the
# one this node's connections were made with and that its host entry on
# ONTAP holds while a PSK change is applied node by node: 'other'. A key
# that libnvme before its 2025 fix derived from this very PSK (nvme-cli
# 2.13 loaded it for releases before 1.4-6), which ONTAP refuses, is
# replaced: the new key is loaded and that one revoked. With $replace (the
# host entry was just added on ONTAP with this PSK), the key is loaded and
# every other version-1 key for them revoked. The keys revoked are those
# listed before the new one was added, never one added meanwhile, and only
# once the new key is listed under its identity (see _tls_revoke_keys).
# Returns 'present', 'other' or 'loaded'; dies with what failed, never the
# key.
sub _tls_load_key {
    my ($storeid, $h, $s, $k, $replace) = @_;

    my ($desc, $key) = _tls_psk_derive($k, $h, $s, 0);
    my @keys = _tls_v1_keys($h, $s);
    my @stale;
    if ($replace) {
        # one of this very description is replaced by the add
        @stale = grep { $_->[1] ne $desc } @keys;
    }
    else {
        return 'present' if grep { $_->[1] eq $desc } @keys;
        my ($compat) = _tls_psk_derive($k, $h, $s, 1);
        return 'other' if grep { $_->[1] ne $compat } @keys;
        @stale = @keys;
    }
    my $new_id = _tls_add_key($desc, $key);
    if (@stale) {
        my $new = grep { hex($_->[0]) == hex($new_id) && $_->[1] eq $desc } _tls_v1_keys($h, $s);
        _tls_revoke_keys($storeid, [grep { hex($_->[0]) != hex($new_id) } @stale]) if $new;
    }

    return 'loaded';
}

# The usable NVMe TLS PSKs of identity version 1 (see _tls_psk_derive) in
# the kernel keyring for host NQN $hostnqn (any host without it) and
# subsystem NQN $subsysnqn (any subsystem without it), as [id, description].
# /proc/keys shows a PSK by its identity, 'NVMe<version>R<hash> <hostnqn>
# <subsysnqn>[ <digest>]: <length>', the digest only for version 1. A key
# revoked, dead, negative, invalidated or expired stays listed until the
# kernel collects it, and counts for nothing; so does a version-0 key, which
# ONTAP is not expected to accept. Only keys root owns count: root reads in
# /proc/keys every key whose owner lets others view it, and any local user
# can add a 'psk' key with such a description to a keyring of their own,
# which the kernel's TLS lookup in .nvme never finds, and which root must
# not revoke. Only CAP_SYS_ADMIN can give a key to uid 0; the file does not
# say which keyring a key is in.
sub _tls_v1_keys {
    my ($hostnqn, $subsysnqn) = @_;

    my $keys = eval { PVE::Tools::file_get_contents($PROC_KEYS) } // '';
    my $h = defined($hostnqn) ? qr/\Q$hostnqn\E/ : qr/\S+/;
    my $s = defined($subsysnqn) ? qr/\Q$subsysnqn\E/ : qr/\S+/;
    my $want = qr/\ANVMe1R\d\d $h $s \S/;
    my @found;
    for my $line (split(/\n/, $keys)) {
        # id, flags, usage, timeout, permissions, uid, gid, type, description
        my ($id, $flags, $timeout, $uid, $type, $desc) =
            (split(' ', $line, 9))[0, 1, 3, 5, 7, 8];
        next if ($type // '') ne 'psk' || ($desc // '') !~ $want;
        next if ($uid // '') ne '0';
        next if ($flags // '') =~ /[RDNi]/ || ($timeout // '') eq 'expd';
        $desc =~ s/: \d+\z//;
        push @found, [lc($id), $desc];
    }

    return @found;
}

# The key a TLS connect to subsystem NQN $nqn names (nvme-cli's --tls-key,
# as '0x' and the serial's hex: strtol reads a bare one with its leading 0
# as octal, and nothing would be named), or undef. Without one, the kernel
# takes the first key in .nvme whose description starts with
# 'NVMe1R<hash> <hostnqn> <nqn>', SHA-384 before SHA-256: a PSK for another
# subsystem whose NQN begins with $nqn, as ONTAP's do when a subsystem's
# name begins with another's ('...:subsystem.pve2' for '...:subsystem.pve'),
# could be taken, while the TLS pre-flight found this one's; so could a key
# an earlier release had nvme-cli derive from the configured PSK $psk,
# which ONTAP refuses, next to the right one (its revoke failed, see
# _tls_load_key). The key is the usable version-1 PSK root holds for this
# node's host NQN and $nqn (see _tls_v1_keys) whose description is the
# identity of $psk (see _tls_psk_derive). Without one, the key of a PSK
# that is not the configured one may be the one ONTAP's host entry holds
# (see _nvme_tls_keyring_insert): then it is the kernel's, in its order of
# hashes, the only one of the first hash that has any. With several of one
# hash (keys loaded by hand), which one ONTAP takes cannot be told, and none
# is named. A controller keeps the key it was connected with for its
# reconnects: one revoked after a new PSK was loaded (see _tls_load_key)
# fails them until the controller is gone, after its ctrl_loss_tmo, and
# connected again.
sub _tls_pinned_key {
    my ($nqn, $psk) = @_;

    return undef if !defined($nqn);
    my $hostnqn = eval { _get_host_nqn() } // return undef;
    my @keys = _tls_v1_keys($hostnqn, $nqn);
    my $k = _untaint_nvme_key($psk);
    if (defined($k) && $hostnqn =~ m{\A[A-Za-z0-9:._-]+\z}) {
        my ($desc) = eval { _tls_psk_derive($k, $hostnqn, $nqn, 0) };
        my ($ours) = grep { defined($desc) && $_->[1] eq $desc } @keys;
        # untainted by capture for the daemons running under -T
        my ($id) = ($ours ? $ours->[0] : '') =~ m{\A([0-9a-f]{1,8})\z};
        return "0x$id" if defined($id);
    }
    for my $hash (qw(02 01)) {
        my @of = grep { $_->[1] =~ /\ANVMe1R$hash / } @keys;
        next if !@of;
        return undef if @of > 1;
        # untainted by capture for the daemons running under -T
        my ($id) = $of[0][0] =~ m{\A([0-9a-f]{1,8})\z} or return undef;
        return "0x$id";
    }

    return undef;
}

# Does the kernel keyring hold a usable NVMe TLS PSK of identity version 1
# for host NQN $hostnqn and subsystem NQN $subsysnqn (any subsystem without
# it)? See _tls_v1_keys.
sub _tls_key_loaded {
    my ($hostnqn, $subsysnqn) = @_;

    return _tls_v1_keys($hostnqn, $subsysnqn) ? 1 : 0;
}

# Revoke keys @$keys of the .nvme keyring ([serial in hex, description], as
# _tls_v1_keys lists them), each by its serial (see $TLS_REVOKE_SCRIPT): the
# exact key, never another whose description begins alike. A failure is
# warned about, with the command that revokes the key by hand, unless the
# key is no longer listed as usable (another process revoked it meanwhile).
sub _tls_revoke_keys {
    my ($storeid, $keys) = @_;

    my $ring = _nvme_keyring_id();
    for my $key (@$keys) {
        # untainted by capture for the daemons running under -T
        my ($id) = $key->[0] =~ m{\A([0-9a-f]{1,8})\z} or next;
        my $serial = hex($id);
        my @err;
        eval {
            run_command(
                ['keyctl', 'session', '-', 'sh', '-c', $TLS_REVOKE_SCRIPT, 'sh', $serial, $ring],
                outfunc => sub { },
                errfunc => sub { push @err, shift; shift @err if @err > 3 },
                timeout => 10,
            );
        };
        my $err = $@ or next;
        _die_if_interrupt($err);
        # read before _tls_v1_keys, whose eval clears $@
        chomp(my $why = "$err");
        next if !grep { hex($_->[0]) == $serial } _tls_v1_keys(undef, undef);
        warn "storage '$storeid': cannot revoke an older NVMe/TCP-TLS PSK of this node from the"
            . " kernel keyring, key 0x$id ($key->[1]): " . _redact(join('; ', $why, @err))
            . ". TLS connections may still use it: revoke it by hand (package keyutils): keyctl"
            . " session - sh -c 'keyctl link $ring \@s && keyctl revoke $serial'\n";
    }
}

# Load the storage's NVMe/TCP-TLS PSK into the kernel keyring of this node,
# for its host NQN $hostnqn and the subsystem's NQN $subsysnqn, so that the
# TLS handshake (tlshd) finds it (see _tls_load_key): when the keyring has
# none of identity version 1 for them (it does not survive a reboot), or
# only the one an earlier release had nvme-cli load from this PSK, which
# ONTAP refuses, or when $replace (the host entry was just added on ONTAP
# with this PSK; the older keys for them are revoked then). A key of
# another PSK is left alone otherwise: it is the one this node's
# connections were made with, and the one its host entry on ONTAP has,
# which keeps the PSK it was added with when the storage's is changed.
# Needs keyutils and a kernel with TLS support. A failure is warned about
# with what failed (redacted), at most hourly per storage on the node, and
# fails the TLS pre-flight of the activation.
sub _nvme_tls_keyring_insert {
    my ($storeid, $subsysnqn, $hostnqn, $psk, $replace) = @_;
    return if !$subsysnqn || !$hostnqn || !$psk;

    # untainted by capture for the daemons running under -T
    my ($s) = $subsysnqn =~ m{\A([A-Za-z0-9:._-]+)\z};
    my ($h) = $hostnqn =~ m{\A([A-Za-z0-9:._-]+)\z};
    return if !$s || !$h;

    my $k = _untaint_nvme_key($psk);
    my $err = 'invalid NVMe/TCP-TLS PSK format';
    if ($k) {
        eval { _tls_load_key($storeid, $h, $s, $k, $replace) };
        return if !$@;
        # an abort ends here in PVE's words
        _die_if_interrupt($@);
        ($err = "$@") =~ s/\s+\z//;
    }
    return if !_stamp_due($storeid, 'tls-key', 3600);

    warn "storage '$storeid': cannot load the NVMe/TCP-TLS PSK into the kernel keyring: "
        . _redact($err) . ". Load it by hand with '" . _tls_load_cmd($storeid, $s) . "'"
        . " (keyutils and a kernel with NVMe/TCP-TLS support needed)\n";
}

# The command that loads storage $storeid's PSK by hand for subsystem NQN
# $nqn (see tls_key_cli)
sub _tls_load_cmd {
    my ($storeid, $nqn) = @_;

    return "ontapnvme-tls-key $storeid $nqn";
}

# ontapnvme-tls-key <storage> <subsystem NQN>: load storage $storeid's
# NVMe/TCP-TLS PSK into this node's .nvme keyring for its host NQN and
# subsystem NQN $nqn (see _tls_load_key), what the activation does once it
# knows that NQN from the management API: by hand, while the API does not
# answer (at boot, before the storage network is up). Says what it did,
# never the key, nor an argument given in the place of another that looks
# like one (see _redact). Returns the exit code: 0 when the key is loaded,
# 3 when a key of another PSK keeps it out.
sub tls_key_cli {
    my ($storeid, $nqn) = @_;

    die "'" . _redact($storeid // '') . "' is not a storage ID\n"
        if ($storeid // '') !~ m{\A[a-z][a-z0-9\-_.]*[a-z0-9]\z}i;
    my $cfg = PVE::Storage::config();
    my $scfg = PVE::Storage::storage_config($cfg, $storeid);
    die "storage '$storeid' is not an ontapnvme storage\n"
        if ($scfg->{type} // '') ne 'ontapnvme';
    die "storage '$storeid' does not use NVMe/TCP-TLS (nvme_tls is not set)\n"
        if !$scfg->{nvme_tls};
    my $k = _untaint_nvme_key(_nvme_auth($storeid)->{tls_psk})
        // die "storage '$storeid' has no NVMe/TCP-TLS PSK (nvme_tls_psk)\n";
    my ($s) = ($nqn // '') =~ m{\A(nqn\.[A-Za-z0-9:._-]+)\z}
        or die "'" . _redact($nqn // '') . "' is not a subsystem NQN\n";
    my ($h) = _get_host_nqn() =~ m{\A([A-Za-z0-9:._-]+)\z}
        or die "this node's host NQN cannot be used\n";

    my ($desc) = _tls_psk_derive($k, $h, $s, 0);
    my $res = _tls_load_key($storeid, $h, $s, $k, 0);
    my ($key) = grep { $_->[1] eq $desc } _tls_v1_keys($h, $s);
    if ($res eq 'other') {
        print "not loaded: the keyring holds a key of another PSK for this node and"
            . " subsystem, which its connections may be using; revoke it first if the"
            . " host entry on ONTAP has the storage's PSK now\n";
        print "  $_->[1] (0x$_->[0])\n" for _tls_v1_keys($h, $s);
        return 3;
    }
    print(($res eq 'present' ? 'already loaded' : 'loaded') . ": key 0x"
        . ($key ? $key->[0] : '?') . ", identity $desc\n");

    return 0;
}

# Hard pre-flight for NVMe/TCP-TLS: a missing tlshd or an absent PSK in the
# kernel keyring does not fail `nvme connect` - it makes the TLS handshake
# (and the VM I/O behind it) hang with no visible cause. Fail activation
# loudly instead. The PSK must be one for this node's host NQN and the
# subsystem's NQN $nqn, when known. With $no_psk (nvme_tls without
# nvme_tls_psk, which connects without TLS, see _connect_opts) the check is
# the one releases before 1.4 made, so that such a storage keeps the outcome
# it had: tlshd running and any NVMe PSK listed in /proc/keys, whatever its
# identity version, host, subsystem or owner. They told the operator to load
# one with 'nvme gen-tls-key --insert', which makes a version-0 key; as its
# connections never use TLS, the stricter check would fail an activation
# they let through and protect nothing. A failed check says that the PSK is
# missing from the configuration: loading one by hand would not make the
# connections use TLS. With the subsystem's NQN unknown (no activation check
# since the management API last answered: at boot, before the storage
# network is up), a failed check names the subsystem of $scfg and how to
# learn its NQN, which the key is for, rather than a placeholder for it.
sub _nvme_tls_preflight {
    my ($storeid, $nqn, $no_psk, $scfg) = @_;

    my $no_psk_err = "storage '$storeid': nvme_tls is set but nvme_tls_psk is not: connections"
        . " use TLS only with a configured PSK, which the host entry of each node on ONTAP"
        . " then gets too. Set nvme_tls_psk ('nvme gen-tls-key' makes one), or delete nvme_tls"
        . " to connect without TLS\n";

    # not with noerr, which has PVE's run_command keep an abort of the task
    # to itself: a non-zero exit dies as any other failure
    my $rc = eval {
        run_command(
            ['systemctl', 'is-active', '--quiet', 'tlshd'],
            outfunc => sub { },
            errfunc => sub { },
            timeout => 5,
        );
    };
    if (my $err = $@) {
        _die_if_interrupt($err);
        $rc = undef;
    }
    if (!defined($rc) || $rc != 0) {
        die $no_psk_err if $no_psk;
        die "storage '$storeid': nvme_tls is enabled but the tlshd handshake"
            . " daemon is not running on this node - NVMe/TCP-TLS connections"
            . " would hang. Install/enable ktls-utils (tlshd) or disable"
            . " nvme_tls.\n";
    }

    # the check of releases before 1.4, see above
    if ($no_psk) {
        my $keys = eval { PVE::Tools::file_get_contents($PROC_KEYS) } // '';
        return if $keys =~ /\bpsk\b[^\n]*NVMe/;
        die $no_psk_err;
    }

    # the PSK may have been inserted by us (_nvme_tls_keyring_insert) or
    # manually; either way it must be present or connections hang
    my $hostnqn = eval { _get_host_nqn() };
    if (!defined($hostnqn)) {
        return if _tls_v1_keys(undef, undef);
        $hostnqn = '<host NQN>';
    }
    return if _tls_key_loaded($hostnqn, $nqn);
    if (!defined($nqn)) {
        my $name = ($scfg // {})->{subsystem};
        my $svm = ($scfg // {})->{vserver} // '<svm>';
        my $which = defined($name)
            ? "subsystem '$name', which the API tells ('vserver nvme subsystem show -vserver"
                . " $svm -subsystem $name -fields target-nqn' on ONTAP)"
            : "the storage's subsystem, which the API tells";
        my $sub = defined($name) ? "<NQN of subsystem $name>" : '<subsystem NQN>';
        die "storage '$storeid': nvme_tls is enabled but the kernel keyring holds no NVMe TLS PSK"
            . " of identity version 1 for this node ($hostnqn) - connections would hang. The"
            . " activation loads the configured key once the ONTAP management API answers: the"
            . " key is for the NQN of $which. To load it by hand before that: '"
            . _tls_load_cmd($storeid, $sub) . "'.\n";
    }
    die "storage '$storeid': nvme_tls is enabled but the kernel keyring holds no NVMe TLS PSK"
        . " of identity version 1 for this node ($hostnqn) and subsystem $nqn - connections"
        . " would hang. Check the keyring warning in the log, or load the configured key by"
        . " hand with '" . _tls_load_cmd($storeid, $nqn) . "'.\n";
}

# What keeps host entry $host from carrying the auth this storage wants, or
# undef: a DH-HMAC-CHAP secret (with $want_ctrl, the controller secret too)
# or a TLS PSK it lacks, or that ONTAP does not report. A field ONTAP leaves
# out is unknown, never "none".
sub _host_auth_problem {
    my ($host, $want_chap, $want_tls, $want_ctrl) = @_;

    my (@lacks, @unknown);
    my $have = sub {
        my ($obj, $field) = @_;
        return undef if $host->{auth_unknown} || ref($host->{$obj}) ne 'HASH';
        return $host->{$obj}{$field};
    };
    if ($want_chap) {
        my $mode = $have->('dh_hmac_chap', 'mode');
        push @unknown, 'DH-HMAC-CHAP secret' if !defined($mode);
        push @lacks, 'DH-HMAC-CHAP secret' if defined($mode) && $mode eq 'none';
        # an entry with the host secret alone cannot answer the challenge of
        # a connect with the controller secret: this node's would be refused
        push @lacks, 'DH-HMAC-CHAP controller secret'
            if $want_ctrl && defined($mode) && $mode eq 'unidirectional';
    }
    if ($want_tls) {
        my $type = $have->('tls', 'key_type');
        push @unknown, 'TLS PSK' if !defined($type);
        push @lacks, 'TLS PSK' if defined($type) && $type ne 'configured';
    }

    return 'lacks the ' . join(' and the ', @lacks) . ' the storage configures' if @lacks;
    return 'may lack the ' . join(' and the ', @unknown) . ' the storage configures'
        . (@unknown > 1
            ? ' (ONTAP does not report them; older ONTAP releases lack the fields)'
            : ' (ONTAP does not report it; older ONTAP releases lack the field)')
        if @unknown;

    return undef;
}

# The warning for a host entry whose auth is not the storage's, at most
# hourly per storage, problem and process: the per-node way to apply the
# storage's settings, which the plugin leaves to the operator (see
# _ensure_subsystem_and_host). Muted per storage alone, a controller secret
# configured within the hour of a warning about the host secret went unsaid
# by pvestatd.
sub _warn_host_auth {
    my ($scfg, $storeid, $subsys, $nqn, $problem) = @_;

    my $key = $storeid // '';
    my $now = time();
    my $warned = $HOST_AUTH_WARNED{$key} //= {};
    return if $now - ($warned->{$problem} // 0) < 3600;
    $warned->{$problem} = $now;

    my $name = $subsys->{name} // $scfg->{subsystem};
    warn "storage '$key': the host entry of this node ($nqn) on subsystem '$name' $problem."
        . " Host entries are not re-created automatically: removing one cuts the node off"
        . " every namespace of the subsystem. To give this node the storage's settings, "
        . _host_entry_remedy($scfg, $name, $subsys->{target_nqn}, $nqn) . "\n";
}

# How to give a node's host entry on subsystem $name (NQN $target, when
# known) the storage's settings, for host NQN $nqn (by default a
# placeholder): the plugin never re-creates an entry by itself. The entry
# goes before the connections: disconnected first, a node reconnects within
# seconds with the TLS PSK still in its keyring, which the old entry
# accepts, and the activation check that found that entry is then trusted
# for up to $ACTIVATE_VERIFY_TTL seconds after it is gone. A connect refused
# for want of the entry forgets the check (see _nvme_connect_portal).
sub _host_entry_remedy {
    my ($scfg, $name, $target, $nqn) = @_;

    $target //= "<NQN of subsystem $name>";
    $nqn //= '<its host NQN>';

    return "one node at a time: migrate its VMs away, remove its entry on ONTAP ('vserver nvme"
        . " subsystem host remove -vserver $scfg->{vserver} -subsystem $name -host-nqn $nqn'),"
        . " right after that run 'nvme disconnect -n $target' on it, then run 'pvesm status'"
        . " on it until its paths are back (the first connect is refused): activation adds"
        . " the entry back with the configured settings and reconnects";
}

# Make sure the storage's subsystem exists and this node's host NQN is
# registered on it, with the configured DH-HMAC-CHAP secrets and TLS PSK when
# the entry is added. Additive only: an existing host entry is never removed
# or re-created. This runs at every activation, that is on every pvestatd
# poll and VM start of every node, and removing a host entry cuts that node
# off every namespace of the subsystem until it is back: a refused re-add
# left all nodes cut off after one 'pvesm set', and storages sharing a
# subsystem with different settings re-registered the entry on every poll.
# ONTAP sets a host entry's secrets when it is created, so an entry whose
# auth is not the storage's only gets a warning naming the per-node remedy
# (_warn_host_auth). Returns the subsystem (undef when it could not be
# created) and whether the host entry is known to match the storage. Its
# requests share the activation budget ($ACTIVATE_BUDGET seconds from now,
# or up to $end).
sub _ensure_subsystem_and_host {
    my ($api, $scfg, $storeid, $end) = @_;

    $end //= time() + $ACTIVATE_BUDGET;
    my $get = sub { return _activation_get($api, $end, @_) };
    # a write is only started within the budget; ONTAP's answer to it may
    # come late, so the read-back that follows always gets one GET's time
    my $write = sub {
        my ($code) = @_;
        _activation_left($end);
        my @res = $code->();
        my $min = time() + $ACTIVATE_GET_TIMEOUT;
        $end = $min if $end < $min;
        return @res;
    };

    my $name = $scfg->{subsystem};
    my $subsys = $get->(sub { $api->get_subsystem($name) });
    if (!$subsys) {
        eval { $write->(sub { $api->create_subsystem($name, 'linux') }) };
        if (my $err = $@) {
            die $err if _lock_alarm($err) || PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
            warn "failed to create subsystem: $err\n";
        }
        $subsys = $get->(sub { $api->get_subsystem($name) });
    }
    return (undef, 0) if !$subsys;

    my $auth = _nvme_auth($storeid);
    my $nqn = _get_host_nqn();
    my $want_chap = $auth->{dhchap_secret} ? 1 : 0;
    my $want_ctrl = _mutual_auth($auth);
    # the rule of the connect options (_connect_opts): a PSK is only used
    # with nvme_tls
    my $want_tls = ($scfg->{nvme_tls} && $auth->{tls_psk}) ? 1 : 0;

    my $host = $get->(sub {
        $api->get_subsystem_host(
            $subsys->{uuid}, $nqn, chap => $want_chap, tls => $want_tls,
        );
    });
    my ($matches, $added) = (1, 0);
    if (!$host) {
        $added = 1;
        $write->(sub {
            $api->add_host_to_subsystem(
                $subsys->{uuid}, $nqn,
                {
                    dhchap_secret => $auth->{dhchap_secret},
                    dhchap_ctrl   => $auth->{dhchap_ctrl},
                    tls_psk       => $want_tls ? $auth->{tls_psk} : undef,
                },
            );
        });
    }
    elsif (my $problem = _host_auth_problem($host, $want_chap, $want_tls, $want_ctrl)) {
        $matches = 0;
        _warn_host_auth($scfg, $storeid, $subsys, $nqn, $problem);
    }

    _nvme_tls_keyring_insert($storeid, $subsys->{target_nqn}, $nqn, $auth->{tls_psk}, $added)
        if $want_tls;

    return ($subsys, $matches);
}

# Seconds left of the activation budget ending at $end; dies once it is spent.
sub _activation_left {
    my ($end) = @_;

    my $left = $end - time();
    die "ONTAP time budget exhausted: ONTAP took longer to answer than the"
        . " ${ACTIVATE_BUDGET}s activation allows\n"
        if $left < 1;

    return $left;
}

# Run $code, which only reads from ONTAP, within the activation budget
# ending at $end: each GET waits at most $ACTIVATE_GET_TIMEOUT seconds for
# ONTAP, and none is sent once the budget is spent.
sub _activation_get {
    my ($api, $end, $code) = @_;

    my $left = _activation_left($end);

    return $api->with_deadline(
        $left,
        sub { $api->with_timeout($ACTIVATE_GET_TIMEOUT, $code) },
    );
}

# -- activation check cache --------------------------------------------

# The inputs of a check of the subsystem and of this node's host entry, as
# one digest: the storage, ONTAP endpoint and SVM, subsystem, this node's host
# NQN, nvme_tls and the NVMe secrets (hashed). A 'pvesm set' of any of them on
# another node changes it by itself: the update hooks only reach the process
# they run in.
sub _activation_digest {
    my ($scfg, $storeid, $hostnqn) = @_;

    my $sha = sub {
        my ($s) = @_;
        utf8::encode($s) if utf8::is_utf8($s); # it digests bytes
        return Digest::SHA::sha256_hex($s);
    };
    my $auth = _nvme_auth($storeid);
    my $secrets = join("\0", map { $_ // '' } @{$auth}{qw(dhchap_secret dhchap_ctrl tls_psk)});

    return $sha->(join("\0",
        'v1', $storeid, (map { $scfg->{$_} // '' } qw(mgmt_ip vserver subsystem)),
        $hostnqn, $scfg->{nvme_tls} ? 1 : 0, $sha->($secrets),
    ));
}

# Stamp file of storage $storeid, or undef for an id that cannot name one.
# Built from the capture of PVE's rule for storage IDs (as _secret_file), so
# it cannot leave the directory and is untainted for the daemons running
# under -T.
sub _activation_stamp {
    my ($storeid) = @_;

    my ($id) = ($storeid // '') =~ m{\A([a-z][a-z0-9\-_.]*[a-z0-9])\z}i;

    return defined($id) ? "$ACTIVATE_RUN_DIR/$id" : undef;
}

# The check of storage $storeid recorded in its stamp: { digest, time,
# target_nqn }, or undef when there is none or it cannot be read.
sub _read_activation_stamp {
    my ($storeid) = @_;

    my $file = _activation_stamp($storeid) // return undef;
    my $line = eval { file_read_firstline($file) } // return undef;
    my ($digest, $time, $nqn) = $line =~ m{\A([0-9a-f]{64}) ([0-9]{1,12}) (\S+)\z}
        or return undef;

    return { digest => $digest, time => $time, target_nqn => $nqn eq '-' ? undef : $nqn };
}

# Was the subsystem and host entry check with inputs $digest done less than
# $ACTIVATE_VERIFY_TTL seconds ago, by this process or another one of the
# node?
sub _activation_verified {
    my ($storeid, $digest) = @_;

    my $now = time();
    my $fresh = sub {
        my ($e) = @_;
        return $e && $e->{digest} eq $digest && $e->{time} <= $now
            && $now - $e->{time} < $ACTIVATE_VERIFY_TTL;
    };
    return 1 if $fresh->($ACTIVATE_VERIFIED{$storeid});

    my $stamp = _read_activation_stamp($storeid);
    return 0 if !$fresh->($stamp);
    $ACTIVATE_VERIFIED{$storeid} = $stamp;

    return 1;
}

# Record a check of storage $storeid that found everything as configured,
# for this process and, through the stamp, for the others of the node.
sub _save_activation {
    my ($scfg, $storeid, $digest, $target_nqn) = @_;

    my $now = time();
    my ($nqn) = ($target_nqn // '') =~ m{\A([A-Za-z0-9:._-]+)\z};
    $ACTIVATE_VERIFIED{$storeid} = { digest => $digest, time => $now, target_nqn => $nqn };

    my $file = _activation_stamp($storeid) // return;
    eval {
        mkdir($ACTIVATE_RUN_DIR, 0700) if !-d $ACTIVATE_RUN_DIR;
        PVE::Tools::file_set_contents($file, "$digest $now " . ($nqn // '-') . "\n", 0600);
    };
    # without the stamp, the node's other processes check ONTAP themselves
    _debug($scfg, 1, "cannot record the activation check in $file: $@") if $@;
}

# Forget the activation check of storage $storeid, in this process and for
# the node: its settings changed, or connecting failed.
sub _forget_activation {
    my ($storeid) = @_;

    return if !defined($storeid);
    delete $ACTIVATE_VERIFIED{$storeid};
    my $file = _activation_stamp($storeid) // return;
    unlink($file);
}

# Check (or create) the subsystem and this node's host entry, unless that
# was done with the same settings less than $ACTIVATE_VERIFY_TTL seconds ago
# by any process of this node: pvestatd's polls and the VM starts in between
# then ask ONTAP nothing here. Only a check that found everything as
# configured is remembered; after a failure, or with a host entry whose auth
# is not the storage's (which the remedy of _warn_host_auth relies on), the
# next activation checks again. A host entry or subsystem removed on ONTAP
# is noticed within the TTL, or by the activation after a failed connect,
# which forgets the check (see _nvme_connect_portal). Returns the subsystem's
# NQN, when known.
sub _verify_activation {
    my ($api, $scfg, $storeid, $end) = @_;

    my $digest = _activation_digest($scfg, $storeid, _get_host_nqn());
    return $ACTIVATE_VERIFIED{$storeid}{target_nqn} if _activation_verified($storeid, $digest);

    my ($subsys, $matches) = _ensure_subsystem_and_host($api, $scfg, $storeid, $end);
    _save_activation($scfg, $storeid, $digest, $subsys->{target_nqn})
        if $subsys && $matches;

    return $subsys ? $subsys->{target_nqn} : undef;
}

# -- node-wide rate limits ---------------------------------------------

# this process's memory of the stamps of _stamp_due, "storeid@task" => time
my %STAMP_SEEN;

# Is periodic task $task of storage $storeid due, its stamp under
# $ACTIVATE_RUN_DIR older than $period seconds? Then it is stamped at once,
# before it runs and whatever its outcome: for $period seconds every other
# process of the node (pvestatd, pvedaemon's workers, the tasks and CLI
# commands of the node) leaves it alone, where a rate limit kept in a
# process's memory held in the long-lived daemons only. A stamp dated more
# than a minute ahead (a clock step) counts as old, and of processes asking
# at the same moment, the one holding the stamp's lock gets the task. Without
# a usable stamp (/run not writable), this process's own memory decides.
sub _stamp_due {
    my ($storeid, $task, $period) = @_;

    # the file name is built from captures: it cannot leave the directory,
    # and is untainted for the daemons running under -T. '@' is in no storage
    # ID, so a stamp never takes the name of another storage's activation
    # stamp.
    my ($id) = ($storeid // '') =~ m{\A([a-z][a-z0-9\-_.]*[a-z0-9])\z}i;
    my ($t) = ($task // '') =~ m{\A([A-Za-z0-9.:_-]+)\z};
    return 0 if !defined($id) || !defined($t);
    my $key = "$id\@$t";

    my $now = time();
    my $old = sub {
        my ($when) = @_;
        return !defined($when) || $when > $now + 60 || $now - $when >= $period;
    };
    return 0 if !$old->($STAMP_SEEN{$key});

    my $file = "$ACTIVATE_RUN_DIR/$key";
    my $claim = sub {
        mkdir($ACTIVATE_RUN_DIR, 0700) if !-d $ACTIVATE_RUN_DIR;
        sysopen(my $fh, $file, O_RDWR | O_CREAT, 0600) or die "cannot open $file: $!\n";
        my $mine = flock($fh, LOCK_EX | LOCK_NB);
        # an empty stamp was created a moment ago and never written
        my ($size, $mtime) = (stat($fh))[7, 9];
        my $last = $size ? $mtime : undef;
        if (!$mine || !$old->($last)) {
            $STAMP_SEEN{$key} = $last // $now;
            return 0;
        }
        truncate($fh, 0) && sysseek($fh, 0, 0) && syswrite($fh, "$now\n")
            or die "cannot write $file: $!\n";
        utime($now, $now, $file) or die "cannot date $file: $!\n";
        return 1;
    };
    my $due = eval { $claim->() } // 1;
    $STAMP_SEEN{$key} = $now if $due;

    return $due;
}

# -- management API outage ---------------------------------------------
# Running VMs only need the NVMe/TCP data path. Starting one (a cold start,
# a migration target, an HA recovery) needs activation, path() and, for a
# cloud-init drive, volume_size_info, which all asked ONTAP's management API:
# with it down, no VM could start although every node was still connected.
# A node with a live connection to the storage's subsystem now keeps the
# storage online for VMs while the API does not answer, finding devices and
# their sizes from what ONTAP reports in-band. Whatever needs the API
# (creating, removing or resizing disks, snapshots, free space) fails
# meanwhile, saying that ONTAP cannot be reached.

sub _mark_api_down {
    my ($scfg, $storeid) = @_;

    return if !defined($storeid);
    $API_DOWN{$storeid} = { time => time(), mgmt_ip => $scfg->{mgmt_ip} // '' };
}

# Did the management API of storage $storeid fail to answer in this process
# less than $API_DOWN_SECS seconds ago?
sub _api_down {
    my ($scfg, $storeid) = @_;

    my $m = defined($storeid) ? $API_DOWN{$storeid} : undef;
    return 0 if !$m || $m->{mgmt_ip} ne ($scfg->{mgmt_ip} // '');
    my $age = time() - $m->{time};

    return ($age >= 0 && $age < $API_DOWN_SECS) ? 1 : 0;
}

# Did the management API take a request and then not answer in time (a read
# timeout), where it could have been reached?
sub _answer_timed_out {
    my ($err) = @_;

    return (PVE::Storage::OntapNvmeTcp::Api::is_unreachable_error($err)
        && "$err" =~ /: read timeout\b/) ? 1 : 0;
}

# Did ONTAP fail to give a usable answer (no connection, a timeout, a spent
# time budget, a server error, too busy to take the request: 429), rather
# than refuse the request (the account, its role, a missing object)? Only the
# former falls back on this node's NVMe connections: a refusal is a problem
# to fix, and is reported.
sub _ontap_unavailable {
    my ($err) = @_;

    # an abort of the task (see the client's interrupt_words) is no outage:
    # it ends what was under way
    return 0 if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);

    my $status = PVE::Storage::OntapNvmeTcp::Api::error_http_status($err);
    return ($status >= 500 || $status == 429) ? 1 : 0 if defined($status);

    return (PVE::Storage::OntapNvmeTcp::Api::is_unreachable_error($err)
        || PVE::Storage::OntapNvmeTcp::Api::is_budget_error($err)) ? 1 : 0;
}

# An abort of the task (see the client's interrupt_words) caught from a
# command ends what was under way, in PVE's own words alone: never with the
# command line, which may hold a secret.
sub _die_if_interrupt {
    my ($err) = @_;

    my $words = PVE::Storage::OntapNvmeTcp::Api::interrupt_words($err);
    die "$words\n" if defined($words);
}

# The subsystem NQN the last successful check of storage $storeid recorded
# with its current settings (see _verify_activation), however old, or undef.
sub _known_target_nqn {
    my ($scfg, $storeid) = @_;

    return undef if !defined($storeid);
    my $digest = eval { _activation_digest($scfg, $storeid, _get_host_nqn()) }
        // return undef;
    for my $e ($ACTIVATE_VERIFIED{$storeid}, _read_activation_stamp($storeid)) {
        return $e->{target_nqn} if $e && $e->{digest} eq $digest && $e->{target_nqn};
    }

    return undef;
}

# This node's NVMe/TCP controllers, from sysfs (no REST, no nvme-cli, no
# device I/O): each { name (nvmeN), nqn (of its subsystem), state, traddr
# ('' when its address cannot be read) }.
sub _tcp_ctrls {
    my @ctrls;
    for my $dir (glob("$SYSFS/class/nvme/nvme*")) {
        my ($ctrl) = $dir =~ m{/(nvme[0-9]+)\z} or next;
        my $attr = sub {
            my $v = eval { file_read_firstline("$SYSFS/class/nvme/$ctrl/$_[0]") } // '';
            $v =~ s/\s+\z//;
            return $v;
        };
        next if $attr->('transport') ne 'tcp';
        # e.g. traddr=10.1.0.1,trsvcid=4420,src_addr=10.1.0.50
        my ($traddr) = $attr->('address') =~ m{(?:\A|,)traddr=([^,\s]+)};
        push @ctrls, {
            name => $ctrl, nqn => $attr->('subsysnqn'), state => $attr->('state'),
            traddr => $traddr // '',
        };
    }

    return @ctrls;
}

# This node's NVMe/TCP controllers (see _tcp_ctrls) of the storage's
# subsystem: of subsystem NQN $nqn or, without it, of any NQN ending with
# ':subsystem.<subsystem>', as ONTAP names its subsystems' NQNs. The latter
# can also be a namesake subsystem on another SVM or cluster.
sub _subsys_ctrls {
    my ($scfg, $nqn) = @_;

    my $subsys = $scfg->{subsystem} // return ();

    return grep {
        defined($nqn) ? $_->{nqn} eq $nqn : $_->{nqn} =~ m{:subsystem\.\Q$subsys\E\z}
    } _tcp_ctrls();
}

# The subsystem NQNs of this node's live NVMe/TCP controllers that are the
# storage's subsystem (see _subsys_ctrls), with the NQN a check of the
# storage recorded, if any. Callers that pick a device require a single one.
sub _live_subsys_nqns {
    my ($scfg, $storeid) = @_;

    my %nqns = map { $_->{nqn} => 1 }
        grep { $_->{state} eq 'live' } _subsys_ctrls($scfg, _known_target_nqn($scfg, $storeid));
    my @nqns = sort keys %nqns;

    return @nqns; # their number in scalar context
}

# subsystem NQN of namespace device <name>: its sysfs 'device' is the NVMe
# subsystem (native multipath) or the controller, and both show it
sub _dev_subsysnqn {
    my ($name) = @_;

    my $nqn = eval { file_read_firstline("$SYSFS/class/block/$name/device/subsysnqn") } // '';
    $nqn =~ s/\s+\z//;

    return $nqn;
}

# The subsystem NQN of namespace device $dev (/dev/nvmeXnY) when that is not
# the storage's subsystem (neither ending with ':subsystem.<subsystem>', as
# ONTAP names its subsystems' NQNs, nor the NQN a check recorded), or undef:
# the storage's, or not known. A disk handed off from a storage with another
# subsystem (ontapnvme-move) is seen through that one while still mapped to
# it (a handoff by an earlier release, which did not remap), or after it was
# unmapped from it, a device left behind by a change notification that did
# not arrive (see _stale_dev_check).
sub _foreign_subsysnqn {
    my ($scfg, $storeid, $dev) = @_;

    my ($name) = ($dev // '') =~ m{\A/dev/(nvme[0-9]+n[0-9]+)\z} or return undef;
    my $nqn = _dev_subsysnqn($name);
    my $subsys = $scfg->{subsystem};
    return undef if $nqn eq '' || !defined($subsys) || $nqn =~ m{:subsystem\.\Q$subsys\E\z};
    my $known = _known_target_nqn($scfg, $storeid);

    return (defined($known) && $nqn eq $known) ? undef : $nqn;
}

# Find the device of volume $ontap_name without the management API. ONTAP
# tells each host in-band, for every namespace it maps to it, its SVM and
# path (/vol/<volume>/<namespace>); 'nvme netapp ontapdevices' reads that
# from each ONTAP namespace device of the node. Only an exact match is used,
# as a wrong one would hand a VM another disk:
#  - the SVM is the storage's vserver, the path lies in volume $ontap_name
#    (any namespace name: a clone's may be its parent's);
#  - the device belongs to the storage's subsystem, and that is a single one
#    on this node (see _live_subsys_nqns): two clusters with namesake SVMs
#    and subsystems, both connected, are refused unless a check recorded
#    the NQN;
#  - exactly one namespace (UUID) matches.
# Dies with the reason otherwise. Needs nvme-cli's NetApp plugin.
sub _find_dev_inband {
    my ($scfg, $storeid, $ontap_name) = @_;

    my $fail = sub {
        die "the ONTAP management API does not answer, and volume '$ontap_name' cannot be"
            . " found on this node without it: $_[0]\n";
    };
    my $subsys = $scfg->{subsystem} // '';

    my @nqns = _live_subsys_nqns($scfg, $storeid);
    $fail->("no live NVMe/TCP connection to subsystem '$subsys'") if !@nqns;
    $fail->("live connections to several subsystems named '$subsys' (" . join(', ', @nqns)
        . "), which one is this storage's cannot be told")
        if @nqns > 1;

    my $why;
    my $devices = _ontapdevices($INBAND_TIMEOUT, \$why)
        // $fail->(_ontapdevices_failure($why));

    my %found; # namespace UUID => { dev, path }
    for my $d (@$devices) {
        next if ($d->{Vserver} // '') ne ($scfg->{vserver} // '');
        my $path = $d->{Namespace_Path} // '';
        next if $path !~ m{\A/vol/\Q$ontap_name\E/.+\z};
        my ($name) = ($d->{Device} // '') =~ m{\A/dev/(nvme[0-9]+n[0-9]+)\z} or next;
        next if _dev_subsysnqn($name) ne $nqns[0];
        my $uuid = _normalize_uuid($d->{UUID});
        next if $uuid !~ m{\A[0-9a-f]{32}\z};
        $found{$uuid} //= { dev => "/dev/$name", path => $path };
    }
    $fail->("no namespace of it on SVM '" . ($scfg->{vserver} // '') . "' is visible here")
        if !%found;
    $fail->("several namespaces match (" . join(', ', sort map { $_->{path} } values %found)
        . ")")
        if keys %found > 1;

    my ($uuid) = keys %found;
    $NS_CACHE{"$storeid/$ontap_name"} =
        { uuid => $uuid, name => $found{$uuid}{path}, pid => $$, time => time() }
        if defined($storeid);

    return $found{$uuid}{dev};
}

# -- snapshot helpers (CG with per-volume fallback) --------------------

# Snapshots are restore points only: there is no way to read one (no device,
# no clone). PVE passes a snapshot name to path() and activate_volume only to
# read it (a clone or copy from a snapshot); deactivate_volume does not refuse.
sub _refuse_snapshot_read {
    my ($snapname) = @_;

    die "reading snapshots is not supported by the ONTAP NVMe/TCP plugin\n"
        if defined($snapname) && length($snapname);
}

sub _get_cg_for_vm {
    my ($api, $vmid, $prefix) = @_;

    return $api->get_consistency_group(_cg_name($vmid, $prefix));
}

sub _get_vol_uuid {
    my ($api, $name, $prefix) = @_;

    my $ontap_name = _pve_to_ontap($name, $prefix);

    return $api->get_volume_uuid($ontap_name);
}

# After a snapshot create on an SVM-scoped account, the operation may have
# returned 202 with a job that account cannot poll: confirm the snapshot
# actually exists before reporting success - a backup whose snapshot silently
# does not exist is worse than a failed one. $what names the snapshot,
# $lookup finds it.
sub _verify_snapshot {
    my ($api, $what, $lookup) = @_;

    return if !$api->is_svm_scoped();

    die "$what was accepted by ONTAP but cannot be verified - check it on"
        . " ONTAP before trusting this snapshot\n"
        if !_poll_for(5, 2, $lookup);
}

sub _verify_cg_snapshot {
    my ($api, $cg, $snap_name) = @_;

    _verify_snapshot(
        $api, "CG snapshot '$snap_name'",
        sub { $api->get_cg_snapshot_by_name($cg->{uuid}, $snap_name) },
    );
}

# The snapshot linked clones of a base volume are made from, taken now if the
# volume lacks it: create_base only warns when it cannot take it (templating
# interrupted or failed half-way), and snapshot autodelete may remove it from
# a template without clones. A template does not run, so a snapshot taken now
# holds the data one taken at templating time would have. Taken under the
# template's per-VM lock and checked again after a failed attempt, so clones
# racing for it (from other nodes, or from another storage on the SVM) take
# it once.
sub _ensure_base_snapshot {
    my ($api, $scfg, $base_vmid, $base_uuid, $base_vol) = @_;

    return if $api->get_snapshot_by_name($base_uuid, $BASE_SNAP);

    _cg_lock($scfg, $base_vmid, sub {
        return if $api->get_snapshot_by_name($base_uuid, $BASE_SNAP);

        eval { $api->create_snapshot($base_uuid, $BASE_SNAP, 'PVE base image') };
        if (my $err = $@) {
            # an abort of the task ends the clone, snapshot taken or not
            die $err if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
            die "base volume '$base_vol' has no '$BASE_SNAP' snapshot to clone"
                . " from, and taking it failed: $err"
                if !$api->get_snapshot_by_name($base_uuid, $BASE_SNAP);
        }
        # the clone POST names the snapshot: make sure ONTAP shows it first
        my $seen = _retry_lookup(
            $scfg, "snapshot '$BASE_SNAP' of '$base_vol'", _create_lookup_tries($api),
            sub { $api->get_snapshot_by_name($base_uuid, $BASE_SNAP) },
        );
        die "snapshot '$BASE_SNAP' of base volume '$base_vol' was accepted by"
            . " ONTAP but is not visible - check it on ONTAP\n"
            if !$seen;
        warn "base volume '$base_vol' had no '$BASE_SNAP' snapshot (templating"
            . " was interrupted, or it was deleted): took it for this linked"
            . " clone\n";
    });
}

# Can CG snapshot $snap be restored as a whole? ONTAP's CG restore reverts
# every member volume and deletes all newer snapshots: restoring over a disk
# that was added after the snapshot would silently revert it to an unrelated
# state, so that is refused and the operator must resolve the topology change
# first. Returns undef when the CG can be restored, or why each disk is to be
# restored from its own copy of the snapshot instead (the same-named
# volume-granular snapshot a CG snapshot leaves on every member). ONTAP
# documents those copies as staying valid when the CG's membership changes,
# while the CG's snapshots do not: adding a member makes the older ones
# partial, and removing one makes all of them invalid for a CG restore. So
# the disks are restored one by one (the VM is stopped for a rollback) when
#  - a RAM-state or cloud-init member (one an earlier release added, see
#    _cg_exempt) is not covered: it holds the RAM of a newer snapshot or of
#    none, or an image PVE writes again at the next VM start, and is no
#    reason to refuse; it is left in the CG, as taking it out would
#    invalidate every CG snapshot of the VM;
#  - the snapshot covers a volume that has left the CG since (a disk deleted,
#    or reassigned to another VM), which a CG restore must not touch;
#  - ONTAP marks the snapshot partial although it covers every current
#    member: a member that joined after it has left again (a RAM-state
#    volume of an earlier release freed since, a disk added and freed, a
#    failed free_image that put its disk back), which the snapshot cannot
#    show, and after which ONTAP takes the CG's snapshots for invalid.
# Only a snapshot ONTAP marks partial without reporting what it covers is
# refused. Its callers refuse a split too when a disk has no copy of its own
# to be restored from (see _refuse_missing_copies). Dies with the reason; PVE
# checks this before it stops the VM (see volume_rollback_is_possible).
sub _cg_restore_split {
    my ($api, $cg, $snap_obj, $snap, $prefix) = @_;

    my $partial = "snapshot '$snap' is marked partial on ONTAP - it does not cover"
        . " every disk of the consistency group and cannot be restored as a"
        . " whole\n";

    my %covered = map { ($_->{volume}{name} // '') => 1 }
        @{$snap_obj->{snapshot_volumes} // []};
    delete $covered{''};
    if (!%covered) { # member set not reported: nothing to validate
        die $partial if $snap_obj->{is_partial};
        return undef;
    }

    my (@uncovered, @exempt, %member);
    for my $m (@{$cg->{volumes} // []}) {
        my $vn = $m->{name} // '';
        $member{$vn} = 1;
        next if $covered{$vn};
        if (_cg_exempt($vn, $prefix)) {
            push @exempt, $vn;
        }
        else {
            push @uncovered, $m;
        }
    }
    if (@uncovered) {
        my $list = join(', ', map { $_->{name} } @uncovered);
        die "CG snapshot '$snap' does not cover current member volume(s) $list"
            . " (added after the snapshot) - a CG restore would revert them to"
            . " an unrelated state and delete all newer snapshots. Take those"
            . " disks out of the CG first: delete them, reassign them to another"
            . " VM, or move them to another storage deleting the source"
            . " (detaching them from the VM is not enough: an unused disk stays"
            . " in the CG); the other disks are then restored one by one. Or"
            . " restore per-volume manually.\n";
    }
    my @gone = sort grep { !$member{$_} } keys %covered;

    my @why;
    if (@exempt) {
        my %kinds = map { _exempt_kind($_) => 1 } @exempt;
        push @why, join(' or ', sort keys %kinds) . " member(s) "
            . join(', ', @exempt) . ", which the snapshot does not cover, stay in the CG";
    }
    push @why, "volume(s) " . join(', ', @gone) . " left the CG after the snapshot"
        if @gone;
    push @why, "ONTAP marks it partial although it covers every current member (as"
        . " after a member joined the CG and left it again)"
        if !@why && $snap_obj->{is_partial};
    return undef if !@why;

    return join('; ', @why);
}

# The disks of VM $vmid's CG $cg that a disk-by-disk restore of CG snapshot
# $snap restores (the members _cg_exempt exempts are left out) and that have
# no copy of their own of it, as a list. Two lookups per disk, made unless
# this process made them less than $COPIES_CHECK_TTL seconds ago for the
# same disks (see %COPIES_CHECKED), or volume_rollback_is_possible vouched
# for them that recently for the disk of volume UUID $vouched, and kept.
# Dies when a lookup fails.
sub _member_copies {
    my ($api, $vmid, $cg, $snap, $prefix, $vouched) = @_;

    my @vols = grep { !_cg_exempt($_, $prefix) } map { $_->{name} // () }
        @{$cg->{volumes} // []};
    my $members = join(',', sort @vols);
    my $seen = $COPIES_CHECKED{"$vmid/$snap"}{ $cg->{uuid} };
    if ($seen && $seen->{members} eq $members) {
        my $when = $seen->{time};
        my $vouch = defined($vouched) ? $seen->{vouched}{$vouched} : undef;
        $when = $vouch if defined($vouch) && $vouch > $when;
        return @{ $seen->{missing} } if abs(time() - $when) <= $COPIES_CHECK_TTL;
    }

    my $snap_name = _snap_name($snap);
    my @missing;
    for my $vn (@vols) {
        my $uuid = $api->get_volume_uuid($vn);
        push @missing, $vn if !$uuid || !$api->get_snapshot_by_name($uuid, $snap_name);
    }
    $COPIES_CHECKED{"$vmid/$snap"}{ $cg->{uuid} } =
        { members => $members, missing => [@missing], time => time() };

    return @missing;
}

# volume_rollback_is_possible looked up (or found looked up) the copies of
# CG snapshot $snap for the disk of volume UUID $vol_uuid: that disk's
# rollback, which PVE calls next, may use them for $COPIES_CHECK_TTL seconds
# from now (see %COPIES_CHECKED)
sub _vouch_member_copies {
    my ($vmid, $cg, $snap, $vol_uuid) = @_;

    my $seen = $COPIES_CHECKED{"$vmid/$snap"}{ $cg->{uuid} } // return;
    $seen->{vouched}{$vol_uuid} = time() if defined($vol_uuid);
}

# Before CG snapshot $snap is restored disk by disk ($why says why it is not
# restored as a whole): every disk of the CG must have its own copy of it,
# or the rollback would stop half-way, the disks before the one without a
# copy reverted and the others not. Dies naming the disks without a copy
# (@missing, see _member_copies).
sub _refuse_missing_copies {
    my ($snap, $why, @missing) = @_;

    return if !@missing;

    die "CG snapshot '$snap' cannot be restored as a whole ($why), and member"
        . " volume(s) " . join(', ', @missing) . " have no copy of their own of it to"
        . " restore the disk from: restore per-volume manually\n";
}

# What restoring snapshot $snap of this disk would take with it. A SnapRestore,
# of the volume or of its consistency group, deletes every snapshot newer than
# the one it restores (a CG restore does so on every member), while PVE keeps
# listing its own, so a later rollback to one of them fails. The snapshots are
# read from the volume, where a CG snapshot leaves a same-named copy, and for a
# CG member from the CG as well; the volume's creation time wins. Newer
# snapshots, those of the same second and those of unknown age are in the
# way: PVE's (pve_snap_*, by their PVE name) and pve_base block, the others
# (scheduled or manual ONTAP snapshots) do not, as a schedule would otherwise
# make every rollback impossible, but are deleted all the same. Dies when
# $snap is not there or its own time is unknown. Returns { blockers, foreign,
# cg (the VM's CG or undef), member, vol_uuid }, the lists oldest first.
sub _rollback_victims {
    my ($api, $vmid, $name, $prefix, $snap, $volid) = @_;

    my $ontap_name = _pve_to_ontap($name, $prefix);
    my $vol_uuid = $api->get_volume_uuid($ontap_name);
    die "can't rollback, volume '$ontap_name' of '$volid' not found on ONTAP\n"
        if !$vol_uuid;

    my %when;
    for my $s (@{$api->list_snapshots($vol_uuid) // []}) {
        my $n = $s->{name} // next;
        $when{$n} //= _snap_time($s->{create_time});
    }
    my $cg = _get_cg_for_vm($api, $vmid, $prefix);
    my $member = _cg_member($cg, $ontap_name);
    if ($member) {
        for my $s (@{$api->list_cg_snapshots($cg->{uuid}) // []}) {
            my $n = $s->{name} // next;
            $when{$n} //= _snap_time($s->{create_time});
        }
    }

    my $target = _snap_name($snap);
    die "can't rollback, snapshot '$snap' does not exist on '$volid'\n"
        if !exists($when{$target});
    my $t0 = $when{$target};
    die "can't rollback, ONTAP reports no usable creation time for snapshot"
        . " '$snap' on '$volid': the snapshots a restore would delete cannot"
        . " be determined\n"
        if !defined($t0);

    my (@blockers, @foreign);
    my $order = sub {
        my ($ta, $tb) = ($when{$a}, $when{$b});
        return (defined($ta) ? 0 : 1) <=> (defined($tb) ? 0 : 1)
            || (defined($ta) && defined($tb) ? $ta <=> $tb : 0)
            || $a cmp $b;
    };
    for my $n (sort $order keys %when) {
        next if $n eq $target;
        next if defined($when{$n}) && $when{$n} < $t0;
        if (defined(my $pve = _parse_snap_name($n))) {
            push @blockers, $pve;
        }
        elsif ($n eq $BASE_SNAP) {
            push @blockers, $n;
        }
        else {
            push @foreign, $n;
        }
    }

    return {
        blockers => \@blockers,
        foreign  => \@foreign,
        cg       => $cg,
        member   => $member,
        vol_uuid => $vol_uuid,
    };
}

# refuse a restore that would delete newer PVE snapshots, in ZFS's words
sub _refuse_rollback_blockers {
    my ($victims, $snap, $volid) = @_;

    my $in_way = $victims->{blockers};
    return if !@$in_way;

    die "can't rollback, '$snap' is not most recent snapshot on '$volid' - an"
        . " ONTAP restore would delete the newer snapshot(s) "
        . join(', ', @$in_way) . " (delete them first)\n";
}

# Name the newer ONTAP snapshots PVE did not take that the restore deletes,
# once per process for a given set (the disks of a CG share them, and PVE
# checks every disk twice before restoring it).
sub _warn_rollback_foreign {
    my ($victims, $storeid, $vmid, $snap) = @_;

    my $foreign = $victims->{foreign};
    return if !@$foreign;
    my $names = join(', ', @$foreign);
    return if $ROLLBACK_WARNED{"$storeid/$vmid/$snap/$names"}++;

    _task_warn(
        "rollback of VM $vmid to '$snap' also deletes " . scalar(@$foreign)
            . " newer ONTAP snapshot(s) that PVE did not take: $names (an ONTAP"
            . " restore deletes every snapshot newer than the one it restores)\n",
    );
}

# A snapshot named like the one PVE asks for that this operation did not
# take: a delete that failed or was forced, an earlier snapshot that failed
# half-way, or one made on ONTAP. Taking it for the new snapshot would make a
# rollback silently restore an older state; it is not deleted either, PVE has
# no record of it.
sub _refuse_stale_snapshot {
    my ($snap, $existing, $where) = @_;

    my $when = $existing->{create_time} // 'at an unknown time';
    die "snapshot '$snap': ONTAP already has a snapshot '$existing->{name}' on"
        . " $where, taken $when, that this snapshot operation did not take -"
        . " likely left over from a failed or forced snapshot deletion. Using"
        . " it would record an older state as '$snap': delete it on ONTAP"
        . " first, or choose another snapshot name\n";
}

# What holds a snapshot ($snap_name) or a volume (no $snap_name) ONTAP refused
# to delete, and what to do about it - when one of the delete errors in $errs
# is ONTAP's refusal and reads like a hold, undef otherwise. A FlexClone keeps
# its parent snapshot and volume, also once deleted without force: it then
# waits in the volume recovery queue for the SVM's retention period, where
# /storage/volumes no longer shows it. Live clones of $vol_names are looked
# up (only after a failed delete); nothing is split, deleted or purged here.
sub _clone_hold_hint {
    my ($api, $scfg, $errs, $vol_names, $snap_name) = @_;

    # ONTAP's wording for a held snapshot varies with what holds it; a volume
    # it refuses to delete for its clones says so
    my $hold_re = defined($snap_name)
        ? qr/not expired|locked|busy|clone|in use/i
        : qr/clone/i;
    my $held = grep {
        my $status = PVE::Storage::OntapNvmeTcp::Api::error_http_status($_);
        defined($status) && $status != 401 && $status != 403 && $_ =~ $hold_re
    } @$errs;
    return undef if !$held;

    my $svm = $scfg->{vserver} // '<svm>';
    my $prefix = _prefix($scfg);
    my (@clones, $unlisted);
    for my $vn (@$vol_names) {
        my $kids = eval { $api->list_volume_clones($vn) };
        $unlisted = 1 if $@;
        for my $k (@{$kids // []}) {
            my $n = $k->{name} // next;
            next if defined($snap_name)
                && ($k->{clone}{parent_snapshot}{name} // '') ne $snap_name;
            my ($vmid) = _parse_ontap_disk_name($n, $prefix);
            push @clones, defined($vmid) ? "$n (VM $vmid)" : $n;
        }
    }
    my $what = defined($snap_name) ? "snapshot '$snap_name'" : 'the volume';

    return "FlexClone volume(s) " . join(', ', @clones) . " depend on $what"
        . " and keep it locked: delete them, or split them off ('volume clone"
        . " split start -vserver $svm -flexclone <clone>'), then retry"
        if @clones;

    my $hint = ($unlisted
            ? "a FlexClone may depend on $what (its clones could not be listed)"
            : "no live FlexClone depends on $what, but a deleted one may")
        . ": a clone deleted without force waits in the volume recovery queue,"
        . " still locking its parent, for the SVM's retention period. Wait for"
        . " it to expire, or have the ONTAP admin purge it ('volume"
        . " recovery-queue show|purge -vserver $svm', advanced privilege), then"
        . " retry; with force_delete 1 the disks PVE deletes skip the queue (ONTAP 9.12"
        . " or later)";
    $hint .= ". Other holders of a snapshot show in 'volume snapshot show"
        . " -vserver $svm -snapshot $snap_name -fields owners'"
        if defined($snap_name);

    return $hint;
}

# Did this process restore the VM's consistency group to $snap, the CG this
# disk is a member of? The disk was then restored with it.
sub _cg_restored_with {
    my ($api, $vmid, $ontap_name, $prefix, $snap) = @_;

    my $done = $CG_RESTORED{"$vmid/$snap"} // return 0;
    my $cg = _get_cg_for_vm($api, $vmid, $prefix);

    return ($cg && $done->{ $cg->{uuid} // '' } && _cg_member($cg, $ontap_name))
        ? 1
        : 0;
}

# =====================================================================
# Plugin registration
# =====================================================================

sub type { return 'ontapnvme'; }

sub api {
    # This plugin targets the Proxmox VE 9 storage API:
    #   12: qemu_blockdev_options, volume_qemu_snapshot_method, get_formats
    #   13: $hints in activate_volume/map_volume, on_update_hook_full
    #   14: get_identity (implemented: the SVM UUID)
    #   15: volume_snapshot_info virtual-size, volume_resize $snapname
    #   16: volname_for_format and the other volume-name/format helpers;
    #       only the base alloc_image and rename_volume call them, and this
    #       plugin implements both itself
    # Report the running API version when it falls inside our tested range,
    # otherwise clamp to the maximum we support (still loadable while it stays
    # within PVE::Storage::APIAGE of the host's APIVER). Raise the maximum
    # only after checking pve-storage's ApiChangeLog for the new version.
    my $supported_min = 12;
    my $supported_max = 16;

    # Reference APIVER at run time instead of 'use PVE::Storage'. PVE::Storage
    # is always loaded by the time api() is called (it is what loads the
    # plugin), and 'use'-ing it here would trigger a re-entrant plugin-
    # registration scan while this module is still compiling ("not derived
    # from PVE::Storage::Plugin").
    my $apiver = eval { PVE::Storage::APIVER() };
    return $supported_max if !defined($apiver);

    return $apiver
        if $apiver >= $supported_min && $apiver <= $supported_max;

    return $supported_max;
}

sub plugindata {
    return {
        content                => [{ images => 1 }, { images => 1 }],
        'sensitive-properties' => {
            password => 1,
            nvme_dhchap_secret => 1,
            nvme_dhchap_ctrl_secret => 1,
            nvme_tls_psk => 1,
        },
        shared                 => 1,
    };
}

# PVE takes its cluster-wide lock on a shared storage around every
# allocation, delete, clone and rename on it, and waits at most 10 s for it.
# Here an operation makes REST calls to ONTAP under the lock, for up to
# $LOCK_BUDGET seconds and its rollback's, so operations started together on
# the storage anywhere in the cluster (a bulk clone, a restore while disks are
# being created) failed with "got lock request timeout" while ONTAP was merely
# busy. They wait up to $STORAGE_LOCK_WAIT seconds instead; a caller that asks
# for a wait of its own keeps it. pmxcfs's 60 s alarm on the locked code only
# starts once the lock is held.
sub cluster_lock_storage {
    my ($class, $storeid, $shared, $timeout, $func, @param) = @_;

    $timeout ||= $STORAGE_LOCK_WAIT;

    return $class->SUPER::cluster_lock_storage($storeid, $shared, $timeout, $func, @param);
}

# This plugin's own properties (see properties()).
sub _own_properties {
    return {
        mgmt_ip => {
            description => "ONTAP cluster or SVM management IP.",
            type        => 'string',
            format      => 'pve-storage-server',
        },
        vserver => {
            description => "ONTAP SVM (Vserver) name.",
            type        => 'string',
        },
        subsystem => {
            description => "NVMe subsystem on the ONTAP array.",
            type        => 'string',
        },
        aggregate => {
            description => "ONTAP aggregate for volume creation.",
            type        => 'string',
        },
        ontap_portal => {
            description => "NVMe/TCP target portal IP override.",
            type        => 'string',
            format      => 'pve-storage-server',
            optional    => 1,
        },
        ontap_portal2 => {
            description => "Second NVMe/TCP target portal IP, used only together with"
                . " ontap_portal.",
            type        => 'string',
            format      => 'pve-storage-server',
            optional    => 1,
        },
        snapshot_policy => {
            description => "ONTAP scheduled-snapshot policy, applied to the VM's"
                . " consistency group so scheduled snapshots are atomic across"
                . " all its disks (default: none). On ONTAP < 9.12.1 a disk that"
                . " cannot join the CG falls back to a per-volume schedule.",
            type        => 'string',
            optional    => 1,
        },
        storage_prefix => {
            description => "Prefix for ONTAP object names: letters, digits and"
                . " '_', starting with a letter or '_', at most 64 characters."
                . " Each storage on an SVM needs its own. Cannot be changed.",
            type        => 'string',
            optional    => 1,
        },
        encryption => {
            description => "Volume encryption. Unset inherits the ONTAP/"
                . "aggregate default; true requests NVE when the aggregate "
                . "is not already NAE-encrypted; false disables it.",
            type        => 'boolean',
            optional    => 1,
        },
        space_reserve => {
            description => "Space guarantee: none or volume.",
            type        => 'string',
            optional    => 1,
        },
        qos_policy => {
            description => "QoS policy group.",
            type        => 'string',
            optional    => 1,
        },
        adaptive_qos_policy => {
            description => "Adaptive QoS policy group.",
            type        => 'string',
            optional    => 1,
        },
        snapshot_reserve => {
            description => "Snapshot reserve percent (0-90).",
            type        => 'integer',
            minimum     => 0,
            maximum     => 90,
            optional    => 1,
        },
        tiering_policy => {
            description => "FabricPool tiering policy.",
            type        => 'string',
            optional    => 1,
        },
        verify_ssl => {
            description => "Verify the ONTAP TLS certificate (default: 1, on)."
                . " For a private-CA certificate, trust the CA on the PVE node"
                . " (update-ca-certificates) instead of disabling this.",
            type        => 'boolean',
            optional    => 1,
        },
        nvme_dhchap_secret => {
            description => "NVMe in-band authentication (DH-HMAC-CHAP) host"
                . " secret, e.g. 'DHHC-1:00:...'. Generate with"
                . " 'nvme gen-dhchap-key'. Enables host authentication on the"
                . " NVMe/TCP connection.",
            type        => 'string',
            optional    => 1,
        },
        nvme_dhchap_ctrl_secret => {
            description => "Controller secret for bidirectional (mutual)"
                . " DH-HMAC-CHAP. Requires nvme_dhchap_secret.",
            type        => 'string',
            optional    => 1,
        },
        nvme_tls => {
            description => "Use NVMe/TCP-TLS (TLS 1.3) for the data path."
                . " Requires nvme_tls_psk, ONTAP 9.16+ and a TLS-capable node"
                . " (kernel NVMe/TCP-TLS, tlshd, nvme-cli with TLS support).",
            type        => 'boolean',
            optional    => 1,
        },
        nvme_tls_psk => {
            description => "NVMe/TCP-TLS pre-shared key, e.g."
                . " 'NVMeTLSkey-1:01:...'. Generate with 'nvme gen-tls-key'.",
            type        => 'string',
            optional    => 1,
        },
        snapshot_autodelete => {
            description => "Let ONTAP delete the oldest snapshots when a"
                . " FlexVol nears full despite autosize, instead of refusing"
                . " writes (VM I/O errors). Plugin-managed snapshots"
                . " (pve_snap_*, pve_base) are deferred to last resort, so"
                . " scheduled-policy snapshots are sacrificed first. Caveat:"
                . " if a pve_snap_* snapshot is ever reaped, the PVE snapshot"
                . " tree desynchronizes (rollback/delete of that snapshot"
                . " fails). Default 0.",
            type        => 'boolean',
            optional    => 1,
        },
        force_delete => {
            description => "Bypass the ONTAP volume recovery queue when"
                . " deleting disks (immediate, unrecoverable; ONTAP 9.12 or"
                . " later, before which they wait in the queue). Default 0:"
                . " deleted disks are parked in the recovery queue, their"
                . " data and its space with them, and remain recoverable by"
                . " the ONTAP admin for the retention period; note a parked"
                . " FlexClone pins its base image until purged or expired.",
            type        => 'boolean',
            optional    => 1,
        },
        debug => {
            description => "Debug logging level (0=off, 1=basic, 2=verbose,"
                . " 3=also log every ONTAP REST call: method, path, status,"
                . " duration).",
            type        => 'integer',
            minimum     => 0,
            maximum     => 3,
            optional    => 1,
        },
        autosize => {
            description => "Let the hosting FlexVol auto-grow, so that "
                . "snapshots filling it do not make ONTAP refuse the writes "
                . "to the thin namespace (default: true).",
            type        => 'boolean',
            optional    => 1,
        },
        autosize_max_percent => {
            description => "Max FlexVol auto-grow size as a percent of the "
                . "initial volume size (default: 300). Size it against churn:"
                . " each retained snapshot pins roughly the data rewritten"
                . " since the previous one.",
            type        => 'integer',
            minimum     => 105,
            maximum     => 1000,
            optional    => 1,
        },
        svm_scoped => {
            description => "Operate with an SVM-scoped ONTAP account: avoid "
                . "cluster-scoped REST calls (/storage/aggregates). status() "
                . "then reports space from the SVM's own volumes. A job still "
                . "running after return_timeout is followed by its uuid only "
                . "if the account may read it, otherwise left to finish. "
                . "Default: 0 (cluster-scoped).",
            type        => 'boolean',
            optional    => 1,
        },
        svm_capacity => {
            description => "Logical capacity in GiB reported by status() in "
                . "svm_scoped mode. Unset uses the sum of provisioned volume "
                . "sizes (reads 0 on an empty SVM).",
            type        => 'integer',
            minimum     => 1,
            optional    => 1,
        },
    };
}

# options() also uses 'username' and 'password', which core plugins define
# (RBD and CIFS) and share with every plugin today. Should they ever stop
# being shared (property isolation), properties() defines these instead, as
# PVE::Storage would not load with an option of ours left undefined.
my $FALLBACK_PROPERTIES = {
    username => {
        description => "ONTAP REST API account.",
        type        => 'string',
    },
    password => {
        description => "Password of the ONTAP REST API account.",
        type        => 'string',
        maxLength   => 256,
    },
};

# set while properties() looks at the other plugins' properties: a plugin
# doing the same then gets this plugin's own properties back, not a loop
our $RESOLVING_PROPERTIES;

# Does plugin data $pd expose its property $name to the other plugins? The
# rule of pve-common's section config: a plugin that does not isolate its
# properties exposes them all, one that does only those it names.
sub _property_exposed {
    my ($pd, $name) = @_;

    return 1 if !$pd->{'isolate-properties'};
    my $expose = $pd->{'expose-properties'};

    return ref($expose) eq 'HASH' ? ($expose->{$name} ? 1 : 0) : ($expose ? 1 : 0);
}

# Note, once per process and property, in the system log only (this runs
# whenever PVE::Storage is loaded, by every pvesm or qm call too), that
# another definition of a property is used.
my %PROPERTY_YIELD_LOGGED;

sub _log_property_yield {
    my ($name, $origin) = @_;

    return if $PROPERTY_YIELD_LOGGED{"$name/$origin"}++;
    my $who = $origin eq 'core' ? 'Proxmox VE itself' : "storage plugin type '$origin'";
    eval {
        require PVE::SafeSyslog;
        PVE::SafeSyslog::syslog(
            'warning', '%s',
            "ontapnvme storage plugin: property '$name' is also defined by $who;"
                . " using that definition, as two would stop PVE::Storage from"
                . " loading. Values it does not accept are dropped when"
                . " storage.cfg is read",
        );
    };
}

# All storage plugins share one property namespace (unless properties are
# isolated, see below): pve-common's section config dies on a name defined
# twice, and as PVE::Storage::Plugin->init() runs outside the per-plugin
# eval that loads third-party plugins, PVE::Storage then fails to load on the
# node: no pvesm, qm, pvedaemon, pvestatd. Other third-party plugins define
# names this plugin defines too ('debug'; 'nvme_dhchap_secret' and
# 'nvme_dhchap_ctrl_secret'), so installing one of them next to this one
# took the node's management down.
#
# A property that another registered plugin (or the core) also defines with
# the same JSON type is therefore left to that definition, which options()
# then uses; with a different type this plugin keeps its own, and the clash
# stays. Renaming instead would drop existing storage.cfg keys. Another
# definition only counts when the section config will share it: not under
# global property isolation, where every plugin keeps its own properties,
# and not from a plugin that isolates its properties without exposing that
# one (pve-common 9.1.21 and later). The fallbacks for 'username' and
# 'password' are defined only when nobody shares one.
#
# The section config calls properties() once all plugins are registered, so
# the result does not depend on the order it calls them in, nor on how
# often init() runs. Any failure here falls back to this plugin's own
# properties, as before.
sub properties {
    my ($class) = @_;

    my $own = _own_properties();
    return $own if $RESOLVING_PROPERTIES;
    local $RESOLVING_PROPERTIES = 1;

    my $res = eval { _resolve_properties($class, $own) };

    return $res // $own;
}

sub _resolve_properties {
    my ($class, $own) = @_;

    my $props = { %$own, %$FALLBACK_PROPERTIES };
    my $pdata = $class->private();
    return $props if $pdata->{propertyIsolation};

    # pve-common before 9.1.21 has no per-plugin isolation (it ignores the
    # flags) and no pristine copy of the core properties
    my $per_plugin = exists($pdata->{'base-property-list'});
    my $core = $pdata->{'base-property-list'} // {};

    my %other;
    for my $name (keys %$props) {
        $other{$name} = ['core', $core->{$name}] if $core->{$name};
    }
    my $plugins = $pdata->{plugins} // {};
    my $mine = $class->type();
    for my $type (sort keys %$plugins) {
        next if $type eq $mine;
        my $pd = $pdata->{plugindata}{$type} // {};
        my $theirs = $plugins->{$type}->properties() // {};
        for my $name (sort keys %$props) {
            next if $other{$name} || !$theirs->{$name};
            next if $per_plugin && !_property_exposed($pd, $name);
            $other{$name} = [$type, $theirs->{$name}];
        }
    }

    for my $name (sort keys %other) {
        my ($origin, $schema) = @{ $other{$name} };
        if ($FALLBACK_PROPERTIES->{$name}) {
            delete $props->{$name};
            next;
        }
        next if ($schema->{type} // '') ne ($props->{$name}{type} // '');
        delete $props->{$name};
        _log_property_yield($name, $origin);
    }

    return $props;
}

sub options {
    return {
        # required, but may change (checked against ONTAP on update)
        mgmt_ip             => {},
        username            => {},
        password            => { optional => 1 },
        vserver             => { fixed    => 1 },
        subsystem           => { fixed    => 1 },
        aggregate           => { fixed    => 1 },
        ontap_portal        => { optional => 1 },
        ontap_portal2       => { optional => 1 },
        snapshot_policy     => { optional => 1 },
        # every volume name derives from it: a change would hide the
        # storage's disks (renaming means a new storage plus ontapnvme-move)
        storage_prefix      => { optional => 1, fixed => 1 },
        encryption          => { optional => 1 },
        space_reserve       => { optional => 1 },
        qos_policy          => { optional => 1 },
        adaptive_qos_policy => { optional => 1 },
        snapshot_reserve    => { optional => 1 },
        tiering_policy      => { optional => 1 },
        autosize             => { optional => 1 },
        autosize_max_percent => { optional => 1 },
        svm_scoped           => { optional => 1 },
        svm_capacity         => { optional => 1 },
        snapshot_autodelete  => { optional => 1 },
        force_delete         => { optional => 1 },
        verify_ssl          => { optional => 1 },
        nvme_dhchap_secret      => { optional => 1 },
        nvme_dhchap_ctrl_secret => { optional => 1 },
        nvme_tls                => { optional => 1 },
        nvme_tls_psk            => { optional => 1 },
        debug               => { optional => 1 },
        shared              => { optional => 1 },
        nodes               => { optional => 1 },
        disable             => { optional => 1 },
        content             => { optional => 1 },
    };
}

# =====================================================================
# Lifecycle hooks
# =====================================================================

# Why ONTAP's management web server would refuse mgmt_ip $host as the HTTP
# Host header, or undef. It checks that header strictly (Apache's strict
# host-name check) and answers an HTML '400 Bad Request' before the REST API
# sees the request when a host name's last label does not start with a
# letter (svm1.25lab), or when a name made of digits and dots is no valid
# IPv4 address. IP literals and single-label names pass.
sub _mgmt_host_problem {
    my ($host) = @_;

    return undef if !defined($host) || $host eq '';
    return undef if PVE::JSONSchema::pve_verify_ip($host, 1);

    (my $name = $host) =~ s/\.\z//;
    return "'$host' is made of digits and dots but is no valid IPv4 address"
        if $name =~ m/\A[0-9.]+\z/;
    my ($tld) = $name =~ m/\.([^.]+)\z/;
    return undef if !defined($tld) || $tld =~ m/\A[A-Za-z]/;

    return "the last label of host name '$host' ('$tld') does not start with a letter";
}

# The error for an mgmt_ip ONTAP's web server would refuse, or undef.
sub _mgmt_host_error {
    my ($host) = @_;

    my $problem = _mgmt_host_problem($host) // return undef;

    return "mgmt_ip: $problem. ONTAP's web server rejects such a name in the"
        . " HTTP Host header with '400 Bad Request' before the REST API sees"
        . " the request: use the management LIF's IP address, or a name whose"
        . " top-level label starts with a letter";
}

# An SVM-scoped account cannot see physical aggregate space; without an
# explicit logical capacity, status() reads the sum of provisioned sizes and
# can mask a full aggregate until ONTAP refuses the writes. on_add_hook refuses
# such a storage, and an update may not make one (_check_svm_capacity_update).
my $SVM_CAPACITY_REQUIRED = "svm_scoped mode requires svm_capacity (set a conservative"
    . " logical capacity in GiB - leave headroom for snapshots and other SVMs)\n";

sub on_add_hook {
    my ($class, $storeid, $scfg, %param) = @_;

    my $password = $param{password};
    die "missing password for ONTAP storage '$storeid'\n"
        if !defined($password) || $password eq '';

    # checks of the configuration alone come first: PVE does not call
    # on_delete_hook for a refused add, so a refusal past this point would
    # leave the secrets saved below behind
    my $mgmt_ip = $scfg->{mgmt_ip}
        || die "mgmt_ip is required\n";
    my $username = $scfg->{username} // $param{username}
        || die "username is required\n";
    my $vserver = $scfg->{vserver}
        || die "vserver is required\n";

    if (my $why = _mgmt_host_error($mgmt_ip)) {
        die "$why\n";
    }
    if (my $why = _prefix_problem($scfg->{storage_prefix})) {
        die "storage_prefix $why\n";
    }

    die $SVM_CAPACITY_REQUIRED if $scfg->{svm_scoped} && !$scfg->{svm_capacity};

    _check_new_secrets(\%param, {});
    _check_tls_psk({}, $scfg, [], \%param, {});

    _save_password($storeid, $password);

    # A new storage has only the NVMe secrets given with it. Files of a
    # storage of that ID that was taken out of storage.cfg by hand, without
    # on_delete_hook, would otherwise become its secrets: a caller with only
    # Datastore.Allocate could then have them sent, with the nodes' host
    # entries, to a mgmt_ip of theirs.
    _delete_secret($storeid, $_->[1]) for @NVME_SECRETS;

    # optional NVMe in-band-auth / TLS secrets (sensitive; stored like password)
    for my $s (
        ['nvme_dhchap_secret', 'dhchap'],
        ['nvme_dhchap_ctrl_secret', 'dhchapc'],
        ['nvme_tls_psk', 'tlspsk'],
    ) {
        my ($k, $kind) = @$s;
        _save_secret($storeid, $kind, $param{$k})
            if defined($param{$k}) && $param{$k} ne '';
    }

    # ONTAP NVMe/TCP is inherently shared storage, but the 'shared' flag in
    # plugindata() does not reach PVE's migration code (verified on PVE 9.1:
    # without 'shared 1' in storage.cfg, qm migrate treats the disks as local
    # and refuses --online). Persist the default at creation; an explicit
    # --shared 0 (single-node lab) is respected.
    $scfg->{shared} //= 1;

    delete $ADD_LOCK_END{$storeid};
    my $add_end;
    eval {
        # inside PVE's lock on storage.cfg, before the activation (see
        # $ADD_HOOK_SECS)
        local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END =
            PVE::Storage::OntapNvmeTcp::Api::lock_end($ADD_HOOK_SECS);
        $add_end = $PVE::Storage::OntapNvmeTcp::Api::LOCK_END + $ACTIVATE_BUDGET;

        # built here rather than by _api(): the secrets saved above go away
        # again if the add fails, and the client must not outlive them in
        # this worker's cache. svm_scoped as for every other client of the
        # storage: a job an SVM account may not follow is then left to
        # finish rather than failing the add (see the client's
        # _wait_for_job).
        my $api = PVE::Storage::OntapNvmeTcp::Api->new(
            mgmt_ip    => $mgmt_ip,
            username   => $username,
            password   => $password,
            vserver    => $vserver,
            verify_ssl => $scfg->{verify_ssl},
            svm_scoped => $scfg->{svm_scoped},
            debug      => $scfg->{debug},
        );
        my $sent = Time::HiRes::time();
        eval { $api->get_svm_uuid() };
        die "ONTAP connection failed: $@" if $@;
        # how long a lookup takes on this ONTAP now (see _add_checks); the
        # connection's set-up included, which errs on the safe side
        my $rtt = Time::HiRes::time() - $sent;

        _check_prefix_on_add($api, $storeid, $scfg);
        _add_checks($api, $scfg, $rtt);

        eval {
            _ensure_subsystem_and_host($api, $scfg, $storeid) if $scfg->{subsystem};
        };
        if (my $err = $@) {
            die "ONTAP connection failed: $err"
                if _lock_alarm($err) || !PVE::Storage::OntapNvmeTcp::Api::is_budget_error($err);
            # a request the add's time no longer let be sent: the activation
            # PVE runs next, under the same lock and with a budget of its
            # own, makes the subsystem and this node's host entry (a node
            # where the storage is not enabled needs none), its writes too
            # ending before the lock's alarm (see %ADD_LOCK_END)
            warn "ONTAP answers slowly: the subsystem and this node's host entry are left to"
                . " the storage's activation that follows: " . ($err =~ s/\s+\z//r) . "\n";
        }
    };
    if (my $err = $@) {
        _delete_secret($storeid, $_) for qw(pw dhchap dhchapc tlspsk);
        die $err;
    }
    $ADD_LOCK_END{$storeid} = $add_end;

    return;
}

# Why ONTAP cannot take storage prefix $prefix into its volume names, or
# undef. The longest name derived from it, the RAM state of a snapshot
# (vm_<vmid>_state_<snapshot>, 59 characters with a 9-digit VMID and PVE's
# 40-character snapshot names), stays far below the 203 characters ONTAP
# documents for a FlexVol name with a prefix of at most $PREFIX_MAX, and the
# namespace path /vol/<volume>/<volume> below 256.
sub _prefix_problem {
    my ($prefix) = @_;

    return undef if !defined($prefix) || $prefix eq '';
    return "'$prefix' must start with a letter or '_' and contain only letters,"
        . " digits and '_' (ONTAP volume names cannot contain anything else)"
        if $prefix !~ m/\A[A-Za-z_][A-Za-z0-9_]*\z/;
    return "'$prefix' is longer than $PREFIX_MAX characters"
        if length($prefix) > $PREFIX_MAX;

    return undef;
}

# The other ontapnvme storages of this cluster with the same storage prefix
# on an SVM of the same name (both compared regardless of case, as ONTAP
# may), from storage.cfg: [storeid, config] pairs, or undef when storage.cfg
# cannot be read.
sub _prefix_namesakes {
    my ($storeid, $scfg) = @_;

    my $ids = eval { PVE::Storage::config()->{ids} };
    return undef if ref($ids) ne 'HASH';

    my $prefix = lc(_prefix($scfg));
    my $svm = lc($scfg->{vserver} // '');

    return [
        map { [$_, $ids->{$_}] }
            grep {
                my $o = $ids->{$_};
                $_ ne $storeid
                    && ref($o) eq 'HASH'
                    && ($o->{type} // '') eq 'ontapnvme'
                    && lc(_prefix($o)) eq $prefix
                    && lc($o->{vserver} // '') eq $svm
            } sort keys %$ids
    ];
}

# The SVM UUID storage $id reaches with its own settings and credentials,
# within $secs seconds; dies when it cannot.
sub _svm_uuid_of {
    my ($id, $scfg, $secs) = @_;

    my $api = _api($scfg, $id);

    return $api->with_deadline(
        $secs,
        sub { $api->with_timeout($secs, sub { $api->get_svm_uuid() }) },
    );
}

# Every volume, CG and lock name of a storage is its prefix plus a VMID-based
# name inside the SVM: two storages with one prefix on one SVM list each
# other's volumes as their own (one freed through either is gone for both;
# with two PVE clusters, a disk of one cluster's VM shows up as an unused
# disk of the other cluster's VM with that VMID), share the VMs' consistency
# groups and fight over their snapshot policies. A second storage of this
# cluster with the prefix of one on the same SVM, compared by UUID as one SVM
# may be reached through different LIFs, is refused; so is one whose
# namesake cannot be reached to tell. All ontapnvme storages count, disabled
# ones included.
sub _check_prefix_on_add {
    my ($api, $storeid, $scfg) = @_;

    my $others = _prefix_namesakes($storeid, $scfg);
    if (!$others) {
        warn "cannot read storage.cfg to check that no other storage uses"
            . " this storage_prefix on SVM '$scfg->{vserver}'\n";
        return;
    }
    return if !@$others;

    my $uuid = $api->get_svm_uuid();
    my $prefix = _prefix($scfg);
    my $shown = length($prefix) ? "storage_prefix '$prefix'" : 'no storage_prefix';
    my $why = "two storages with one prefix on one SVM see, and can delete,"
        . " each other's volumes and share the VMs' consistency groups. Choose"
        . " another storage_prefix";

    for my $o (@$others) {
        my ($id, $other) = @$o;
        my $theirs = eval { _svm_uuid_of($id, $other, 15) };
        if (my $err = $@) {
            $err =~ s/\s+\z//;
            die "storage '$id' also has $shown on an SVM named"
                . " '$scfg->{vserver}', and whether it is this very SVM cannot"
                . " be checked ($err): $why\n";
        }
        die "storage '$id' already has $shown on SVM '$scfg->{vserver}': $why\n"
            if $theirs eq $uuid;
    }
}

# The checks of 'pvesm add' that only warn when ONTAP gives no answer: the
# aggregate (refused when ONTAP says it is wrong) and the volumes already
# named like the storage's. They share at most $ADD_CHECK_SECS seconds, and
# leave of the add's budget (see $ADD_HOOK_SECS) what the subsystem and host
# entry steps that follow need: the lookups of the subsystem and of this
# node's entry, at the time the SVM lookup took ($rtt seconds, at least 1
# each), and the time the entry's write needs (see the client's
# write_floor). With less than $ADD_CHECK_MIN_SECS seconds left for them,
# they are skipped, with a warning.
sub _add_checks {
    my ($api, $scfg, $rtt) = @_;

    my $secs = $ADD_CHECK_SECS;
    my $end = $PVE::Storage::OntapNvmeTcp::Api::LOCK_END;
    if (defined($end)) {
        my $get = int($rtt // 0);
        $get++ if $get < ($rtt // 0);
        $get = 1 if $get < 1;
        my $left = int($end - time()) - PVE::Storage::OntapNvmeTcp::Api::write_floor() - 2 * $get;
        $secs = $left if $left < $secs;
    }
    if ($secs < $ADD_CHECK_MIN_SECS) {
        my $aggr = $scfg->{aggregate};
        warn "ONTAP answers slowly: not checked "
            . (defined($aggr) ? "that aggregate '$aggr' is usable by this storage, nor " : '')
            . "whether SVM '$scfg->{vserver}' already holds volumes named like this"
            . " storage's\n";
        return;
    }

    $api->with_deadline($secs, sub {
        _check_aggregate_on_add($api, $scfg);
        _warn_unclaimed_volumes($api, $scfg);
    });
}

# Volumes named like this storage's on the SVM, at 'pvesm add', when no other
# storage of this cluster uses the prefix there (_check_prefix_on_add refused
# that): they belong to a storage that was removed, which is fine when it is
# added again, or to another PVE cluster, whose VMIDs would then collide with
# this one's. Only a warning; best-effort.
sub _warn_unclaimed_volumes {
    my ($api, $scfg) = @_;

    my $prefix = _prefix($scfg);
    my @found;
    for my $kind (qw(vm base)) {
        my $vols = eval { $api->list_volumes_create_time("${prefix}${kind}_*") };
        my $err = $@;
        die $err if _lock_alarm($err);
        $vols //= [];
        push @found, grep {
            m/^\Q$prefix\E(?:vm|base)_[0-9]+_(?:(?:disk_[0-9]+|cloudinit|fleece_[0-9]+)$|state_)/
        } map { $_->{name} // '' } @$vols;
    }
    return if !@found;

    my $shown = length($prefix) ? "storage_prefix '$prefix'" : 'no storage_prefix';
    my @some = (sort @found)[0 .. ($#found < 2 ? $#found : 2)];
    warn "SVM '$scfg->{vserver}' already holds " . scalar(@found) . " volume(s)"
        . " named like this storage's (" . join(', ', @some) . (@found > 3 ? ', ...' : '')
        . "), which no other storage of this cluster with $shown claims: they"
        . " are a removed storage's (fine if it is added again) or another PVE"
        . " cluster's. Two PVE clusters must not share a prefix on one SVM\n";
}

# The aggregate is fixed, and a wrong one surfaced only later: in cluster
# mode as a storage that stays inactive without a word, with an SVM account
# as ONTAP's "aggregate not found" on every disk creation. Refuse it when
# ONTAP says it is wrong; when ONTAP cannot tell, only warn.
sub _check_aggregate_on_add {
    my ($api, $scfg) = @_;

    my $aggr = $scfg->{aggregate} // return;
    my $svm = $scfg->{vserver};

    if (!$scfg->{svm_scoped}) {
        my $found = eval { $api->aggregate_exists($aggr) };
        if (my $err = $@) {
            die $err if _lock_alarm($err);
            warn "cannot check that aggregate '$aggr' exists on ONTAP: $err";
            return;
        }
        die "aggregate '$aggr' not found on the ONTAP cluster at"
            . " $scfg->{mgmt_ip} (list them with 'storage aggregate show')\n"
            if !$found;
        return;
    }

    # an SVM account may only create volumes on the SVM's aggregates
    my $names = eval { $api->svm_aggregate_names() };
    my $err = $@;
    die $err if _lock_alarm($err);
    my $list = "on ONTAP, 'vserver show -vserver $svm -fields aggr-list' lists them";
    if ($err || !$names || !@$names) {
        $err =~ s/\s+\z// if $err;
        warn "cannot check that aggregate '$aggr' is assigned to SVM '$svm' ("
            . ($err || "ONTAP does not show this account the SVM's aggregates")
            . "): an SVM-scoped account can only create volumes on the SVM's"
            . " aggregates, $list\n";
        return;
    }
    return if grep { lc($_) eq lc($aggr) } @$names;

    my $have = join(',', @$names);
    die "aggregate '$aggr' is not assigned to SVM '$svm' (assigned: $have): an"
        . " SVM-scoped account can only create volumes on the SVM's aggregates."
        . " Assign it on ONTAP ('vserver modify -vserver $svm -aggr-list"
        . " $have,$aggr') or choose one of those\n";
}

my sub _apply_sensitive_updates {
    my ($storeid, $sensitive, $delete) = @_;

    # Save new/updated sensitive properties
    _save_password($storeid, $sensitive->{password})
        if defined($sensitive->{password});

    for my $s (
        ['nvme_dhchap_secret',      'dhchap' ],
        ['nvme_dhchap_ctrl_secret', 'dhchapc'],
        ['nvme_tls_psk',            'tlspsk' ],
    ) {
        my ($k, $kind) = @$s;
        _save_secret($storeid, $kind, $sensitive->{$k})
            if defined($sensitive->{$k}) && $sensitive->{$k} ne '';
    }

    # Clean up secret files for deleted properties
    my %secret_map = (
        password                => 'pw',
        nvme_dhchap_secret      => 'dhchap',
        nvme_dhchap_ctrl_secret => 'dhchapc',
        nvme_tls_psk            => 'tlspsk',
    );
    for my $prop (@{$delete // []}) {
        my $kind = $secret_map{$prop} // next;
        _delete_secret($storeid, $kind);
    }
}

# An update may not make what on_add_hook refuses, an svm_scoped storage
# without svm_capacity: neither by turning svm_scoped on nor by deleting
# svm_capacity. A storage that lacks it already (added before 1.3-1) keeps
# working whatever else is changed, with the warning activate_storage gives.
# Only the configuration is looked at, so ONTAP is not asked for a refused
# change.
sub _check_svm_capacity_update {
    my ($scfg, $update, $delete) = @_;

    my %deleted = map { $_ => 1 } @{$delete // []};
    my $new = _updated_scfg($scfg, $update, $delete);
    return if !$new->{svm_scoped} || $new->{svm_capacity};

    my $turned_on = !$scfg->{svm_scoped};
    my $dropped = $deleted{svm_capacity} && $scfg->{svm_capacity};
    die $SVM_CAPACITY_REQUIRED if $turned_on || $dropped;
}

# How long the access check of a storage update may take: it runs inside
# PVE's lock on storage.cfg, which every other storage change waits for
my $UPDATE_CHECK_SECS = 20;

# mgmt_ip and username can be changed on a storage in use (another LIF, the
# SVM management LIF instead of the cluster's, another account), as can the
# password, verify_ssl and svm_scoped. A change to any of them is tried on
# ONTAP before anything is written: a client built from the new settings
# must find the SVM and look up the subsystem (read-only; GETs cannot prove
# that the account may also write). ONTAP's refusal is reported and nothing
# is saved. A new mgmt_ip must also show the subsystem and, while the old
# endpoint still answers, the very same SVM (by UUID): a namesake SVM on
# another cluster does not hold this storage's volumes. A new password alone
# is saved while ONTAP cannot be reached, with a warning, by root@pam only:
# any other caller could otherwise save a password of their own, which
# would then pass for the stored one below. Deleting the password, which
# the storage cannot do without, is refused. A change that decides where
# the stored password is sent (a new mgmt_ip) or whether the endpoint is
# checked first (verify_ssl turned off) needs the storage's current
# password given with it, unless root@pam makes it (see
# _sends_password_elsewhere): only the new endpoint could judge any other
# password, and the caller may run it. For such a caller, the old endpoint
# must then be unreachable or show the same SVM with the stored password.
# The NVMe secrets follow mgmt_ip too: each node's activation sends the
# DH-HMAC-CHAP secrets and the TLS PSK to the endpoint the storage names
# when it adds the node's host entry. A caller who holds the current
# password can register a host on ONTAP anyway. A new password with such a
# change takes a second update.
sub _check_access_update {
    my ($storeid, $scfg, $update, $delete, $sensitive) = @_;

    $update //= {};
    $sensitive //= {};
    my %deleted = map { $_ => 1 } @{$delete // []};

    die "the ONTAP password of storage '$storeid' cannot be deleted, the storage"
        . " cannot be managed without it; set a new one with 'pvesm set $storeid"
        . " --password'\n"
        if $deleted{password};
    my $new_pw = $sensitive->{password};
    die "the ONTAP password cannot be empty\n" if defined($new_pw) && $new_pw eq '';

    my @changed = grep { exists($update->{$_}) || $deleted{$_} }
        qw(mgmt_ip username verify_ssl svm_scoped);
    return if !@changed && !defined($new_pw);

    my $eff = { %$scfg, %$update };
    delete $eff->{$_} for keys %deleted;
    my $new_ip = exists($update->{mgmt_ip})
        && ($update->{mgmt_ip} // '') ne ($scfg->{mgmt_ip} // '');

    # The stored password is what proves a change of where it is sent
    # (below). A caller who could swap the account for one of their own, on
    # the same cluster, would know the password stored with it, and could
    # then prove a new mgmt_ip of theirs, where the nodes send the storage's
    # NVMe secrets with their host entries. Switching accounts is root@pam's.
    my $new_user = (exists($update->{username}) || $deleted{username})
        && ($eff->{username} // '') ne ($scfg->{username} // '');
    die "only root\@pam can change the ONTAP account (username) of storage '$storeid':"
        . " its password is what proves a later change of mgmt_ip or verify_ssl\n"
        if $new_user && !_caller_is_root();

    # before anything is sent: the check below would send the stored
    # password to the new endpoint before it could tell it is this
    # storage's ONTAP, and a password given along proves nothing until it
    # is found to be the stored one
    my $why = _sends_password_elsewhere($scfg, $eff, $new_ip);
    if (defined($why) && !_caller_is_root()) {
        my $how = "give the storage's current ONTAP password with --password together with"
            . " this change (root\@pam need not); to set a new password too, set it first";
        die "$why: $how\n" if !defined($new_pw);
        my $stored = eval { _read_password($storeid) };
        die "$why: no ONTAP password is stored for storage '$storeid', only root\@pam can"
            . " make this change\n"
            if !defined($stored);
        _check_password_proof($storeid, $why, $how, $stored, $new_pw);
    }

    if (exists($update->{mgmt_ip})) {
        if (my $why = _mgmt_host_error($eff->{mgmt_ip})) {
            die "$why\n";
        }
    }

    my $password = $new_pw // eval { _read_password($storeid) };
    die "no ONTAP password is stored for storage '$storeid': give it with"
        . " --password together with this change\n"
        if !defined($password);

    my $api = PVE::Storage::OntapNvmeTcp::Api->new(
        mgmt_ip    => $eff->{mgmt_ip},
        username   => $eff->{username},
        password   => $password,
        vserver    => $eff->{vserver},
        verify_ssl => $eff->{verify_ssl},
        svm_scoped => $eff->{svm_scoped},
        debug      => $eff->{debug},
    );
    my $where = "SVM '$eff->{vserver}' at $eff->{mgmt_ip} as '$eff->{username}'";
    my ($uuid, $subsys) = eval {
        $api->with_deadline(
            $UPDATE_CHECK_SECS,
            sub {
                $api->with_timeout(
                    10,
                    sub {
                        my $u = $api->get_svm_uuid();
                        my $s = $eff->{subsystem}
                            ? $api->get_subsystem($eff->{subsystem})
                            : {};
                        return ($u, $s);
                    },
                );
            },
        );
    };
    if (my $err = $@) {
        if (!@changed && PVE::Storage::OntapNvmeTcp::Api::is_unreachable_error($err)) {
            # a password saved unchecked would pass for the current one,
            # which proves a new mgmt_ip (see above): only root may
            die "cannot check the new password on ONTAP ($where), nothing was changed: only"
                . " root\@pam can save a password ONTAP has not accepted; retry when ONTAP"
                . " answers: $err"
                if !_caller_is_root();
            warn "cannot check the new password on ONTAP, saving it anyway: $err";
            return;
        }
        die "cannot use the new settings ($where), nothing was changed: $err";
    }

    if (!$subsys) {
        my $msg = "subsystem '$eff->{subsystem}' not found in $where";
        die "$msg: not the storage system this storage was set up on? Nothing"
            . " was changed\n"
            if $new_ip;
        warn "$msg (activating the storage creates it)\n";
    }

    return if !$new_ip;

    # the old endpoint may well be gone, which is a reason for the change
    my $old = eval {
        my $old_api = _api($scfg, $storeid);
        $old_api->with_deadline(
            10,
            sub { $old_api->with_timeout(5, sub { $old_api->get_svm_uuid() }) },
        );
    };
    # Only gone, though: one that answers, but not with the SVM (it refuses
    # the stored password, or does not show the SVM), cannot confirm that
    # the new one reaches the same SVM, nor that the stored password is
    # ONTAP's, which is what lets a caller other than root@pam make the
    # change
    if (my $old_err = $@) {
        die "the current mgmt_ip $scfg->{mgmt_ip} answers, but cannot confirm that"
            . " $eff->{mgmt_ip} reaches the same SVM (" . ($old_err =~ s/\s+\z//r) . "):"
            . " only root\@pam can make this change while it does. Nothing was changed\n"
            if !_caller_is_root()
                && !PVE::Storage::OntapNvmeTcp::Api::is_unreachable_error($old_err);
    }
    # the current SVM's UUID is not named: shown to whoever may run the new
    # endpoint, it would let a second try pass this check
    die "mgmt_ip $eff->{mgmt_ip} reaches SVM '$eff->{vserver}' with UUID $uuid,"
        . " the current mgmt_ip $scfg->{mgmt_ip} another one: two SVMs of"
        . " that name, and the new one does not hold this storage's volumes."
        . " Nothing was changed; if the switch is intended (SVM disaster"
        . " recovery), make the current endpoint unreachable first or edit"
        . " mgmt_ip in /etc/pve/storage.cfg\n"
        if defined($old) && $old ne $uuid;
}

# Why an update from $scfg to $eff (see _check_access_update) would send the
# stored ONTAP password somewhere it was not sent before, or undef: to a new
# mgmt_ip ($new_ip), or to the same one without checking its certificate.
# The password is root's, in /etc/pve/priv; a storage update needs only
# Datastore.Allocate on /storage, and TLS verification only binds the
# connection to whatever host name the update gives.
sub _sends_password_elsewhere {
    my ($scfg, $eff, $new_ip) = @_;

    return "changing mgmt_ip sends the stored ONTAP password to $eff->{mgmt_ip}" if $new_ip;
    return "turning verify_ssl off sends the stored ONTAP password without checking"
        . " ONTAP's certificate"
        if ($scfg->{verify_ssl} // 1) && !($eff->{verify_ssl} // 1);

    return undef;
}

# The current password a caller other than root@pam gives to prove a change
# that decides where the stored one is sent (see _check_access_update) is
# compared on the node, where neither ONTAP's lockout of failed logins nor
# its audit log sees it. So that such a user cannot try guesses at the pace
# of the API, each wrong one is logged to the system log with the user, and
# counted for the storage in $ACTIVATE_RUN_DIR: after $PROOF_MISSES within
# $PROOF_WINDOW seconds of the first, no further proof is compared on this
# node until that window ends, the right password included (root@pam needs
# none). Each node counts its own, and a reboot forgets them. Nothing waits
# here: the update runs under PVE's cluster-wide lock on storage.cfg, which
# every other storage change would wait for.
my $PROOF_MISSES = 5;
my $PROOF_WINDOW = 900;

# this process's count of wrong proofs, storeid => [count, first], for when
# the count cannot be kept in $ACTIVATE_RUN_DIR
my %PROOF_MISSED;

# File of the wrong proofs counted for storage $storeid, or undef for an id
# that cannot name one (see _stamp_due)
sub _proof_file {
    my ($storeid) = @_;

    my ($id) = ($storeid // '') =~ m{\A([a-z][a-z0-9\-_.]*[a-z0-9])\z}i;

    return defined($id) ? "$ACTIVATE_RUN_DIR/$id\@password-proof" : undef;
}

# The wrong proofs counted for storage $storeid within the window of the
# first: (count, time of the first), or () when none are. A count dated more
# than a minute ahead (a clock step) has no window left.
sub _proof_misses {
    my ($storeid) = @_;

    my $now = time();
    my @best;
    my $file = _proof_file($storeid);
    my $line = defined($file) ? eval { file_read_firstline($file) } : undef;
    for my $rec ([($line // '') =~ m{\A([0-9]{1,6}) ([0-9]{1,12})\z}],
        $PROOF_MISSED{$storeid} // [])
    {
        my ($n, $first) = @$rec;
        next if !defined($first) || $first > $now + 60 || $now - $first >= $PROOF_WINDOW;
        @best = ($n, $first) if !@best || $n > $best[0];
    }

    return @best;
}

# Compare the password $given by a caller other than root@pam with the one
# $stored for storage $storeid, under the limit above; dies, with $why, the
# change's reason for a proof, and $how, what makes one, when it is not that
# password or no more proofs are compared for now
sub _check_password_proof {
    my ($storeid, $why, $how, $stored, $given) = @_;

    my ($n, $first) = _proof_misses($storeid);
    if (defined($n) && $n >= $PROOF_MISSES) {
        my $mins = int(($first + $PROOF_WINDOW - time() + 59) / 60);
        $mins = 1 if $mins < 1;
        die "$why: $n wrong passwords were given for storage '$storeid' on this node within"
            . " " . int($PROOF_WINDOW / 60) . " minutes, so no more are compared for $mins"
            . " minute(s): retry then, or have root\@pam make the change. Nothing was"
            . " changed\n";
    }
    my $file = _proof_file($storeid);
    if (_same_secret($stored, $given)) {
        delete $PROOF_MISSED{$storeid};
        unlink($file) if defined($n) && defined($file);
        return;
    }

    $n = ($n // 0) + 1;
    $first //= time();
    $PROOF_MISSED{$storeid} = [$n, $first];
    eval {
        die "no file\n" if !defined($file);
        mkdir($ACTIVATE_RUN_DIR, 0700) if !-d $ACTIVATE_RUN_DIR;
        PVE::Tools::file_set_contents($file, "$n $first\n", 0600);
    };
    my $user = eval { PVE::RPCEnvironment::get()->get_user() } // 'unknown';
    eval {
        require PVE::SafeSyslog;
        PVE::SafeSyslog::syslog(
            'warning', '%s',
            "ontapnvme storage plugin: storage '$storeid': user '$user' gave a wrong current"
                . " ONTAP password with a change that needs it ($why); $n of $PROOF_MISSES"
                . " allowed on this node within " . int($PROOF_WINDOW / 60) . " minutes",
        );
    };
    die "$why: the password given with --password is not the storage's current ONTAP"
        . " password; $how. Nothing was changed\n";
}

# Is $given the secret $stored? Compared by their SHA-256, every byte, with
# no early exit at the first difference. $stored is read from its file, as
# bytes; $given comes from the API, as characters, and the file holds those
# as UTF-8 when the secret was set with pvesm (whose arguments are bytes),
# but as Latin-1 when it was set through the API with no character above
# U+00FF (PVE's file_set_contents prints it to a handle with no encoding):
# the bytes of either match.
sub _same_secret {
    my ($stored, $given) = @_;

    my @given = ($given);
    if (utf8::is_utf8($given)) {
        my ($utf8, $latin1) = ($given, $given);
        utf8::encode($utf8);
        @given = ($utf8, utf8::downgrade($latin1, 1) ? $latin1 : $utf8);
    }
    utf8::encode($stored) if utf8::is_utf8($stored);
    my $want = Digest::SHA::sha256($stored);
    my $same = 0;
    for my $v (@given) {
        my $d = Digest::SHA::sha256($v);
        my $diff = 0;
        $diff |= ord(substr($want, $_, 1)) ^ ord(substr($d, $_, 1)) for 0 .. 31;
        $same |= $diff == 0 ? 1 : 0;
    }

    return $same;
}

# Is the user behind this call root@pam (pvesm as root, the API as root@pam,
# not an API token)? Without a PVE RPC environment (a direct call, which
# needs Unix root to read the password file anyway), yes.
sub _caller_is_root {
    my $rpcenv = eval { PVE::RPCEnvironment->can('get') && PVE::RPCEnvironment::get() };
    return 1 if !$rpcenv;
    my $user = eval { $rpcenv->get_user() } // '';

    return $user eq 'root@pam' ? 1 : 0;
}

# The NVMe secrets of storage $storeid, as in its priv files
sub _current_secrets {
    my ($storeid) = @_;

    return { map { ($_->[0] => _read_secret($storeid, $_->[1])) } @NVME_SECRETS };
}

# The NVMe auth settings an update changes, by property name: a secret set
# to another value or deleted ($sensitive, undef for a deleted one; '' sets
# nothing), and nvme_tls turned on or off while a PSK is configured. $have
# holds the current secrets (see _current_secrets).
sub _secret_changes {
    my ($scfg, $update, $delete, $sensitive, $have) = @_;

    my %deleted = map { $_ => 1 } @{$delete // []};
    my %new = %$have;
    for my $s (@NVME_SECRETS) {
        my $prop = $s->[0];
        my $v = $sensitive->{$prop};
        if (defined($v) && $v ne '') {
            $new{$prop} = $v;
        }
        elsif ($deleted{$prop} || (exists($sensitive->{$prop}) && !defined($v))) {
            $new{$prop} = undef;
        }
    }
    my @changed = grep { ($have->{$_} // '') ne ($new{$_} // '') } map { $_->[0] } @NVME_SECRETS;

    my $tls_was = $scfg->{nvme_tls} ? 1 : 0;
    my $tls_is = exists($update->{nvme_tls}) ? ($update->{nvme_tls} ? 1 : 0)
        : $deleted{nvme_tls} ? 0 : $tls_was;
    push @changed, 'nvme_tls'
        if $tls_was != $tls_is && ($have->{nvme_tls_psk} || $new{nvme_tls_psk});

    return @changed;
}

# The warning for an update that changed the NVMe auth settings @$changed of
# storage $storeid ($scfg as updated, its new secrets saved): the host entries
# already on the subsystem keep the secrets and PSK they were added with, as
# the plugin never changes an existing entry (see _ensure_subsystem_and_host),
# and their nodes' next new connections do not match them (refused, or
# without the new authentication) until the per-node procedure re-created
# them. Whether the subsystem has entries is asked of ONTAP, within a few
# seconds: the update hooks run inside PVE's lock on storage.cfg. Without an
# answer, the warning is given anyway; with no entry, none is.
sub _warn_secret_changes {
    my ($storeid, $scfg, $changed) = @_;

    return if !@$changed;
    my $name = $scfg->{subsystem};
    my ($subsys, $hosts) = eval {
        my $api = _api($scfg, $storeid);
        $api->with_deadline(10, sub {
            $api->with_timeout(5, sub {
                my $sub = $api->get_subsystem($name);
                return ($sub, $sub ? $api->list_subsystem_hosts($sub->{uuid}) : []);
            });
        });
    };
    my $err = $@;
    return if !$err && !@{ $hosts // [] };

    my $entries;
    if ($err) {
        chomp $err;
        $entries = "whether subsystem '$name' has host entries could not be checked on ONTAP"
            . " ($err); any it has were";
    }
    else {
        my $n = scalar(@$hosts);
        $entries = "the $n host " . ($n == 1 ? 'entry' : 'entries')
            . " of subsystem '$name' on ONTAP " . ($n == 1 ? 'was' : 'were');
    }
    my $remedy = _host_entry_remedy($scfg, $name, $subsys ? $subsys->{target_nqn} : undef);
    warn "storage '$storeid': " . join(', ', @$changed) . " changed, but $entries NOT changed:"
        . " each keeps the secrets and TLS PSK it was added with. The connections up now go"
        . " on; the next new one of a node (after a reboot or a lost path) uses the new"
        . " settings against an entry that does not have them: it can be refused, or go"
        . " without the authentication now configured. To re-create the entries, $remedy"
        . " (removing an entry cuts its node off every namespace of the subsystem until"
        . " then)\n";
}

# Build the post-update view of $scfg for a reconcile: the hooks receive the
# PRE-update config (verified on PVE 9.1), so a changed key's new value must be
# taken from the update itself or the stale value would be pushed to ONTAP.
sub _effective_scfg {
    my ($scfg, $key, $value, $deleted) = @_;

    my $eff = { %$scfg };
    if ($deleted) {
        delete $eff->{$key};
    }
    else {
        $eff->{$key} = $value;
    }

    return $eff;
}

# $scfg with update $update applied and the keys @$deleted_keys removed
sub _updated_scfg {
    my ($scfg, $update, $deleted_keys) = @_;

    my $new = { %$scfg, %{$update // {}} };
    delete $new->{$_} for @{$deleted_keys // []};

    return $new;
}

# The reconciles of existing ONTAP objects with an option, by option: the
# names of the subs, looked up when they run.
my %RECONCILES = (
    snapshot_policy => '_reconcile_snapshot_policy',
    snapshot_autodelete => '_reconcile_snapshot_autodelete',
);

# run the reconcile of option $key (see %RECONCILES)
sub _reconcile {
    my ($key, @args) = @_;

    return __PACKAGE__->can($RECONCILES{$key})->(@args);
}

# The value of option $key in $scfg as its reconcile applies it: a deleted
# option is its default
sub _reconcile_target {
    my ($key, $scfg) = @_;

    return $key eq 'snapshot_autodelete'
        ? ($scfg->{snapshot_autodelete} ? '1' : '0')
        : ($scfg->{snapshot_policy} || 'none');
}

# Run the reconciles for config keys that must take effect on existing ONTAP
# objects as soon as they change, not only on the next disk operation.
# $update holds the new values, $deleted_keys the removed ones. They run
# inside PVE's lock on storage.cfg, until $hook_end at the latest and for at
# most $RECONCILE_SECS seconds: what is left then is handed to pvestatd on
# this node (see _defer_reconciles), which finishes it from the committed
# configuration, outside the lock. What the hook did is handed to it too,
# for a check once the update is saved: a pass of pvestatd still working
# from the configuration saved before (here, or on another node for an
# update made there) may have brought objects back to the old value
# meanwhile, and the update may not be saved at all.
sub _run_update_reconciles {
    my ($storeid, $scfg, $update, $deleted_keys, $hook_end) = @_;

    my %deleted = map { $_ => 1 } @{$deleted_keys // []};

    # the rest of the update applies too: a reconcile in the same update as
    # a new mgmt_ip or username must reach ONTAP through those
    $scfg = _updated_scfg($scfg, $update, $deleted_keys);

    my @keys = grep { exists $update->{$_} || $deleted{$_} }
        qw(snapshot_policy snapshot_autodelete);
    return if !@keys;

    my $end = time() + $RECONCILE_SECS;
    $end = $hook_end if defined($hook_end) && $hook_end < $end;
    my (@left, %target, @done);
    for my $key (@keys) {
        my $eff = _effective_scfg($scfg, $key, $update->{$key}, $deleted{$key});
        $target{$key} = _reconcile_target($key, $eff);
        if (_reconcile($key, $storeid, $eff, $end)) {
            push @done, $key;
        }
        else {
            push @left, $key;
        }
    }
    # pvestatd checks what was done once the configuration has this
    # update's value (a pass that changes nothing says nothing), and brings
    # the objects back to the configuration if it is never saved. Where no
    # pvestatd polls the storage, only one an earlier update left is taken
    # over, for this update's value.
    my %defer = map { $_ => $target{$_} } @left;
    my $pending = _polled_here($scfg) ? undef : eval { _pending_reconciles($storeid) } // {};
    $defer{$_} = $target{$_} for grep { !$pending || $pending->{$_} } @done;
    return if !%defer;

    my $deferred = eval { _defer_reconciles($storeid, \%defer); 1 };
    return if !@left;
    my $how = join(' ', map {
        my $v = $deleted{$_} ? undef : $update->{$_};
        defined($v) ? "--$_ $v" : "--delete $_";
    } @left);
    my $more = $deferred && _polled_here($scfg)
        ? 'pvestatd on this node finishes it in the background, outside the lock, or'
        : 'to finish it,';
    warn "storage '$storeid': the existing ONTAP objects were not all brought to the new "
        . join(' and ', @left) . " within the time 'pvesm set' may hold the storage"
        . " configuration lock; $more run 'pvesm set $storeid $how' again (each run goes on"
        . " where the last one stopped)\n";
}

# Does pvestatd on this node poll storage $scfg, so that it finishes the
# reconciles left to it (see _resume_reconciles)?
sub _polled_here {
    my ($scfg) = @_;

    return 0 if $scfg->{disable};
    my $nodes = $scfg->{nodes};
    return 1 if ref($nodes) ne 'HASH' || !%$nodes;

    return $nodes->{ PVE::INotify::nodename() } ? 1 : 0;
}

# The reconciles of storage $storeid left to pvestatd, option => { time
# (when it was left), value (the one it was left for, see _reconcile_target;
# undef from a file of an earlier release), maybe (set when the update may
# not have changed the option at all, see on_update_hook) }, in a file under
# $ACTIVATE_RUN_DIR: of this node, like the pvestatd that finishes them, and
# gone at reboot (empty, or absent, when nothing is pending). $edit gets the
# options pending and changes them, under a lock on the file; without, they
# are only read. Dies when the file cannot be used.
sub _pending_reconciles {
    my ($storeid, $edit) = @_;

    my ($id) = ($storeid // '') =~ m{\A([a-z][a-z0-9\-_.]*[a-z0-9])\z}i
        or die "invalid storage ID '" . ($storeid // '') . "'\n";
    my $file = "$ACTIVATE_RUN_DIR/$id\@reconcile-pending";
    return {} if !$edit && !-e $file;

    mkdir($ACTIVATE_RUN_DIR, 0700) if !-d $ACTIVATE_RUN_DIR;
    sysopen(my $fh, $file, O_RDWR | O_CREAT, 0600) or die "cannot open $file: $!\n";
    flock($fh, LOCK_EX) or die "cannot lock $file: $!\n";
    my %pending;
    while (defined(my $line = <$fh>)) {
        my ($key, $time, $value, $maybe) =
            $line =~ m{\A([a-z_]+) ([0-9]+)(?: (\S+))?(?: (maybe))?\s*\z};
        next if !defined($key) || !$RECONCILES{$key};
        $value =~ s/%([0-9A-F]{2})/chr(hex($1))/ge if defined($value);
        $pending{$key} = { time => $time, value => $value, maybe => $maybe ? 1 : 0 };
    }
    return \%pending if !$edit;

    $edit->(\%pending);
    # emptied, not unlinked: another process may have the file open already,
    # waiting for the lock, and would write its entry into an unlinked inode
    if (!%pending) {
        truncate($fh, 0) or die "cannot write $file: $!\n";
        return {};
    }
    my $text = '';
    for my $key (sort keys %pending) {
        my ($time, $value, $maybe) = @{ $pending{$key} }{qw(time value maybe)};
        $text .= "$key $time";
        if (defined($value) && $value ne '') {
            $text .= ' ' . ($value =~ s/([^A-Za-z0-9_.:-])/sprintf('%%%02X', ord($1))/ger);
            $text .= ' maybe' if $maybe;
        }
        $text .= "\n";
    }
    truncate($fh, 0) && sysseek($fh, 0, 0) && syswrite($fh, $text)
        or die "cannot write $file: $!\n";

    return \%pending;
}

# Leave the reconciles of storage $storeid to pvestatd, $targets: option =>
# the value to bring the objects to (see _reconcile_target). With $maybe, the
# update may have left the options as they were (see on_update_hook): such
# an entry never replaces one pending for a value an update did set.
sub _defer_reconciles {
    my ($storeid, $targets, $maybe) = @_;

    my $now = time();
    _pending_reconciles($storeid, sub {
        for my $key (keys %$targets) {
            next if $maybe && $_[0]{$key} && !$_[0]{$key}{maybe};
            $_[0]{$key} = { time => $now, value => $targets->{$key}, maybe => $maybe ? 1 : 0 };
        }
    });
}

# From status() (pvestatd): go on with the reconciles left to it, with the
# configuration $scfg its caller read, starting on objects for at most
# $RECONCILE_SECS seconds. Unlike under the storage.cfg lock of the update
# hooks, a write started by then gets the time ONTAP has to answer it (see
# the client's write_floor): the client sends a write only with that much of
# its budget left, which a budget ending with the last start would leave a
# few seconds for. The update hooks leave a reconcile before PVE saves the
# update, and pvestatd reads storage.cfg once per cycle: a $scfg without the
# value a reconcile was left for may have been read before the update was
# saved, and would bring the objects back to the old value. Such a reconcile
# waits, for $RECONCILE_COMMIT_SECS seconds; after that the update was not
# saved, or was replaced, and the objects are brought to the configuration;
# one left for a deletion the update may not have made (see on_update_hook)
# is dropped then, as the option did not change. A reconcile done is no
# longer pending, unless it was left again meanwhile; it is said in the
# journal when it changed an object (a check of what an update hook did
# usually finds nothing to do).
# One pending for more than $RECONCILE_STUCK_SECS seconds is warned about,
# hourly.
# A pass of another node that read storage.cfg before an update made here
# was saved works from the value before it, and so may one of this node
# during the update. Before each write, under the VM's lock where there is
# one, a pass reads storage.cfg again, and stops short, its entry kept, once
# the value saved there is not the one it applies: no object is written the
# old value after the update was saved, which its check (a pass on the node
# of the update) could miss. A pass may still be sending a write it decided
# on just before the save: an entry left less than $RECONCILE_SECS seconds
# and a write's time ago is not dropped when done, and the next pass (one
# minute later) checks again. A configuration that cannot be read stops no
# pass.
sub _resume_reconciles {
    my ($scfg, $storeid) = @_;

    my $start = time();
    my $pending = _pending_reconciles($storeid);
    return if !%$pending;

    my (@keys, @gone, @unchanged);
    for my $key (sort keys %$pending) {
        my ($time, $value, $maybe) = @{ $pending->{$key} }{qw(time value maybe)};
        # an entry an earlier release left does not say its value
        if (!defined($value) || _reconcile_target($key, $scfg) eq $value) {
            push @keys, $key;
        }
        elsif ($start - $time >= $RECONCILE_COMMIT_SECS) {
            # the update did not delete the option after all: nothing to do
            if ($maybe) {
                push @unchanged, $key;
                next;
            }
            push @keys, $key;
            push @gone, "$key '$value'";
        }
    }
    # only an entry as it was read: one left again meanwhile, for this value
    # or another, is for a later pass
    my $drop = sub {
        my ($keys) = @_;
        _pending_reconciles($storeid, sub {
            my ($p) = @_;
            for my $key (@$keys) {
                my ($was, $now) = ($pending->{$key}, $p->{$key} // next);
                delete $p->{$key}
                    if $now->{time} == $was->{time} && $now->{time} < $start
                    && ($now->{value} // "\0") eq ($was->{value} // "\0")
                    && $now->{maybe} == $was->{maybe};
            }
        });
    };
    $drop->(\@unchanged) if @unchanged;
    return if !@keys;
    warn "storage '$storeid': the configuration does not have the " . join(' and ', @gone)
        . " left to pvestatd " . int($RECONCILE_COMMIT_SECS / 60) . " minutes ago or more"
        . " (the change was not saved, or was replaced): the existing ONTAP objects are"
        . " brought to the configuration instead\n"
        if @gone && _stamp_due($storeid, 'reconcile-gone', 3600);

    my $end = $start + $RECONCILE_SECS;
    my $floor = PVE::Storage::OntapNvmeTcp::Api::write_floor();
    my $rest_end = $end + $floor;
    my (@done, %changed);
    for my $key (@keys) {
        last if time() >= $end;
        my $n = 0;
        my $value = _reconcile_target($key, $scfg);
        my $still = sub {
            my $saved = eval {
                PVE::Cluster::cfs_update(1) if PVE::Cluster->can('cfs_update');
                PVE::Storage::config()->{ids}{$storeid};
            };
            return if ref($saved) ne 'HASH' || _reconcile_target($key, $saved) eq $value;
            die "storage '$storeid': $key '$value' $RECONCILE_REPLACED\n";
        };
        push @done, $key if _reconcile($key, $storeid, $scfg, $end, $rest_end, \$n, $still);
        $changed{$key} = $n;
    }
    # a reconcile that ONTAP keeps refusing, or that never gets through in
    # time, must not go on unnoticed every minute until the next reboot
    my %done = map { $_ => 1 } @done;
    my @stuck = grep {
        my $time = $pending->{$_}{time};
        !$done{$_} && $start >= $time && $start - $time > $RECONCILE_STUCK_SECS
    } @keys;
    if (@stuck && _stamp_due($storeid, 'reconcile-stuck', 3600)) {
        my ($oldest) = sort { $a <=> $b } map { $pending->{$_}{time} } @stuck;
        warn "storage '$storeid': the existing ONTAP objects are still not all brought to the "
            . join(' and ', @stuck) . " of the configuration, " . int(($start - $oldest) / 60)
            . " minutes after the change; pvestatd goes on every minute. Check this journal"
            . " for the objects that fail and whether ONTAP answers, or run 'pvesm set"
            . " $storeid' with the same value again\n";
    }
    return if !@done;

    # a pass of another node may still be sending a write it decided on
    # before the update was saved: one more pass then (a time ahead is a
    # clock step)
    my @drop = grep {
        my $time = $pending->{$_}{time};
        $start - $time >= $RECONCILE_SECS + $floor || $time > $start + 60
    } @done;
    $drop->(\@drop) if @drop;
    my @changed = grep { $changed{$_} } @done;
    warn "storage '$storeid': the existing ONTAP objects were brought to the "
        . join(' and ', @changed) . " of the configuration\n"
        if @changed;
}

sub on_update_hook {
    my ($class, $storeid, $scfg, %param) = @_;

    my $hook_end = time() + $UPDATE_HOOK_SECS;

    # PVE before storage API 13 passes only the new values: the access check
    # needs the current configuration as well. A deleted sensitive option
    # comes as one set to undef.
    my $current = eval { PVE::Storage::config()->{ids}{$storeid} };
    die "cannot read the configuration of storage '$storeid' to check the"
        . " change\n"
        if ref($current) ne 'HASH';
    # It does not say which other options the update deletes either (PVE
    # takes its 'delete' parameter out first): a --delete of verify_ssl or
    # svm_scoped is not tried on ONTAP here, one of svm_capacity not refused,
    # one of nvme_tls not warned about, nor one of nvme_tls_psk that leaves
    # nvme_tls on refused, as it cannot be told from one of both (it is
    # warned about below), and the reconciles below see only the values set
    # (see _defer_deleted_reconciles).
    _check_svm_capacity_update($current, $scfg, []);
    my @deleted_secrets = grep { !defined($param{$_}) } keys %param;
    _check_access_update($storeid, $current, $scfg, \@deleted_secrets, \%param);
    my $secrets = _current_secrets($storeid);
    _check_new_secrets(\%param, $secrets);
    _check_tls_psk($current, $scfg, undef, \%param, $secrets);
    warn "storage '$storeid': nvme_tls_psk is deleted, and this PVE release (storage API 12)"
        . " does not tell the plugin whether nvme_tls is deleted with it. If nvme_tls stays,"
        . " the storage connects WITHOUT TLS while an NVMe TLS PSK is in a node's kernel"
        . " keyring, and fails to activate where none is (after a reboot): run 'pvesm set"
        . " $storeid --nvme_tls 0', or set nvme_tls_psk again\n"
        if exists($param{nvme_tls_psk}) && !defined($param{nvme_tls_psk})
        && $current->{nvme_tls} && !exists($scfg->{nvme_tls});

    my @changed = _secret_changes($current, $scfg, \@deleted_secrets, \%param, $secrets);

    # the deleted secrets are this hook's $delete: their files must go, or
    # connects and new host entries would go on using them. A deleted password
    # was refused above.
    _apply_sensitive_updates($storeid, \%param, \@deleted_secrets);
    _invalidate_api_cache($storeid);

    _warn_secret_changes($storeid, _updated_scfg($current, $scfg, []), \@changed);
    _run_update_reconciles($storeid, $current, $scfg, [], $hook_end);
    _defer_deleted_reconciles($storeid, $current, $scfg);

    return;
}

# For on_update_hook, which is not told what an update deletes: an option
# with a reconcile that the configuration $current sets to other than its
# default, and the update $update does not set, may be deleted. pvestatd on
# this node reconciles it once the saved configuration shows it deleted, and
# drops it when, after the time a save takes, the configuration still has it
# (see _resume_reconciles): the objects are changed only for a deletion that
# was saved. Without a pvestatd here that polls the storage, a warning says
# how to apply such a deletion at once.
sub _defer_deleted_reconciles {
    my ($storeid, $current, $update) = @_;

    my %maybe;
    for my $key (sort keys %RECONCILES) {
        next if exists($update->{$key});
        my $default = _reconcile_target($key, {});
        $maybe{$key} = $default if _reconcile_target($key, $current) ne $default;
    }
    return if !%maybe;

    my $scfg = _updated_scfg($current, $update, []);
    return if _polled_here($scfg) && eval { _defer_reconciles($storeid, \%maybe, 1); 1 };

    my @keys = sort keys %maybe;
    warn "storage '$storeid': this PVE release does not tell the plugin which options an"
        . " update deletes: if this one deletes " . join(' or ', @keys) . ", the existing"
        . " ONTAP objects keep the old setting, as pvestatd on this node cannot reconcile"
        . " them; to apply it at once, run 'pvesm set $storeid "
        . join(' ', map { "--$_ $maybe{$_}" } @keys) . "' instead\n";
}

sub on_update_hook_full {
    my ($class, $storeid, $scfg, $update, $delete, $sensitive) = @_;

    my $hook_end = time() + $UPDATE_HOOK_SECS;

    # PVE refuses an option both set and deleted, but not a sensitive one: it
    # comes set in $sensitive and in $delete as well, and the secret would be
    # saved, then its file removed. What is wanted cannot be told: refused
    # first, as PVE refuses the others.
    for my $k (sort @{$delete // []}) {
        die "cannot set and delete property '$k' at the same time\n"
            if defined(($sensitive // {})->{$k});
    }

    # before anything is written: PVE saves the configuration only if this
    # hook returns
    _check_svm_capacity_update($scfg, $update, $delete);
    _check_access_update($storeid, $scfg, $update, $delete, $sensitive);
    my $secrets = _current_secrets($storeid);
    _check_new_secrets($sensitive // {}, $secrets);
    _check_tls_psk($scfg, $update, $delete // [], $sensitive // {}, $secrets);
    my @changed = _secret_changes($scfg, $update, $delete, $sensitive // {}, $secrets);

    _apply_sensitive_updates($storeid, $sensitive, $delete);
    _invalidate_api_cache($storeid);

    _warn_secret_changes($storeid, _updated_scfg($scfg, $update, $delete), \@changed);
    _run_update_reconciles($storeid, $scfg, $update, $delete, $hook_end);

    return;
}

# Is $storeid defined in storage.cfg as stored in pmxcfs? Only a successful
# read that lacks the id says no; a failed read counts as yes, the cautious
# answer for on_delete_hook.
sub _storage_cfg_has {
    my ($storeid) = @_;

    # PVE::Storage loads this plugin, so it is there at run time
    my $ids = eval { PVE::Storage::config()->{ids} };

    return ref($ids) eq 'HASH' ? ($ids->{$storeid} ? 1 : 0) : 1;
}

sub on_delete_hook {
    my ($class, $storeid, $scfg) = @_;

    # PVE also calls this hook to roll back a 'pvesm add' whose activation
    # failed. That storage was never written to storage.cfg, so nothing can
    # reach the secrets on_add_hook just saved: drop them without asking
    # ONTAP, which may well be what failed.
    if (_storage_cfg_has($storeid)) {
        _check_empty_before_delete($class, $storeid, $scfg);
    }

    _delete_secret($storeid, $_) for qw(pw dhchap dhchapc tlspsk);

    _invalidate_api_cache($storeid);
    _forget_run_files($storeid);

    return;
}

# Remove what this node keeps under $ACTIVATE_RUN_DIR for storage $storeid,
# which is being removed: its activation stamp and its files '<id>@<what>'
# (rate limits of warnings and sweeps, reconciles left to pvestatd, the
# count of wrong password proofs). A storage added again under this ID would
# otherwise find its sweeps and warnings not yet due, for up to an hour, and
# reconciles left for a storage that is gone. Best effort, and of this node
# only: the other nodes keep theirs until they expire or the node reboots.
sub _forget_run_files {
    my ($storeid) = @_;

    my ($id) = ($storeid // '') =~ m{\A([a-z][a-z0-9\-_.]*[a-z0-9])\z}i;
    return if !defined($id);

    _forget_activation($id);
    delete $PROOF_MISSED{$id};
    delete $STAMP_SEEN{$_} for grep { index($_, "$id\@") == 0 } keys %STAMP_SEEN;

    opendir(my $dh, $ACTIVATE_RUN_DIR) or return;
    my @entries = readdir($dh);
    closedir($dh);
    for my $entry (@entries) {
        # as _stamp_due names them; the capture untaints the name
        my ($name) = $entry =~ m{\A(\Q$id\E\@[A-Za-z0-9.:_-]+)\z} or next;
        unlink("$ACTIVATE_RUN_DIR/$name");
    }

    return;
}

# Refuse to drop the credentials while volumes still exist: without the
# password the plugin can no longer manage them and the data is stranded on
# ONTAP. When ONTAP cannot be reached at all the check is skipped, so a dead
# storage definition can still be removed. When ONTAP answers but refuses the
# listing (bad password, a role missing a privilege, wrong LIF), the volumes
# are most likely still there: refuse, and say how to get out of it. An
# ONTAP that answers with a server error (5xx: a takeover, an overloaded
# management gateway) or as too busy (429) is alive too, and its volumes most
# likely there: refused as well, but the account is not blamed. The listing
# runs under PVE's lock on storage.cfg, whose code pmxcfs aborts after 60 s:
# it gets $DELETE_CHECK_SECS seconds. Only an API no connection could be
# opened to counts as unreachable, once asked again after a second (a LIF
# moving): one that took the connection and did not answer in time, or not
# all of it, is alive and refuses the removal, as does a listing the time
# budget or the lock's alarm cut.
sub _check_empty_before_delete {
    my ($class, $storeid, $scfg) = @_;

    my $end = time() + $DELETE_CHECK_SECS;
    my $list = sub {
        return PVE::Storage::OntapNvmeTcp::Api::lock_budget(
            $end - time(),
            sub { $class->list_images($storeid, $scfg, undef, undef, {}) },
        );
    };
    my $vols = eval { $list->() };
    if ($@ && _no_connection($@) && $end - time() > $ACTIVATE_GET_TIMEOUT) {
        _pause(1);
        $vols = eval { $list->() };
    }
    if (my $err = $@) {
        chomp $err;
        my $status = PVE::Storage::OntapNvmeTcp::Api::error_http_status($err);
        my $by_hand = "to remove the storage anyway, delete its section from"
            . " /etc/pve/storage.cfg and the files"
            . " /etc/pve/priv/storage/$storeid.{pw,dhchap,dhchapc,tlspsk}"
            . " by hand\n";
        die "cannot remove storage '$storeid': ONTAP did not finish the volume listing in"
            . " time, so it is unknown whether disks remain on ONTAP ($err). Retry when it"
            . " answers faster; $by_hand"
            if _lock_alarm($err) || PVE::Storage::OntapNvmeTcp::Api::is_budget_error($err)
            || (PVE::Storage::OntapNvmeTcp::Api::is_unreachable_error($err)
                && !_no_connection($err));
        die "cannot remove storage '$storeid': ONTAP answered the volume listing"
            . " with a server error, or as too busy to take it, so it is unknown whether"
            . " disks remain on ONTAP ($err). Retry once its API answers normally again"
            . " (after a takeover or giveback, for example); $by_hand"
            if defined($status) && ($status >= 500 || $status == 429);
        die "cannot remove storage '$storeid': ONTAP answered but refused the"
            . " volume listing, so it is unknown whether disks remain on ONTAP"
            . " ($err). Fix the account (its password with 'pvesm set"
            . " $storeid --password', or its role or management LIF on ONTAP)"
            . " and retry; $by_hand"
            if defined($status);
        warn "cannot verify storage '$storeid' is empty, removing it anyway:"
            . " $err\n";
    }
    elsif ($vols && @$vols) {
        die "storage '$storeid' still has " . scalar(@$vols)
            . " volume(s) on ONTAP - delete all disks before removing the"
            . " storage\n";
    }

    return;
}

# =====================================================================
# Volume operations
# =====================================================================

sub parse_volname {
    my ($class, $volname) = @_;

    # A regular disk (vm-N-disk-M), a base/template image (base-N-disk-M), or a
    # linked clone in PVE's compound form base-B-disk-J/vm-V-disk-I (the part
    # before '/' names the backing base image). Returns the *child* as $name so
    # all the ONTAP name mapping operates on the actual volume.
    if ($volname =~ m!^(?:(base-([0-9]+)-disk-[0-9]+)/)?((vm|base)-([0-9]+)-disk-([0-9]+))$!) {
        my $basename = $1;                        # base-B-disk-J or undef
        my $basevmid = $2;                        # B or undef
        my $name = $3;                            # the actual volume name
        my $isBase = ($4 eq 'base') ? 1 : undef;
        my $vmid = $5;
        return ('images', $name, $vmid, $basename, $basevmid, $isBase, 'raw');
    }
    if ($volname =~ m/^(vm-([0-9]+)-cloudinit)$/) {
        return ('images', $1, $2, undef, undef, undef, 'raw');
    }
    # A VM state volume: PVE names it vm-N-state-<snapshot name> or
    # vm-N-state-suspend-<date>, letters, digits, '_' and '-' only. Nothing
    # else may pass: the name goes into ONTAP queries, where '*', '|', '!',
    # '<', '>' and '..' are operators, so a name a VM's user attaches as
    # vm-<own VMID>-state-x|*<another disk> would find another VM's volume
    if ($volname =~ m/^(vm-([0-9]+)-state-$STATE_SUFFIX_RE)\z/) {
        return ('images', $1, $2, undef, undef, undef, 'raw');
    }
    if ($volname =~ m/^(vm-([0-9]+)-fleece-[0-9]+)$/) {
        return ('images', $1, $2, undef, undef, undef, 'raw');
    }

    die "unable to parse ONTAP NVMe volume name '$volname'\n";
}

# Device $dev of namespace $ns, found by its UUID, as _volume_device may use
# it. One seen through a subsystem that is not the storage's (see
# _foreign_subsysnqn) is the namespace's while ONTAP maps it there (a disk
# handed off by an earlier release), which is then noted in $entry (its
# %NS_CACHE entry) for the path() that follows; it is also used when the
# maps cannot be read. When ONTAP no longer maps it there, it is a device
# left behind after the namespace was moved to another subsystem
# (ontapnvme-move) by a change notification that did not arrive: its I/O
# fails, and the kernel does not attach the namespace through the subsystem
# it is mapped to now while it knows its IDs. Every live controller of that
# subsystem is then asked to rescan, which drops it: without native
# multipath (nvme_core.multipath=N) each path is a device of its own, under
# one controller, and all of them must go. Once none is left, the
# namespace's device through the storage's subsystem is returned, or undef
# while there is none (the caller then waits for it as for any device not
# visible yet). One still there after $STALE_DEV_WAIT seconds dies with the
# remedy.
sub _stale_dev_check {
    my ($scfg, $storeid, $api, $ns, $dev, $entry) = @_;

    my $nqn = _foreign_subsysnqn($scfg, $storeid, $dev) // return $dev;
    # ONTAP names its subsystems' NQNs ...:subsystem.<name>
    my ($sname) = $nqn =~ m{:subsystem\.([^:]+)\z} or return $dev;
    my $maps = eval {
        $api->with_timeout(
            $ACTIVATE_GET_TIMEOUT, sub { $api->get_namespace_subsystem_map($ns->{uuid}) },
        );
    };
    die $@ if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($@);
    return $dev if $@ || ref($maps) ne 'ARRAY';
    if (grep { ref($_) eq 'HASH' && ($_->{subsystem}{name} // '') eq $sname } @$maps) {
        $entry->{mapped_nqn} = $nqn if $entry;
        return $dev;
    }

    my ($name) = $dev =~ m{\A/dev/(nvme[0-9]+n[0-9]+)\z};
    my @ctrls = _subsys_nqn_ctrls($nqn, $name);
    _ns_rescan_ctrls(@ctrls);
    my $end = Time::HiRes::time() + $STALE_DEV_WAIT;
    while (1) {
        my @devs = _find_devs_by_sysfs($ns->{uuid});
        my @left = grep { _dev_subsysnqn(s{\A/dev/}{}r) eq $nqn } @devs;
        if (!@left) {
            my ($now) = grep { !defined(_foreign_subsysnqn($scfg, $storeid, $_)) } @devs;
            return $now;
        }
        if (Time::HiRes::time() >= $end) {
            die "namespace '$ns->{name}' is no longer mapped to subsystem '$sname' on ONTAP,"
                . " but this node still shows it as " . join(', ', @left) . " through that"
                . " subsystem ($nqn): its device through subsystem '$scfg->{subsystem}' appears"
                . " only once " . (@left > 1 ? 'those are' : 'that one is') . " gone. "
                . (@ctrls
                    ? 'Run ' . join(' and ', map { "'nvme ns-rescan /dev/$_'" } @ctrls)
                        . ' on this node, then try again'
                    : "That subsystem has no live controller here to drop it: once one is back,"
                        . " run 'nvme ns-rescan' on it, then try again")
                . "\n";
        }
        Time::HiRes::sleep(0.5);
    }
}

# The device of volume $ontap_name on this node; dies with the reason when
# there is none: the namespace is not on ONTAP or not online there, the
# management API refused the lookup, or does not answer and the device
# cannot be found in-band (see _find_dev_inband), or the namespace has no
# device here. For an online namespace not visible yet (a migration target,
# a namespace just mapped), the portals without a path are connected, each
# at most every $HEAL_INTERVAL seconds on the node unless $force says
# otherwise (a value, or code asked only then), its subsystem's namespaces
# rescanned and the device awaited with backoff (1+2+4+8 s), as long as
# this node has a path to the subsystem at all. $verify (activation)
# resolves the volume's name again whatever this process cached (see
# %NS_CACHE), unless it created the namespace a moment ago, or saw it
# online again after restoring its volume: the VM a rollback starts must
# not depend on a management API that is slow right after the restore.
sub _volume_device {
    my ($scfg, $storeid, $ontap_name, $force, $verify) = @_;

    my $key = "$storeid/$ontap_name";

    # this process resolved the namespace a moment ago, or created it: match
    # it to its device by UUID without asking ONTAP again. An entry another
    # process wrote (this one forked from it) or an older one can name the
    # namespace that carried the name before a rename, now another disk (see
    # %NS_CACHE): the name is resolved again then.
    my $cached = $NS_CACHE{$key};
    if ($cached && ($cached->{pid} // 0) == $$) {
        my $now = time();
        my ($created) = sort { $b <=> $a } grep { defined } @$cached{qw(created restored)};
        my $fresh = defined($created) && $now >= $created && $now - $created < $FRESH_SECS;
        my $recent = !$verify && defined($cached->{time}) && $now >= $cached->{time}
            && $now - $cached->{time} < $NS_CACHE_TTL;
        if ($fresh || $recent) {
            my $dev = _find_nvme_device_for_namespace($cached->{uuid});
            # one seen through another subsystem only once ONTAP confirmed
            # the namespace is mapped there (see _stale_dev_check)
            my $foreign = $dev ? _foreign_subsysnqn($scfg, $storeid, $dev) : undef;
            return $1 if $dev && $dev =~ m{\A(/dev/nvme[0-9]+n[0-9]+)\z}
                && (!defined($foreign) || ($cached->{mapped_nqn} // '') eq $foreign);
        }
    }

    # While the management API does not answer (see check_connection), or
    # gives no usable answer to the lookup, the device is found without it
    # (see _find_dev_inband): a VM can start on a node connected to the
    # storage. A refusal (credentials, role) is reported as before.
    my ($api, $ns, $rest_err);
    if (!_api_down($scfg, $storeid)) {
        $api = _api($scfg, $storeid);
        $ns = eval {
            $api->with_timeout(
                $ACTIVATE_GET_TIMEOUT,
                sub { _find_ns_for_volume($api, $ontap_name) },
            );
        };
        if ($rest_err = $@) {
            die $rest_err if !_ontap_unavailable($rest_err);
            _mark_api_down($scfg, $storeid);
            $api = undef;
        }
    }
    if (!$api) {
        my $dev = eval { _find_dev_inband($scfg, $storeid, $ontap_name) };
        my $err = $@;
        return $dev if !$err;
        die $err if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
        chomp($err);
        die "$err\n" if !defined($rest_err);
        chomp($rest_err);
        # An API that took the request and did not answer within
        # $ACTIVATE_GET_TIMEOUT seconds may only be slow (ONTAP right after a
        # restore, an array under load): with the device not found in-band
        # either, it is asked once more, with the client's own timeout and
        # $INBAND_TIMEOUT seconds in all, before the VM start fails. One that
        # no connection opens to is not.
        die "$err (ONTAP: $rest_err)\n" if !_answer_timed_out($rest_err);
        $api = _api($scfg, $storeid);
        $ns = eval {
            $api->with_deadline($INBAND_TIMEOUT, sub { _find_ns_for_volume($api, $ontap_name) });
        };
        if (my $again = $@) {
            die $again if !_ontap_unavailable($again);
            chomp($again);
            die "$err (ONTAP: $rest_err; asked again: $again)\n";
        }
        # it answers after all
        delete $API_DOWN{$storeid} if defined($storeid);
    }
    # what ONTAP answers for the name replaces what this process knew,
    # before anything can fail: a path() that follows must not answer from
    # an entry the lookup just showed stale
    my $old = $NS_CACHE{$key};
    if (!$ns) {
        delete $NS_CACHE{$key};
        die "namespace not found in volume '$ontap_name'\n";
    }
    $NS_CACHE{$key} = {
        uuid => $ns->{uuid},
        name => $ns->{name},
        pid => $$,
        time => time(),
        ($old && $old->{created} && ($old->{pid} // 0) == $$
            && ($old->{uuid} // '') eq ($ns->{uuid} // '')
            ? (created => $old->{created})
            : ()),
    };

    # an ONTAP-side offline namespace (admin action; a full volume or
    # aggregate on some releases, not on ONTAP 9.18.1, where the namespace
    # stays online and its writes are refused) never produces a host device:
    # name the actual cause instead of letting QEMU fail later on a
    # meaningless missing-device error
    my $state = $ns->{status}{state} // '';
    die "namespace '$ns->{name}' is $state on ONTAP - fix the cause (volume/"
        . "aggregate space, admin state) and bring its volume online there\n"
        if $state && $state ne 'online';

    my $dev = _find_nvme_device_for_namespace($ns->{uuid});
    $dev = _stale_dev_check($scfg, $storeid, $api, $ns, $dev, $NS_CACHE{$key}) if $dev;
    my $failed;

    if (!$dev) {
        # not visible yet (typical on a live-migration target): connect the
        # portals without a path, rescan the subsystem's namespaces (a lost
        # change notification), then poll with backoff - LIF failover or
        # kernel device registration can easily exceed a fixed 2s wait
        # under load. A namespace ID ONTAP reused can take the kernel a
        # second scan to attach the new namespace.
        my $nqn = _known_target_nqn($scfg, $storeid);
        $force = $force->() if ref($force) eq 'CODE';
        $failed = _nvme_connect_missing($scfg, $api, $storeid, $nqn, $force);
        # no path left to wait for: what failed is the answer, where the
        # device that cannot show up would only hide it
        die "NVMe device for namespace '$ns->{name}' (uuid=$ns->{uuid}) not"
            . " visible: this node has no path to subsystem '$scfg->{subsystem}'"
            . (defined($failed) ? ", and connecting failed: $failed\n" : "\n")
            if !_paths_up($scfg, $nqn);
        _nvme_ns_rescan($scfg, $nqn);
        for my $wait (1, 2, 4, 8) {
            _pause($wait);
            $dev = _find_nvme_device_for_namespace($ns->{uuid});
            # never one left under a subsystem ONTAP no longer maps the
            # namespace to: another path's device of it may show up first
            $dev = _stale_dev_check($scfg, $storeid, $api, $ns, $dev, $NS_CACHE{$key}) if $dev;
            last if $dev;
            _nvme_ns_rescan($scfg, $nqn) if $wait == 2;
        }
    }

    # failing here with the real problem beats handing out a path that QEMU
    # later reports as an obscure open/ENOENT error
    if (!$dev) {
        my @not_live = defined($failed)
            ? ()
            : _paths_not_live($scfg, _known_target_nqn($scfg, $storeid));
        die "NVMe device for namespace '$ns->{name}' (uuid=$ns->{uuid}) not"
            . " visible on this node after fabric rescan - "
            . (defined($failed) ? "connecting the portals without a path failed: $failed\n"
                : @not_live ? "no path to subsystem '$scfg->{subsystem}' is live on this node,"
                    . " the kernel is bringing them back: " . join(', ', @not_live) . "\n"
                : "check NVMe/TCP connectivity to the ONTAP data LIFs\n");
    }

    # safety: untaint device path (pvedaemon runs with -T). Strict, \z-anchored
    # whitelist - only a real NVMe namespace device, never a traversal (`..`)
    # or trailing-newline-bearing value.
    die "unexpected device path '$dev' for namespace '$ns->{name}'\n"
        if $dev !~ m{\A(/dev/nvme[0-9]+n[0-9]+)\z};

    return $1;
}

# Should path() force connecting the portals without a path of storage
# $storeid (see _nvme_ensure_connected)? Once per $HEAL_INTERVAL seconds and
# storage in a process: a VM start, whose cloud-init drive and saved RAM
# state path() looks up before activation, gets its attempt at once, while a
# 'qm rescan' of many disks on a node that cannot reach the storage does not
# pay one per disk.
sub _path_force {
    my ($storeid) = @_;

    my $last = $PATH_FORCED{$storeid};
    my $now = time();
    return 0 if defined($last) && $now >= $last && $now - $last < $HEAL_INTERVAL;
    $PATH_FORCED{$storeid} = $now;

    return 1;
}

# The path path() answers with for volume $ontap_name of storage $storeid
# when it has no device on this node: unique to the volume, the same on
# every call, and never a device. Nothing creates $UNAVAILABLE_DIR, so
# whatever opens the path, or would create a file there (qemu-img, a
# restore, QEMU saving RAM state), fails with "No such file or directory"
# instead of writing a file into /dev.
sub _unavailable_path {
    my ($storeid, $ontap_name) = @_;

    my @parts;
    for my $part ($storeid, $ontap_name) {
        my $p = $part // '';
        $p =~ s/[^A-Za-z0-9._-]/_/g;
        $p = "_$p" if $p =~ m{\A\.*\z}; # never '', '.' or '..'
        # untainted by capture (pvedaemon runs with -T)
        push @parts, $p =~ m{\A([A-Za-z0-9._-]+)\z} ? $1 : '_';
    }

    return "$UNAVAILABLE_DIR/$parts[0]/$parts[1]";
}

# The device of a volume for PVE, which also calls this for what it does not
# use for I/O: the owner and type of a volume it removes ('pvesm free', the
# GUI's Remove, which call it before free_image), the disks 'qm rescan'
# lists, the owner of the disks of a VM it destroys. These must work for a
# volume whose namespace is missing, offline or not visible here, or one
# PVE could not even remove. So path() does not die then: it warns and
# answers with a placeholder that is never a device (see _unavailable_path),
# with the owner and type in list context. Whatever PVE uses for I/O it
# activates first, and activate_volume makes the same checks loudly; QEMU
# never gets the placeholder (see qemu_blockdev_options). One exception:
# qemu-server writes a VM's cloud-init drive to the path() it asked before
# activating anything, and when that volume is missing on ONTAP it allocates
# a new one and still writes to the earlier answer. That start fails safely
# ('qemu-img dd' finds no such file, nothing is written into /dev), and the
# next one finds the new volume; a stricter path() after the allocation
# would not help, as the string is not asked for again. A namespace this
# process just created (see $FRESH_SECS) is the exception: who created it is
# about to write to it, so path() dies as activation would.
sub path {
    my ($class, $scfg, $volname, $storeid, $snapname) = @_;

    # an ONTAP snapshot has no device of its own: answering with the live
    # namespace made a full clone "from a snapshot" copy today's data.
    # volume_has_feature offers no snapshot reads, so PVE asks for none; this
    # also covers qemu_blockdev_options ('snapshot-name')
    _refuse_snapshot_read($snapname);

    my ($vtype, $name, $vmid) = $class->parse_volname($volname);
    die "internal error: path() of volume '$volname' without a storage ID\n"
        if !defined($storeid) || $storeid eq '';
    _debug($scfg, 2, "path($volname, storeid=$storeid)");
    my $ontap_name = _pve_to_ontap($name, _prefix($scfg));

    my $entry = $NS_CACHE{"$storeid/$ontap_name"} // {};
    my $created = ($entry->{pid} // 0) == $$ ? $entry->{created} : undef;
    my $fresh = defined($created) && time() - $created < $FRESH_SECS;

    my $dev = eval {
        _volume_device(
            $scfg, $storeid, $ontap_name, $fresh ? 1 : sub { _path_force($storeid) },
        );
    };
    if (my $err = $@) {
        # an abort of the task ends it here too: a placeholder would let a
        # VM start go on, to fail later with a qemu-img or QEMU error (PVE
        # resolves the cloud-init drive and the RAM state through path()
        # before it activates any volume)
        die $err if $fresh || PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
        chomp $err;
        my $placeholder = _unavailable_path($storeid, $ontap_name);
        $UNAVAILABLE{$placeholder} = $err;
        warn "storage '$storeid': volume '$volname' has no device on this node ($err);"
            . " answering with $placeholder, which never exists\n";
        return wantarray ? ($placeholder, $vmid, $vtype) : $placeholder;
    }

    return wantarray ? ($dev, $vmid, $vtype) : $dev;
}

# Kept as an override: the base implementation would build a path under
# $scfg->{path}, which this storage does not have. A namespace is only found
# through the storage's ONTAP credentials, which take its storage ID, and
# filesystem_path() gets none, so it cannot resolve anything. Every base
# method that calls it is overridden here, except prune_backups, for backup
# content this storage does not offer.
sub filesystem_path {
    my ($class, $scfg, $volname, $snapname) = @_;

    _refuse_snapshot_read($snapname);

    die "filesystem_path() is not supported by the ONTAP NVMe/TCP plugin"
        . " (volume '" . ($volname // '') . "'): resolving a namespace needs"
        . " the storage ID, use path()\n";
}

# Snapshots live on ONTAP (volume_qemu_snapshot_method is 'storage'): PVE
# only renames snapshots for its volume-chain mode, never used here. Without
# this stub such a call would fall through to the base implementation, which
# renames files.
sub rename_snapshot {
    my ($class, $scfg, $storeid, $volname, $source_snap, $target_snap) = @_;

    die "renaming a snapshot is not supported by the ONTAP NVMe/TCP plugin\n";
}

# The next free disk name of $vmid, picked from the FlexVols that hold one
# rather than from list_images (the base implementation): list_images reports
# namespaces, so a FlexVol left without one - an interrupted allocation, a
# free that removed the namespace but failed on the volume, a foreign volume
# under our prefix - was invisible to it, its name was proposed again and
# every later allocation of the VM failed on ONTAP's duplicate name. Every
# disk list_images reports lives in such a FlexVol, so nothing is lost. A
# deleted volume ONTAP parks in its recovery queue is renamed with a suffix
# (<name>_<id>) and no longer holds the name: the anchored match skips it.
sub find_free_diskname {
    my ($class, $storeid, $scfg, $vmid, $fmt, $add_fmt_suffix) = @_;

    my $api = _api($scfg, $storeid);
    my $prefix = _prefix($scfg);

    my @taken;
    for my $kind (qw(vm base)) {
        my $vols = $api->list_volumes_create_time("${prefix}${kind}_${vmid}_disk_*");
        for my $v (@{$vols // []}) {
            my $vn = $v->{name} // next;
            next if $vn !~ m/^\Q$prefix\E(?:vm|base)_\Q$vmid\E_disk_[0-9]+$/;
            push @taken, _ontap_to_pve($vn, $prefix);
        }
    }

    return PVE::Storage::Plugin::get_next_vm_diskname(
        \@taken, $storeid, $vmid, $fmt, $scfg, $add_fmt_suffix,
    );
}

sub alloc_image {
    my ($class, $storeid, $scfg, $vmid, $fmt, $name, $size) = @_;

    die "unsupported format '$fmt' - only raw is supported\n"
        if $fmt && $fmt ne 'raw';

    # like the core plugins: the volume is named after the VMID in $name but
    # joins the CG of $vmid, so another VM's name would put the disk in the
    # wrong VM's snapshots and rollbacks
    die "illegal name '$name' - should be 'vm-$vmid-*'\n"
        if $name && $name !~ m/^vm-\Q$vmid\E-/;

    _debug($scfg, 1, "alloc_image($storeid, vmid=$vmid, size=$size)");

    # PVE allocates under its storage lock (see $LOCK_BUDGET)
    my $started = time();
    my $until = $started + $LOCK_HOLD_SECS;
    local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END =
        PVE::Storage::OntapNvmeTcp::Api::lock_end($LOCK_BUDGET);

    my $api = _api($scfg, $storeid);
    my $prefix = _prefix($scfg);
    my ($vol_name, $pve_name, $state);

    if ($name && $name =~ m/^vm-[0-9]+-state-/) {
        # the same names parse_volname takes, nothing ONTAP would read as
        # a query operator
        die "invalid VM state volume name '$name'\n"
            if $name !~ m/^vm-[0-9]+-state-$STATE_SUFFIX_RE\z/;
        $vol_name = _pve_to_ontap($name, $prefix);
        $pve_name = $name;
        $state = 1;
    }
    elsif ($name && $name =~ m/^vm-[0-9]+-fleece-[0-9]+$/) {
        # vzdump picks the name and keeps using it: honour it exactly, never
        # pick another one for it
        $vol_name = _pve_to_ontap($name, $prefix);
        $pve_name = $name;
    }
    elsif ($name) {
        my $ontap = _pve_to_ontap($name, $prefix);
        my ($vid, $idx) = _parse_ontap_disk_name($ontap, $prefix);
        die "invalid namespace name '$name'\n" if !defined($vid);
        if ($idx eq 'cloudinit') {
            $vol_name = $ontap; # already: ${prefix}vm_103_cloudinit
        }
        else {
            $vol_name = _ontap_name($vid, $idx, $prefix);
        }
        $pve_name = _ontap_to_pve($vol_name, $prefix);
    }
    else {
        $pve_name = $class->find_free_diskname($storeid, $scfg, $vmid, 'raw');
        $vol_name = _pve_to_ontap($pve_name, $prefix);
    }

    # RAM state, cloud-init drives and fleecing images stay out of the VM's
    # consistency group and its schedule, so they get no snapshot reserve
    # from it (see _cg_exempt); an explicit snapshot_reserve of the storage
    # still applies to RAM state and cloud-init drives. A fleecing image is
    # scratch space for one backup: no reserve even when the storage sets
    # one, and nothing that would only matter for snapshots.
    my $exempt = _cg_exempt($vol_name, $prefix);
    my $fleece = _is_fleece($vol_name, $prefix);
    my %create_opts = _vol_create_opts($scfg, $exempt);
    $create_opts{snapshot_reserve} = 0 if $fleece;
    my $mark = $create_opts{comment} = _create_mark();

    # a fleecing image left over from an interrupted backup holds the name
    # (vzdump removes the leftovers it recorded before allocating)
    die "fleecing image '$name' already exists on ONTAP (volume '$vol_name'),"
        . " left over from an earlier backup: remove it with 'pvesm free"
        . " $storeid:$name' and retry\n"
        if $fleece && $api->get_volume_uuid($vol_name);

    # ONTAP names cannot contain '-': RAM-state names of snapshots that only
    # differ in '-' and '_' map to one volume, which ONTAP would refuse to
    # create a second time with no word on why. The name is not changed (an
    # existing state volume must keep being found under it).
    if ($state && $api->get_volume_uuid($vol_name)) {
        my $listed = _ontap_to_pve($vol_name, $prefix);
        die "RAM-state volume '$vol_name' for '$name' already exists on ONTAP."
            . " ONTAP volume names cannot contain '-', so '-' is stored as '_':"
            . " snapshot names that differ only in '-' and '_' share this volume"
            . " and cannot both keep RAM state, choose another snapshot name. If"
            . " no snapshot of VM $vmid uses it, it is left over from an"
            . " interrupted snapshot or hibernation: remove it with 'pvesm free"
            . " $storeid:$listed' and retry\n";
    }

    # An explicit name taken already (find_free_diskname picks one that no
    # volume has): ONTAP would refuse the create, and the rollback of a
    # create whose outcome is not known must not take a volume of that name
    # for the one it asked for (see _undo_volume_create)
    die "disk image '$name' already exists (volume '$vol_name' on ONTAP)\n"
        if $name && !$state && !$fleece && $api->get_volume_uuid($vol_name);

    # PVE passes KiB; the namespace gets that (in whole 4 KiB blocks, 4 MiB
    # at least unless it is an EFI disk's), the FlexVol its headroom and
    # ONTAP's 20 MiB minimum
    my ($ns_bytes, $vol_size) = _size_plan(
        $size, PVE::Storage::OntapNvmeTcp::Api::snapshot_reserve_percent(%create_opts),
    );
    _debug($scfg, 2, "alloc_image: namespace $ns_bytes, FlexVol $vol_size bytes");

    # step 1: create dedicated FlexVol. Best-effort headroom check first:
    # refuse an allocation that obviously cannot fit instead of letting it
    # succeed marginally and degrade later (ONTAP refuses the writes to a
    # namespace whose container is full)
    _check_alloc_headroom($api, $scfg, $vol_size);
    my $create_job;
    my $unsettled = $api->unsettled_writes();
    eval { $api->create_volume($vol_name, $vol_size, %create_opts, job => \$create_job) };
    if ($@ && _comment_refused($@)) {
        # an ONTAP that takes no comment in a volume's POST: the volume
        # without the mark (see clone_image)
        delete $create_opts{comment};
        $mark = undef;
        eval { $api->create_volume($vol_name, $vol_size, %create_opts, job => \$create_job) };
    }
    if (my $err = $@) {
        my $undone = _undo_volume_create(
            $api, $scfg, $storeid, $vol_name, $pve_name, $started, $create_job, $err,
            $api->unsettled_writes() > $unsettled, 1, { mark => $mark },
        );
        die _create_rolled_back($err, $undone);
    }

    # the namespace POST names the volume: make sure ONTAP shows it first,
    # and that it is this create's (its mark), followed or not
    my ($vol_uuid, $look_err);
    if ($api->unsettled_writes() > $unsettled) {
        $vol_uuid = _confirm_unfollowed_create(
            $api, $scfg, $storeid, $vol_name, $pve_name, 1, { mark => $mark },
        );
    }
    else {
        ($vol_uuid, $look_err) = _confirm_followed_create(
            $api, $scfg, $storeid, $vol_name, $pve_name, 1, { mark => $mark },
        );
    }
    if (!$vol_uuid) {
        my $err = $look_err // '';
        # ONTAP said the create done: the volume of the name is the create's
        # when it carries its mark, and holds no namespace. Without a mark
        # (an ONTAP that took no comment), it cannot be told from another
        # volume of its name, made meanwhile: left, said below
        my $gone = defined($mark)
            ? _teardown_volume($api, $vol_name, $started, undef, { empty => 1, mark => $mark })
            : undef;
        my $tell = _create_volume_ident(
            1, { mark => $mark }, 'with no data and nothing in PVE naming it',
            "remove it with 'pvesm free $storeid:$pve_name'",
        );
        my $then = !defined($mark)
            ? 'it carries no mark of this create (ONTAP took no comment), so it cannot be told'
                . " from another volume of its name: left alone. $tell"
            : !defined($gone) ? "its rollback left it, as said. $tell"
            : $gone ? 'ONTAP showed it later, and it is deleted'
            : "check on ONTAP whether it exists. $tell";
        # the abort, as it is, once what is left of the allocation is said
        if (PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err)) {
            warn "storage '$storeid': volume '$vol_name' of the stopped allocation: $then\n"
                if !$gone;
            die $err;
        }
        die "cannot confirm volume '$vol_name' after creating it: " . ($err =~ s/\s+\z//r)
            . "; $then\n"
            if $err;
        die "volume '$vol_name' was accepted by ONTAP but not shown in time; $then\n";
    }
    # it only warns, but for an abort of the task: the volume goes then. It
    # holds no namespace of the allocation yet
    if (!$fleece) {
        eval { _apply_snapshot_autodelete($api, $scfg, $vol_name, $vol_uuid) };
        if (my $err = $@) {
            _teardown_volume($api, $vol_name, $started, undef,
                { uuid => $vol_uuid, empty => 1 });
            die $err;
        }
    }

    # step 2: create NVMe namespace inside the volume
    my $result = eval {
        $api->create_namespace($vol_name, $vol_name, $ns_bytes, 'linux');
    };
    # what the allocation's namespace is: its path and size, mapped nowhere
    # until the allocation maps it (see _teardown_volume)
    my %asked = (ns_name => "/vol/$vol_name/$vol_name", size => $ns_bytes);
    if (my $err = $@) {
        # the namespace may exist even so (a reply lost after ONTAP acted):
        # the teardown removes it with the brand-new volume, unless it is
        # not what the allocation asked for, or mapped, which the allocation
        # did not do. One ONTAP refused, or that was not sent, made none: a
        # namespace there is another's, left alone with the volume
        _teardown_volume($api, $vol_name, $started, undef, {
            uuid => $vol_uuid,
            PVE::Storage::OntapNvmeTcp::Api::write_may_have_acted($err)
                && !PVE::Storage::OntapNvmeTcp::Api::write_not_sent($err)
                ? (unmapped => 1, %asked) : (empty => 1),
        });
        die $err if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
        die "failed to create namespace $vol_name: $err";
    }

    my $ns_uuid;
    if ($result->{records} && @{$result->{records}}) {
        $ns_uuid = $result->{records}[0]{uuid};
    }
    if (!$ns_uuid) {
        $ns_uuid = eval {
            _retry_lookup(
                $scfg, "namespace '/vol/$vol_name/$vol_name'", $LOOKUP_TRIES,
                sub {
                    my $ns = $api->get_namespace_by_name(
                        "/vol/$vol_name/$vol_name",
                    );
                    return $ns ? $ns->{uuid} : undef;
                },
            );
        };
        my $err = $@;
        if (!$ns_uuid) {
            _teardown_volume($api, $vol_name, $started, undef,
                { uuid => $vol_uuid, unmapped => 1, %asked });
            die $err if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
            die "failed to create namespace $vol_name: "
                . ($err || "ONTAP does not show it after its creation\n");
        }
    }

    # steps 3-4: map namespace to subsystem and add the volume to the VM's
    # consistency group. Roll the whole volume back if mapping fails so we
    # never leave an orphaned namespace/volume behind.
    my ($target_nqn, %cg_sent, $mapped, $subsys_uuid);
    eval {
        my $subsys = $api->get_subsystem($scfg->{subsystem});
        die "subsystem '$scfg->{subsystem}' not found\n" if !$subsys;
        $target_nqn = $subsys->{target_nqn};
        $subsys_uuid = $subsys->{uuid};
        _map_new_namespace($api, $subsys_uuid, $ns_uuid, \$mapped);

        # with a budget of its own: what the steps before left of the
        # allocation's would have the disk left out of the CG on a slow
        # ONTAP, with no error
        _cg_lock(
            $scfg, $vmid,
            sub {
                _ensure_cg(
                    $api, $vmid, $vol_name, $prefix,
                    $scfg->{snapshot_policy} || 'none', 1, \%cg_sent,
                );
            },
            undef, $until,
        ) if !$exempt;
    };
    if (my $err = $@) {
        # the volume leaves the CG it may have joined before it goes, both
        # within the rollback's budget
        my $end = PVE::Storage::OntapNvmeTcp::Api::lock_end(_cleanup_secs($started), 1);
        _undo_cg_join($scfg, $api, $vmid, $vol_name, $prefix, \%cg_sent, $end, $vol_uuid);
        # mapped nowhere but where the allocation's map may have taken effect
        _teardown_volume($api, $vol_name, $started, $end, {
            uuid => $vol_uuid, ns => $ns_uuid,
            ($mapped ? (subsys => $subsys_uuid) : (unmapped => 1)),
        });
        die $err if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
        die "failed to provision namespace $vol_name: $err";
    }

    # PVE activates the new disk and asks for its path() right away: let
    # path() match it by UUID via sysfs instead of a lookup that may still
    # miss the new namespace on ONTAP, and stay strict for it (see
    # $FRESH_SECS)
    $NS_CACHE{"$storeid/$vol_name"} = {
        uuid => $ns_uuid, name => "/vol/$vol_name/$vol_name", pid => $$, time => time(),
        created => time(),
    } if $storeid;

    _settle_new_volume(
        $scfg, $api, $storeid, $vmid, $vol_name, $prefix, \%cg_sent, $started,
        sub {
            # scheduled snapshots are owned by the CG (atomic across the VM's
            # disks); clear this volume's own schedule, or keep one if it
            # could not join the CG. RAM state and fleecing images were
            # created without one and keep none. The disk is in place: a
            # failure here must not fail the allocation, which would leave
            # the volume behind, mapped
            if (!$exempt) {
                eval {
                    _cg_lock(
                        $scfg, $vmid,
                        sub {
                            _apply_snapshot_schedule($api, $scfg, $vmid, $vol_name, $prefix);
                        },
                        undef, $until,
                    );
                };
                if (my $err = $@) {
                    die $err if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
                    _warn_schedule_left($storeid, $scfg, $vol_name, $err);
                }
            }

            # step 5: make the new namespace show up on this node (on the
            # others, ONTAP's change notification does)
            _nvme_rescan($scfg, $api, $storeid, $target_nqn, $ns_uuid);
        },
        { uuid => $vol_uuid, ns => $ns_uuid, subsys => $subsys_uuid },
    );

    return $pve_name;
}

# The create of volume $vol_name (PVE's $pve_name on storage $storeid), by
# an allocation ($alloc) or a linked clone that started at $started, failed
# with $err, its outcome open ($open: the client counted it among the writes
# that may still take effect, see its unsettled_writes): a reply lost after
# ONTAP acted, or a job ONTAP had not finished when the wait for it was over
# ($job, see the client's _wait_for_job), cut short by the operation's time
# budget on a slow array (a lab's took 45 s to create a FlexVol under its
# nightly load, and finished one 12 s after the allocation gave up on it).
# ONTAP would then make a volume that nothing in PVE names, with no
# namespace in it, which the hourly check for stranded objects reports an
# hour later only, and whose name a retry finds taken. Within the rollback's
# budget, until $CREATE_UNDO_TEARDOWN seconds before its end: the job is
# followed, polled every 2 s at most and once more at the end (a job that
# failed made no volume, and leaves nothing to undo), then the volume is
# looked for each second, as ONTAP may list it a little after making it, or
# make it meanwhile when the outcome of its job is not known. It goes (see
# _teardown_volume) unless it is not shown to be this create's: another UUID
# than the one ONTAP gave this create, as the job's description names it,
# or, that UUID not known, not what the create's volume is, $ident (see
# _create_volume_doubt). Such a volume of the name is another's (one made
# meanwhile by another storage with the same prefix on the SVM): left alone,
# said, as one that could not be told. A volume not found is said, with how
# to remove it once ONTAP shows it. An abort ends the following and the
# looking, not the teardown, and dies after it. Returns 1 when the volume
# ONTAP made is deleted. A create that could not connect never reached
# ONTAP.
sub _undo_volume_create {
    my ($api, $scfg, $storeid, $vol_name, $pve_name, $started, $job, $err, $open, $alloc,
        $ident) = @_;

    $ident //= {};

    return undef if !$open || PVE::Storage::OntapNvmeTcp::Api::write_not_sent($err);

    my $end = PVE::Storage::OntapNvmeTcp::Api::lock_end(_cleanup_secs($started), 1);
    my $look_end = $end - $CREATE_UNDO_TEARDOWN;
    my ($abort, $made, $lookup_err);
    my $uuid = _created_volume_uuid($err);
    my $what = 'its answer was lost';
    if (PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err)) {
        # the task was stopped, which PVE kills 5 s later: one look
        $what = 'the task was stopped meanwhile';
        $abort = $err;
    }
    elsif (ref($job) eq 'HASH' && defined($job->{uuid})) {
        $what = "its job $job->{uuid} was not over";
        # a second left after it to look for the volume
        my $until = $look_end - 1;
        my $secs = int($until - time());
        if ($secs >= 1) {
            local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END = $until;
            my $rec = eval {
                $api->follow_job($job, $secs, max_delay => 2, to_the_end => 1);
            };
            my $ferr = $@;
            # a job not over is named with its description, the volume's UUID
            $uuid //= _created_volume_uuid($ferr) if $ferr;
            if (PVE::Storage::OntapNvmeTcp::Api::is_interrupt($ferr)) {
                $abort = $ferr;
            }
            elsif (!$ferr) {
                $made = 1;
                $uuid //= _created_volume_uuid(ref($rec) eq 'HASH' ? $rec->{description} : undef);
            }
            elsif (!PVE::Storage::OntapNvmeTcp::Api::write_may_have_acted($ferr)) {
                # the job failed: ONTAP made no volume
                return undef;
            }
        }
    }

    # each second until the teardown's time (as many tries as it has
    # seconds); once after an abort. A lookup that fails is made again, but
    # for ONTAP's refusal (credentials, a missing privilege), which lasts: it
    # is said only when none answered. With no UUID known, what the volume
    # of the name carries is read with it (see _create_volume_doubt), and
    # read again, twice at most, while it shows no comment yet, in the
    # look's time: the teardown keeps its own.
    my $by_mark = !defined($uuid) && defined($ident->{mark});
    my ($answered, $failed, $id, $blank, $cut) = (0, undef, undef, 0, 0);
    # what a read found stays, should a later one fail, or the task be
    # stopped
    my $v;
    eval {
        local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END = $look_end;
        my $tries = defined($abort) ? 1 : int($look_end - time());
        for my $try (1 .. ($tries < 1 ? 1 : $tries)) {
            my $got = eval {
                return $api->get_volume_uuid($vol_name) if !$by_mark;
                my $read = $api->get_volume_identity($vol_name);
                $id = $read if $read || !$v;
                return $read ? $read->{uuid} : undef;
            };
            $v = $got if !$@ && ($got || !$v);
            if (my $e = $@) {
                die $e if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($e)
                    || PVE::Storage::OntapNvmeTcp::Api::is_budget_error($e);
                $failed = $e;
                my $status = PVE::Storage::OntapNvmeTcp::Api::error_http_status($e) // 0;
                last if $status >= 400 && $status < 500 && $status != 429;
            }
            else {
                $answered++;
            }
            my $waiting = $v && $by_mark && ($id->{comment} // '') eq '' && ++$blank < 3;
            last if ($v && !$waiting) || $try >= $tries || !_lookup_time_after(1);
            _pause(1);
        }
    };
    my $found = $v;
    if (my $e = $@) {
        if (PVE::Storage::OntapNvmeTcp::Api::is_interrupt($e)) {
            # the look cut short
            $cut = 1 if !defined($abort) && !$found;
            $abort //= $e;
        }
    }
    $lookup_err = $failed =~ s/\s+\z//r if defined($failed) && !$answered;

    my ($said, $kind);
    if ($found) {
        my $foreign = defined($uuid) && $found ne $uuid ? "UUID $found, not $uuid" : undef;
        $kind = 'other';
        if (!defined($uuid)) {
            # what the look read with the volume
            ($foreign, $kind) =
                _create_volume_doubt($api, $vol_name, \$found, $ident, \$abort, $id, 1);
        }
        if (defined($foreign)) {
            warn "storage '$storeid': volume '$vol_name' on ONTAP is not shown to be the one"
                . " this create asked for ($foreign): left alone. "
                . _create_volume_advice($storeid, $pve_name, $alloc, $ident, $kind) . "\n";
            die $abort if defined($abort);
            return undef;
        }
        # an allocation's volume is empty: its teardown leaves it alone with a
        # namespace inside, another's; a linked clone's holds the namespace
        # ONTAP made with it, mapped nowhere
        my $gone = _teardown_volume($api, $vol_name, $started, $end, {
            uuid => $found,
            $alloc ? (empty => 1)
                : (unmapped => 1, ref($ident->{ns_known}) eq 'CODE'
                    ? $ident->{ns_known}->($end) : ()),
        });
        die $abort if defined($abort);
        return 1 if $gone;
        $said = 1 if !defined($gone);
    }

    my $why = defined($lookup_err) ? "the rollback could not look for it ($lookup_err)"
        : $cut ? 'the rollback was stopped before it found it'
        : $made ? 'did not show it in time to be deleted'
        : 'the rollback did not find it';
    warn "storage '$storeid': volume '$vol_name' may still appear on ONTAP, "
        . _create_volume_data($alloc) . " and nothing in PVE naming it: "
        . ($made ? "ONTAP made it, but $why" : "its create was given up on ($what), and $why")
        . ($alloc ? ' (the hourly check for stranded objects reports it)' : '') . '. '
        . _create_volume_ident(
            $alloc, $ident, undef, "once ONTAP shows it, remove it with 'pvesm free"
            . " $storeid:$pve_name'",
        )
        . "\n"
        if !$said;
    die $abort if defined($abort);
    return undef;
}

# Why volume $vol_name on ONTAP, found with UUID $$found, is not shown to be
# the one a create asked for, an allocation or a linked clone, whose UUID is
# not known, and of what kind: 'unknown' when that could not be told, 'other'
# when it is another's; () when it is the create's, its UUID then in $$found
# (another, when ONTAP made the create's after the volume of the name found
# first went). The create's volume carries the create's mark as its comment
# ($ident->{mark}, see _create_mark), which another volume of the name cannot
# have, be it a clone of the same base (a deleted disk recovered under its
# old name keeps its parent); with no mark (ONTAP refused the comment), it
# cannot be told from another. A comment not there yet is looked at again, a
# few times within the time left, as ONTAP may list it a little after the
# volume; a first read the caller made is given in $id (see
# get_volume_identity), read again while blank but if $read_enough (the
# caller looked at it again already). What the volume holds is not looked
# at: the teardown does (see _teardown_volume). An abort met is left in
# $$abort.
sub _create_volume_doubt {
    my ($api, $vol_name, $found, $ident, $abort, $id, $read_enough) = @_;

    my $unknown = sub {
        my ($what, $e) = @_;
        $$abort //= $e if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($e);
        return ("$what is not known: " . ($e =~ s/\s+\z//r), 'unknown');
    };
    return ("whether it is the create's is not known: the create could not give it a mark",
        'unknown')
        if !defined($ident->{mark});
    for my $try (1 .. 3) {
        if ($try > 1 || !$id) {
            $id = eval { $api->get_volume_identity($vol_name) };
            return $unknown->("whether it is the create's", $@) if $@;
        }
        last if !$id || ($id->{comment} // '') ne '' || $try == 3 || $read_enough
            || !_lookup_time_after(1);
        my $paused = eval { _pause(1); 1 };
        return $unknown->("whether it is the create's", $@) if !$paused;
    }
    return ("whether it is the create's is not known: ONTAP does not list it now", 'unknown')
        if !$id || !defined($id->{uuid});
    my $comment = $id->{comment} // '';
    if ($comment eq $ident->{mark}) {
        $$found = $id->{uuid};
        return ();
    }
    my $moved = $id->{uuid} ne $$found ? "; UUID $id->{uuid} now, not $$found" : '';
    return ("whether it is the create's is not known: it carries no comment yet, which the"
        . " create's would$moved", 'unknown')
        if $comment eq '';

    return ('it carries ' . ($comment =~ /\Apve-storage-ontap-nvmetcp create /
        ? 'the mark of another create' : 'another comment') . $moved, 'other');
}

# Is $err ONTAP's refusal of the comment a volume create sent (see
# _create_mark)? Read in ONTAP's own words, after the request's and the
# management host's (see the client's _http_error). A refusal for another
# reason taken for one only costs the create a second POST, refused alike.
sub _comment_refused {
    my ($err) = @_;

    return 0 if (PVE::Storage::OntapNvmeTcp::Api::error_http_status($err) // 0) != 400;
    my ($said) = "$err" =~ /\bONTAP API error \(400\) on [A-Z]+ \S+ at \S+: (.*)/s;

    return defined($said) && $said =~ /\bcomment\b/i ? 1 : 0;
}

# How to tell the volume a create asked for, an allocation ($alloc) or a
# linked clone, of identity $ident (see _create_volume_doubt), as a sentence
# that goes on with what the create's volume then is, $what (optional), and
# what to do with it, $then
sub _create_volume_ident {
    my ($alloc, $ident, $what, $then) = @_;

    $what = defined($what) ? ", $what" : '';
    return 'Check on ONTAP whose it is (the create could not give it a mark to tell it by):'
        . " if it is the create's$what, $then"
        if !defined($ident->{mark});

    # a clone's namespace another storage mapped as its own disk is not the
    # create's to remove (see _teardown_volume)
    return "If its comment on ONTAP is '$ident->{mark}'"
        . ($alloc ? ' and it holds no namespace' : ' and its namespace is mapped nowhere')
        . ", it is the create's$what: $then";
}

# What a create's volume holds: an allocation's nothing, a linked clone its
# base's data, shared
sub _create_volume_data {
    my ($alloc) = @_;

    return $alloc ? 'with no data' : 'with no data of its own';
}

# What to do with a volume of the name a create asked for that is left alone,
# of $kind (see _create_volume_doubt)
sub _create_volume_advice {
    my ($storeid, $pve_name, $alloc, $ident, $kind) = @_;

    my $data = _create_volume_data($alloc);
    return _create_volume_ident(
        $alloc, $ident, "$data and nothing in PVE naming it",
        "remove it with 'pvesm free $storeid:$pve_name'",
    )
        if ($kind // '') eq 'unknown';

    return 'It is not the create\'s: check on ONTAP whose it is before removing it'
        . (defined($ident->{mark})
            ? " (the create's volume, if ONTAP made it, carries the comment '$ident->{mark}')"
            : '');
}

# A create an SVM-scoped account may not follow, its job outliving
# return_timeout, is taken for done (see the client's _wait_for_job): the
# volume of the name, $vol_name, is then the create's only when it carries
# the create's mark (see _create_volume_doubt), the volume waited for as
# after any create. Otherwise the create fails, and nothing is deleted: a
# volume of the name not shown to carry the mark may be another's, ONTAP
# then refusing the create, or ONTAP may still make the create's, as it is
# said, also when the task is stopped meanwhile. Returns its UUID.
sub _confirm_unfollowed_create {
    my ($api, $scfg, $storeid, $vol_name, $pve_name, $alloc, $ident) = @_;

    my $job = 'ONTAP accepted the create, but this SVM-scoped account may not read its job,'
        . ' which outlived return_timeout';
    my $later = sub {
        my ($how) = @_;
        return "storage '$storeid': volume '$vol_name' $how, nothing deleted. $job: ONTAP may"
            . ' still make it, ' . _create_volume_data($alloc) . ' and nothing in PVE naming it'
            . ($alloc ? ' (the hourly check for stranded objects reports it)' : '')
            . ', or refused it. '
            . _create_volume_ident(
                $alloc, $ident, undef, "once ONTAP shows it, remove it with 'pvesm free"
                . " $storeid:$pve_name'",
            )
            . "\n";
    };
    # what the volume carries read with it, when the create gave it a mark
    my $id;
    my $uuid = eval {
        _retry_lookup(
            $scfg, "volume '$vol_name'", _create_lookup_tries($api),
            sub {
                return $api->get_volume_uuid($vol_name) if !defined($ident->{mark});
                $id = $api->get_volume_identity($vol_name);
                return $id ? $id->{uuid} : undef;
            },
        );
    };
    if (my $err = $@) {
        if (PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err)) {
            warn $later->('was not looked for to the end (the task was stopped)');
            die $err;
        }
        die $later->('could not be looked for (' . ($err =~ s/\s+\z//r) . ')');
    }
    die $later->('is not shown by ONTAP') if !$uuid;
    my $abort;
    # a comment not shown yet read again (see _create_volume_doubt)
    my ($why, $kind) = _create_volume_doubt($api, $vol_name, \$uuid, $ident, \$abort, $id);
    if (defined($abort)) {
        warn $later->('was not told from another of its name (the task was stopped)');
        die $abort;
    }
    return $uuid if !defined($why);

    die "storage '$storeid': volume '$vol_name' on ONTAP is not shown to be the one this"
        . " create asked for ($why): left alone, nothing deleted. $job. "
        . _create_volume_advice($storeid, $pve_name, $alloc, $ident, $kind) . "\n";
}

# A create ONTAP said done, its volume $vol_name looked for as after any
# create, by _retry_lookup. With a mark ($ident->{mark}), the volume of the
# name is the create's only once it shows that mark (see
# _create_volume_doubt): between the create and the look, the new volume can
# have been deleted and the name taken by another (another storage of the
# prefix, an older plugin, a hand), which must be neither used nor deleted.
# Returns the UUID, or (undef, $err): $err says why the volume is not taken
# (a look that failed, a volume not told by the mark, an abort of the task,
# as it is), undef when ONTAP did not show the volume in time. The caller's
# rollback then goes by the mark, which deletes no other volume.
sub _confirm_followed_create {
    my ($api, $scfg, $storeid, $vol_name, $pve_name, $alloc, $ident) = @_;

    my $id;
    my $uuid = eval {
        _retry_lookup(
            $scfg, "volume '$vol_name'", _create_lookup_tries($api),
            sub {
                return $api->get_volume_uuid($vol_name) if !defined($ident->{mark});
                $id = $api->get_volume_identity($vol_name);
                return $id ? $id->{uuid} : undef;
            },
        );
    };
    return (undef, $@) if $@;
    return (undef, undef) if !$uuid;
    return ($uuid) if !defined($ident->{mark});

    my $abort;
    # a comment not shown yet read again (see _create_volume_doubt)
    my ($why) = _create_volume_doubt($api, $vol_name, \$uuid, $ident, \$abort, $id);
    return (undef, $abort) if defined($abort);
    return ($uuid) if !defined($why);

    return (undef, "volume '$vol_name' on ONTAP is not shown to be the one this create asked"
        . " for ($why)\n");
}

# The clone $clone_vol, told by the place of the namespace found in it: the
# volume of UUID $in, read by that UUID (a read by name may still miss a new
# volume on a slow array, and costs the same), is the clone only with the
# clone's name and its mark $mark (see _confirm_followed_create): the name
# may have passed to another volume. A volume not shown yet, or its comment,
# is read again, twice at most. Returns $in, or dies with why it is not the
# clone's; the clone's rollback, by its mark, deletes no other volume.
sub _confirm_clone_by_place {
    my ($api, $clone_vol, $in, $mark) = @_;

    my $id;
    for my $try (1 .. 3) {
        $id = $api->get_volume_identity_by_uuid($in);
        last if ($id && ($id->{comment} // '') ne '') || $try == 3 || !_lookup_time_after(1);
        # an abort ends the pause, and is said after
        eval { _pause(1) };
        die $@ if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($@);
    }
    return $in if $id && ($id->{name} // '') eq $clone_vol && ($id->{comment} // '') eq $mark;

    my $why = !$id ? "ONTAP shows no volume of that UUID"
        : ($id->{name} // '') ne $clone_vol ? "it is volume '" . ($id->{name} // '?') . "'"
        : ($id->{comment} // '') eq '' ? 'it shows no comment yet'
        : 'it carries another comment';
    die "the volume of the namespace found in '$clone_vol' (UUID $in) is not taken for the"
        . " clone: $why, where the clone carries its mark '$mark'\n";
}

# The UUID ONTAP gave a volume it was asked to create, as a job's
# description names it ("POST /api/storage/volumes/<uuid>"), or a client's
# error quoting that description; undef when $text names none
sub _created_volume_uuid {
    my ($text) = @_;

    return undef if !defined($text);
    my ($uuid) = "$text" =~ m{\bPOST /api/storage/volumes/([0-9A-Za-z][0-9A-Za-z-]*)(?=[)\s]|\z)};

    return $uuid;
}

# The error of a create that failed with $err, once its rollback deleted the
# volume ONTAP made all the same ($undone): said, but for an abort of the
# task, which is left as it is
sub _create_rolled_back {
    my ($err, $undone) = @_;

    return $err if !$undone || PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
    my $e = "$err" =~ s/\s+\z//r;

    return "$e (ONTAP made the volume after all; it is deleted)\n";
}

# What is left of an allocation or a clone once its volume $vol_name is
# complete on ONTAP, mapped and in VM $vmid's CG ($cg_sent, see
# _ensure_cg), while PVE does not have its name yet: $code, the snapshot
# schedule and making the namespace show up on this node, steps that only
# warn of their failures. Whatever still makes $code die (an abort of the
# task above all, see the client's is_interrupt) fails the allocation
# without leaving the volume behind, mapped, with nothing in PVE naming it:
# the volume leaves the CG and goes, on a budget of its own, then the error
# goes on. PVE kills a task 5 s after its Stop: on a slow ONTAP, that may
# come before the volume is gone.
sub _settle_new_volume {
    my ($scfg, $api, $storeid, $vmid, $vol_name, $prefix, $cg_sent, $started, $code, $known)
        = @_;

    eval { $code->() };
    my $err = $@ or return;

    delete $NS_CACHE{"$storeid/$vol_name"} if $storeid;
    my $end = PVE::Storage::OntapNvmeTcp::Api::lock_end(_cleanup_secs($started), 1);
    _undo_cg_join($scfg, $api, $vmid, $vol_name, $prefix, $cg_sent, $end, $known->{uuid});
    _teardown_volume($api, $vol_name, $started, $end, $known);
    die $err;
}

sub free_image {
    my ($class, $storeid, $scfg, $volname, $isBase, $format) = @_;

    my ($vtype, $name, $vmid) = $class->parse_volname($volname);
    _debug($scfg, 1, "free_image($storeid, $volname)");
    my $api = _api($scfg, $storeid);
    my $prefix = _prefix($scfg);
    my $ontap_name = _pve_to_ontap($name, $prefix);

    delete $NS_CACHE{"$storeid/$ontap_name"};

    # Only force_delete bypasses the ONTAP recovery queue: by default a
    # deleted disk stays admin-recoverable for the retention period. A
    # fleecing image holds nothing worth recovering and would only take
    # space there: it always skips the queue.
    my $force = ($scfg->{force_delete} || _is_fleece($ontap_name, $prefix)) ? 1 : 0;

    return _cg_lock($scfg, $vmid, sub {
        my $started = time();
        my $ns = _find_ns_for_volume($api, $ontap_name);

        # before anything changes: a disk refused here is left as it was
        _refuse_local_use($ns, $volname, 1) if $ns;

        # what is undone on the way to the delete, put back should ONTAP
        # keep the volume (see _undo_free_steps)
        my $undo = { ns => $ns, maps => [] };
        eval {
            # detach from the consistency group before destroying the
            # volume, so the CG never keeps a reference to a deleted volume
            # (which would otherwise block the CG from ever being recognised
            # as empty and cleaned up). Should its outcome be unknown, ONTAP
            # may still take the disk out, which the next delete finishes
            $undo->{cg} = eval { _detach_from_cg($api, $vmid, $ontap_name, $prefix) };
            if (my $err = $@) {
                die(($err =~ s/\s+\z//r) . "; '$ontap_name' was not deleted, but ONTAP may"
                    . " still take it out of the consistency group of VM $vmid: deleting the"
                    . " disk again finishes it\n");
            }

            # the namespace leaves every host before its volume goes
            if ($ns) {
                my $maps = $api->get_namespace_subsystem_map($ns->{uuid});
                for my $map (@$maps) {
                    my $sub_uuid = $map->{subsystem}{uuid} // next;
                    $api->unmap_namespace_from_subsystem($sub_uuid, $ns->{uuid});
                    push @{$undo->{maps}}, [$sub_uuid, $map->{subsystem}{name} // $sub_uuid];
                }
            }

            # propagate failure so PVE does not drop its reference and
            # leave an orphaned volume behind
            _delete_freed_volume($api, $scfg, $ontap_name, $ns, $force, $undo);
        };
        if (my $err = $@) {
            $undo->{offline} = PVE::Storage::OntapNvmeTcp::Api::is_left_offline_error($err);
            if (!_undo_free_steps($api, $ontap_name, $undo, $started)) {
                # a volume brought back online is no longer as the error says
                die $undo->{offline}
                    ? $err
                    : PVE::Storage::OntapNvmeTcp::Api::without_left_offline($err);
            }
            warn(($err =~ s/\s+\z//r) . "; but ONTAP no longer shows volume '$ontap_name':"
                . " taken as deleted\n");
        }

        # the disk is gone: failing now would keep PVE's reference to it. The
        # delete may have spent the budget, and the stranded-object sweep
        # (see _check_stranded_objects) reaps an empty CG later; no budget of
        # its own, which could outlast pmxcfs's alarm after _undo_free_steps
        eval { _cleanup_cg_if_empty($api, $vmid, $prefix, $scfg) };
        if (my $err = $@) {
            warn "volume '$ontap_name' deleted, but the consistency group of VM $vmid could"
                . " not be cleaned up (pvestatd's hourly sweep removes it once empty): "
                . ($err =~ s/\s+\z//r) . "\n";
        }

        return undef;
    });
}

# Delete FlexVol $vol_name of a disk being freed, its namespace $ns (or
# undef) unmapped already. Without $force, ONTAP parks the volume in its
# recovery queue, from where an admin can recover it for the SVM's
# retention period: with the namespace still inside, so that what comes back
# is the disk, where deleting the namespace first left an empty volume
# there. Should ONTAP refuse to delete a volume that holds a namespace (not
# expected, but not verified either), the namespace is deleted first after
# all, with a warning that the volume left in the queue holds no data. With
# $force (force_delete, fleecing images) the namespace and then the volume
# are deleted for good, as before. Dies with ONTAP's reason;
# $undo->{ns_deleted} says whether the namespace is gone, $undo->{vol_uuid}
# which volume it was.
sub _delete_freed_volume {
    my ($api, $scfg, $vol_name, $ns, $force, $undo) = @_;

    my $vol_uuid = $api->get_volume_uuid($vol_name) // return;
    $undo->{vol_uuid} = $vol_uuid;

    my $fail = sub {
        my ($err) = @_;
        # a template whose linked clones were deleted into the recovery
        # queue still counts as having clones
        my $hint = _clone_hold_hint($api, $scfg, [$err], [$vol_name]);
        die "failed to delete volume '$vol_name': "
            . (defined($hint) ? "$hint. ONTAP said: " : '') . $err;
    };

    if ($ns && $force) {
        $api->delete_namespace($ns->{uuid});
        $undo->{ns_deleted} = 1;
    }
    eval { $api->delete_volume($vol_uuid, $force) };
    my $err = $@ or return;
    $fail->($err) if !$ns || $force || !_refused_for_namespace($api, $err, $vol_name, $ns);

    warn "ONTAP refused to delete volume '$vol_name' with its namespace inside ("
        . ($err =~ s/\s+\z//r) . "): deleting the namespace first. The volume ONTAP keeps"
        . " in its recovery queue then holds no data: recovering it does not bring the"
        . " disk back\n";
    $api->delete_namespace($ns->{uuid});
    $undo->{ns_deleted} = 1;
    eval { $api->delete_volume($vol_uuid, 0) };
    $fail->($@) if $@;
}

# Did ONTAP refuse the delete of volume $vol_name, which failed with $err,
# for its namespace $ns inside? Only a refusal by ONTAP (an HTTP status other
# than 401 and 403, or a failed job) whose own message speaks of a namespace
# or a LUN once the names in it are left out (see the client's
# delete_refused_for): what ONTAP says then is not documented, and any other
# refusal is taken for what it says. Neither the error text nor a name
# (the SVM, the management host, the volume, the namespace, whatever ONTAP
# quotes) is looked at: each may hold such a word. Nor is a delete that left
# the volume offline taken for one: ONTAP is expected to refuse to delete a
# namespace in an offline volume (not verified), and trying would hide the
# offline state from the clean-up that brings the volume back online.
sub _refused_for_namespace {
    my ($api, $err, $vol_name, $ns) = @_;

    return 0 if PVE::Storage::OntapNvmeTcp::Api::is_left_offline_error($err);

    my @names = ($vol_name, ref($ns) eq 'HASH' ? $ns->{name} : undef);
    return $api->delete_refused_for(qr/namespace|\bLUNs?\b/i, @names) ? 1 : 0;
}

# After free_image failed: unless ONTAP no longer shows volume $vol_name,
# put back what was undone on the way to the delete ($undo: the volume's
# online state when the delete left it offline, its namespace's subsystem
# maps, its consistency group membership), so that the disk PVE still lists
# stays usable, and return 0; $undo->{offline} is cleared once the volume is
# online again. Returns 1 when the volume is gone after all (a reply lost
# after ONTAP acted). Best-effort, with a budget of its own (see
# $CLEANUP_BUDGET; the delete started at $started); whatever cannot be put
# back is said, with how to do it by hand.
sub _undo_free_steps {
    my ($api, $vol_name, $undo, $started) = @_;

    local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END =
        PVE::Storage::OntapNvmeTcp::Api::lock_end(_cleanup_secs($started), 1);
    local $PVE::Storage::OntapNvmeTcp::Api::WRITE_MARGIN = $CLEANUP_WRITE_MARGIN;

    my $left = eval {
        $api->with_timeout($ACTIVATE_GET_TIMEOUT, sub { $api->get_volume_uuid($vol_name) });
    };
    return 1 if !$@ && !$left;

    # first: an offline volume's namespace is unreachable, and an offline
    # member could fail every snapshot of the VM's consistency group
    if ($undo->{offline}) {
        my $uuid = $left || $undo->{vol_uuid};
        eval { $api->set_volume_online($uuid // die "its UUID is unknown\n") };
        if (my $err = $@) {
            warn "volume '$vol_name' was not deleted, but is left offline (bringing it back"
                . " online failed: " . ($err =~ s/\s+\z//r) . "): its disk is unreachable"
                . " until that is done on ONTAP ('volume online -vserver <svm> -volume"
                . " $vol_name')\n";
        }
        else {
            $undo->{offline} = 0;
        }
    }

    # the namespace is gone with its maps: nothing left to put back
    return 0 if $undo->{ns_deleted};

    # what could not be put back, and what that means until it is done by
    # hand: only for what failed (a volume without a namespace has no maps)
    my (@failed, @means);
    for my $map (@{$undo->{maps}}) {
        my ($sub_uuid, $sub_name) = @$map;
        eval { $api->map_namespace_to_subsystem($sub_uuid, $undo->{ns}{uuid}) };
        push @failed, "its map to subsystem '$sub_name' (" . ($@ =~ s/\s+\z//r) . ")" if $@;
    }
    push @means, "the nodes do not see the disk ('vserver nvme subsystem map add -vserver"
        . " <svm> -subsystem <subsystem> -path $undo->{ns}{name}')"
        if @failed;
    my $cg_gone = 0;
    if (my $cg_uuid = $undo->{cg}) {
        my $why;
        if ($undo->{offline}) {
            $why = 'not while it is offline';
        }
        elsif (!eval { $api->add_volume_to_consistency_group($cg_uuid, $vol_name); 1 }) {
            my $err = $@;
            # ONTAP deletes a consistency group with its last volume: a 404,
            # with ONTAP not finding the group's own URL either, leaves none
            # to go back to (a 404 may concern the volume, a delete of which
            # ONTAP may still have run)
            if ((PVE::Storage::OntapNvmeTcp::Api::error_http_status($err) // 0) == 404
                && !(eval { $api->consistency_group_exists($cg_uuid) } // 1))
            {
                $cg_gone = 1;
            }
            else {
                $why = $err =~ s/\s+\z//r;
            }
        }
        if (defined($why)) {
            push @failed, "its consistency group membership ($why)";
            push @means, "its VM's consistency-group snapshots leave it out (add it back to"
                . " the VM's consistency group)";
        }
    }
    warn "volume '$vol_name' was not deleted, but could not be given back "
        . join(' and ', @failed) . ": until that is done on ONTAP, " . join(', and ', @means)
        . "\n"
        if @failed;
    warn "volume '$vol_name' was not deleted, and the consistency group it left no longer"
        . " exists (ONTAP deleted it with its last volume): the volume is in no consistency"
        . " group\n"
        if $cg_gone;

    return 0;
}

sub list_images {
    my ($class, $storeid, $scfg, $vmid, $vollist, $cache) = @_;

    my $api = _api($scfg, $storeid);
    my $prefix = _prefix($scfg);
    my $ckey = "ontapnvme_$storeid";

    if (!$cache->{$ckey}) {
        # match namespaces by their containing VOLUME name only (leaf '*'):
        # a namespace keeps its original name when its volume is renamed -
        # templates (vm_* -> base_*), and disks handed off from a storage
        # with a different prefix (ontapnvme-move). $re_vol below validates
        # the volume segment, which is the actual ownership filter.
        my $disk_ns = $api->list_namespaces(
            "/vol/${prefix}vm_*_disk_*/*",
        ) // [];
        my $state_ns = $api->list_namespaces(
            "/vol/${prefix}vm_*_state_*/*",
        ) // [];
        my $ci_ns = $api->list_namespaces(
            "/vol/${prefix}vm_*_cloudinit/*",
        ) // [];
        my $base_ns = $api->list_namespaces(
            "/vol/${prefix}base_*_disk_*/*",
        ) // [];
        # fleecing images, so that leftovers of an interrupted backup are
        # seen (and removed with the VM), as with the core plugins
        my $fleece_ns = $api->list_namespaces(
            "/vol/${prefix}vm_*_fleece_*/*",
        ) // [];
        my @all = (@$disk_ns, @$state_ns, @$ci_ns, @$base_ns, @$fleece_ns);

        # A deleted disk's volume waits in ONTAP's recovery queue with its
        # namespace inside (see _delete_freed_volume), offline, renamed
        # <volume>_<id>: a name a RAM-state volume could have. Should ONTAP
        # list the namespaces of such volumes (not known; /storage/volumes
        # does not list the volumes themselves), the ones in a volume that is
        # offline and not listed are left out.
        if (grep { ($_->{status}{container_state} // 'online') ne 'online' } @all) {
            my %listed = map { ($_->{name} // '') => 1 }
                @{$api->list_volumes_create_time("${prefix}*") // []};
            @all = grep {
                ($_->{status}{container_state} // 'online') eq 'online'
                    || (($_->{name} // '') =~ m{\A/vol/([^/]+)/} && $listed{$1})
            } @all;
        }
        $cache->{$ckey} = \@all;

        # map FlexClone child volume -> backing base volume, so linked clones
        # are reported with PVE's compound volname (base-.../vm-...)
        my %cp;
        for my $v (@{$api->list_volume_clone_parents("${prefix}vm_*_disk_*") // []}) {
            my $base = _linked_clone_base($v->{clone}{parent_volume}{name}, $prefix);
            $cp{$v->{name}} = $base if defined($base);
        }
        $cache->{"${ckey}_clone"} = \%cp;
    }
    my $clone_parent = $cache->{"${ckey}_clone"} // {};

    my $re_vol = qr{
        /vol/(\Q$prefix\E(?:
            vm_[0-9]+_(?:disk_[0-9]+|state_\S+|cloudinit|fleece_[0-9]+)
            |base_[0-9]+_disk_[0-9]+
        ))/
    }x;

    my $res = [];
    for my $ns (@{$cache->{$ckey}}) {
        my $full_name = $ns->{name} // next;
        next if $full_name !~ $re_vol;
        my $ontap_vol = $1;

        next if $ontap_vol !~ m/\Q$prefix\E(?:vm|base)_([0-9]+)_/;
        my $vid = $1;
        next if defined($vmid) && $vid != $vmid;

        my $pve_name = _ontap_to_pve($ontap_vol, $prefix);
        # a FlexClone of a base image is a linked clone: present it as the PVE
        # compound volname base-.../vm-... so PVE tracks the backing base
        if (my $base = $clone_parent->{$ontap_vol}) {
            $pve_name = "$base/$pve_name";
        }
        my $volid = "$storeid:$pve_name";

        if ($vollist) {
            next if !grep { $_ eq $volid } @$vollist;
        }

        push @$res, {
            volid  => $volid,
            name   => $pve_name,
            vmid   => $vid,
            size   => $ns->{space}{size} // 0,
            format => 'raw',
        };
    }

    return $res;
}

# =====================================================================
# Storage and volume activation
# =====================================================================

# Best-effort pre-allocation headroom check: refuse an allocation that
# obviously cannot fit. Skipped whenever space cannot be read - an allocation
# must not fail on a status-read hiccup. In svm_scoped mode the free figure is
# taken from _svm_scoped_space (the same accounting status() reports), so the
# check can never refuse an allocation while pvesm shows the storage as free.
# Its read waits 10 s at most, in either mode. One thing is not skipped: an
# API that no connection can be opened to will not take the allocation
# either. That is said at once, in its own words: the wait for the dead
# address otherwise used up the time of the operation's lock, and the
# allocation failed on a create "not sent" for want of time, as if ONTAP
# were slow.
sub _check_alloc_headroom {
    my ($api, $scfg, $need) = @_;

    my ($free, $err);
    if ($scfg->{svm_scoped}) {
        return if !$scfg->{svm_capacity};
        (undef, $free) = _svm_scoped_space($api, $scfg, \$err);
    }
    else {
        my $space = eval {
            $api->with_timeout(10, sub { $api->get_aggregate_space($scfg->{aggregate}) });
        };
        $err = $@;
        $free = $space->{free} if $space;
    }
    # nor an abort of the task: the allocation ends before anything is made
    die $err
        if $err && (_no_connection($err) || PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err));

    die "not enough space on storage: need $need bytes, $free available\n"
        if defined($free) && $free < $need;
}

# Warn (once per volume and process, re-armed when it recovers) when a
# FlexVol of this storage is about to be full: its used space approaches its
# autosize ceiling or, for a volume that does not grow by itself, less than
# a tenth of its space outside the snapshot reserve is left while snapshots
# hold some of it. Once it is full and snapshots keep growing, ONTAP refuses
# the writes to the namespace: the VM gets I/O errors (seen with ONTAP
# 9.18.1: NVMe "Write Fault", which QEMU passes on to the guest without
# pausing the VM, the namespace staying online; an earlier release may take
# the namespace offline, which was not measured) - while space reporting
# still looks healthy. ONTAP reports a ceiling for a volume whose autosize
# is off as well (120 % of its size), which a full volume stays under: that
# one is measured against its own space. Swept from status() (see
# _housekeeping).
sub _check_autosize_headroom {
    my ($api, $scfg, $storeid) = @_;

    return if !$storeid;
    my $prefix = _prefix($scfg);
    my $vols = eval {
        $api->with_timeout(
            10,
            sub { $api->list_volume_autosize($prefix ? "${prefix}*" : undef) },
        );
    };
    return if !$vols;

    my $then = "once it is full, ONTAP refuses the writes to its namespace and the VM gets"
        . " I/O errors";
    my %listed;
    for my $v (@$vols) {
        my $vn = $v->{name} // next;
        # the storage's own volumes only: without a prefix, the listing is
        # that of the SVM, with what other workloads keep there
        next if $vn !~ m/^\Q$prefix\E(?:vm|base)_[0-9]+_/;
        my $key = "$storeid/$vn";
        $listed{$key} = 1;
        my $why;
        if (($v->{autosize}{mode} // '') eq 'off') {
            # Sized for its namespace ($VOL_OVERHEAD) outside the snapshot
            # reserve, it has room there for every block that one can ask
            # for, and little more once the disk is written to its end.
            # Snapshots fill their reserve first: only what they hold beyond
            # it can fill the volume, and that is measured, as what is left,
            # in the space outside the reserve.
            my $space = $v->{space} // {};
            my ($size, $free) = @$space{qw(size available)};
            next if !$size || !defined($free);
            my $snap = $space->{snapshot} // {};
            my $reserve = int($size * ($snap->{reserve_percent} // 0) / 100);
            my $room = $size - $reserve;
            next if $room <= 0;
            my $held = defined($snap->{used}) ? $snap->{used} - $reserve : undef;
            $why = "has " . int(100 * $free / $room) . "% of "
                . ($reserve ? 'its space outside the snapshot reserve' : 'its size')
                . " left ($free of $room bytes)"
                . (defined($held) ? ", where snapshots hold $held bytes," : '')
                . " and does not grow by itself (autosize is off): $then; grow the volume or"
                . " free snapshot space"
                if $free <= $room * 0.1 && (!defined($held) || $held > 0);
        }
        else {
            my $max = $v->{autosize}{maximum} // next;
            my $used = $v->{space}{used} // next;
            $why = "uses " . int(100 * $used / $max) . "% of its autosize ceiling ($used of"
                . " $max bytes): $then; raise the ceiling or free snapshot space"
                if $max && $used >= $max * 0.9;
        }
        if (defined($why)) {
            next if $CAPACITY_WARNED{$key};
            $CAPACITY_WARNED{$key} = 1;
            warn "volume '$vn' $why\n";
        }
        else {
            delete $CAPACITY_WARNED{$key};
        }
    }
    # nothing is remembered of a volume that is gone: a new one may get its
    # name
    delete @CAPACITY_WARNED{
        grep { index($_, "$storeid/") == 0 && !$listed{$_} } keys %CAPACITY_WARNED
    };
}

sub status {
    my ($class, $storeid, $scfg, $cache) = @_;

    # check_connection kept the storage online for VMs although the
    # management API does not answer: say so at once, instead of waiting for
    # ONTAP on every poll
    die "storage '$storeid': the ONTAP management API at $scfg->{mgmt_ip} did not answer:"
        . " free space unknown. VMs keep running and can start over this node's NVMe/TCP"
        . " connections; creating, removing or resizing disks and snapshots need the API\n"
        if _api_down($scfg, $storeid);

    my $api = _api($scfg, $storeid);

    # SVM-scoped accounts cannot read the cluster-scoped aggregate endpoint;
    # report space from the SVM's own volumes instead.
    my @res = $scfg->{svm_scoped}
        ? _svm_scoped_status($api, $scfg, $storeid)
        : _aggregate_status($api, $scfg, $storeid);

    if ($res[3]) {
        eval { _warn_fill($scfg, $storeid, $res[0], $res[2]) };
        _housekeeping($api, $scfg, $storeid);
    }

    return @res;
}

# Warn, hourly per storage on every node, while the storage is at least
# $FILL_WARN_PCT percent used. In cluster mode that is its aggregate: once it
# is full, ONTAP refuses writes to every thin volume on it at once, long
# before any of them reaches its own autosize ceiling, and an operator who
# only watches PVE learns it from the VMs' I/O errors. In svm_scoped mode it
# is the svm_capacity budget, which new disks may not exceed (the account
# cannot see the aggregate); without svm_capacity the total is merely the
# sum of the volumes' sizes, and nothing is said.
sub _warn_fill {
    my ($scfg, $storeid, $total, $used) = @_;

    return if !$total || !defined($used) || 100 * $used < $FILL_WARN_PCT * $total;
    return if $scfg->{svm_scoped} && !$scfg->{svm_capacity};
    return if !_stamp_due($storeid, 'fill', 3600);

    my $pct = int(100 * $used / $total);
    if ($scfg->{svm_scoped}) {
        warn "storage '$storeid': ${pct}% of its svm_capacity ($scfg->{svm_capacity} GiB) is"
            . " used: new disks are refused once it is used up. This account cannot see how"
            . " full the aggregate itself is: watch it on ONTAP\n";
    }
    else {
        warn "storage '$storeid': aggregate '" . ($scfg->{aggregate} // '') . "' is ${pct}%"
            . " full ($used of $total bytes): once it is full, ONTAP refuses writes to every"
            . " thin volume on it and VMs get I/O errors. Free space on it or grow it\n";
    }
}

# status() of a storage in cluster mode: the space of its aggregate
sub _aggregate_status {
    my ($api, $scfg, $storeid) = @_;

    # short timeout: pvestatd polls every storage sequentially - a hung ONTAP
    # API must degrade this storage's status, not stall the whole poll loop
    my $space = $api->with_timeout(
        10,
        sub { $api->get_aggregate_space($scfg->{aggregate}) },
    );

    # PVE logs nothing for a storage that is merely inactive: say why, once
    # per process until the aggregate shows up again
    if (!$space) {
        warn "storage '$storeid': aggregate '" . ($scfg->{aggregate} // '')
            . "' not found on ONTAP, or not visible to user '"
            . ($scfg->{username} // '') . "' - the storage stays inactive."
            . " Check the name ('storage aggregate show') and the account's"
            . " role\n"
            if $storeid && !$AGGR_MISSING_WARNED{$storeid}++;
        return (0, 0, 0, 0);
    }
    delete $AGGR_MISSING_WARNED{$storeid} if $storeid;

    return ($space->{total}, $space->{free}, $space->{used}, 1);
}

# The best-effort housekeeping of an active storage, from status(): every
# node's pvestatd polls it every 10 seconds, as do 'pvesm status' and the
# GUI's storage views, while no VM start, migration or backup does. Each
# sweep runs at most once per period on the node, whichever process gets
# there first (see _stamp_due), where a timestamp in each process's memory
# let every short-lived process (VM starts, tasks, CLI commands) sweep
# again, inline. The warnings go to the journal of that process.
#  - the autosize sweep (one GET, 10 s) every $CAPACITY_SWEEP_SECS seconds;
#  - the stranded-object sweep hourly: 10 s per GET, $SWEEP_BUDGET seconds
#    in all, so that it delays pvestatd's poll of the other storages at most
#    that long;
#  - the search for other storages with this one's prefix on its SVM
#    hourly, 5 s per GET (see _warn_prefix_collisions).
sub _housekeeping {
    my ($api, $scfg, $storeid) = @_;

    # capacity early warning: catches volumes closing in on their autosize
    # ceiling, or on their size when they do not grow, before ONTAP refuses
    # the writes to their namespace
    eval { _check_autosize_headroom($api, $scfg, $storeid) }
        if _stamp_due($storeid, 'capacity', $CAPACITY_SWEEP_SECS);

    if (_stamp_due($storeid, 'stranded', $STRANDED_SWEEP_SECS)) {
        eval {
            $api->with_deadline(
                $SWEEP_BUDGET,
                sub {
                    $api->with_timeout(
                        $ACTIVATE_GET_TIMEOUT,
                        sub { _check_stranded_objects($api, $scfg, $storeid) },
                    );
                },
            );
        };
    }

    eval { _warn_prefix_collisions($api, $scfg, $storeid) }
        if _stamp_due($storeid, 'prefix', 3600);

    # what the update hooks could not finish under their lock
    my $pending = eval { _pending_reconciles($storeid) } // {};
    eval { _resume_reconciles($scfg, $storeid) }
        if %$pending && _stamp_due($storeid, 'reconcile', $RECONCILE_RETRY_SECS);
}

# Space accounting for an svm_scoped storage, derived from the SVM's own
# volumes. Single source of truth for both status() and the pre-allocation
# headroom check so the two can never diverge - a divergence (status measured
# used, the check measured provisioned) once made pvesm report a storage as
# free while every allocation was refused with a negative "available".
# Returns ($total, $free, $used) in bytes, or an empty list if space cannot be
# read; $err (a scalar reference, optional) then holds why.
#
# free is measured against *used*, not provisioned: with thin namespaces and
# FlexVol autosize the sum of provisioned volume sizes far exceeds real
# consumption by design, so gating on provisioned defeats thin provisioning and
# can even go negative. total follows svm_capacity (a logical cap) when set,
# else the provisioned sum; free is total - used, clamped >= 0.
sub _svm_scoped_space {
    my ($api, $scfg, $err) = @_;

    my $prefix = _prefix($scfg);
    my $sp = eval {
        $api->with_timeout(
            10,
            sub { $api->get_svm_volume_space($prefix ? "${prefix}*" : undef) },
        );
    };
    $$err = $@ if $err;
    return if $@ || !$sp;

    my $used = $sp->{used};
    my $total =
        $scfg->{svm_capacity}
        ? int($scfg->{svm_capacity}) * 1024 * 1024 * 1024
        : $sp->{provisioned};
    $total = $used if $total < $used;

    return ($total, $total - $used, $used);
}

# status() for svm_scoped mode: total is the configured svm_capacity (GiB) if
# set, otherwise the sum of provisioned volume sizes; used/free come from the
# SVM's volumes. A logical view - physical aggregate capacity is governed on
# the ONTAP side, which an SVM-scoped account cannot (and should not) see.
# Where cluster mode reads one aggregate record, this lists every volume of
# the storage with its space, a reply that grows with the number of disks,
# on every poll of every node: this process reuses a successful read for
# $SVM_SPACE_TTL seconds, while its inputs stay the same. A failed read is
# not kept (the storage reports inactive at once), and an unreachable API
# is still noticed at once by check_connection, which PVE runs before
# status(). The pre-allocation check reads afresh (see
# _check_alloc_headroom).
sub _svm_scoped_status {
    my ($api, $scfg, $storeid) = @_;

    my $sig = join("\0",
        map { $_ // '' } @{$scfg}{qw(mgmt_ip vserver storage_prefix svm_capacity)});
    my $now = time();
    my $c = defined($storeid) ? $SVM_SPACE_CACHE{$storeid} : undef;
    return (@{ $c->{space} }, 1)
        if $c && $c->{sig} eq $sig && $c->{time} <= $now && $now - $c->{time} < $SVM_SPACE_TTL;

    my ($total, $free, $used) = _svm_scoped_space($api, $scfg);
    if (!defined($total)) {
        delete $SVM_SPACE_CACHE{$storeid} if defined($storeid);
        return (0, 0, 0, 0);
    }
    $SVM_SPACE_CACHE{$storeid} = { sig => $sig, time => $now, space => [$total, $free, $used] }
        if defined($storeid);

    return ($total, $free, $used, 1);
}

# Best-effort sweep for objects stranded by an interrupted operation (node
# crash or daemon restart mid-provisioning), hourly (see _housekeeping):
#  - a FlexVol without a namespace inside is the leftover of an allocation
#    that died between its steps; it is invisible to PVE (list_images lists
#    namespaces) and silently consumes space - warn with the remedy. Volumes
#    younger than an hour are skipped: another node's allocation is in flight
#    for seconds, not hours.
#  - a base volume without its pve_base snapshot (templating crashed between
#    the rename and the snapshot) gets it at its next linked clone (see
#    _ensure_base_snapshot) - traced at debug level 1 only.
#  - an empty CG whose VM is gone is reaped outright, snapshots included. A
#    CG listing no members is only a candidate: under the per-VM lock the
#    reap re-reads it and also requires the VM to have no disk left (see
#    _cg_emptiness), as a missing or lagging member list looks the same.
sub _check_stranded_objects {
    my ($api, $scfg, $storeid) = @_;

    return if !$storeid;
    my $now = time();
    my $prefix = _prefix($scfg);

    eval {
        my %has_ns;
        my $nss = $api->list_namespaces("/vol/${prefix}*/*") // [];
        for my $ns (@$nss) {
            $has_ns{$1} = 1 if ($ns->{name} // '') =~ m{^/vol/([^/]+)/};
        }

        my $vols = $api->list_volumes_create_time("${prefix}*") // [];
        for my $v (@$vols) {
            my $vn = $v->{name} // next;
            next if $has_ns{$vn};
            # offline volumes are not stranded allocations: a fresh allocation
            # leftover is online, while a deleted volume parked in the
            # recovery queue, should ONTAP list it, was offlined first
            next if ($v->{state} // '') ne 'online';
            next if $vn !~ m/
                ^\Q$prefix\Evm_[0-9]+_(?:disk_[0-9]+|cloudinit|state_\S+|fleece_[0-9]+)$
            /x;
            # unparseable/missing create_time skips the volume: for a
            # warn-only sweep a false negative beats a false positive
            my $ct = _snap_epoch($v->{create_time});
            next if !$ct || $now - $ct < 3600;
            my $pve = _ontap_to_pve($vn, $prefix);
            warn "stranded volume '$vn' (no namespace inside - likely an"
                . " interrupted allocation) consumes space invisibly; remove"
                . " it with 'pvesm free $storeid:$pve' or on ONTAP\n";
        }

        for my $v (($scfg->{debug} // 0) >= 1 ? @$vols : ()) {
            my $vn = $v->{name} // next;
            next if ($v->{state} // '') ne 'online';
            next if $vn !~ m/^\Q$prefix\Ebase_[0-9]+_disk_[0-9]+$/;
            my $uuid = $v->{uuid} // next;
            next if $api->get_snapshot_by_name($uuid, $BASE_SNAP);
            _debug(
                $scfg, 1,
                "base volume '$vn' has no '$BASE_SNAP' snapshot (templating was"
                    . " interrupted, or the snapshot was deleted): its next"
                    . " linked clone takes it",
            );
        }

        # the unlocked emptiness test is only a pre-filter:
        # _cleanup_cg_if_empty re-fetches the CG and confirms it is empty
        # under the per-VM lock, so neither a concurrent allocation nor a
        # live VM whose CG reply lacks its members loses its CG. That lock is
        # a pmxcfs one, which cannot be had without quorum, and the sweep
        # holds up pvestatd's poll: it is not waited for long (a busy lock
        # means the VM is being worked on), the CG is left to a later sweep.
        my $cgs = $api->list_consistency_groups("${prefix}${CG_PREFIX}*") // [];
        my $quorate = eval { PVE::Cluster::check_cfs_quorum(1) };
        for my $cg (@$cgs) {
            next if @{$cg->{volumes} // []};
            my ($vmid) = (($cg->{name} // '') =~ m/\Q$CG_PREFIX\E([0-9]+)$/);
            next if !defined($vmid);
            if (!$quorate) {
                _debug($scfg, 1, "empty CG '$cg->{name}' left for later: no cluster quorum");
                next;
            }
            eval {
                _cg_lock(
                    $scfg, $vmid,
                    sub { _cleanup_cg_if_empty($api, $vmid, $prefix, $scfg) },
                    $SWEEP_LOCK_WAIT,
                );
            };
            if (my $err = $@) {
                if ($err =~ m/got lock request timeout/) {
                    _debug($scfg, 1, "empty CG '$cg->{name}' left for later: VM $vmid is busy");
                    next;
                }
                chomp $err;
                warn "could not reap empty CG '$cg->{name}': $err\n";
            }
        }
    };
    warn "stranded-object sweep for '$storeid' incomplete: $@\n" if $@;
}

# Problems of a configuration made before 'pvesm add' refused them: warned
# about at most hourly per storage and process, never refused, the storage
# keeps working as far as it did.
sub _warn_config_problems {
    my ($scfg, $storeid) = @_;

    return if !$storeid;
    my $now = time();
    return if $now - ($CONFIG_CHECK_TS{"$storeid/config"} // 0) < 3600;
    $CONFIG_CHECK_TS{"$storeid/config"} = $now;

    if (my $why = _mgmt_host_error($scfg->{mgmt_ip})) {
        warn "storage '$storeid': $why\n";
    }
    if (my $why = _prefix_problem($scfg->{storage_prefix})) {
        warn "storage '$storeid': storage_prefix $why\n";
    }
    # secrets saved before 'pvesm add' and 'pvesm set' checked them
    my $secrets = _current_secrets($storeid);
    for my $s (@NVME_SECRETS) {
        my $value = $secrets->{ $s->[0] } // next;
        my $why = _secret_problem($s->[0], $value) // next;
        warn "storage '$storeid': the saved $s->[0] $why: nvme-cli and the kernel refuse"
            . " it. Set it again ('$SECRET_FORMATS{ $s->[2] }{tool}' makes one)\n";
    }
    warn "storage '$storeid': nvme_dhchap_ctrl_secret is not used without"
        . " nvme_dhchap_secret: connections authenticate neither way\n"
        if $secrets->{nvme_dhchap_ctrl_secret} && !$secrets->{nvme_dhchap_secret};
}

# Storages added before 'pvesm add' refused a shared prefix (see
# _check_prefix_on_add): warned about from status() (see _housekeeping), at
# most hourly per storage on the node and in this process. The SVM UUIDs are
# only asked for when the prefix and the SVM name match, from enabled
# storages, with a short budget: status() is pvestatd's poll.
sub _warn_prefix_collisions {
    my ($api, $scfg, $storeid) = @_;

    return if !$storeid;
    my $now = time();
    return if $now - ($CONFIG_CHECK_TS{"$storeid/prefix"} // 0) < 3600;
    $CONFIG_CHECK_TS{"$storeid/prefix"} = $now;

    my @others = grep { !$_->[1]{disable} } @{ _prefix_namesakes($storeid, $scfg) // [] };
    return if !@others;
    my $uuid = $api->with_timeout(5, sub { $api->get_svm_uuid() });
    my $prefix = _prefix($scfg);
    my $shown = length($prefix) ? "storage_prefix '$prefix'" : 'no storage_prefix';
    for my $o (@others) {
        my ($id, $other) = @$o;
        my $theirs = eval { _svm_uuid_of($id, $other, 5) };
        next if defined($theirs) && $theirs ne $uuid;
        warn "storage '$storeid': storage '$id' has $shown on "
            . (defined($theirs) ? 'the same SVM' : "an SVM named '$scfg->{vserver}'")
            . (defined($theirs) ? '' : ' (whether it is the same could not be checked)')
            . ": two storages with one prefix on one SVM see, and can delete, each"
            . " other's volumes and share the VMs' consistency groups. Move one"
            . " storage's disks to a storage with its own prefix (ontapnvme-move)\n";
    }
}

sub activate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;

    die "nvme-cli not installed\n" if !_nvme_cli_installed();

    _debug($scfg, 1, "activate_storage($storeid)");

    warn "storage '$storeid': svm_scoped without svm_capacity - free-space"
        . " reporting is logical only and can mask a full aggregate; set"
        . " svm_capacity\n"
        if $scfg->{svm_scoped} && !$scfg->{svm_capacity};

    # before ONTAP is asked anything: an mgmt_ip its web server refuses
    # fails every request below
    eval { _warn_config_problems($scfg, $storeid) };
    eval { _warn_native_multipath($storeid) };

    my $copts = _connect_opts($storeid, $scfg);

    # the activation 'pvesm add' runs right after on_add_hook, under the
    # same lock: its REST calls, a host entry the hook left it included,
    # end before pmxcfs's alarm. Taken in any case, so that a later
    # activation in a long-lived worker is not bound by it.
    my $add_end = delete $ADD_LOCK_END{$storeid};
    my $in_add = defined($add_end) && $add_end > time();
    local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END = $in_add
        ? PVE::Storage::OntapNvmeTcp::Api::lock_end($add_end - time())
        : $PVE::Storage::OntapNvmeTcp::Api::LOCK_END;

    # check_connection found the management API down, and this node
    # connected to the subsystem: nothing here waits for ONTAP
    if (_api_down($scfg, $storeid)) {
        _activate_tls_preflight($scfg, $storeid) if $scfg->{nvme_tls};
        _nvme_ensure_connected($scfg, undef, $copts, $storeid);
        return 1;
    }

    my $api = _api($scfg, $storeid);

    # what this asks ONTAP shares one budget (see $ACTIVATE_BUDGET); once
    # the subsystem and host entry are verified, usually nothing. When ONTAP
    # gives no usable answer (it answered the probe, but nothing more), a
    # node connected to the subsystem goes on without it, as above.
    my $end = time() + $ACTIVATE_BUDGET;
    my $nqn = eval { _verify_activation($api, $scfg, $storeid, $end) };
    if (my $err = $@) {
        die "ONTAP answered too slowly for 'pvesm add' to set up the subsystem and this"
            . " node's host entry within PVE's lock on storage.cfg (" . ($err =~ s/\s+\z//r)
            . "): retry the add when ONTAP answers faster\n"
            if $in_add && PVE::Storage::OntapNvmeTcp::Api::is_budget_error($err)
            && !_live_subsys_nqns($scfg, $storeid);
        die $err if !_ontap_unavailable($err) || !_live_subsys_nqns($scfg, $storeid);
        _mark_api_down($scfg, $storeid);
        chomp $err;
        warn "storage '$storeid': cannot check subsystem '$scfg->{subsystem}' on ONTAP"
            . " ($err); going on with this node's live NVMe/TCP connections to it\n";
        _activate_tls_preflight($scfg, $storeid) if $scfg->{nvme_tls};
        _nvme_ensure_connected($scfg, undef, $copts, $storeid);
        return 1;
    }
    _activate_tls_preflight($scfg, $storeid, $nqn) if $scfg->{nvme_tls};
    _nvme_ensure_connected($scfg, $api, $copts, $storeid, $end, $nqn);

    # the sweeps and the search for storages sharing the prefix run from
    # status() (see _housekeeping)

    return 1;
}

# Native NVMe multipath shows one device per namespace and spreads its I/O
# over every path, failing over between them as ONTAP's ANA states change.
# A node booted with nvme_core.multipath=N shows each path as a device of its
# own instead: path() hands QEMU the first one it finds, and the VM's I/O
# stays on that one path whatever happens to its LIF or ONTAP node. Warned
# about hourly per storage on the node, from sysfs; nothing is refused, such
# a node goes on working as it did.
sub _warn_native_multipath {
    my ($storeid) = @_;

    my $mp = eval { file_read_firstline("$SYSFS/module/nvme_core/parameters/multipath") };
    return if ($mp // '') !~ /\A\s*N\s*\z/;
    return if !_stamp_due($storeid, 'multipath', 3600);

    warn "storage '$storeid': native NVMe multipath is off on this node"
        . " (nvme_core.multipath=N): each path to a namespace is a device of its own, and a VM"
        . " uses one of them, with no failover when its LIF or ONTAP node goes away (takeover,"
        . " upgrade). The plugin requires native NVMe multipath: remove nvme_core.multipath=N"
        . " from /etc/modprobe.d (then 'update-initramfs -u -k all') or from the kernel command"
        . " line (/etc/default/grub, then 'update-grub'; on a node booted through"
        . " proxmox-boot-tool, /etc/kernel/cmdline or /etc/default/grub, then"
        . " 'proxmox-boot-tool refresh'), and reboot the node\n";
}

# The TLS pre-flight of an activation, for the subsystem's NQN $nqn or the
# one a check recorded. The keyring insert comes with the activation check,
# and with this pre-flight when the NQN is known: a PSK gone from the
# keyring since then is loaded again. When the key is still missing, the
# next activation runs the check again. A storage with nvme_tls but no
# nvme_tls_psk, which 'pvesm add' and 'pvesm set' no longer accept, keeps
# the outcome it had: it fails where the check of earlier releases fails
# (tlshd down, or no NVMe PSK at all in the keyring), now saying that the
# PSK is not configured, and where it passes (a key loaded by hand, of any
# identity version, or by another storage), it is warned about hourly: it
# connects without TLS all the same.
sub _activate_tls_preflight {
    my ($scfg, $storeid, $nqn) = @_;

    $nqn //= _known_target_nqn($scfg, $storeid);
    my $psk = _nvme_auth($storeid)->{tls_psk};
    if (defined($nqn) && $psk) {
        # it only warns, but for an abort of the task
        eval { _nvme_tls_keyring_insert($storeid, $nqn, _get_host_nqn(), $psk, 0) };
        die $@ if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($@);
    }
    eval { _nvme_tls_preflight($storeid, $nqn, !$psk, $scfg) };
    if (my $err = $@) {
        _forget_activation($storeid);
        die $err;
    }
    return if $psk;

    my $now = time();
    return if $now - ($CONFIG_CHECK_TS{"$storeid/tls-psk"} // 0) < 3600;
    $CONFIG_CHECK_TS{"$storeid/tls-psk"} = $now;
    warn "storage '$storeid': nvme_tls is set but nvme_tls_psk is not: connections are made"
        . " WITHOUT TLS (no NVMe TLS PSK in the kernel keyring is used). Set nvme_tls_psk"
        . " ('nvme gen-tls-key' makes one), or delete nvme_tls\n";
}

# nvme-cli, which connections and device lookups run
sub _nvme_cli_installed {
    return -x '/usr/sbin/nvme';
}

sub deactivate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;

    return 1;
}

sub activate_volume {
    my ($class, $storeid, $scfg, $volname, $snapname, $cache,
        $hints) = @_;

    # before anything is allocated for a copy that would read the snapshot
    # (see path); deactivate_volume stays tolerant, PVE's cleanup paths
    # pass the snapshot name too
    _refuse_snapshot_read($snapname);

    # while the management API does not answer, no portal discovery
    my $api = _api_down($scfg, $storeid) ? undef : _api($scfg, $storeid);
    _nvme_ensure_connected($scfg, $api, _connect_opts($storeid, $scfg), $storeid);

    # PVE uses a volume for I/O after activating it, through path(), which
    # does not fail for a volume without a device here (see path): the
    # checks that name what is wrong (namespace missing or offline on
    # ONTAP, not visible on this node after connecting and waiting) are made
    # here. The name is always resolved again, never taken from what this
    # process (or the one it forked from) cached before: the volume may
    # have been renamed since and its name given to another namespace (see
    # %NS_CACHE). The device found is cached for the path() that follows.
    my (undef, $name) = $class->parse_volname($volname);
    _volume_device($scfg, $storeid, _pve_to_ontap($name, _prefix($scfg)), 1, 1);

    # the device is there (native multipath keeps it while its paths come
    # back), but its I/O waits for a path: said, not refused
    if (my @paths = _paths_not_live($scfg, _known_target_nqn($scfg, $storeid))) {
        warn "volume '$volname': no NVMe/TCP path to subsystem '"
            . ($scfg->{subsystem} // '') . "' is live on this node (" . join(', ', @paths)
            . "): its I/O waits until the kernel has one back\n";
    }

    return 1;
}

sub deactivate_volume {
    my ($class, $storeid, $scfg, $volname, $snapname, $cache) = @_;

    return 1;
}

# =====================================================================
# Volume size operations
# =====================================================================

sub volume_size_info {
    my ($class, $scfg, $storeid, $volname, $timeout) = @_;

    my ($vtype, $name) = $class->parse_volname($volname);

    # while the management API does not answer (see check_connection), the
    # size this node's kernel shows for the namespace: a VM start regenerates
    # its cloud-init drive and asks for the drive's size first
    return _host_volume_size($class, $scfg, $storeid, $volname)
        if _api_down($scfg, $storeid);

    my $api = _api($scfg, $storeid);
    my $ontap_name = _pve_to_ontap($name, _prefix($scfg));

    # PVE bounds this call ($timeout: 3 s for an efidisk, 5 s for a backup or
    # a resize, 10 s for an import or a clone), with values sized for a local
    # stat or qemu-img. The lookup (up to two GETs) gets that wall-clock
    # budget, but never less than $SIZE_INFO_MIN_TIMEOUT: a hung management
    # API then costs these callers seconds instead of up to a minute (two
    # GETs at the client's 30 s), while a slow but working one does not fail
    # a VM creation or a backup.
    my $lookup = sub { _find_ns_for_volume($api, $ontap_name) };
    my $ns = eval {
        if (defined($timeout)) {
            my $budget = $timeout > $SIZE_INFO_MIN_TIMEOUT
                ? $timeout
                : $SIZE_INFO_MIN_TIMEOUT;
            return $api->with_deadline($budget, $lookup);
        }
        return $lookup->();
    };
    if (my $err = $@) {
        die $err if !_ontap_unavailable($err);
        _mark_api_down($scfg, $storeid);
        return _host_volume_size($class, $scfg, $storeid, $volname);
    }

    # never a size of 0 for a disk that is not there: callers would record
    # it in the VM config or allocate a 0-byte copy of it
    die "namespace of volume '$volname' not found on ONTAP"
        . " (/vol/$ontap_name)\n"
        if !$ns;
    my $size = $ns->{space}{size};
    die "ONTAP reported no size for the namespace of volume '$volname'\n"
        if !defined($size);
    my $used = $ns->{space}{used} // 0;

    return wantarray ? ($size, 'raw', $used, undef) : $size;
}

# volume_size_info without the management API: the size this node's kernel
# shows for the volume's namespace device (found as activation finds it),
# space used unknown (0).
sub _host_volume_size {
    my ($class, $scfg, $storeid, $volname) = @_;

    my (undef, $vname) = $class->parse_volname($volname);
    my $dev = _volume_device($scfg, $storeid, _pve_to_ontap($vname, _prefix($scfg)));
    my ($name) = ($dev // '') =~ m{\A/dev/(nvme[0-9]+n[0-9]+)\z};
    my $size = defined($name) ? _host_dev_bytes($name) : undef;
    die "the ONTAP management API does not answer, and this node cannot read the size of"
        . " volume '$volname' (" . ($dev // 'no device') . ")\n"
        if !$size;

    return wantarray ? ($size, 'raw', 0, undef) : $size;
}

# Grow a disk: the FlexVol first, so the namespace never outgrows its
# container (when the FlexVol cannot grow, nothing has changed), then the
# namespace, then this node's view of it (see _host_wait_ns_size). Neither
# ever shrinks: a FlexVol that autosize already grew past the new target
# keeps its size, and a smaller disk size is refused.
sub volume_resize {
    my ($class, $scfg, $storeid, $volname, $size, $running, $snapname) = @_;

    # APIVER 15 may pass $snapname; only meaningful with snapshot-as-volume-
    # chain, which this plugin does not implement.
    die "resizing a snapshot is not supported by the ONTAP NVMe/TCP plugin\n"
        if $snapname;

    my ($vtype, $name, $vmid) = $class->parse_volname($volname);
    _debug($scfg, 1, "volume_resize($volname, size=$size)");
    my $api = _api($scfg, $storeid);
    my $ontap_name = _pve_to_ontap($name, _prefix($scfg));

    # use the tolerant lookup so resizing also works for cloned volumes whose
    # namespace name differs from the volume name
    my $ns = _find_ns_for_volume($api, $ontap_name);
    die "namespace not found for '$ontap_name'\n" if !$ns;

    my $cur_ns = $ns->{space}{size};
    die "ONTAP reported no size for namespace '$ns->{name}'; not resizing"
        . " it\n"
        if !defined($cur_ns);
    die "shrinking disks is not supported ('$volname' has $cur_ns bytes,"
        . " $size requested)\n"
        if $size < $cur_ns;

    my $vol = $api->get_volume_space($ontap_name);
    die "volume '$ontap_name' not found\n" if !$vol || !$vol->{uuid};
    my $cur_vol = $vol->{space}{size};
    die "ONTAP reported no size for volume '$ontap_name'; not resizing it\n"
        if !defined($cur_vol);

    # size the FlexVol for the snapshot reserve it actually has: the storage
    # options that set it may have changed since it was created
    my $reserve = $vol->{space}{snapshot}{reserve_percent}
        // _snapshot_reserve_pct($scfg);
    my ($ns_bytes, $vol_bytes) =
        _size_plan(POSIX::ceil($size / 1024), $reserve);
    _debug(
        $scfg, 2,
        "volume_resize: namespace $cur_ns -> $ns_bytes, FlexVol $cur_vol ->"
            . " $vol_bytes (reserve $reserve%)",
    );

    # keep the autosize grow ceiling tracking the new size, never lowering
    # it. Raised before the FlexVol grows: ONTAP requires the ceiling to be
    # at least the volume size, and this order satisfies that whatever ONTAP
    # does with a ceiling the new size overtakes. Best-effort, as before.
    if ($scfg->{autosize} // 1) {
        my $max_pct = $scfg->{autosize_max_percent} || 300;
        my $ceiling = int($vol_bytes * $max_pct / 100);
        my $cur_max = $vol->{autosize}{maximum};
        if (!defined($cur_max) || $ceiling > $cur_max) {
            eval { $api->set_volume_autosize($vol->{uuid}, $ceiling); };
            # an abort of the task ends the resize before anything grows
            die $@ if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($@);
            warn "autosize update for $ontap_name: $@\n" if $@;
        }
    }

    if ($vol_bytes > $cur_vol) {
        eval { $api->resize_volume($vol->{uuid}, $vol_bytes); };
        if (my $err = $@) {
            die "cannot grow volume '$ontap_name' to $vol_bytes bytes, disk"
                . " left at $cur_ns bytes: $err";
        }
    }

    if ($ns_bytes > $cur_ns) {
        eval { $api->resize_namespace($ns->{uuid}, $ns_bytes); };
        if (my $err = $@) {
            die "cannot grow namespace '$ns->{name}' to $ns_bytes bytes: $err";
        }
    }

    _host_wait_ns_size($ns, $size, $running, $vmid);

    return 1;
}

# =====================================================================
# Snapshot operations (CG with per-volume fallback)
# =====================================================================

sub volume_snapshot {
    my ($class, $scfg, $storeid, $volname, $snap, $running) = @_;

    my ($vtype, $name, $vmid) = $class->parse_volname($volname);
    _debug($scfg, 1, "volume_snapshot($volname, snap=$snap)");
    my $api = _api($scfg, $storeid);
    my $prefix = _prefix($scfg);

    my $snap_name = _snap_name($snap);
    my $comment = "PVE snapshot for VM $vmid at "
        . strftime("%Y-%m-%d %H:%M:%S", localtime);

    # a rollback this process did is over once the VM has a new snapshot
    delete @CG_RESTORED{ grep { m{^\Q$vmid/\E} } keys %CG_RESTORED };
    delete @COPIES_CHECKED{ grep { m{^\Q$vmid/\E} } keys %COPIES_CHECKED };

    my $taken = $CG_SNAP_TAKEN{"$vmid/$snap"} //= {};

    return _cg_lock($scfg, $vmid, sub {
        my $ontap_name = _pve_to_ontap($name, $prefix);

        # CG-level snapshot first (atomic multi-disk) - but only when this
        # disk is actually a member: a CG snapshot taken for a non-member
        # would "succeed" while silently not covering this disk at all
        my $cg = _get_cg_for_vm($api, $vmid, $prefix);
        if (_cg_member($cg, $ontap_name)) {
            my $existing = $api->get_cg_snapshot_by_name(
                $cg->{uuid}, $snap_name,
            );
            if ($existing) {
                # taken by this operation for an earlier disk: it covers
                # this one too (see %CG_SNAP_TAKEN)
                return undef if $taken->{ $cg->{uuid} };
                _refuse_stale_snapshot(
                    $snap, $existing, "consistency group '$cg->{name}'",
                );
            }
            $taken->{ $cg->{uuid} } = 1;
            eval {
                $api->create_cg_snapshot(
                    $cg->{uuid}, $snap_name, $comment,
                );
            };
            my $err = $@;
            if (!$err) {
                _verify_cg_snapshot($api, $cg, $snap_name);
                return undef;
            }
            # an abort of the task ends the snapshot, never with a per-volume
            # one in place of the CG's
            die $err if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
            # the reply may have been lost after ONTAP took the snapshot
            my $found = eval { $api->get_cg_snapshot_by_name($cg->{uuid}, $snap_name) };
            die $@ if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($@);
            if ($found) {
                _debug(
                    $scfg, 1,
                    "CG snapshot '$snap_name' taken despite: " . ($err =~ s/\s+\z//r),
                );
                return undef;
            }
            delete $taken->{ $cg->{uuid} };
            warn "CG snapshot failed, falling back to a per-volume snapshot"
                . " for '$ontap_name': $err\n";
        }
        elsif ($cg) {
            warn "volume '$ontap_name' is not a member of the VM's CG -"
                . " taking a per-volume snapshot (not atomic with the VM's"
                . " other disks)\n";
        }

        # fallback: per-volume snapshot
        my $vol_uuid = _get_vol_uuid($api, $name, $prefix);
        die "volume '$name' not found\n" if !$vol_uuid;

        # each disk is snapshotted once, and a CG snapshot of this operation
        # returned above: a snapshot of this name on the volume is not ours
        my $existing = $api->get_snapshot_by_name($vol_uuid, $snap_name);
        _refuse_stale_snapshot($snap, $existing, "volume '$ontap_name'")
            if $existing;
        $api->create_snapshot($vol_uuid, $snap_name, $comment);
        _verify_snapshot(
            $api, "snapshot '$snap_name' of volume '$ontap_name'",
            sub { $api->get_snapshot_by_name($vol_uuid, $snap_name) },
        );

        return undef;
    });
}

# Refuse a rollback that would delete newer PVE snapshots: an ONTAP restore
# deletes every snapshot newer than the one it restores, while PVE would go on
# listing them (see _rollback_victims); or one of a CG snapshot that can be
# restored neither as a whole nor disk by disk (see _cg_restore_split). PVE
# calls this for every disk before stopping the VM and locking it for the
# rollback, and again right before each disk's rollback.
sub volume_rollback_is_possible {
    my ($class, $scfg, $storeid, $volname, $snap, $blockers) = @_;

    $blockers //= []; # not passed by every caller
    my ($vtype, $name, $vmid) = $class->parse_volname($volname);
    my $api = _api($scfg, $storeid);
    my $prefix = _prefix($scfg);
    my $volid = "$storeid:$volname";

    # restored already, with the first disk of its consistency group: what
    # that restore left behind (newer snapshots ONTAP may still list) is no
    # reason to stop half-way
    return 1
        if _cg_restored_with($api, $vmid, _pve_to_ontap($name, $prefix), $prefix, $snap);

    my $victims = _rollback_victims($api, $vmid, $name, $prefix, $snap, $volid);
    push @$blockers, @{$victims->{blockers}};
    _refuse_rollback_blockers($victims, $snap, $volid);
    _refuse_cg_topology($api, $vmid, $victims, $snap, $prefix);
    _warn_rollback_foreign($victims, $storeid, $vmid, $snap);

    return 1;
}

# Refuse, in volume_rollback_is_possible's words, the rollback of a CG member
# to a CG snapshot _cg_restore_split refuses, or that is to be restored disk
# by disk while a disk has no copy of its own of it: what ONTAP holds tells
# so before anything changes. How ONTAP answers the CG restore itself is
# only known when it is sent (see volume_snapshot_rollback): the disks'
# copies are looked up here for a CG that can be restored as a whole too,
# outside the VM's lock, so that the restore of each disk that follows a
# refusal finds them looked up (see %COPIES_CHECKED). Such a lookup that
# fails is no reason to refuse that rollback: it is made again under the
# lock, should ONTAP refuse the CG restore.
sub _refuse_cg_topology {
    my ($api, $vmid, $victims, $snap, $prefix) = @_;

    return if !$victims->{member};
    my $cg = $victims->{cg};
    my $snap_obj = $api->get_cg_snapshot_detail($cg->{uuid}, _snap_name($snap)) // return;
    my $why = eval { _cg_restore_split($api, $cg, $snap_obj, $snap, $prefix) };
    die "can't rollback, $@" if $@;
    if (!defined($why)) {
        # a lookup that fails is made again under the lock; an abort of the
        # task must keep PVE from stopping the VM for the rollback
        my $looked = eval { _member_copies($api, $vmid, $cg, $snap, $prefix); 1 };
        die $@ if !$looked && PVE::Storage::OntapNvmeTcp::Api::is_interrupt($@);
        _vouch_member_copies($vmid, $cg, $snap, $victims->{vol_uuid}) if $looked;
        return;
    }
    eval { _refuse_missing_copies($snap, $why, _member_copies($api, $vmid, $cg, $snap, $prefix)) };
    die "can't rollback, $@" if $@;
    _vouch_member_copies($vmid, $cg, $snap, $victims->{vol_uuid});
}

# The restore ONTAP is asked for under the per-VM lock gets what is left of
# the lock's time to end. One ONTAP accepted and has not finished by then
# (a job, see the client's restore_cg_snapshot) is no failure: PVE would
# leave the VM locked for a rollback that ONTAP completes a moment later.
# It is followed after the lock, which only reads need, for $RESTORE_WAIT
# seconds. Once restored, the disk's namespace is waited for (see
# _await_restored_namespace).
sub volume_snapshot_rollback {
    my ($class, $scfg, $storeid, $volname, $snap) = @_;

    my ($vtype, $name, $vmid) = $class->parse_volname($volname);
    my $api = _api($scfg, $storeid);
    my $prefix = _prefix($scfg);
    my $snap_name = _snap_name($snap);
    my $volid = "$storeid:$volname";
    my $ontap_name = _pve_to_ontap($name, $prefix);

    # the restore under way when the lock's time was up: { job, cg }, the
    # job as the client gives it and the UUID of the CG it restores, if any
    my $pending;

    _cg_lock($scfg, $vmid, sub {
        my $started = time();

        # the CG restore done for an earlier disk of this VM reverted this
        # one too: a second one would only redo it (or collide with it)
        return undef
            if _cg_restored_with($api, $vmid, $ontap_name, $prefix, $snap);

        # the same guard as volume_rollback_is_possible, on what ONTAP holds
        # now and under the lock, so a direct call cannot skip it either
        my $victims =
            _rollback_victims($api, $vmid, $name, $prefix, $snap, $volid);
        _refuse_rollback_blockers($victims, $snap, $volid);
        _warn_rollback_foreign($victims, $storeid, $vmid, $snap);

        # CG-level rollback only for an actual member: triggered from a
        # non-member disk it would revert the OTHER disks instead of this one
        my $cg = $victims->{cg};
        my ($snap_obj, $split);
        if ($victims->{member}) {
            $snap_obj = $api->get_cg_snapshot_detail($cg->{uuid}, $snap_name);
            $split = _cg_restore_split($api, $cg, $snap_obj, $snap, $prefix) if $snap_obj;
            # every disk needs a copy of its own to be restored from:
            # volume_rollback_is_possible looked them up right before,
            # outside the lock (see _member_copies). A caller that did not go
            # through it has them looked up now.
            _refuse_missing_copies($snap, $split,
                _member_copies($api, $vmid, $cg, $snap, $prefix, $victims->{vol_uuid}))
                if defined($split);
        }

        # A restore leaves nothing to clean up after it: it may use the time
        # the lock keeps for an operation's rollback (see _cleanup_secs). An
        # SVM-scoped restore is only sent with 30 s left (see the client's
        # _request): within the lock's 38 s, the lookups above would get
        # 8 s, and a slow ONTAP would fail every retry of the rollback.
        local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END =
            PVE::Storage::OntapNvmeTcp::Api::lock_end(_cleanup_secs($started), 1);

        if ($victims->{member}) {
            if ($snap_obj && !defined($split)) {
                my $job;
                eval { $api->restore_cg_snapshot($cg->{uuid}, $snap_obj->{uuid}, \$job) };
                my $err = $@;
                if (!$err) {
                    $CG_RESTORED{"$vmid/$snap"}{ $cg->{uuid} } = 1;
                    return undef;
                }
                if ($job) {
                    $pending = { job => $job, cg => $cg->{uuid} };
                    return undef;
                }
                # A member removed after the snapshot that it never covered
                # (an orphan RAM-state volume freed since) cannot be seen in
                # the snapshot, while ONTAP documents the CG's snapshots as
                # invalid for a CG restore from then on. Only ONTAP's own
                # refusal of the request (4xx, which leaves every volume as it
                # was) lets this disk be restored on its own; a failed or
                # unconfirmed job may have reverted some members and is
                # reported as it is.
                my $status =
                    PVE::Storage::OntapNvmeTcp::Api::error_http_status($err) // 0;
                die $err
                    if $status < 400 || $status > 499
                    || $err !~ m{\bon PATCH /api/application/consistency-groups/};
                chomp(my $msg = $err);
                $split = "ONTAP refused to restore the CG ($msg)";
                # what volume_rollback_is_possible looked up, which the
                # restore's time need not cover
                _refuse_missing_copies($snap, $split,
                    _member_copies($api, $vmid, $cg, $snap, $prefix, $victims->{vol_uuid}));
            }
            # the CG's membership is never changed here: ONTAP would take
            # every CG snapshot of the VM for invalid afterwards
            _task_warn(
                "rollback of '$volid' to '$snap': $split; restoring the disk"
                    . " from its own copy of the snapshot instead of restoring CG"
                    . " $cg->{name}\n",
            ) if defined($split);
        }

        # fallback: per-volume rollback
        my $vol_uuid = $victims->{vol_uuid};

        my $own = $api->get_snapshot_by_name($vol_uuid, $snap_name);
        die "snapshot '$snap' not found for '$name'"
            . " (neither CG-level nor per-volume)\n"
            if !$own;

        my $job;
        eval { $api->restore_snapshot($vol_uuid, $own->{uuid}, \$job) };
        if (my $err = $@) {
            die $err if !$job;
            $pending = { job => $job };
        }

        return undef;
    });

    if ($pending) {
        warn "rollback of '$volid' to '$snap': ONTAP has not finished the restore yet (job"
            . " $pending->{job}{uuid}); waiting for it, for $RESTORE_WAIT s at most\n";
        $api->follow_job($pending->{job}, $RESTORE_WAIT);
        $CG_RESTORED{"$vmid/$snap"}{ $pending->{cg} } = 1 if defined($pending->{cg});
    }

    _await_restored_namespace($storeid, $api, $ontap_name, $volid, $vmid);

    return undef;
}

# ONTAP has the namespace of a volume offline while it restores it, and the
# management API can be slow to answer right after: a VM started then does
# not find its disk. Wait until ONTAP shows the namespace of volume
# $ontap_name online again, for $RESTORE_SETTLE seconds, and note it for the
# activation that follows in this process (see _volume_device): a rollback
# to a snapshot with RAM state starts the VM at once. PVE starts it once all
# of the VM's ($vmid) disks are rolled back, so the notes of the disks
# before count from the last one. The rollback is done by now and does not
# fail here, unless the task is aborted: what could not be seen is said,
# and the start of the VM says the rest.
sub _await_restored_namespace {
    my ($storeid, $api, $ontap_name, $volid, $vmid) = @_;

    # by the clock, and by the count: a lookup that fails at once must not
    # be made more often for it. Each waits $ACTIVATE_GET_TIMEOUT seconds for
    # its answer, as an activation's: one that gets none is made again on a
    # new connection, sooner than the client's own timeout would allow.
    # ONTAP's refusal of the lookup (the account, its role) would only be
    # given again.
    my $end = time() + $RESTORE_SETTLE;
    my $tries = int($RESTORE_SETTLE / 2);
    my ($ns, $err);
    while (1) {
        $ns = eval {
            $api->with_timeout(
                $ACTIVATE_GET_TIMEOUT, sub { _find_ns_for_volume($api, $ontap_name) },
            );
        };
        $err = $@;
        die $err if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
        last if $ns && ($ns->{status}{state} // 'online') eq 'online';
        last if $err && !_ontap_unavailable($err);
        last if --$tries <= 0 || time() + 2 > $end;
        _pause(2);
    }

    my $state = $ns ? $ns->{status}{state} // 'online' : undef;
    if (defined($state) && $state eq 'online') {
        return if !defined($storeid) || !defined($ns->{uuid});
        my $now = time();
        for my $entry (values %NS_CACHE) {
            $entry->{restored} = $now
                if defined($entry->{restored}) && ($entry->{pid} // 0) == $$
                && ($entry->{vmid} // '') eq ($vmid // '');
        }
        $NS_CACHE{"$storeid/$ontap_name"} = {
            uuid => $ns->{uuid}, name => $ns->{name}, pid => $$, time => $now,
            restored => $now, vmid => $vmid,
        };
        return;
    }

    chomp($err) if $err;
    warn "'$volid' is restored, but its namespace "
        . (defined($state) ? "is still $state on ONTAP"
            : $err ? "could not be looked up ($err)"
            : 'is not found on ONTAP')
        . " ${RESTORE_SETTLE} s later: a VM started on it now may not find its disk\n";
}

sub volume_snapshot_delete {
    my ($class, $scfg, $storeid, $volname, $snap, $running) = @_;

    my ($vtype, $name, $vmid) = $class->parse_volname($volname);
    my $api = _api($scfg, $storeid);
    my $prefix = _prefix($scfg);
    my $snap_name = _snap_name($snap);

    # a later snapshot of that name in this process is a new one again
    delete $CG_SNAP_TAKEN{"$vmid/$snap"};
    delete $COPIES_CHECKED{"$vmid/$snap"};

    return _cg_lock($scfg, $vmid, sub {
        # delete every same-named snapshot, CG-level and per-volume: a create
        # race can leave duplicates with one name, and the CG/per-volume
        # fallback can leave both kinds under one PVE snapshot name - leaving
        # any behind would make a later snapshot of that name fail (see
        # _refuse_stale_snapshot). Attempt all deletions before failing, so
        # one error does not strand the remaining copies.
        my @errors;
        my $ontap_name = _pve_to_ontap($name, $prefix);
        my @vols = ($ontap_name);

        my $cg = _get_cg_for_vm($api, $vmid, $prefix);
        if ($cg) {
            my $snaps = $api->list_cg_snapshots($cg->{uuid}, $snap_name) // [];
            for my $s (@$snaps) {
                eval { $api->delete_cg_snapshot($cg->{uuid}, $s->{uuid}); };
                next if !$@;
                # an abort of the task ends the delete, not only this copy
                die $@ if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($@);
                push @errors, "cg: $@";
                push @vols, grep { $_ ne $ontap_name }
                    map { $_->{name} // () } @{$cg->{volumes} // []};
            }
        }

        my $vol_uuid = _get_vol_uuid($api, $name, $prefix);
        if ($vol_uuid) {
            my $snaps = $api->list_snapshots($vol_uuid, $snap_name) // [];
            for my $s (@$snaps) {
                eval { $api->delete_snapshot($vol_uuid, $s->{uuid}); };
                next if !$@;
                die $@ if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($@);
                push @errors, "volume: $@";
            }
        }

        if (@errors) {
            # ONTAP's own refusal says neither who holds the snapshot nor how
            # to release it: say so first (the usual holder is a clone made
            # from it on ONTAP, e.g. for a file-level restore)
            my %seen;
            my $hint = _clone_hold_hint(
                $api, $scfg, \@errors, [grep { !$seen{$_}++ } @vols], $snap_name,
            );
            die "failed to delete snapshot '$snap': "
                . (defined($hint) ? "$hint. ONTAP said: " : '')
                . join('; ', @errors);
        }

        return undef;
    });
}

sub volume_snapshot_info {
    my ($class, $scfg, $storeid, $volname) = @_;

    my ($vtype, $name, $vmid) = $class->parse_volname($volname);
    my $api = _api($scfg, $storeid);
    my $prefix = _prefix($scfg);
    my $ontap_name = _pve_to_ontap($name, $prefix);

    # virtual size of the volume (APIVER 15); the namespace size is the
    # volume's virtual size for our raw block volumes
    my $ns = _find_ns_for_volume($api, $ontap_name);
    my $vsize = $ns ? ($ns->{space}{size} // 0) : 0;

    my %seen;
    my %result;
    my $snap_filter = "${SNAP_PREFIX}*";

    my $record = sub {
        my ($s) = @_;
        my $pve = _parse_snap_name($s->{name}) // return;
        return if $seen{$pve}++;
        $result{$pve} = {
            id             => $s->{uuid} // '',
            timestamp      => _snap_epoch($s->{create_time}),
            'virtual-size' => $vsize,
        };
    };

    # CG-level snapshots
    my $cg = _get_cg_for_vm($api, $vmid, $prefix);
    if ($cg) {
        $record->($_)
            for @{$api->list_cg_snapshots($cg->{uuid}, $snap_filter)};
    }

    # per-volume snapshots
    my $vol_uuid = _get_vol_uuid($api, $name, $prefix);
    if ($vol_uuid) {
        $record->($_)
            for @{$api->list_snapshots($vol_uuid, $snap_filter)};
    }

    return \%result;
}

# =====================================================================
# Infrastructure
# =====================================================================

sub check_connection {
    my ($class, $storeid, $scfg) = @_;

    my $mgmt_ip = $scfg->{mgmt_ip};
    return 0 if !$mgmt_ip;

    # probe the REST endpoint itself (unauthenticated, 5s cap): any real HTTP
    # answer proves the API service and its TLS are alive. A plain TCP probe
    # reports "connected" while the API service or certificate is broken.
    my ($ok, $why);
    my $api = eval { _api($scfg, $storeid) };
    if ($api) {
        $ok = $api->probe();
        $why = $api->probe_error();
    }
    else {
        # API client unbuildable (e.g. secret file not replicated yet):
        # degrade to the plain TCP probe rather than flagging the storage as
        # disconnected
        $ok = eval {
            my $sock = IO::Socket::IP->new(
                PeerHost => $mgmt_ip,
                PeerPort => 443,
                Timeout  => 5,
                Type     => IO::Socket::IP::SOCK_STREAM(),
            );
            die "TCP connect to port 443 failed\n" if !$sock;
            close($sock);
            1;
        };
        $why = $@;
        # an abort of the task says nothing of the API
        die $why if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($why);
    }
    if ($ok) {
        # a marker set meanwhile stays until it expires: an API that answers
        # the probe but not the requests (see activate_storage) is not
        # asked again on every poll
        delete $API_DOWN_WARNED{$storeid} if defined($storeid);
        return 1;
    }

    # The API does not answer. The storage stays online for VMs on a node
    # with a live connection to its subsystem (see "management API outage"):
    # activation, path() and status() of this process then leave REST alone.
    _mark_api_down($scfg, $storeid);
    return 0 if !_live_subsys_nqns($scfg, $storeid);

    if (defined($storeid) && !$API_DOWN_WARNED{$storeid}++) {
        $why = ($why // '') =~ s/\s+\z//r;
        warn "storage '$storeid': the ONTAP management API at $mgmt_ip does not answer"
            . ($why ne '' ? " ($why)" : '') . "; this node keeps using its live NVMe/TCP"
            . " connections to subsystem '$scfg->{subsystem}': VMs keep running and can"
            . " start, while anything that needs ONTAP (creating, removing or resizing"
            . " disks, snapshots, free space) fails until it answers again\n";
    }

    return 1;
}

sub get_identity {
    my ($class, $scfg, $storeid) = @_;

    # the SVM UUID is a stable identifier of the backend, independent of how
    # this storage happens to be declared in storage.cfg
    my $api = _api($scfg, $storeid);

    return $api->get_svm_uuid();
}

# =====================================================================
# Templates and linked clones (ONTAP FlexClone)
# =====================================================================

sub create_base {
    my ($class, $storeid, $scfg, $volname) = @_;

    my ($vtype, $name, $vmid, undef, undef, $isBase) =
        $class->parse_volname($volname);

    die "create_base not possible with base image\n" if $isBase;
    die "create_base on wrong vtype '$vtype'\n" if $vtype ne 'images';
    die "can only create a base image from a regular disk ('$name')\n"
        if $name !~ m/^vm-[0-9]+-disk-[0-9]+$/;

    _debug($scfg, 1, "create_base($volname)");
    # PVE runs this under its storage lock (see $LOCK_BUDGET)
    local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END =
        PVE::Storage::OntapNvmeTcp::Api::lock_end($LOCK_BUDGET);
    my $api = _api($scfg, $storeid);
    my $prefix = _prefix($scfg);

    my $src_vol = _pve_to_ontap($name, $prefix);
    (my $base_name = $name) =~ s/^vm-/base-/;
    my $base_vol = _pve_to_ontap($base_name, $prefix);

    my $vol_uuid = $api->get_volume_uuid($src_vol);
    die "volume '$src_vol' not found\n" if !$vol_uuid;
    die "base volume '$base_vol' already exists\n"
        if $api->get_volume_uuid($base_vol);

    # a template is no longer an active VM disk: detach it from the VM's
    # consistency group, then rename the FlexVol vm_* -> base_*. The contained
    # namespace path follows the rename and _find_ns_for_volume tolerates the
    # namespace keeping its original short name.
    delete $NS_CACHE{"$storeid/$src_vol"};
    _cg_lock(
        $scfg, $vmid,
        sub {
            # PVE marks the VM a template before it converts the disks (see
            # qemu-server's template API): a disk left out of the VM's CG,
            # or that ONTAP may still take out of it, is as a template's
            # disk is, and the conversion is finished by running it again
            eval {
                _detach_from_cg($api, $vmid, $src_vol, $prefix);
                $api->set_volume_name($vol_uuid, $base_vol);
            };
            if (my $err = $@) {
                die(($err =~ s/\s+\z//r) . "\nVM $vmid is a template in its configuration"
                    . " already: once the cause is fixed, 'qm template $vmid --disk <disk>'"
                    . " for this disk finishes the conversion of '$src_vol' (until then it"
                    . " may be out of the VM's consistency group, as a template's disk is)\n");
            }
            # renamed: the template is in place whatever follows, and PVE
            # must record it (see the steps below)
            eval { _cleanup_cg_if_empty($api, $vmid, $prefix, $scfg) };
            if (my $err = $@) {
                warn "volume '$src_vol' is template '$base_vol' now, but the consistency group"
                    . " of VM $vmid could not be cleaned up (pvestatd's hourly sweep removes it"
                    . " once empty): " . ($err =~ s/\s+\z//r) . "\n";
            }
        },
    );

    # a template is immutable and belongs to no VM's CG: it carries no scheduled-
    # snapshot policy of its own (linked clones spawn from the base snapshot
    # below, not from a schedule). Clears a per-volume fallback policy a pre-9.12.1
    # disk may have kept so the template is not snapshotted on a stale schedule.
    eval { $api->set_volume_snapshot_policy($vol_uuid, 'none'); };
    warn "could not clear snapshot policy on base '$base_vol': $@\n" if $@;

    # create the snapshot that linked clones (FlexClone) spawn from. The volume
    # UUID is unchanged by the rename. Not fatal: the template is in place,
    # and the first linked clone takes the snapshot (_ensure_base_snapshot).
    eval { $api->create_snapshot($vol_uuid, $BASE_SNAP, "PVE base image"); };
    warn "could not create base snapshot on '$base_vol' (the first linked"
        . " clone will take it): $@\n"
        if $@;

    return $base_name;
}

sub clone_image {
    my ($class, $scfg, $storeid, $volname, $vmid, $snap) = @_;

    _debug($scfg, 1, "clone_image($volname -> vmid=$vmid)");

    # a linked clone of a VM snapshot is not offered (volume_has_feature):
    # the FlexClone would lock that snapshot and pin the source disk, a
    # dependency PVE does not track
    die "linked clones from a snapshot are not supported by the ONTAP NVMe/TCP"
        . " plugin\n"
        if length($snap // '');

    # PVE invokes clone_image for a *linked* clone, always from a base image.
    my ($vtype, $name, $base_vmid, undef, undef, $isBase) =
        $class->parse_volname($volname);
    die "clone_image only works on base images (use full clone otherwise)\n"
        if !$isBase;

    # PVE clones under its storage lock (see $LOCK_BUDGET)
    my $started = time();
    my $until = $started + $LOCK_HOLD_SECS;
    local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END =
        PVE::Storage::OntapNvmeTcp::Api::lock_end($LOCK_BUDGET);

    my $api = _api($scfg, $storeid);
    my $prefix = _prefix($scfg);
    my $base_pve = $name;                            # base-B-disk-J
    my $base_vol = _pve_to_ontap($base_pve, $prefix); # base_B_disk_J

    my $base_uuid = $api->get_volume_uuid($base_vol);
    die "base volume '$base_vol' not found\n" if !$base_uuid;
    _ensure_base_snapshot($api, $scfg, $base_vmid, $base_uuid, $base_vol);

    # destination (clone) volume name: next free disk on the target VM
    my $clone_pve = $class->find_free_diskname($storeid, $scfg, $vmid, 'raw');
    my $clone_vol = _pve_to_ontap($clone_pve, $prefix);

    # The namespace ONTAP makes in the clone takes the name of the base's,
    # which the base holds alone: what tells it from another's in the clone,
    # read when needed only (a request less on a slow array). Another's is,
    # but for a hand-made one, an older plugin's allocation's, which a
    # storage of the prefix made in the clone it took for its own volume:
    # the path of a disk of the clone's name.
    my $alloc_path = "/vol/$clone_vol/$clone_vol";
    my ($ns_name, $leaf_read);
    my $expected_ns = sub {
        return $ns_name if $leaf_read++;
        my $leaf = eval {
            my $l = $api->list_namespaces("/vol/$base_vol/*") // [];
            @$l == 1 ? (($l->[0]{name} // '') =~ m{/([^/]+)\z})[0] : undef;
        };
        die $@ if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($@);
        $ns_name = "/vol/$clone_vol/$leaf" if defined($leaf);
        return $ns_name;
    };
    # what a rollback is told of the clone's namespace not found (see
    # _teardown_volume), read in the rollback's time ($end) when its teardown
    # runs: the base's name, or else not the path another's has
    my $ns_known = sub {
        my ($end) = @_;
        local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END =
            $end // $PVE::Storage::OntapNvmeTcp::Api::LOCK_END;
        my $want = eval { $expected_ns->() };
        return defined($want) ? (ns_name => $want) : (not_ns_name => $alloc_path);
    };

    # FlexClone the base from its base snapshot - instant and space-shared (a
    # true linked clone: no split, so it keeps sharing blocks with the base).
    # ONTAP clones the contained NVMe namespace as part of the volume.
    # the clone carries the create's mark as an allocation's volume does: a
    # clone of the same base can also have its name (a deleted disk of the
    # VMID recovered under its old name)
    my $clone_job;
    my $mark = _create_mark();
    my $unsettled = $api->unsettled_writes();
    eval { $api->clone_volume($clone_vol, $base_vol, $BASE_SNAP, \$clone_job, $mark) };
    if ($@ && _comment_refused($@)) {
        # an ONTAP that takes no comment in a FlexClone's POST: the clone
        # without the mark, which then cannot be told from another volume of
        # its name, so that none is used or deleted unless ONTAP said the
        # create done, or named the volume it made
        $mark = undef;
        eval { $api->clone_volume($clone_vol, $base_vol, $BASE_SNAP, \$clone_job) };
    }
    if (my $err = $@) {
        my $open = $api->unsettled_writes() > $unsettled;
        my $undone = _undo_volume_create(
            $api, $scfg, $storeid, $clone_vol, $clone_pve, $started, $clone_job, $err,
            $open, 0, { mark => $mark, ns_known => $ns_known },
        );
        die _create_rolled_back($err, $undone);
    }
    # a clone that could not be followed: the volume of the name must carry
    # the mark before its namespace is mapped or anything undone
    my $clone_uuid = $api->unsettled_writes() > $unsettled
        ? _confirm_unfollowed_create(
            $api, $scfg, $storeid, $clone_vol, $clone_pve, 0, { mark => $mark },
        )
        : undef;

    my ($ns, $target_nqn, %cg_sent, $map_sent, $subsys_uuid);
    eval {
        # locate the cloned namespace (named after the base's: the one the
        # clone holds) and map it to the subsystem. ONTAP may not show the
        # new clone, or its namespace, to a read yet: retry before giving up
        # on it. More than one inside: another's is there too (see below)
        my $nss = _retry_lookup(
            $scfg, "namespace of clone '$clone_vol'", _create_lookup_tries($api),
            sub {
                my $l = $api->list_namespaces("/vol/$clone_vol/*");
                return undef if !$l || !@$l;
                # one of the clone's own name, or more than one, there: the
                # base's name says which is the clone's, if any listed yet
                if (@$l > 1 || grep { ($_->{name} // '') eq $alloc_path } @$l) {
                    my $want = $expected_ns->();
                    die "the namespace of clone '$clone_vol' cannot be told from another's"
                        . " there (its base's name could not be read): left alone\n"
                        if !defined($want);
                    return undef if !grep { ($_->{name} // '') eq $want } @$l;
                }
                return $l;
            },
        );
        die "cloned namespace not found in '$clone_vol'\n" if !$nss;
        die "more than one namespace is in clone '$clone_vol', which ONTAP makes with one: left"
            . " alone - check on ONTAP whose they are\n"
            if @$nss > 1;
        $ns = $nss->[0];
        # the clone's UUID, for its rollback (see _teardown_volume), when
        # an unfollowed create did not confirm it already: the namespace's
        # place names it, one read as 1.4-7 made before the map (ONTAP said it
        # made the clone). With the clone's mark, the volume of that UUID must
        # show the clone's name and mark: the name may have passed to another
        # volume (see _confirm_clone_by_place). A namespace ONTAP gives no
        # place: the volume of the name, as after any create.
        if (!defined($clone_uuid)) {
            my $in = _ns_volume_uuid($ns);
            if (!defined($mark)) {
                $clone_uuid = $in // $api->get_volume_uuid($clone_vol);
            }
            elsif (defined($in)) {
                $clone_uuid = _confirm_clone_by_place($api, $clone_vol, $in, $mark);
            }
            else {
                my $err;
                ($clone_uuid, $err) = _confirm_followed_create(
                    $api, $scfg, $storeid, $clone_vol, $clone_pve, 0, { mark => $mark },
                );
                die $err if defined($err) && $err ne '';
            }
            die "clone '$clone_vol' is not shown by ONTAP, though its namespace is\n"
                if !defined($clone_uuid);
        }
        # the namespace ONTAP made with the clone is in it. One mapped
        # already was taken by another storage of the prefix for its own (an
        # older plugin's): ONTAP refuses to map it again, a refusal the
        # rollback takes for no map of the clone's (see _map_new_namespace)
        my $in = _ns_volume_uuid($ns);
        die "the namespace found in '$clone_vol' is in another volume (UUID $in, not"
            . " $clone_uuid): left alone\n"
            if defined($in) && defined($clone_uuid) && $in ne $clone_uuid;

        _apply_snapshot_autodelete($api, $scfg, $clone_vol, $clone_uuid);

        my $subsys = $api->get_subsystem($scfg->{subsystem});
        die "subsystem '$scfg->{subsystem}' not found\n" if !$subsys;
        $target_nqn = $subsys->{target_nqn};
        $subsys_uuid = $subsys->{uuid};
        _map_new_namespace($api, $subsys_uuid, $ns->{uuid}, \$map_sent);

        # with a budget of its own (see alloc_image)
        _cg_lock(
            $scfg, $vmid,
            sub {
                _ensure_cg(
                    $api, $vmid, $clone_vol, $prefix,
                    $scfg->{snapshot_policy} || 'none', 1, \%cg_sent,
                );
            },
            undef, $until,
        );
    };
    if (my $err = $@) {
        # out of the CG first (see alloc_image)
        my $end = PVE::Storage::OntapNvmeTcp::Api::lock_end(_cleanup_secs($started), 1);
        _undo_cg_join($scfg, $api, $vmid, $clone_vol, $prefix, \%cg_sent, $end, $clone_uuid);
        # the clone's namespace, mapped nowhere but where its map may have
        # taken effect
        # without its UUID or a mark, the volume of the name cannot be told
        # from another's (an ONTAP that took no comment): left, said below
        my $gone = defined($clone_uuid) || defined($mark)
            ? _teardown_volume($api, $clone_vol, $started, $end, {
                (defined($clone_uuid) ? (uuid => $clone_uuid) : (mark => $mark)),
                ($ns ? (ns => $ns->{uuid}) : $ns_known->($end)),
                ($map_sent ? (subsys => $subsys_uuid) : (unmapped => 1)),
            })
            : undef;
        # ONTAP said it made the clone, which its teardown did not find, or
        # left as it could not tell it: how to tell it
        warn "storage '$storeid': volume '$clone_vol' of the linked clone, which ONTAP made, "
            . (defined($gone)
                ? 'was not shown in time: it may still appear, ' . _create_volume_data(0)
                    . ' and nothing in PVE naming it. '
                    . _create_volume_ident(0, { mark => $mark }, undef,
                        "once ONTAP shows it, remove it with 'pvesm free $storeid:$clone_pve'")
                : 'was left by its rollback. '
                    . _create_volume_ident(0, { mark => $mark }, undef,
                        "remove it with 'pvesm free $storeid:$clone_pve'"))
            . "\n"
            if !$gone && !defined($clone_uuid);
        die $err if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
        die "clone of '$volname' failed: $err";
    }

    # as after an allocation: path() follows at once (see alloc_image)
    $NS_CACHE{"$storeid/$clone_vol"} = {
        uuid => $ns->{uuid}, name => $ns->{name}, pid => $$, time => time(),
        created => time(),
    } if $storeid;

    _settle_new_volume(
        $scfg, $api, $storeid, $vmid, $clone_vol, $prefix, \%cg_sent, $started,
        sub {
            # the FlexClone inherits the base volume's schedule; reconcile it
            # so the CG owns the schedule (atomic) and the clone is not
            # snapshotted twice. The clone is in place: a failure here must
            # not fail it (see alloc_image)
            eval {
                _cg_lock(
                    $scfg, $vmid,
                    sub {
                        _apply_snapshot_schedule($api, $scfg, $vmid, $clone_vol, $prefix);
                    },
                    undef, $until,
                );
            };
            if (my $err = $@) {
                die $err if PVE::Storage::OntapNvmeTcp::Api::is_interrupt($err);
                _warn_schedule_left($storeid, $scfg, $clone_vol, $err);
            }

            # make the new namespace show up on this node (see alloc_image)
            _nvme_rescan($scfg, $api, $storeid, $target_nqn, $ns->{uuid});
        },
        {
            (defined($clone_uuid) ? (uuid => $clone_uuid) : (mark => $mark)),
            ns => $ns->{uuid}, subsys => $subsys_uuid,
        },
    );

    # PVE compound volname: <base>/<clone> so it tracks the backing base image
    return "$base_pve/$clone_pve";
}

sub rename_volume {
    my ($class, $scfg, $storeid, $source_volname, $target_vmid,
        $target_volname) = @_;

    _debug($scfg, 1, "rename_volume($source_volname -> vmid=$target_vmid)");

    my ($vtype, $source_name, $source_vmid, $basename) =
        $class->parse_volname($source_volname);
    my $api = _api($scfg, $storeid);
    my $prefix = _prefix($scfg);

    # allocate a free disk name on the target VM when none was requested;
    # one given must be a name this storage parses, nothing ONTAP would read
    # as a query operator
    if (!$target_volname) {
        $target_volname =
            $class->find_free_diskname($storeid, $scfg, $target_vmid, 'raw');
    }
    else {
        my (undef, $tname, $tvmid) = $class->parse_volname($target_volname);
        die "invalid target volume name '$target_volname' for VM $target_vmid\n"
            if $tname ne $target_volname || $tvmid != $target_vmid;
    }

    my $src_vol = _pve_to_ontap($source_name, $prefix);
    my $dst_vol = _pve_to_ontap($target_volname, $prefix);

    # A linked clone keeps its base after the rename, and PVE names it
    # base-B-disk-J/vm-V-disk-I, as list_images does: returning the bare
    # name put a volid in the VM config that the storage never lists, so
    # 'qm rescan' added the same disk again as an unused one. The base is
    # read from ONTAP, as list_images does (which also restores a base
    # prefix an earlier release dropped); the parsed one stands in when
    # that lookup fails or does not show the volume yet.
    my $volid_of = sub {
        my $base = $basename;
        my $parents = eval { $api->list_volume_clone_parents($dst_vol) };
        if (my $err = $@) {
            $err =~ s/\s+\z//;
            _debug($scfg, 1, "rename_volume: clone parent of '$dst_vol' unknown: $err");
        }
        elsif (my ($rec) = grep { ($_->{name} // '') eq $dst_vol } @{$parents // []}) {
            $base = _linked_clone_base($rec->{clone}{parent_volume}{name}, $prefix);
        }
        return defined($base) ? "$storeid:$base/$target_volname" : "$storeid:$target_volname";
    };

    return $volid_of->() if $src_vol eq $dst_vol;

    my $vol_uuid = $api->get_volume_uuid($src_vol);
    die "source volume '$src_vol' not found\n" if !$vol_uuid;
    die "target volume '$dst_vol' already exists\n"
        if $api->get_volume_uuid($dst_vol);

    my $moving = defined($target_vmid) && $target_vmid != $source_vmid;

    delete $NS_CACHE{"$storeid/$src_vol"};

    # detach from the source CG while the volume still carries its old name,
    # rename the FlexVol (the contained namespace path follows), then attach
    # to the target VM's CG. The detach and the rename are those of a
    # handoff (see _detach_and_rename): when either fails, ONTAP is asked
    # what was done, a disk renamed after all is the target VM's, and one
    # renamed by neither goes back to the source VM's CG (see _unrenamed).
    # Once renamed, the disk is the target VM's: a step after the rename
    # that fails is warned about and never fails the call, which would leave
    # PVE's config on a name ONTAP no longer has, as free_image does for its
    # clean-up. Each step is tried on its own (a disk that did not join the
    # CG gets the storage's schedule of its own), but none after the alarm
    # of the lock it runs under.
    my $do_rename = sub {
        if (!$moving) {
            $api->set_volume_name($vol_uuid, $dst_vol);
            return;
        }

        my $cg = _get_cg_for_vm($api, $source_vmid, $prefix);
        my $out = "out of the consistency group of VM $source_vmid";
        my ($err, $how) = _detach_and_rename(
            $api, $source_vmid, $src_vol, $vol_uuid, $dst_vol, $prefix, $cg,
            "ONTAP time budget exhausted: not enough time left to take '$src_vol' $out and"
                . " rename it (the wait for the VMs' locks and the lookups before took most"
                . " of it); nothing was changed: retry when the VMs' other operations are"
                . " done, or when ONTAP answers faster\n",
        );
        # renamed after all (a reply lost): the steps below get what is left
        # of the clean-up's time
        local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END = $err
            ? _unrenamed($api, $err, {
                vmid => $source_vmid, src_vol => $src_vol, dst_vol => $dst_vol,
                prefix => $prefix, cg => _cg_member($cg, $src_vol) ? $cg : undef,
                scfg => $scfg, out => $out, %$how,
                again => "the same reassign to VM $target_vmid run again ('qm disk move"
                    . " ... --target-vmid $target_vmid') finishes it",
                # a run again would no longer find it: PVE picks another name
                renamed => "it is a disk of VM $target_vmid while the config of VM"
                    . " $source_vmid still names '$storeid:$source_volname': 'qm rescan"
                    . " --vmid $target_vmid' adds it to VM $target_vmid as an unused disk,"
                    . " and that entry is to be removed from the config of VM $source_vmid",
            })
            : $PVE::Storage::OntapNvmeTcp::Api::LOCK_END;

        my $policy = $scfg->{snapshot_policy} || 'none';
        my $cgname = _cg_name($target_vmid, $prefix);
        my @steps = (
            [
                sub {
                    _ensure_cg($api, $target_vmid, $dst_vol, $prefix, $policy)
                        if !_cg_exempt($dst_vol, $prefix);
                },
                "may be outside consistency group '$cgname' of VM $target_vmid: its"
                    . " snapshots are then per-volume, not atomic with the VM's other disks,"
                    . " until it is added to that group on ONTAP",
            ],
            [
                # the disk now belongs to the target VM's CG: hand its
                # schedule to that CG (clear the per-volume one) so
                # snapshots stay atomic there
                sub { _apply_snapshot_schedule($api, $scfg, $target_vmid, $dst_vol, $prefix) },
                "its snapshot schedule may not be the one its consistency group membership"
                    . " calls for: running 'pvesm set $storeid --snapshot_policy $policy'"
                    . " again reconciles it",
            ],
            [
                sub { _cleanup_cg_if_empty($api, $source_vmid, $prefix, $scfg) },
                "the consistency group of VM $source_vmid could not be cleaned up (pvestatd's"
                    . " hourly sweep removes it once empty)",
            ],
        );
        for my $step (@steps) {
            my ($code, $means) = @$step;
            eval { $code->() };
            my $err = $@ or next;
            warn "volume '$src_vol' was reassigned as '$dst_vol', but $means: "
                . ($err =~ s/\s+\z//r) . "\n";
            last if _lock_alarm($err);
        }
    };

    if ($moving) {
        # both VMs' CGs are mutated: take both locks, ordered by VMID so two
        # concurrent moves in opposite directions cannot deadlock
        my ($lo, $hi) = sort { $a <=> $b } ($source_vmid, $target_vmid);
        _cg_lock($scfg, $lo, sub { _cg_lock($scfg, $hi, $do_rename) });
    }
    else {
        $do_rename->();
    }

    return $volid_of->();
}

sub volume_has_feature {
    my ($class, $scfg, $feature, $storeid, $volname, $snapname,
        $running, $opts) = @_;

    # 'template' converts a disk into a base image; 'clone' (from a base image)
    # is served by clone_image as an instant ONTAP FlexClone (space-shared
    # linked clone). 'copy' (full, independent clone) is handled by PVE itself
    # via qemu-img. Keys: 'base' for base images, 'snap' for snapshots,
    # otherwise 'current'. Neither copy nor clone is offered from a snapshot:
    # a snapshot cannot be read (see path), and PVE then refuses 'qm clone
    # --snapname' up front instead of copying the live disk or failing late.
    my $features = {
        clone      => { base => 1 },
        template   => { current => 1 },
        copy       => { base => 1, current => 1 },
        snapshot   => { current => 1, snap => 1 },
        sparseinit => { base => 1, current => 1 },
        rename     => { current => 1 },
    };

    my $isBase = ($class->parse_volname($volname))[5];
    my $key = $snapname ? 'snap' : ($isBase ? 'base' : 'current');

    return 1 if $features->{$feature} && $features->{$feature}{$key};
    return undef;
}

# =====================================================================
# Copy-less disk handoff between two storages of this plugin (same SVM)
# =====================================================================
# Not part of the PVE storage API - driven by the ontapnvme-move helper.
#
# Renames the FlexVol from the source storage's prefix to the target's,
# maps its namespace to the target's subsystem when that is another one
# (see _handoff_subsystem_map), moves CG membership, reapplies the
# target's snapshot/QoS/autodelete settings, and optionally starts the
# ONTAP volume move to the target aggregate. Snapshots, FlexClone lineage
# and the namespace UUID are preserved - nothing is copied. Rewriting the
# VM config is the caller's job, once this returned. What the map to the
# target's subsystem would refuse is refused before the rename, leaving the
# disk as it was. Idempotent: re-running after an interruption resumes
# where it stopped (the rename is skipped once done; everything after
# re-applies cleanly, but a volume move under way or done is not requested
# again, see _handoff_relocate), and a failure past the rename says so.
# One lock period is not always enough: on a slow ONTAP the lookups, the
# detach from the CG and the rename can take the time that the move of the
# namespace to the target's subsystem then lacks, and the handoff stopped
# there, with the volume renamed while the VM config still named it under the
# source storage, until someone ran it again. It now goes on by itself, in up
# to $HANDOFF_PERIODS lock periods: only when a period ended on a request not
# sent for want of time, and left nothing that ONTAP may still be doing or
# may not show yet (see _handoff_out_of_time, the client's unsettled_writes
# and {unsettled} of _ensure_cg), which the next period would ask for a
# second time. What ONTAP refused, or a lock not obtained, would fail again
# and is reported at once.
# After the join of the target's CG, the steps the time budget did not let
# be sent are no longer just warned about: the handoff would end as done
# with the disk in no CG and without a schedule. $begun (a scalar reference,
# optional) is set once the handoff is past the refusals that ask nothing of
# ONTAP but to be read.
sub ontap_handoff_volume {
    my ($class, $src_storeid, $src_scfg, $dst_storeid, $dst_scfg, $volname,
        $relocate, $begun)
        = @_;

    my ($vtype, $name, $vmid, $basename, undef, $isBase) =
        $class->parse_volname($volname);
    die "only regular VM disks can be handed off - base images and linked"
        . " clones must stay with their prefix family\n"
        if $isBase || $basename;

    my $src_api = _api($src_scfg, $src_storeid);
    my $dst_api = _api($dst_scfg, $dst_storeid);
    die "storages '$src_storeid' and '$dst_storeid' target different SVMs -"
        . " a copy-less handoff is only possible within one SVM\n"
        if $src_api->get_svm_uuid() ne $dst_api->get_svm_uuid();

    my ($sp, $dp) = (_prefix($src_scfg), _prefix($dst_scfg));
    die "both storages use the same storage_prefix ('$sp') - they already"
        . " share their volumes, nothing to hand off\n"
        if $sp eq $dp;

    my $src_vol = _pve_to_ontap($name, $sp);
    my $dst_vol = _pve_to_ontap($name, $dp);
    my $api = $src_api; # same SVM: one client serves both sides

    # the lock key is SVM+VMID, so source and target storages contend the
    # same lock - each period of the handoff is one critical section
    # cluster-wide
    # what the periods have done, for the ones after them and for the
    # handoff's result or error: {renamed} once ONTAP has the volume under
    # its new name, {remapped_from} the subsystem the namespace was moved
    # from, {cg_sent} what was asked for the target's CG (see _ensure_cg)
    my $done = {};
    my $past = _handoff_past_rename($src_vol, $dst_vol, $src_storeid, $vmid, $volname);
    # for the caller: what was refused above asked nothing of ONTAP but to
    # be read
    $$begun = 1 if $begun;
    for my $n (1 .. $HANDOFF_PERIODS) {
        my $open = $api->unsettled_writes();
        my $res = eval {
            _handoff_period(
                $class, $api, $vmid, $name, $volname, $src_vol, $dst_vol,
                $src_storeid, $src_scfg, $dst_storeid, $dst_scfg, $relocate, $done,
            );
        };
        my $err = $@;
        return $res if !$err;

        # a period that fails before it has looked at the volume (the lock
        # not obtained, a first lookup) knows nothing of the rename done by
        # the one before it
        $err = ($err =~ s/\s+\z//r) . "\n$past" if $done->{renamed} && index($err, $past) < 0;

        my $goes_on = $n < $HANDOFF_PERIODS && _handoff_out_of_time($err);
        # not beside a request of this period that ONTAP may still be
        # carrying out, also one that was only warned about or that ONTAP
        # accepted without an error, nor before it lists what it has done
        die $err . "The handoff does not go on by itself: ONTAP may not be done with a request"
            . " of this run, or may not show its result yet\n"
            if $goes_on
            && ($api->unsettled_writes() > $open || $done->{cg_sent}{unsettled});
        die $err if !$goes_on;

        my ($why) = split(/\n/, $err);
        warn "handoff of '$volname' to storage '$dst_storeid': $why\n"
            . "the handoff goes on with a time budget of its own (run " . ($n + 1)
            . " of $HANDOFF_PERIODS)\n";
    }
    die "handoff of '$volname' to storage '$dst_storeid' did not run\n"; # not reached
}

# Did a lock period of a handoff end for want of time, with nothing it asked
# of ONTAP still under way as far as its error tells? A time budget error is
# raised before a request is sent: the period ended on one when the first
# line of its error is one. What follows that line says what was found
# afterwards, and may quote the budget error of a read-back after a request
# whose reply was lost. An error that says what ONTAP may still do (a job it
# accepted and that could not be followed to its end, a reply that was lost)
# is not one either, wherever it says so: the next period must not start
# beside that.
sub _handoff_out_of_time {
    my ($err) = @_;

    my ($first) = split(/\n/, "$err", 2);
    return 0 if !PVE::Storage::OntapNvmeTcp::Api::is_budget_error($first);

    return "$err" =~ /\bmay still\b/ ? 0 : 1;
}

# One lock period of a handoff (see ontap_handoff_volume): everything from
# the lookups on, under the per-VM lock and its time budget. Resumes what a
# period before it left undone.
sub _handoff_period {
    my ($class, $api, $vmid, $name, $volname, $src_vol, $dst_vol,
        $src_storeid, $src_scfg, $dst_storeid, $dst_scfg, $relocate, $done)
        = @_;

    my ($sp, $dp) = (_prefix($src_scfg), _prefix($dst_scfg));

    return _cg_lock($src_scfg, $vmid, sub {
        my $started = time();
        my $src_uuid = $api->get_volume_uuid($src_vol);
        my $dst_uuid = $api->get_volume_uuid($dst_vol);
        die "both '$src_vol' and '$dst_vol' exist on the SVM - resolve the"
            . " collision manually before retrying\n"
            if $src_uuid && $dst_uuid;
        die "volume '$src_vol' not found (and no '$dst_vol' to resume)\n"
            if !$src_uuid && !$dst_uuid;

        if ($src_uuid) {
            # the volid may lack the base prefix of a linked clone (earlier
            # releases dropped it on rename): ask ONTAP, the clone of a base
            # volume must not leave its prefix family either
            my ($rec) = grep { ($_->{name} // '') eq $src_vol }
                @{$api->list_volume_clone_parents($src_vol) // []};
            my $base = $rec
                ? _linked_clone_base($rec->{clone}{parent_volume}{name}, $sp)
                : undef;
            die "'$volname' is a linked clone of base image '$base' on ONTAP -"
                . " base images and linked clones must stay with their prefix"
                . " family\n"
                if defined($base);

            # what would stop the map to the target's subsystem (no such
            # subsystem, a map to a third one, the device in use here) is
            # refused while the disk is as it was: past the rename, the VM
            # config names a volume that is gone until a re-run finishes
            _handoff_map_check($api, $src_vol, $volname, $src_scfg, $dst_scfg);

            # out of the VM's CG, then renamed (see _detach_and_rename): a
            # slow ONTAP, whose lookups above took much of the lock's time,
            # does not get every handoff of a CG member refused. When either
            # fails, ONTAP is asked what was done, and a disk renamed by
            # neither goes back to its CG
            my $cg = _get_cg_for_vm($api, $vmid, $sp);
            my $took = time() - $started;
            my ($err, $how) = _detach_and_rename(
                $api, $vmid, $src_vol, $src_uuid, $dst_vol, $sp, $cg,
                "ONTAP time budget exhausted: not enough time left to take '$src_vol' out of"
                    . " its consistency group and rename it: ONTAP answered the lookups before"
                    . " too slowly (they took ${took}s); nothing was changed. Retry the"
                    . " handoff when ONTAP answers faster, or take the disk out of its"
                    . " consistency group on ONTAP first\n",
            );
            if ($err) {
                _handoff_unrenamed($api, $err, {
                    vmid => $vmid, src_vol => $src_vol, dst_vol => $dst_vol, prefix => $sp,
                    cg => _cg_member($cg, $src_vol) ? $cg : undef, scfg => $src_scfg,
                    storeid => $src_storeid, volname => $volname, %$how,
                });
            }
            $dst_uuid = $src_uuid;
        }
        $done->{renamed} = 1;
        delete $NS_CACHE{"$src_storeid/$src_vol"};

        # from here on ONTAP has the disk under the target's name, and the VM
        # config, rewritten once this returned, under the source's: a
        # failure must say so, and how to finish
        my $remapped_from = eval {
            # the source's CG, left empty: whatever becomes of its clean-up,
            # no later period asks for it again (the volume then has its new
            # name), so that it is not counted among what ONTAP may still be
            # doing
            my $open = $api->unsettled_writes();
            _cleanup_cg_if_empty($api, $vmid, $sp, $src_scfg) if $src_uuid;
            $api->settle_writes($open);

            # before anything that is merely best-effort: without it, the
            # nodes of the target storage may never see the disk (checked
            # again: the maps may have changed since)
            my $from = _handoff_subsystem_map($api, $dst_vol, $volname, $src_scfg, $dst_scfg);
            $done->{remapped_from} //= $from;

            # strict, both: what the time budget does not let be sent is
            # left to the next period, not to a warning
            _ensure_cg(
                $api, $vmid, $dst_vol, $dp,
                $dst_scfg->{snapshot_policy} || 'none', 1, $done->{cg_sent} //= {},
            ) if !_cg_exempt($dst_vol, $dp);
            _apply_snapshot_schedule($api, $dst_scfg, $vmid, $dst_vol, $dp, 'budget');

            $from;
        };
        if (my $err = $@) {
            die $err . _handoff_past_rename($src_vol, $dst_vol, $src_storeid, $vmid, $volname);
        }
        _apply_snapshot_autodelete($api, $dst_scfg, $dst_vol);
        if (my $qos =
            $dst_scfg->{qos_policy} || $dst_scfg->{adaptive_qos_policy}) {
            eval { $api->set_volume_qos_policy($dst_uuid, $qos); };
            warn "could not apply QoS policy '$qos' on '$dst_vol': $@\n"
                if $@;
        }

        my $moved = $relocate
            ? _handoff_relocate($api, $dst_uuid, $dst_vol, $dst_storeid, $dst_scfg)
            : { relocation => 'skipped' };
        my $rel = $moved->{relocation};

        return {
            volname       => $name,
            ontap_volume  => $dst_vol,
            relocating    => ($rel eq 'started' || $rel eq 'under_way') ? 1 : 0,
            relocation    => $rel,
            move_state    => $moved->{move_state},
            subsystem     => $dst_scfg->{subsystem},
            remapped_from => $remapped_from // $done->{remapped_from},
        };
    });
}

# ONTAP's states of a volume move that is not over (movement.state): queued,
# copying, waiting for or in its cutover, or paused. A move that succeeded,
# failed or was aborted, and a volume never moved, show another state or
# none.
my $MOVE_UNDER_WAY = qr/^(?:queued|replicating|cutover_wait|cutover_pending|cutover|paused)$/;
# Of those, the states of a move that waits on ONTAP: paused until resumed,
# or waiting for its cutover, which may have to be triggered (a move started
# to wait for a manual cutover). Its data stays on the source aggregate
# meanwhile.
my $MOVE_WAITING = qr/^(?:paused|cutover_wait|cutover_pending)$/;

# The ONTAP volume move of handed-off volume $vol ($uuid) to the aggregate of
# its new storage $storeid ($scfg). Where the volume is is read first: a
# handoff run again (after a failure past the rename, or a VM config write
# that failed) finds the move its first run started, and the volume may be on
# that aggregate already. ONTAP would refuse to start another move, and that
# refusal does not mean that the data stayed on the source aggregate. When
# ONTAP does not say where the volume is, the move is requested all the
# same. Returns { relocation => $what }, $what one of 'started' (ONTAP took
# the request, and its job had not failed 2 s later), 'under_way' (a move to
# that aggregate was, with move_state its state on ONTAP), 'waiting' (the
# same, but paused or waiting for its cutover), 'done' (the volume is on
# that aggregate), 'not_started', or 'unknown' (a move may be under way);
# the last three have been warned about.
sub _handoff_relocate {
    my ($api, $uuid, $vol, $storeid, $scfg) = @_;

    my $aggr = $scfg->{aggregate};
    my $show = "'volume move show -vserver $scfg->{vserver} -volume $vol' on ONTAP shows"
        . " where its data is";

    my $where = eval { $api->get_volume_location($uuid) };
    if (my $err = $@) {
        # nothing may go on after the lock's alarm
        if (_lock_alarm($err)) {
            warn "volume move to aggregate '$aggr' not requested - the disk now belongs to"
                . " '$storeid'; $show: " . ($err =~ s/\s+\z//r) . "\n";
            return { relocation => 'unknown' };
        }
        $where = undef;
    }
    $where = undef if ref($where) ne 'HASH';
    my $mv = $where && ref($where->{movement}) eq 'HASH' ? $where->{movement} : {};
    my $state = $mv->{state} // '';
    my $to = ref($mv->{destination_aggregate}) eq 'HASH'
        ? $mv->{destination_aggregate}{name} // ''
        : '';
    my @on = $where && ref($where->{aggregates}) eq 'ARRAY'
        ? map { ref($_) eq 'HASH' && defined($_->{name}) ? $_->{name} : () }
            @{$where->{aggregates}}
        : ();

    if ($state =~ $MOVE_UNDER_WAY) {
        if ($to eq $aggr) {
            return { relocation => 'under_way', move_state => $state }
                if $state !~ $MOVE_WAITING;
            # said, as nothing else would: the data may not get there
            # until someone acts on ONTAP
            my $args = "-vserver $scfg->{vserver} -volume $vol";
            warn "volume move of '$vol' to aggregate '$aggr' "
                . ($state eq 'paused' ? 'is paused' : "waits for its cutover (state '$state')")
                . " - the disk now belongs to '$storeid', but its data stays on the source"
                . " aggregate until "
                . ($state eq 'paused'
                    ? "the move is resumed on ONTAP ('volume move resume $args')"
                    : "then: 'volume move show $args' on ONTAP shows whether it needs"
                        . " 'volume move trigger-cutover $args'")
                . "\n";
            return { relocation => 'waiting', move_state => $state };
        }
        warn "volume move to aggregate '$aggr' not requested - the disk now belongs to"
            . " '$storeid', but ONTAP shows a move of '$vol'"
            . ($to ne '' ? " to aggregate '$to'" : '') . " under way (state '$state')\n";
        return { relocation => 'not_started' };
    }
    return { relocation => 'done' } if grep { $_ eq $aggr } @on;

    # an SVM-scoped account cannot move volumes: ONTAP refuses the request,
    # or fails its job
    my $scoped = $scfg->{svm_scoped}
        ? "; moving a volume needs cluster-scoped credentials, which an svm_scoped storage"
            . " does not have"
        : '';
    my $job = eval { $api->move_volume_aggregate($uuid, $aggr) };
    if (my $err = $@) {
        $err =~ s/\s+\z//;
        # the data stays where ONTAP said it was, with no move under way,
        # unless the request may have reached ONTAP after all
        if (@on && (defined(PVE::Storage::OntapNvmeTcp::Api::error_http_status($err))
            || PVE::Storage::OntapNvmeTcp::Api::is_budget_error($err)))
        {
            warn "volume move could not be started - the disk now belongs to '$storeid', but"
                . " its data remains on aggregate '" . join("', '", @on) . "'$scoped: $err\n";
            return { relocation => 'not_started' };
        }
        warn "volume move to aggregate '$aggr' may not have started - the disk now belongs to"
            . " '$storeid'; $show$scoped: $err\n";
        return { relocation => 'unknown' };
    }
    if ($job) {
        # catch an early failure (e.g. an account that may not move
        # volumes); a healthy move continues in the background
        _pause(2);
        my $j = eval { $api->get_job($job) } // {};
        if (($j->{state} // '') eq 'failure') {
            warn "volume move failed (" . PVE::Storage::OntapNvmeTcp::Api::job_error($j)
                . ") - the disk now belongs to '$storeid' but its data remains on the source"
                . " aggregate$scoped\n";
            return { relocation => 'not_started' };
        }
    }

    return { relocation => 'started' };
}

# What the error of a handoff that fails once ONTAP renamed volume $src_vol
# to $dst_vol adds, while VM $vmid's config names $volname on storage
# $storeid
sub _handoff_past_rename {
    my ($src_vol, $dst_vol, $storeid, $vmid, $volname) = @_;

    return "ONTAP has already renamed '$src_vol' to '$dst_vol' and taken it out of the"
        . " consistency group of storage '$storeid', while VM ${vmid}'s config still names"
        . " '$storeid:$volname': fix the cause, then run the same handoff again"
        . " (ontapnvme-move), which finishes it\n";
}

# Take volume $src_vol ($src_uuid) of VM $vmid out of the VM's consistency
# group $cg when it is a member of it, then rename it to $dst_vol. The
# rename keeps the time a write needs: the detach, its job included, gets a
# budget that ends that much earlier, and is not started without the time
# for both (dies with $refused then, nothing changed). The detach is sent as
# a clean-up's writes are (see $CLEANUP_WRITE_MARGIN), until a few seconds
# before its budget ends: what it did is read back when it fails (see
# _unrenamed), and the lookups before it may take the rest. Returns nothing
# when both succeeded, else the error of the one that failed and what
# _unrenamed needs to tell what ONTAP may still do: step, 'detach' or
# 'rename', the one that failed, and detached, true when ONTAP accepted the
# detach (an SVM-scoped account that cannot read its job takes ONTAP's
# acceptance for it, see the client's _wait_for_job).
sub _detach_and_rename {
    my ($api, $vmid, $src_vol, $src_uuid, $dst_vol, $prefix, $cg, $refused) = @_;

    my $member = _cg_member($cg, $src_vol);
    my $end = $PVE::Storage::OntapNvmeTcp::Api::LOCK_END;
    my $floor = PVE::Storage::OntapNvmeTcp::Api::write_floor();
    die $refused
        if $member && defined($end) && $end - time() < $floor + $CLEANUP_WRITE_MARGIN + 1;
    my %how = (step => 'detach', detached => 0);
    eval {
        if ($member) {
            local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END =
                defined($end) ? $end - $floor : undef;
            local $PVE::Storage::OntapNvmeTcp::Api::WRITE_MARGIN = $CLEANUP_WRITE_MARGIN;
            $how{detached} = defined(_detach_from_cg($api, $vmid, $src_vol, $prefix, $cg));
        }
        $how{step} = 'rename';
        $api->set_volume_name($src_uuid, $dst_vol);
    };
    my $err = $@ or return;

    return ($err, \%how);
}

# A handoff's detach of a volume from its VM's consistency group, or the
# rename that follows, failed with $err ($h: vmid, src_vol, dst_vol, prefix
# and scfg, storeid, volname of the source storage, cg, the CG the volume
# was a member of, or undef, and step and detached, see
# _detach_and_rename): what ONTAP did is read back (see _unrenamed).
# Renamed after all (a reply lost): past the rename, as a later failure
# says. Dies with $err and what ONTAP shows.
sub _handoff_unrenamed {
    my ($api, $err, $h) = @_;

    _unrenamed($api, $err, {
        %$h,
        out => "out of the consistency group of storage '$h->{storeid}'",
        again => "the same handoff run again (ontapnvme-move) finishes it",
    });
    $err =~ s/\s+\z//;
    die "$err\n"
        . _handoff_past_rename(@$h{qw(src_vol dst_vol storeid vmid volname)});
}

# The detach of volume $src_vol from its VM's consistency group, or the
# rename to $dst_vol that follows (a handoff, a reassign to another VM),
# failed with $err ($h: vmid, src_vol, dst_vol, prefix and scfg of the
# storage, cg, the CG the volume was a member of, or undef, step and
# detached, see _detach_and_rename, out, what says it is out of that CG,
# again, what finishes the operation, and renamed, what to do once ONTAP has
# renamed the volume, when that is not again). With a budget of its own (see
# $CLEANUP_BUDGET), what ONTAP did is read back. Renamed after all (a reply
# lost): returns the end of that budget, for what the caller has left to
# do. Not renamed but out of its CG: added back, as a member has no
# snapshot schedule of its own (see _apply_snapshot_schedule); when that
# fails, given the storage's schedule of its own instead. What ONTAP shows
# cannot tell a request it refused from one it may still carry out (no
# answer, a job not followed to its end, see _write_may_have_acted, or a
# detach accepted whose job this account cannot read): such a detach is
# said to be one, and a volume ONTAP may still rename is not added back,
# which would leave it in this VM's CG under the target's name, but given
# that schedule. Dies with $err and what ONTAP shows otherwise.
sub _unrenamed {
    my ($api, $err, $h) = @_;

    my ($vmid, $src_vol, $dst_vol, $sp, $cg) = @$h{qw(vmid src_vol dst_vol prefix cg)};
    my ($again, $out) = @$h{qw(again out)};
    my $then = $h->{renamed} // $again;
    $err =~ s/\s+\z//;
    $err .= "\n";
    # what finishes the operation once ONTAP shows the volume renamed, or
    # out of its CG under its old name
    my $shows = $then eq $again ? undef
        : "if it shows '$dst_vol', $then; if it shows '$src_vol' $out, $again";
    die $err . "Whether ONTAP renamed '$src_vol' to '$dst_vol', or took it $out, is"
        . " unknown: " . ($shows // "if it shows either, $again") . "\n"
        if _lock_alarm($err);

    my $end = PVE::Storage::OntapNvmeTcp::Api::lock_end($CLEANUP_BUDGET, 1);
    local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END = $end;
    local $PVE::Storage::OntapNvmeTcp::Api::WRITE_MARGIN = $CLEANUP_WRITE_MARGIN;

    my $renamed = eval { $api->get_volume_uuid($dst_vol) };
    if (my $gerr = $@) {
        die $err . "Whether ONTAP renamed '$src_vol' to '$dst_vol' is unknown (it cannot be"
            . " looked up: " . ($gerr =~ s/\s+\z//r) . "): "
            . ($shows // "if it shows '$dst_vol', or '$src_vol' $out, $again") . "\n";
    }
    return $end if $renamed;

    # what ONTAP may still do of what it was asked: not what it refused or
    # was not sent
    my $step = $h->{step} // 'rename';
    my $may_rename = $step eq 'rename' && _write_may_have_acted($err);
    my $may_detach = $h->{detached} || ($step eq 'detach' && _write_may_have_acted($err));
    my $whichever = $then eq $again ? "either way, $again"
        : "if it then shows '$dst_vol', $then; otherwise, $again";
    # a schedule of its own meanwhile, the CG's no longer covering it
    my $own = sub {
        my $policy = $h->{scfg}{snapshot_policy} || 'none';
        return '' if $policy eq 'none';
        return eval { _apply_snapshot_schedule($api, $h->{scfg}, $vmid, $src_vol, $sp, 1); 1 }
            ? ", and it has snapshot policy '$policy' of its own meanwhile"
            : ", and no snapshot schedule of its own";
    };

    if (!$cg) {
        die $err . "'$src_vol' is not renamed yet, but ONTAP may still rename it: $whichever\n"
            if $may_rename;
        die $err . "'$src_vol' was not renamed; nothing was changed\n";
    }

    my $now = eval { _get_cg_for_vm($api, $vmid, $sp) };
    if (my $gerr = $@) {
        die $err . "'$src_vol' was not renamed; whether it is still in its consistency group"
            . " is unknown (" . ($gerr =~ s/\s+\z//r) . "): if ONTAP shows it $out, $again\n";
    }
    if (_cg_member($now, $src_vol)) {
        # a job ONTAP may still run (or a request it may still get) can take
        # it out, or rename it, later
        die $err . "'$src_vol' is not renamed yet and is still in its consistency group, but"
            . " ONTAP may still " . ($may_detach ? 'take it out and ' : '') . "rename it:"
            . " $whichever\n"
            if $may_rename;
        die $err . "'$src_vol' was not renamed and is still in its consistency group, but"
            . " ONTAP may still take it out: if it then shows it $out, $again\n"
            if $may_detach;
        die $err . "'$src_vol' was not renamed and is still in its consistency group;"
            . " nothing was changed\n";
    }

    if ($may_rename) {
        die $err . "'$src_vol' is $out and not renamed yet, but ONTAP may still rename it, so"
            . " it was not put back in its consistency group: the VM's consistency-group"
            . " snapshots leave it out" . $own->() . "; $whichever\n";
    }

    eval { $api->add_volume_to_consistency_group($cg->{uuid}, $src_vol) };
    my $aerr = $@ or die $err . "'$src_vol' was not renamed, and is back in its consistency"
        . " group\n";
    die $err . "'$src_vol' was not renamed, but is $out (adding it back failed: "
        . ($aerr =~ s/\s+\z//r) . "): the VM's consistency-group snapshots leave it out"
        . $own->() . ", until $again\n";
}

# The checks of _handoff_subsystem_map, which change nothing, for the
# namespace of volume $vol_name (PVE volume $volname) going to storage
# $dst_scfg: dies when it has no namespace, when the target's subsystem is
# not on ONTAP, when the namespace is mapped to a subsystem neither storage
# uses, and when it must be unmapped (mapped, but not to the target's
# subsystem) while in use on this node (the in-use check of a delete: the VM
# is stopped, but a device in use here must not be pulled). Returns the
# namespace, the target's subsystem, and the subsystems to unmap the
# namespace from before it is mapped there, or undef for them when it is
# mapped there already.
sub _handoff_map_check {
    my ($api, $vol_name, $volname, $src_scfg, $dst_scfg) = @_;

    my $ns = _find_ns_for_volume($api, $vol_name)
        // die "no namespace found in volume '$vol_name'\n";
    my $want = $dst_scfg->{subsystem} // '';
    my $dst = $api->get_subsystem($want)
        // die "subsystem '$want' of the target storage not found on ONTAP\n";

    my @maps = grep { ref($_) eq 'HASH' && defined($_->{uuid}) }
        map { $_->{subsystem} } @{ $api->get_namespace_subsystem_map($ns->{uuid}) // [] };
    return ($ns, $dst, undef) if grep { $_->{uuid} eq $dst->{uuid} } @maps;

    my $src = $src_scfg->{subsystem} // '';
    my @others = grep { ($_->{name} // '') ne $src } @maps;
    die "namespace '$ns->{name}' is mapped to subsystem "
        . join(', ', map { "'" . ($_->{name} // $_->{uuid}) . "'" } @others)
        . ", neither the source storage's ('$src') nor the target's ('$want'): map it to"
        . " '$want' on ONTAP, then run the handoff again\n"
        if @others;
    _refuse_local_use($ns, $volname) if @maps;

    return ($ns, $dst, \@maps);
}

# Map the namespace of volume $vol_name (PVE volume $volname), just handed
# off to the storage $dst_scfg, to that storage's subsystem: the nodes see a
# namespace through the subsystem it is mapped to, and the two storages need
# not use the same one. Nothing is done when it is mapped there already (the
# usual case, one subsystem for both); one mapped nowhere (a run interrupted
# here) is mapped. ONTAP maps a namespace to one subsystem at most: one
# mapped to the source storage's subsystem is unmapped first, and this
# node's device of it is given a few seconds to go away, then it is mapped
# to the target's. That map is a write, sent only with the time ONTAP has to
# answer it left in the lock's budget: when what is left cannot cover the
# unmap, the wait and the map, the namespace is left where it is (a re-run
# has a budget of its own). Should the map fail, it is mapped back, with a
# budget of its own (the map's may be spent), and when that fails too, what
# ONTAP then shows is said. What _handoff_map_check refuses is not touched.
# Returns the name of the subsystem it was moved from, or undef.
sub _handoff_subsystem_map {
    my ($api, $vol_name, $volname, $src_scfg, $dst_scfg) = @_;

    my ($ns, $dst, $maps) = _handoff_map_check($api, $vol_name, $volname, $src_scfg, $dst_scfg);
    return undef if !$maps;
    my $want = $dst_scfg->{subsystem} // '';

    my $from;
    if (@$maps) {
        my $end = $PVE::Storage::OntapNvmeTcp::Api::LOCK_END;
        die "ONTAP time budget exhausted: not enough time left to move namespace"
            . " '$ns->{name}' from subsystem '" . ($maps->[-1]{name} // $maps->[-1]{uuid})
            . "' to '$want' (the steps before took most of it); it stays mapped where it"
            . " is\n"
            if defined($end) && $end - time() < $HANDOFF_UNMAP_SECS + $HANDOFF_DEV_WAIT
                + PVE::Storage::OntapNvmeTcp::Api::write_floor();
        for my $m (@$maps) {
            $api->unmap_namespace_from_subsystem($m->{uuid}, $ns->{uuid});
            $from = $m;
        }
        _handoff_dev_wait($ns, $from, $want);
    }

    eval { $api->map_namespace_to_subsystem($dst->{uuid}, $ns->{uuid}) };
    if (my $err = $@) {
        _handoff_map_back($api, $ns, $from, $want) if $from;
        die "cannot map namespace '$ns->{name}' to subsystem '$want' of the target storage: $err";
    }

    return $from ? $from->{name} : undef;
}

# After namespace $ns was unmapped from subsystem $from, on its way to
# subsystem $want: give this node's device of it a moment to go, as the
# kernel does not attach a namespace whose IDs it still knows from another
# subsystem. ONTAP's change notification normally drops it at once; without
# it after a second (late or lost), every live controller of the subsystem
# a device of it is under is asked to rescan (without native multipath, each
# path is a device of its own). One still there is said: the map goes ahead,
# and the next activation of the disk on this node drops it (see
# _stale_dev_check), as it does on the other nodes.
sub _handoff_dev_wait {
    my ($ns, $from, $want) = @_;

    my $start = Time::HiRes::time();
    my $rescanned;
    while (my @devs = _find_devs_by_sysfs($ns->{uuid})) {
        my $waited = Time::HiRes::time() - $start;
        my $ctrls = sub {
            my %seen;
            return grep { !$seen{$_}++ } map {
                my $name = s{\A/dev/}{}r;
                my $nqn = _dev_subsysnqn($name);
                $nqn ne '' ? _subsys_nqn_ctrls($nqn, $name) : _nvme_ctrls_for_dev($name);
            } @devs;
        };
        if ($waited >= $HANDOFF_DEV_WAIT) {
            my @ctrls = $ctrls->();
            warn "this node still shows namespace '$ns->{name}' as " . join(', ', @devs)
                . " through subsystem '$from->{name}', which it was unmapped from: its device"
                . " through subsystem '$want' appears only once "
                . (@devs > 1 ? 'those are' : 'that one is') . " gone and '$want' is"
                . " rescanned, which the next activation of the disk on this node does"
                . (@ctrls
                    ? ' (or run ' . join(' and ', map { "'nvme ns-rescan /dev/$_'" } @ctrls)
                        . ')'
                    : '')
                . "\n";
            last;
        }
        if (!$rescanned && $waited >= 1) {
            eval { _ns_rescan_ctrls($ctrls->()) };
            $rescanned = 1;
        }
        Time::HiRes::sleep(0.5);
    }
}

# After the map of namespace $ns to subsystem $want failed: map it back to
# subsystem $from, which it was unmapped from, with a budget of its own (see
# $CLEANUP_BUDGET). When that fails too, say how ONTAP shows it then: the
# map whose reply was lost may have been done, and the map back then refused.
sub _handoff_map_back {
    my ($api, $ns, $from, $want) = @_;

    local $PVE::Storage::OntapNvmeTcp::Api::LOCK_END =
        PVE::Storage::OntapNvmeTcp::Api::lock_end($CLEANUP_BUDGET, 1);

    eval { $api->map_namespace_to_subsystem($from->{uuid}, $ns->{uuid}) };
    my $err = $@ or return;

    my $maps = eval { $api->get_namespace_subsystem_map($ns->{uuid}) };
    my $gerr = $@;
    my @names = map { $_->{subsystem}{name} // $_->{subsystem}{uuid} // '?' }
        grep { ref($_) eq 'HASH' && ref($_->{subsystem}) eq 'HASH' } @{ $maps // [] };
    my $state;
    if ($gerr) {
        $state = "whether it is mapped to any subsystem is unknown (its maps cannot be"
            . " read: " . ($gerr =~ s/\s+\z//r) . ")";
    }
    elsif (!@names) {
        $state = 'it is mapped to no subsystem, so no node sees the disk';
    }
    elsif (@names == 1 && $names[0] eq $want) {
        $state = "it is mapped to subsystem '$want' after all (ONTAP did the map, but its"
            . " answer did not arrive)";
    }
    else {
        $state = 'it is mapped to subsystem ' . join(', ', map { "'$_'" } @names);
    }
    warn "could not map namespace '$ns->{name}' back to subsystem '$from->{name}' either ("
        . ($err =~ s/\s+\z//r) . "): $state; the same handoff run again finishes it\n";
}

# =====================================================================
# QEMU integration (APIVER 12+)
# =====================================================================

sub qemu_blockdev_options {
    my ($class, $scfg, $storeid, $volname, $machine_version, $options) = @_;

    # ONTAP namespaces are plain local block devices: return backend access
    # only. qemu-server adds discard, detect-zeroes, cache and aio from the VM
    # disk configuration. For ONTAP thin reclaim, set discard=on,ssd=1 on each
    # VM disk.
    $options //= {};
    my $snapname = $options->{'snapshot-name'};

    my $path = $class->path($scfg, $volname, $storeid, $snapname);
    # QEMU never gets the placeholder of a volume without a device here (see
    # path); activate_volume, which PVE calls first, normally said why
    die "volume '$volname' of storage '$storeid' cannot be attached: "
        . ($UNAVAILABLE{$path} // 'it has no device on this node') . "\n"
        if index($path, "$UNAVAILABLE_DIR/") == 0;

    return {
        driver   => 'host_device',
        filename => $path,
    };
}

sub volume_qemu_snapshot_method {
    my ($class, $storeid, $scfg, $volname) = @_;

    # ONTAP performs the snapshot transparently (CG/per-volume), so a running
    # VM does not need to do anything.
    return 'storage';
}

sub get_formats {
    my ($class, $scfg, $storeid) = @_;
    return {
        valid   => { raw => 1 },
        default => 'raw',
    };
}

1;
