# Functional test plan

The unit tests (`make test`) run against an in-memory ONTAP. Much of what the
plugin does depends on how ONTAP, the kernel and Proxmox VE actually behave,
which only a lab shows. This plan is meant to be run on a lab before each
release, and the role smoke test (section 7) after every ONTAP upgrade. It is
manual: each section gives the commands, what is expected, and what to
record. 1.4-1, the lab build that introduced it, was the first to go
through it, on a lab with a single node (Proxmox VE 9.2, ONTAP 9.18.1P5),
where the steps that need a second node or an ONTAP takeover could not be
run. What that run found is fixed in 1.4-2 and 1.4-3 (see
[the 1.4 build history](history-1.4.md)), and the plan was corrected where
it could not be followed as written. Section 0 checks what 1.4-8 changes:
run it first.

Write the results into the release's issue or pull request: for each
section, pass, fail or not run, the record sheet below, and for a failure the
commands, the error and the journal lines.

## Lab and rules

- **Never against production.** Use a dedicated SVM, or at least storage
  prefixes no other storage uses, throwaway VMIDs (9000-9099 below), and
  nodes whose VMs can be stopped. Several sections inject faults that cut a
  node off its storage.
- **PVE:** at least two Proxmox VE 9 nodes (three for the HA steps), all
  running the package under test. A directory storage with backup content
  (`local` below) and a local disk storage (`local-lvm`).
- **ONTAP:** an HA pair (sections 5 and 6 need a real takeover). A simulator
  is enough for the other sections if it serves NVMe/TCP and the consistency
  group REST API: check that first. NVMe/TCP LIFs on both nodes of the pair.
- **Two storages**, one per mode, with the accounts and roles of the README:

  ```bash
  # Mode A: cluster management LIF, cluster-scoped role
  pvesm add ontapnvme labA --mgmt_ip <cluster mgmt LIF IP> --username pve-ontap \
      --password --vserver <svm> --subsystem pve-lab-a --aggregate <aggr> \
      --storage_prefix ta_ --content images
  # Mode B: SVM management LIF, SVM-scoped role
  pvesm add ontapnvme labB --mgmt_ip <SVM mgmt LIF IP> --username pve-ontap \
      --password --vserver <svm> --subsystem pve-lab-b --aggregate <aggr> \
      --storage_prefix tb_ --svm_scoped 1 --svm_capacity <GiB> --content images
  pvesm set labA --debug 1
  pvesm set labB --debug 1
  ```

  Each has its own subsystem, so that section 9 can change `labA`'s NVMe
  authentication alone. ONTAP names below assume these prefixes: a disk
  `vm-9010-disk-0` of `labA` is the volume `ta_vm_9010_disk_0` with the
  namespace `/vol/ta_vm_9010_disk_0/ta_vm_9010_disk_0`, and the VM's
  consistency group is `ta_pve_cg_vm_9010`.
- **Faults are injected on the PVE side** (`iptables` on one node), never by
  taking ONTAP LIFs down, except in section 6. Remove every rule after its
  test (`iptables -D` with the same arguments).
- **Destroy test VMs with a plain `qm destroy <vmid>`.** They are in no
  backup job, replication job or HA group, so `--purge` has nothing to
  remove, and it rewrites `jobs.cfg`, `replication.cfg` and `vzdump.cron`
  for the whole cluster all the same.
- **Snapshot names have two characters or more**: PVE refuses a one-letter
  name (*"invalid configuration ID"*) before the storage is asked.

### Record sheet

For every run, record:

| What | How |
|---|---|
| Plugin version, per node | `dpkg-query -W pve-storage-ontap-nvmetcp` |
| PVE versions | `pveversion -v` (`pve-manager`, `libpve-storage-perl`, `qemu-server`, kernel) |
| nvme-cli | `nvme version` |
| ONTAP version | `version` (ONTAP CLI) |
| Native multipath | `cat /sys/module/nvme_core/parameters/multipath` |
| NetApp udev rule | `ls /usr/lib/udev/rules.d/71-nvmf-netapp.rules` |
| Path-loss settings | for each ONTAP controller (`cat /sys/class/nvme/nvme*/model`): `ctrl_loss_tmo`, `fast_io_fail_tmo`, `reconnect_delay` under `/sys/class/nvme/nvme<N>/` |
| I/O policy | `cat /sys/class/nvme-subsystem/nvme-subsys*/iopolicy` |
| Host LVM setup | devices file or `global_filter` (README, Node setup), or none |
| Storage sections | `/etc/pve/storage.cfg` sections of `labA` and `labB` |

### Checks after every section

- `journalctl -u pvedaemon -u pvestatd --since "<start of the section>"`: no
  plugin error or warning other than the ones the section expects.
- No PVE daemon stuck: `ps -eo pid,stat,wchan:32,comm | awk '$2 ~ /D/'` lists
  no `pvedaemon`, `pvestatd`, `pveproxy` or `pvescheduler` process.
- Every path back: `nvme list-subsys` shows each controller of `pve-lab-a`
  and `pve-lab-b` `live`.
- No stray objects on ONTAP: `volume show -vserver <svm> -volume ta_*,tb_*`
  lists only the volumes of VMs that still exist. Deleted disks wait in
  `volume recovery-queue show -vserver <svm>` (`force_delete 0`).

### Marker helpers

Some sections check data with a 4 KiB marker written to a disk of a
**stopped** VM from the node:

```bash
# mark <volid> <text>: write <text> at 4 KiB block 1000 of the volume
mark() {
    printf '%-4096s' "$2" | dd of="$(pvesm path "$1")" bs=4096 seek=1000 \
        count=1 oflag=direct conv=notrunc status=none
}
# readmark <volid>: print the marker
readmark() {
    dd if="$(pvesm path "$1")" bs=4096 skip=1000 count=1 iflag=direct \
        status=none | tr -d ' \000'
    echo
}
```

`pvesm path` must print a `/dev/nvme...` device; a path under
`/dev/ontapnvme-unavailable/` means the disk has no device on this node, and
the test is void.

## 0. 1.4-8 checks (run first)

What 1.4-8 changes, before the other sections, with every node of the lab
on 1.4-8. Record the ONTAP version with the results: what steps 1 and 2
find holds for that version only.

1. **The create mark, before anything else.** Every disk creation and
   linked clone of 1.4-8 needs ONTAP to show the comment it was created
   with. Run the *create mark* check of section 12: its commands on the
   node with `debug 3`, as below, then its checks on ONTAP. The template
   must have been made since 1.4-7, so that its disk has a mark of its own.
   Keep the disks and the clone until step 3.

   ```bash
   pvesm set labA --debug 3; pvesm set labB --debug 3
   pvesm alloc labA 9040 vm-9040-disk-0 1G 2>&1 | tee /root/mark-labA.log
   pvesm alloc labB 9040 vm-9040-disk-0 1G 2>&1 | tee /root/mark-labB.log
   qm clone <template on labA> 9041 --full 0 2>&1 | tee /root/mark-clone.log
   pvesm set labA --debug 1; pvesm set labB --debug 1
   ```

   **Expected**, besides what section 12 expects: in the log of each
   allocation, a single `GET /api/storage/volumes` between `POST
   /api/storage/volumes` and `POST /api/storage/namespaces`, and in the log
   of the clone, a single `GET /api/storage/volumes/<uuid>` between `POST
   /api/storage/volumes` and `POST /api/protocols/nvme/subsystem-maps`:
   ONTAP showed the comment at the first read. A creation that fails with *"... is not shown to be the one
   this create asked for (...)"* or *"... is not taken for the clone: ..."*
   means that this ONTAP version does not show the comment as 1.4-8 needs:
   stop there, record the message, and remove the volume it names as it
   says. Two GETs there mean the comment came a read late, which costs a
   linked clone a read and a 1 s pause before its map: note it, and repeat
   the clone at the array's busiest hour (`debug 3`) if the lab allows.

   Also read, once, the members of a VM's consistency group as the plugin
   asks for them, and check that each shows its `uuid` (a rollback takes a
   member out of the group only when its UUID is the one it made):

   ```bash
   curl -sS -u pve-ontap 'https://<cluster mgmt LIF IP>/api/application/consistency-groups?svm.name=<svm>&name=ta_pve_cg_vm_<vmid>&fields=uuid,name,volumes'
   ```
2. **ONTAP's query operators, read only.** From a node, as `labA`'s
   account (curl prompts for the password; add `-k` only with `verify_ssl
   0`):

   ```bash
   curl -sS -u pve-ontap 'https://<cluster mgmt LIF IP>/api/storage/volumes?svm.name=<svm>&name=ta_vm_9040_disk_0%7Ctb_vm_9040_disk_0&fields=name'
   curl -sS -u pve-ontap 'https://<cluster mgmt LIF IP>/api/storage/volumes?svm.name=<svm>&name=TA_VM_9040_DISK_0&fields=name'
   ```

   **Expected:** the first lists both volumes: ONTAP reads `|` (`%7C`) in a
   name as "or", which 1.4-8 refuses to send. Record what the second
   lists: `ta_vm_9040_disk_0` if ONTAP's name match ignores case, nothing
   otherwise.
3. **A disk name holding a query operator is refused**, with every node on
   1.4-8. With a test VM, `qm create 9042 --scsihw virtio-scsi-single
   --scsi0 labA:1`:

   ```bash
   qm set 9042 --scsi1 'labA:vm-9042-state-x|y'
   ```

   **Expected:** refused with *"unable to parse ONTAP NVMe volume name
   'vm-9042-state-x|y'"*, and `qm config 9042` shows no
   `scsi1`. Then `pvesm free labA:vm-9040-disk-0`, `pvesm free
   labB:vm-9040-disk-0`, `qm destroy 9041` and `qm destroy 9042`.
4. **The names PVE makes still work**, on `labA`, then on `labB`, with a
   running VM 9043 whose disks are on the storage, its RAM state too
   (`qm set 9043 --vmstatestorage <the storage>`), and a template there:
   - `qm snapshot 9043 ram1 --vmstate 1`, `qm rollback 9043 ram1`, then
     `qm delsnapshot 9043 ram1`;
   - `qm suspend 9043 --todisk 1`, then `qm start 9043`;
   - `vzdump 9043 --mode snapshot --storage local --fleecing
     enabled=1,storage=<the storage>`;
   - `qm clone <template> 9044 --full 0` and `qm clone <template> 9045
     --full 1 --storage <the storage>`, each started, then stopped.

   **Expected:** each succeeds, as under 1.4-7. While `ram1` exists, `pvesm
   list <the storage> --vmid 9043` shows `vm-9043-state-ram1`; after its
   delete and after the resume, no `vm-9043-state-...` volume is left. Then
   `qm destroy` 9045, 9044 and 9043.
5. **Only `root@pam` switches the ONTAP account.** On ONTAP, a second
   account with `labB`'s role: `security login create -vserver <svm>
   -user-or-group-name pve-ontap2 -application http -authentication-method
   password -role pve-ontap-nvme`. On a node, a delegated user as in
   section 12 (*Changing `mgmt_ip` as another user*), and a token of each;
   root's token gets only the storage role, not root's full rights:

   ```bash
   pveum user add ontaptest@pve
   pveum acl modify /storage --users ontaptest@pve --roles PVEDatastoreAdmin
   pveum user token add ontaptest@pve lab --privsep 0    # prints the token's secret
   pveum user token add root@pam lab --privsep 1         # prints this one's
   pveum acl modify /storage --tokens 'root@pam!lab' --roles PVEDatastoreAdmin
   put_as() {    # put_as <token> <secret> <data...>: update labB with that token
       local t=$1 s=$2
       shift 2
       curl -ski --noproxy '*' -X PUT -H "Authorization: PVEAPIToken=$t=$s" \
           https://localhost:8006/api2/json/storage/labB "$@"
   }
   put_as 'ontaptest@pve!lab' '<its secret>' --data-urlencode 'username=pve-ontap2'
   put_as 'root@pam!lab' '<its secret>' --data-urlencode 'username=pve-ontap2'
   ```

   No password goes with these two: the plugin refuses the change before it
   reads one. `--noproxy '*'` keeps a proxy set in the node's environment
   from taking the request to `localhost`. On Proxmox VE 9.3, an API token
   policy (Datacenter > Options) can require an expiry date or privilege
   separation for new tokens: give both tokens an `--expire` date within its
   limit and, if it requires privilege separation, create the user's token
   with `--privsep 1` too and give `ontaptest@pve!lab` the same role on
   `/storage` as root's token.

   **Expected:** both refused with *"only root@pam can change the ONTAP
   account (username) of storage 'labB': ..."*, `labB`'s section of
   `/etc/pve/storage.cfg` unchanged. Then as root on the node, `pvesm set
   labB --username pve-ontap2 --password` **is expected** to succeed, and
   `pvesm status --storage labB` to show it active. Switch back with
   `pvesm set labB --username pve-ontap --password`, then remove root's
   token and its role (`pveum acl delete /storage --tokens 'root@pam!lab'
   --roles PVEDatastoreAdmin`, `pveum user token remove root@pam lab`), the
   user with its token (`pveum user delete ontaptest@pve`) and the second
   account (`security login delete -vserver <svm> -user-or-group-name
   pve-ontap2 -application http -authentication-method password`).

## 1. `.vma` restore of an OVMF + TPM VM, small disks

A `.vma` restore refuses a target more than 4 MiB larger than the archived
disk, and EFI and TPM state disks are tiny. A TPM state must also be able to
grow: swtpm cannot extend its store on a block device, and a state backed up
from a directory storage has only the few KiB written so far. Its namespace
gets 4 MiB, as its logical volume does on LVM. An EFI disk keeps the size of
its variables: the mirror that moves the EFI disk of a running VM wants a
target of that very size (see section 12).

1. Create the source VM on the directory storage, raw:

   ```bash
   qm create 9001 --name vma-src --bios ovmf --machine q35 \
       --efidisk0 local:1,format=raw,efitype=4m,pre-enrolled-keys=1 \
       --tpmstate0 local:1,version=v2.0 \
       --scsihw virtio-scsi-single --scsi0 local:1,format=raw
   ```

   Install or copy a bootable guest onto `scsi0` if you want to check the
   boot (step 5); otherwise OVMF reaching its boot manager is enough. Do not
   start the VM before the backup: a TPM state that has never run is the
   smallest one an archive can hold (8704 bytes with swtpm 0.8).
2. Back it up: `vzdump 9001 --mode stop --compress zstd --storage local`.
3. Restore it onto the storage:
   `qmrestore /var/lib/vz/dump/vzdump-qemu-9001-<time>.vma.zst 9002 --storage labA`.
   **Expected:** the restore succeeds.
4. Check the sizes:

   ```bash
   for d in efidisk0 tpmstate0 scsi0; do
       vol=$(qm config 9002 | awk -v d="$d:" '$1 == d { split($2, a, ","); print a[1] }')
       echo "$d $vol $(blockdev --getsize64 "$(pvesm path "$vol")")"
   done
   ```

   **Expected:** `efidisk0` 540672, `tpmstate0` 4194304, `scsi0` 1073741824
   bytes. On ONTAP, `vserver nvme namespace show -vserver <svm> -path
   /vol/ta_vm_9002_disk_*/* -fields size` shows the same sizes, and each
   FlexVol (`volume show -vserver <svm> -volume ta_vm_9002_* -fields size`)
   is at least 20 MiB.
5. Compare the contents between `pvesm path` of the source volume and of the
   restored one, over the length of the source: `cmp -n 540672` for the EFI
   disk and `cmp -n "$(stat -c %s <source file>)"` for the TPM state.
   **Expected:** identical. Then start VM 9002, wait 30 seconds and stop it,
   twice. **Expected:** OVMF starts with its variables (the boot entries of
   the source); `/run/qemu-server/9002-swtpm.log` has no *"failure mode"*
   line, and the task log of the second start has no *"Starting vTPM
   manufacturing"* line (swtpm making a new TPM because the restored state
   was lost at the stop; the tasks end `OK` either way).
6. Round trip on the storage: `vzdump 9002 --mode stop --storage local`, then
   restore that archive as 9003 onto `labA`. **Expected:** as in steps 3-5.
7. Repeat steps 1-4 with `efitype=2m` (VMIDs 9004 and 9005). **Expected:**
   `efidisk0` 131072 bytes, identical to the source's.
8. If a backup of an OVMF/TPM VM taken on this storage with an earlier release
   exists (20 MiB EFI and TPM namespaces), restore it onto `labA` and onto
   `local-lvm`. **Expected:** both succeed; on `labA` the TPM state keeps
   20 MiB (20971520 bytes) and the EFI disk gets the size of its variables
   (540672 bytes for `4m`), which is all its archive holds.
9. Optional: the same restore from Proxmox Backup Server.
10. `qm destroy <vmid>` for 9001 to 9005. **Expected:** the volumes leave
    `volume show` (and appear in the recovery queue).

## 2. Rollback guard

An ONTAP restore deletes every snapshot newer than the one it restores; the
plugin must refuse a rollback that would delete newer PVE snapshots.

1. A stopped VM with two disks (one consistency group):

   ```bash
   qm create 9010 --scsihw virtio-scsi-single --scsi0 labA:1 --scsi1 labA:1
   V0=labA:vm-9010-disk-0; V1=labA:vm-9010-disk-1
   mark $V0 A; mark $V1 A; qm snapshot 9010 A1
   mark $V0 B; mark $V1 B; qm snapshot 9010 B1
   mark $V0 C; mark $V1 C
   ```

2. `qm rollback 9010 A1`. **Expected:** refused with *"can't rollback, 'A1'
   is not most recent snapshot on 'labA:vm-9010-disk-0' - an ONTAP restore
   would delete the newer snapshot(s) B1 (delete them first)"*, whole to its
   closing parenthesis in the output of `qm` and in the task's log (the GUI
   shows the latter). `qm listsnapshot 9010` still shows A1 and B1; `volume
   snapshot show -vserver <svm> -volume ta_vm_9010_disk_0` and `..._disk_1`
   still list `pve_snap_A1` and `pve_snap_B1`; `readmark $V0` prints `C`.
3. `qm rollback 9010 B1`. **Expected:** succeeds; `readmark` prints `B` on
   both disks.
4. `qm delsnapshot 9010 B1`, then `qm rollback 9010 A1`. **Expected:**
   succeeds; `readmark` prints `A` on both disks.
5. A newer snapshot PVE did not take: `qm snapshot 9010 D1`, then on ONTAP
   `volume snapshot create -vserver <svm> -volume ta_vm_9010_disk_0 -snapshot
   manual1`, then `qm rollback 9010 D1`. **Expected:** succeeds with a
   warning naming `manual1`, and the task ends with `WARNINGS: 1` instead of
   `OK` (in the GUI's task list too); afterwards `manual1` no longer exists.
6. A leftover snapshot: on ONTAP, take a consistency-group snapshot named
   `pve_snap_X1` of `ta_pve_cg_vm_9010` (System Manager, or `POST
   /api/application/consistency-groups/<uuid>/snapshots` with `{"name":
   "pve_snap_X1"}`), then `qm snapshot 9010 X1`. **Expected:** refused with
   *"snapshot 'X1': ONTAP already has a snapshot 'pve_snap_X1' on consistency
   group 'ta_pve_cg_vm_9010', ... that this snapshot operation did not take
   ..."*, whole to *"... or choose another snapshot name"* (PVE adds a space
   after it in the output of `qm` and in the task's log, not in the system
   journal), and no snapshot `X1` in `qm listsnapshot`. Delete `pve_snap_X1`
   on ONTAP and retry: **expected** to succeed.
7. RAM state: `qm start 9010`, `qm snapshot 9010 R1 --vmstate 1`, `qm snapshot
   9010 R2 --vmstate 1`, then `qm rollback 9010 R1`. **Expected:** refused
   (R2 is newer) before PVE stops the VM: `qm status 9010` still says
   `running`, and `qm config 9010` has no `lock:` line. `qm delsnapshot 9010
   R2`, `qm rollback 9010 R1`: **expected** to succeed, the VM resuming from
   R1's RAM state. The RAM-state volume `ta_vm_9010_state_R1` is not a
   member of `ta_pve_cg_vm_9010` (System Manager, or `GET
   /api/application/consistency-groups?name=ta_pve_cg_vm_9010&fields=volumes`).
   Then `qm stop 9010` (a drive added to a running VM stays a pending
   change), add a cloud-init drive, `qm set 9010 --ide2 labA:cloudinit`:
   `ta_vm_9010_cloudinit` is not a member of the CG either. `qm rollback
   9010 R1` again: **expected** to succeed, the VM resuming from R1's RAM
   state. The rollback takes the drive out of the VM's configuration, which
   R1 does not have, and PVE removes its volume (*"found unused cloudinit
   disk 'labA:vm-9010-cloudinit', removing it"*): `pvesm list labA --vmid
   9010` no longer shows it. On an array under load, a restore can take
   most of a minute (a second otherwise): the task log then shows *"... ONTAP
   has not finished the restore yet (job ...); waiting for it, for 600 s at
   most"*, and the rollbacks of this step are **expected** to end `OK` all
   the same, the VM running. Note how long each `qm rollback` took.
8. CG membership changes, as earlier releases made them (ONTAP 9.12.1+; skip
   on ONTAP 9.17.1, whose documentation says a CG cannot be modified with
   NVMe). With the VM stopped, read `is_partial` and `snapshot_volumes` of
   `pve_snap_R1` (`GET /api/application/consistency-groups/<uuid>/snapshots?name=pve_snap_R1&fields=is_partial,snapshot_volumes`).
   On ONTAP, create an empty volume `ta_vm_9010_state_x` and add it to
   `ta_pve_cg_vm_9010` (`consistency-group volume add`), read them again and
   write both answers into the test report. `qm rollback 9010 R1`:
   **expected** to succeed with, for each disk, *"... RAM-state member(s)
   ta_vm_9010_state_x, which the snapshot does not cover, stay in the CG;
   restoring the disk from its own copy of the snapshot ..."*, the task ending
   with `WARNINGS`; `ta_vm_9010_state_x` is still a member. Then remove it from the CG on
   ONTAP (`consistency-group volume remove`), read `is_partial` of
   `pve_snap_R1` again and record it, record whether ONTAP now
   refuses `PATCH /api/application/consistency-groups/<uuid>` with
   `{"restore_to": {"snapshot": {"name": "pve_snap_R1"}}}` (and how: HTTP
   error or failed job), and `qm rollback 9010 R1` again: **expected** to
   succeed, disk by disk with *"... ONTAP marks it partial although it covers
   every current member ..."* if `is_partial` still reads true; otherwise as a
   CG restore or, if ONTAP refused it with an HTTP error, disk by disk with
   *"... ONTAP refused to restore the CG ..."*. Delete `ta_vm_9010_state_x`.
9. A rollback the CG's members rule out is refused before the VM is stopped
   too (ONTAP 9.12.1+; skip on ONTAP 9.17.1, as step 8). With VM 9010
   running (`qm start 9010` if it is not), `qm snapshot 9010 G1`, then add
   a disk, `qm set 9010 --scsi2 labA:1`: its volume `ta_vm_9010_disk_2` joins
   `ta_pve_cg_vm_9010` (check the members as in step 7). `qm rollback 9010
   G1`. **Expected:** refused with *"can't rollback, CG snapshot 'G1' does
   not cover current member volume(s) ta_vm_9010_disk_2 (added after the
   snapshot) ..."* (or *"can't rollback, snapshot 'G1' is marked partial on
   ONTAP ..."* if ONTAP does not report what it covers), whole to *"... Or
   restore per-volume manually."*; `qm status 9010` still says `running`, and
   `qm config 9010` has no `lock:` line. Then delete the disk, which stays in
   the CG as long as it is an unused disk of the VM: `qm set 9010 --delete
   scsi2`, then `qm set 9010 --delete unused<N>` for the entry that now names
   it, and `qm delsnapshot 9010 G1`. As after step 8, later rollbacks of this
   VM may go disk by disk, with a warning saying why.
10. For section 3: `qm stop 9010`, then delete every snapshot newer than A1
    (`qm delsnapshot 9010 R1`, `X1`, `D1`), so that A1 is the most recent
    one.

## 3. Clone from a snapshot is refused

A snapshot cannot be read, so cloning from one must be refused before
anything is allocated.

1. `qm clone 9010 9011 --snapname A1`. **Expected:** refused with *"Full clone
   feature is not supported for a snapshot of 'labA:vm-9010-disk-0'
   (scsi0)"*; `qm config 9011` does not exist and `pvesm list labA --vmid
   9011` is empty.
2. `qm clone 9010 9011 --snapname A1 --full 0`. **Expected:** refused with
   *"Linked clone feature is not supported for a snapshot of ..."*, nothing
   allocated.
3. In the GUI, Clone with a snapshot selected. **Expected:** the same error.
4. The documented workaround: `qm rollback 9010 A1` (now the most recent
   snapshot), then `qm clone 9010 9011`. **Expected:** succeeds; `readmark
   labA:vm-9011-disk-0` prints `A`.
5. A running VM with a TPM state disk on the storage (restore VM 9002 of
   section 1 again, or create one, as 9013): `qm start`, `qm snapshot <vmid>
   S1`, then `qm clone <vmid> 9012 --snapname S1`. **Expected:** refused as
   in step 1. Without `--snapname`, PVE itself refuses (*"cannot clone TPM
   state while VM is running"*). After `qm stop`, `qm clone <vmid> 9012`
   **is expected** to succeed.
6. Destroy 9011 and 9012 (and 9013).

## 4. Management API outage: VM start

A node that keeps its NVMe/TCP connections must start VMs while the ONTAP
management API is unreachable; operations that need the API must fail
cleanly.

1. A stopped VM with a cloud-init drive: `qm create 9020 --scsihw
   virtio-scsi-single --scsi0 labA:1 --ide2 labA:cloudinit`. Both nodes N1
   and N2 show `labA` active and live paths (`nvme list-subsys`).
2. On N1: `iptables -I OUTPUT -d <labA mgmt_ip> -p tcp --dport 443 -j
   REJECT`.
   **Expected** within a poll: `journalctl -u pvestatd` on N1 logs that the
   management API does not answer and that the node keeps using its live
   connections; `pvesm status` shows `labA` inactive (*"... did not answer:
   free space unknown ..."*).
3. On N1: `qm start 9020`. **Expected:** the VM starts, with its cloud-init
   drive.
4. On N1: `pvesm alloc labA 9020 vm-9020-disk-9 1G` and `qm snapshot 9020 s1`.
   **Expected:** both fail promptly with *"cannot reach ONTAP API ..."*,
   nothing is left behind.
5. `qm migrate 9020 N2 --online`, then back to N1. **Expected:** both
   succeed.
6. Replace `REJECT` by `DROP` and repeat steps 2-4. Record how long `pvesm
   status` takes on N1 and pvestatd's status update times in its journal.
   **Expected:** bounded (seconds, not minutes); other storages keep being
   polled.
7. A node without a connection: on N2, with no VM running there on any
   storage of subsystem `pve-lab-a`, block the API the same way and run
   `nvme disconnect -n <pve-lab-a NQN>`, then `qm start` a VM of `labA` there.
   **Expected:** refused with a clear message, no hang.
8. Remove the rules on both nodes. **Expected:** `labA` active again within a
   minute (the status can lag 30 s behind the API); N2's paths come back by
   themselves within about a minute.

## 5. Path loss and heal

Record the path-loss settings of the record sheet first. VM 9030 on `labA`
runs and writes continuously, e.g. in the guest:
`while true; do date >> /root/tick; sync; sleep 1; done`. On the node, sample
every 10 s:

```bash
while sleep 10; do
    date; nvme list-subsys | grep -c live
    ps -eo pid,stat,wchan:32,comm | awk '$2 ~ /D/'
done
```

1. **One LIF:** `iptables -I OUTPUT -d <LIF1> -p tcp -m multiport --dports
   4420,8009 -j DROP` for 5 minutes. **Expected:** the guest keeps writing
   (the other paths carry the I/O), after a pause of about the keep-alive
   timeout when the path goes (9 s on the lab, `kato` 5); the path to LIF1
   is not `live`. Remove
   the rule: **expected** back to `live` without manual action within about
   two minutes.
2. **One deleted controller:** find the controller to LIF1 in `nvme
   list-subsys` and run `nvme disconnect -d nvme<N>` for it only.
   **Expected:** the plugin reconnects it within about a minute (pvestatd),
   and the journal may show the hourly missing-path warning before.
3. **All paths, 2 minutes:** block every data LIF of the SVM the same way.
   **Expected:** with `ctrl_loss_tmo` `off`, the guest's I/O freezes without
   errors (no I/O error in the guest's kernel log); QEMU may wait in `D`
   state, PVE daemons must not; `time pvesm status` stays bounded. Remove the
   rules: **expected** the guest resumes by itself and every path is `live`.
4. **All paths, 15 minutes** (optional): as step 3. With the host LVM setup
   in place, `time vgs` returns at once during the outage.
5. Without the NetApp udev rule (`ctrl_loss_tmo` 600), and only with a
   throwaway VM: the controllers are deleted once the kernel has made
   `ctrl_loss_tmo` / `reconnect_delay` attempts (60 with the defaults), which
   takes longer than 600 s when the packets are dropped, each attempt waiting
   for its connect to time out (806 to 809 s on the lab: keep the rules that
   long, and record when they went); the guest then gets I/O errors. After
   the rules are removed, the plugin reconnects within about a minute.
   Record what the guest needed (a restart: a stop and a start of the VM).

## 6. LIF takeover

On a real HA pair, with NVMe/TCP LIFs on both nodes, no LIF-HA warning in the
journal, and every PVE node showing live paths to the LIFs of both nodes. VM
9030 keeps writing as in section 5.

1. `storage failover takeover -ofnode <node1>`. **Expected:** the guest's
   I/O pauses at most briefly and goes on over node2's LIFs; a management LIF
   homed on node1 moves to node2; `pvesm status` may flap briefly; a VM start
   on a connected node works; the journal reports node1's LIFs as missing
   paths.
2. `storage failover giveback -ofnode <node1>`; wait until `storage failover
   show` reports it done. **Expected:** on every PVE node, the paths to
   node1's LIFs are `live` again within about two minutes, without manual
   action. Check this on every node before going on.
3. Repeat steps 1-2 for node2.
4. Optional, negative: a third storage whose `mgmt_ip` is node1's **node**
   management LIF. During a takeover of node1 it is inactive on every PVE
   node until giveback, while running VMs are not affected - which is why
   the README forbids it.

## 7. `svm_scoped` role smoke test after an ONTAP upgrade

Run before the upgrade (to save the role) and after it, with `labB`; repeat
with `labA` for the cluster-scoped role (with `-vserver <cluster>` in step 1).
The commands run from the shell print the `debug 3` lines to the terminal,
which the script below keeps in a file.

1. Before the upgrade, save the role:
   `security login rest-role show -vserver <svm> -role pve-ontap-nvme` and
   `security login role show -vserver <svm> -role pve-ontap-nvme`.
2. After the upgrade, diff both against the saved output.
3. On one node:

   ```bash
   pvesm set labB --debug 3
   {
       set -e
       pvesm status --storage labB
       pvesm alloc labB 9070 vm-9070-disk-0 1G
       pvesm free labB:vm-9070-disk-0
       qm create 9070 --scsihw virtio-scsi-single --scsi0 labB:1 --scsi1 labB:1
       qm resize 9070 scsi0 +1G
       qm snapshot 9070 s1
       qm snapshot 9070 s2
       qm rollback 9070 s2
       qm delsnapshot 9070 s2
       qm delsnapshot 9070 s1
       qm template 9070
       qm clone 9070 9071 --name smoke-linked
       qm destroy 9071
       echo SMOKE-DONE
   } 2>&1 | tee /root/smoke-labB.log
   pvesm set labB --debug 0
   grep 'ontapnvme :: REST' /root/smoke-labB.log | grep -v -- '-> 2[0-9][0-9] '
   ```

   **Expected:** the log ends with `SMOKE-DONE` (every command succeeded),
   and the last command prints no request with a `401` or `403` (other
   non-2xx lines, such as a `404` for an object being looked up, need a look
   but are not failures by themselves; the `GET /api ... -> 301` lines are the
   connection probe, sent without credentials). `journalctl -u pvestatd` shows no
   refused request either.
   Template 9070 stays: with `force_delete 0`, the deleted linked clone waits
   in the recovery queue and keeps it until it leaves (see Cleanup).
4. On a failure, the error names the refused request (method, path, ONTAP's
   code): record it, add the path to the role, and re-run. Note the ONTAP
   versions before and after the upgrade in the results.

## 8. Backup with fleecing on the storage

1. VM 9050 (on any storage) with two disks, an EFI disk and a TPM state disk,
   running and writing as in section 5.
2. `vzdump 9050 --mode snapshot --storage local --fleecing
   enabled=1,storage=labA`. While it runs: `pvesm list labA --vmid 9050`
   **is expected** to show `vm-9050-fleece-0` and `vm-9050-fleece-1` (none for
   the EFI and TPM disks); on ONTAP, `volume show -vserver <svm> -volume
   ta_vm_9050_fleece_* -fields snapshot-policy,percent-snapshot-space` shows
   `none` and 0, and the volumes are not members of the VM's consistency
   group.
3. After the backup: **expected** no fleecing image in `pvesm list` and none
   in `volume recovery-queue show`. Restore the archive as VM 9051 and check
   that it boots.
4. Interrupted backup. Start the same backup and `kill` the vzdump worker
   while it copies. **Expected:** the task removes its fleecing images
   itself and ends with *"interrupted by signal"*; the next backup succeeds
   with nothing to remove. Then a task that cannot clean up: start the backup
   again and `kill -9` the worker. **Expected:** the VM's configuration keeps
   `lock: backup` and a `fleecing-images:` line naming both images, and the
   next backup fails with PVE's *"VM is locked (backup)"*. After `qm unlock
   9050`, the backup of step 2 **is expected** to remove the leftovers the
   configuration recorded (*"removing (old) fleecing image
   'labA:vm-9050-fleece-0'"*) and to succeed.
5. Unrecorded leftover: `pvesm alloc labA 9050 vm-9050-fleece-0 1G`, then the
   backup of step 2. **Expected:** the backup of the VM fails with *"fleecing
   image 'vm-9050-fleece-0' already exists on ONTAP (volume
   'ta_vm_9050_fleece_0'), left over from an earlier backup: remove it with
   'pvesm free labA:vm-9050-fleece-0' and retry"*. After that `pvesm free`,
   the backup **is expected** to succeed.

## 9. NVMe secret rotation

Needs ONTAP 9.14+ and `labA` with `nvme_dhchap_secret` set, every node
connected. Record the host entries first: `vserver nvme subsystem host show
-vserver <svm> -subsystem pve-lab-a`.

1. Generate a new secret the way the current one was made (`nvme
   gen-dhchap-key`) and set it: `pvesm set labA --nvme_dhchap_secret
   '<new>'`. **Expected:** a warning that the host entries of `pve-lab-a` were
   NOT changed, with the per-node procedure. Running VMs are not affected.
2. Why the procedure is needed: on a node with no running VM on `pve-lab-a`,
   `nvme disconnect -n <pve-lab-a NQN>`, then `pvesm status --storage labA`.
   **Expected:** the connection is refused and the node has no path. Why is
   said by the process that tries the portal first (a portal is tried at
   most once a minute per storage on the node, often by pvestatd), in a
   warning given at most once an hour per storage on the node: the
   command's output or pvestatd's journal shows it, whichever came first,
   the secret redacted: nvme-cli's reason with a controller secret or TLS
   (`nvme connect`); with a host secret alone, that `nvme connect-all`
   brought up no path, the kernel log (`journalctl -k`) saying
   `authentication failed`.
3. Apply the README procedure (*Rotating an NVMe secret or the TLS PSK*) on
   each node in turn. **Expected:** after step 4 of it, the node's paths are
   `live` within about two minutes of the disconnect (a refused connect in
   between is expected: the entry is gone), and `journalctl -u pvestatd`
   shows no connect error after the entry was added back.
4. Reboot one node. **Expected:** it reconnects with the new secret.
5. On every node: `journalctl --since "<start>" | grep -c 'DHHC-1:'` and
   `grep -rl 'DHHC-1:' /var/log/pve/tasks/`. **Expected:** 0 and nothing -
   secrets are never logged.
6. With a controller secret (`pvesm set labA --nvme_dhchap_ctrl_secret
   '<c>'`): **expected** an hourly warning on each node that its entry lacks
   the controller secret, until the procedure has run on that node; after it,
   the node's paths are `live` again (connected with `nvme connect`, portal by
   portal).
7. With NVMe/TCP-TLS (ONTAP 9.16+, `nvme_tls 1`): the same with
   `--nvme_tls_psk`. Also try the wrong order on one node, disconnecting
   before removing the entry. **Expected:** the node reconnects with the old
   PSK within seconds, and the entry removed after that comes back only when
   the activation check runs again (up to 10 minutes, or at once after `rm
   -f /run/ontapnvme/labA` and `pvesm status --storage labA`). After the
   procedure, `/proc/keys` holds a key
   `NVMe1R0x <host NQN> <subsystem NQN> <digest>` (identity version 1) owned
   by root (uid 0, the sixth column), no other live `NVMe1R` key for that
   pair (the old PSK's is revoked), and the node's paths are `live`. The
   plugin connects them portal by portal, never with `nvme connect-all`, and
   names the key by its serial, the first column of its `/proc/keys` line:
   `nvme connect ... -n <subsystem NQN> --tls --tls-key 0x<serial>`. A kernel
   or nvme-cli that refused a key named so would fail every TLS connect:
   paths that do not come back fail this step (record nvme-cli's message
   from the journal). Where the kernel shows it, `cat
   /sys/class/nvme/nvme<N>/tls_key` of each controller of `pve-lab-a` prints
   the serial of the key its TLS session uses, expected to be that key's.
8. `nvme_tls` without a PSK is refused (any ONTAP version): `pvesm set labB
   --nvme_tls 1`, and a `pvesm add` with the options of `labB` under another
   name, subsystem and prefix (`labX`, `pve-lab-x`, `tx_`) plus `--nvme_tls
   1`. **Expected:** both refused with *"nvme_tls needs nvme_tls_psk:
   without a PSK, connections are made without TLS ..."*; `/etc/pve/storage.cfg`
   has no `nvme_tls` in `labB`'s section and no `labX` section, and there is
   no `/etc/pve/priv/storage/labX.*` file.
9. Two subsystems whose names begin alike (ONTAP 9.16+). ONTAP's NQN of a
   subsystem ends with its name, so the NQN of `pve-lab-a2` begins with
   that of `pve-lab-a`, and the kernel's own lookup of a key for
   `pve-lab-a` also matches the keys of `pve-lab-a2`, SHA-384 ones first.
   Add a storage on such a subsystem, with a SHA-384 PSK of its own (`nvme
   gen-tls-key --hmac 2`, `NVMeTLSkey-1:02:...`) while `labA`'s is SHA-256
   (`:01:`, what `nvme gen-tls-key` makes by default), so that the kernel's
   lookup would take `labA2`'s key for `pve-lab-a`:

   ```bash
   pvesm add ontapnvme labA2 --mgmt_ip <cluster mgmt LIF IP> --username pve-ontap \
       --password --vserver <svm> --subsystem pve-lab-a2 --aggregate <aggr> \
       --storage_prefix tc_ --content images --nvme_tls 1 --nvme_tls_psk '<PSK>'
   ```

   On a node with no running VM on `pve-lab-a`: `nvme disconnect -n
   <pve-lab-a NQN>`, `nvme disconnect -n <pve-lab-a2 NQN>`, then `pvesm
   status`, again every 10 seconds or so for a minute. **Expected:**
   `/proc/keys` holds one root key for each subsystem, the controllers of
   both are `live` again (each connect names its own subsystem's key; with
   the other's, ONTAP would refuse the handshake), and where the kernel
   shows `tls_key` (step 7), each controller's is its own subsystem's key.
   If ONTAP refuses the SHA-384 PSK (the activation of `labA2` says so), use
   a SHA-256 one and record that: which key the kernel's lookup would take
   is then not known beforehand. Remove `labA2` after step 10 (README,
   *Removing a storage or excluding a node*).
10. A key of another user is not taken for the storage's (package
    `keyutils`). On a node with no running VM on `pve-lab-a`, open a shell
    as a user other than root, with a session keyring of its own
    (`runuser -u <user> -- keyctl session - bash`), add there a key named
    like the node's for `pve-lab-a`, and let others view it, so that root
    sees it in `/proc/keys`:

    ```bash
    d=$(printf '%043d=' 0)    # 44 characters, as the digest of a SHA-256 PSK
    id=$(printf '%032d' 0 | keyctl padd psk "NVMe1R01 <host NQN> <pve-lab-a NQN> $d" @s)
    keyctl setperm "$id" 0x3f010001
    ```

    (If the kernel refuses the key, record that: the step is void.) Leave
    that shell open. As root, revoke the node's own key for the pair by its
    serial, the first column of its `/proc/keys` line, with the `.nvme`
    keyring linked to the session keyring (README, *NVMe in-band
    authentication & TLS*; without it, a shell where nothing linked it gets
    `Permission denied`):

    ```bash
    keyctl session - sh -c 'keyctl link %:.nvme @s && keyctl revoke $((0x<serial>))'
    ```

    Then `nvme disconnect -n <pve-lab-a NQN>` and `pvesm status --storage
    labA`. **Expected:**
    `/proc/keys` holds a new key of uid 0 for the pair (the configured PSK
    loaded again), the user's key is still listed with the user's uid and
    is not revoked (no `R` among its flags, the second column), and the
    node's paths are `live` again within about a minute. Then run steps
    2.2-2.5 of the README procedure on this node (no setting changed).
    **Expected:** as in step 7, with no warning that an older PSK cannot be
    revoked, and the user's key still not revoked. Then `keyctl revoke
    "$id"` and exit the user's shell.
11. The key the plugin derives (1.4-6 and later, ONTAP 9.16+, `labA` with
    `nvme_tls 1` and its PSK). On a node with no running VM on `pve-lab-a`:
    1. `ontapnvme-tls-key labA <pve-lab-a NQN>`. **Expected:** exit code 0
       and *"already loaded: key 0x<serial>, identity NVMe1R0x <host NQN>
       <pve-lab-a NQN> <digest>"*, that serial and that description the
       ones `/proc/keys` shows for the pair; no `NVMeTLSkey-1:` in its
       output. `nvme list-subsys` shows the node's paths to `pve-lab-a`
       `live`, and `journalctl -u tlshd` the handshakes successful: ONTAP
       took the key.
    2. Revoke that key (as in step 10), then `nvme disconnect -n
       <pve-lab-a NQN>` and `pvesm status --storage labA`. **Expected:** a
       new root key for the pair, of the same description, and the paths
       `live` again within about a minute, with no `ktls.failed` event on
       ONTAP since the disconnect.
    3. Where nvme-cli is 2.13 (libnvme older than its fix of July 2025),
       with a storage and a PSK made for this test, on a subsystem of its
       own (as `labA2` in step 9): put the key 1.4-5 loaded in the place of
       the plugin's, in one command line, as pvestatd's activations (every
       10 seconds or so) would load the plugin's key again in between:

       ```bash
       keyctl session - sh -c 'keyctl link %:.nvme @s && keyctl revoke $((0x<serial of its key>)) &&
           nvme check-tls-key --identity 1 --keyring .nvme --hostnqn "$(cat /etc/nvme/hostnqn)" \
               --subsysnqn <its NQN> --keydata "$(cat <file of its PSK>)" --insert'
       ```

       (the PSK on that command line, as it was then), then `pvesm status
       --storage labA2`. **Expected:** `/proc/keys` holds the key nvme-cli
       loaded, its digest other than the plugin's, revoked (`R` among its
       flags), and the plugin's key next to it, not revoked; no warning
       that an older PSK cannot be revoked. If `/proc/keys` showed the
       plugin's key back before `pvesm status` (an activation came in
       between), revoke the key nvme-cli loaded, then run the command line
       again with the serial the plugin's key has now. Then `nvme
       disconnect -n <its NQN>` and `pvesm status --storage labA2`: its
       paths come back as in 2.
    4. With a key of another PSK for the pair (step 7's old one, loaded
       before the procedure), `ontapnvme-tls-key labA <pve-lab-a NQN>`.
       **Expected:** exit code 3, *"not loaded: the keyring holds a key of
       another PSK ..."* and that key listed; nothing loaded or revoked.
    5. Reboot the node, then, before the storage network is up if that can
       be seen, `pvesm status --storage labA`. **Expected:** the activation
       error names `ontapnvme-tls-key labA <NQN of subsystem pve-lab-a>`
       and how to learn the NQN on ONTAP; once the API answers (a process
       that found it silent waits up to 30 s before asking again), the
       activation loads the key and the paths come back.
    6. On every node: `journalctl --since "<start>" | grep -c
       'NVMeTLSkey-1:'` and `grep -rl 'NVMeTLSkey-1:' /var/log/pve/tasks/`.
       **Expected:** 0 and nothing.

## 10. Upgrading the package on a running cluster

Three nodes on the previous release, VMs on `labA` running on each, an
HA-managed VM (`ha-manager add vm:9060`), and a long task running on N1, e.g.
`qm disk move 9061 scsi0 labA` of a 32 GiB disk from `local-lvm`.

1. On N1: `apt install ./pve-storage-ontap-nvmetcp_<new>_all.deb`.
   **Expected:**
   - the package's note is printed, then *"Processing triggers for
     pve-manager"* and *"... for pve-ha-manager"*;
   - the running disk move finishes successfully (no *"received
     interrupt"*);
   - `dpkg-query -W pve-storage-ontap-nvmetcp` shows the new version;
   - `journalctl -u pvedaemon -u pvestatd -u pveproxy -u pvescheduler --since
     "<install time>"` shows each daemon restarting itself;
     `systemctl show -p ActiveEnterTimestamp pve-ha-lrm` is later than the
     install;
   - running VMs are not affected and `pvesm status` is fine on all nodes.
2. With N1 on the new version and N2, N3 on the old one: live-migrate a VM
   N2 to N1 and back, and migrate the HA VM. **Expected:** all succeed. Change
   no storage setting meanwhile.
3. Upgrade N2, then N3, the same way. Then `pvesm status` on every node.
4. Optional, rollback: install the previous package on one node, following
   the README's *Going back to 1.3-x* (no task running on the node).
   **Expected:** works; the storages stay usable, as long as no setting the
   new version introduced is in use. A 1.3-x package restarts `pvedaemon`
   and `pvestatd`: a task started from the GUI during the install is
   expected to be killed.
5. Optional, load check, **on a test node only**: create
   `/usr/share/perl5/PVE/Storage/Custom/ClashTestPlugin.pm` that defines
   `debug` with another type:

   ```perl
   package PVE::Storage::Custom::ClashTestPlugin;
   use strict;
   use warnings;
   use base qw(PVE::Storage::Plugin);
   sub api { return PVE::Storage::APIVER(); }
   sub type { return 'clashtest'; }
   sub plugindata { return { content => [{ images => 1 }, { images => 1 }] }; }
   sub properties { return { debug => { type => 'string', description => 'test' } }; }
   sub options { return { debug => { optional => 1 } }; }
   1;
   ```

   then `apt install --reinstall ./pve-storage-ontap-nvmetcp_<new>_all.deb`.
   **Expected:** configure fails with the package's error block naming the
   duplicate property; running daemons keep running. Remove the file, run
   `dpkg --configure -a` (**expected** to succeed) and `systemctl
   reload-or-try-restart pvedaemon pvestatd pveproxy spiceproxy pvescheduler
   pve-ha-lrm pve-ha-crm`.

## 11. Interrupting `ontapnvme-move`

Once the helper has printed `handing off ...`, Ctrl-C, Ctrl-Z, a `kill` or a
lost terminal must not stop it half-way: it goes on to the end, then says
that it was interrupted. A stopped VM with a disk on `labA`: `qm create 9080
--scsihw virtio-scsi-single --scsi0 labA:1`. Each step moves the disk to the
storage it is not on (`labB`, then `labA`, and so on), with
`--no-relocate`: `labB` is SVM-scoped and cannot relocate the data anyway.
A signal that comes before `handing off` ends the run with nothing changed:
repeat the step then. On a slow ONTAP a run may also print *"handoff of '...'
to storage '...': ONTAP time budget exhausted: ..."* and *"the handoff goes on
with a time budget of its own (run 2 of 3)"* before it ends as expected:
record it, with the time the run took. A run that ends with *"The handoff
does not go on by itself: ..."* or *"ONTAP has already renamed ..."* is to be
recorded with its whole output, then run again: **expected:** the second run
finishes it. After each step, `journalctl -t
ontapnvme-move --since "<start of the step>"` **is expected** to show one
line for the run: *"VM 9080 scsi0 handed off, config updated: ... -> ..."*.

1. `ontapnvme-move 9080 scsi0 labB --no-relocate`, and press Ctrl-C right
   after `handing off labA:vm-9080-disk-0 to storage 'labB' ...` is printed.
   **Expected:** *"got SIGINT: the handoff goes on to its end, which must
   not stop half-way"*, then `VM config updated: labA:vm-9080-disk-0 ->
   labB:vm-9080-disk-0` and *"interrupted (SIGINT) during the handoff,
   which completed anyway"*; `qm config 9080` names the disk on `labB`, and
   on ONTAP its volume is `tb_vm_9080_disk_0`.
2. The same with Ctrl-Z. **Expected:** the run is not suspended (the shell
   reports no stopped job) and ends as it would without it, with no notice.
3. The same with `kill <pid>` from a second shell (`pgrep -f
   ontapnvme-move` gives the pid). **Expected:** as in step 1, with
   `SIGTERM`.
4. From an SSH session, start the move and drop the session right after
   `handing off` is printed (Enter, then `~.`). **Expected:** in a new
   session, once `pgrep -f ontapnvme-move` finds nothing (within about two
   minutes), `qm config 9080` names the disk on the target storage and
   ONTAP shows its volume with that storage's prefix. The helper's messages
   went nowhere.
5. `qm start 9080`: **expected** to start, its disk found through the
   subsystem of the storage it is on now. `qm stop 9080`.

Do not try `kill -9`: it can stop the run half-way (see the README).

## 12. Further checks

- **In-use refusal:** with VM 9030 running on N1, `pvesm free
  labA:vm-9030-disk-0` on N1. **Expected:** refused with *"volume ... is in
  use on this node: ..."*, the disk intact; the task ends in error, the
  command exits 0 all the same. (Do not try it from another node: that check
  is local and the disk would be deleted.)
- **EFI disk of a running VM, machine version before 10.0:** create a VM
  with `--bios ovmf --machine pc-q35-9.2 --efidisk0
  local:1,format=raw,efitype=4m` and a small `scsi0` on the directory
  storage, start it, and move its EFI disk while it runs: `qm disk move
  <vmid> efidisk0 labA`. **Expected:** the move succeeds and `efidisk0` has
  540672 bytes on `labA`. (For such a machine version PVE mirrors without
  giving QEMU the size of the variables, and a larger target fails with
  *"Source and target image have different sizes"*.) Move it back while the
  VM runs, then destroy the VM.
- **Recovering a deleted disk:** detach a disk of a stopped test VM and
  delete it (`qm set <vmid> --delete scsi0`, then `--delete unused0`), so
  that the VM's configuration no longer names it, and follow the README's
  *Recovering a deleted disk*. ONTAP warns there that bringing the volume
  back online may slow its aggregate down for a while: mind what else that
  aggregate carries. **Expected:** `qm rescan --vmid <vmid>` lists it as an
  unused disk with its data (`readmark`).
- **`pvesm remove` refusal:** on a storage with a disk, change the account's
  password on ONTAP, then `pvesm remove <storage>`. **Expected:** refused
  with *"cannot remove storage ...: ONTAP answered but refused the volume
  listing ..."*; the storage and its secrets stay. Restore the password with
  `pvesm set <storage> --password`.
- **Changing `mgmt_ip`:** `pvesm set labB --mgmt_ip <another management LIF
  of the same SVM, if it has one>` **is expected** to succeed; an address of
  another SVM or cluster is refused, with nothing changed.
- **Changing `mgmt_ip` as another user:** a user other than `root@pam` who
  may change the storage needs its current ONTAP password for that. Through
  the API, with a token of such a user:

  ```bash
  pveum user add ontaptest@pve
  # a storage update needs Datastore.Allocate on /storage itself: a role on
  # /storage/labB alone gets PVE's own 403 before the plugin is asked
  pveum acl modify /storage --users ontaptest@pve --roles PVEDatastoreAdmin
  pveum user token add ontaptest@pve lab --privsep 0    # prints the token's secret
  put() {
      curl -ski --noproxy '*' -X PUT \
          -H 'Authorization: PVEAPIToken=ontaptest@pve!lab=<secret>' \
          https://localhost:8006/api2/json/storage/labB "$@"
  }
  put --data-urlencode 'mgmt_ip=<other LIF>'
  put --data-urlencode 'mgmt_ip=<other LIF>' --data-urlencode 'password=wrong'
  put --data-urlencode 'mgmt_ip=<other LIF>' --data-urlencode 'password=<current password>'
  ```

  **Expected:** the first is refused (*"changing mgmt_ip sends the stored
  ONTAP password to ...: give the storage's current ONTAP password with
  --password together with this change ..."*), the second too (*"... the
  password given with --password is not the storage's current ONTAP
  password ..."*), and the node's journal has a line saying that the user
  gave a wrong current ONTAP password; `labB`'s section of
  `/etc/pve/storage.cfg` is unchanged after both. The third **is expected**
  to succeed as `pvesm set` did above (without a second management LIF,
  only the refusals can be checked). Set `mgmt_ip` back with `pvesm set`,
  then `pveum user delete ontaptest@pve`.

- **The create mark:** `pvesm alloc labA 9040 vm-9040-disk-0 1G` and the same
  on `labB`, then on ONTAP `volume show -vserver <svm> -volume
  ta_vm_9040_disk_0 -fields comment` (and `tb_vm_9040_disk_0`). **Expected:**
  the comment is `pve-storage-ontap-nvmetcp create <16 hex digits>`, another
  for each disk. As `labB`'s account, `GET
  /api/storage/volumes?name=tb_vm_9040_disk_0&svm.name=<svm>&fields=uuid,comment`
  right after the allocation **is expected** to show it. A linked clone of a
  template on `labA` (`qm clone <template> 9041 --full 0`): its volume carries
  a comment of its own, not its base's, and `GET
  /api/storage/namespaces?name=/vol/ta_vm_9041_disk_0/*&fields=name,space,location`
  lists one namespace, named after the base's, with `location.volume.uuid`
  the clone's and `space.size`. Mapping that namespace a second time through
  the API, to the same subsystem or another, **is expected** to be refused
  by ONTAP (should it be accepted, unmap it at once and report it). Free the
  disks and destroy 9041.

## Cleanup

- `qm destroy <vmid>` for every test VM, `pvesm free` for leftover volumes,
  `ha-manager remove vm:9060`. A template whose linked clones were
  deleted with `force_delete 0` (9070) can only be destroyed once those
  clones have left the recovery queue.
- On ONTAP: `volume show -vserver <svm> -volume ta_*,tb_*` lists nothing that
  should be gone. Purge only the test volumes from the recovery queue
  (`volume recovery-queue purge -vserver <svm> -volume <name>`, advanced
  privilege).
- Remove every `iptables` rule; check `nvme list-subsys` on every node.
- `pvesm set labA --debug 0`, `pvesm set labB --debug 0`.
- To remove the test storages, follow the README's *Removing a storage or
  excluding a node*.
