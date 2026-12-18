# kvm-airport

One flight, one VM installation. You bring an installer ISO and tell the dispatch desk which machine you want. The airport takes care of customs, the boarding pass and the runway. You don't have to walk from counter to counter calling scripts yourself.

## First flight

Start at the terminal (the project root). You'll need a working KVM/libvirt host and a supported installer ISO. For an unattended first flight, use an Ubuntu installer: the Ubuntu counter is staffed. Customs can recognise Debian and RHEL, but their answer generators are not in place yet.

`dispatcher.sh` is the only desk you need. Give it the ISO, the settings for this VM and the guest user's password. If you keep your flight settings in a JSON file, `flights/` is the place for it.

The `-P` option takes the guest user's password, not a hash. To keep the literal password out of your shell history, read it at a silent Bash prompt:

```bash
read -rsp 'Guest password: ' guest_password
printf '\n'
```

Use `-P "$guest_password"` alongside the other options in your `dispatcher.sh` command. Once the command finishes, run `unset guest_password`. The silent prompt hides what you type; it does not hide command-line arguments from processes allowed to inspect them.

The dispatcher checks the configuration before sending the flight on its way. Don't hash the password beforehand, build the seed by hand or start `vm.sh` in a second terminal. Those are calls between airport services, not extra steps for you.

## How the airport works

1. **Dispatch desk — `dispatcher.sh`.** Checks the flight settings first. If something is missing, fix it here rather than finding out on the runway.
2. **Customs — `baggage/weather.sh`.** Inspects the installer ISO to find out which OS family has arrived. Recognising a family at customs doesn't mean its unattended-install counter is open.
3. **Tower and counters — `baggage/native/answer.sh` and `baggage/native/gen-answers/`.** The tower sends the request to the right counter. The counter prepares the installer answers; the tower packs the seed ISO. That's the boarding pass for this VM. Local packages ride along as baggage.
4. **Refit — `baggage/native/maintenance.sh`.** If the installer needs a different boot command line, this service prepares a boot ISO. A refit is not the boarding pass: the boot ISO starts the installer; the seed carries this flight's answers.
5. **Runway — `vm.sh`.** Creates the VM and starts the installation. When the installer powers off, the runway crew detaches the installation media and hands the machine over to its own disk.

## If the flight seems to have stopped

Leave `dispatcher.sh` and the VM running. Open **virt-manager**, choose the same libvirt connection the dispatcher is using, select the running VM and open its console. A quiet terminal can mean the installer is waiting for an answer about disk partitioning. The console shows you the question.

Don't restart the installation or switch to `vm.sh --manual` just to look inside a running VM.

## After landing

`OK: <vm-name>` means the script has finished. To check that the guest itself has booted from disk, log in through its console, or use SSH if networking and SSH are configured. The sign on the board and a working guest login tell you two different things.

## Tests

Run the Bats suite from the project root:

```bash
bats tests/
```

The ordinary tests use stand-ins for mounting and libvirt; they do not create a real VM. They check the boundaries between services as well as the services themselves. For example, if the seed packer fails, the tower must return a non-zero status and must not print `OK:`. A missing boarding pass should be caught at the tower, not on the runway.

Tests for scripts that require root may be skipped when run as a regular user. Two customs checks also take real ISOs. To include them, supply absolute paths to a supported installer and an unsupported image:

```bash
sudo env TEST_ISO=/absolute/path/to/supported-installer.iso \
         TEST_BAD_ISO=/absolute/path/to/unsupported-image.iso \
         bats tests/
```

A green suite checks the scripts and their handovers. It is not a substitute for a flight with a real installer and a login after landing.

## Project dictionary

| Term | Meaning |
|---|---|
| terminal | the project root |
| flight | one VM installation |
| dispatch desk | `dispatcher.sh`, the user's entry point for the whole flight |
| customs | `baggage/weather.sh`, the ISO gate |
| tower | `baggage/native/answer.sh`, routes the request and issues the seed |
| counters | `baggage/native/gen-answers/`, family-specific answer generators |
| refit | `baggage/native/maintenance.sh`, prepares a boot ISO when the installer needs a different command line |
| baggage | local packages and templates that travel into the VM |
| boarding pass | the seed ISO, printed once per VM |
| runway | `vm.sh`, VM creation, installation and handover |
| landing | the installer powering off — the signal to detach media and boot from disk |

## Project structure

```text
kvm-airport/
├── LICENSE
├── README.md
├── dispatcher.sh                 # one command for the whole flight
├── vm.sh                         # the runway: create VM, install, hand over
├── baggage/
│   ├── weather.sh                # customs: detect the OS family
│   └── native/
│       ├── answer.sh             # the tower: route the request, pack the seed
│       ├── gen-answers/          # counters: prepare the installer answers
│       │   ├── gen-autoinstall.sh
│       │   └── gen-preseed.sh
│       ├── network/              # prepare the guest network settings
│       │   ├── detect-network.sh
│       │   ├── gen-netcfg.sh
│       │   ├── gen-netplan.sh
│       │   └── gen-network.sh
│       ├── maintenance.sh        # refit an installer ISO when needed
│       └── templates/
│           ├── meta-data.yaml
│           └── user-data.yaml
└── tests/                        # Bats checks for the airport services
```

## Roadmap

- Fill the Debian and RHEL counters behind the existing routes.
- Network selection at the dispatch desk: `--net SPEC` (pass-through to `vm.sh --network`) and `--dhcp`, with validation so DHCP and static addressing cannot be requested for the same flight.
- Add the Windows counter behind the same interface (`autounattend.xml`).

## License

Licensed under the [GNU Affero General Public License v3.0](LICENSE) — free for everyone, forever.
