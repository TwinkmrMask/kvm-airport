# kvm-airport

**kvm-airport** is a small collection of shell scripts that automates
unattended OS installation in KVM virtual machines. Describe a VM with a few
command-line flags, and the toolkit produces everything needed to install the
OS without any interaction: the answer file, the seed ISO, the VM itself, and
the post-installation handover.

The design goal is **one pipeline for every OS family**. Ubuntu, Debian and
RHEL are implemented; Windows is planned as an additional "counter" behind
the same interface.

## How it works

The pipeline is layered, and each layer has a single responsibility:

```
              +----------------+
 one command->|  dispatcher.sh |  the flight dispatcher:
              | (dispatch desk)|  runs the whole pipeline
              +--------+-------+  step by step
                       |
             +---------v-------+
   ISO ----> |  autoinstall.sh |  detect the OS family
             |    (customs)    |  -> "ubuntu" / "rhel" / ...
             +--------+--------+
                      |
             +--------v-------+
  flags ---> |    answer.sh   |  route the request to the
             |    (tower)     |  right generator
             +--------+-------+
                      |
             +--------v-------+
             |  gen-answers/  |  render the answer file
             |   (counters)   |  (autoinstall user-data,
             +--------+-------+   kickstart, ...)
                      |
             +--------v-------+
 baggage --> |    seed ISO    |  pack answers + baggage
             | (boarding pass)|  into a tiny one-shot ISO
             +--------+-------+
                      |
             +--------v-------+
             |     vm.sh      |  create the VM, attach both ISOs,
             |    (runway)    |  wait for the installer to power
             +----------------+  off, detach the media, boot from disk
```

- **`dispatcher.sh`** — the top-level orchestrator. One command runs the
  whole flight: it detects the OS family, prepares the boot ISO (taken from
  a local cache and, when the target version needs it, remastered with a
  legacy installer cmdline), renders the seed, creates and runs the VM, and
  waits for the landing. Per-piece scripts below stay usable on their own.
- **`autoinstall.sh`** — inspects an ISO and reports which OS family it
  belongs to. It knows nothing else, and that is on purpose.
- **`native/answer.sh`** — the dispatcher. It routes an installation request
  to the right generator based on the family, forwarding all remaining flags
  as-is.
- **`native/gen-answers/`** — family-specific generators. Each renders an
  answer file from a common set of flags: hostname, password hash, static
  network configuration, extra packages.
- **`iso-patch.sh`** — remasters an installer ISO when its version needs a
  legacy kernel cmdline (Ubuntu 20.04.x is the first such case). Patched ISOs
  are cached, so the remaster happens once per ISO, not once per VM.
- **`vm.sh`** — the runway. It is OS-agnostic: it accepts any installer ISO
  and any seed ISO, attaches them as two CD-ROMs with an explicit boot
  order, and drives the installation lifecycle.

### The success contract

Every answer file must end the installation with a poweroff (Ubuntu:
`shutdown: poweroff`). This makes the VM state observable from the outside:
when `virsh domstate` reports `shut off`, the installation has finished. The
runway then detaches the CD-ROMs so the next boot cannot fall back into the
installer, and starts the system from disk.

This is what keeps the pipeline scriptable end to end — no parsing of
installer logs, no watching a console.

## Quick start

The recommended first run is one command through the dispatcher:

```bash
sudo ./dispatcher.sh --auto -n vm-01 \
    -s /media/isos/ubuntu-24.04-live-server-amd64.iso \
    -P '<user password>' \
    -i 192.168.122.10/24 -g 192.168.122.1
```

The dispatcher does the rest: detects the family, renders the seed,
runs the runway and waits for the landing. Boot ISOs and generated seeds
are cached under `seeds/`, so repeated runs reuse them instead of
re-downloading and re-rendering.

The same pipeline, run piece by piece (handy for debugging or when the
dispatcher is too much):

```bash
# 1. Generate the seed ISO for a VM
./native/answer.sh -s /media/isos/ubuntu-24.04-live-server-amd64.iso \
                   -n vm-01 \
                   -p '$6$...' \
                   -i 192.168.122.10/24 -g 192.168.122.1 \
                   -P ./native/packages

# 2. Create the VM, install, detach media, boot from disk
sudo ./vm.sh --auto -n vm-01 \
    -s /media/isos/ubuntu-24.04-live-server-amd64.iso \
    -e ./seeds/vm-01-seed.iso \
    --vcpus 2 --memory 4096 --disk-size 25
```

And the very first, fully manual run — the simplest way to verify that the
VM hardware is assembled and boots correctly:

```bash
# Manual mode: create the VM with the installer ISO and stay in the console
sudo ./vm.sh --manual -n vm-01 \
    -s /media/isos/ubuntu-24.04-live-server-amd64.iso \
    --vcpus 2 --memory 4096 --disk-size 25
```

## vm.sh

`vm.sh` creates the virtual machine and drives it through the installation
lifecycle.

Three modes:

- **`--auto`** — the unattended pipeline. Two CD-ROMs with an explicit boot
  order (installer 1, seed 2, disk 3), the console is detached
  (`--noautoconsole`), the script polls `virsh domstate` every 10 seconds
  and waits for `shut off`, then detaches the CD-ROMs and starts the system
  from disk. On timeout (1 hour by default) it fails with pointers to
  `virt-viewer`, `virsh console` and the `--keep-cdroms` debug option.
- **`--manual`** — installer ISO only, the console stays with the user
  (exit with `Ctrl+]`). After installation, remove the CD-ROMs manually or
  with the `detach-cdroms` mode.
- **`detach-cdroms -n vm-01`** — maintenance: detach the CD-ROMs of an
  existing VM (the case after a manual installation).

Key properties:

- **Value priority: flags > `--config` > defaults.** A JSON config (e.g.
  `flights/vm-01.json`) is read before flags are parsed, so an explicitly
  passed flag always overrides the file, and the file overrides defaults.
- The disk is created in `/var/lib/libvirt/images/kvm-airport/` by default;
  the script refuses to overwrite an existing domain or disk unless
  `--overwrite` is given explicitly.
- `--uefi` and `--tpm` are prepared for Windows 11 (UEFI firmware and an
  emulated vTPM 2.0); Linux families do not need them.
- `--keep-cdroms` — a debug mode: the CD-ROMs are left attached so the
  installer menu is visible on reboot. Not for production runs.

A config example:

```json
{
  "name": "vm-01",
  "iso": "/media/isos/ubuntu-24.04-live-server-amd64.iso",
  "seed": "./seeds/vm-01-seed.iso",
  "vcpus": 2,
  "memory": 4096,
  "disk_size": 25,
  "timeout": 3600
}
```

## Notes on restricted networks

The pipeline is built to work without internet access:

- The Ubuntu generator zeroes `APT::Periodic` settings
  (`/etc/apt/apt.conf.d/20auto-upgrades`) in `late-commands`, so the
  installer's post-install step never stalls on downloading security
  updates — an important property for offline and air-gapped environments.
- Installer ISOs are cached locally after the first use; a remastered
  (legacy-cmdline) boot ISO is cached as well and only rebuilt when missing.

## The seed ISO and baggage

The seed ISO is a **boarding pass**: it is printed per-VM at generation time
(its `instance-id` embeds a fresh UUID), used exactly once, and is not
needed after installation. Delete it once the VM has booted successfully —
the pipeline is reproducible from flags, not from artifacts.

`native/packages/` and `native/templates/` hold everything that travels
*into* the VM:

- `native/packages/` — files grafted into the ISO, installed by post-install
  scripts (deb packages for the Ubuntu counter, and so on);
- `native/templates/` — custom user-data templates (selected with `-t`).

Generators are only allowed to load baggage described in their usage.
Cross-family baggage would live in separate per-family directories rather
than one mixed pile.

## Adding a new OS family

Adding a family means three small, local changes — the seed ISO mechanics,
the VM lifecycle and the success contract stay untouched:

1. **A generator** in `native/gen-answers/` that renders the family's answer
   file (kickstart for RHEL, preseed for Debian, `autounattend.xml` for
   Windows).
2. **One mapping line** in `native/answer.sh`:
   `windows) GEN=.../gen-windows-answer.sh ;;`
3. **One detection branch** in `autoinstall.sh` (kickstart markers,
   `install.wim`, ...).

Differences between families are hidden inside their generators. Windows is
the only case with extra runway requirements (`--uefi` plus vTPM for Windows
11), which is already anticipated as a flag.

## Project dictionary

The project name comes from an airport analogy that fits the design:

| Term | Meaning |
|---|---|
| terminal | the project root |
| dispatch desk | `dispatcher.sh`, the flight dispatcher — runs the whole pipeline |
| tower | `native/answer.sh`, the request dispatcher |
| customs | `autoinstall.sh`, the ISO gate |
| refit | `iso-patch.sh`, remasters an installer ISO when a version needs a legacy cmdline |
| counters | `native/gen-answers/`, family-specific generators |
| baggage | `native/packages/`, `native/templates/` — files that travel into the VM |
| boarding pass | the seed ISO, printed once per VM |
| runway | `vm.sh`, VM creation and installation |
| landing | the installer powering off — the success contract |

## Project structure

```
kvm-airport/
├── dispatcher.sh          # one command for the whole flight
├── vm.sh                  # the runway: create VM, install, hand over
├── autoinstall.sh         # detect OS family from an ISO
├── iso-patch.sh           # remaster installer ISOs (legacy cmdline)
├── flights/               # (optional) JSON configs of VMs, one per "flight"
├── native/
│   ├── answer.sh          # dispatch to the right generator
│   ├── gen-answers/       # family-specific answer generators
│   │   ├── gen-debian-answer.sh
│   │   ├── gen-rhel-answer.sh
│   │   └── gen-ubuntu-answer.sh
│   ├── packages/          # baggage: files loaded into seed ISOs
│   └── templates/         # baggage: user-data templates
└── seeds/                 # generated seed ISOs (one-shot artifacts)
    └── .boot/             # cached (and remastered) installer ISOs
```

## Roadmap

- Network selection on the dispatcher level: `--net SPEC` (pass-through of
  `vm.sh --network`) and `--dhcp`, with validation so that DHCP and static
  addressing cannot be requested at the same time.
- The Windows counter behind the same interface (`autounattend.xml`).

## License

Licensed under the [GNU Affero General Public License v3.0](LICENSE) — free
for everyone, forever.

