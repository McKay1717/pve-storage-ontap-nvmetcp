# Security Policy

## Supported Versions

| Version                | Supported          |
|------------------------|--------------------|
| 1.4 (1.4-8 and later)  | :white_check_mark: |
| 1.3-x and earlier      | :x:                |

Fixes, security fixes included, go into the latest 1.4 package only. 1.4-8
is the first one published; 1.4-1 to 1.4-7 were lab builds.

1.3-x and earlier releases get no more fixes. They keep the volume-name
flaw fixed in 1.4-8 (see *Volume names* under
[Security Considerations](#security-considerations)): a user allowed to
edit the disks of a VM can reach other volumes of the SVM. Upgrade to
1.4-8: read the upgrade notes of its entry in the
[CHANGELOG](CHANGELOG.md) first, then see
[Upgrading the plugin](README.md#upgrading-the-plugin).

## Reporting a Vulnerability

If you discover a security vulnerability in this plugin, **please do not open
a public issue.**

Instead, report it privately via one of these methods:

- **GitHub:** *Report a vulnerability* on the repository's
  [Security](https://github.com/McKay1717/pve-storage-ontap-nvmetcp/security)
  tab (private vulnerability reporting)
- **Email:** contact the maintainer directly via the GitHub profile

Please include:

- A description of the vulnerability
- Steps to reproduce
- The potential impact
- Your ONTAP and PVE versions, and the plugin version
  (`dpkg-query -W pve-storage-ontap-nvmetcp`)

Never include passwords, NVMe secrets or TLS PSKs in a report; mask host
names and addresses if they are sensitive.

You should receive an initial response within **72 hours**. Security fixes
will be prioritized and released as soon as possible.

## Scope

This policy covers the plugin code itself:

- `PVE/Storage/Custom/OntapNvmeTcpPlugin.pm`
- `PVE/Storage/OntapNvmeTcp/Api.pm`
- `bin/ontapnvme-move` and `bin/ontapnvme-tls-key`
- the Debian packaging (`debian/`)

Issues in ONTAP, Proxmox VE, or Linux NVMe/TCP stack should be reported to
their respective vendors.

## Security Considerations

- **Credential storage:** the ONTAP password and the NVMe secrets
  (DH-HMAC-CHAP host and controller secrets, TLS PSK) are stored in
  `/etc/pve/priv/storage/<storage>.{pw,dhchap,dhchapc,tlspsk}` with mode 0600,
  never in `storage.cfg`. The plugin redacts them from its messages and logs;
  `debug 3` logs each REST request's method, path and outcome, never a query
  string, header or body. Since 1.4-8, `pvesm add` first deletes NVMe secret
  files left by an earlier storage of the same ID (one taken out of
  `storage.cfg` by hand), so that a new storage has only the secrets given
  with it.
- **Volume names:** since 1.4-8 the plugin takes only the volume names PVE
  makes, and its REST client refuses to look up a volume or namespace by a
  name holding a character that ONTAP reads as a query operator (`*`, `|`,
  `!`, `<`, `>`, `..`). Every earlier release, 1.3-x included, lets a user
  allowed to edit a VM's disks reach other volumes of the SVM through such
  a name: the 1.4-8 entry of the [CHANGELOG](CHANGELOG.md) says who was
  exposed, and how to look for such a name already attached.
- **TLS verification:** enabled by default since 1.1-1 (`verify_ssl 1`). For a
  private-CA certificate, add the CA to the node's trust store
  (`update-ca-certificates`) rather than disabling verification; set
  `verify_ssl 0` in a lab only. The certificate must carry the name or IP
  address used as `mgmt_ip`. See
  [TLS certificate verification](README.md#tls-certificate-verification).
- **Redirects:** the REST client refuses every HTTP redirect, so the HTTP
  Basic credential is never sent to another host.
- **Changing the endpoint or the account:** a storage update needs only
  `Datastore.Allocate` on `/storage`, while the stored ONTAP password and
  NVMe secrets are readable by root only. A new `mgmt_ip`, or `verify_ssl`
  turned off, decides where and how checked that password is sent, and
  where the nodes send the DH-HMAC-CHAP secrets and the TLS PSK when they
  add their host entries: such a change needs the storage's current
  password given with it (`--password`, compared with the stored one before
  anything is sent) unless `root@pam` makes it. That comparison is out of
  reach of ONTAP's lockout of failed logins and of its audit log: each
  wrong password is logged to the node's system log with the PVE user, and
  after 5 within 15 minutes for a storage, the node compares none until
  they are over, the right one included. Each node of a cluster counts its
  own, so a user who can reach the API of every node gets 5 tries per node
  and 15 minutes: give the plugin's ONTAP account a long random password. A
  password-only update is tried on ONTAP itself, where its lockout applies
  when configured (`-max-failed-login-attempts` of `security login role
  config modify`; check the command against your ONTAP release). The stored
  password is one ONTAP accepted, or one `root@pam` set: only `root@pam` can
  save a password while ONTAP cannot check it. For anyone else, the current
  address must also be unreachable, or show the same SVM with the stored
  password. Whoever knows that password can register a host on ONTAP
  anyway. Only `root@pam` can switch the storage to another ONTAP account
  (`username`), and an API token of `root@pam` is refused too: whoever
  could switch it to an account of their own would know the password that
  proves a change of `mgmt_ip`.
- **ONTAP account:** use a dedicated account with the plugin's REST role,
  never a cluster `admin` account. The role grants exactly these paths (see
  [Least-privilege ONTAP role](README.md#least-privilege-ontap-role-recommended)
  for the commands):

  | API path                              | Access     | Mode A | Mode B (`svm_scoped 1`) |
  |---------------------------------------|------------|--------|-------------------------|
  | `/api/storage/volumes`                | `all`      | yes    | yes                     |
  | `/api/storage/namespaces`             | `all`      | yes    | yes                     |
  | `/api/protocols/nvme/subsystems`      | `all` (1)    | yes    | yes                     |
  | `/api/protocols/nvme/subsystem-maps`  | `all`      | yes    | yes                     |
  | `/api/application/consistency-groups` | `all`      | yes    | yes                     |
  | `/api/network/ip/interfaces`          | `readonly` | yes    | yes                     |
  | `/api/svm/svms`                       | `readonly` | yes    | yes                     |
  | `/api/storage/aggregates`             | `readonly` | yes    | no                      |
  | `/api/cluster/jobs`                   | `readonly` | yes    | yes (2)                   |

  (1) `readonly` is enough when the subsystem and every node's host entry are
  created on ONTAP beforehand. (2) Only used to follow an operation that
  outlived `return_timeout`. Verified on ONTAP 9.18.1P5: an SVM's REST role
  accepts it, and the account can then read the jobs of its own SVM only.
  Without it, a snapshot rollback whose restore outlives `return_timeout`
  fails.

  The SVM-scoped role (Mode B) is preferred: it needs `svm_scoped 1` and a
  reachable SVM management LIF. Built-in roles such as `vsadmin` are only a
  temporary fallback (see
  [Verify the role, and fall back](README.md#verify-the-role-and-fall-back)).
- **NVMe/TCP fabric:** NVMe/TCP is unauthenticated and unencrypted by
  default and host NQNs can be spoofed: keep the data LIFs and the PVE nodes
  on a dedicated storage network, and use DH-HMAC-CHAP (ONTAP 9.14+) and/or
  NVMe/TCP-TLS (ONTAP 9.16+) where available.
- **Secrets on the node:** `nvme-cli` receives the DH-HMAC-CHAP secrets as
  command-line arguments, visible to local users in `/proc/<pid>/cmdline`
  while it runs; the kernel also shows a connection's DH-HMAC-CHAP secrets
  in sysfs (`/sys/class/nvme/nvme<N>/`), readable by local users. Keep
  untrusted local users off the PVE nodes. The TLS PSK is on no command line
  since 1.4-6: the plugin derives the TLS key from it and hands that key to
  `keyctl` on its standard input, and a connect names the key by its serial.
- **Kernel keyring:** the plugin takes only keys owned by root in
  `/proc/keys` for the node's TLS PSK, and revokes only those: any local user
  can add a key of type `psk` with an NVMe description to a keyring of their
  own and let root see it. Root of a privileged container is uid 0 of the
  node: its keys count. A storage with `nvme_tls` but no `nvme_tls_psk`,
  which connects without TLS, keeps the activation check of 1.3-x: any NVMe
  PSK listed, whoever owns it, lets it activate (see the README).
- **Secret rotation:** a changed NVMe secret or PSK is not pushed to the host
  entries already on ONTAP; apply it node by node (see
  [Rotating an NVMe secret or the TLS PSK](README.md#rotating-an-nvme-secret-or-the-tls-psk)).
  Rotating the ONTAP password: see
  [Rotating the ONTAP password or switching accounts](README.md#rotating-the-ontap-password-or-switching-accounts).
- See also [Security hardening](README.md#security-hardening).
