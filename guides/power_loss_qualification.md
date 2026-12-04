# Disposable VM power-loss qualification

`qualification/power_loss_fixture.py` exercises four physical storage boundaries
in a disposable Linux guest, abruptly kills the **entire owned QEMU process**,
boots a fresh guest process, and verifies the recovered revision-4 bytes against
the last receipt captured by the host. It runs real SDK source and real ext4 I/O.
The internal fault hooks select the interruption point; they do not replace file
writes, syncs, recovery, or either integrity reader.

This is a separate `sdk-power-loss` qualification gate. Ordinary software release
evidence records this coverage as **NOT RUN** unless this gate has a complete,
passing report. A missing image, tool, guest runtime, or usable backing filesystem
is a capability failure, not a successful power-loss test. Source fault-hook
evidence is distinct from proof that unchanged installed package archives pass
their consumer matrix.

## Scope of the durability claim

SIGKILL discards the guest VM, its RAM, and its unsynced guest page cache. The
host and physical storage remain running. A passing run establishes the tested
guest filesystem and SDK ordering under that VM interruption model. It does not
establish physical host power-cut behavior, controller battery guarantees,
drive-cache honesty, or durability on another filesystem or machine.

All virtual disks use explicit qcow2 block nodes. Their file nodes use
`cache.direct=true` and `cache.no-flush=false`; virtio guest write caches remain
enabled so guest flushes must reach the backing implementation. The driver checks
the actual cache and read-only flags through QMP and records them, the full QEMU
argv, host kernel, and backing mount. It never selects unsafe caching or
silently falls back when direct I/O is unavailable. These options follow the
[QEMU invocation specification](https://www.qemu.org/docs/master/system/invocation.html)
and [QMP block-node interface](https://www.qemu.org/docs/master/interop/qemu-qmp-ref.html).

Each case creates a new private OS overlay backed by the supplied **read-only**
base image and a new blank 512 MiB data image. It never attaches a host block
device or a preexisting guest's writable disk. The SDK checkout is shared through
read-only 9p. Guest networking is restricted to the private user network with
SSH forwarded on a host loopback port. SSH requires the image's pinned ed25519
host key, the explicitly supplied private client key, and public-key-only
authentication. User SSH configuration and password prompts are disabled.

## Prepare the supplied guest once

The fixture deliberately consumes an already provisioned, locally supplied image.
It does not download an operating system, access an existing running guest, or
install packages over the network. Provision a standalone, unencrypted,
BIOS-bootable x86_64 qcow2 Linux image, with no backing image or external data file,
whose virtual OS disk is at most 64 GiB. Keep its build log and exact versions.

The image must contain:

- Elixir **1.20.5** and OTP **29.1.2**, matching the checkout's `.tool-versions`.
  The full OTP patch version must be available in `releases/29/OTP_VERSION`.
- A pinned OpenSSH server with stable ed25519 host keys. Enable root login only
  with the fixture's dedicated public key; disable password and interactive
  authentication. The SSH daemon must start on port 22 at boot, and `sshd -V`
  must report the exact portable OpenSSH version recorded in the manifest.
- BIOS boot, virtio PCI disk and network drivers, DHCP on the virtio network,
  Linux 9p/9pnet_virtio support, and ext4 support. The fixture uses QEMU TCG and
  does not need nested virtualization or KVM privileges.
- Bash, GNU `stat`, `flock`, `mount`, `findmnt`, `mkfs.ext4`, `blkid`, `blockdev`,
  `readlink`, and ordinary coreutils. `elixir`, `flock`, and `sshd` must be visible
  in the root SSH command's noninteractive PATH. Provision all runtime files
  beforehand; no Mix dependency fetch occurs in the guest.

Use a quiet disposable image without automatic upgrades or workloads. The test
formats only the newly created data disk, selected by a per-case virtio serial
and checked for its exact size and absence of an existing filesystem. It mounts
that disk under a fresh nonce directory, creates an ownership marker, and syncs
the initial filesystem before capture. Recovery verifies that same marker and
mounts the existing ext4 filesystem without formatting it.

On the host, set the three inputs to absolute regular files. The SSH private key
must be owned by the invoking user with mode 0600 or stricter. Keep these files
outside the checkout and evidence directories.

```sh
export MED_EX_POWER_LOSS_IMAGE=/srv/med-qc/guest.qcow2
export MED_EX_POWER_LOSS_GUEST_MANIFEST=/srv/med-qc/guest.json
export MED_EX_POWER_LOSS_SSH_KEY=/srv/med-qc/guest-client-key
```

Create the manifest from the image's recorded public host key and actual pinned
OpenSSH version. Set `MED_EX_POWER_LOSS_HOST_PUBLIC_KEY` to the saved
`ssh_host_ed25519_key.pub` file and `MED_EX_POWER_LOSS_OPENSSH_VERSION` to the
version token obtained while provisioning that image. The following command
uses the real image checksum and refuses to overwrite an existing manifest:

```sh
python3 - <<'PY'
import hashlib, json, os
from pathlib import Path
image = Path(os.environ["MED_EX_POWER_LOSS_IMAGE"])
public = Path(os.environ["MED_EX_POWER_LOSS_HOST_PUBLIC_KEY"]).read_text().split()
digest = hashlib.sha256()
with image.open("rb") as source:
    for block in iter(lambda: source.read(1024 * 1024), b""):
        digest.update(block)
value = {
    "schema": "medex.power_loss_guest.v1",
    "architecture": "x86_64", "boot": "bios", "guest_user": "root",
    "image_sha256": digest.hexdigest(),
    "ssh_host_key": " ".join(public[:2]),
    "elixir_version": "1.20.5", "otp_version": "29.1.2",
    "openssh_version": os.environ["MED_EX_POWER_LOSS_OPENSSH_VERSION"],
}
with Path(os.environ["MED_EX_POWER_LOSS_GUEST_MANIFEST"]).open("x") as output:
    json.dump(value, output, indent=2, sort_keys=True)
    output.write("\n")
PY
```

The driver requires exact manifest keys and runtime pins, verifies the image
SHA-256 before starting, and checks it again after execution. The image manifest
hash and actual tool versions are retained in the report. The SDK source hash
includes every compiled Core/Capture module, the fixture helper, the worker,
the driver, the independent reader, executable bits, and runtime pins. The guest
recomputes that hash before reporting either capture or recovery evidence.

## Run the focused checks first

From the SDK checkout, run the offline driver tests before provisioning a VM:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 qualification/test_power_loss_fixture.py
```

These tests cover input validation, read-only disk and source configuration,
guest shell syntax, the receipt outcome matrix, private atomic reports,
preservation of the unclean image, cancellation, cleanup after failure, actual
owned-child termination, and abrupt owner death. They do not boot a VM and
cannot substitute for the four power-loss cases.

Create an owned parent directory and let the driver create new child evidence
directories. It refuses to overwrite an existing run:

```sh
power_loss_root=$(mktemp -d /var/tmp/med-power-loss.XXXXXXXX)
python3 qualification/power_loss_fixture.py \
  --sdk "$PWD" --evidence "$power_loss_root/capabilities" --check-capabilities
python3 qualification/power_loss_fixture.py \
  --sdk "$PWD" --evidence "$power_loss_root/run"
```

Host capability discovery exits 77 with `status: blocked`, `verdict: NOT RUN`
and precise reasons if required tools or inputs are missing. A successful
`--check-capabilities` exits zero but still records `verdict: NOT RUN`; it does
not boot the supplied image or claim its guest runtime has been exercised.
Actual guest prerequisites are checked on the first isolated boot, before any
power cut. Their failure is also blocked/NOT RUN. A failed storage assertion or
failure after a power cut is a qualification failure.

Boot and worker deadlines default to 180 seconds each. For a slower TCG host,
`--boot-timeout` and `--case-timeout` accept explicit values from 10 to 900
seconds. The command remains attached while the test runs. Use the harness's
bounded wait/owner mechanism instead of repeatedly invoking status commands.
The same driver is selected by the ecosystem runner's explicit
`full --gate sdk-power-loss`; normal full software coverage excludes that
optional fixture and records the separate NOT RUN classification.

## Cases and required observations

Every case first checkpoints two deterministic 960-sample s16le mono frames.
Their receipt is generation 3, durable sequence 2, durable sample 1920. The host
validates and fsyncs the canonical descriptor and receipt, then tells the guest
to arm the selected barrier and submit a third frame. At the barrier, the host
saves and fsyncs its cut-intent report before sending SIGKILL to QEMU.

| Case | Actual interruption point | Required cold-recovery result |
| --- | --- | --- |
| `after_append` | Complete group write, before file sync | Exact known receipt or a complete valid generation-4 group; a partial uncommitted tail may survive |
| `after_sync` | File sync returned, before a new receipt reached the host | Generation 4, durable sequence 3, durable sample 2880, including all three exact source frames |
| `roll_preamble_sync` | New chunk preamble synced, before its directory sync | Exact old receipt; the new chunk may be absent or contain a valid empty preamble |
| `roll_directory_sync` | New chunk preamble and directory synced, before group append | Exact old receipt and the complete empty second chunk |

The roll cases use an 8192-byte chunk limit. The worker checks that identity and
the two acknowledged groups occupy the first chunk before arming the fault.
The ordinary append cases use the normal chunk limit. No case relies on a delay
to guess when a sync happened, and no dying guest has to write a crash marker.

After QEMU exits with signal 9, the driver copies the exact unclean data image,
fsyncs the copy and directory, records its SHA-256, and seals the retained copy
with mode 0400 **before** ext4 journal replay. The original owned data image is
then attached to a fresh QEMU process. Recovery mounts ext4, acquires a fresh
exclusive root owner, calls SDK cold recovery with the captured known receipt,
and proves that the old fence cannot reopen for writing. The guest verifies
every recorded native range and hash against the deterministic source.

After the reader exits and releases its root owner, the filesystem is remounted
read-only. The host copies the bounded chunk inventory into a private snapshot,
runs the independent Python v4 parser with the known receipt, compares its
derived ranges and receipt to the SDK result, and separately reconstructs the
synthetic payload bytes. Complete header, body, chain, range, source, and receipt
failures keep a failed verdict. Cleanup never turns failed evidence into a pass.

## Evidence and process custody

`power-loss.json` starts as incomplete and becomes passed only after all four
case reports pass. It records the source/image hashes, capability results,
backing mount and cache policy, case report hashes, actual execution status, and
the separate `physical_host_power_loss: NOT RUN` classification. Each case owns:

- `case.json`, full numbered stdout/stderr logs, exact argv and guest setup stdin,
  monotonic start/duration, exit code or signal, first breach and full exception;
- `known-receipt.mej1`, `descriptor.mej1`, QMP running/cache/read-only observations,
  the actual cut and fresh-boot process IDs, and SDK/Python recovery reports;
- `unclean-data.qcow2` with its pre-replay checksum, the owned OS overlay and
  recovered data image, plus the final read-only `snapshot/f1/*.mec4` bytes.

The driver handles TERM, HUP, and INT through its normal failure and cleanup path.
Each directly owned QEMU/SSH child has a Linux parent-death SIGKILL guard with a
fork/registration race check; neither child is allowed to daemonize. Thus an
abrupt driver death cannot leave its VM running. The ecosystem leaf additionally
uses the common owner-pipe/subreaper supervisor for descendant custody. If the
driver itself dies abruptly, its incomplete report remains incomplete; missing
cleanup evidence is never presented as a clean run. Nothing deletes failed
images or reuses their data for a new qualification attempt.
