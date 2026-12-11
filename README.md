# kvm-airport

**kvm-airport** is a small collection of shell scripts that automates unattended OS installation in KVM virtual machines. Describe a VM with a few command-line flags, and the toolkit produces everything needed to install the OS without any interaction: the answer file, the seed ISO, the VM itself, and the post-installation handover.

The design goal is **one pipeline for every OS family**. Ubuntu is implemented first; RHEL, Debian and Windows are planned as additional "counters" behind the same interface.

## How it works

The pipeline is layered, and each layer has a single responsibility:

```
             +--------------+
   ISO --->  | autoinstall  |  detect the OS family
             |  (customs)   |  -> "ubuntu" / "rhel" / ...
             +------+-------+
                    |
             +------v-------+
  flags ---> |   answer.sh  |  route the request to the
             |   (tower)    |  right generator
             +------+-------+
                    |
             +------v-------+
             |  gen-answers |  render the answer file
             |  (counters)  |  (autoinstall user-data,
             +------+-------+   kickstart, autounattend, ...)
                    |
             +------v-------+
 baggage --> |   seed ISO   |  pack answers + baggage
             |  (boarding   |  into a tiny one-shot ISO
             |     pass)    |
             +------+-------+
                    |
             +------v-------+
             |    vm.sh     |  create the VM, attach both ISOs,
             |  (runway)    |  wait for the installer to power
             +--------------+  off, detach the media, boot from disk
```

- **`autoinstall.sh`** — inspects an ISO and reports which OS family it belongs to. It knows nothing else, and that is on purpose.
- **`answer.sh`** — the dispatcher. It routes an installation request to the right generator based on the family, forwarding all remaining flags as-is.
- **`gen-answers/`** — family-specific generators. Each renders an answer file from a common set of flags: hostname, password hash, static network configuration, extra packages.
- **`vm.sh`** — the runway. OS-agnostic: it accepts any installer ISO and any seed ISO, attaches them as two CD-ROMs with an explicit boot order, and drives the installation lifecycle.

### The success contract

Every answer file must end the installation with a poweroff (Ubuntu: `shutdown: poweroff`, Windows: `shutdown /s /t 0`). This makes the VM state observable from the outside: when `virsh domstate` reports `shut off`, the installation has finished. The runway then detaches the CD-ROMs so the next boot cannot fall back into the installer, and starts the system from disk.

This is what keeps the pipeline scriptable end to end — no parsing of installer logs, no watching a console.

## Quick start

```bash
# Generate the seed ISO for a VM
./answer.sh -s ubuntu-24.04-live-server-amd64.iso \
            -n vm-01 \
            -p '$6$...' \
            -i 192.168.122.10/24 -g 192.168.122.1 \
            -P ./baggage/packages

# Create the VM, install, detach media, boot from disk
sudo ./vm.sh -n vm-01 \
             -s ubuntu-24.04-live-server-amd64.iso \
             -e ./seeds/vm-01-seed.iso \
             --disk-size 25
```

Requirements: `libvirt`, `virt-install`, `genisoimage` (or equivalent), `xorriso`. A running `default` libvirt network is expected.

## The seed ISO and baggage

The seed ISO is a **boarding pass**: it is printed per-VM at generation time (its `instance-id` embeds a fresh UUID), used exactly once, and is not needed after installation. Delete it once the VM has booted successfully — the pipeline is reproducible from flags, not from artifacts.

`baggage/` holds everything that travels *into* the VM:

```
baggage/
+-- packages/      # files grafted into the ISO, installed by post-install scripts
+-- templates/     # custom user-data templates (selected with -t)
```

Generators are only allowed to load baggage described in their usage — deb packages for the Ubuntu counter, and so on. Cross-family baggage would live in separate per-family directories rather than one mixed pile.

## Adding a new OS family

Adding a family means three small, local changes — the seed ISO mechanics, the VM lifecycle and the success contract stay untouched:

1. **A generator** in `gen-answers/` that renders the family's answer file (kickstart for RHEL, preseed for Debian, `autounattend.xml` for Windows).
2. **One mapping line** in `answer.sh`: `rhel) GEN=.../gen-rhel-answer.sh ;;`
3. **One detection branch** in `autoinstall.sh` (kickstart markers, `install.wim`, ...).

Differences between families are hidden inside their generators. Windows is the only case with extra runway requirements (`--uefi` plus vTPM for Windows 11), which is already anticipated as a flag.

## Project dictionary

The project name comes from an airport analogy that fits the design:

| Term | Meaning |
|---|---|
| terminal | the project root |
| tower | `answer.sh`, the request dispatcher |
| customs | `autoinstall.sh`, the ISO gate |
| counters | `gen-answers/`, family-specific generators |
| baggage | `baggage/`, files that travel into the VM |
| boarding pass | the seed ISO, printed once per VM |
| runway | `vm.sh`, VM creation and installation |
| landing | the installer powering off — the success contract |

## Project structure

```
kvm-airport/
|-- autoinstall.sh        # detect OS family from an ISO
|-- answer.sh             # dispatch to the right generator
|-- gen-answers/          # family-specific answer generators
|-- vm.sh                 # create VM, install, hand over to the installed system
|-- baggage/              # files to be loaded into seed ISOs
|   |-- packages/
|   +-- templates/
+-- seeds/                # generated seed ISOs (one-shot artifacts)
```

## License

Licensed under the [GNU Affero General Public License v3.0](LICENSE) — free for everyone, forever.

