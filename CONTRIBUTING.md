# Contributing to pve-storage-ontap-nvmetcp

Thank you for your interest in contributing! This plugin is experimental and
community feedback is essential to making it production-ready.

## Reporting issues

Before opening a new issue, please check if a similar issue already exists.

Never paste a password, an NVMe secret (`DHHC-1:...`), a TLS PSK
(`NVMeTLSkey-1:...`) or an `Authorization: Basic ...` header (it is the user
name and password in base64, which anyone can decode). Mask host names and
IP addresses if they are sensitive, but keep their kind (IPv4, IPv6 or host
name) recognisable.

When reporting a bug, include:

- **Versions**
  - ONTAP version, and the one before it if ONTAP was upgraded recently
    (e.g. 9.18.1P4 to 9.19.1P2): `version` on the ONTAP CLI
  - Proxmox VE version: `pveversion -v` (at least `pve-manager`,
    `libpve-storage-perl`, `qemu-server` and the running kernel)
  - Plugin version **on every node**: `dpkg-query -W pve-storage-ontap-nvmetcp`
  - `nvme version`
- **The storage's configuration**
  - Its section of `/etc/pve/storage.cfg` (it holds no secrets), masked as
    above. Say whether `svm_scoped` is set (Mode A or Mode B).
  - If the problem happens during `pvesm add` or `pvesm set`: the exact
    command, without the password and secrets.
- **What `mgmt_ip` points at**
  - Its kind: IPv4, IPv6 or host name. For a host name, the output of
    `getent ahosts <name>` on the node.
  - Which LIF it is: cluster management, SVM management or node management
    LIF. Your storage admin can show it with `network interface show
    -vserver <cluster-or-svm> -fields address,service-policy,failover-policy`.
- **The ONTAP account**
  - Its kind: the custom REST role from the README (Mode A or Mode B), a
    traditional role, or a built-in role (`vsadmin`, `vsadmin-volume`, ...).
  - The output of, with `<vs>` the cluster admin vserver (Mode A) or the SVM
    (Mode B):

    ```text
    security login show -vserver <vs> -user-or-group-name <user>
    security login rest-role show -vserver <vs> -role <role>
    security login role show -vserver <vs> -role <role>
    ```

- **What you did and what happened**
  - The exact command (`qm ...`, `pvesm ...`, `vzdump ...`) or GUI action, and the
    full error text, or the task log.
  - The log with `debug 3`, which logs every ONTAP REST request (method,
    path, status, duration; never credentials): the output of the command,
    or its task log, and the journal:

    ```bash
    pvesm set <storage> --debug 3
    # reproduce the problem, then:
    journalctl -u pvedaemon -u pvestatd --since "10 min ago"
    pvesm set <storage> --debug 0
    ```

  - For path or device problems, from the affected node: `nvme list-subsys`
    and `cat /sys/module/nvme_core/parameters/multipath`.
- **Optional:** the same request without the plugin. curl prompts for the
  password; add `-k` only if the storage has `verify_ssl 0`:

  ```bash
  curl -sS -i -u <user> 'https://<mgmt_ip>/api/svm/svms?fields=uuid'
  ```

  Include the status line, the `Server` header and the body, masked. Do not
  use `-v` instead of `-i`: it also prints the request's `Authorization`
  header, which carries your password.

For feature requests, prefix the issue title with `[feature]`.

## Testing

If you are testing the plugin, please share your results - even when everything
works as expected. Knowing which ONTAP versions, PVE versions, and workload
types work helps others. The functional test plan meant to be run before a
release is in [docs/TESTING.md](docs/TESTING.md) (first run on 1.4-1, on one
lab with a single node); results of any part of it on your lab are welcome.

## Code contributions

### Getting started

```bash
git clone https://github.com/McKay1717/pve-storage-ontap-nvmetcp.git
cd pve-storage-ontap-nvmetcp
```

### Running the unit tests

```bash
make test                    # runs: prove -r t/
prove -v t/plugin_sizing.t   # a single test file
```

Run them on a Proxmox VE 9 node, which has every module the tests need,
whether or not the package is installed there. The tests load the plugin from
the working tree, run against an in-memory ONTAP (`t/lib/FakeOntap.pm`) and
temporary sysfs trees, and never contact ONTAP, open a device or change
`/etc/pve`. A test that loads the plugin also loads `t/lib/NoPmxcfs.pm`
after it: a pmxcfs lock the test has not replaced (with
`NoPmxcfs::run_locked` for code meant to run as under a free lock) dies
instead of being taken, and the node counts as quorate, so the results
depend neither on running as root nor on the cluster's quorum; the plugin's
secret files are looked for in a temporary directory, never in
`/etc/pve/priv`, where a storage of the node may share a test's storage ID.
So are its files under `/run/ontapnvme` (activation stamps, and pending
reconciles the node's pvestatd would carry out), and the keyring it reads
in `/proc/keys` is an empty one.
Off a node, the tests that need `PVE::Storage` are skipped unless
`PERL5LIB` provides it and every module it loads: the `pve-common` and
`pve-storage` sources are not enough, as `PVE::Storage` also loads
`PVE::Cluster`, `PVE::RPCEnvironment`, `PVE::RADOS` and other modules of
other packages, some with compiled parts. A run where they are skipped still
ends with `Result: PASS` but covers only the API tests (`t/api_*.t`);
`make test` prints a note before it starts. `t/move_helper.t`, which runs
`bin/ontapnvme-move`, also needs qemu-server.

New behaviour comes with a test in `t/`. Behaviour that depends on ONTAP or
on the node (error codes, field names, sysfs layout) is modelled from the
documentation: say in a comment what the test assumes, and check it on a lab
with [docs/TESTING.md](docs/TESTING.md) when you can.

### Code style

This project follows the
[Proxmox Perl Style Guide](https://pve.proxmox.com/wiki/Perl_Style_Guide):

- 4-space indentation, no tabs
- Maximum line length: 100 characters
- `for` instead of `foreach`
- `[0-9]` instead of `\d` in regular expressions
- Non-capturing groups `(?:)` when captures are not needed
- K&R brace style
- Error messages end with `\n` (`die "...\n"`); keep the wording of messages
  that other code matches on

Before submitting, format your code:

```bash
make tidy    # requires proxmox-perltidy on a PVE node
```

### Pull requests

1. Fork the repository
2. Create a feature branch (`git checkout -b feature/my-change`)
3. Make your changes following the code style above
4. Run `make test`, and test on a PVE node with an ONTAP backend
5. Commit with a clear, descriptive message
6. Open a pull request against `main`

### Commit messages

Use clear, concise commit messages:

```
area: short imperative description of the change

Optional longer explanation of what was wrong and what changes, not how.
```

The areas used in the history are `api` (the REST client), `storage` (the
plugin), `move` (`ontapnvme-move`), `debian`, `tests`, `docs` and `release`.
Examples:

```
storage: refuse to free a disk in use on this node
api: report method, path and ONTAP's error for every failed request
debian: reload every PVE daemon through pve-api-updates
```

## License

By contributing, you agree that your contributions will be licensed under the
AGPL-3.0-or-later license.
