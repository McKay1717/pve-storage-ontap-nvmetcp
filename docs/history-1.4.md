# 1.4 build history

**1.4-1 to 1.4-7 were lab builds and were never published.** They were
built for a test lab with one Proxmox VE 9 node and an ONTAP 9.18.1P5
array. 1.4-8 is the first public release of the 1.4 line; its entry below
lists only what changed since 1.4-7.

To upgrade from 1.3-3, read the
[1.4-8 entry of the CHANGELOG](../CHANGELOG.md#14-8---2026-11-28) instead:
it sums up what changed since 1.3-3 and what to do before you install.

This file keeps the notes of each build as they were written at the time.
Each entry lists the changes since the build before it, and "install it
instead of 1.4-n" was advice for the lab. The upgrade notes for 1.3-x users
at the end of the 1.4-1 entry are partly out of date (the way to revoke a
TLS key by hand, the Mode B role): where they differ, the CHANGELOG's 1.4-8
entry and the README are right.

## [1.4-8] - 2026-11-28

Changes since 1.4-7: three security fixes, and disk creations that use the
volume of their name only when it carries their mark. What it still leaves
open is listed under [Known limitations](../README.md#known-limitations) in
the README.

1.4-8 passed the unit tests (5,029 tests in 72 files, against the Perl
modules of Proxmox VE 9.2 and 9.3; two checks no longer depend on how 9.3
builds the storage schema or words an in-tree description). The lab ran
steps 1 to 5 of [TESTING.md](TESTING.md), section 0, on 2026-11-21, by day,
on ONTAP 9.18.1P5, with both account types:

- the two new disks (one per account type) and the linked clone whose
  requests it traced each showed its mark at the first read after the
  create, so none needed another read or a pause, and each member of a
  consistency group showed its UUID;
- ONTAP read `|` in a `name=` query as "or", and matched volume names
  case-sensitively (an upper-case name found nothing); the 1.4-8 client
  refused names holding `|` or `*` without sending a request;
- `qm set <vmid> --scsi1 '<storage>:vm-<vmid>-state-x|y'` was refused with
  *"unable to parse ONTAP NVMe volume name ..."*, and the VM kept no such
  disk;
- a snapshot with RAM and its rollback, a suspend to disk and its resume, a
  backup with fleecing, and linked and full clones worked as under 1.4-7
  and left no state or fleecing volume;
- a delegated user and a token of root@pam were both refused a change of
  the storage's ONTAP account (*"only root@pam can change the ONTAP
  account (username) ..."*), its configuration unchanged, and root@pam's
  change went through;
- disk resizes (stopped and running VMs, and a stopped linked clone) and
  moves of a disk to another VM (an ordinary disk on both storages, and a
  linked clone) worked, and a crafted target name was refused;
- the next night, under the array's production load (1,300 to 1,600 IOPS,
  20 to 24 ms), a linked clone showed its mark at the first read but ran
  out of time: ONTAP took 24 s to make the FlexClone, the mapping was not
  sent (*"ONTAP time budget exhausted, POST
  /api/protocols/nvme/subsystem-maps not sent"*), and the rollback deleted
  its namespace and volume by their UUIDs, leaving nothing.

Not run on the lab: the races that the new checks of the rollbacks are
for.

### Security

- **A crafted VM state volume name reached other volumes of the SVM**
  (since 1.0-1). The plugin took anything after `vm-<vmid>-state-` as the
  name of a state volume, and ONTAP reads `*`, `|`, `!`, `<`, `>` and `..`
  in a query as operators: a user with `VM.Config.Disk` on a VM could
  attach a name that matched another volume of the SVM, then use that
  volume through the VM or have it deleted. A state name now takes only
  letters, digits, `_` and `-`; the target of a rename must be a plain
  volume name of the target VM; and the REST client refuses, before
  sending anything, to look up a volume or namespace by a name that holds
  one of these operators, and takes only the record of the exact name
  asked for.
- **Only `root@pam` can change the `username` of a storage**; an API token
  of `root@pam` is refused too. A user with `Datastore.Allocate` and an
  ONTAP account of their own on the same cluster could switch the storage
  to that account, then use its password to prove a new `mgmt_ip`, where
  the nodes would send the NVMe secrets of the storage.
- **`pvesm add` first deletes NVMe secret files left under the same
  storage ID.** A storage taken out of `storage.cfg` by hand left them
  behind, and a new storage of that ID used them as its own, sending them
  to its `mgmt_ip`.

### Fixed

- **A creation that ONTAP reported as done took the volume of its name
  without checking its mark.** If that volume had been replaced within
  those seconds (by an older plugin sharing the `storage_prefix`, or by
  hand), an allocation made its namespace in the other volume, or a linked
  clone mapped the namespace of the other volume as its disk, and a later
  rollback deleted that volume. The volume is now used only when it
  carries the mark of the creation. A linked clone reads, by UUID, the
  volume where ONTAP placed its namespace, and makes no more requests
  before its map than 1.4-7.
- **A rollback that knew neither the UUID of the volume nor a mark** (an
  ONTAP that refuses the comment) deleted the volume of that name. It now
  leaves it, and says so.
- **The rollback of the consistency-group step went by the name of the
  volume.** It now acts only on the member with the UUID of the volume the
  operation made: it takes it out, or deletes the group the operation made
  for it alone, and leaves any other member, with a warning. A member that
  ONTAP lists without a UUID is still taken out by its name.

### Changed

- **Every creation that ONTAP reports as done now needs ONTAP to show the
  comment it sent**, not only one whose outcome is unknown. A volume, or a
  comment, not shown yet is read again. Where ONTAP does not show the
  comment, the creation fails, and its rollback deletes the volume only if
  it carries the mark: otherwise the volume is left, with a warning. On
  ONTAP 9.18.1P5, by day, the lab saw new volumes and a linked clone show
  their comment from the first read; not checked under load.

## [1.4-7] - 2026-11-18

Changes since 1.4-6. A disk creation whose outcome was unknown could take or
delete another storage's volume of the same name, and a rollback could
delete or unmap a namespace that another storage had put in the new volume.
This was never seen in practice: it takes a second volume of the same name,
created within seconds by another storage with the same `storage_prefix` on
the SVM, by another cluster, or by hand. Each volume the plugin creates now
carries a random mark as its ONTAP comment, and rollbacks remove only what
the operation made.

The lab ran 1.4-7 on 2026-11-18, on ONTAP 9.18.1P5. The five ONTAP
behaviours the mark relies on held (`docs/TESTING.md`, section 12), and disk
creation, linked and full clones and deletion worked as under 1.4-6 with
both account types. The cases the mark protects against (a lost reply, a
creation an SVM-scoped account cannot follow, ONTAP refusing the comment)
were run only in the unit tests.

### Fixed

- **A failed or unconfirmed disk creation could take or delete another's
  volume of the same name.** A volume another storage with the same
  `storage_prefix` on the SVM made in the same seconds, or a deleted disk
  recovered by hand under its old name, could be taken for the create's:
  - a linked clone whose create failed with ONTAP's reply lost (or the task
    stopped, or the job's polls failed): no UUID was known to check the
    volume of the name against, and the rollback deleted it, the namespace
    inside it first, with force (past ONTAP's recovery queue), with its
    data;
  - an allocation in the same case was checked only for having no
    namespace inside, which another's new volume has too, for a moment;
  - a create an SVM-scoped account could not follow (its job outliving
    `return_timeout`, the role without `/api/cluster/jobs`) was taken for
    done: the volume of the name was then used as the disk (a clone's
    namespace mapped, the volume put in the VM's consistency group), and
    deleted by a rollback after a later step failed;
  - a rollback whose check after deleting its volume failed went on, at its
    second attempt, with whatever volume the name had then;
  - the rollback of the last steps of an allocation or a linked clone
    (mapping, consistency group, snapshot schedule), or of an allocation
    whose volume ONTAP did not show, deleted the volume the name had then,
    with the namespace found by the name;
  - the rollback of an allocation whose namespace ONTAP refused deleted the
    namespace it found by the name, which was then not the allocation's;
  - the rollback of an allocation whose create ONTAP finished late (since
    1.4-5) deleted the volume at once, by its UUID, with whatever it held:
    ONTAP deletes a volume with its namespace inside;
  - in a volume the operation made, a rollback deleted a namespace another
    had put there: after an abort while the volume's snapshot autodelete
    was set (before the allocation made a namespace), after the reply to
    the namespace's create was lost (ONTAP having refused it for another's
    namespace of the path), at a second attempt once the operation's own
    namespace was deleted, and in a linked clone whose namespace another
    had mapped. A linked clone also mapped a namespace another had mapped
    already: a disk two VMs would write to;
  - a rollback unmapped and deleted the namespace another storage had
    mapped while the operation's own map was refused, or not sent (its
    subsystem lookup failing);
  - a linked clone whose own namespace ONTAP did not list yet mapped
    another's, made in the clone, as its disk;
  - a linked clone was left behind, mapped, with nothing said, when ONTAP
    listed it late by its name: a volume of a known UUID that ONTAP does
    not list by its name is no longer taken for gone, and the clone's UUID
    is read from its namespace's place too.
  Each volume a create makes, an allocation's or a linked clone's, now
  carries the create's mark, a random token, as its comment on ONTAP. A
  volume of the name whose UUID is not known is used, or deleted, only with
  the mark: another, a clone of the same base included (a deleted disk of
  the VMID recovered under its old name keeps its parent), or one that
  cannot be told (no comment after a few reads, or a volume made without
  the mark, see below), is left alone and said, and an unconfirmed create
  then fails with nothing deleted; one with the mark is the create's, also
  when the name passed to it after another volume of the name was found. A
  rollback is given the UUID of the volume when it is known, and the
  namespace the operation made; at each attempt, it checks that the name is
  still that volume's, lists the namespaces inside right before the delete
  (one more lookup in the rollback of a create ONTAP finished late), and
  deletes the operation's only: the one it knows or an earlier attempt took
  for it, else the only one inside if it has the path and the size the
  operation asked for (a clone's: the base's namespace name, or at least not
  the path of a disk of the clone's name), unless mapped while the
  operation mapped none (its map refused or not sent counts as none) or
  mapped to another subsystem; none in an allocation's volume before its
  namespace. With any other inside, the volume is left alone, said. A
  linked clone maps only the namespace ONTAP made in it: the only one there,
  told by the base's namespace name when one with the path of a disk of the
  clone's name is there too (ONTAP refuses to map one mapped already). A
  rollback that does not know the volume's UUID takes the volume of the
  name only with the operation's mark, and one of a known UUID that ONTAP
  does not list by its name is not taken for gone unless it deleted it.
  None was seen; each needs a volume of the same name made within seconds,
  which only a `storage_prefix` shared on one SVM (warned about hourly),
  another cluster's storage, or a volume recovered or made by hand gives. A
  namespace ONTAP does not list yet when the rollback looks still goes with
  the volume (see the README's known limitations).

### Changed

- **Every volume the plugin creates carries a comment on ONTAP**,
  `pve-storage-ontap-nvmetcp create <token>` (see above and the README): new
  disks, EFI and TPM state disks, cloud-init drives, RAM-state volumes (a
  snapshot with RAM, a suspend to disk), backup fleecing images, the target
  disks of a restore, a full clone or a disk move, and linked clones. If
  ONTAP refuses the comment (HTTP 400 naming it), the volume is created
  without it. A rollback of such a creation whose outcome is unknown then
  leaves the volume with that name alone and says what to check, and a
  creation that an SVM-scoped account cannot follow fails without deleting
  anything, where 1.4-6 took that volume for its own.
- **An allocation whose new volume ONTAP does not show in time** says what
  became of it: deleted once shown, left with what its rollback said, or
  how to tell it, with its mark, and remove it (no longer "remove it there
  if it does (it holds no data yet)", which another's volume could be). A
  linked clone in that case says it too, where it said nothing; the task
  stopped meanwhile fails with the abort, as it is. How to tell a linked
  clone's volume now also asks for its namespace to be mapped nowhere.
- **The rollback of a create whose UUID is not known reads the volume's
  mark with the volume**, while it looks for it, and leaves the volume
  alone when its comment does not show within the look (three reads): the
  teardown keeps the time it is given. So does a create an SVM-scoped
  account could not follow, with no request more than its lookup; a
  teardown that must tell the volume by its mark reads a comment not shown
  yet again too. A linked clone reads its base's namespace name only when
  the clone shows a namespace it must be told from, leaves a namespace
  mapped already to ONTAP, which refuses to map it again, and reads its own
  UUID from its namespace's place when ONTAP lists it late by its name: it
  makes no more requests before its map than 1.4-6, with or without that
  lag, which a busy array's time budget needs. A volume delete whose reply
  was lost, or whose job was not over, counts as made when ONTAP then no
  longer lists the volume (not one the client put back online, nor one
  never sent); the task stopped while an allocation's namespace is made
  fails with the abort, as it is.
- **The rollback of an allocation's create that ONTAP finished late looks
  into the volume before deleting it** (see above): on an array that takes
  more than about 4 s to list a volume's namespaces, a volume the rollback
  finds in its last seconds no longer has the time for its delete, and is
  left, said ("incomplete"), where 1.4-6 deleted it without looking inside.
  The hourly check for stranded objects reports it.

## [1.4-6] - 2026-11-17

What the lab's TLS runs found (defect 24): ONTAP refused every NVMe/TCP-TLS
handshake with the key nvme-cli 2.13 had derived from the configured PSK
(libnvme 1.13), and accepted a key derived as the specification says,
loaded by hand. The plugin now derives and loads that key itself, and
revokes older keys by their serial. Nothing else changes from 1.4-5: a
storage without TLS runs the same code. Install it instead of 1.4-5. Run
on the lab on 2026-11-18, after this package was built (its Debian
changelog still says it was not): TLS connections to ONTAP work, see the
README's TLS section.

### Fixed

- **NVMe/TCP-TLS: ONTAP refused the key the plugin loaded.** The plugin had
  nvme-cli derive the TLS PSK from the configured one and load it into the
  node's keyring. On PVE 9, nvme-cli 2.13 uses libnvme 1.13, which derives
  it with an encoding of HKDF-Expand-Label that does not follow RFC 8446
  (libnvme fixed it in July 2025): ONTAP 9.18.1P5 refused every handshake
  with that key (`binder does not verify`), on a lab where a key derived as
  the specification says, loaded by hand, was accepted. The plugin now
  derives the key itself, as the NVMe/TCP specification says, checked
  against libnvme's own identity test vectors, and adds it with `keyctl`
  (package `keyutils`, now a dependency), the key on its standard input:
  the TLS PSK is no longer on any command line. A key that an earlier
  release had nvme-cli load from the configured PSK is replaced at the next
  activation: the right one is loaded and that one revoked; a key of
  another PSK is left alone, as before. Each TLS connect names the key of
  the configured PSK when the keyring holds it, whatever else is there.
  On the lab (ONTAP 9.18.1P5, nvme-cli 2.13, SHA-256 PSK), the key the
  plugin loaded carried the identity the specification gives, and the
  handshakes with ONTAP succeeded on all four portals; a key loaded by hand
  the way 1.4-5 loaded it was replaced at the next activation and revoked.

### Changed

- **TLS: older keys are revoked by their serial, with `keyctl`.** nvme-cli
  revoked an older key by its description, which it matches by its start,
  and only because its insert just before had linked the `.nvme` keyring to
  the session keyring, as revoking a key of `.nvme` takes. The plugin now
  revokes each key it listed before loading the new one, by its serial,
  with `keyctl` in a session that holds `.nvme`, once the new key is
  listed: a key loaded meanwhile is left alone, and one another process
  revoked meanwhile is not warned about. It names `.nvme` to `keyctl` by
  the serial `/proc/keys` shows (libkeyutils' lookup by name crashes on a
  line over 1024 bytes, which a local user can make). The command a failed
  revoke gives to run by hand is `keyctl`'s. nvme-cli no longer loads nor
  revokes TLS keys.

### Added

- **`ontapnvme-tls-key <storage> <subsystem NQN>`** loads a storage's TLS
  PSK into the node's keyring by hand, as the activation does once the
  management API answers: at boot, before the storage network is up. It
  says what it did, never the key, and leaves alone (exit code 3) a key of
  another PSK for the node and the subsystem. The keyring warning and the
  activation error name it instead of an `nvme check-tls-key` command line
  that carried the PSK.

## [1.4-5] - 2026-11-17

What the lab run of 1.4-4 found on an array under its nightly load: a VM
creation that failed and left volumes behind on ONTAP, one of them back
online with advice to rejoin a consistency group that ONTAP had deleted.
And what its runs of T9 and D5 under 1.4-3 found: the message of a node
that its subsystem refused, a warning about host entries muted for an hour
whatever they lacked, the text of a TLS storage's activation at boot and of
the command to revoke a key by hand, and documentation (TLS on PVE 9.2,
ONTAP's audit log, why a `fstrim` frees from all to half). Install it
instead of 1.4-4.

### Fixed

- **A node refused by its subsystem was said to be offered no path.** With
  a DH-HMAC-CHAP host secret alone, the plugin connects a portal with `nvme
  connect-all`, which ends with exit code 0 when the subsystem refuses the
  secret: only the kernel log says `authentication failed`. The plugin then
  said that the portal's discovery offered no path to the subsystem, which
  it does not know. It says now that `nvme connect-all` brought up no path:
  the discovery did not offer one, or the subsystem refused the node, and,
  with a host secret, where the refusal is said. Seen on the lab during a
  secret rotation done without the README's procedure.
- **A second thing a host entry lacked went unsaid for up to an hour.** The
  warning about a node's host entry that lacks the storage's settings was
  muted for an hour per storage, whatever the entry lacked: `pvestatd`,
  having said that the entry lacked the DH-HMAC-CHAP host secret, did not
  say that it lacked the controller secret configured after it. The warning
  is now muted per storage and per thing lacked. Seen on the lab during the
  same rotation.
- **A TLS storage's activation at boot named its subsystem `<subsystem
  NQN>`.** Before the management API answers, as at boot while the storage
  network is not up, the subsystem's NQN is not known: when the keyring held
  no PSK for the node, the activation's error left the placeholder in its
  text and in the command it gave. It names the subsystem now, says that the
  activation loads the key once the API answers, and how to learn the NQN
  on ONTAP to load it by hand before that.
- **A disk creation that failed on a loaded array left volumes behind.** On
  a lab's array under its nightly load, creating a VM with two disks failed
  on the second and left two volumes. The allocation gave up on the second
  FlexVol's create when its time ran out (`ONTAP job ... timed out: still
  'running' ...; ONTAP may still complete it`): ONTAP finished it 12 s later,
  with no namespace in it and nothing in PVE naming it. PVE's delete of the
  first disk ran out of time once the volume was offline: the volume was put
  back online and mapped, and it could not rejoin its consistency group,
  which ONTAP had deleted with its last volume, with advice to add it back
  to the VM's group. Now a create whose outcome is open (its job not over,
  or its reply lost) is followed within the rollback's time, its job polled
  every 2 s at most and once more at the end, then the volume looked for
  each second, as ONTAP may list it a little after making it, or make it
  meanwhile when the job's outcome is not known: both until the 10 s that
  the volume's teardown keeps; once only when the task was stopped, which
  PVE kills 5 s later. The volume is then deleted, the create's
  error ending `(ONTAP made the volume after all; it is deleted)`. Only a
  volume shown to be the create's is deleted: the one whose UUID the
  create's job names, or, that UUID not known, for an allocation, a FlexVol
  that holds no namespace; another of the name is left alone, with a
  warning. One the rollback did not find is said, with
  the volume's name and the `pvesm free` that removes it once ONTAP shows
  it. A create whose job failed, that could not connect, or that a stop of
  the task cut before its request went out, leaves nothing to undo. An
  explicit disk name that a volume has already is refused before the
  create (`disk image '...' already exists`), so that no rollback takes that
  volume for the one it asked for. In the clean-up of a failed operation,
  whose writes keep a smaller margin, the PATCH that takes a volume offline
  before its delete leaves the DELETE a write's minimum when the time left
  has room for both: a slow array may hold it for all of its
  `return_timeout`. Once a volume is offline, a DELETE the time left would
  not send with a write's usual margin goes out all the same, keeping the
  3 s that the PATCH bringing the volume back online needs should it fail;
  so does the delete without `force` on an ONTAP before 9.12, however long
  it took to refuse the argument. A consistency group ONTAP no longer shows
  is said to be gone, with no advice to rejoin it. The same for linked
  clones.
- **A key revoked by hand as the plugin said failed with `Permission
  denied`.** When the plugin cannot revoke an older PSK, the command it
  gives to run by hand now links the `.nvme` keyring to a session keyring
  first: run alone from a shell, `nvme tls-key --revoke` is refused, root
  owning the keys but holding them through no keyring (seen on the lab after
  a reboot).

### Documentation

- README, *NVMe in-band authentication & TLS*: NVMe/TCP-TLS did not work on
  the lab (PVE 9.2, nvme-cli 2.13 with libnvme 1.13, ONTAP 9.18.1P5): every
  handshake failed, ONTAP saying `binder does not verify`. What was seen,
  the likely cause (libnvme's PSK derivation before a 2025 fix), and that
  DH-HMAC-CHAP worked.
- README, *TRIM / discard and SSD emulation*: why a `fstrim` frees from all
  to half of what was deleted, as a lab established: ONTAP deallocates in
  units of 510 blocks counted from the namespace's first block, and frees
  only the larger part of a range that straddles two, while Linux sends
  discards of at most 510 blocks from the start of each free extent (29 %
  of 100 GiB stayed on a 200 GiB XFS disk; a second `fstrim` frees nothing
  more). What `fstrim -v` prints with XFS.
- README, *NVMe in-band authentication & TLS*, and TESTING.md section 9,
  step 10: how to revoke a key by hand, with the `.nvme` keyring linked to a
  session keyring.
- README, *Security hardening*: ONTAP's audit log keeps in clear the TLS PSK
  of the host entries the plugin adds (`configured_psk`), while it masks
  their DH-HMAC-CHAP secrets, as a lab found on ONTAP 9.18.1P5.

## [1.4-4] - 2026-11-16

What the lab run of 1.4-3 found, most of it on an array that its nightly
load made six times slower than in the afternoon: a rollback that failed
while ONTAP was still restoring, or whose VM then did not find its disks; a
delete refused because host LVM was scanning; the warnings of
`ontapnvme-move` that never reached the journal; the message of an
allocation while the management API is unreachable. Reviews of these fixes
found tasks stopped by hand that went on as if ONTAP did not answer, and a
disk creation stopped half-way that left its volume behind. Install it
instead of 1.4-3.

### Fixed

- **An allocation while the management API is unreachable failed as if ONTAP
  were slow.** With the API's address dropping packets, `pvesm alloc` on a
  cluster-scoped storage ended after 36 s with *"ONTAP time budget
  exhausted, POST /api/storage/volumes not sent"*. The space check before
  an allocation skips a reading that fails, so as not to fail the
  allocation on it: it waited 30 s for the dead address, said nothing, and
  left the create too little of the operation's time to be sent. An API
  that no connection can be opened to is no longer skipped: the allocation
  fails on it, in its own words (*"cannot reach ONTAP API at ... Can't connect
  to ..."*), after 10 s at most, which the check's reading is now given in
  both modes. Found on a lab (section 4 of `docs/TESTING.md`, step 6).
- **A rollback failed when ONTAP was slow to restore, and left the VM locked
  or stopped.** On a lab's array under its nightly load, the restore of a
  consistency group took 20 to 67 s where it had taken 1 s in the afternoon,
  and `qm rollback` to a snapshot with RAM state failed three times out of
  four, in two ways:
  - *"ONTAP job ... timed out: still 'running' after waiting 20s; ONTAP may
    still complete it"*: the restore was not over when the time of the VM's
    lock was up, PVE left the VM with `lock: rollback`, and ONTAP completed
    the restore 17 s later. A restore that ONTAP accepted is now followed
    after the lock, for ten minutes, with a line in the task log (*"... ONTAP
    has not finished the restore yet (job ...); waiting for it, for 600 s at
    most"*), polls that get no answer, or that ONTAP turns away as too busy
    (429), being made again. Stopping the task ends the wait at once, saying
    which job ONTAP goes on with. An account that may not read its jobs
    still fails there, as documented.
  - *"the ONTAP management API does not answer, and volume '...' cannot be
    found on this node without it: 'nvme netapp ontapdevices' failed
    (nvme-cli's NetApp plugin is needed) (ONTAP: ... read timeout)"*: the disks
    were restored, but the VM that the rollback starts did not find them.
    ONTAP has the namespaces of what it restores offline meanwhile, its API
    did not answer the lookup in 10 s, and the in-band command, which waits
    for a namespace that does not answer, took more than its 15 s. The
    rollback of a disk now returns once ONTAP shows its namespace online
    again (it looks for two minutes), and the start that follows in the
    same task finds the disks by the UUIDs seen then, without asking ONTAP,
    up to five minutes after the last disk was rolled back. Should the start
    fail all the same, the README now says to roll back again rather than
    start the VM, which would boot it without its RAM state.
- **A VM start that found no device blamed nvme-cli's NetApp plugin, which
  was there.** Whatever `nvme netapp ontapdevices` had failed with, the
  message said the plugin was needed. It now tells a command that ran out of
  time (*"... gave no answer within 30 s: it asks every NVMe namespace device
  of this node, and one of them does not answer. Try again in a moment"*),
  one that found no ONTAP namespace device that answers (*"... found no ONTAP
  namespace device that answers on this node (it printed nothing: No
  ontapdevices detected)"*), and one that failed (*"... failed (exit code 1:
  <its last line on stderr>): nvme-cli's NetApp plugin is needed"*). For a
  volume looked up without the API the command is stopped after 30 s
  instead of 15, and an API that took the lookup and did not answer within
  10 s is asked once more, for 30 s at most, before the start fails: it may
  only be slow. What that second lookup failed with is said too.
- **A task stopped by hand could be taken for an ONTAP that cannot be
  reached, and go on.** PVE stops a task (the GUI's Stop, Ctrl-C) by making
  it die with *"received interrupt"*, or *"interrupted by signal"* in the
  tasks that install handlers of their own (clone, disk move, backup,
  restore, migration; a live restore says *"got signal (...) - abort"*, and a
  cluster lock PVE was waiting for wraps the words). Many steps caught that
  as a failed request and went on: a VM start marked the API down, looked
  for the device in-band and asked ONTAP again, or got a placeholder from
  `path()` and failed later in qemu-img or QEMU; the check before a
  rollback let PVE stop the VM and roll back after all; a snapshot fell
  back to per-volume snapshots, and a snapshot delete went on to the other
  copies; a resize went on to grow the disk; an activation went on with
  the LIFs known so far, tried the next portal, created the subsystem,
  loaded or revoked a TLS PSK, or took `tlshd` for stopped; a disk creation
  or linked clone went on to make, map and add to the VM's consistency
  group a volume the task no longer wanted. An abort now ends the operation
  at once, in PVE's words (the client's, for a write cut short, which may
  have reached ONTAP; never a command line, which may hold a secret), and
  is never taken for an outage, a failed command or a lookup to make again;
  an answer from ONTAP that happens to hold those words is not taken for
  one either. A disk creation or linked clone stopped once its volume
  exists on ONTAP takes the volume out of the VM's consistency group and
  deletes it, as any failed creation does: stopped once the volume was
  complete, it was left behind, mapped, with nothing in PVE naming it. One
  stopped while ONTAP creates the volume can still leave it, empty, as the
  job goes on: the hourly check for stranded objects reports it. The
  rollback of a failed creation still finishes when the task is stopped
  again; so does what follows a change PVE must learn of (the lookup after
  a disk is renamed for another VM). The removal of a VM's emptied
  consistency group after a delete is left to that hourly check when the
  task is stopped.
- **pvestatd said which storage could not find its portals only by the
  lines around it.** While the management API does not answer and no LIF of
  the storage is known yet (right after a node's boot), pvestatd logged
  *"the ONTAP management API does not answer, the NVMe/TCP portals are
  unknown"* every 10 s without the storage's name; so did the warnings
  about a discovery that failed, one of them followed by an empty line. Each
  now begins with `storage '<storage>':`. Seen on the lab when the node came
  back from a reboot before its address on the storage network did.
- **`ontapnvme-move` left nothing on the node of a handoff that took a second
  lock period.** The outcome of each handoff has gone to the journal since
  1.4-3, but the warnings before it (*"... the handoff goes on with a time
  budget of its own (run 2 of 3)"*, a volume move not started) went only to
  the terminal, which may be gone. They go to the journal too now (`journalctl
  -t ontapnvme-move`, priority warning), on one line each. On the lab, five
  handoffs in ten took a second period, on an idle array.
- **A delete was refused because host LVM was scanning.** On a node whose
  LVM is not kept off the namespaces, `qm destroy` left one disk of fifteen
  with *"volume '...' is in use on this node: nvme5n15 is open in
  vgs[1058518]"*: the `vgs` that `pvestatd` runs for the node's LVM
  storages had the device open. LVM keeps the devices of a scan open until
  the scan is over, which takes minutes when one of them does not answer,
  where the check waits 1.5 s for a user to go away. An LVM command that
  only scans (`vgs`, `pvs`, `lvs`, `vgscan`, `lvscan`, `vgdisplay`,
  `pvdisplay`, `lvdisplay`) no longer counts as a user of the disk;
  `vgchange`, `lvcreate`, `pvscan` (which activates volumes with `--cache
  -aay`), `lvm` and every other process still do.

### Documentation

- README: the content list shows a RAM-state volume with `_` where the name
  in the VM's configuration has `-` (*Known limitations*); an allocation that
  runs out of time on a slow ONTAP is also what fails a suspend to disk or a
  snapshot with RAM state (*Troubleshooting*).
- `docs/TESTING.md`, section 2: PVE removes the unused cloud-init disk of
  the VM itself during the rollback of step 7; the refusal of step 6 comes
  with a space that PVE adds after it.
- README, *When every path is down*, and `docs/TESTING.md`, section 5: without
  nvme-cli's udev rule, the kernel deletes the controllers after
  `ctrl_loss_tmo` / `reconnect_delay` attempts, which took 806 to 809 s on a
  lab whose packets were dropped, not 600 s; a guest writing through one
  path that goes pauses for about the keep-alive timeout.
- README, *Host LVM and the guests' volume groups*: what a lab saw at the
  end of the offline move of a large disk onto the storage. PVE copies
  through the page cache; while the kernel writes it out, host LVM waits
  at the open of the namespace, and `pvestatd`, which runs `vgs` for an
  LVM-thin storage, reported nothing for two minutes. Not the plugin's
  doing, and one more reason to keep host LVM off the namespaces.

## [1.4-3] - 2026-11-15

More of what the first run of `docs/TESTING.md` found in 1.4-1 (see 1.4-2),
from the sections run after 1.4-2 was built, and what a review of 1.4-2 and
of these fixes found: the copy-less disk handoff, the size of EFI disks, the
warning before a volume is full, the message of an API that cannot be
reached, and the README on TRIM. Install it instead of 1.4-1 or 1.4-2.

### Fixed

- **`ontapnvme-move` could stop half-way on a slow ONTAP**, with no signal
  sent. Under its lock the handoff has 38 s for its requests, and moves the
  namespace to the target storage's subsystem only with 23 s left: when the
  lookups, the detach from the consistency group and the rename before had
  taken more than 15 s, it stopped with the FlexVol renamed and the VM's
  configuration still naming the disk on the source storage (*"ONTAP time
  budget exhausted: not enough time left to move namespace ..."*), until the
  command was run again. On a lab (FAS2820, ONTAP 9.18.1P5) these two writes
  took 2 to 16 s over eight handoffs: one stopped, two more came within 3 s of
  it. The handoff now goes on by itself under a new lock, with a time budget
  of its own, up to three times, and says so (*"the handoff goes on with a
  time budget of its own (run 2 of 3)"*). Only for want of time: what ONTAP
  refuses is reported at once, as before, and the handoff does not go on
  beside a request ONTAP may still be carrying out or whose result it may not
  show yet (*"The handoff does not go on by itself: ..."*): the same command run
  again then finishes it. The client counts the writes whose outcome it does
  not know, also those that are only warned about or that ONTAP accepted as a
  job it could not follow. An error that ends a handoff whose volume is
  renamed says so (*"ONTAP has already renamed ..."*) whichever lock period it
  comes from.
- **A handoff could end as done with the disk in no consistency group.**
  When the time of its lock ran out at the join of the target storage's
  consistency group, or at the snapshot schedule after it, the request not
  sent was only warned about: the VM's configuration was rewritten, the
  disk left without the group's snapshots and without a schedule of its
  own, and a second run found nothing to do. These steps are now left to
  the next lock period, as the others are.
- **EFI disks keep the size of their variables again.** 1.4-2 gave every
  namespace 4 MiB at least, an EFI disk's included. The EFI disk of a
  running VM is moved or cloned by a mirror, and QEMU wants the target of a
  mirror to have the size of its source: the 128 or 528 KiB of the
  variables, whatever the disk under them. Only for a machine version of
  10.0 or later does PVE give QEMU that size for a larger target. For an
  older one (a VM not restarted since the upgrade to PVE 9, a Windows guest,
  whose machine version is fixed when it is created), `qm disk move <vmid>
  efidisk0 <storage>` and the full clone of the running VM onto the storage
  failed with *"Source and target image have different sizes"*. A request
  of 128 or 528 KiB is left as it is again, as in 1.4-1; any other below
  4 MiB, a restored TPM state above all, still gets 4 MiB. Found by review:
  1.4-2 had not been installed anywhere.
- **No warning before a volume that does not grow was full.** The plugin
  warns when a FlexVol passes 90 % of its autosize ceiling. ONTAP reports a
  ceiling for a volume whose autosize is off as well (120 % of its size):
  with `autosize 0`, a full volume stood at 83 % of it and nothing was said,
  while the guest's writes failed. Such a volume is now measured against its
  own space, and warned about when less than 10 % of it is left while its
  snapshots hold more than their reserve; without that it cannot fill up,
  being sized for its namespace. The warning and the description of the
  `autosize` option said that ONTAP takes the namespace offline when the
  volume is full: on ONTAP 9.18.1 it refused the writes instead (NVMe
  *Write Fault*, an I/O error in the guest, the VM not paused) and kept the
  namespace online, which is what they say now. Only the storage's own
  volumes are looked at: on a storage without a `storage_prefix`, the
  warning also came for volumes that other workloads keep on the SVM. A
  volume that was deleted is forgotten, so that a new one of its name is
  warned about in its turn.
- **`ontapnvme-move` left no trace on the node.** It runs in no task, and
  with its terminal gone its messages went nowhere: it now writes its
  outcome to the journal (`journalctl -t ontapnvme-move`), a handoff that
  did not complete included. When it fails after a signal it had answered
  with *"the handoff goes on to its end"*, it says that the signal is not
  why it stopped.

### Changed

- **An API that cannot be reached is said once.** The error quoted LWP's
  whole text: *"cannot reach ONTAP API at https://10.0.0.2 on GET /api/...:
  Can't connect to 10.0.0.2:443 (Connection refused) Connection refused at
  /usr/share/perl5/LWP/Protocol/http.pm line 49."*. It now ends after
  *"(Connection refused)"*: the repeat and the place in LWP's source are left
  out, also where the error is quoted in a warning (`pvesm remove` going
  ahead, pvestatd's journal). What OpenSSL says of a refused certificate is
  kept.

### Documentation

- README, *TRIM / discard*: rewritten from what a lab run measured on ONTAP
  9.18.1P5 with Proxmox VE 9.2. The section promised that zeros written by
  the guest were deallocated: ONTAP announces no NVMe Write Zeroes, and they
  are stored as data. It now also says that `fstrim` gave back about 95 % of
  a deleted file's space and not the rest; that a disk moved while its VM
  runs arrives fully allocated and gets no discard through until the VM has
  been stopped and started (a `zeroinit` node qemu-server leaves without the
  discard option); that a `fstrim` which succeeds proves nothing; and that
  space deallocation needs ONTAP 9.16.1.
- README, *Host LVM and the guests' volume groups*, and the test plan: when
  the plugin refuses a delete, the task of `pvesm free` ends in error with
  the reason but the command exits 0, as PVE's CLI does on any storage. A
  script has to read its output.
- README, *Recovering a deleted disk*: ONTAP's warning that a recovered
  volume brought online may slow its whole aggregate down for a while, and
  that the only disk of a VM comes back outside any consistency group, the
  VM's group having been deleted with it.
- README, *Capacity planning*: what a full volume did on the lab (NVMe
  *Write Fault*, an I/O error in the guest, the VM not paused, the guest's
  XFS shut down until it was mounted again).
- `docs/TESTING.md`: the move of a running VM's EFI disk under a machine
  version before 10.0 (section 12); what to do with a handoff that asks to
  be run again (section 11). README, `CONTRIBUTING.md` and the plan itself
  no longer say that it has never been run.

## [1.4-2] - 2026-11-15

Fixes what the first run of `docs/TESTING.md` found in 1.4-1, on a lab with
Proxmox VE 9.2 (qemu-server 9.2.11, libpve-storage-perl 9.1.13, swtpm 0.8.0)
and ONTAP 9.18.1P5. Install it instead of 1.4-1; coming from 1.3-x, the
upgrade notes of 1.4-1 below apply unchanged.

### Fixed

- **A TPM state restored from a backup could be lost at the VM's first
  stop.** 1.4-1 created every namespace at the requested size, and a restore
  asks for the size of the archived disk. For a TPM state backed up from a
  directory storage, that is what swtpm had written so far: 8704 bytes for a
  VM never started, 16896 once it has run. swtpm cannot extend its store on a
  block device. In the 12288-byte namespace of the first case it failed at
  the VM's first stop (`libtpms/tpm2: Entering failure mode` in
  `/run/qemu-server/<vmid>-swtpm.log`) and the next start made a new, empty
  TPM; the tasks ended `OK` and nothing was logged. The 20480 bytes of the
  second case kept the state, but a snapshot with RAM of the running VM could
  not save the TPM's (*"tpm-emulator: Getting the stateblob (type 2) failed
  with a TPM error 0x17"* in the journal) and a rollback to it could not load
  the VM's state, both tasks ending `OK`. A namespace now has 4 MiB at
  least: what PVE gives a TPM state on a block storage, and no more than the
  vma reader accepts above the archived size. A TPM state backed up from a
  block storage (4 MiB) or from this storage under an earlier release
  (20 MiB), a moved one and a new one were not affected.
- **Refusals came out garbled and cut short.** A message with an em dash
  lost its last 3 bytes and showed `â` and two control characters for the
  dash, in the output of `qm`, in the task log and in the GUI's task list:
  *"can't rollback, 'A1' is not most recent snapshot on 'labA:vm-9010-disk-0'
  â an ONTAP restore would delete the newer snapshot(s) B1 (delete them
  firs"*. Only the journal had it whole. PVE writes the error a task ends
  with using a character count where a byte count is due, which shows on
  every character outside ASCII. The messages of the plugin and of
  `ontapnvme-move` now hold ASCII only, and the dash is ` - `: *"... on
  'labA:vm-9010-disk-0' - an ONTAP restore would delete ..."*. A script that
  matches one of these messages across its dash needs the same change.
- **`pvesm remove` left the storage's files under `/run/ontapnvme`** on the
  node: its activation check, the stamps that rate-limit its warnings and
  sweeps, changes left to pvestatd. A storage added again under the same ID
  within the hour had its search for stranded volumes and for a prefix used
  twice put off by as much. The removal now deletes them on the node it runs
  on; the other nodes keep theirs until they expire or the node reboots.
- **A failed LIF discovery advised to set `ontap_portal`** whatever had
  failed, a wrong password included (*"... auto-discovery failed. Set
  'ontap_portal' or ensure NVMe/TCP data LIFs exist."*), with the cause in a
  separate warning. The error now ends with the cause (*"... auto-discovery
  failed: ONTAP API error (401) on GET /api/network/ip/interfaces ..."*), and
  the advice is kept for an SVM that has no NVMe/TCP data LIF. A node that
  goes on with the portals it knows says *"keeping the NVMe/TCP portals
  known so far: ..."* with that cause, at each try, a minute apart.

### Changed

- **Small disks get 4 MiB.** An EFI disk is a 4 MiB namespace, not one of the
  size of its OVMF variables (540672 bytes for `4m`, 131072 for `2m`), as
  its logical volume is on LVM: PVE gives QEMU the size of the variables, and
  the VM's configuration says `size=4M`. EFI disks created by 1.4-1 keep
  their size and work as before.
- **Rollback warnings end the task with `WARNINGS`.** That a rollback
  deleted newer ONTAP snapshots PVE did not take, or restored the disks one
  by one instead of the consistency group, was a line in the log of a task
  that ended `OK`. PVE now counts these warnings: the task ends `WARNINGS:
  <n>`, in the GUI's task list too, and each is written to the journal.

### Documentation

- `docs/TESTING.md`, where its first run could not follow it or could not
  see a failure: snapshot names of two characters or more (PVE refuses `qm
  snapshot <vmid> A`); test VMs destroyed without `--purge`, which rewrites
  the cluster's `jobs.cfg`, `replication.cfg` and `vzdump.cron`; the sizes
  above; a check that a restored TPM state survives the VM's stop, which
  section 1 could not see; the cloud-init step of section 2 on a stopped VM;
  the status a rollback that warns ends with; the `301` of the connection
  probe in the smoke test's output; the interrupted backup of section 8,
  where a plain `kill` leaves nothing behind and a task killed without
  cleanup needs `qm unlock` first.
- README: a refusal by the account's role comes with a `403` on ONTAP
  9.18.1, not the `401` of the examples; *Scaling limits* says how many
  operations started together on a storage a lab got through the 90 s wait
  for its lock (nine, the last after 88.7 s).
- README, *ONTAP prerequisites*: an SVM made with `vserver create` on the
  CLI may not allow NVMe. `vserver nvme create` is then refused until
  `vserver add-protocols -vserver <svm> -protocols nvme` has run.
- The upgrade note of 1.4-1 on existing EFI and TPM state disks said that
  their backups restore at 20 MiB. A TPM state does; the backup of an EFI
  disk holds only its OVMF variables and restores into 4 MiB.

### Upgrade notes

- **A VM with a TPM that 1.4-1 restored** from a backup made while its TPM
  state was a file (a directory storage; NFS and CIFS storages hold it as a
  file too): restore it again with 1.4-2. Its state sits in a namespace of a
  few KiB (`pvesm list <storage> --vmid <vmid>` shows 12288 or 20480 bytes),
  where it is lost at the VM's first stop or has next to no room to grow.

## [1.4-1] - 2026-10-08

Correctness and operability release. Several operations that earlier releases
allowed although they could silently lose snapshots or data are now refused;
host registration, NVMe/TCP path handling, DH-HMAC-CHAP and TLS were
reworked; failures say what went wrong and where. It also corrects claims made
in the notes of earlier releases (marked below). **Read the Upgrade notes at
the end of this entry before installing.**

The changes are covered by a new unit test suite that runs against an
in-memory model of the ONTAP REST API, not against a real ONTAP or Proxmox VE
node. 1.4-1 has not been through `docs/TESTING.md`, the new functional plan
for a lab: run it on yours before production.

### Fixed

- **Rolling back past newer snapshots destroyed them silently.** An ONTAP
  restore (CG or volume) deletes every snapshot newer than the one it
  restores, while the VM config kept listing them: a later rollback to one of
  them failed after the VM had been stopped, and deleting one reported
  success without doing anything. Such a rollback is now refused, as PVE does
  on ZFS (see Upgrade notes). A multi-disk VM's consistency group is restored
  once per rollback instead of once per disk.
- **Cloning from a snapshot copied the live disk.** `qm clone --snapname`
  (a full clone) passed PVE's checks and copied the current state of the disk,
  read crash-inconsistently if the VM was running, instead of the snapshot; a
  linked clone from a snapshot failed late. It is now refused up front (see
  Upgrade notes).
- **A leftover snapshot was taken for a new one.** When ONTAP already held a
  `pve_snap_<name>` (a forced or failed delete, one made by hand or inherited
  by a FlexClone), `qm snapshot <name>` recorded it as new, and a rollback
  restored that older state. It is now refused with the snapshot's location,
  its creation time and the remedy (delete it on ONTAP, or use another name).
- **A consistency group reported without members lost its snapshots.** A CG
  reply without a `volumes` list was taken for an empty CG: the clean-up
  after a disk delete, and the hourly sweep on every node, purged every
  `pve_snap_*` snapshot and deleted the CG; adopting it for a new disk purged
  its snapshots too. A CG is now only treated as empty when the VM has no disk
  volume left under the storage's prefix; when the volumes cannot be listed,
  nothing is purged. A cloud-init drive keeps such a CG from being deleted,
  but not from being adopted: the first disk of a new VM that reuses the
  VMID still purges the earlier owner's snapshots when the VM's cloud-init
  drive was allocated before it.
- **Deleted disks could not be recovered from the recovery queue.** The 1.3-1
  notes called disks deleted with `force_delete 0` admin-recoverable, but the
  namespace was deleted before its FlexVol, so the queue held an empty volume.
  The FlexVol is now deleted with the namespace inside, and the README
  describes how to recover it. When ONTAP refuses the volume delete, the
  subsystem maps and the CG membership are put back and the disk stays
  usable; before, a template pinned by a queued linked clone lost its
  namespace while keeping `pve_base`.
- **A deleted disk could be reported as not deleted.** When the VM's
  consistency group could not be read after its volume was deleted (a 503,
  or a slow delete that used up the operation's time), `pvesm free` and the
  GUI's Remove failed although the disk was gone, and PVE kept listing it.
  The CG clean-up after the delete now only warns; `pvestatd`'s hourly sweep
  removes the CG once it is empty.
- **A reassigned disk or a new template could be reported as failed after
  ONTAP renamed it.** `qm disk move --target-vmid` and `qm template` failed
  when a consistency-group or snapshot-schedule step after the rename failed
  (a 503, or a slow rename that used up the operation's time), and PVE kept
  a volume name ONTAP no longer had. Once the volume is renamed, these steps
  only warn, each saying what is left to do (adding the disk to the target
  VM's consistency group on ONTAP, `pvesm set --snapshot_policy`, or
  nothing for an empty CG, which `pvestatd`'s hourly sweep removes); the new
  name is returned.
- **VM starts during a management-API outage.** The 1.3-1 notes said VM starts
  and migrations survive an outage of the ONTAP management API. They did not:
  `check_connection`, which PVE calls first, failed on the REST probe,
  activation asked ONTAP for the subsystem and host entry, `path()` looked the
  namespace up over REST (its cache is empty in the fresh process of every VM
  start), and a cloud-init drive needed `volume_size_info`, over REST too. Now
  a node that still has a live NVMe/TCP connection to the storage's subsystem
  keeps the storage usable for VMs: devices are found in-band from `nvme
  netapp ontapdevices` (SVM, volume and subsystem must match, and exactly one
  namespace UUID; anything ambiguous is refused), and the size of a disk
  comes from the node's device. VMs, cloud-init drives included, can start,
  migrate in and be recovered by HA on such nodes. The storage shows inactive
  with the reason, and everything that needs ONTAP fails with *"cannot reach
  ONTAP API"* until it answers. A node without a live connection (one rebooted
  during the outage) still cannot activate the storage.
- **Bidirectional DH-HMAC-CHAP never connected** (since 1.1-1). With
  `nvme_dhchap_ctrl_secret` set, every connect ran `nvme connect-all
  --dhchap-ctrl-secret`, an option no nvme-cli release accepts on that
  command; the failure was only a warning, and a node that rebooted or lost a
  path could not connect, ending in *"not visible on this node after fabric
  rescan"*. Each portal without a path is now connected to the subsystem by
  NQN with `nvme connect -t tcp -a <portal> -s 4420 -n <subsystem NQN>
  --dhchap-secret ... --dhchap-ctrl-secret ...`, never falling back to a
  connection without the controller secret.
- **A disk name could resolve to another VM's disk.** Each process cached
  the namespace UUID of every volume name it had resolved, and activation
  and `path()` answered from it without asking ONTAP again; only the process
  that renamed a volume dropped its entry, and every task forked from a
  long-lived `pvedaemon` worker inherited the worker's. A disk reassigned to
  another VM (a renamed volume, which keeps its namespace and map) and a new
  disk created under the old name then made a VM start in such a task hand
  the other VM's disk to QEMU. Activation now always resolves the name again
  (by REST, or in-band by volume name while the API is down) and refreshes
  the entry; `path()` trusts only an entry its own process wrote less than a
  minute ago, or a disk it just created; a forked task never trusts its
  parent's entries.
- **NVMe/TCP-TLS without a controller secret never connected** (since 1.1-1).
  `nvme connect-all --tls` also runs the TLS handshake with the portal's
  discovery controller, which needs a PSK for the discovery NQN that neither
  ONTAP nor the node has: the discovery failed and no path came up. With
  `nvme_tls`, each portal is now connected to the subsystem by NQN like with
  a controller secret (`nvme connect -t tcp -a <portal> -s 4420 -n
  <subsystem NQN> ... --tls`); with `ontap_portal`/`ontap_portal2` set, only
  those portals get a path. The connect names the PSK the TLS pre-flight
  found by its key serial (`--tls-key 0x<serial>`): the kernel's own lookup
  matches the start of a key's description, so the PSK of another subsystem
  whose name begins with this one's (`pve` and `pve2`) could be taken. A
  controller keeps that key for its reconnects (see the rotation steps in
  the README).
- **NVMe/TCP-TLS never loaded the configured PSK** (since 1.1-1). Activation
  ran `nvme gen-tls-key --psk`, an option nvme-cli does not have, and threw
  its error away; the remedy it printed, and the README's, `nvme gen-tls-key
  --insert`, inserts a random key ONTAP does not know; the TLS pre-flight
  accepted any NVMe PSK in the keyring. The configured PSK is now loaded with
  `nvme check-tls-key --identity 1 --keyring .nvme --hostnqn <node>
  --subsysnqn <subsystem> --keydata ... --insert`, only when the keyring has no
  usable key for this node and subsystem or the host entry was just added;
  the pre-flight checks for that key and reloads it when it is gone. The key
  uses TLS identity version 1 (`NVMe1R0x ... <digest>`), not nvme-cli's default
  version 0, which NetApp's host documentation says ONTAP does not support; a
  version-0 key loaded by hand counts for nothing and a version-1 key is
  loaded next to it. When the host entry was just added, older version-1 keys
  for the node and subsystem (another PSK) are revoked after the new one is
  loaded, with `nvme tls-key --revoke`, so the kernel cannot pick a stale
  one. Only keys owned by root count (see Security). Failures show
  nvme-cli's message (redacted) and the exact command to run, at most
  hourly.
- **`nvme_tls` without `nvme_tls_psk` connected without TLS.** TLS is only
  used with a PSK, but `pvesm add`/`set` accepted `nvme_tls` alone, and the
  TLS pre-flight then failed, telling the operator to load "the configured
  key" by hand: with any key loaded that way, it passed, and every connection
  went without TLS. `pvesm add` and `pvesm set` now refuse `nvme_tls` without
  `nvme_tls_psk` (also a PSK deleted while `nvme_tls` stays, except on
  storage API 12, whose update hook is not told whether `nvme_tls` is
  deleted with it: there such a delete is only warned about, and
  `--nvme_tls 0 --delete nvme_tls_psk` is the form that is checked). A
  storage configured so before keeps working as it did (see Upgrade notes).
- **Activation deleted and re-added this node's host entry.** On every
  `pvestatd` poll and VM start, a host entry whose DH-HMAC-CHAP or TLS
  settings differed from the storage's was deleted and posted again, cutting
  the node off every namespace of the subsystem meanwhile, with no fallback
  when ONTAP refused the new settings; storages sharing a subsystem with
  different settings did this back and forth. Registration is now additive
  only (see Upgrade notes). The 1.3-1 warning about a *"host-NQN
  re-registration window"* no longer applies.
- **The host lookup asked for the `dh_hmac_chap` and `tls` fields even with no
  NVMe authentication configured.** ONTAP releases without these fields
  refuse a request for them (HTTP 400), which failed activation. They are now
  only requested when CHAP or TLS is configured, and the host is looked up
  again without them when ONTAP refuses them.
- **`.vma` restores of OVMF and TPM VMs failed.** Every namespace was raised to
  20 MiB, so a 528 KiB EFI disk or a 4 MiB TPM state disk restored from a
  `.vma` backup got a target more than 4 MiB larger than the archived device,
  which the vma reader refuses. Namespaces are now created at the requested
  size rounded up to 4 KiB (since 1.4-3: and at least 4 MiB, an EFI disk
  excepted); 20 MiB is the minimum of the FlexVol only. The 1.0-5 note
  naming 20 MiB as ONTAP's minimum namespace size was wrong: that minimum is
  4096 bytes.
- **Disk resize.** The namespace grew before its FlexVol, so a failed FlexVol
  grow (only a warning) left the namespace larger than its container; the
  FlexVol was set without reading it, which could shrink one autosize had
  grown and lower its autosize ceiling; and nothing waited for the node to see
  the new size, so QEMU's `block_resize` could fail with *"Cannot grow device
  files"*. Now the ceiling is raised (never lowered), the FlexVol grown (a
  failure aborts with the disk unchanged), then the namespace; the node waits
  up to 15 s for its device to show the new size, forcing `nvme ns-rescan`
  after 2 s (without native multipath, for each path's device, as the VM may
  have been given any of them).
- **RAM-state volumes blocked rollbacks.** `vm-<vmid>-state-*` volumes
  (`qm snapshot --vmstate`, hibernation) joined the VM's consistency group, so
  the CG restore guard refused a rollback to any snapshot older than the
  newest RAM snapshot. They now stay out of the CG, with no schedule, and no
  snapshot reserve unless `snapshot_reserve` is set; for ones earlier
  releases put in a CG, see Upgrade notes.
- **A cloud-init drive blocked rollbacks** (since 1.0-5, which put
  `vm-<vmid>-cloudinit` in the VM's consistency group). PVE never snapshots
  a cloud-init drive (a CD-ROM drive, written again at every VM start), so
  one added or re-created after a snapshot was a CG member that snapshot did
  not cover, and the CG restore guard refused every rollback to it (*"does
  not cover current member volume(s) ..._cloudinit"*). Cloud-init drives now
  stay out of the CG, with no schedule, and no snapshot reserve unless
  `snapshot_reserve` is set, like RAM state; ones earlier releases put in a
  CG are handled like RAM-state members (see Upgrade notes).
- **A CG rollback refused for what its snapshot covers left the VM stopped
  and locked.** The checks of a consistency-group snapshot (a disk added to
  the CG after it, a snapshot ONTAP marks partial without saying what it
  covers) ran only once PVE had stopped the VM and set `lock: rollback`. They
  now run when PVE checks whether the rollback is possible, before it stops
  the VM. A snapshot ONTAP marks partial although it covers every current
  member (a member joined the CG after it and has left since: a RAM-state
  volume of an earlier release freed, a disk added and deleted, a failed disk
  delete that put the disk back) was refused too: each disk is now restored
  from its own copy of the snapshot. A disk-by-disk restore is refused up
  front when a disk has no copy of its own, instead of stopping half-way.
  Those copies are looked up when PVE checks the rollback, outside the VM's
  lock, also for a CG ONTAP may then refuse to restore: the restore keeps
  the lock's time for itself, whatever the number of disks.
- **Templates without `pve_base` failed every linked clone** (interrupted
  templating, or snapshot autodelete). The first linked clone now takes the
  snapshot, under the template's lock, with a warning.
- **Freeing a volume without a device was impossible.** Since 1.3-1, `path()`
  died for a namespace missing or offline on ONTAP, or a device that did not
  show up. PVE also calls it from the content delete API (`pvesm free`, the
  GUI's Remove), `qm rescan` and `qm destroy`: such a disk could not be freed
  (the stranded-object sweep's own `pvesm free` remedy included), one offline
  namespace aborted `qm rescan`, and `qm destroy` silently left the volume on
  ONTAP. See Changed for the new split between `path()` and
  `activate_volume`. A disk in use on the deleting node is now kept on
  purpose, a `qm destroy` included (see Upgrade notes).
- **Lost NVMe/TCP paths were never reconnected.** Activation was satisfied by
  any controller on one of the storage's portal addresses, whatever its
  subsystem or state (the 1.3-1 portal-address check did not look at the
  subsystem): a path lost for good, never made, or reached only by another
  storage's subsystem was not reconnected while another path was up. Where it
  did connect, a dead portal cost up to 30 s of `nvme connect-all` on every
  poll and VM start. Paths are now read from sysfs per subsystem NQN and each
  missing portal is connected on its own: at most once a minute per portal
  and node, after a 2 s TCP probe, for at most 10 s per activation once a path
  is up. Missing paths are reported hourly with the reason per portal, and
  nvme-cli's error is kept.
- **Portal changes needed daemon restarts.** The portal list, configured or
  discovered, was cached for the life of each process: after `pvesm set
  --ontap_portal`, a DNS change or a LIF change on ONTAP, every daemon on
  every node kept the old addresses. It now follows the configuration at the
  next activation and is refreshed every 10 minutes, keeping the last list
  while ONTAP does not answer.
- **A new namespace the node missed stayed invisible.** The "fabric
  rescan" after an allocation or a linked clone, and in `path()`, ran `nvme
  connect-all`, which never rescans namespaces on existing controllers; a
  portal that could not be reached made the allocation fail after the disk had
  been created, outside its clean-up. Now `nvme ns-rescan` runs on this
  storage's live controllers only, when the namespace has not appeared within
  a second; a failed connect is a warning.
- **NVMe connect failures were hidden.** `path()` waited 15 s and reported
  *"not visible ... after fabric rescan"*; when the node has no path and the
  connect failed, the error now carries nvme-cli's message (redacted) at once.
- **Writes slower than 30 s were reported as failed while ONTAP completed
  them.** They asked ONTAP to hold its reply for up to 120 s (the 1.1-1 notes'
  "complete inline") while the HTTP client gave up after 30 s: *"cannot reach
  ONTAP API ... read timeout"*, and `ontapnvme-move` reported the volume move as
  not started. Writes now ask for an answer within 30 s, wait 45 s for it and
  follow a still-running job for up to 120 s; the volume move gets its job at
  once.
- **Work under a pmxcfs lock was cut by its 60 s alarm.** REST calls made under
  PVE's storage lock or the plugin's per-VM lock could take far longer; the
  alarm surfaced as an API error that an inner `eval` swallowed, and a
  rollback then ran with no limit. These operations now stop sending REST
  calls after 38 s. The rollback of a failed allocation, clone or disk delete
  has 20 s of its own, or what is left of 58 s after the operation started
  if more, and so has the restore of a snapshot rollback, which leaves
  nothing to roll back; while an operation's writes are only sent with 16 s
  left, to wait for ONTAP's answer, a rollback's go out until 3 s before its
  end (its lookup checks what they did), and it is retried once after a 2 s
  pause only while its writes can still be sent. The consistency-group steps
  of an allocation or linked clone get 38 s of their own once the VM's lock
  is held (ending at most 95 s after the operation started): when that is
  not enough for the disk to join its VM's CG, the operation fails and is
  rolled back rather than leave the disk outside the CG with no schedule.
  When the disk may have joined the CG before the failure, that rollback
  takes it back out before deleting its volume (a CG created for it alone is
  deleted instead), in at most 8 s of the rollback's time, and names the CG to
  check when it cannot: a CG listing a deleted volume is never reaped, and
  the VM's disks could no longer be rolled back to its earlier snapshots. A
  failure to set the new disk's own snapshot schedule afterwards is a
  warning only.
  A volume delete takes the volume offline only with time left to delete it,
  and one that fails brings it back online with whatever time is left; when
  even that fails it says so (unless ONTAP no longer knows the volume: the
  delete then most likely took effect), and a disk delete then brings the
  volume online in its clean-up. `pvesm add` stops sending REST calls 35 s
  after it starts, leaving the activation PVE runs next under the same lock
  its own 20 s; its aggregate check and search for volumes already named
  like the storage's share at most 10 s, leaving the subsystem and host
  entry steps two lookups at the speed ONTAP answered the first one and
  the time a write needs, and are skipped with a warning when ONTAP is too
  slow to leave them 3 s. A host entry the add's time no longer lets be
  sent is left, with a warning, to the activation that follows, which adds
  it within the add's 55 s under the lock, its write included, and
  otherwise fails the add, saying to retry when ONTAP answers faster,
  rather than running into pmxcfs's alarm. The lock's alarm is no longer
  taken there for a lookup ONTAP could not answer.
- **The rollback of a failed allocation assumed success.** A clean-up lookup
  that failed counted as "volume gone", and the unmap and delete errors were
  swallowed. Only an answer without the volume ends it now; otherwise the
  error says the clean-up could not be verified, with each step's reason,
  and whether its last delete attempt left the volume offline, where the
  hourly check for stranded objects does not look.
- **Lookups right after a create** (volume, namespace, linked clone,
  consistency group) were single-shot and could miss the new object on a busy
  ONTAP, failing a linked clone or leaving the namespace and FlexVol behind.
  They are retried for a few seconds (longer with `svm_scoped`); errors are
  not retried, and no pause is made past the operation's 38 s, so that its
  rollback still ends before the lock's alarm. A failed allocation is always
  rolled back.
- **`pvesm alloc` with another VM's disk name** (`pvesm alloc <storage> 100
  vm-200-disk-5 1G`) put the disk into VM 100's consistency group. It is now
  refused: *"illegal name '...' - should be 'vm-<vmid>-*'"*.
- **A FlexVol left without a namespace blocked a VM's new disks.** The name
  picker did not see it, so every later allocation, linked clone or reassign
  for that VM failed on ONTAP's duplicate name. New names now skip it.
- **`volume_size_info`** ignored PVE's timeout and returned 0 for a missing
  namespace, which could record `size=0` in a VM config or import 0 bytes. It
  is now bounded by PVE's timeout (at least 10 s) and fails on a missing
  namespace.
- **Backups using the storage for fleecing failed** with *"invalid namespace
  name"* (see Added).
- **`qm disk move --target-vmid` of a linked clone** dropped the
  `base-<B>-disk-<J>/` prefix of its volume ID, so `qm rescan` added the disk
  again as an unused one (see Upgrade notes for configs affected earlier).
- **`pvesm set --snapshot_policy` / `--snapshot_autodelete` could hold the
  cluster-wide `storage.cfg` lock for minutes** on large storages, failing
  every other storage change in the cluster. The reconcile now works at most
  20 s inside the lock, waits at most 5 s for a busy VM, changes only the
  objects that differ (skipping, from ONTAP's listings, those already so, so
  that each run goes on where the last one stopped), and leaves the rest to
  `pvestatd` on that node, outside the lock: once a minute it starts changes
  for up to 20 s, each with the time ONTAP has to answer it (a run takes at
  most about 36 s; its journal says when it is done, and warns hourly about
  a reconcile still not done after 30 minutes). It does so only from a
  configuration that has the new value: one read before the change was
  saved would have turned the objects back. Without it after 5 minutes (the
  change was not saved), the objects are brought to the configuration. What
  the hook finished is checked by that `pvestatd` too once the change is
  saved, and once more a minute later when that check came within about
  36 s of the change, as a run still working from the value saved before
  (on that node or another) can turn objects back meanwhile; such a run
  reads `storage.cfg` again before each change and stops once it holds
  another value, so that only a change it was already sending can land
  after the first check. The checks are quiet unless they change
  something. Running the same `pvesm set` again goes on too. On PVE
  releases with storage API 12, whose update hook gets only the new values,
  setting these options now reconciles at all. That hook is not told about a
  `--delete` of them: `pvestatd` on the node where the change was made
  reconciles it once the saved configuration shows it (an update that only
  might be one costs nothing on ONTAP), and `--snapshot_policy none` or
  `--snapshot_autodelete 0` applies it at once.
- **`ontapnvme-move` to a storage with another NVMe subsystem** left the
  namespace mapped to the source storage's subsystem only: nodes registered
  only on the target's could not start the VM. The namespace is now mapped to
  the target's subsystem before the VM config is rewritten. One mapped to a
  third subsystem, a target subsystem missing on ONTAP and a disk in use on
  this node are refused before the FlexVol is renamed; a failure after the
  rename says that running the same command again finishes the handoff. The
  unmap is only sent with enough of the lock's time left for the map that
  follows; a failed map is undone with a time budget of its own, and when
  that fails too, the warning says where ONTAP shows the namespace mapped.
  A device of the namespace left under the old subsystem (a change
  notification the node missed) is rescanned away, by the helper on its own
  node and by the disk's activation on the others, which no longer hands it
  to a VM once ONTAP's maps show it stale: its I/O fails, and the kernel
  adds the device through the new subsystem only once it is gone. Every
  controller of the old subsystem is asked to rescan, as without native
  multipath (`nvme_core.multipath=N`) each path is a device of its own.
  The disk leaves the VM's consistency group just before the rename, only
  with the lock's time left for both writes, and its CG job may not use the
  rename's. The detach is sent until a few seconds before its share runs
  out, so that a handoff is refused (with nothing changed) only when the
  lookups before took more than about 18 s of the lock's 38 s; when the
  detach or the rename fails, ONTAP is asked what was done: a disk renamed
  after all gets the same "run it again" hint, and one renamed by neither
  is put back in its consistency group (or, failing that, given the
  storage's snapshot policy of its own, and said). A rename ONTAP may still
  carry out (its job not followed to the end, its reply lost) leaves the
  disk out of the group with that policy instead, as a disk put back and
  then renamed would stay in the source's group under the target's name,
  and a detach ONTAP may still carry out (its reply cut off once accepted,
  or a job an SVM-scoped account cannot read) is no longer reported as
  "nothing was changed": the error says that running the handoff again
  finishes it either way. Before, such a disk was left outside its
  consistency group, with no snapshot schedule and nothing said.
- **A consistency-group detach whose outcome is unknown was taken for
  ONTAP's refusal** and blamed on ONTAP before 9.12.1: a request the time
  budget did not let be sent, a job that outlived it or could not be
  followed, or a reply that never came. Deleting a disk, converting it to a
  template and reassigning it then went on as if the disk were still a
  member. They now fail instead, before the delete or rename, saying that
  ONTAP may still take the disk out of its CG and that running the
  operation again finishes it; only ONTAP's refusal (an HTTP error or a
  failed job) is warned about as before, the version hint only for an HTTP
  error. A reassign to another VM (`qm disk move ... --target-vmid`) whose
  rename fails once the disk left its CG, or whose detach outcome is
  unknown, is handled as the handoff's (see `ontapnvme-move` above): ONTAP
  is asked what was done, a disk renamed after all (a reply lost) is the
  target VM's, and one renamed by neither is put back in its CG (or given
  the storage's snapshot policy of its own, and said), unless ONTAP may
  still rename it: the error then also says what to do once it does
  (`qm rescan --vmid <target>`), as a reassign run again would no longer
  find it; a reassign whose lock wait and lookups left too little time for
  both writes is refused with nothing changed. Before, such a disk was left
  outside its CG, with no snapshot schedule and nothing said.
- **`ontapnvme-move` took the VM's config lock only for the config
  rewrite**, once the ONTAP side was done, and checked neither a lock in the
  config nor the target storage: a backup of the stopped VM, an offline
  migration or a snapshot could run during the handoff (a migration then left
  the config on the other node naming the volume by the name ONTAP had just
  changed), and a disk could be handed to a storage disabled or not
  available on this node, which `qm disk move` refuses. The helper now holds
  the VM's config lock from its checks to the rewrite, and refuses a locked
  VM (*"VM is locked (backup)"*) and such a target storage before anything
  changes. A config write that fails after the ONTAP side says that running
  the same command again finishes it.
- **Running `ontapnvme-move` again reported the data as left behind.** A run
  again after a failure (past the rename, or of the config write) asked
  ONTAP once more for the volume move to the target's aggregate, although
  the first run had started it or the data was there already; ONTAP is
  expected to refuse that, and the helper then said *"volume move could not
  be started ... its data remains on the source aggregate"* and *"data was not
  relocated"*. The helper now reads where the volume is first: a move to the
  target's aggregate under way goes on and is said to, a volume already on
  it is said to be there, and nothing is requested in either case (nor
  while a move to another aggregate is under way, which is warned about).
  A move found paused, or waiting for its cutover, may not finish by
  itself: it is said to wait on ONTAP, with the command to run there.
  When ONTAP does not say where the volume is, the move is requested as
  before, and a refusal then names `volume move show` instead of claiming
  where the data is. The outcome is printed before the config rewrite, so
  that a failed rewrite does not hide it. The warning about a failed move
  job names cluster-scoped credentials only for an `svm_scoped` storage.
- **`ontapnvme-move` could stop half-way without saying so.** Ctrl-C, a
  `kill` or a dropped SSH session stopped the helper wherever it was, also
  after ONTAP had renamed the volume and before the VM config was
  rewritten: the VM then could not start, and nothing said to run the
  command again. From the start of the handoff to the config rewrite, these
  signals are now noted (the helper says at once that it goes on, for
  Ctrl-C and `kill`) and the run goes on to its end, then says that it was
  interrupted. A noted signal does not cut short the pauses between the
  retries of a lookup either, so that a new consistency group ONTAP lists a
  few seconds late is still found. Ctrl-Z is ignored over the same span, by
  the helper and the commands it runs: a run suspended there, its locks
  held, failed half-way when resumed after its cluster lock's minute was
  up. A run killed outright (`kill -9`), or suspended with `kill -STOP`
  that long, still has to be run again (see the README).
- `ontapnvme-move --help` printed its usage twice, on stderr, and failed
  (exit code 255). It now prints it once, on stdout, and succeeds; a bad
  option or a missing argument still fails.
- **Activation could stall `pvestatd`.** The 10 s `status()` bound of 1.3-1
  did not cover activation, which PVE runs first: its requests waited up to
  30 s each, with no limit on their sum, on every poll and VM start.
  Activation's requests now wait at most 10 s each and 20 s together, and a
  successful check is reused for 10 minutes (see Changed).
- **Housekeeping ran on the VM start path.** The hourly stranded-object sweep
  ran inline in nearly every VM start, migration and task process, its rate
  limit being per process, and its warnings landed in unrelated task logs. It
  now runs from `status()` (see Changed).
- **ONTAP REST replies misread.** A redirect (3xx) was returned as an empty
  success, and a 2xx reply that was not JSON (a proxy or portal page) as "no
  records", so lookups reported "not found" and writes success without
  effect; both are errors now. A 401 replaced ONTAP's message with
  *"authentication failed"*. Unmapping an already-unmapped namespace was not
  recognised from ONTAP's error code 4. Listings could loop on a repeated
  next-page link.
- **`pvesm remove` deleted the credentials on any listing error**, a 401
  included, leaving the disks on ONTAP without credentials to manage them.
  It now refuses when ONTAP answers with an HTTP error, saying how to fix the
  account or remove the storage by hand (for a server error, as during a
  takeover, or a busy ONTAP, to retry later instead), and when the listing
  does not finish in the 40 s it gets under PVE's lock on `storage.cfg` (a
  slow ONTAP, a connection opened and left without an answer). It still
  proceeds, with a warning, when no connection to the management API can be
  opened, twice a second apart.
- **A refused or failed `pvesm add` left secret files** under
  `/etc/pve/priv/storage/` behind.
- **Deleting an NVMe secret kept it in use on storage API 12** (PVE 9.0 with
  libpve-storage-perl before 9.0.16; since 1.1-2, whose notes said a delete
  removes the file). `pvesm set --delete nvme_dhchap_secret`,
  `nvme_dhchap_ctrl_secret` or `nvme_tls_psk` left its file, so connects and
  new host entries went on using the secret. The file is now deleted on
  every storage API version. A file left by an earlier delete has to be
  removed by hand: `rm /etc/pve/priv/storage/<storage>.dhchap` (`.dhchapc`,
  `.tlspsk`), then follow the host-entry procedure of the warning.
- **A mistyped aggregate left a storage silently inactive** (cluster mode), or
  looking fine until every disk creation failed (`svm_scoped`). It is now
  checked at `pvesm add` (see Added), and `status()` logs why a cluster-mode
  storage stays inactive.
- **An `mgmt_ip` host name such as `svm1.25lab` failed with an unexplained
  HTML 400**: ONTAP's web server rejects a host name whose last label does not
  start with a letter. `pvesm add` and `pvesm set` refuse it with the reason;
  existing configurations get an hourly warning.
- **Another storage plugin defining `debug`, `nvme_dhchap_secret` or
  `nvme_dhchap_ctrl_secret` stopped `PVE::Storage` from loading** on the node
  (no `pvesm`, `qm`, GUI or `pvestatd`). A definition of the same type is now
  shared (see Upgrade notes).
- **Every load of `PVE::Storage` warned "implementing an older storage API"**
  on libpve-storage-perl 9.1.12: the plugin now supports storage API
  version 16.
- `filesystem_path()` and `rename_snapshot()` are refused with the reason,
  instead of a misleading *"password required"* or the base class's file
  rename. No current PVE path calls them.
- Snapshot autodelete warns when it cannot find a new volume, instead of
  skipping it silently.
- **Deletes that bypass the recovery queue on ONTAP before 9.12.** ONTAP's
  REST reference introduces the `force` argument of a volume delete with
  9.12, and an earlier release is expected to refuse it as an unknown
  argument (not checked on such a cluster): with `force_delete 1`, in the
  clean-up of a failed allocation, and for every backup fleecing image, the
  delete failed, and a fleecing image left behind blocked the VM's next
  fleecing backup. A delete ONTAP refuses for that reason is now sent again
  without the argument while the volume is still offline: the volume then
  waits in the recovery queue for the SVM's retention period, keeping its
  space, and the first one in a process says so with the
  `volume recovery-queue purge` command that frees it.
- **Disk operations started together on the storage failed with *"got lock
  request timeout"*.** PVE waits at most 10 s for its cluster-wide lock on a
  shared storage, which every allocation, delete, clone and rename takes,
  while an operation here holds it for the REST calls it makes to ONTAP: a
  bulk clone, or disks created on several nodes at once, failed while ONTAP
  was only busy. The plugin now waits up to 90 s for that lock (a caller
  that names a wait keeps it).
- **`pvesm set` with an NVMe secret, the TLS PSK or the password both given
  and deleted** (`--nvme_dhchap_secret ... --delete nvme_dhchap_secret`) saved
  the secret and then removed its file, without a word (the password got
  the *"cannot be deleted"* refusal). PVE refuses that for every other
  option; the plugin now refuses it for these, before anything is changed.
- **A TLS storage on a node with nvme-cli 3** could not load its PSK into the
  kernel keyring: nvme-cli 3.0 dropped `check-tls-key --insert`. The plugin
  reads nvme-cli's version (`nvme version`) and uses `nvme keys
  insert-tls-psk` and `nvme keys revoke` from 3.0 on. PVE 9 ships nvme-cli 2,
  whose commands are unchanged; the plugin has not been run with nvme-cli 3.

### Changed

- **`storage_prefix` is fixed** once the storage is created, and validated at
  `pvesm add`. **`mgmt_ip` and `username` can now be changed** with `pvesm
  set`; changes to them, `verify_ssl`, `svm_scoped` or the password are tried
  on ONTAP first (see Upgrade notes). Like `pvesm add`, `pvesm set` refuses to
  turn `svm_scoped` on without `svm_capacity`, and to delete `svm_capacity`
  from an `svm_scoped` storage; one created without it before 1.3-1 keeps
  working, with the activation warning.
- **Disk sizes.** New namespaces get exactly the requested size, rounded up to
  4 KiB (since 1.4-3: and at least 4 MiB, an EFI disk excepted). The FlexVol
  is `namespace * 1.05 / (1 - snapshot reserve %)`, at least 20 MiB, so the
  namespace and 5 % WAFL headroom fit outside the snapshot reserve: about
  5.3 % larger than before with the 5 % reserve a `snapshot_policy` brings
  by default, unchanged without a reserve. The pre-allocation space check
  uses that size.
- **Resize** refuses a smaller size (*"shrinking disks is not supported"*),
  never shrinks a FlexVol or lowers its autosize ceiling, and fails a running
  VM's resize when its device does not show the new size within 15 s, with the
  recovery steps (`qm rescan`, then restart the VM); ONTAP already holds the
  new size then.
- **`path()` and volume activation.** `path()` no longer fails for a volume
  whose name parses: it warns and returns a placeholder,
  `/dev/ontapnvme-unavailable/<storeid>/<volume>`, which QEMU is never given.
  `activate_volume`, which PVE runs before it uses a disk (VM start,
  migration, clone, move, backup), makes the checks `path()` made, with the
  same messages: the 1.3-1 change "`path()` fails loudly" now applies to
  volume activation. A VM whose cloud-init volume is missing on ONTAP
  (removed outside PVE) no longer fails every start: qemu-server asks
  `path()` for that drive before activating it, so the first start creates
  the volume but still fails on the placeholder (*No such file or
  directory*), and the next one works.
- **Activation.**
  - A successful check of the subsystem and of this node's host entry is
    remembered for 10 minutes in `/run/ontapnvme/<storeid>`, shared by every
    process of the node: steady-state polls and VM starts send no
    authenticated REST request from activation. Changing the settings or
    secrets on any node, a failed connect, a storage update or removal, and
    a reboot discard it.
  - Devices are found by namespace UUID in sysfs first; `nvme netapp
    ontapdevices` (which sends I/O to every NVMe device of the node) only as
    a fallback, by UUID only. `nvme list` is no longer used.
- **Housekeeping from `status()`, once per node.** The hourly stranded-object
  sweep, the 5-minute autosize-ceiling sweep and the hourly search for
  storages sharing the prefix run from `status()` (`pvestatd`, `pvesm status`,
  the GUI), at most once per period on each node, coordinated through stamp
  files under `/run/ontapnvme`. Their warnings go to the journal (mostly
  `pvestatd`'s), not to VM task logs. The sweep is limited to 20 s, waits at
  most 5 s for a VM's lock and reaps empty consistency groups only with
  cluster quorum.
- **`svm_scoped` usage** reported by `status()` reuses its volume listing for
  up to 60 s.
- **Writes and jobs.** Writes send `return_timeout=30` with an HTTP timeout of
  at least 45 s, both less under a lock's time budget (at most about 23 s for
  `return_timeout`); a job still running is followed for up to 120 s of
  wall-clock time, or what the budget leaves, and then fails with *"ONTAP job
  ... timed out: still '<state>' after waiting Ns; ONTAP may still complete
  it"*. Its polls stop a second before the budget ends; a poll that ONTAP
  refuses (other than an `svm_scoped` role's refusal, see below), that gets
  no answer or that no time is left for fails the write with *"ONTAP job ...
  could not be followed (...): ONTAP accepted the request and may still
  complete it ..."*, never with the poll's own HTTP status or budget refusal,
  which callers would take for ONTAP's answer to the write or for a write
  not sent. The error of a refused poll keeps ONTAP's message and code and,
  for a 401 or 403, says that the account's role needs `/api/cluster/jobs`
  (`readonly`) to follow a job. `svm_scoped` storages now follow their own
  job by UUID (`GET /api/cluster/jobs/<uuid>`) when the role allows it, and
  otherwise warn and go on as before, except for the restore of a snapshot
  rollback, which then fails (see Upgrade notes); a per-volume snapshot is
  confirmed on ONTAP like a CG snapshot. A write that fails after it was
  sent says the request may still have reached ONTAP; one whose reply broke
  off after its status line also names that status.
- **Connections.** The REST client keeps one HTTPS connection alive per
  storage and process instead of a TCP and TLS handshake per call, and never
  shares it with a forked child. A GET that failed before any reply (refused,
  reset, connect timeout) is retried once after 1 s, except on the `pvestatd`
  paths, whose next poll is the retry; such a write is never retried. A
  request ONTAP turns away because it has too many at once (HTTP 429, any
  method, as ONTAP did not process it; a JSON 503 with code 7, GET only) is
  sent again after 1 s, then 2 s (or the `Retry-After` it gives, up to 5 s),
  except under a time limit (`pvestatd`, a lock's budget). The error left
  after that says ONTAP is busy and where its limits are; a 429 counts as an
  unanswering API (in-band device and size lookups), not as a refusal.
- **Every request names the plugin and its release** in the
  `X-Dot-Client-App` header, as NetApp's own clients do: `security session
  request-statistics show-by-application` counts its requests, and ONTAP's
  audit log shows it.
- **Error messages.** Every failed REST call names the HTTP method, the
  `/api` path, the management address, and ONTAP's message, error code and
  target: `ONTAP API error (403) on GET /api/storage/namespaces at
  https://10.0.0.2: not authorized for that command (code 6); ...`. A refusal
  by the account's role (code 6, *"not authorized for that command"*, with a
  `403` on ONTAP 9.18.1; a `401` with that code is read the same way) says
  that the account was authenticated, and names the role path of the
  README's tables that covers the request, with its access and the `security
  login rest-role create` command that grants it (an ONTAP upgrade can change
  what a role needs). Other 401 and 403 end with a hint naming the possible
  causes (credentials, role, `mgmt_ip` not a management LIF of the account's
  SVM). A volume create or delete ONTAP refuses as not supported on the
  platform (code 918701, an ASA r2 system) says that the plugin needs
  FlexVols. Non-JSON error pages are shown as text with the `Server` header.
  Failed ONTAP jobs report their description, message and code. Transport
  failures keep the *"cannot reach ONTAP API"* prefix.
- **Packaging.**
  - Installing or upgrading no longer hard-restarts `pvedaemon` and `pvestatd`
    (which killed running tasks): the package activates the
    `pve-api-updates` trigger, as libpve-storage-perl and qemu-server do, so
    `pvedaemon`, `pvestatd`, `pveproxy`, `spiceproxy` and `pvescheduler` are
    reloaded and pve-ha-manager restarts `pve-ha-lrm` and `pve-ha-crm`.
  - `postinst` checks that `PVE::Storage` still loads with the `ontapnvme`
    type registered; if not, it explains what broke and how to recover, and
    the configure step fails.
  - New dependencies: `libpve-storage-perl (>= 9.0.2)`,
    `liblwp-protocol-https-perl`, `libio-socket-ssl-perl`,
    `libhttp-date-perl`, `libhttp-message-perl`; new `Suggests: ktls-utils`
    (`tlshd`, for `nvme_tls`). The description names the ONTAP version each
    optional feature needs.
- The plugin reports storage API versions 12 to 16.

### Added

- **`debug 3`**: one line per ONTAP REST request (method, `/api` path,
  endpoint, HTTP status or transport error, duration, new or reused
  connection), so a REST role missing one privilege, or a slow management
  gateway, can be pinned to a request. Query strings, headers and bodies are
  never logged.
- **Backup fleecing** onto this storage: fleecing images
  (`vm-<vmid>-fleece-<n>`) stay out of the consistency group, get no snapshot
  schedule, reserve or autodelete, skip the recovery queue when freed (ONTAP
  9.12 or later), and are listed by the storage. A leftover of an
  interrupted backup is refused with a `pvesm free` hint.
- **In-use check before deleting a disk.** `free_image` refuses while the
  disk's device on this node is open by a process (e.g. a VM running here),
  mounted, used as swap, or held by device-mapper or md, naming the user and
  how to release it. Guest LVM volumes the host activated on the disk and
  that nothing uses are taken down first (`dmsetup remove`, no `--force`, no
  LVM command), which the task log says. Only the deleting node is checked.
- **Validation at `pvesm add`** (a refused add leaves no secret file):
  - `storage_prefix`: empty, or a letter or `_` followed by letters, digits
    and `_`, at most 64 characters;
  - no other ontapnvme storage of the cluster, disabled ones included, with
    the same prefix on the same SVM (compared by SVM UUID; refused also when
    such a storage cannot be reached to tell); a warning when the SVM holds
    volumes named like the new storage's that no storage claims;
  - the aggregate: it must exist (cluster mode), or be assigned to the SVM
    (`svm_scoped`; the refusal gives the `vserver modify -aggr-list` command
    with the aggregates already assigned followed by the new one, since the
    option replaces the whole list); when ONTAP cannot tell, a warning;
  - `mgmt_ip`: an IP address, or a host name whose last label starts with a
    letter;
  - NVMe secrets (also at `pvesm set`): `DHHC-1:0[0-3]:...:` and
    `NVMeTLSkey-1:0[12]:...:` with matching key length and CRC-32, and no
    controller secret without a host secret. The value is never quoted.
- **Warnings** for existing setups, at most hourly per storage, mostly in
  `pvestatd`'s journal: a prefix ONTAP cannot take or shared on the SVM; an
  `mgmt_ip` ONTAP's web server rejects; saved NVMe secrets the new checks
  refuse; a host entry whose DH-HMAC-CHAP/TLS settings differ from the
  storage's (with the per-node remedy); the aggregate (cluster mode) or
  `svm_capacity` (`svm_scoped`) 90 % used or more; a single NVMe/TCP LIF, or
  all LIFs homed on one ONTAP node (a takeover would cut every path);
  portals without a path, with the reason; no path of the subsystem live for
  a minute while the kernel reconnects them (nvme-cli's udev rule for ONTAP
  sets `ctrl_loss_tmo` to -1, so it never gives up), naming each path and its
  state, which a VM start also says, as its disk's I/O waits;
  `nvme_core.multipath=N` on the node.
- **`pvesm set` warns when an NVMe secret or the TLS PSK changes**, or
  `nvme_tls` is toggled with a PSK set, on a subsystem that already has host
  entries (or when ONTAP cannot tell): those entries were not changed, and the
  warning gives the per-node procedure.
- **Explanations instead of ONTAP's raw text** for a snapshot or template
  delete held by a FlexClone (the clones are named, with the split or delete
  remedy) or by linked clones waiting in the recovery queue; and for a RAM
  snapshot name that collides with another once `-` becomes `_` on ONTAP.
- `ontapnvme-move` prints when it moved the namespace to the target storage's
  subsystem.
- REST client calls: `list_subsystem_hosts`, `list_volume_clones`,
  `get_volume_space`, `snapshot_reserve_percent`, `aggregate_exists`,
  `svm_aggregate_names`, `get_nvme_lifs` (state and home node),
  `get_volume_location`, `list_volume_snapshot_autodelete`,
  `with_deadline`, `lock_budget`, `error_http_status`,
  `is_unreachable_error`.
- A unit test suite (`make test`, i.e. `prove -r t/`; not installed), a
  functional test plan for a lab (`docs/TESTING.md`), and README sections on
  installing on every node, upgrading, coexistence with other storage plugins,
  verifying the ONTAP role, password and NVMe secret rotation, native
  multipath, host LVM, scaling limits, path loss, known limitations, ONTAP
  upgrades and removing a storage.

### Security

- A user with `Datastore.Allocate` on `/storage` but no access to
  `/etc/pve/priv` cannot have the stored ONTAP password, or the NVMe
  secrets, sent to a host of their choice: `pvesm set --mgmt_ip` (now
  settable) checked the new address with the stored password before knowing
  it was this storage's ONTAP, and each node's activation sends the
  DH-HMAC-CHAP secrets and the TLS PSK to the address the storage names when
  it adds the node's host entry. A new `mgmt_ip`, or `verify_ssl` turned
  off, now needs the storage's current password with it (`--password`,
  compared with the stored one; any other is refused, as an endpoint the
  user runs would accept it), unless `root@pam` makes the change; nothing is
  sent before. Only `root@pam` can save a password ONTAP could not check
  (unreachable): the user could otherwise set one of their own first, and
  give it as the current one. For such a user, the current address must
  also be unreachable or show the same SVM with the stored password; one
  that refuses it, or answers with another error, refuses the change. A
  refusal for another SVM no longer names the current SVM's UUID. As that
  password is compared on the node, out of reach of ONTAP's lockout of
  failed logins and of its audit log, each wrong one is logged to the
  node's system log with the user, and after 5 within 15 minutes for a
  storage, that node compares none until they are over (each node counts
  its own).
- More secrets are redacted from logs and errors: `--keydata` and `--tls-key`
  values, and any `DHHC-1:` or `NVMeTLSkey-1:` key nvme-cli echoes back.
- REST error messages and the `debug 3` trace never include the request's
  query string, headers (the credential) or body (which may carry NVMe
  secrets); of the reply, the trace shows only the status. An error message
  does quote the reply: ONTAP's error message, code and target or, for a
  reply that is not ONTAP's JSON, up to 300 characters of its text (or its
  reason phrase), its `Server` header and the peer address when `mgmt_ip` is
  a host name; a redirect target loses its query string and user info. A
  `401` or `403` also names the account's user name, never its password.
- The kept-alive HTTPS connection to ONTAP belongs to the process that opened
  it: a forked task worker opens its own and never writes into its parent's
  TLS session.
- A redirect is an error naming its target, on top of the client never
  following one.
- `pvesm remove` keeps the credentials when ONTAP refuses the account (see
  Fixed).
- The TLS pre-flight of a storage with `nvme_tls_psk` no longer passes on any
  NVMe PSK in the keyring: it needs one of TLS identity version 1 for this
  node's host NQN and the subsystem's NQN, owned by root (one without the
  PSK, which connects without TLS, keeps the 1.3-x check, see Upgrade
  notes). It cannot tell the configured key from another one loaded by hand
  under that identity (see Upgrade notes). Root's `/proc/keys` also lists
  the keys other local users let others view, which any of them can give
  such a description: those count for nothing, and are never revoked. A key
  is revoked only by a description that cannot pick the new key in
  nvme-cli's start-of-description search (a whole digest for its hash, not
  the start of the new key's).
- Secret file paths and the per-VM lock name are untainted by capture, for the
  daemons running in taint mode (defence in depth: PVE already passes
  untainted values).
- `make deb` packages every file as `root:root` (`dpkg-deb
  --root-owner-group`). Built by another user, earlier packages installed the
  modules the PVE daemons load as root owned by that user (by name, or by
  uid where the node has no such user). Installing 1.4-1 replaces those
  files, but dpkg leaves the owner and mode of an existing directory alone:
  the postinst gives the package's directories
  (`/usr/share/perl5/PVE/Storage/Custom` itself, without what other plugins
  put in it, `/usr/share/perl5/PVE/Storage/OntapNvmeTcp` and the doc
  directory) back to `root:root` without write access for group and others,
  and says so.
- `SECURITY.md`: supported versions (1.4-x; 1.3-x for security fixes), the
  REST paths each role needs, where the secrets live, and that NVMe secrets
  appear on nvme-cli's command line while it runs.

### Upgrade notes

- **Install 1.4-1 on every node of the cluster**, nodes left out of a
  storage's `nodes` included, one node at a time. No manual restart is needed:
  the daemons are reloaded through `pve-api-updates`, running tasks finish on
  the old code, and `pve-ha-lrm` runs the old code until pve-ha-manager has
  restarted it. With `dpkg --no-triggers`, reload by hand: `systemctl
  reload-or-try-restart pvedaemon pvestatd pveproxy spiceproxy pvescheduler
  pve-ha-lrm pve-ha-crm`. If the configure step fails, `PVE::Storage` does not
  load on that node, or without the `ontapnvme` type: change no storage from
  it until fixed (`dpkg --configure -a`, or reinstall the previous version).
  Reinstalling 1.3-x restarts `pvedaemon` and `pvestatd`, killing the node's
  running GUI and API tasks; it brings back the host-entry re-registration,
  rollbacks that delete newer snapshots and connects that fail with
  `nvme_tls` or `nvme_dhchap_ctrl_secret`, and drops what is left of a
  `snapshot_policy` or `snapshot_autodelete` change to the node's
  `pvestatd`: read the README's *Going back to 1.3-x* first.
- **`storage_prefix` can no longer be changed** (`pvesm set --storage_prefix`
  and `--delete storage_prefix` are refused): renaming means a new storage and
  `ontapnvme-move`. Existing values keep working; a prefix ONTAP cannot take,
  or one shared with another storage on the same SVM, is warned about hourly.
- **`mgmt_ip` and `username` are now settable** with `pvesm set`, e.g. to
  move to the SVM management LIF or to another account. The change (and any
  change of `verify_ssl`, `svm_scoped` or the password) is tried on ONTAP
  within 20 s inside PVE's `storage.cfg` lock and refused with ONTAP's error
  if it does not work; a new `mgmt_ip` must also reach the same SVM (by UUID)
  while the current one still answers. A password alone is still saved when
  ONTAP cannot be reached, with a warning, but only by `root@pam` (see
  Security). `--delete password` is refused.
  A new `mgmt_ip`, and turning `verify_ssl` off, need the storage's current
  password given with the change (`--password`) unless `root@pam` makes it:
  these decide where, and how checked, the stored password is sent, and where
  the nodes send the NVMe secrets, and a storage update needs only
  `Datastore.Allocate` on `/storage`. Such a user sets a new password first,
  then moves `mgmt_ip` with it. On storage API 12 (PVE 9.0 with
  libpve-storage-perl before 9.0.16), whose update hook is not told what an
  update deletes, a `--delete verify_ssl` (certificates checked again) or
  `--delete svm_scoped` is not tried on ONTAP first, a `--delete
  svm_capacity` not refused, a `--delete nvme_tls` not warned about, nor a
  `--delete nvme_tls_psk` that leaves `nvme_tls` on refused (it is warned
  about): set the value instead (`--verify_ssl 1`, `--svm_scoped 0`,
  `--nvme_tls 0`) to have it checked.
- **Rollback to a snapshot that is not the newest is refused**: *"can't
  rollback, 'A' is not most recent snapshot on '<volid>' - an ONTAP restore
  would delete the newer snapshot(s) B, C (delete them first)"*. A newer
  `pve_base`, and snapshots taken in the same second or of unknown age, block
  it too. Newer snapshots PVE did not take (`snapshot_policy`, manual) do not
  block, but are deleted by the restore, with a warning naming them.
- **Clones from a snapshot are refused** (`qm clone --snapname`, full or
  linked, and the GUI's snapshot selector): *"Full clone feature is not
  supported for a snapshot of ..."*; reading a snapshot through `path()` fails
  with *"reading snapshots is not supported by the ONTAP NVMe/TCP plugin"*.
  Clone the current state of the stopped VM, or roll back and clone. A
  **running VM with a TPM state disk** on this storage cannot be cloned at
  all, as PVE clones a running VM's TPM state only from a snapshot: stop it
  first.
- **`pvesm path` no longer fails for a disk without a device on this node**
  (namespace missing or offline on ONTAP, no NVMe/TCP path from the node):
  as PVE also calls `path()` to remove a disk and for `qm rescan`, it warns
  on stderr, prints `/dev/ontapnvme-unavailable/<storeid>/<volume>`, a path
  that never exists, and exits 0. The `path` the storage content API returns
  is the same. Scripts that use the output for I/O (`dd`, `blockdev`) must
  check it, e.g. `[ -b "$dev" ]`, instead of relying on the exit status.
  Volume activation (VM start, migration, clone, move, backup) still fails
  with the reason.
- **Host entries are no longer re-registered automatically.** A missing
  subsystem or host entry is still created; an existing entry is never
  removed or changed. Changing `nvme_dhchap_secret`,
  `nvme_dhchap_ctrl_secret`, `nvme_tls_psk` or `nvme_tls` changes what each
  node uses for its next new connection, not the host entries on ONTAP:
  apply it node by node (migrate the node's VMs away, remove the node's host
  entry on ONTAP, right after that `nvme disconnect -n <subsystem NQN>`,
  then run `pvesm status` until activation has added the entry back and
  reconnected), as the README's *Rotating an NVMe secret or the TLS PSK*
  describes. The entry goes first: a node disconnected first can reconnect
  with the old TLS PSK before its entry is removed, which is then added back
  only up to 10 minutes later. Entries that differ from the storage's
  settings are warned about hourly; a changed secret value is not detected.
  A host entry removed on ONTAP while the node stays connected is added back
  at the node's next check of it, up to 10 minutes later (`rm -f
  /run/ontapnvme/<storeid>` then `pvesm status` on the node checks at once).
  Connections made before a controller secret was configured stay one-way
  until they reconnect. Mutual DH-HMAC-CHAP connects to port 4420.
- **A TLS PSK loaded by hand under 1.3-x.** The 1.3-x error message and
  README said to run `nvme gen-tls-key --insert`, which inserts a new random
  key that ONTAP does not know. Inserted with nvme-cli's default TLS identity
  version 0, such a key is left alone and does no harm: 1.4-1 loads the
  configured PSK next to it with identity version 1, which the kernel
  prefers. One inserted with `--identity 1` cannot be told from the
  configured key: 1.4-1 does not load the configured key next to it, and
  that node's TLS connections keep failing. On such a node, revoke the
  node's `NVMe1R...` keys for the subsystem listed in `/proc/keys`, each with
  `nvme tls-key --keyring .nvme --revoke '<description>'` and its whole
  description as `/proc/keys` shows it, `NVMe1R0x <host NQN> <subsystem NQN>
  <digest>`, without the trailing `: <length>` (`grep -o "NVMe1R[0-9]*
  $(cat /etc/nvme/hostnqn) <subsystem NQN> [^:]*" /proc/keys` prints them).
  `--revoke` takes the first key of the keyring whose description begins
  with the one given: a shortened one, cut at the first `:` of an NQN, can
  revoke another subsystem's key and leave this one. Or reboot the node.
  Then run `pvesm status`, which loads the configured key.
- **Existing EFI and TPM state disks keep their 20 MiB namespaces.** They work
  as before and need no migration; the backup of such a TPM state restores at
  20 MiB, that of an EFI disk, which holds only its OVMF variables, at the
  size of a new one. Only new disks get the new size (the size of its
  variables for an EFI disk, 4 MiB in 1.4-2 only; 4 MiB for a TPM state).
  To bring an EFI disk to it, stop the VM and move the disk to another
  storage and back (`qm disk move <vmid> efidisk0 <storage>`): PVE allocates
  the target for the EFI vars and copies only those. Snapshots do not move
  with a disk. A TPM state disk is copied whole into the 4 MiB target PVE
  allocates, which `qemu-img` is expected to refuse for a 20 MiB source
  (not tested): leave TPM state disks as they are.
- **RAM-state volumes and cloud-init drives that earlier releases put in a
  consistency group stay members**. A rollback to a snapshot that does not
  cover one restores each disk from its own copy of the snapshot (the
  same-named snapshot a CG snapshot leaves on every member) instead of
  restoring the CG, and never changes the CG's membership: ONTAP documents
  that removing a member makes all of the CG's snapshots invalid for a CG
  restore. Likewise when the snapshot covers a volume that has left the CG
  since (a disk deleted or reassigned), or when ONTAP refuses the CG restore
  outright. Freeing such a member (`pvesm free`) takes it out of the CG and
  so has that effect on the VM's existing CG snapshots; rollbacks to them
  then go disk by disk, also when ONTAP goes on marking them partial.
- **New checks at `pvesm add`** can refuse configurations earlier releases
  accepted: an invalid or shared `storage_prefix` (also when a namesake
  storage cannot be reached to compare), a missing or unassigned aggregate,
  an `mgmt_ip` host name ONTAP's web server rejects, malformed NVMe secrets,
  a controller secret without a host secret, or `nvme_tls` without
  `nvme_tls_psk` (also at `pvesm set`, except for a PSK deleted on storage
  API 12, which is warned about). These checks never refuse an existing
  storage, which is only warned about: one with `nvme_tls` but no
  `nvme_tls_psk` never used TLS and keeps the TLS pre-flight of 1.3-x; its
  activation still fails where `tlshd` is not running or the keyring lists
  no NVMe TLS PSK at all, now saying that `nvme_tls_psk` is not set, and
  where one is listed, of any identity version, host, subsystem or owner
  (loaded by hand, for instance with `nvme gen-tls-key --insert`, or by
  another storage), it is warned about hourly, as it connects without TLS.
  Set `nvme_tls_psk`, or delete `nvme_tls`.
- **`qm snapshot` refuses a name whose `pve_snap_<name>` is left on ONTAP**
  (from a forced delete whose ONTAP part failed, or made by hand): delete it on
  ONTAP or use another name.
- **`pvesm alloc` refuses a disk name of another VMID.**
- **Deleted disks keep their space** in the ONTAP recovery queue for the SVM's
  retention period (12 hours by default), now with their data; aggregate free
  space drops after large deletes, and `svm_scoped` accounting does not see
  it. `force_delete 1` deletes for good, as before. A delete is refused while
  the disk is in use on the deleting node, through any of its devices (one
  per path without native multipath); a VM running on another node is not
  detected.
- **Guest LVM and deleting a disk.** PVE's default LVM filter only rejects
  `zd`, `rbd` and `nbd` devices, so host LVM scans the storage's namespaces
  and can activate a guest's volume group on the host; its device-mapper
  volumes hold the disk. A delete takes down such volumes when nothing uses
  them (`dmsetup remove`, no `--force`, no LVM command) and says so in the
  task log; it is refused on that node when one is in use (mounted, open,
  stacked) or cannot be taken down. `pvesm free` and the GUI's Remove then
  fail with the reason, but **`qm destroy` only logs *"Could not remove disk
  ..., check manually"*** and removes the VM's configuration, leaving the
  disk's volume and `pve_cg_vm_<vmid>` on ONTAP; 1.3-3 deleted them. Keep
  host LVM off the namespaces (README, Host LVM section: a reject entry for
  the ONTAP namespaces in `global_filter`), and deactivate guest VGs the host
  activated by UUID (`vgchange -an --select vg_uuid=<uuid>`, never by name: a
  guest VG may be called `pve`) before changing the filter. For a disk a `qm
  destroy` left: deactivate the VG, then `pvesm free <storage>:<volume>`.
- **`debug 3`** is new: while nodes run different versions, and after a
  downgrade, an older plugin cannot parse it and ignores it. Next to another
  storage plugin that also defines `debug` (with the same type), that
  plugin's definition applies, e.g. 0-2, and `debug 3` is then refused, or
  dropped when `storage.cfg` is read; a note goes to syslog once per process.
- **Expected NVMe/TCP paths.** With `ontap_portal` unset, every enabled
  NVMe/TCP LIF of the SVM is now an expected path of every node: LIFs a node
  cannot or should not reach (several VLANs) are probed once a minute and
  warned about hourly. Set `ontap_portal`/`ontap_portal2` to the LIFs the
  node uses.
- **During a management-API outage** the storage shows inactive on every node,
  with the reason, while connected nodes can still start VMs; it can stay
  inactive for up to 30 s after ONTAP answers again.
- **`svm_scoped` roles**: a job that outlives `return_timeout` is followed
  through `GET /api/cluster/jobs/<uuid>` when the role allows it. Whether an
  SVM REST role can be granted that path has not been checked; without it the
  plugin warns and goes on as before, except for a snapshot rollback: a
  restore that outlives `return_timeout` (30 s, less when the lookups before
  it under the VM's lock were slow) fails the rollback, leaving the VM
  stopped and locked until the restore is checked on ONTAP, instead of
  passing for done while ONTAP is still restoring; and a restore is not
  started with less than 15 s left for ONTAP to finish it, even when the
  role can read `/api/cluster/jobs` (its budget ends 58 s after the VM's
  lock is taken, its lookups included, so it is sent at most about 28 s
  after the lock is taken). Add `/api/cluster/jobs` (`readonly`) to the role
  if ONTAP accepts it.
- **ONTAP behind a redirecting proxy or portal** now fails with *"redirect to
  '...' refused"*, or with the page's text for a non-JSON reply: point
  `mgmt_ip` directly at the cluster or SVM management LIF.
- **`pvesm remove`** refuses when ONTAP answers but refuses the volume
  listing (e.g. a 401 after a password or role change), fails it, or does
  not finish it within 40 s: fix the account, retry, or remove the storage
  by hand as the error says (its `storage.cfg` section and
  `/etc/pve/priv/storage/<id>.{pw,dhchap,dhchapc,tlspsk}`).
- **New FlexVols are larger** when a snapshot reserve applies (about 5.3 %
  with a 5 % reserve, ten times the previous size at `snapshot_reserve 90`),
  which counts in the pre-allocation space check: storages with a large
  `snapshot_reserve` may refuse allocations that passed before.
- **Linked clones reassigned with an earlier release** (`qm disk move
  --target-vmid`) may hold a volume ID without their base: set the drive to
  `<storage>:base-<B>-disk-<J>/vm-<V>-disk-<I>` and remove the duplicate
  `unusedN` line from the VM config only (not the volume).
