# kvm-airport

**kvm-airport** is a small collection of shell scripts that automates
unattended OS installation in KVM virtual machines. Describe a VM with a few
command-line flags, and the toolkit produces everything needed to install the
OS without any interaction: the answer file, the seed ISO, the VM itself, and
the post-installation handover.

The design goal is **one pipeline for every OS family**. The Ubuntu counter is open.
Customs also recognises Debian and RHEL, and the tower has a route for
each, but neither answer generator ships yet. Windows is planned as an
additional counter behind the same interface.

## How it works

The pipeline is layered, and each layer has a single responsibility:

```text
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
  whole flight. It checks the configuration first, sends the ISO through
  customs, gets a boarding pass from the tower, prepares the boot ISO and
  calls the runway. The user deals with the dispatch desk, not with each
  service in turn.
- **`baggage/autoinstall.sh`** — inspects an ISO and reports which OS family it
  belongs to. It knows nothing else, and that is on purpose.
- **`baggage/native/answer.sh`** — the tower. It routes the request to the
  right counter, then packs the answer and its baggage into the seed ISO.
- **`baggage/native/gen-answers/`** — family-specific generators. Each renders an
  answer file from a common set of flags: hostname, password hash, static
  network configuration, extra packages.
- **`baggage/native/iso-patch.sh`** — remasters an installer ISO when its version needs a
  legacy kernel cmdline (Ubuntu 20.04.x is the first such case). Patched ISOs
  are cached, so the remaster happens once per ISO, not once per VM.
- **`vm.sh`** — the runway. It is OS-agnostic: it accepts any installer ISO
  and any seed ISO, attaches them as two CD-ROMs with an explicit boot
  order, and drives the installation lifecycle.

### The success contract

Every answer file must end the installation with a poweroff (Ubuntu:
`shutdown: poweroff`). This makes the VM state observable from the outside:
when `virsh domstate` reports `shut off`, the runway has its signal. The
runway then detaches the CD-ROMs so the next boot cannot fall back into the
installer, and starts the system from disk.

This is what keeps the pipeline scriptable end to end — no parsing of
installer logs, no watching a console. A landing is not a login test,
though. `OK: vm-01` means the dispatcher finished its work. Log in on the
console, or over SSH if enabled, to check the installed guest.

## Quick start

The recommended first run is one command through the dispatcher:

```bash
sudo ./dispatcher.sh --auto -n vm-01 \
    -s /media/isos/ubuntu-24.04-live-server-amd64.iso \
    -P '<user password>' \
    -i 192.168.122.10/24 -g 192.168.122.1
```

`-P` takes the guest user's password, not a hash. There is no separate
hashing step and no helper to run first. If you do not want the password
in your Bash history, read it with `read -rs -p 'Guest password: ' guest_pw`
and use `-P "$guest_pw"` in the command above. Unset `guest_pw` afterwards.
The value is still passed as a command-line argument.

The dispatcher does the rest. Boot ISOs can be reused; the boarding pass
belongs to this VM and is removed after a successful run.

If the installation appears to stall, leave the dispatcher and the VM
running. Open the same libvirt connection in virt-manager, select `vm-01`
and open its console. You can see what the installer is waiting for without
restarting the flight or switching to `--manual`.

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
needed after installation. The dispatcher removes it after a successful run and
keeps it if the runway fails. The pipeline is reproducible from flags,
not from artifacts.

Baggage is what travels *into* the VM:

- a local package directory — files grafted into the ISO, installed by post-install
  scripts (deb packages for the Ubuntu counter, and so on);
- `baggage/native/templates/` — custom user-data templates (selected with `-t`).

Generators are only allowed to load baggage described in their usage.
Cross-family baggage would live in separate per-family directories rather
than one mixed pile.

## Adding a new OS family

A new counter needs an answer generator, a route from the tower and a
family name from customs:

1. **A generator** in `baggage/native/gen-answers/` that renders the family's answer
   file (kickstart for RHEL, preseed for Debian, `autounattend.xml` for
   Windows).
2. **One mapping line** in `baggage/native/answer.sh`:
   `windows) GEN=.../gen-windows-answer.sh ;;`
3. **One detection branch** in `baggage/autoinstall.sh` (installer markers,
   `install.wim`, ...).

Differences between families are hidden inside their generators. For a family that customs already
recognises and the tower already routes, start with the missing generator.
The runway already has `--uefi` and `--tpm` for the planned Windows counter.

## Project dictionary

The project name comes from an airport analogy that fits the design:

| Term | Meaning |
|---|---|
| terminal | the project root |
| dispatch desk | `dispatcher.sh`, the flight dispatcher — runs the whole pipeline |
| tower | `baggage/native/answer.sh`, the request dispatcher |
| customs | `baggage/autoinstall.sh`, the ISO gate |
| refit | `baggage/native/iso-patch.sh`, remasters an installer ISO when a version needs a legacy cmdline |
| counters | `baggage/native/gen-answers/`, family-specific generators |
| baggage | local packages and templates — files that travel into the VM |
| boarding pass | the seed ISO, printed once per VM |
| runway | `vm.sh`, VM creation and installation |
| landing | the installer powering off — the success contract |

## Project structure

```text
kvm-airport/
├── dispatcher.sh                 # one command for the whole flight
├── vm.sh                         # the runway: create VM, install, hand over
├── baggage/
│   ├── autoinstall.sh            # customs: detect the OS family
│   └── native/
│       ├── answer.sh             # the tower: route the request, pack the seed
│       ├── gen-answers/
│       │   └── gen-ubuntu-answer.sh
│       ├── gen-networks/         # detect the network stack, render its config
│       ├── iso-patch.sh          # refit an installer ISO when needed
│       └── templates/            # user-data and meta-data templates
├── tests/                        # Bats tests
└── seeds/                        # generated at runtime, not part of the clone
    └── .boot/                    # cached boot ISOs
```

## Roadmap

- Network selection on the dispatcher level: `--net SPEC` (pass-through of
  `vm.sh --network`) and `--dhcp`, with validation so that DHCP and static
  addressing cannot be requested at the same time.
- The Windows counter behind the same interface (`autounattend.xml`).

## License

Licensed under the [GNU Affero General Public License v3.0](LICENSE) — free
for everyone, forever.

