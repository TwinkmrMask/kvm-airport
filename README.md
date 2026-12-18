# kvm-airport

**kvm-airport** is a small collection of shell scripts that automates
unattended OS installation in KVM virtual machines. Describe a VM with a few
command-line flags, and the toolkit produces everything needed for the
installation: the answer file, its delivery media, the VM itself, and
the post-installation handover.

The design goal is **one pipeline for every supported installation mechanism**.
The Autoinstall and Preseed counters are open. Customs also recognises
Anaconda/Kickstart, but its answer generator and delivery route do not ship
yet. Windows is planned as an additional counter behind the same interface.

The airport handles **x86_64 / amd64** guests. Legacy 32-bit platforms are
outside its scope. An installer passing customs is not a promise that every
release using it has completed a real flight.

## How it works

The pipeline is layered, and each layer has a single responsibility:

```text
              +----------------+
 one command->|  dispatcher.sh |  the flight dispatcher:
              | (dispatch desk)|  runs the whole pipeline
              +--------+-------+  step by step
                       |
              +--------v-------+
   ISO -----> |   weather.sh   |  inspect the installer and its
              |    (customs)   |  automation mechanism
              +--------+-------+
                       |
              +--------v-------+
  flags ----> |    answer.sh   |  route the request to the
              |    (tower)     |  right generator
              +--------+-------+
                       |
              +--------v-------+
              |  gen-answers/  |  render the answer file
              |   (counters)   |  (autoinstall user-data
              +--------+-------+   or preseed.cfg)
                       |
              +--------v-------+
              |  answer media |  pack a cidata seed ISO,
              | (boarding pass)|  or prepare preseed.cfg
              +--------+-------+  for initrd injection
                       |
              +--------v-------+
              |     vm.sh      |  create the VM, deliver the answers,
              |    (runway)    |  wait for the installer to power
              +----------------+  off, detach media, boot from disk
```

- **`dispatcher.sh`** — the top-level orchestrator. One command runs the
  whole flight. It checks the configuration first, sends the ISO through
  customs, gets a boarding pass from the tower, prepares the boot route and
  calls the runway. The user deals with the dispatch desk, not with each
  service in turn.
- **`baggage/weather.sh`** — inspects an ISO and reports a confirmed
  installer/automation pair: Subiquity/Autoinstall, Debian Installer/Preseed
  or Anaconda/Kickstart. It does not choose a route from the ISO filename.
  Recognising an installer does not mean its counter is open.
- **`baggage/native/answer.sh`** — the tower. It routes the request by answer
  format, hashes the password when needed, and prepares the boarding pass.
  Autoinstall gets a `cidata` seed ISO; Preseed gets a standalone
  `preseed.cfg`, not a cloud-init ISO.
- **`baggage/native/gen-answers/`** — mechanism-specific generators.
  `gen-autoinstall.sh` renders Autoinstall user-data;
  `gen-preseed.sh` renders Debian Installer answers. The counters share
  core flags such as hostname and password hash, but their output formats
  and delivery requirements are different.
- **`baggage/native/network/`** — prepares the network answers in the format
  the selected route needs: cloud-init network configuration for
  Autoinstall, or `netcfg` entries for Preseed. The installer network and
  the future installed system's network stack are not the same question.
- **`baggage/native/maintenance.sh`** — prepares an Autoinstall boot ISO
  with the required boot command line. The original ISO stays untouched;
  prepared boot images are kept under `seeds/.boot/` for reuse. The Preseed
  route uses direct kernel/initrd boot and does not need this refit.
- **`vm.sh`** — the runway. It is OS-agnostic: it accepts an installer ISO
  and either a seed ISO or an injected answer file with kernel/initrd
  paths, then drives the installation lifecycle.

### Two boarding routes

| Installer | Answers | Delivery | Status |
|---|---|---|---|
| Subiquity | Autoinstall user-data | `cidata` seed ISO plus prepared boot ISO | Implemented |
| Debian Installer | `preseed.cfg` | Injected into the installer initrd | Implemented |
| Anaconda | Kickstart | Not implemented | Detection only |

For Preseed, the dispatcher currently uses `install.amd/vmlinuz` and
`install.amd/initrd.gz`. A different layout needs a delivery change even if
customs recognises Debian Installer. A Debian-based live ISO using another
installer is not automatically a Preseed flight.

The Debian Installer generator is a Debian installation profile. Sharing
the Preseed mechanism does not make its mirror, package and task choices
suitable for every derivative.

### The success contract

Every answer file must end the installation with a poweroff (Ubuntu:
`shutdown: poweroff`). This makes the VM state observable from the outside:
when `virsh domstate` reports `shut off`, the runway has its signal. The
runway then detaches the CD-ROMs so the next boot cannot fall back into the
installer, and starts the system from disk.

This is what keeps the pipeline scriptable end to end — no parsing of
installer logs, no watching a console. A landing is not a login test,
though: a powered-off VM alone cannot prove the installation succeeded.
`OK: vm-01` means the dispatcher finished its work. Log in on the console,
or over SSH if enabled, to check the installed guest.

## Quick start

The recommended first run is one command through the dispatcher. Start at
the terminal — the project root — on a working KVM/libvirt host.

### Autoinstall

```bash
sudo ./dispatcher.sh --auto -n ubuntu-01 \
    -s /media/isos/ubuntu-24.04-live-server-amd64.iso \
    -P '<user password>' \
    -i 192.168.122.10/24 -g 192.168.122.1
```

### Preseed

```bash
sudo ./dispatcher.sh --auto -n debian-01 \
    -s /media/isos/debian-amd64-netinst.iso \
    -P '<user password>' \
    -i 192.168.122.11/24 -g 192.168.122.1
```

Use the actual path to your installer ISO. The dispatcher inspects its
contents; the example filenames are not detection rules.

**`--auto` authorises unattended installation.** On the Preseed route, the
dispatcher selects `/dev/vda` for automatic partitioning. This is the new
VirtIO disk created for the guest, not a host disk. Running the Preseed
counter on its own without `--disk` leaves partitioning interactive.

`-P` takes the guest user's password, not a hash. There is no separate
hashing step and no helper to run first. If you do not want the password
in your Bash history, read it at a silent prompt:

```bash
read -rsp 'Guest password: ' guest_pw
printf '\n'
```

Use `-P "$guest_pw"` in the dispatcher command, then run `unset guest_pw`
afterwards. The value is still passed as a command-line argument and can
be visible to processes with permission to inspect it. An existing SHA-512
crypt hash can be supplied with `-p` instead; do not pass both options.

The dispatcher does the rest. Boot ISOs can be reused; the boarding pass
belongs to this VM and is removed after a successful run. Use `--keep-seed`
to retain it. If the runway fails, the answer artifact is kept for inspection.

Pass `-i` and `-g` together for static addressing; the gateway is also used
as DNS by the dispatcher. Omit both to leave network setup to the route's
defaults. There is no dispatcher-level `--dhcp` or `--config` option yet.

If the installation appears to stall, leave the dispatcher and the VM
running. Open the same libvirt connection in virt-manager, select the
running VM and open its console. You can see what the installer is waiting
for without restarting the flight or switching to `--manual`.

## vm.sh

`vm.sh` creates the virtual machine and drives it through the installation
lifecycle. It is an airport service, not a second command needed after the
dispatcher.

Three modes:

- **`--auto`** — the unattended pipeline. Accepts either `-e SEED.iso` or
  `--initrd-inject FILE` with `--kernel` and `--initrd`. The console is
  detached (`--noautoconsole`), automatic reboot is suppressed with
  `--noreboot`, and the script polls `virsh domstate` every 10 seconds.
  After `shut off`, it detaches the CD-ROMs and starts the system from disk.
  On timeout (1 hour by default), it fails with console/debugging pointers.
- **`--manual`** — installer ISO only; installation is interactive. Open the
  VM console as needed. After installation, remove the CD-ROMs manually or
  with the `detach-cdroms` mode.
- **`detach-cdroms -n vm-01`** — maintenance: detach the CD-ROMs of an
  existing VM, for example after a manual installation.

Key properties:

- **Value priority: flags > `--config` > defaults.** A JSON config is read
  before flags are parsed, so an explicitly passed flag overrides the file,
  and the file overrides defaults. This interface belongs to `vm.sh`, not
  `dispatcher.sh`.
- The disk is created in `/var/lib/libvirt/images/kvm-airport/` by default.
  An existing domain is refused; an existing disk is refused unless
  `--overwrite` is given explicitly. `--overwrite` does not replace a domain.
- Automatic installation uses a VirtIO system disk. The Preseed dispatcher
  profile addresses it as `/dev/vda`.
- `--uefi` and `--tpm` provide firmware/device options for guests that need
  them, including future Windows work. They do not implement unattended
  Windows installation.
- `--keep-cdroms` is a debugging aid: the media stay attached and the guest
  stays off after landing. Do not start it blindly back into the installer.
- `--no-start` detaches media but leaves the guest off for a manual start.
- `KVM_AIRPORT_URI` selects the libvirt connection (default:
  `qemu:///system`). Use the same connection when opening virt-manager.

A config example for **direct `vm.sh` use**, with an already prepared boot
ISO and seed:

```json
{
  "name": "vm-01",
  "iso": "/absolute/path/to/prepared-autoinstall.iso",
  "seed": "/absolute/path/to/seeds/vm-01-seed.iso",
  "vcpus": 2,
  "memory": 4096,
  "disk_size": 25,
  "timeout": 3600
}
```

```bash
sudo ./vm.sh --auto --config /absolute/path/to/vm-01.json
```

This starts the runway only. It does not inspect the installer, render
answers or prepare the boot ISO. For the whole flight, use the dispatcher.

## Notes on restricted networks

The airport prepares the answer files locally, and prepared Autoinstall
boot ISOs are kept locally for reuse. That does not make every flight
offline-capable.

A netinst image may still need a package mirror. The installer, selected
packages and any update steps decide what must be reachable during the
flight. For an offline or air-gapped environment, check that the chosen
media or a reachable local mirror supplies everything the profile requests.

Disabling periodic updates in the installed guest is not the same as
preventing every network request during installation. Test the actual
image and profile on the restricted network before relying on that route.

## The seed ISO and baggage

The boarding pass is prepared per VM, but its envelope depends on the counter:

- **Autoinstall** — `seeds/<name>-seed.iso`, labelled `cidata`, containing
  `user-data`, `meta-data` and a `network-config` when static networking is
  requested. The current metadata uses the VM name as its `instance-id`.
- **Preseed** — `seeds/<name>/preseed.cfg`, injected into the installer
  initrd before initial network setup. It is not a seed ISO, and a `cidata`
  disc is not a substitute for this delivery route.

The dispatcher removes the answer artifact after a successful run and
keeps it if the runway fails. `--keep-seed` retains it deliberately;
`--keep-cdroms` also preserves it for debugging. Prepared boot ISOs live
separately under `seeds/.boot/`.

Baggage is what travels *into* the VM: templates, installer answers and any
extra files explicitly supported by a counter. Templates live under
`baggage/native/templates/`. Their presence does not mean the dispatcher
accepts arbitrary template or local-package options.

Generators are only allowed to load baggage described in their usage.
A file lying in `baggage/` is not automatically packed or installed.
Different answer formats must not share one mixed pile just because their
guest systems have a common ancestor.

Answer artifacts contain password hashes and installation settings. Treat
them as private flight documents, including retained debugging copies.

## Adding a new installation mechanism

A new airline does not always need a new counter. First check whether its
installer accepts an existing answer format and whether the current profile
and delivery route fit.

A genuinely new mechanism needs:

1. **Detection** in `baggage/weather.sh`, based on installer contents and
   capabilities rather than a distribution name in the filename.
2. **A generator** in `baggage/native/gen-answers/` that renders the answer
   file from the common core flags, plus documented format-specific options.
3. **A route from the tower** in `baggage/native/answer.sh`, including the
   correct packaging. Not every boarding pass is a cloud-init seed ISO.
4. **A delivery route** in `dispatcher.sh` and, if needed, a generic runway
   capability in `vm.sh`. Answers must reach the installer at the right time.
5. **Tests** for detection, rendering, delivery and failure propagation,
   followed by a real installation and a login after landing.

Differences belong in the profile, generator and delivery route, not in
OS-name checks spread across the runway. Anaconda detection alone does not
complete Kickstart support. The planned Windows counter will also need
answer delivery and lifecycle checks, not just an `autounattend.xml` file.

## Tests

Run the Bats suite from the terminal:

```bash
bats tests/
```

Tests using stand-ins for mounting or libvirt check the airport services and
their handovers without creating a real VM. Root-dependent checks and
checks requiring real installer images may need additional setup; read the
conditions in `tests/` before treating a skipped check as a completed flight.

A missing boarding pass should be caught at the tower, not on the runway.
A generator or packer failure must propagate as a non-zero exit status,
not be followed by an `OK:` sign.

A green suite is not a substitute for a flight with a real installer and
a login after landing. Keep release compatibility claims tied to those
flights, not just to a recognised installer marker.

## Project dictionary

The project name comes from an airport analogy that fits the design:

| Term | Meaning |
|---|---|
| terminal | the project root |
| flight | one VM installation |
| dispatch desk | `dispatcher.sh`, the flight dispatcher — runs the whole pipeline |
| tower | `baggage/native/answer.sh`, routes answers and prepares their delivery artifact |
| customs | `baggage/weather.sh`, the installer/automation gate |
| refit | `baggage/native/maintenance.sh`, prepares an Autoinstall boot ISO |
| counters | `baggage/native/gen-answers/`, mechanism-specific answer generators |
| baggage | templates and explicitly supported extra files that travel into the VM |
| boarding pass | the per-VM answer artifact: a seed ISO or `preseed.cfg` |
| runway | `vm.sh`, VM creation, installation and handover |
| landing | the installer powering off — the handover signal, not a guest login test |

## Project structure

```text
kvm-airport/
├── LICENSE
├── README.md
├── dispatcher.sh                 # one command for the whole flight
├── vm.sh                         # the runway: create VM, install, hand over
├── baggage/
│   ├── weather.sh                # customs: detect installer + automation
│   └── native/
│       ├── answer.sh             # the tower: route and prepare answers
│       ├── gen-answers/          # counters: render the answer format
│       │   ├── gen-autoinstall.sh
│       │   └── gen-preseed.sh
│       ├── network/              # prepare route-specific network answers
│       │   ├── detect-network.sh
│       │   ├── gen-netcfg.sh
│       │   ├── gen-netplan.sh
│       │   └── gen-network.sh
│       ├── maintenance.sh        # refit an Autoinstall boot ISO
│       └── templates/
│           ├── meta-data.yaml
│           └── user-data.yaml
├── tests/                        # Bats checks for the airport services
└── seeds/                        # generated at runtime, not part of the clone
    ├── .boot/                    # reusable prepared boot ISOs
    ├── <name>-seed.iso           # Autoinstall boarding pass
    └── <name>/
        └── preseed.cfg           # Preseed boarding pass
```

The network directory above is `baggage/native/network/`, matching the
current Debian branch and the path used by `answer.sh`.

## Roadmap

- Complete the Kickstart counter and its delivery route behind the existing
  Anaconda detection.
- Discover compatible amd64 Debian Installer kernel/initrd paths rather than
  relying on one `install.amd/` layout.
- Record a real-installation compatibility matrix for the supported routes.
- Network selection on the dispatcher level: `--net SPEC` (pass-through of
  `vm.sh --network`) and `--dhcp`, with validation so that DHCP and static
  addressing cannot be requested at the same time.
- The Windows counter behind the same interface (`autounattend.xml`).

## License

Licensed under the [GNU Affero General Public License v3.0](LICENSE) — free
for everyone, forever.
