# pve-storage-ontap-nvmetcp

Proxmox VE storage plugin for NetApp ONTAP NVMe/TCP.

> [!WARNING]
> **This plugin is experimental.** It has not yet been approved or endorsed by
> Proxmox or NetApp. Use at your own risk - test in non-production environments
> first. Feedback, bug reports, and testing results are greatly appreciated via
> [GitHub Issues](https://github.com/McKay1717/pve-storage-ontap-nvmetcp/issues).

## Overview

This plugin exposes NetApp ONTAP NVMe namespaces as direct block devices for
Proxmox VE virtual machines over NVMe/TCP. It uses the ONTAP REST API to manage
the full lifecycle of VM disks: creation, deletion, resize, snapshots, and live
NVMe/TCP fabric discovery.

### Architecture

```
1 VM disk  =  1 NVMe namespace  =  1 FlexVol volume
```

Multi-disk VMs are grouped in an ONTAP consistency group (`pve_cg_vm_<vmid>`)
to enable atomic multi-disk snapshot operations.

### Features

- **Direct NVMe/TCP block access** - no iSCSI, no file layer, minimal latency
- **Shared storage with live migration** - all cluster nodes access the same
  namespaces via NVMe-oF/TCP fabric; `qm migrate` works out of the box
- **Cloud-init support** - `vm-<vmid>-cloudinit` disks for automated VM
  provisioning
- **Atomic multi-disk snapshots** via ONTAP consistency groups, with a
  rollback guard that never lets an ONTAP restore silently delete newer PVE
  snapshots
- **Backup fleecing** - the storage can hold vzdump's fleecing images
- **Auto-discovery** of NVMe/TCP data LIFs (or manual portal override); lost
  paths are reconnected automatically
- **Device lookup by namespace UUID** - from sysfs, with
  `nvme netapp ontapdevices` as fallback; VMs can start on connected nodes
  while the ONTAP management API is down
- **Volume encryption** - `encryption 1` requests NVE unless the aggregate is
  already NAE-encrypted
- **QoS policies** - fixed or adaptive, per-volume
- **FabricPool tiering** support
- **Sensitive properties** - the password and the NVMe secrets are stored in
  `/etc/pve/priv/`, never in `storage.cfg`
- **Proxmox VE 9 storage API (APIVER 12-16)** - `qemu_blockdev_options`,
  `volume_qemu_snapshot_method`, `get_formats`
- **Templates + linked clones via ONTAP FlexClone** - `qm template` makes a
  base image; linked clones are instant, space-shared FlexClones of it (not
  host-side copies). Full clones use Proxmox's standard copy. Clones are made
  from the current state or a template, not from a snapshot (see
  [Known limitations](#known-limitations)).
- **Disk reassignment** - `rename_volume` supports moving a disk to another VM

## Requirements

| Component             | Minimum                    | Recommended                |
|-----------------------|----------------------------|----------------------------|
| **NetApp ONTAP**      | 9.10.1 (1)                  | 9.12.1+ (2)                 |
| **ONTAP system**      | AFF, FAS or ASA, not ASA r2 or AFX (5) |                  |
| **Proxmox VE**        | 9.x (storage APIVER 12)   | 9.2 or 9.3 (6)               |
| **nvme-cli**          | installed on each PVE node (package dependency) | the Debian package of the PVE release |
| **keyutils**          | installed on each PVE node (package dependency): `keyctl` loads the NVMe/TCP-TLS PSK | |
| **Kernel**            | native NVMe multipath on (`nvme_core.multipath=Y`, the default) | |
| **NVMe/TCP LIFs**     | configured on the SVM      | at least one on each node of the HA pair (3) |
| **FlexClone license** | for linked clones only (4)   |                            |
| **Perl dependencies** | `libjson-perl`, `libwww-perl`, `liblwp-protocol-https-perl`, `libio-socket-ssl-perl`, `libhttp-message-perl`, `libhttp-date-perl`, `liburi-perl` (package dependencies) | |

> (1) ONTAP 9.10.1 introduced NVMe/TCP and consistency groups REST API. Per-volume
> snapshots work. CG snapshots require 9.11.1.
>
> (2) ONTAP 9.12.1 added the ability to modify consistency groups (add/remove
> volumes) via REST API - required for full CG lifecycle management and for
> atomic multi-disk snapshots. On earlier versions (9.10.1 to 9.12.0) CG
> membership cannot be changed via REST, so only a VM's first disk joins its
> CG (see Snapshots, below).
>
> (3) ONTAP does not move SAN LIFs, NVMe/TCP ones included, to the HA partner on
> a takeover. See [NVMe/TCP paths](#nvmetcp-paths-and-multipath).
>
> (4) FlexClone is part of ONTAP One; with older licensing, check with
> `system license show -package FlexClone`. Templates and full clones do not
> need it. Without it, a linked clone fails with ONTAP's own error: use a full
> clone instead.
>
> (5) The plugin creates a FlexVol for every disk. ASA r2 systems provision
> storage units in storage availability zones and do not let a client create
> volumes: ONTAP refuses the first disk (code 918701), and the error says so.
> AFX systems serve NAS only. Neither is supported; `pvesm add` does not
> detect them.
>
> (6) The lab ran Proxmox VE 9.2. On 9.3 the unit tests pass against its Perl
> modules, but it has not run on the lab; see
> [Proxmox VE 9.3](#proxmox-ve-93).

### ONTAP REST API features by version

| Feature                           | Introduced in  |
|-----------------------------------|----------------|
| NVMe namespace REST API           | ONTAP 9.6      |
| NVMe/TCP protocol support         | ONTAP 9.10.1   |
| Consistency groups REST API       | ONTAP 9.10.1   |
| CG snapshots via REST API         | ONTAP 9.11.1   |
| Add volumes to existing CG (PATCH)| ONTAP 9.12.1   |
| Volume delete bypassing the recovery queue (`force`) | ONTAP 9.12 |
| CG with NVMe namespaces (System Manager) | ONTAP 9.13.1 |
| NVMe in-band authentication (DH-HMAC-CHAP) | ONTAP 9.14 |
| NVMe/TCP-TLS                      | ONTAP 9.16     |
| NVMe space deallocation (discard) | ONTAP 9.16.1   |

## Installation

> [!IMPORTANT]
> **Install the package on every node of the cluster before `pvesm add`** -
> including nodes that a storage's `nodes` option leaves out (quorum-only or
> compute-only nodes) - and keep the same version on all of them. A node
> without the plugin skips the `ontapnvme:` sections of
> `/etc/pve/storage.cfg` (*"unsupported type 'ontapnvme'"*), and a storage
> change made from that node - `pvesm add`, `set` or `remove` of **any**
> storage, or Datacenter > Storage in a GUI served by it - writes
> `storage.cfg` back without them, for the whole cluster. `nodes` does not
> protect against this.

### From .deb package

```bash
apt install ./pve-storage-ontap-nvmetcp_1.4-8_all.deb
```

`apt` also installs the dependencies (`nvme-cli`, `keyutils` and the Perl
modules). Before
it finishes, the package checks that `PVE::Storage` still loads on the node
with the `ontapnvme` type registered; if it does not, the configure step fails
with an explanation (see [Coexistence](#coexistence-with-other-storage-plugins))
and apt reports the error. No manual service restart is needed (see below).

### From source

```bash
git clone https://github.com/McKay1717/pve-storage-ontap-nvmetcp.git
cd pve-storage-ontap-nvmetcp
make deb
apt install ./pve-storage-ontap-nvmetcp_1.4-8_all.deb
```

`make deb` needs `dpkg-deb` but not root: whoever builds it, the package's
files are owned by `root:root`. Packages before 1.4-1 left their files and
directories to the uid of whoever built them (1000 for the published 1.3-3):
installing 1.4-1 replaces the files, and its postinst gives the directories
back to root. To check a node:

```bash
find /usr/share/perl5/PVE/Storage/Custom /usr/share/perl5/PVE/Storage/OntapNvmeTcp \
    /usr/sbin/ontapnvme-move ! -user root -ls
```

### Upgrading the plugin

Install the new package on every node, one node at a time, and check that
each one runs it:

```bash
apt install ./pve-storage-ontap-nvmetcp_<version>_all.deb
dpkg-query -W -f '${Version}\n' pve-storage-ontap-nvmetcp
```

- The package activates the standard `pve-api-updates` trigger, as
  `libpve-storage-perl` and `qemu-server` do: pve-manager **reloads**
  `pvedaemon`, `pvestatd`, `pveproxy`, `spiceproxy` and `pvescheduler` (each
  re-executes itself and loads the new plugin), and pve-ha-manager restarts
  `pve-ha-lrm` and `pve-ha-crm`. Running tasks are not killed: they finish on
  the code they started with.
- **`pve-ha-lrm`** runs the previous version until pve-ha-manager has
  restarted it, and its stop waits for the HA operations in progress (HA
  starts, migrations): dpkg's trigger processing can wait for them too.
  `systemctl show -p ActiveEnterTimestamp pve-ha-lrm` shows when it came back.
- Nothing is reloaded when dpkg runs with `--no-triggers`, when `/etc/pve` is
  not mounted, or in the PVE installer. Then reload by hand:
  `systemctl reload-or-try-restart pvedaemon pvestatd pveproxy spiceproxy
  pvescheduler pve-ha-lrm pve-ha-crm`.
- While the nodes run different versions, do not use settings the new
  version introduces (for example `debug 3`): an older node logs that it
  cannot parse the value and ignores it.
- Read the CHANGELOG entry of the new version first: it lists the behaviour
  changes. Coming from 1.3-x, read the upgrade notes of
  [1.4-8](CHANGELOG.md#14-8---2026-11-28): some operations are now refused.
- 1.3-x is no longer supported, and keeps the volume-name flaw fixed in
  1.4-8. Before going back to it, read
  [Going back to 1.3-x](#going-back-to-13-x): a 1.3-x package does not
  install the way this one does.

#### Going back to 1.3-x

1.3-x is no longer supported: it gets no fixes, security fixes included,
and it keeps the volume-name flaw fixed in 1.4-8. On a node that runs it, a
user allowed to edit the disks of a VM can reach other volumes of the SVM
through a crafted volume name (see the Security section of the
[1.4-8 entry](CHANGELOG.md#14-8---2026-11-28) of the CHANGELOG). Go back
only to get around a problem of 1.4-8 that cannot wait, for as short a
time as you can, and
[report that problem](https://github.com/McKay1717/pve-storage-ontap-nvmetcp/issues).
While any node runs 1.3-x, give `VM.Config.Disk` only to users who may
reach every volume of the SVM.

A 1.3-x package is installed the same way, one node at a time, but it
brings back what 1.4 changed. Before installing it on a node:

- **Let the node's tasks finish, or move them.** The 1.3-x package restarts
  `pvedaemon` and `pvestatd` (`systemctl restart`, not a reload), which kills
  the tasks started from the GUI or the API on that node: migrations, disk
  moves, clones, restores, backups run by hand. Scheduled backup jobs run
  under `pvescheduler` and HA operations under `pve-ha-lrm`, which the
  restart leaves alone.
- **Finish or undo a pending change of NVMe authentication.** While a change
  of `nvme_dhchap_secret`, `nvme_dhchap_ctrl_secret`, `nvme_tls_psk` or
  `nvme_tls` is applied node by node (see [Rotating an NVMe secret or the TLS
  PSK](#rotating-an-nvme-secret-or-the-tls-psk)), some host entries lack what
  the storage configures. At the node's next `pvestatd` poll or VM start,
  1.3-x deletes such an entry and adds it again, which cuts that node off
  every namespace of the subsystem meanwhile, and for as long as ONTAP
  refuses the new entry.
- **Let a `snapshot_policy` or `snapshot_autodelete` change made from the
  node finish.** On a large storage, 1.4 leaves part of such a change to
  the node's `pvestatd` (see [Snapshots](#snapshots)), which 1.3-x does not
  do: the objects not reached yet keep the old setting, and nothing warns.
  Wait until the node's `/run/ontapnvme/<storage>@reconcile-pending` is
  empty or absent (its `pvestatd` journal says *"the existing ONTAP objects
  were brought to the ... of the configuration"* when it changed the last
  ones). Otherwise run the same `pvesm set` once more after the downgrade:
  1.3-x applies it at once, but holds the cluster-wide `storage.cfg` lock
  until it is done, failing every other storage change in the cluster
  meanwhile.
- **What 1.4 fixed comes back**, besides the volume-name flaw, among
  others: a rollback to a snapshot that is not the newest is allowed again
  and deletes the newer ones on ONTAP; and with `nvme_tls` or
  `nvme_dhchap_ctrl_secret` set a node cannot set up a new connection by
  itself (after a reboot or a lost path); its existing connections go on.
  Keep 1.4 on the nodes of such a storage that may reboot.
- **What 1.4 added is not there:** `debug 3` is ignored, as above; point the
  fleecing storage of backup jobs that use this one somewhere else first.

### Coexistence with other storage plugins

All storage plugins of a node share one namespace of configuration
properties: up to Proxmox VE 9.2, when two plugins define the same property
name, `PVE::Storage` does not load on the node (no `pvesm`, `qm`, GUI or
`pvestatd`), even with neither storage configured. From 9.3 it loads
without one of the two plugins, which is worse for that plugin's storages:
see [Proxmox VE 9.3](#proxmox-ve-93). This plugin defines `debug`,
`nvme_dhchap_secret` and `nvme_dhchap_ctrl_secret`, which other plugins
define too (the TrueNAS plugin, for example), and gives way where it can:

- When another plugin defines one of these with the **same type**, this
  plugin uses that definition and notes it once per process in the system
  log (*"ontapnvme storage plugin: property 'debug' is also defined by
  storage plugin type '...'"*). The other plugin's value range then applies:
  with a `debug` of 0-2, `debug 3` is refused by `pvesm` and dropped when
  `storage.cfg` is read.
- A definition of a **different type** still stops `PVE::Storage` from
  loading up to 9.2: *"duplicate property '<name>' at
  .../PVE/SectionConfig.pm"* (from 9.3, *"Error loading storage plugin ..."*
  and one of the two plugins is left out). The
  package's load check catches this when this plugin is installed; if the
  other plugin is installed later, its error shows up in every `pvesm`/`qm`
  call. Find the other definer with
  `grep -lE "^\s+'?<name>'?\s*=>" /usr/share/perl5/PVE/Storage/Custom/*.pm`,
  remove one of the two packages, then run
  `systemctl reload-or-try-restart pvedaemon pvestatd pveproxy spiceproxy
  pvescheduler pve-ha-lrm pve-ha-crm`. Running guests are not affected
  meanwhile, but nothing can be managed from that node.

### Proxmox VE 9.3

The lab ran 1.4-8 on Proxmox VE 9.2. On 9.3 (storage API 17), the unit
tests pass against its Perl modules, and the plugin runs as a storage API
16 plugin. What changes with 9.3:

- **A warning in every command and daemon** that loads `PVE::Storage`:
  *"Plugin "PVE::Storage::Custom::OntapNvmeTcpPlugin" is implementing an
  older storage API, an upgrade is recommended"*. It is harmless.
- **Add and change this storage with `pvesm`.** 9.3 offers a web form for
  storages of custom plugins (Datacenter > Storage > Add). It has not been
  tried with this plugin. Saving a change through it sends the storage's
  settings again, which the plugin then checks on ONTAP: it fails while
  ONTAP's API is unreachable, even to disable the storage, and nothing is
  changed. `pvesm set` with only the options to change works then, unless
  they include `mgmt_ip`, `username`, `verify_ssl`, `svm_scoped` or the
  password.
- **The plugin must load on every node.** On 9.3, a node where a storage
  plugin fails to load (for example after a property clash, see
  [Coexistence](#coexistence-with-other-storage-plugins)) runs without it,
  and drops that plugin's storages from `/etc/pve/storage.cfg` the next time
  it writes the file, for the whole cluster. After installing or upgrading
  this plugin, another storage plugin or Proxmox VE, check on each node that
  `pvesm status` lists the `ontapnvme` storages and prints no *"Error loading
  storage plugin"* line, before changing any storage.
- **The SAN view and the NVMe over Fabrics storage type** show this plugin's
  disks without knowing them: see the disk tools in
  [Known limitations](#known-limitations).
- **The storage lock is now enforced:** an operation that holds PVE's lock on
  a storage for more than 60 s is stopped (*"'...'-locked command timed out -
  aborting"*). Up to 9.2, the first command run under the lock lifted that
  limit. The plugin keeps its operations under the lock within budgets below
  60 s (38 s for a disk creation), but this was not tried on the lab with
  the limit in force.

## Configuration

> [!NOTE]
> **Add and change this storage from the command line** (`pvesm add`, `pvesm
> set`). Up to Proxmox VE 9.2, the web GUI cannot add a storage of a custom
> plugin; the form that 9.3 offers has not been tried with this one (see
> [Proxmox VE 9.3](#proxmox-ve-93)). Once added, the storage is visible and
> usable in the GUI (disk creation, snapshots, resize, etc.).

### Add storage (CLI only)

Create the dedicated ONTAP account first (see
[Least-privilege ONTAP role](#least-privilege-ontap-role-recommended)); the
examples use it (`pve-ontap`), never `admin`. `--password` without a value
prompts for the password, which keeps it out of the shell history and the
process list.

**Mode A** - cluster-scoped account, `mgmt_ip` is the **cluster** management
LIF:

```bash
pvesm add ontapnvme myontap \
    --mgmt_ip 10.0.0.1 \
    --username pve-ontap \
    --password \
    --vserver svm-nvme \
    --subsystem pve-nvme-subsystem \
    --aggregate aggr1 \
    --content images
```

**Mode B** - SVM-scoped account, `mgmt_ip` is the **SVM's** management LIF
(here 10.0.0.2; the cluster LIF answers an SVM account with `401`), and
`aggr1` must be assigned to the SVM (`vserver add-aggregates`, see
[ONTAP prerequisites](#ontap-prerequisites)):

```bash
pvesm add ontapnvme myontap \
    --mgmt_ip 10.0.0.2 \
    --username pve-ontap \
    --password \
    --vserver svm-nvme \
    --subsystem pve-nvme-subsystem \
    --aggregate aggr1 \
    --svm_scoped 1 --svm_capacity 2048 \
    --content images
```

`pvesm add` checks the settings on ONTAP before it saves anything: the
account must find the SVM; the aggregate must exist (Mode A) or be assigned
to the SVM (Mode B); `storage_prefix` must be valid and not used by another
storage of the cluster on the same SVM. It runs inside PVE's lock on
`storage.cfg`, so it stops asking ONTAP 35 s after it starts; when ONTAP is
slow to answer, the aggregate check and the search for volumes already named
like the storage's get less time, or are skipped, with a warning, to leave
the subsystem and host entry steps their time. A host entry there is no
time left to add is added by the activation that follows, within the add's
55 s under that lock: when ONTAP is too slow for that too, the add fails,
saying to retry it when ONTAP answers faster.

### The management address (`mgmt_ip`)

**Which LIF.** `mgmt_ip` must be a management LIF that ONTAP moves to the HA
partner when its node is taken over:

- **Mode A:** the **cluster management** LIF.
- **Mode B:** the **SVM management** LIF (with the `management-https`
  service), whose failover policy reaches the HA partner (not `local-only`
  or `disabled`). Do not add `management-https` to an NVMe/TCP data LIF:
  SAN LIFs never move.
- **Never a node management LIF.** It stays on its node: every takeover,
  which every ONTAP upgrade does to each node in turn, makes the management
  API unreachable until giveback. The storage then shows inactive on every
  PVE node, and creating disks, snapshots, backups with fleecing and VM
  starts on nodes without a connection fail for that time; running VMs are
  not affected.

Check the LIF on ONTAP (the field is `curr-node`):

```text
network interface show -vserver <cluster-or-svm> -fields address,service-policy,failover-policy,home-node,curr-node
```

**Which form.** An IPv4 or IPv6 literal, or a host name whose **top-level
label starts with a letter** (`ontap-mgmt.example.com`, not `svm1.25lab`).
ONTAP's web server rejects other names in the HTTP `Host` header with an HTML
`400 Bad Request` before the REST API sees the request, so `pvesm add` and
`pvesm set` refuse them (existing configurations get an hourly warning). A
string of digits and dots must be a valid IPv4 address.

- An IPv6 literal is bracketed automatically in the REST URL
  (`https://[...]/api`).
- A host name is resolved by the node's system resolver for each new
  connection (address order per `/etc/gai.conf`; `getent ahosts <name>` shows
  it), and is sent as the HTTP `Host` header and the TLS SNI: with
  `verify_ssl 1` the certificate must carry that name. With an IP literal, it
  must carry that IP address.
- The NVMe/TCP data portals (`ontap_portal`, `ontap_portal2`, discovered
  LIFs) are different: the plugin resolves a portal host name itself,
  preferring IPv6 (AAAA over A), and hands only IP literals to `nvme-cli`.

**Changing it.** `pvesm set <storage> --mgmt_ip <new>` is tried on ONTAP
first: the new address must answer with the storage's account, show its
subsystem and, while the old address still answers, reach the very same SVM
(by UUID). Otherwise nothing is changed. The check sends the ONTAP password
to the new address, and each node's next activation sends it the storage's
DH-HMAC-CHAP secrets and TLS PSK when it adds the node's host entry, so the
change needs the storage's current password given along (`--password`)
unless `root@pam` makes it; the same holds for turning `verify_ssl` off. For
anyone but `root@pam`, the old address must then be unreachable or show the
same SVM with the stored password, and a new password is only saved once
ONTAP accepted it (`root@pam` can save one while ONTAP cannot be reached,
with a warning). The password given is compared on the node, where ONTAP's
lockout of failed logins does not apply: each wrong one is logged to the
node's system log with the user, and after 5 within 15 minutes for a
storage, that node compares none until the 15 minutes are over (each node
counts its own; `root@pam` needs none). To move to a new address with a new
password, set the password first. For an SVM disaster-recovery switch, where
the SVM changes on purpose, edit `mgmt_ip` in `/etc/pve/storage.cfg`.
Every node uses the new address from its next call, without restart. As
the stored password is what proves the change, only `root@pam` can switch
the storage to another ONTAP account (`username`, see
[Rotating the ONTAP password or switching accounts](#rotating-the-ontap-password-or-switching-accounts)).

### Optional parameters

| Parameter            | Description                                          | Default  |
|----------------------|------------------------------------------------------|----------|
| `ontap_portal`       | NVMe/TCP target portal - IPv4, IPv6 or FQDN (overrides auto-discovery); a FQDN resolves preferring IPv6 | auto |
| `ontap_portal2`      | Second portal (IPv4/IPv6/FQDN) for multipath; used only together with `ontap_portal` (ignored when set alone) | -        |
| `storage_prefix`     | Prefix for ONTAP object names (e.g. `pve_`): letters, digits and `_`, starting with a letter or `_`, at most 64 characters. Cannot be changed after `pvesm add` | - |
| `snapshot_policy`    | ONTAP scheduled-snapshot policy - applied to the VM's consistency group so scheduled snapshots are atomic across all its disks | `none`   |
| `encryption`         | Volume encryption (`1` NVE unless the aggregate is NAE, `0` off) | inherit |
| `space_reserve`      | Space guarantee: `none` (thin) or `volume` (thick)    | `none`   |
| `qos_policy`         | QoS policy group                                      | -        |
| `adaptive_qos_policy`| Adaptive QoS policy group                             | -        |
| `snapshot_reserve`   | Snapshot reserve percent (0-90) of new volumes, RAM-state and cloud-init volumes included; never of fleecing images | 5 with a `snapshot_policy` (not for RAM state, cloud-init or fleecing), else 0 |
| `tiering_policy`     | FabricPool tiering policy                             | -        |
| `autosize`           | Let the hosting FlexVol auto-grow (snapshot safety)   | `1`      |
| `autosize_max_percent`| Max FlexVol auto-grow, % of initial size             | `300`    |
| `svm_scoped`         | Use an SVM-scoped ONTAP account (no cluster API calls)| `0`      |
| `svm_capacity`       | Logical capacity (GiB) for `status()` in svm_scoped - **required** whenever `svm_scoped` is turned on (`pvesm add` or `pvesm set`) | - |
| `snapshot_autodelete`| Let ONTAP reap the oldest snapshots when a volume nears full instead of refusing writes (plugin snapshots deferred to last resort) | `0` |
| `force_delete`       | Bypass the ONTAP volume recovery queue on disk delete (immediate, irreversible; ONTAP 9.12 or later, before which the disks wait in the queue, with a warning) | `0` |
| `verify_ssl`         | Verify ONTAP TLS certificate                          | `1`      |
| `nvme_dhchap_secret` | DH-HMAC-CHAP host secret - NVMe in-band auth (sensitive) | -     |
| `nvme_dhchap_ctrl_secret`| Controller secret for bidirectional DH-HMAC-CHAP (sensitive) | - |
| `nvme_tls`           | Use NVMe/TCP-TLS (TLS 1.3) for the data path           | `0`      |
| `nvme_tls_psk`       | NVMe/TCP-TLS pre-shared key (sensitive)                | -        |
| `debug`              | Debug logging level (0=off, 1=basic, 2=verbose, 3=also every ONTAP REST call) | `0` |
| `shared`             | Mark storage as shared across cluster nodes           | `1` (1)    |
| `nodes`              | Restrict storage to specific nodes                    | all      |

> (1) ONTAP NVMe/TCP is inherently shared storage - all cluster nodes connect to
> the same namespaces via the NVMe-oF/TCP fabric. The plugin defaults to
> `shared=1`. Set `shared 0` only if testing single-node setups.

`vserver`, `subsystem`, `aggregate` and `storage_prefix` are fixed once the
storage exists. `mgmt_ip`, `username`, `password`, `verify_ssl` and
`svm_scoped` can be changed with `pvesm set`; each change is tried on ONTAP
before it is saved, and refused with ONTAP's error if it does not work. A
new `mgmt_ip`, or `verify_ssl` turned off, needs the storage's current
password with it (`--password`) unless `root@pam` makes the change: a storage
update needs only `Datastore.Allocate` on `/storage`, while the stored
password and NVMe secrets, which go to the address the storage names, are
readable by root only. `username` can be changed by `root@pam` only.

### ONTAP prerequisites

1. Create an SVM with the NVMe protocol enabled: NVMe among its allowed
   protocols, and its NVMe service created. An SVM made with `vserver create`
   on the CLI may not allow NVMe (seen on ONTAP 9.18.1): `vserver nvme create
   -vserver <svm>` is then refused with *"The protocol nvme is not allowed to
   run on Vserver <svm>"* until `vserver add-protocols -vserver <svm>
   -protocols nvme` has run.
2. Create NVMe/TCP data LIFs on the SVM - **at least one on each node of the
   HA pair** that owns the aggregate, better two per node on different ports
   or switches. ONTAP does not move SAN LIFs on a takeover: with every LIF on
   one node, a takeover of that node cuts every PVE node off the storage
   until giveback. The plugin warns hourly when the SVM has a single NVMe/TCP
   LIF or all of them share one home node (when the account may see the home
   node).
3. Create an NVMe subsystem (or let the plugin create one on `pvesm add`)
4. Create an aggregate for volume placement. In `svm_scoped` mode (Mode B) the
   aggregate must also be **delegated to the SVM**: `vserver show -vserver
   <svm> -fields aggr-list` shows the current list, and `vserver
   add-aggregates -vserver <svm> -aggregates <aggr>` adds one to it; `pvesm
   add` refuses an aggregate that is not delegated. Do not run `vserver
   modify -vserver <svm> -aggr-list <aggr>` with only the new aggregate: it
   replaces the whole list and takes the SVM's other aggregates away, and
   volume creation then fails for every storage (or SVM administrator) that
   uses them. Not required in Mode A - a cluster account sees every
   aggregate.
5. Ensure a management LIF is reachable from the PVE nodes over HTTPS (port
   443), with the `management-https` service enabled: the cluster management
   LIF (Mode A) or the SVM management LIF (Mode B), never a node management
   LIF (see [The management address](#the-management-address-mgmt_ip)). An
   SVM-scoped user cannot authenticate through the cluster management LIF (it
   returns `401`).
6. Create a dedicated, least-privilege ONTAP user (see below) - do **not** use
   a cluster `admin` account

### Least-privilege ONTAP role (recommended)

The plugin authenticates with HTTP Basic on every request, so the configured
credentials should belong to a **dedicated REST user restricted to the API
paths the plugin actually uses** - never a cluster administrator. Two modes are
supported; choose one when creating the user.

The plugin uses these REST endpoints:

| API path                              | Access     | Scope          | Used for                                  |
|---------------------------------------|------------|----------------|-------------------------------------------|
| `/api/storage/volumes`                | `all`      | SVM            | FlexVol create/resize/rename/clone/delete, volume snapshots |
| `/api/storage/namespaces`             | `all`      | SVM            | NVMe namespace create/resize/delete       |
| `/api/protocols/nvme/subsystems`      | `all`      | SVM            | subsystem + host-NQN registration (1)       |
| `/api/protocols/nvme/subsystem-maps`  | `all`      | SVM            | map/unmap namespaces to the subsystem     |
| `/api/application/consistency-groups` | `all`      | SVM            | CG create/modify/delete + CG snapshots    |
| `/api/network/ip/interfaces`          | `readonly` | SVM            | NVMe/TCP data-LIF discovery, LIF home node (HA warning) |
| `/api/svm/svms`                       | `readonly` | SVM            | resolving the SVM UUID; the SVM's aggregates (Mode B) |
| `/api/cluster/jobs`                   | `readonly` | cluster or SVM | following an operation that outlives `return_timeout` (2) |
| `/api/storage/aggregates`             | `readonly` | cluster        | free-space reporting + encryption check (Mode A only) |

#### Mode A - cluster-scoped role (default)

Grants all nine paths on the **cluster (admin) vserver**. Full functionality,
including accurate aggregate free space in `status()` - note this is the
**aggregate's** physical free space, so every storage backed by the same
aggregate reports the same figure (shared capacity, not a per-storage quota).
Still least-privilege - only these paths are exposed.

```text
security login rest-role create -vserver <cluster> -role pve-ontap-nvme -api /api/storage/volumes                -access all
security login rest-role create -vserver <cluster> -role pve-ontap-nvme -api /api/storage/namespaces             -access all
security login rest-role create -vserver <cluster> -role pve-ontap-nvme -api /api/protocols/nvme/subsystems      -access all
security login rest-role create -vserver <cluster> -role pve-ontap-nvme -api /api/protocols/nvme/subsystem-maps  -access all
security login rest-role create -vserver <cluster> -role pve-ontap-nvme -api /api/application/consistency-groups -access all
security login rest-role create -vserver <cluster> -role pve-ontap-nvme -api /api/storage/aggregates    -access readonly
security login rest-role create -vserver <cluster> -role pve-ontap-nvme -api /api/network/ip/interfaces  -access readonly
security login rest-role create -vserver <cluster> -role pve-ontap-nvme -api /api/cluster/jobs           -access readonly
security login rest-role create -vserver <cluster> -role pve-ontap-nvme -api /api/svm/svms               -access readonly
security login create -vserver <cluster> -user-or-group-name pve-ontap -application http -authentication-method password -role pve-ontap-nvme
```

#### Mode B - SVM-scoped role (set `svm_scoped 1`)

The least privilege: a role on the **data SVM** with eight of the nine
paths, all but `/api/storage/aggregates`. Set `svm_scoped 1` on the storage
so that the plugin keeps to the calls an SVM account may make: `status()`
then reports space from the SVM's own volumes. Point `mgmt_ip` at the
**SVM's** management LIF: an SVM-scoped user **cannot** log in through the
cluster management LIF (ONTAP returns `401`), so the SVM needs a reachable
management LIF with the `management-https` service.

```text
security login rest-role create -vserver <svm> -role pve-ontap-nvme -api /api/storage/volumes                -access all
security login rest-role create -vserver <svm> -role pve-ontap-nvme -api /api/storage/namespaces             -access all
security login rest-role create -vserver <svm> -role pve-ontap-nvme -api /api/protocols/nvme/subsystems      -access all
security login rest-role create -vserver <svm> -role pve-ontap-nvme -api /api/protocols/nvme/subsystem-maps  -access all
security login rest-role create -vserver <svm> -role pve-ontap-nvme -api /api/application/consistency-groups -access all
security login rest-role create -vserver <svm> -role pve-ontap-nvme -api /api/network/ip/interfaces -access readonly
security login rest-role create -vserver <svm> -role pve-ontap-nvme -api /api/svm/svms              -access readonly
security login rest-role create -vserver <svm> -role pve-ontap-nvme -api /api/cluster/jobs          -access readonly
security login create -vserver <svm> -user-or-group-name pve-ontap -application http -authentication-method password -role pve-ontap-nvme
```

A Mode B role made from an earlier version of this README lacks
`/api/cluster/jobs`: add it with the last `rest-role create` line above.

Then add `--svm_scoped 1 --svm_capacity <GiB>` to `pvesm add`. `svm_capacity`
is **required** for new SVM-scoped storages: an SVM-scoped account cannot see
physical aggregate space, so without an explicit (conservative) logical
capacity, `status()` reports the sum of provisioned volume sizes - which reads
0 on an empty SVM and can mask a filling aggregate until namespaces go offline.
Size it with headroom for snapshots and for other SVMs sharing the aggregate.
Switching an existing storage to SVM-scoped mode (`pvesm set --svm_scoped 1`)
needs `--svm_capacity <GiB>` in the same command unless it is set already,
and `--delete svm_capacity` is refused while `svm_scoped` is on. An
SVM-scoped storage created without it before 1.3-1 keeps working, with a
warning at each activation.

> (1) If you pre-create the NVMe subsystem **and** register every PVE node's host
> NQN yourself, you can narrow `/api/protocols/nvme/subsystems` to `readonly`.
> Otherwise the plugin needs `all` to register host NQNs on `activate_storage`.
>
> (2) The plugin asks ONTAP to finish each write within `return_timeout` (30 s
> at most) and follows a longer one through its job. Verified on ONTAP
> 9.18.1P5: an SVM's REST role accepts `/api/cluster/jobs`, and the account
> can then read the jobs of its own SVM only. Without that path, ONTAP
> refuses the account even its own jobs (HTTP 403, code 6), so the plugin
> cannot follow an operation that outlives `return_timeout`: it warns and
> checks the object itself instead. A snapshot rollback whose restore
> outlives it fails, and the VM stays stopped and locked until the restore is
> checked on ONTAP (see [Troubleshooting](#troubleshooting)).

#### Verify the role, and fall back

What the account actually has (`<vs>` is the cluster admin vserver in Mode A,
the SVM in Mode B):

```text
security login show -vserver <vs> -user-or-group-name pve-ontap
security login rest-role show -vserver <vs> -role pve-ontap-nvme
security login role show -vserver <vs> -role pve-ontap-nvme
```

The last one shows the traditional role ONTAP maps the REST role to, where it
does. Save the output of the last two: diffing it against the output after an
ONTAP upgrade shows what the upgrade changed.

**Re-test a custom REST role after every ONTAP upgrade**, before production
operations depend on it: ONTAP maps REST roles onto its own command
privileges, and an upgrade can change that mapping. `pvesm status` alone does
not exercise the write privileges; run the smoke test in
[ONTAP upgrades](#ontap-upgrades-ndu). A refused request names its method,
path and ONTAP's error code (`debug 3` logs every request), which tells the
path the role lacks.

**Temporary fallback (Mode B).** While a custom role is being fixed, give the
existing login a built-in SVM role instead, which needs no change on PVE:

```text
security login modify -vserver <svm> -user-or-group-name pve-ontap -application http -authentication-method password -role vsadmin-volume
```

- `vsadmin-volume` covers volume management; check on your release that it
  also allows the NVMe subsystem and consistency-group operations, which has
  not been tested with this plugin.
- `vsadmin` is the full SVM administrator role: broader, still limited to the
  SVM.
- Both grant far more than the plugin needs. Time-box the fallback and switch
  back with `-role pve-ontap-nvme` once the custom role works again.
- In Mode A there is no built-in cluster role narrower than `admin`, which
  must not be used: fix the custom role (add the path the error names).

### Rotating the ONTAP password or switching accounts

The password is stored per storage in `/etc/pve/priv/storage/<storage>.pw`.
`pvesm set --password` tries the new one on ONTAP before saving it, and
every node uses it from its next call: no service restart. If ONTAP cannot
be reached, only `root@pam` can save it, with a warning. `--password`
without a value prompts.

**Without a window (preferred), as `root@pam`:** create a second account
with the same role (`security login create ... -user-or-group-name pve-ontap2
... -role pve-ontap-nvme`), switch the storage to it - both settings in one
command, tried on ONTAP before anything is saved - then change or lock the
old account:

```bash
pvesm set myontap --username pve-ontap2 --password
```

Only `root@pam` can change `username`: `pvesm` run as root on a node, or
the API logged in as `root@pam`. Anyone else is refused (*"only root@pam
can change the ONTAP account (username) of storage '...'"*), an API token of
`root@pam` too. The stored password is what proves a later change of
`mgmt_ip` or `verify_ssl` (see
[The management address](#the-management-address-mgmt_ip)): whoever could
switch the storage to an account of their own would know it.

**In place:** change the password on ONTAP (`security login password
-vserver <vs> -username pve-ontap`), then at once `pvesm set myontap
--password`. Until the second step, every node's status poll and every
operation fails with `401`. If the role has a failed-login limit
(`security login role config show -vserver <vs> -role pve-ontap-nvme`), those
failures can **lock the account**: check with `security login show -vserver
<vs> -user-or-group-name pve-ontap` and unlock with `security login unlock
-vserver <vs> -username pve-ontap` (check these commands against your ONTAP
release). Storages that share an account each keep their own copy of the
password: update each of them.

### Security hardening

The plugin runs as root inside `pvedaemon` and holds an ONTAP credential, so:

- **Keep TLS verification on** (`verify_ssl 1`, the default). If ONTAP presents
  a private-CA certificate, add that CA to the PVE node's trust store
  (`update-ca-certificates`) rather than setting `verify_ssl 0` - disabling
  verification exposes the management credential to a man-in-the-middle.
- **Use a dedicated, single-role ONTAP account** scoped to exactly the REST
  paths listed above. Prefer the SVM-scoped role (`svm_scoped 1`); never reuse a
  cluster `admin` account (privilege-escalation surface - NetApp CVE-2024-21985).
- **Isolate the NVMe/TCP fabric.** NVMe/TCP is unauthenticated and unencrypted
  on the wire and host NQNs are spoofable, so keep the data LIFs and PVE nodes
  on a dedicated, trusted storage VLAN; enable in-band auth (DH-HMAC-CHAP) if
  your ONTAP supports it.
- **The password is never written to `storage.cfg`** - it lives in
  `/etc/pve/priv/storage/<storeid>.pw` (mode 0600, root-only, replicated by
  pmxcfs). Don't pass it on a shared command line or commit it to scripts.
- **DH-HMAC-CHAP secrets reach the node's command lines.** `nvme-cli` takes
  them as arguments, so they are visible in `/proc/<pid>/cmdline` to local
  users while a connect runs; the kernel also shows a connection's
  DH-HMAC-CHAP secrets under `/sys/class/nvme/nvme<N>/`, readable by local
  users. Keep untrusted local users off the PVE nodes. The TLS PSK is on no
  command line since 1.4-6: the plugin hands the key it derives from it to
  `keyctl` on its standard input, and a connect names the key by its serial.
  The plugin's own messages and logs redact the secrets.
- **ONTAP's audit log keeps the TLS PSK.** On ONTAP 9.18.1P5, a lab found
  the request that adds a node's host entry (`POST
  /api/protocols/nvme/subsystems/<uuid>/hosts`) in the audit log with its
  TLS PSK in clear (`configured_psk`), while the DH-HMAC-CHAP secrets of the
  same request were masked (`***`). Whoever can read the array's audit log
  (`security audit log show`, `/api/security/audit/messages`) or a copy of
  it can read the PSKs: limit that access, and rotate a PSK
  ([Rotating an NVMe secret or the TLS PSK](#rotating-an-nvme-secret-or-the-tls-psk))
  whose log left the array. Worth raising with NetApp.
- The plugin's API client **refuses HTTP redirects**, so a redirected request
  can never leak the credential to another host regardless of the node's
  `libwww-perl` version; keep the node patched (kernel NVMe-oF, `libwww-perl`)
  as general hygiene.
- `debug 3` logs the method, path and outcome of each REST request, never a
  query string, a header or a body.

### NVMe in-band authentication & TLS (optional)

NVMe/TCP is unauthenticated and cleartext by default. Two opt-in mechanisms
harden the data path. The plugin configures the ONTAP subsystem side
automatically when it adds a node's host entry and stores each secret `0600`
under `/etc/pve/priv/storage/` as a sensitive property (never in
`storage.cfg`, and redacted from any log/error output). Both default **off** -
unset means today's behaviour, unchanged.

**DH-HMAC-CHAP in-band authentication** (ONTAP 9.14+) - the controller
authenticates the host before any I/O:

```bash
# host secret (unidirectional); generate with `nvme gen-dhchap-key`
pvesm set myontap --nvme_dhchap_secret 'DHHC-1:00:...:'
# optional controller secret for mutual (bidirectional) auth
pvesm set myontap --nvme_dhchap_ctrl_secret 'DHHC-1:00:...:'
```

Each node's host NQN is registered with the secret when the plugin adds its
host entry; ONTAP then requires the secret on that node's connections.
No `nvme-cli` release takes `--dhchap-ctrl-secret` on `nvme connect-all`: with
a controller secret, the plugin connects each portal to the subsystem by its
NQN instead (`nvme connect -n <subsystem NQN> -s 4420 --dhchap-ctrl-secret ...`),
and never falls back to a connection without it. A path set up before the
controller secret was configured stays one-way until it is connected again.

`pvesm add` and `pvesm set` refuse a secret or PSK that is not in the format
`nvme gen-dhchap-key` / `nvme gen-tls-key` print (hash identifier, key length
and checksum are checked), a controller secret without a host secret, and
`nvme_tls` without `nvme_tls_psk`. On storage API 12 (PVE 9.0 with
libpve-storage-perl before 9.0.16), PVE does not tell the plugin whether an
update deletes `nvme_tls`: a `--delete nvme_tls_psk` that leaves `nvme_tls`
on is only warned about there, so give `--nvme_tls 0` with it.

> [!WARNING]
> Changing or removing an NVMe secret, the TLS PSK or `nvme_tls` on a storage in
> use does **not** change the host entries already on the ONTAP subsystem: they
> keep the secrets and PSK they were added with (`pvesm set` warns about it).
> Running connections go on, but a node's next new connection (after a reboot
> or a lost path) uses the new settings against an entry that does not have
> them: it can be refused, or go without the authentication now configured.
> Apply the change node by node, as described in
> [Rotating an NVMe secret or the TLS PSK](#rotating-an-nvme-secret-or-the-tls-psk).
> Removing and re-adding the storage does not reset the host entries either.

**NVMe/TCP-TLS (TLS 1.3)** (ONTAP 9.16+) - encrypts the data connection:

```bash
pvesm set myontap --nvme_tls 1 --nvme_tls_psk 'NVMeTLSkey-1:01:...:'
```

`nvme_tls` is used only with `nvme_tls_psk`: without the PSK the plugin
connects without TLS and adds the node's host entry without one. A storage
configured so by an earlier release keeps working as it did, with the
pre-flight of 1.3-x: its activation fails where `tlshd` is not running or the
kernel keyring lists no NVMe TLS PSK at all (saying that `nvme_tls_psk` is not
set), and where one is listed, of any identity version, host, subsystem or
owner (loaded by hand, for instance with `nvme gen-tls-key --insert`, or by
another storage), it connects without TLS and is warned about hourly. Set
`nvme_tls_psk`, or delete `nvme_tls`.

Each PVE node also needs a TLS-capable kernel, a running `tlshd`, and an
`nvme-cli` with TLS support. With TLS, as with a controller secret, the
plugin connects each portal to the subsystem by its NQN (`nvme connect -n
<subsystem NQN> -s 4420 ... --tls`), never through `nvme connect-all`: nvme-cli
would run the TLS handshake with the portal's discovery controller too, which
needs a PSK for the discovery NQN that neither ONTAP nor the node has. The
connect names the PSK by its key serial (`--tls-key 0x<serial>`): the key
`/proc/keys` shows for the node and the subsystem under the configured PSK's
identity, or else, while a PSK change is applied node by node, the one key
there of the hash the kernel tries first (none is named when there are
several of it). The kernel's own lookup takes the first key whose
description starts with the node's and the subsystem's NQN, which a key of
another subsystem whose name begins with this one's matches too, as does a
key of another PSK for them. With
`ontap_portal`/`ontap_portal2` set, only those portals get a path, as with a
controller secret.

The plugin sets the PSK on the ONTAP host entry it adds, and loads it into
the node's kernel keyring (`.nvme`) whenever the keyring holds no key of it
for the node and the subsystem (the keyring does not survive a reboot). It
derives the key itself, as the NVMe/TCP specification says (the TLS PSK
from the configured one and both NQNs, by RFC 8446's HKDF-Expand-Label),
and adds it with `keyctl` (package `keyutils`, which the package depends
on), the key on its standard input, never on a command line. nvme-cli
cannot be used for that on PVE 9: the libnvme of Debian 13 (1.13) derives
the key with an older encoding, fixed in libnvme in July 2025, and ONTAP
refuses that key (see the note below). To load the key by hand, for
instance at boot before the storage network is up, run on the node:

```bash
ontapnvme-tls-key <storage> <subsystem NQN>
```

It prints the key's serial and identity, never the key, or that the key was
there already. A key of another PSK for the node and the subsystem is left
alone (it may be the one the node's host entry on ONTAP holds while a PSK
change is applied node by node, below): the command lists it and ends with
exit code 3 (1 is an error). The keyring warning and the activation error print this
command with the storage's name and the subsystem's NQN, or how to learn
the NQN on ONTAP when the activation does not know it yet. Do not load the
key with `nvme check-tls-key --insert` (nor `nvme keys insert-tls-psk`) on a
node whose libnvme predates its fix: one loaded so, as 1.4-5 and earlier
releases did, is replaced at the next activation, the right key loaded next
to it and it revoked.

NetApp's host documentation states that ONTAP supports TLS identity version
1 only. A version-1 key shows in `/proc/keys` as `NVMe1R0x <host NQN>
<subsystem NQN> <digest>`; the plugin counts only such keys owned by root
(uid 0), does not count a version-0 key (`NVMe0R0x ...`) and loads a version-1
key next to it. When it adds the node's host entry, it loads the key again
and revokes older version-1 keys for the node and the subsystem. Do not use
`nvme gen-tls-key --insert` either: without `--secret` it inserts a new
random key, which ONTAP does not know. One inserted that way under 1.3-x, as
its messages said, has nvme-cli's default identity version 0 and does no
harm. One inserted with `--identity 1` stands in the way: the plugin does
not load the configured key next to it, and TLS connections fail. Revoke it
as shown below, or reboot the node, then run `pvesm status`.

The plugin revokes a key by its serial, with `keyctl` too: the very key,
whatever its description (nvme-cli's `tls-key --revoke` takes the first key
whose description starts with the one given). It revokes only the keys it
listed before adding the new one, once the new one is listed. It gives
`keyctl` the `.nvme` keyring by the serial `/proc/keys` shows for it rather
than by its name (`%:.nvme`): libkeyutils, which looks a keyring up by name
in `/proc/keys`, crashes on a line longer than 1024 bytes, which any local
user can make. To revoke a key by hand, link the `.nvme` keyring to the
session keyring first:

```bash
keyctl session - sh -c 'keyctl link %:.nvme @s && keyctl revoke $((0x<serial>))'
```

If `keyctl` then ends with `Segmentation fault` (the long line above), name
the keyring by its serial too, from its `.nvme` line in `/proc/keys`:
`keyctl link $((0x<serial of .nvme>)) @s`; the command a failed revoke
warns about does so.

The keys in `.nvme` let their owner, root, only view them (`/proc/keys`
shows their permissions, `3b010000`): revoking one takes holding it through
the session keyring. Run alone from a shell or a service whose session
keyring does not hold `.nvme`, as after a reboot, a revoke fails with
`Permission denied`, as `nvme tls-key --revoke` did on a lab. `<serial>` is
the first column of the key's line in `/proc/keys`, in hex.
Storage activation fails fast when `tlshd` is not running or the kernel
keyring holds no version-1 NVMe TLS PSK for the node and the subsystem -
either condition would otherwise make NVMe/TCP-TLS connections (and the VM
I/O behind them) hang with no visible cause.

> [!NOTE]
> **NVMe/TCP-TLS works on the lab with 1.4-6** (PVE 9.2 with nvme-cli 2.13
> and libnvme 1.13, kernel 7.0.14, ONTAP 9.18.1P5, November 2026), with a
> SHA-256 PSK (`NVMeTLSkey-1:01:`): the key the plugin loaded carried the
> identity the specification gives, the subsystem's four controllers came
> up in TLS 1.3 with it, and ONTAP showed the same identity, with no
> `ktls.failed`. I/O went through them. The replacement of a key loaded the
> way 1.4-5 loaded it, a PSK change by
> [the procedure below](#rotating-an-nvme-secret-or-the-tls-psk), and a
> node reboot (the activation error before the management API answered,
> the key loaded once it did) went as this section says. A SHA-384 PSK
> (`NVMeTLSkey-1:02:`) is checked against libnvme's identity test vectors
> only. Up to 1.4-5, every TLS handshake with ONTAP failed there: `tlshd`
> logged `unhandled error -12, returning EACCES`, the kernel `TLS handshake
> complete, error -13`, and ONTAP raised `ktls.failed` with `binder does
> not verify`, which TLS 1.3 reports when the two sides do not hold the
> same PSK. The key nvme-cli loaded was the one libnvme 1.13 derives,
> without following RFC 8446's HKDF-Expand-Label (libnvme fixed that in
> July 2025 and kept the old derivation behind nvme-cli's `--compat`).
> DH-HMAC-CHAP worked there too, bidirectional and through secret
> rotations. While a storage keeps `nvme_tls` on and its handshakes fail,
> each node tries every portal once a minute and ONTAP logs a `ktls.failed`
> event for each refusal.

> [!NOTE]
> TLS adds CPU cost. On **ONTAP 9.19.1+** with a supported NIC (CX6-Dx / CX7)
> enable the TLS data-phase crypto offload - `security config modify
> -is-offload-enabled true -interface SSL` (only post-handshake data is
> offloaded; existing connections must reconnect). See NetApp TR-4684 and the
> *Configure TLS offload* doc. On the PVE node, kernel TLS (ktls) + NIC offload
> similarly cut host CPU.

#### Rotating an NVMe secret or the TLS PSK

ONTAP sets a host entry's secrets when the entry is created, and the plugin
never re-creates an entry on its own: removing one cuts that node off
**every** namespace of the subsystem until it is back. A changed secret is
therefore applied node by node, in a maintenance window:

1. Change the setting once, on any node, e.g. `pvesm set myontap
   --nvme_dhchap_secret 'DHHC-1:...'`. It applies to every node's **next new**
   connection; the running ones go on. `pvesm set` warns that the host
   entries were not changed.
2. On each node in turn:
   1. Migrate away (or shut down) every VM of the node with a disk on this
      storage **or on any other storage that uses the same subsystem**.
   2. Remove the node's host entry on ONTAP: `vserver nvme subsystem host
      remove -vserver <svm> -subsystem <subsystem> -host-nqn <the node's
      /etc/nvme/hostnqn>`.
   3. Right after, disconnect the node from the subsystem - this subsystem
      only, never `nvme disconnect-all`: `nvme disconnect -n <subsystem NQN>`
      (the NQN is in `nvme list-subsys`, or on ONTAP: `vserver nvme
      subsystem show -vserver <svm> -subsystem <subsystem> -fields
      target-nqn`). With TLS, a controller keeps the PSK it was connected
      with for its reconnects, and that key is revoked once the new one is
      loaded: one left connected cannot reconnect until the kernel drops it
      (after its `ctrl_loss_tmo`, 10 minutes by default).
   4. Run `pvesm status --storage myontap` on the node, then again every
      10 seconds or so until `nvme list-subsys` shows its paths back. The
      first activation after the disconnect usually still trusts its last
      check of the entry and connects: ONTAP refuses it, the entry being
      gone, and `pvesm status` or the journal shows the refused connect.
      That makes the next activation check again, add the entry back with
      the new settings, load the new PSK into the keyring and reconnect. A
      refused portal is tried again a minute later, so this takes one to
      two minutes.
   5. Check that `nvme list-subsys` shows every path `live` and that
      `journalctl -u pvestatd` has no connect error since the entry was
      added back, then move the VMs back.
3. Until every node is done, a node that reboots or loses a path can lose
   the storage. Nodes added later get the new settings directly.

Remove the entry **before** disconnecting. A check that found the node's
host entry on ONTAP is trusted for 10 minutes by every process of the node,
and an entry that has a TLS PSK passes it whatever the PSK: with the
disconnect first, the node reconnects within seconds with the PSK still in
its keyring, which the entry still accepts. The entry removed after that is
added back only when the check runs again, up to 10 minutes later: until
then the node has no host entry (when ONTAP keeps its connections) or no
path (when ONTAP drops them). The same delay applies to a host entry removed
on ONTAP outside this procedure while the node stays connected. To have the
node check again at once, run `rm -f /run/ontapnvme/<storage>` on it, then
`pvesm status --storage <storage>` (a new process: `pvestatd` keeps its own
copy of the check).

The same procedure applies to adding a controller secret where entries exist
(the plugin warns hourly about entries that lack one) and to enabling or
disabling `nvme_tls`.

### Verify connectivity

```bash
pvesm status -storage myontap
nvme list-subsys
nvme list
```

### Node setup

#### Native NVMe multipath

The plugin relies on the kernel's native NVMe multipath: one device per
namespace, I/O spread over every path and failed over as ONTAP's ANA states
change. It is on by default (`cat /sys/module/nvme_core/parameters/multipath`
shows `Y`). A node booted with `nvme_core.multipath=N` shows each path as a
device of its own, and a VM stays on one path with no failover; the plugin
warns hourly about it. Remove the setting where it is set, then reboot:

- in `/etc/modprobe.d`: remove it and run `update-initramfs -u -k all`;
- on the kernel command line (`cat /proc/cmdline`) of a node booted by GRUB:
  remove it from `GRUB_CMDLINE_LINUX` or `GRUB_CMDLINE_LINUX_DEFAULT` in
  `/etc/default/grub` and run `update-grub`; `update-initramfs` does not
  change the command line;
- on the kernel command line of a node whose boot partitions
  `proxmox-boot-tool` manages (`proxmox-boot-tool status`): remove it from
  `/etc/kernel/cmdline` (systemd-boot) or `/etc/default/grub` (GRUB) and run
  `proxmox-boot-tool refresh`.

After the reboot, `/proc/cmdline` no longer has it and
`/sys/module/nvme_core/parameters/multipath` shows `Y`. dm-multipath is not
used.

#### Host NQN

The plugin registers the node's host NQN, read from `/etc/nvme/hostnqn`, on
the storage's subsystem. `nvme-cli` connects with the host NQN and host ID of
`/etc/nvme/hostnqn` and `/etc/nvme/hostid` (the `nvme-cli` package creates
both), unless `/etc/nvme/config.json` names others, which `nvme connect-all`
reads: keep both files, and do not give the node another host NQN in that
file, or ONTAP refuses its connections (no host entry for that NQN).

#### Host LVM and the guests' volume groups

Every node with the storage active sees every namespace of the storage's
subsystem as a block device - including the LVM physical volumes **inside the
guests' disks**. PVE's default LVM filter rejects only `zd`, `rbd` and `nbd`
devices, so host LVM scans them, can activate the guests' volume groups on the
host (a nested PVE guest even brings a second VG named `pve`), reports
duplicate PVs for clones, and its commands can block during an NVMe path
outage.

They also wait at the end of a large offline copy onto the storage. PVE
copies the disk of a stopped VM with `qemu-img convert` through the page
cache, which fills faster than ONTAP takes the data; when the copy closes
the namespace, the kernel writes that cache out, and whatever opens the
device meanwhile waits for it. On a lab node without an LVM filter, that
was the `vgs` that `pvestatd` runs for an LVM-thin storage: after the move
of a 32 GiB disk (25 GB of cache, written at the 200 MB/s the SVM's QoS
policy allowed), `pvestatd` reported nothing for two minutes (*"status
update time (124.207 seconds)"*), for any storage and guest of the node;
22 s after 5 GiB. The plugin has no part in it, and the move itself
succeeds.

When a disk is deleted, the plugin takes down guest LVM volumes the host
activated on it if nothing uses them (`dmsetup remove`, without `--force`; no
LVM command), and says so in the task log. It refuses the delete when such a
volume is in use (mounted, open, stacked) or cannot be taken down: the task
of `pvesm free` or of the GUI's Remove then ends in error with the reason,
but `qm destroy` only logs *"Could not remove disk ..., check manually"* and
removes the VM's configuration, leaving the disk and the VM's consistency
group on ONTAP. Deactivate the VG (by UUID, see below), then `pvesm free
<storage>:<volume>`. In a script, do not test the exit code of `pvesm free`:
on any storage, the command prints the error its task ended with and exits
0 all the same. Look for *"Removed volume"* in its output.

An LVM command that only scans (`vgs`, `pvs`, `lvs`, `vgscan`, `lvscan` and
the `...display` ones; not `pvscan`, which can activate volumes) having the
disk's device open does not refuse a delete. It reads the label and nothing
else, and keeps the devices
of its scan open until the scan is over: for minutes when one of them does
not answer. On the lab node without a filter, the `vgs` of `pvestatd` held
a disk that `qm destroy` was deleting, and up to 1.4-3 the disk was left
with *"... is open in vgs[<pid>]"*.

Keeping host LVM off the storage's namespaces avoids all of this (for the
wait after a large copy, that is the expectation: the lab did not change its
LVM configuration to see it). None of the
options below is set up or checked by the plugin: **validate it on a test node
first**, with console access - a mistake can hide the node's root VG,
`local-lvm`, Ceph OSD volumes or shared LVM storages, and stop the node from
booting. **Before** changing the filter, deactivate the guest VGs the host
already activated, by UUID, never by name (it may be called `pve`): `vgs -o
vg_name,vg_uuid,pv_name`, then `vgchange -an --select vg_uuid=<uuid>`. Once
filtered, LVM no longer sees them and cannot deactivate them by name.

How lvm2 decides: it matches every name a device has (`/dev/nvmeXnY` and
every `/dev/disk/by-*` link) against the `global_filter` patterns, in order.
A name whose first matching pattern is an accept (`a|...|`) accepts the device;
the device is rejected only if some name hits a reject (`r|...|`) and none an
accept; names that match no pattern do not count. The `pvscan` that udev runs
for a new device (event autoactivation) takes the device's links from udev
(`DEVLINKS`), so a reject on a link also applies before the link exists in
`/dev`. With the LVM devices file in use, `global_filter` is ignored.

- **Reject the ONTAP namespaces** (recommended): add one reject entry to the
  `global_filter` in `/etc/lvm/lvm.conf`, keeping PVE's entries, e.g.
  `global_filter=["r|/dev/zd.*|","r|/dev/rbd.*|","r|/dev/nbd.*|","r|^/dev/disk/by-id/nvme-NetApp_ONTAP_Controller_.*|"]`.
  systemd names an NVMe namespace `nvme-<model>_<serial>_<nsid>` (and
  `-part<N>` for its partitions), the model of every ONTAP namespace being
  `NetApp ONTAP Controller`. This hides **every** ONTAP NVMe namespace from
  host LVM, also one the node uses on purpose as its own PV (a shared LVM
  storage on an ONTAP namespace, boot from SAN): for each of those, put an
  accept entry for its WWID link before the reject,
  `"a|^/dev/disk/by-id/nvme-<wwid>$|"` with the namespace's `cat
  /sys/block/nvmeXnY/wwid` (a PV on a partition: `nvme-<wwid>-part<N>`), on
  every node. lvm2 then accepts that device by that name and still rejects
  the others. Do not narrow the reject to a subsystem by its serial number:
  ONTAP serials can hold `+`, which lvm2 reads as a regex operator, and udev
  rewrites other characters in the link. The reject stops working if an
  accept pattern matches another name of the device first, such as a
  trailing `"a|.*|"`. LVM commands not run by udev (pvestatd's `vgs`, an
  admin's `pvs`) scan `/dev` and can still read a namespace whose links udev
  is creating at that moment; they do not activate anything.
- **LVM devices file**: LVM uses only the devices listed in
  `/etc/lvm/devices/system.devices`. It is off by default on PVE: active only
  when `lvmconfig --typeconfig full devices/use_devicesfile` prints `1` **and**
  that file exists. It is an allow-list kept per node: `pvcreate`, `vgcreate`
  and `vgextend` add a device only on the node that runs them, so after
  creating or extending a shared LVM storage, or adding a Ceph OSD, run
  `lvmdevices --adddev <device>` on every other node, or that node loses the
  VG. Never run `vgimportdevices -a`, which also imports the guests' VGs the
  host sees at that moment; remove one imported by mistake with `lvmdevices
  --deldev <device>`.
- **Accept-list `global_filter`**: accept the node's own PVs and reject
  everything else, e.g. `global_filter = [ "a|^/dev/sda3$|", "r|.*|" ]`. Like
  the devices file, it needs every PV added later listed on every node, under
  a name that is stable on that node.

After the change, on the test node: run `update-initramfs -u -k all`; check
that `pvs` lists only the node's own PVs and `lvs` no guest volumes; create a
disk on the storage, put a VG on it from a guest, and check again (`pvscan
--cache -vvvv /dev/nvmeXnY 2>&1 | grep excluded`); reboot and check that the
node's VGs and storages come up (`pvesm status`).

### Capacity planning (thin provisioning and snapshots)

Each disk's namespace is created at the requested size, rounded up to 4 KiB,
and at least 4 MiB (a TPM state disk), except an EFI disk, which keeps the
size of its variables (128 or 528 KiB). Its FlexVol is sized so that the
namespace plus 5 % WAFL headroom fits outside the snapshot reserve:
namespace * 1.05 / (1 - reserve %), at least 20 MiB (ONTAP's FlexVol
minimum). Before creating a disk, the plugin compares that size with the
aggregate's free space (Mode A) or with what is left of `svm_capacity`
(Mode B), and refuses the allocation if it is larger - also for a thin disk
that would never fill up.

Disks are thin by default (`space_reserve none`) and each FlexVol may
auto-grow up to `autosize_max_percent` (default 300%) of its initial size.
Snapshots consume that headroom: when the ceiling - or the aggregate - is
reached, ONTAP refuses further writes (the VM sees I/O errors; on older ONTAP
the namespace may go offline). On a lab with ONTAP 9.18.1, a write to a full
volume got an NVMe *Write Fault*: the guest's write failed with an I/O error,
the VM kept running and was not paused, and the namespace stayed online. The
guest's XFS shut the filesystem down at the first journal write that was
refused; once space was back it had to be unmounted and mounted again, and a
file written in between was gone. The plugin warns in the journal when one
of the storage's volumes passes 90% of its autosize ceiling or, for a volume
that does not grow by itself (`autosize 0`), has less than 10% of its space
left while its snapshots hold more than their reserve, and hourly while the
aggregate (Mode A) or `svm_capacity` (Mode B) is 90% used, but capacity
still has to be planned. The levers, in order:

1. **Size the ceiling against churn x retention** - each retained snapshot
   pins roughly the data rewritten since the previous one, so
   `autosize_max_percent >= 100 + rewrite-rate% * retained copies`. The 300%
   default absorbs about two fully-rewritten pinned generations and fits
   typical VM churn with hourly/daily policies; short schedules on
   write-heavy disks need more (up to 1000).
2. **Tune the policy's retention** (`count`) - it is the multiplier.
3. **`snapshot_autodelete 1`** - ONTAP reaps the oldest snapshots when the
   volume nears full *despite* autosize, instead of refusing writes.
   Plugin-managed snapshots (`pve_snap_*`, `pve_base`) are deferred to last
   resort, so scheduled-policy snapshots are sacrificed first. Caveat: if
   pressure is high enough to reach a `pve_snap_*`, the PVE snapshot tree
   desynchronizes (that snapshot can no longer be rolled back/deleted from
   PVE) - prefer lever 1 for correct sizing, use this as the safety valve.
4. **`space_reserve volume`** (thick) for VMs that must never see a refused
   write - ONTAP guarantees overwrite space at ~2x the provisioned size.

Also alert on aggregate fill from the ONTAP side (e.g. at 80%), and in
`svm_scoped` mode set `svm_capacity` conservatively. Guest `discard` does not
help against snapshot pinning - freed blocks stay referenced by snapshots.
With `force_delete 0` (the default), a deleted disk keeps its space in the
ONTAP volume recovery queue for the SVM's retention period (12 hours unless
changed), which `svm_capacity` accounting does not see.

### Scaling limits

The plugin uses ONTAP objects generously, so check its counts against the
limits of your platform and ONTAP release (NetApp Hardware Universe): FlexVols
per node and per HA pair, NVMe namespaces per node and per subsystem,
subsystem maps, consistency groups and volumes per consistency group.

- **FlexVols** (one namespace each): one per disk - EFI and TPM state disks,
  cloud-init drives and the base images of templates included - plus one per
  linked clone, per snapshot with RAM state and per hibernated VM, one per
  disk while a backup uses fleecing on this storage, and the deleted disks
  waiting in the recovery queue (`force_delete 0`), which still exist until
  it is purged.
- **One NVMe subsystem** holds every namespace of the storage, and of the
  other storages that use the same subsystem: its limits apply to all of them
  together. The plugin does not count them: `vserver nvme subsystem map show
  -vserver <svm> -subsystem <subsystem>` lists them, with their number at the
  end. For comparison, Trident (NetApp's CSI driver) puts at most 1024
  namespaces in a subsystem it shares between hosts.
- **One consistency group per VM** with all its disks (not the RAM-state,
  cloud-init and fleecing volumes).
- The SVM may have a volume limit of its own:
  `vserver show -vserver <svm> -fields max-volumes`.
- **One allocation, delete, clone or rename at a time per storage**, in the
  whole cluster: PVE takes its lock on the storage around each, and the
  plugin holds it for its REST calls to ONTAP. An operation waits up to 90 s
  for that lock, then fails with *"got lock request timeout"* and leaves
  nothing behind. On a lab with a FAS2820, where each operation held the lock
  for about ten seconds, nine started together all succeeded and the last one
  had waited 88.7 s: start bulk clones or restores in batches of that order,
  smaller on a slower or busier ONTAP.

When a limit is reached, the operation fails with ONTAP's own message and
code (`ONTAP API error (...) on POST /api/storage/volumes ...`).

### Multi-tier / multi-aggregate setup

To back several aggregates of the **same SVM** with **different QoS and
snapshot policies**, define **one storage per aggregate** (the `aggregate`,
`qos_policy` and `snapshot_policy` options are all per-storage). This is the
usual Proxmox "one storage = one class of service" model (e.g. gold/silver).

```bash
# "gold" tier on aggr1
pvesm add ontapnvme ontap-gold \
    --mgmt_ip 10.0.0.1 --username pve-ontap --password \
    --vserver svm-nvme --subsystem pve-nvme \
    --aggregate aggr1 \
    --storage_prefix gold_ \
    --qos_policy qos-gold --snapshot_policy snap-gold \
    --content images

# "silver" tier on aggr2 - same SVM, same subsystem
pvesm add ontapnvme ontap-silver \
    --mgmt_ip 10.0.0.1 --username pve-ontap --password \
    --vserver svm-nvme --subsystem pve-nvme \
    --aggregate aggr2 \
    --storage_prefix silver_ \
    --qos_policy qos-silver --snapshot_policy snap-silver \
    --content images
```

> [!IMPORTANT]
> **Two storages on the same SVM MUST have distinct `storage_prefix` values -
> running them without (or with the same) prefix is unsupported and corrupts
> both.** The plugin identifies every ONTAP object by *name within the SVM*, not
> by aggregate, so a different `aggregate` does **not** keep two storages apart.
> Without distinct prefixes they collide on three axes:
>
> - **Consistency-group name** - the CG is `<prefix>pve_cg_vm_<vmid>`, so two
>   prefix-less storages compute the *same* CG for a given VM and fight over its
>   membership and snapshot policy.
> - **Volume listing** - `list_images` matches `<prefix>vm_*` in the SVM, so each
>   storage lists (and claims) the *other's* disks; per-storage space reporting
>   is wrong even if the two never share a VM.
> - **Policy reconcile** - `pvesm set --snapshot_policy` sweeps `<prefix>*`
>   objects, so a prefix-less change rewrites the other storage's CG and volume
>   policies.
>
> A distinct prefix scopes all three (CG name, listing, reconcile) cleanly. Use
> different SVMs only as an alternative isolation boundary. `pvesm add` refuses
> a prefix that another storage of the cluster already uses on the same SVM,
> and existing storages that share one get an hourly warning. **Two PVE
> clusters** must not share a prefix on one SVM either: `pvesm add` can only
> warn when it finds volumes named like the new storage's that no storage of
> this cluster claims.

> [!NOTE]
> Every volume the plugin creates carries a random create mark as its ONTAP
> comment (see [Disk allocation](#disk-allocation-alloc_image)). It keeps a
> disk creation from taking, and its rollback from deleting, another
> storage's volume of the same name, but it does not make a shared prefix
> safe (see [Known limitations](#known-limitations)).

> [!NOTE]
> A single NVMe subsystem can be shared by both storages (common host access),
> as long as they use the same DH-HMAC-CHAP/TLS settings: a node has one host
> entry per subsystem. QoS/snapshot policies are applied **per storage** (so per tier) and must
> already exist on ONTAP; `qos_policy` and `adaptive_qos_policy` are mutually
> exclusive. Moving a disk between tiers with `qm move-disk` copies the data
> block by block and **loses the ONTAP snapshots** - use the bundled
> `ontapnvme-move` helper instead for a copy-less handoff (see below).

### Moving disks between ontapnvme storages without copying

```bash
ontapnvme-move <vmid> <disk> <target-storage> [--no-relocate]
# e.g.  ontapnvme-move 100 scsi0 ontap-silver
```

For two storages on the **same SVM** (distinct prefixes), the helper renames
the disk's FlexVol to the target prefix, maps its namespace to the target
storage's NVMe subsystem when the two storages use different ones, moves its
consistency-group membership, reapplies the target's
`snapshot_policy`/QoS/`snapshot_autodelete`, rewrites the VM config (snapshot
sections included) and starts an ONTAP `volume move` to the target aggregate -
non-disruptive, with **ONTAP snapshots, FlexClone lineage and the namespace
identity preserved**. Nothing is copied.

ONTAP maps a namespace to one subsystem at most: with two subsystems, the
helper unmaps it from the source storage's and maps it to the target's, and
the nodes then see the disk through their connections to the target
storage's subsystem. The config is only rewritten once that is done. What
would stop the remap is refused before anything is changed, the disk left as
it was: a namespace mapped to any third subsystem (to be fixed on ONTAP
first), a target subsystem missing on ONTAP, or the disk in use on this
node. The unmap is only sent while the operation's time budget still covers
the map to the target's subsystem; otherwise that lock period ends with the
namespace mapped to the source's, and the next one does the remap (see
below). Should the map to the target's fail, the namespace is mapped back
to the source's; should that fail too, the warning says which subsystem, if
any, ONTAP then shows it mapped to. The kernel adds the namespace's device
through the new
subsystem only once the one through the old subsystem is gone: a node that
missed ONTAP's change notification has the old one rescanned away (by the
helper on its own node, by the disk's activation on the others, which then
does not hand it to a VM), through every controller of the old subsystem
(without native multipath, each path is a device of its own, and all of them
must go); a device under another subsystem that ONTAP still
maps the namespace to, a disk handed off by an earlier release, is used as
before.

Requirements and limits: the VM must be **stopped** and not locked (no
backup, migration, snapshot or clone of it under way: *"VM is locked
(backup)"*), and the target storage enabled and available on this node, as
for `qm disk move`; base images and linked clones are refused (they must
stay with their prefix family); the physical relocation needs
**cluster-scoped ONTAP credentials** (Mode A) - on an SVM-scoped storage
(Mode B) the helper performs the ownership handoff and warns that the data
stays on the source aggregate (`--no-relocate` makes that explicit).
Interrupted runs are safe to re-run: the helper resumes where it stopped. It
asks ONTAP where the volume is before it requests the volume move: a move to
the target's aggregate already under way (one an earlier run started) goes
on, a volume already on that aggregate stays, and the helper says so
instead of requesting another move. A move it finds paused, or waiting for
its cutover, may not finish by itself: the helper says that it waits on
ONTAP, and warns with the command that resumes it (`volume move resume`) or
that shows whether its cutover is to be triggered (`volume move show`, then
`volume move trigger-cutover`). When ONTAP does not say, the move is
requested as before, and a refusal names `volume move show` to check where
the data is. Once the handoff has started, Ctrl-C, a `kill` or a lost
terminal (an SSH session dropped) does not stop it: it goes on to the config
rewrite (its ONTAP side waits at most 60 s for its cluster lock and works
at most 60 s under it) and then says that it was interrupted; Ctrl-Z does
not suspend it either. A slow ONTAP does not stop it half-way either: when
the time one lock period gives the ONTAP side (38 s) runs out, the helper
says so (*"the handoff goes on with a time budget of its own (run 2 of
3)"*) and continues under a new lock, up to three times; on a lab where the
detach from the consistency group and the rename took 2 to 16 s, one
handoff in eight needed a second period. What a period could not send for
want of time is done by the next one, the join of the target's consistency
group and the snapshot schedule included. The helper does not go on beside
a request that ONTAP may still be carrying out, or whose result it may not
show yet (a job that outlived its wait, a reply that was lost): it then
fails, says so, and the same command run again finishes the handoff. The
helper writes its outcome to the node's journal (`journalctl -t
ontapnvme-move`), also when its terminal is gone, and the warnings before it
(a second lock period, a volume move not started). On the lab, on an idle
array, five handoffs in ten took a second period. A run killed outright
(`kill -9`, a node crash) can
stop half-way: the VM config then names the disk on the source storage
until the same command is run again, which is needed before the VM is
started; a run within about two minutes of the kill may first fail on that
cluster lock (*"got lock request timeout"*): just run it again. A run
suspended with `kill -STOP`, which cannot be refused either, can stop
half-way too: continued once its cluster lock's minute is up, it fails at
once, wherever it was; run it again as after a `kill -9`. A run that fails
once the FlexVol is renamed says so: the VM
config still names the disk on the source storage until the same command, run again once
the cause is fixed, finishes the handoff. One that fails between taking the
disk out of the VM's consistency group and the rename puts it back there,
or says that it is out of it until the command is run again. A rename ONTAP
may still carry out (its job not followed to the end, or its reply lost)
leaves the disk out of that group, with the storage's snapshot policy of its
own meanwhile, and a detach ONTAP may still carry out is said to be one: in
both cases running the command again finishes the handoff, whatever ONTAP
then did. A disk in the
VM's consistency group is only taken out of it with the time the lock still
has for that and the rename: when the lookups before them took more than
about 18 s of its 38 s (ONTAP answering in seconds per request), the run is
refused with nothing changed (see [Troubleshooting](#troubleshooting)).
The helper holds the VM's config lock from its checks to the config
rewrite: meanwhile, starting, migrating, snapshotting or backing up that
VM waits for it, then fails with *"can't lock file"*.

> [!WARNING]
> **A VM with disks spread across two storages does not get a single
> cross-storage atomic snapshot.** Each storage manages its own consistency group
> (`<prefix>pve_cg_vm_<vmid>`), so a snapshot is atomic *within* each storage's
> disks but the two CGs are not coordinated to the same instant. Because
> `aggregate` is fixed per storage (one storage places on exactly one aggregate),
> spanning a VM across two aggregates necessarily means two storages and two CGs.
> Keep all of a VM's disks on **one** storage if you need a single
> crash-consistent snapshot across them. (A shared parent CG spanning both
> storages - ONTAP nested consistency groups - could lift this; it is not
> implemented today.)

## How it works

### Disk allocation (`alloc_image`)

1. Checks the space (see
   [Capacity planning](#capacity-planning-thin-provisioning-and-snapshots))
   and creates a dedicated FlexVol volume: namespace * 1.05 / (1 - snapshot
   reserve %), at least 20 MiB
2. Creates an NVMe namespace inside the volume, at the requested size
   rounded up to 4 KiB and at least 4 MiB. A TPM state disk gets 4 MiB, as
   its logical volume does on LVM: a `.vma` restore accepts a target up to
   4 MiB larger than the archived disk, and swtpm, which cannot extend its
   store on a block device, can grow a TPM state that was restored from a
   few KiB. An EFI disk is the exception and keeps the size of its variables
   (128 KiB for `2m`, 528 KiB for `4m`): the EFI disk of a running VM is
   moved or cloned by a mirror, which wants a target of the size of its
   source, and only for a machine version of 10.0 or later does PVE give
   QEMU the size of the variables for a larger target. Existing larger
   EFI/TPM disks of earlier releases stay valid.
3. Maps the namespace to the configured NVMe subsystem
4. Adds the volume to the VM's consistency group (not RAM-state volumes,
   cloud-init drives and fleecing images, which stay out of it)
5. Makes the new namespace appear as `/dev/nvmeXnY` on the node: if ONTAP's
   change notification has not brought it up within a second, the node runs
   `nvme ns-rescan` on the storage's controllers (and connects portals
   without a path)

A failed allocation is rolled back on ONTAP; the error says when the clean-up
could not be verified. A disk that may already have joined the VM's
consistency group leaves it before its volume is deleted (a CG created for it
alone is deleted instead); a warning names the CG when that could not be done
or confirmed. A disk name of another VMID is refused (*"illegal name '...' -
should be 'vm-<vmid>-*'"*).

**The create mark.** Every volume the plugin creates carries a random mark
as its ONTAP comment, `pve-storage-ontap-nvmetcp create <16 hex digits>`:
new disks, EFI and TPM state disks, cloud-init drives, RAM-state volumes (a
snapshot with RAM, a suspend to disk), backup fleecing images, the target
disks of a restore, a full clone, a `qm disk move` or an import, and linked
clones.

- A creation uses the volume with its name only if the volume carries the
  mark, also when ONTAP reported the creation done: the volume could have
  been replaced since. When the plugin cannot tell whether ONTAP created
  the volume (ONTAP's reply was lost, or an SVM-scoped account could not
  follow the job), the rollback deletes it only if it carries the mark.
  Any other volume with that name, made by another storage with the same
  `storage_prefix` or recovered by hand, is left alone, and the error says
  what to check.
- ONTAP must show the comment it was sent. On ONTAP 9.18.1P5, by day on a
  calm array, a lab saw a new volume show its comment from the first read
  after the create, and a linked clone (a FlexClone), checked minutes
  later, carry a comment of its own, not the one of its base. A comment
  shown a read late costs a read and a 1 s pause before a linked clone's
  map: on a heavily loaded array, that can leave a clone without the time
  to finish (it fails, and its rollback removes it). Where
  ONTAP does not show the comment, or gives a linked clone the comment of
  its base, every disk creation or linked clone fails, and leaves its
  volume on ONTAP with a message that names it and says how to remove it.
  On another ONTAP release, check this first
  ([docs/TESTING.md](docs/TESTING.md), section 12).
- A rollback deletes a volume only when it knows it by its UUID or by the
  mark, and leaves any other one, with a warning. It lists the namespaces
  in the volume right before deleting it, and leaves alone a volume that
  holds another one. It takes the volume out of the VM's consistency group
  only when the member listed there has the UUID of the volume (or ONTAP
  lists it without one).
- If ONTAP refuses the comment, the volume is created without it. A
  creation whose outcome is then unknown fails without deleting anything,
  but one that ONTAP reports as done takes the volume of its name for its
  own (see [Known limitations](#known-limitations)).
- Leave the comment as it is while a disk is being created. It serves
  nothing afterwards; volumes made by 1.3-x have none.

### Disk resize

`qm resize` grows the FlexVol first, then the namespace, and never shrinks
either (a smaller size is refused; a FlexVol that autosize already grew and
the autosize ceiling are never lowered). The node then waits up to 15 s for
its device to show the new size, forcing `nvme ns-rescan` after 2 s. If a
running VM's device does not catch up, the resize fails with the recovery
steps (`qm rescan`, then restart the VM); ONTAP already holds the new size.
Other nodes rely on ONTAP's change notification.

### Snapshots

Snapshots are created at the ONTAP consistency group level for atomic multi-disk
consistency. If the CG is not available, the plugin falls back to per-volume
snapshots. All snapshot operations (create, rollback, delete) follow this
CG-first strategy.

This applies to **scheduled** snapshots too: the `snapshot_policy` is set on the
VM's consistency group, not on the individual FlexVols, so policy-driven
snapshots are atomic across all of the VM's disks (ONTAP fences I/O across the CG
during the snapshot). The member FlexVols therefore carry no schedule of their
own - they would otherwise be snapshotted twice. On ONTAP < 9.12.1 a disk that
cannot join the CG keeps a per-volume schedule as a fallback (still protected,
just not crash-consistent with its siblings). Changing `snapshot_policy` (or
`snapshot_autodelete`) later reconciles all of the storage's CGs and volumes
from the storage update hook (`pvesm set <storage> --snapshot_policy ...`).
That hook runs inside PVE's cluster-wide lock on `storage.cfg`, so it works
for at most 20 s there, waiting at most 5 s for a busy VM's lock, and only
changes the objects that differ; as each change must leave ONTAP its time to
answer within those 20 s, it starts changes only in their first few seconds.
On a large storage, what is left is finished in the background by
`pvestatd` on the node where the change was made, outside the lock: once a
minute it starts changes for up to 20 s (a run then takes at most about
36 s), and its journal says when it is done. It works only from a
configuration that already has the new value (`pvestatd` may have read
`storage.cfg` before the change was saved); if the value is not there after
5 minutes, the change was not saved, and the objects are brought back to the
configuration, with a warning. What the hook finished is checked by that
`pvestatd` too, once the change is saved, and again a minute later when
that check came within about 36 s of the change: a `pvestatd` run still
working from the value saved before (on this node or another) may have
turned objects back meanwhile. Such a run reads `storage.cfg` again before
each change and stops once the value saved there is another one, so that
only a change it was already sending can land after the first check. The
checks say nothing in the journal unless they changed an object. What is
left to `pvestatd` is kept in
`/run/ontapnvme/<storage>@reconcile-pending` on that node (empty or absent
when nothing is pending), which a reboot of the node drops. Running the same
`pvesm set` again also goes on, and finishes it after such a reboot. Each
run only looks at the objects ONTAP lists with
another setting, so it goes on where the last one stopped. A reconcile still
not done 30 minutes after the change is warned about hourly in `pvestatd`'s
journal. On storage API 12, PVE does not tell the update hook what an update
deletes: a `--delete snapshot_policy` (or `snapshot_autodelete`) is
reconciled by that `pvestatd` once the saved configuration shows it, and
`--snapshot_policy none` (`--snapshot_autodelete 0`) applies it at once.

RAM-state volumes (`qm snapshot --vmstate`, hibernation) and cloud-init
drives (which PVE never snapshots, and writes again at every VM start) stay
out of the consistency group and get no snapshot schedule, so no snapshot
reserve either unless `snapshot_reserve` is set: an explicit
`snapshot_reserve` applies to them too. Ones that earlier releases put in a
CG stay members.

**CG membership changes.** ONTAP documents that adding a volume to a
consistency group makes its older snapshots partial, and that removing one
(freeing a disk, reassigning it to another VM, moving it to another storage)
makes all of its snapshots invalid for a restore of the CG; the same-named
snapshot each CG snapshot leaves on every member volume stays valid. A
rollback therefore restores the CG only when its snapshot covers exactly the
current members. When it does not cover a RAM-state or cloud-init member, or
covers a volume that has left the CG since, or ONTAP marks it partial although
it covers every current member (a member joined the CG after it and has left
since), or when ONTAP refuses the CG restore, each disk is restored from its
own copy of the snapshot (the VM is stopped for a rollback), with a warning
that makes the task end with `WARNINGS` instead of `OK`; the CG's membership
is never changed by a rollback. A disk-by-disk restore
is refused before anything is restored when a disk has no copy of its own. A
regular disk added to the CG after the snapshot still makes the rollback
fail, as a CG restore would revert it to an unrelated state, and so does a
snapshot ONTAP marks partial without reporting the volumes it covers. Take
such a disk out of the CG first, and the other disks are then restored one
by one: delete it, reassign it to another VM (`qm disk move <vmid> <disk>
--target-vmid <other>`), or move it to another storage (`qm disk move` with
`--delete 1`, or `ontapnvme-move`). Detaching it from the VM is not enough:
an unused disk (`unusedN`) stays in the CG on ONTAP. Otherwise restore per
volume by hand on ONTAP (each disk's own `pve_snap_<name>`, with the VM
stopped). These refusals come when PVE checks whether the rollback is
possible, before it stops the VM; only ONTAP's answer to the CG restore
itself is known later.

**Rollback.** An ONTAP restore (CG or volume) deletes every snapshot newer
than the one it restores. The plugin therefore refuses, as PVE does on ZFS, a
rollback to a snapshot that is not the most recent PVE snapshot of the disk:
*"can't rollback, 'snap1' is not most recent snapshot on '<volid>' - an ONTAP
restore would delete the newer snapshot(s) snap2, snap3 (delete them
first)"*. A newer `pve_base`, and PVE snapshots taken in the same second or
of unknown age, block it too. Newer snapshots that PVE did not take -
`snapshot_policy` schedules, manual ONTAP snapshots - do not block the
rollback but **are deleted by it**, with a warning naming them: the task
then ends with `WARNINGS` instead of `OK`, in the GUI's task list too. A
multi-disk VM's consistency group is restored once per rollback.

**A slow restore.** ONTAP has the namespaces of what it restores offline
while it restores: a second on an idle array, most of a minute for the
consistency group of four small disks on a lab's array under its nightly
load. A restore that ONTAP accepted and has not finished when the time of
the VM's lock is up (58 s at most, the lookups before it included) is
followed after the lock, for ten minutes, and the task log says so: *"...
ONTAP has not finished the restore yet (job ...); waiting for it, for 600 s at
most"*. Up to 1.4-3 the rollback failed there, and PVE left the VM locked
for a restore that ONTAP completed a moment later. The rollback of each disk
then returns once ONTAP shows the disk's namespace online again (it looks
for two minutes, then says what it saw and returns all the same): a rollback
to a snapshot with RAM state starts the VM at once, and a VM started while
its namespaces are offline does not find its disks. The start that follows
in the same task finds each disk by what the rollback saw, without asking
ONTAP, up to five minutes after the last disk was rolled back. Stopping the
task (the GUI's Stop, Ctrl-C) ends the wait at once; ONTAP goes on with the
restore, and the VM stays locked for the rollback (see
[Troubleshooting](#troubleshooting)). An account that may not
read its jobs (`svm_scoped` without `/api/cluster/jobs`) cannot follow the
restore: see note (2) under [Least-privilege ONTAP
role](#least-privilege-ontap-role-recommended).

**Leftover snapshots.** `qm snapshot` refuses a name whose
`pve_snap_<name>` already exists on ONTAP without having been taken by that
operation (left over from a failed or forced delete, or made by hand): using
it would record an older state under the new name. Delete it on ONTAP, or
choose another name.

> [!IMPORTANT]
> **Atomic multi-disk snapshots require ONTAP 9.12.1+.** Adding a disk to an
> existing consistency group uses the CG-membership PATCH API introduced in
> ONTAP 9.12.1. On **9.10.1 to 9.12.0** only the VM's *first* disk joins the CG;
> each additional disk is then snapshotted per-volume. A `qm snapshot` without
> `--vmstate` of a running VM still captures one instant, as PVE holds the
> VM's I/O while all its disks are snapshotted; but `snapshot_policy`
> snapshots and `--vmstate` snapshots of a running VM are **not
> crash-consistent across its disks** (each disk is still individually
> consistent, just not coordinated to the same instant). Single-disk VMs are
> unaffected. On these earlier versions, freeing a disk can also leave its
> consistency group behind, since CG membership cannot be modified via REST.
> ONTAP's documentation also says that with NVMe, ONTAP 9.17.1 cannot modify
> a consistency group: where ONTAP refuses the change, disks behave as on
> 9.10.1 to 9.12.0.

> [!NOTE]
> How consistent a snapshot is depends on how it is taken:
>
> - `qm snapshot` of a running VM **without** `--vmstate`, with the QEMU guest
>   agent enabled in the VM options and running in the guest: PVE freezes the
>   guest's filesystems (`guest-fsfreeze-freeze`) before the plugin takes the
>   ONTAP snapshot and thaws them afterwards. The snapshot is
>   filesystem-consistent; on Windows, VSS-aware applications are quiesced
>   too. A failed freeze is only a warning in the task log, and
>   `freeze-fs=0` in the VM's `agent` option turns the freeze off.
> - Without a running agent, the snapshot is crash-consistent.
> - With `--vmstate`, PVE saves the RAM instead and does not freeze the guest.
> - ONTAP-scheduled `snapshot_policy` snapshots are crash-consistent only.
>
> The guest stays frozen for as long as the plugin's ONTAP calls for the
> snapshot take, so a slow ONTAP lengthens the guest's I/O pause. Backups use
> the same freeze mechanism and give no stronger guarantee.

### Backup fleecing

The storage can hold vzdump's fleecing images
(`vzdump <vmid> --fleecing enabled=1,storage=<this storage>`), named
`vm-<vmid>-fleece-<n>`, one per disk (EFI and TPM state disks excepted). They
stay out of the VM's consistency group, get no snapshot schedule, reserve or
autodelete, and are deleted for good after the backup (never parked in the
recovery queue; before ONTAP 9.12, whose REST API offers no way around it,
they wait there, empty, for the retention period). When a leftover of an
interrupted backup that vzdump did not record holds the name, the allocation
is refused with a hint: remove it with `pvesm free <storage>:<name>`.
Allocating them needs the ONTAP management API.

### Device resolution

When PVE needs a disk's device, the plugin looks the namespace UUID up on
ONTAP (at most 10 s) and finds the local device by it. Volume activation
always looks the name up again; `path()` reuses only what the same process
looked up less than a minute before (or a disk it just created), never what
a parent process did: a disk reassigned to another VM keeps its namespace,
and a new disk can take its old name.

1. **sysfs** - the `uuid`/`nguid` of each `/sys/class/block/nvme*n*` device,
   without running `nvme-cli`
2. **`nvme netapp ontapdevices`** - fallback, matched by UUID only

A device that is not visible yet (typical on a live-migration target) makes
the node connect the portals without a path, run `nvme ns-rescan` and wait
(1+2+4+8 s). Volume activation, which PVE runs before it uses a disk, fails
with the reason (namespace missing or offline on ONTAP, no path to the
subsystem, `nvme-cli`'s connect error). `path()` does not: PVE also calls it to
remove a volume and for `qm rescan`, which must work for such a disk, so it
warns and answers with a placeholder under `/dev/ontapnvme-unavailable/`, a
directory that never exists and that QEMU is never given. One exception: a VM
start asks `path()` for the VM's cloud-init drive before it activates
anything, and writes the drive to that answer. If the cloud-init volume is
missing on ONTAP (removed outside PVE), that start creates a new one but then
fails on the placeholder (`qemu-img dd`: *No such file or directory*);
nothing is written into `/dev`, and the next start works. `pvesm path` prints
the placeholder too, and exits 0: a script that uses its output for I/O
checks it first (`[ -b "$dev" ]`).

### NVMe/TCP paths and multipath

**Expected paths.** With `ontap_portal` unset, every enabled NVMe/TCP LIF of
the SVM is an expected path of every node (the LIF list is refreshed every
10 minutes); with `ontap_portal` set, it and `ontap_portal2` are
(`ontap_portal2` alone is ignored). Each
activation (every `pvestatd` poll, VM start, migration) compares them with the
node's paths to the storage's own subsystem, from sysfs, and reconnects only
the missing ones: each portal at most once a minute per node, after a 2 s TCP
check, and for at most 10 s per activation once a path is up. Missing paths
are reported hourly per node, with the reason per portal. If a node is not
meant to reach some LIFs (several VLANs), set `ontap_portal`/`ontap_portal2`
to the ones it uses.

**HA.** ONTAP does not move SAN LIFs on a takeover, so each node of the HA
pair needs NVMe/TCP LIFs of its own (see
[ONTAP prerequisites](#ontap-prerequisites)). With `ontap_portal` and
`ontap_portal2`, put them on different nodes of the pair.

**When every path is down.** The plugin passes no `--ctrl-loss-tmo` to
`nvme-cli` and never disconnects: what happens is decided by the kernel and by
nvme-cli's udev rule `71-nvmf-netapp.rules`, which sets `ctrl_loss_tmo` to
`-1` on ONTAP NVMe/TCP controllers (check that the node has it:
`cat /sys/class/nvme/nvme*/ctrl_loss_tmo` shows `off` for them).

- With it, the controllers keep reconnecting and the I/O stays queued until a
  path is back: VMs freeze rather than see errors, and resume by themselves.
  Meanwhile every process doing I/O to these namespaces waits (`D` state):
  QEMU, `qm stop`, and host LVM commands if LVM scans the namespaces (see
  [Host LVM](#host-lvm-and-the-guests-volume-groups)).
- Without it, the kernel deletes the controllers once it has made
  `ctrl_loss_tmo` / `reconnect_delay` attempts (60 with the defaults: 806 to
  809 s on a lab whose packets to the LIFs were dropped, each attempt waiting
  for its connect to time out), and the VMs get I/O errors; the plugin
  reconnects within about a minute once the portals answer, but a VM that saw
  I/O errors needs a restart (a stop and a start, on the lab).
- Do not lower `ctrl_loss_tmo` on running controllers: a deleted controller
  takes the namespace's device with it.
- The plugin says so: when no path of the subsystem has been `live` for a
  minute, pvestatd warns hourly, naming each path and its state, and a VM
  start or other activation warns that the disk's I/O waits (or fails, naming
  the paths, when the disk has no device).
- One LIF removed **for good** while the others are up: its path keeps
  reconnecting for ever. Remove that path only, on each node:
  `nvme list-subsys` shows the controller (`nvmeN`) of its address, then
  `nvme disconnect -d nvmeN`. Never `nvme disconnect -n` for this: it drops
  every path of the subsystem.
- After a **permanent** loss (the subsystem or all its LIFs are gone),
  `nvme disconnect -n <subsystem NQN>` on the node ends the reconnects and
  fails the queued I/O, which releases the waiting processes. It drops every
  path of that subsystem from the node: only for a subsystem no running VM of
  the node still uses.

### Live migration

Since the storage is shared (all nodes see the same NVMe/TCP namespaces), PVE
can live-migrate VMs without copying disk data:

```bash
qm migrate 100 target-node --online
```

**Requirements for live migration:**

1. The plugin must be installed on **all** cluster nodes (see
   [Installation](#installation))
2. All nodes must have NVMe/TCP connectivity to the ONTAP data LIFs
3. The VM must not have snapshots with `vmstate` on local storage - delete them
   first or move vmstate to shared storage

During migration, the target node's volume activation connects the portals
that have no path to the storage's subsystem yet - usually none, as every
node keeps its paths up (see
[NVMe/TCP paths and multipath](#nvmetcp-paths-and-multipath)). It uses
`nvme connect-all` through the portal's discovery controller (TCP 8009) or,
with TLS or a DH-HMAC-CHAP controller secret, `nvme connect` to the
subsystem's NQN (TCP 4420); the I/O connections use TCP 4420 either way. No
data is copied - only VM memory state is transferred between nodes.

> [!IMPORTANT]
> **`shared 1` must be present in the storage configuration** or PVE treats the
> disks as local and refuses `qm migrate --online` ("can't live migrate
> attached local disks"). Storages created with 1.3-1+ get `shared 1` written
> to `storage.cfg` automatically at `pvesm add` time; for storages created
> with older versions, verify and fix:
> ```bash
> grep -A5 'ontapnvme:' /etc/pve/storage.cfg   # should show: shared 1
> pvesm set <storeid> --shared 1               # if missing
> ```
> (The plugin-level `shared` default declared since 1.0-4 is not honoured by
> the migration volume scan on PVE 9.1 - only the explicit config entry is.)

### Management API outage

When the ONTAP management API does not answer, a node that still has a live
NVMe/TCP connection to the storage's subsystem keeps the storage usable for
VMs: running VMs go on, and VMs (cloud-init drives included) can start,
migrate in and be recovered by HA there. Their devices are then found from
what ONTAP reports in-band about each namespace, read with `nvme netapp
ontapdevices` (nvme-cli's NetApp plugin): the SVM, volume and subsystem must
match, and a single namespace. That command asks every NVMe namespace device
of the node and waits for one that does not answer (1.5 s for 31 devices on
a lab node, 10 to 16 s while ONTAP restored the volume of one of them): it
is stopped after 30 s, for each disk looked up this way (a command stuck in
the kernel can take longer to stop). An API that took the lookup and did not
answer within 10 s may only be slow: when the device is not found in-band
either, it is asked once more, for 30 s at most, before the start of the VM
fails. The storage
shows inactive with the
reason, and everything that needs ONTAP - creating, removing or resizing
disks, snapshots, fleecing - fails with *"cannot reach ONTAP API"* until it
answers again (the status can lag up to 30 s after it does). A node without a
live connection, e.g. one rebooted during the outage, cannot activate the
storage until the API is back.

## Known limitations

- **The disk tools of the GUI do not know this plugin's disks.** Up to
  Proxmox VE 9.2, Node > Disks lists the NVMe namespaces of the storages,
  one per VM disk, and offers to wipe or initialize them, or to build ZFS,
  LVM or a Ceph OSD on them. From 9.3, the SAN view (Datacenter > SAN,
  Node > SAN) lists them, can wipe them, and offers its guided shared LVM
  setup on them. The disk of a stopped VM can look unused there. Never use
  these tools on a namespace of an `ontapnvme` storage's subsystem (its NQN
  ends with `:subsystem.<subsystem>`), and do not define a Proxmox VE
  `nvmeof` storage on that subsystem: it would offer every disk of this
  plugin as one of its own volumes.
- **The NVMe over Fabrics panel of 9.3** (Node > SAN) lists this plugin's
  controllers without a storage, and can disconnect one, though not the
  last path of a namespace in use. The plugin connects it again at its next
  activation.
- **Destroying a VM while ONTAP's API is unreachable** removes the VM anyway
  (*"failed to get path and owner of volume ..."* or *"Could not remove disk
  ..."*, since qemu-server 9.1.19) and leaves its volumes on ONTAP. Once ONTAP
  answers, `pvesm list <storage> --vmid <vmid>` shows them, and `pvesm free`
  removes them.
- **No clone or copy from a snapshot.** A snapshot cannot be read: `qm clone
  --snapname` (full or linked) and the GUI's snapshot selector are refused
  (*"Full clone feature is not supported for a snapshot of ..."*). Clone the
  current state of a stopped VM, or roll back and clone. A **running VM with
  a TPM state disk** on this storage cannot be cloned at all (PVE needs a
  snapshot for its TPM state): stop it first.
- **Rollback only to the most recent PVE snapshot**, and an ONTAP restore
  deletes newer snapshots that PVE did not take (see
  [Snapshots](#snapshots)).
- **No containers.** Only VM disks (`images`) are supported: PVE answers
  *"storage does not support content type 'rootdir'"* and *"storage '<id>' does
  not support container directories"*.
- **No export/import.** `pvesm export`/`import` do not work, nor does
  anything that copies an offline volume to or from this storage: `qm
  remote-migrate` of a stopped VM or of TPM state and cloud-init drives
  (always copied offline), and `qm migrate --targetstorage` of offline
  volumes onto it. Migration within the cluster works, as the storage is
  shared.
- **Linked clones need the FlexClone license** (see
  [Requirements](#requirements)).
- **`svm_scoped` (Mode B):** capacity is the logical `svm_capacity`, not the
  aggregate's; `encryption 1` always requests NVE (an SVM account cannot see
  whether the aggregate is NAE-encrypted: leave `encryption` unset on NAE
  aggregates); `ontapnvme-move` hands disks over without relocating them;
  the aggregate must be assigned to the SVM and `mgmt_ip` must be the SVM
  management LIF; without `/api/cluster/jobs` in the role, an operation that
  outlives `return_timeout` is not followed, and a snapshot rollback whose
  restore does fails (see
  [Mode B](#mode-b--svm-scoped-role-set-svm_scoped-1)); the LIF HA warning
  needs the LIFs' home node, which the account may not see.
- **The storage cannot be added from the GUI** (`pvesm add` only).
- **No ASA r2 or AFX systems**: the plugin needs a FlexVol per disk (see
  [Requirements](#requirements)); `pvesm add` does not detect them, the
  first disk creation fails and says why.
- **nvme-cli 3** has not been run with the plugin. The TLS keys are loaded
  and revoked with `keyctl`; a TLS connect names its key with `--tls-key
  0x<serial>`, which nvme-cli 2.13 takes.
- **A storage without TLS or a DH-HMAC-CHAP controller secret connects the
  node to the SVM's other subsystems too**: it connects its portals with
  `nvme connect-all`, through the discovery controller, which offers the
  other subsystems of the SVM that have a host entry for this node, and
  nvme-cli connects them all. Another storage's TLS subsystem is connected
  so with TLS, but without naming its key: the kernel takes the key (see
  [NVMe in-band authentication & TLS](#nvme-in-band-authentication--tls-optional)).
  On a lab, after a node reboot, it took the right one, the only one there.
- **DH-HMAC-CHAP secrets are visible on `nvme-cli`'s command line** to
  local users while it runs (see [Security hardening](#security-hardening)).
- **Storages that share a `storage_prefix` on one SVM** are not supported
  (see [Multi-tier](#multi-tier--multi-aggregate-setup)). If you have some,
  run 1.4-8 or later on all of them: an earlier release could take the
  other storage's new volume for its own. Even then, a disk creation still
  goes by the name of the volume at a few points, where what another
  storage with the same prefix (of another cluster, or on an earlier
  release) or a person does within the same seconds is not seen:
  - the rollback of a failed disk creation can delete a namespace that the
    other storage put in the new volume: one that ONTAP does not list yet
    when the rollback looks, or one that looks like the operation's own
    while ONTAP's reply to the operation was lost;
  - once it has checked the mark of the new volume, the creation makes its
    namespace in the volume and adds the volume to the VM's consistency
    group by the name of the volume: a volume of that name put in its place
    within those one or two requests is used instead;
  - a rollback takes the volume out of the VM's consistency group by its
    name, once it has checked that the member listed there has the UUID of
    the volume. The VM's lock keeps out the operations of the same cluster
    meanwhile, not those of another cluster or a person.
- **Without the create mark, a disk creation trusts the name of the
  volume.** On an ONTAP that refuses the comment (see
  [Disk allocation](#disk-allocation-alloc_image)), a creation that ONTAP
  reports as done takes the volume of its name for its own, as 1.3-x did,
  and deletes it if a later step fails.
- **Disk creation needs ONTAP to show the create mark.** A lab checked it
  on ONTAP 9.18.1P5 only. Where ONTAP does not show the comment, or gives a
  linked clone the comment of its base, every disk creation or linked clone
  fails and leaves its volume on ONTAP. Check another ONTAP release first
  ([docs/TESTING.md](docs/TESTING.md), section 12).
- **On a slow array, a failed disk creation can leave its volume behind.**
  When ONTAP finishes creating a volume after the creation gave up, the
  rollback lists the namespaces in the volume before deleting it, so as not
  to delete another storage's namespace with it. If ONTAP takes more than
  about 4 s to answer that listing (the lab saw such slow reads at night,
  under load), a volume found in the last seconds of the rollback is left in
  place: the task log says *"rollback of volume '...' incomplete ..."*, and the
  hourly check for stranded objects reports the volume if it is empty, with
  the `pvesm free` command that removes it.
- **A linked clone may map a namespace made by hand in its new volume**,
  in place of its own, when ONTAP lists that namespace alone there before
  it lists the clone's.
- **The in-use check before deleting a disk is local**: it refuses while a
  process, mount, swap or device-mapper/md device of the deleting node uses
  it (through any of its devices: one per path with `nvme_core.multipath=N`),
  and cannot see a VM running, or a mount, on another node. Idle guest LVM
  volumes the host activated on it are taken down rather than refused.
- **A cloud-init volume removed outside PVE** makes the VM's next start fail
  once (in `qemu-img dd`): the start asks for the drive's path before it
  creates the volume again, and writes to that first answer. The start after
  it works (see [Device resolution](#device-resolution)).
- **Snapshots across two storages** are not coordinated (see the warning under
  [Moving disks](#moving-disks-between-ontapnvme-storages-without-copying)).
- **RAM-state names:** ONTAP volume names cannot contain `-`, so snapshot
  names that differ only in `-` and `_` cannot both keep RAM state. The
  storage's content list shows the state volume of such a snapshot, or of a
  suspend to disk, with `_` where its name has `-`:
  `vm-100-state-suspend_2026_11_16` for the
  `vm-100-state-suspend-2026-11-16` of the VM's configuration. Both name the
  same volume, and either frees it.
- **Snapshot names that differ only in case**, such as `before` and
  `Before`, may be taken for each other if ONTAP matches names regardless
  of case, which has not been checked: unlike volume and namespace lookups,
  snapshot lookups are not exact-name lookups.
- **A template made from a linked clone** still depends on the original
  template on ONTAP, which PVE does not see: deleting the original template
  is then refused by ONTAP (the error names the clone).

## Operations

### ONTAP upgrades (NDU)

**Before**

1. Where possible, test the account and its role on the target release first
   (a lab or test SVM): this is the only step that catches a role change
   before production depends on it.
2. Save `security login rest-role show` and `security login role show` of
   the role (see [Verify the role](#verify-the-role-and-fall-back)).
3. Check `mgmt_ip`: the cluster management LIF (Mode A) or an SVM management
   LIF that fails over to the partner (Mode B), never a node management LIF.
4. On every PVE node, check that `nvme list-subsys` shows `live` paths to
   LIFs on **both** nodes of the HA pair, and that the journal has no
   missing-path, LIF-HA or multipath warning of the plugin
   (`journalctl -u pvestatd | grep "storage '<id>'"`).

**During**

- Running VMs are not affected by a takeover as long as the partner's LIFs
  carry their paths. The storage can show inactive while the management LIF
  moves; VMs can still start on connected nodes (see
  [Management API outage](#management-api-outage)).
- Avoid creating disks, snapshots, migrations and backups with fleecing on
  this storage while a node is taken over.
- Do not disconnect NVMe paths and do not disable the storage.
- **After each giveback, before taking over the partner**, check on every PVE
  node that the paths to the returned node's LIFs are `live` again
  (`nvme list-subsys`). The kernel reconnects them, and the plugin reconnects
  lost ones within about a minute.

**After**

1. `pvesm status` on each node, and check `journalctl -u pvestatd`. A refused
   request names its method, path and ONTAP's error code.
2. Smoke-test the write privileges on one node, with a VMID that is not in
   use (with `force_delete 0`, the freed volumes wait in the recovery queue):

   ```bash
   pvesm set myontap --debug 3
   pvesm alloc myontap 9999 vm-9999-disk-0 1G
   pvesm free myontap:vm-9999-disk-0
   qm create 9999 --scsihw virtio-scsi-single --scsi0 myontap:1 --scsi1 myontap:1
   qm resize 9999 scsi0 +1G
   qm snapshot 9999 smoke1
   qm snapshot 9999 smoke2
   qm rollback 9999 smoke2
   qm delsnapshot 9999 smoke2
   qm delsnapshot 9999 smoke1
   qm destroy 9999 --purge
   pvesm set myontap --debug 0
   ```

3. Diff the role output against the saved one.

**On `401`/`403` after the upgrade:** the error names the request
(*"ONTAP API error (403) on GET /api/... at https://...: <ONTAP's message> (code
...)"*). Add
the path to the role, or use the
[temporary fallback](#verify-the-role-and-fall-back) while the role is being
fixed, then re-run the smoke test.

### Removing a storage or excluding a node

The plugin never undoes a node's NVMe state: deactivating or removing a
storage leaves the node's NVMe/TCP connections, its host entry on the ONTAP
subsystem and the subsystem itself in place. To clean up:

1. **Change the configuration first** - `pvesm remove <storage>`, or
   `pvesm set <storage> --nodes ...` - or the next activation reconnects.
   Migrate or stop the node's VMs on the storage before narrowing `nodes`:
   PVE does not check. `pvesm remove` refuses while disks remain on ONTAP, and when
   ONTAP answers but refuses the listing, fails it, or does not finish it in
   time (fix the account, retry, or follow the error's manual steps); when no
   connection to ONTAP's management API can be opened, twice a second apart,
   it goes ahead with a warning.
2. **On each node to clean, check that it is safe:** no VM running there uses
   the storage; no other storage in `/etc/pve/storage.cfg` uses the same
   `subsystem` (`grep -A12 'ontapnvme:' /etc/pve/storage.cfg`); nothing else on
   the host uses it (`nvme list-subsys`, `nvme list`).
3. `nvme disconnect -n <subsystem NQN>` - every path of that subsystem, and
   nothing else.
4. Then, on ONTAP: `vserver nvme subsystem host remove -vserver <svm>
   -subsystem <subsystem> -host-nqn <the node's /etc/nvme/hostnqn>`. After the
   disconnect, not before: a removed entry makes the kernel's reconnects fail
   until they give up.
5. After `pvesm remove`, delete the subsystem on ONTAP (`vserver nvme
   subsystem delete`) if nothing else uses it and it has no namespaces left -
   the plugin may have created it.
6. Optionally remove the TLS PSK from the `.nvme` keyring, and the storage's
   files under `/run/ontapnvme` (`rm -f /run/ontapnvme/<storage>
   /run/ontapnvme/<storage>@*`; `pvesm remove` does that on the node it runs
   on). A reboot clears them, as it clears all of this host state.

A node added back later is registered again automatically.

> [!CAUTION]
> **Never run `nvme disconnect-all` on a PVE node.** It removes every
> NVMe-oF controller of the host - every storage's, every array's - and the
> running VMs on it lose their disks. Disconnect one subsystem NQN at a time.

## Troubleshooting

### Common errors

| Symptom (PVE / ONTAP error) | Cause | Fix |
|---|---|---|
| `Aggregate not found` on disk create (Mode B) | aggregate not delegated to the SVM | `vserver add-aggregates -vserver <svm> -aggregates <aggr>` (`vserver modify -aggr-list` replaces the list: name every aggregate the SVM keeps) |
| `ONTAP API error (403) on <method> /api/<path> at https://...: not authorized for that command (code 6); '<user>' was authenticated, but its role does not allow ...` (ONTAP 9.18.1 answers `403`; a `401` with that code is read the same way) | the role does not allow that request: the error names its method and path, and the role path of the tables above that covers it, with its access | add that path to the role as the error says (see [Verify the role](#verify-the-role-and-fall-back)); re-test roles after ONTAP upgrades |
| `ONTAP API error (401)` without an ONTAP error code, or with *User is not authorized.*, on every request | wrong or rotated password, locked account, or (Mode B) an SVM-scoped user authenticating via the cluster LIF | `pvesm set <id> --password`; check `security login show` for a lock; point `mgmt_ip` at the SVM's management LIF |
| `only root@pam can change the ONTAP account (username) of storage '...'` | a user other than `root@pam`, or an API token, changed `username` | make the change as `root@pam` (see [Rotating the ONTAP password or switching accounts](#rotating-the-ontap-password-or-switching-accounts)) |
| `mgmt_ip: the last label of host name '...' ('...') does not start with a letter` (`pvesm add`/`set`), or `ONTAP API error (400) ... non-JSON reply ...; ONTAP's web server rejects a host name whose last label ('...') does not start with a letter` | `mgmt_ip` is a host name like `svm1.25lab` | use the LIF's IP address, or a name whose top-level label starts with a letter |
| `ONTAP API error (3xx) ... redirect to '...' refused` | `mgmt_ip` points at something that redirects (proxy, portal) | point `mgmt_ip` directly at the cluster or SVM management LIF |
| `cannot remove storage '<id>': ONTAP answered but refused the volume listing ...` | `pvesm remove` while the account is refused (password, role, LIF) | fix the account and retry, or remove the storage by hand as the error says |
| `cannot remove storage '<id>': ONTAP answered the volume listing with a server error, or as too busy ...` | `pvesm remove` while ONTAP's management API fails (5xx: takeover or giveback, overloaded management gateway) or turns requests away (429) | retry once ONTAP answers normally, or remove the storage by hand as the error says |
| `cannot remove storage '<id>': ONTAP did not finish the volume listing in time ...` | `pvesm remove` while ONTAP answers too slowly, or takes the connection and does not answer: the listing runs under PVE's lock on `storage.cfg` and gets 40 s | retry when ONTAP answers faster, or remove the storage by hand as the error says |
| `Parameter verification failed. (400) storage: No such storage.` / `unsupported type 'ontapnvme'` | the plugin is not installed (or not loaded) on that node | install the package there (see [Installation](#installation)) |
| `duplicate property '<name>' at .../PVE/SectionConfig.pm` | another storage plugin defines a property of this one with another type | see [Coexistence](#coexistence-with-other-storage-plugins) |
| storage inactive on every node during a controller takeover, running VMs fine | `mgmt_ip` is a node management LIF | use the cluster (Mode A) or SVM (Mode B) management LIF |
| `the ONTAP management API at ... did not answer: free space unknown ...` | management API down or unreachable | VMs keep running and can start on connected nodes; fix the API access |
| `cannot reach ONTAP API at https://... on ...: ... timeout`, slow `pvesm status` | ONTAP management overloaded, often after an ONTAP update | time a REST request from the node; `debug 3` shows each request's duration |
| `ONTAP API error (429) ... ONTAP takes no more requests for now ...` | ONTAP turned requests away because it had too many at once; the plugin had already sent it again twice (unless the call was time-bounded) | retry; run fewer operations against ONTAP at once, or check its web service limits (`system services web show`) |
| connection refused / timeout on port 443 | mgmt LIF without `management-https`, or wrong subnet/VLAN | enable the service; check the LIF's subnet/VLAN |
| `certificate verify failed` | `verify_ssl 1` (default) with a self-signed cert | install a trusted CA cert, or set `verify_ssl 0` (lab only) |
| `subsystem '<name>' not found` | insufficient NVMe privileges (Mode B role) | grant `/api/protocols/nvme/subsystems` = `all` |
| `NVMe device for namespace ... not visible: this node has no path to subsystem ...` | no NVMe/TCP path from this node; the error carries nvme-cli's message | check the data network (TCP 8009 and 4420), the node's host entry and the DH-HMAC-CHAP/TLS settings |
| `namespace '...' is no longer mapped to subsystem '...' on ONTAP, but this node still shows it as /dev/nvme... through that subsystem ...`, or a `this node still shows namespace '...'` warning from `ontapnvme-move` | after a handoff to a storage with another subsystem, the node missed ONTAP's change notification and keeps the old device; the kernel adds the namespace's device through the new subsystem only once that one is gone | run the `nvme ns-rescan /dev/nvme<N>` commands the message names on that node, then start the VM again (activation then finds the device) |
| hourly `N of M NVMe/TCP portals have no path ...` | LIFs this node cannot reach, or down | fix the network, or set `ontap_portal`/`ontap_portal2` to the LIFs the node uses |
| hourly `no NVMe/TCP path to subsystem '...' is live on this node, for ...s or more: nvmeN (..., connecting) ...`, or `volume '...': no NVMe/TCP path ... is live on this node ...` when a VM starts | every path of the node is down while the kernel reconnects them (data network, LIFs down, a takeover without LIFs on the partner); the disks' I/O waits | fix the network or the LIFs: I/O resumes by itself. For a LIF removed for good, remove its path only (see [When every path is down](#nvmetcp-paths-and-multipath)) |
| hourly `... are homed on node '...'` / `single NVMe/TCP LIF` | no LIF on the HA partner: a takeover cuts every path | create NVMe/TCP LIFs on both nodes of the HA pair |
| hourly `native NVMe multipath is off on this node` | `nvme_core.multipath=N` | see [Native NVMe multipath](#native-nvme-multipath) |
| hourly `the host entry of this node ... lacks the ...` | DH-HMAC-CHAP or TLS was configured after the node's host entry was added (a changed secret value is not detected) | [apply it per node](#rotating-an-nvme-secret-or-the-tls-psk) |
| VM start fails in `qemu-img dd` on `/dev/ontapnvme-unavailable/<storeid>/...vm_<vmid>_cloudinit`: *No such file or directory* | the VM's cloud-init volume was missing on ONTAP (removed outside PVE): the start created a new one, but had asked for its path before | start the VM again (see [Device resolution](#device-resolution)) |
| `can't rollback, '...' is not most recent snapshot on '...'` | newer PVE snapshots exist, which the ONTAP restore would delete | delete the newer snapshots first (see [Snapshots](#snapshots)) |
| `can't rollback, CG snapshot '...' does not cover current member volume(s) ...` | a disk joined the VM's consistency group after the snapshot: a CG restore would revert it to an unrelated state | delete that disk, reassign it to another VM, or move it to another storage deleting the source: each takes it out of the CG, and the other disks are then restored one by one (detaching it is not enough, an unused disk stays in the CG); or restore per volume on ONTAP (see [Snapshots](#snapshots)) |
| `can't rollback, CG snapshot '...' cannot be restored as a whole (...), and member volume(s) ... have no copy of their own ...` | the snapshot is to be restored disk by disk, and the named disks' own copy of it is gone on ONTAP | nothing was restored: roll back to another snapshot, or restore per volume on ONTAP |
| `Full clone feature is not supported for a snapshot of ...` | clone from a snapshot | see [Known limitations](#known-limitations) |
| `snapshot '...': ONTAP already has a snapshot 'pve_snap_...' ... that this snapshot operation did not take` | a leftover of a failed or forced delete | delete it on ONTAP, or use another name |
| snapshot or template delete fails: `FlexClone volume(s) ... depend on ...` | a linked clone (or an ONTAP clone) uses that snapshot or volume | delete the clones, or split them (`volume clone split start`) |
| disk delete fails: `... (volume left offline: bring it back online ...)`, or `... is left offline ...` | the delete took the FlexVol offline, then could neither delete it nor bring it back online (ONTAP slow or refusing); when ONTAP no longer knows the volume, the error says so instead (`ONTAP no longer knows the volume: the delete most likely took effect`) | `volume online -vserver <svm> -volume <volume>` on ONTAP, or retry the delete; until then the disk's namespace is offline, and the hourly check for stranded objects skips the volume |
| template delete fails: `... a clone deleted without force waits in the volume recovery queue ...` | deleted linked clones are parked in the ONTAP volume recovery queue (default `force_delete 0`) and pin their base image | wait for queue expiry, have the ONTAP admin run `volume recovery-queue purge`, or set `force_delete 1` (ONTAP 9.12 or later) |
| `volume '...' is in use on this node: ...` on a disk delete | the disk is open (a VM running on this node; an LVM command that only scans, such as `vgs`, does not count), mounted, used as swap, or held by device-mapper on the node that deletes it: a guest LVM volume the host activated and that is in use or could not be taken down (idle ones are taken down by the delete), dm-multipath, md | shut the VM down or detach the disk, unmount it, deactivate the VG (see [Host LVM](#host-lvm-and-the-guests-volume-groups)), then retry. Only the deleting node is checked: make sure no VM on another node uses the disk |
| `storage '...' already has storage_prefix '...' on SVM '...'` / `illegal name '...'` | prefix shared on the SVM / disk name of another VMID | choose another prefix / name |
| `unable to parse ONTAP NVMe volume name '...'` on a VM start, a `qm set` or a disk delete | the VM's configuration names a volume of this storage that PVE would not make, such as a VM state volume with characters other than letters, digits, `_` and `-` (refused since 1.4-8, see the Security section of the 1.4-8 entry in the CHANGELOG) | remove that line from the VM's configuration file (`/etc/pve/nodes/<node>/qemu-server/<vmid>.conf`), and find out who added it |
| hourly `aggregate '...' is ...% full` / `...% of its svm_capacity (... GiB) is used` | the aggregate (Mode A) or the `svm_capacity` budget (Mode B) is filling up | free or add space (see [Capacity planning](#capacity-planning-thin-provisioning-and-snapshots)) |
| `ONTAP job ... timed out: still '...' after waiting ...s`, or `ONTAP job ... could not be followed (...)` | ONTAP had not finished the operation when the plugin stopped waiting, or the plugin could not read the job's progress (ONTAP refused or did not answer the poll, or no time was left for it); a poll refused with HTTP 401 or 403 (`... the account's role needs /api/cluster/jobs (readonly) to follow a job ...`) usually means the role lacks that path | check on ONTAP whether it completed before retrying it; for a 401 or 403, add `/api/cluster/jobs` (`readonly`) to the role (see [Least-privilege ONTAP role](#least-privilege-ontap-role-recommended)), or every operation that outlives `return_timeout` fails the same way |
| rollback fails: `ONTAP job ... timed out: still 'running' after waiting ...s; ONTAP may still complete it` | the restore was not over ten minutes after the time of the VM's lock was up (up to 1.4-3: when that time was up, 58 s at most after the lock was taken) | the VM stays stopped, locked `rollback`: wait until the job has finished on ONTAP (`job show -id <uuid>` as cluster admin, or `GET /api/cluster/jobs/<uuid>`), then `qm unlock <vmid>` and roll back again |
| a VM start (also the one that ends a rollback to a snapshot with RAM state) fails: `the ONTAP management API does not answer, and volume '...' cannot be found on this node without it: 'nvme netapp ontapdevices' gave no answer within 30 s ...` | the API did not answer the lookup of the disk, and the in-band command waited for a namespace device that does not answer: ONTAP is restoring a volume mapped to this node, or is under a load that slows both down | in a moment: after a rollback to a snapshot with RAM state, `qm rollback <vmid> <snapshot>` again (the disks are restored and the VM is not locked, but `qm start` would boot it cold: the configuration no longer names the RAM state); otherwise `qm start <vmid>`. Up to 1.4-3 this read *"'nvme netapp ontapdevices' failed (nvme-cli's NetApp plugin is needed)"*, whatever the command had failed with |
| ... `'nvme netapp ontapdevices' found no ONTAP namespace device that answers on this node (it printed nothing: No ontapdevices detected)` | nvme-cli found no ONTAP namespace device, or none that answered its Identify (the node is connected to the storage's subsystem: without that, the message says so instead): the only ONTAP namespaces it sees are being restored, or do not answer | as above; if it lasts, check the node's paths and namespaces (`nvme list-subsys`, `nvme list`) |
| a task stopped by hand (the GUI's Stop, Ctrl-C) ends with `received interrupt` (`interrupted by signal` for a clone, a disk move, a backup, a restore or a migration); a rollback after *"stopped while ONTAP job ... was not over: ONTAP goes on with it"*, or with `cannot reach ONTAP API ... on PATCH ...: received interrupt (the request may still have reached ONTAP ...)` when it was stopped while it sent the restore | the task was stopped; ONTAP goes on with a restore it had accepted. A new disk or linked clone stopped once its volume exists on ONTAP is taken out of the VM's consistency group and deleted, as for any failed creation (the GUI's Stop kills the task 5 s later: on a slow ONTAP, the delete may not be over by then; at a terminal, each Ctrl-C is another abort, never a kill, and the cleanup tries a step again after one); one stopped while ONTAP creates the volume can leave it, empty; a resize stopped while the node waits for the new size leaves ONTAP with the new size and PVE with the old one | a rollback leaves the VM stopped and locked `rollback`, its disks restored, being restored, or (restore request cut short) perhaps not restored: wait until the job has finished on ONTAP (`job show -id <uuid>`, or the restore jobs of the VM's volumes or CG when no job is named), then `qm unlock <vmid>` and roll back again; not `qm start`, which would boot the disks without the snapshot's configuration and RAM state. A disk creation: check that ONTAP has no volume of it left that `pvesm list` does not show (`volume show -vserver <svm> -volume <prefix>vm_<vmid>_disk_*`). A resize: `qm rescan --vmid <vmid>` records the size ONTAP has |
| ... `'nvme netapp ontapdevices' failed (<reason>): nvme-cli's NetApp plugin is needed` | the in-band command failed otherwise: its exit code and the last line it wrote to stderr, or output that is not what the NetApp plugin of nvme-cli prints | run `nvme netapp ontapdevices -o json` on the node; install an nvme-cli that has the NetApp plugin |
| rollback fails: `ONTAP job ... outlived return_timeout and this SVM-scoped account may not read it ...` | `svm_scoped`: the restore took longer than ONTAP was asked to wait, and the role cannot read `/api/cluster/jobs` | the VM stays stopped, locked `rollback`: wait until the restore has finished on ONTAP (`job show` as cluster admin), then `qm unlock <vmid>` and roll back again. Add `/api/cluster/jobs` (`readonly`) to the role ([Mode B](#mode-b--svm-scoped-role-set-svm_scoped-1)) so that the next slow restore is followed |
| disk creation or linked clone fails: `... ONTAP time budget exhausted, ... not sent` (or `got lock request timeout`), or `ONTAP job ... (POST /api/storage/volumes/...) timed out: still 'running' ...`; also a snapshot with RAM state or a suspend to disk, which allocate a state volume: `failed to create namespace ...: ONTAP time budget exhausted, POST /api/storage/namespaces not sent` | ONTAP answered too slowly for the 38 s an allocation has under PVE's storage lock (a lab's array under its nightly load took 22 to 45 s to create the FlexVol alone, a second otherwise), or the VM's lock was held too long by another operation, for the disk to join the VM's consistency group in time | the new volume is rolled back; one whose create ONTAP had not finished is followed for the rollback's time and deleted once ONTAP shows it (the error then ends `(ONTAP made the volume after all; it is deleted)`), and a warning names any that ONTAP may still make, with the `pvesm free` that removes it, or a volume of that name not shown to be the create's, left alone. A VM created with several disks has the disks made before deleted by PVE, which can fail in turn on such an array (`failed to delete volume ...`): `pvesm free` what `pvesm list` still shows of it. Then retry, or create the disks while the array is less loaded |
| disk creation fails: `cannot confirm volume '...' after creating it: volume '...' on ONTAP is not shown to be the one this create asked for (...)`; linked clone: `... is not taken for the clone: ...` | the new volume does not show the mark of this creation: ONTAP did not show the comment in time, or showed another (a linked clone with the comment of its base), or another volume took the name meanwhile | the message says whether the volume was deleted or left, and how to tell it and remove it (`pvesm free`). If every creation fails so, check the create mark on your ONTAP release ([docs/TESTING.md](docs/TESTING.md), section 12) and report it |
| failed disk creation or linked clone warns `CG ... lists a volume '...' that is not the one this rollback is for ...: left in the group` | another volume took the name of the new disk and was put in the VM's consistency group while the operation ran (another storage with the same prefix, or a person) | check on ONTAP whose volume it is (see [Known limitations](#known-limitations)) |
| failed disk creation or linked clone warns `CG ... may keep listing volume '...', which this rollback deletes ...` | the new disk may have joined the VM's consistency group before the operation failed, and its rollback could not take it out (ONTAP refused, did not answer, or did not show it as a member yet) | check the CG's members on ONTAP (`GET /api/application/consistency-groups?name=<cg>&fields=volumes`) and remove the volume from it: while the CG lists it, rollbacks of the VM's disks to earlier CG snapshots are refused (`... does not cover current member volume(s) ...`) |
| `ontapnvme-move` fails: `ONTAP time budget exhausted: not enough time left to take '...' out of its consistency group and rename it: ONTAP answered the lookups before too slowly ...` | the disk is in its VM's consistency group, and in each of the handoff's three lock periods the lookups it makes under the VM's lock took more than about 18 s of its 38 s (ONTAP management answering in seconds per request) | nothing was changed: run it again when ONTAP answers faster, or first take the volume out of the CG on ONTAP (`PATCH /api/application/consistency-groups/<uuid>` with `{"volumes":[{"name":"<volume>","provisioning_options":{"action":"remove"}}]}`), which the handoff otherwise does |
| `ontapnvme-move` fails with `... ONTAP has already renamed '...' to '...' ...`, with or without `The handoff does not go on by itself: ...` | the handoff stopped once the volume had its new name: its lock periods ran out of time, something past the rename failed, or a period ran out of time while ONTAP could still be working on the target's consistency group (a job that outlived its wait, a group not listed yet), which the next one would have asked for again | the VM's configuration still names the disk on the source storage, so the VM does not start: fix what the first lines of the error name, if anything, then run the same `ontapnvme-move` again (after a minute when the last line is there), which finishes the handoff |
| rollback fails: `ONTAP time budget exhausted, PATCH ... not sent: ONTAP would have ...s to finish it ...` | `svm_scoped`: the lookups before the restore left too little time under the VM's lock (slow ONTAP management). The restore is sent only while ONTAP still has 15 s to finish it, even when the role can read `/api/cluster/jobs`: about 28 s at most after the VM's lock is taken (its time ends after 58 s, and the management gateway gets 15 s to answer) | nothing was restored: `qm unlock <vmid>` and roll back again |

### Recovering a deleted disk

With `force_delete 0` (the default), a deleted disk's FlexVol waits in ONTAP's
volume recovery queue for the SVM's retention period, **with the disk's
namespace inside** (unmapped, and still using its space). The ONTAP admin can
bring it back (advanced privilege; check the commands against your ONTAP
release):

```
volume recovery-queue show -vserver <svm>
volume recovery-queue recover -vserver <svm> -volume <volume>_<id>
volume rename -vserver <svm> -volume <volume>_<id> -newname <volume>
volume online -vserver <svm> -volume <volume>
vserver nvme subsystem map add -vserver <svm> -subsystem <subsystem> -path /vol/<volume>/<namespace>
```

`qm rescan --vmid <vmid>` then lists the disk as an unused disk of its VM.
`volume recovery-queue recover` warns that bringing a recovered volume online
may lower the performance of every volume of its aggregate for a while: on
an aggregate shared with other workloads, choose the moment. The disk comes
back outside the VM's consistency group (`<prefix>pve_cg_vm_<vmid>`), which
for the only disk of a VM is gone, deleted with it: until the disk has
rejoined that group on ONTAP, a snapshot of the VM takes it by itself, not
together with the VM's other disks. Should ONTAP refuse
to delete a volume that still holds a namespace, the plugin deletes the
namespace first and warns that the volume in the queue is empty. It only
takes ONTAP's own message for such a refusal (one that speaks of a namespace
or a LUN), and not while the failed delete left the volume offline. Names
never count, neither the host and SVM in the plugin's error nor the names
ONTAP quotes in its own message (the volume, the SVM): a delete refused for
another reason on an SVM named `svm-lun` is not taken for one. With
`force_delete 1`, and for backup fleecing images, disks are deleted for good
on ONTAP 9.12 or later. NetApp's REST reference introduces that way around
the queue with 9.12: on an earlier ONTAP they wait there too, and the plugin
warns once per process.

### Debug logging

Enable debug output (`warn` lines prefixed `ontapnvme ::`):

```bash
# basic (level 1): main operations (alloc, free, snapshot, resize)
pvesm set myontap --debug 1

# verbose (level 2): path resolution, device lookups, sizes
pvesm set myontap --debug 2

# level 3: also one line per ONTAP REST request - method, /api path,
# endpoint, HTTP status or transport error, duration, new or reused
# connection (never a query string, header or body)
pvesm set myontap --debug 3

# disable
pvesm set myontap --debug 0
```

The lines go where the work runs: the output of a `pvesm` or `qm` command run
from a shell, the task log of an operation, the journal of `pvedaemon` for
GUI/API calls and of `pvestatd` for the status polls and the periodic checks:

```bash
journalctl -u pvedaemon -u pvestatd -f | grep 'ontapnvme ::'
```

Level 3 logs a few lines per storage and poll on every node: switch it off
once done.

### Reporting a bug

See [CONTRIBUTING.md](CONTRIBUTING.md#reporting-issues) for what to include:
the ONTAP version (and the one before a recent upgrade), the storage's
`storage.cfg` section, what `mgmt_ip` points at, the account's role, and the
journal with `debug 3`.

### TRIM / discard and SSD emulation

Namespaces are thin: ONTAP allocates a block when it is written and frees it
when the node deallocates it. ONTAP does that for NVMe from 9.16.1 on (*space
deallocation*, on by default); with an earlier release the node's device
announces no discard and nothing is given back. For the guest's deletions to
reach ONTAP, enable `discard=on` on each VM disk (and `ssd=1` where it
applies):

```bash
# CLI
qm set 100 --scsi0 myontap:vm-100-disk-0,ssd=1,discard=on
```

In the PVE web GUI: edit the disk and check **Discard**, and **SSD
emulation** among its advanced options. Either change waits for the VM's next
stop and start.

> [!IMPORTANT]
> Without `discard=on`, deleted data inside the guest will not be reclaimed
> on ONTAP. This is the standard PVE behavior - the same setting is required
> for RBD, LVM-thin, and ZFS-thin storage.

> [!NOTE]
> `ssd=1` only applies to SCSI, IDE, and SATA controllers. VirtIO-blk
> does not expose SSD rotation hints. `discard=on` applies to all
> controller types.

The TRIM flow:

```
Guest TRIM -> virtio-blk / virtio-scsi -> QEMU block nodes (discard=unmap) -> /dev/nvmeXnY -> NVMe Deallocate -> ONTAP
```

PVE sets `discard=unmap` and `detect-zeroes=unmap` on the disk's block nodes
(not on the virtual device) from `discard=on`. What a lab run measured, on
ONTAP 9.18.1P5 (FAS2820, volume efficiency disabled) with Proxmox VE 9.2:

- **`fstrim` gives the space back at once, but not all of it: from all to
  half, depending on where the free space lies.** ONTAP deallocates in units
  of 510 blocks of 4 KiB (2088960 bytes) counted from the namespace's first
  block, although the namespace announces a granularity of one block (`npdg`
  and `npda` 0). A deallocated range inside one unit is freed to the block;
  one that straddles two units is freed only for its larger part (the first,
  when equal), the other part keeping its blocks and their data. Linux sends
  a discard as requests of at most 510 blocks (the namespace's `dmrsl`) from
  the start of each free extent, so every request that crosses a unit
  boundary leaves its shorter side allocated. On the lab, 5 % of a deleted
  4 GiB file stayed, with virtio-blk and with virtio-scsi, and 29 % of 100 GiB
  deleted on a 200 GiB XFS disk, whose allocation groups each lie a few
  blocks further off the units: that remainder was predicted to the block
  before the `fstrim` ran. Nothing more goes later, whatever the wait (an
  hour was measured), and a second `fstrim` sends the same requests and
  frees nothing more; requests shifted by 1 MiB, sent outside PVE, freed
  nearly all of the rest. Worth raising with NetApp. Blocks a snapshot holds
  stay in the volume until the snapshot is deleted.
- **Zeros written by the guest are stored as data.** ONTAP does not announce
  NVMe Write Zeroes (`write_zeroes_max_bytes` is 0 on the node), so what QEMU
  detects as zeros reaches it as ordinary writes: 2 GiB of zeros took 1.9 GiB
  of the namespace. Only a discard frees space.
- **A disk moved while its VM runs arrives fully allocated, and its discards
  stop.** `qm disk move` of a running VM onto the storage writes every block,
  zeros included: an almost empty 8 GiB disk used 8 GiB of its namespace. And
  until the VM has been stopped and started, the guest's discards no longer
  reach ONTAP: qemu-server (seen with 9.2.11) leaves a `zeroinit` node
  without the discard option in the VM's block graph, as it does on every
  storage it takes for zero-initialized (LVM-thin, ZFS and RBD too). After a
  stop and a start, `fstrim` gave 90 % back. A disk copied while its VM is
  stopped (disk move, full clone, import) stays thin.
- **A `fstrim` that succeeds proves nothing.** virtio always offers discard
  to the guest, and QEMU answers "done" when the disk has no `discard=on`;
  `fstrim -v` prints what it asked for (with XFS, the size of the whole file
  system), not what was freed. Look at the namespace's used size: the *Usage* column of `nvme
  list` on the node, which was ONTAP's own figure on that lab (`space.used`
  of the namespace in the REST API).

### TLS certificate verification

Since 1.1-1, TLS certificate verification is **enabled by default**
(`verify_ssl 1`). This requires a valid certificate on the ONTAP management
LIF (signed by a CA trusted by the PVE node), carrying the name or IP address
`mgmt_ip` uses.

For lab environments using self-signed certificates, disable it explicitly:

```bash
pvesm set myontap --verify_ssl 0
```

## Development

### Running the tests

```bash
make test        # prove -r t/
```

The unit tests run against an in-memory ONTAP (`t/lib/FakeOntap.pm`) and
temporary sysfs trees; they never contact ONTAP, touch a device, take a
pmxcfs lock, read `/etc/pve/priv` or `/proc/keys`, or write under
`/run/ontapnvme` (`t/lib/NoPmxcfs.pm`). The plugin tests
(`t/plugin_*.t`) need `PVE::Storage` and every module it loads: run them on a
Proxmox VE 9 node. Off a node, the `pve-common` and `pve-storage` sources on
`PERL5LIB` are not enough: `PVE::Storage` also loads `PVE::Cluster`,
`PVE::RPCEnvironment`, `PVE::RADOS` and other modules of other packages,
some with compiled parts. Without them every plugin test is skipped and only
the API tests (`t/api_*.t`) run, yet `prove` still ends with `Result: PASS`:
`make test` prints a note first, and each skipped file says `skipped:` in the
output. `t/move_helper.t`, which runs `ontapnvme-move`, also needs
qemu-server. The functional test plan for a lab, meant to be run before a release, is in
[docs/TESTING.md](docs/TESTING.md). Its first run, on 1.4-1 and a lab with a
single node, found what 1.4-2 and 1.4-3 fix.

### Code formatting

The code follows the
[Proxmox Perl Style Guide](https://pve.proxmox.com/wiki/Perl_Style_Guide).
A `.perltidyrc` is included for use with `proxmox-perltidy`:

```bash
# on a PVE 9 node with proxmox-perltidy installed:
make tidy
```

### Project structure

```
|-- PVE/
|   `-- Storage/
|       |-- Custom/
|       |   `-- OntapNvmeTcpPlugin.pm   # PVE storage plugin
|       `-- OntapNvmeTcp/
|           `-- Api.pm                   # ONTAP REST API client
|-- bin/
|   |-- ontapnvme-move                   # copy-less disk handoff helper
|   `-- ontapnvme-tls-key                # loads a storage's TLS PSK by hand
|-- debian/                              # Debian packaging
|   |-- changelog
|   |-- control.in
|   |-- copyright
|   |-- postinst
|   `-- triggers
|-- docs/
|   |-- TESTING.md                       # functional test plan (lab)
|   `-- history-1.4.md                   # notes of the 1.4 lab builds
|-- t/                                   # unit tests (make test)
|   |-- lib/FakeOntap.pm                 # in-memory ONTAP for the tests
|   |-- lib/NoPmxcfs.pm                  # keeps the tests off pmxcfs
|   `-- lib/TypeSchema.pm                # a type's properties in a schema
|-- .perltidyrc                          # Proxmox perltidy config
|-- Makefile                             # Build system
|-- run-perltidy.sh                      # Helper script
|-- CONTRIBUTING.md
|-- CHANGELOG.md
|-- LICENSE                              # AGPL-3.0-or-later
|-- SECURITY.md
`-- README.md
```

## Contributing

Contributions are welcome! Please see [CONTRIBUTING.md](CONTRIBUTING.md) for
guidelines.

Since this plugin is experimental, **all forms of feedback are valuable**:

- **Bug reports** and unexpected behavior:
  [open an issue](https://github.com/McKay1717/pve-storage-ontap-nvmetcp/issues)
- **Testing results** (ONTAP version, PVE version, workload type):
  issue or discussion
- **Feature requests**: issue with `[feature]` prefix
- **Code contributions**: pull request against `main`

## License

This project is licensed under the **GNU Affero General Public License v3.0 or
later** (AGPL-3.0-or-later). See [LICENSE](LICENSE) for the full text.

## Author

**Nicolas I. (McKay1717)** -
[github.com/McKay1717](https://github.com/McKay1717)
