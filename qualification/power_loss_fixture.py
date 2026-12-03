#!/usr/bin/env python3
"""Owned QEMU guest power-loss qualification; never attach a host block device.

The supplied qcow2 base is opened read-only. Each case owns a new OS overlay and
a new blank data disk. A fault hook blocks the actual SDK writer, the host saves
its last acknowledged receipt, and SIGKILL cuts the whole QEMU guest. A fresh
QEMU process performs cold SDK recovery and an independent Python byte audit.
Missing prerequisites are NOT RUN (exit 77), never a simulated success.
"""
from __future__ import annotations

import argparse
import base64
import contextlib
import ctypes
import hashlib
import json
import os
from pathlib import Path
import re
import selectors
import shlex
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time
import traceback
import uuid

import verify_artifact as oracle

SCHEMA = "medex.power_loss.v1"
GUEST_SCHEMA = "medex.power_loss_guest.v1"
CASES = ("after_append", "after_sync", "roll_preamble_sync", "roll_directory_sync")
HOOKS = dict(zip(CASES, ("after_journal_append", "after_journal_sync",
                        "after_chunk_preamble_sync", "after_chunk_directory_sync")))
DATA_BYTES = 512 * 1024 * 1024
MAX_LOG = 16 * 1024 * 1024
MAX_LINE = 65_536
GUEST_SOURCE = "/mnt/med-ex-source"
WORKER = GUEST_SOURCE + "/qualification/power_loss_worker.exs"
SOURCE_FIXED = (".tool-versions", "qualification/power_loss_fixture.py",
                "qualification/power_loss_worker.exs", "qualification/verify_artifact.py",
                "core/med_capture/test/support/fixture_helper.exs")
LIBC = ctypes.CDLL(None, use_errno=True) if sys.platform == "linux" else None


class FixtureError(RuntimeError):
    """An actual prerequisite, execution, custody or integrity check failed."""


class CapabilityBlocked(FixtureError):
    """No power cut ran because the supplied host/guest fixture was unavailable."""


class FixtureCancelled(KeyboardInterrupt):
    def __init__(self, signum):
        self.signum = signum
        super().__init__(f"fixture cancelled by signal {signum}")


@contextlib.contextmanager
def cancellation_handlers():
    previous = {}
    cancelled = False

    def cancel(signum, _frame):
        nonlocal cancelled
        if not cancelled:
            cancelled = True
            raise FixtureCancelled(signum)

    try:
        for signum in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
            previous[signum] = signal.signal(signum, cancel)
        yield
    finally:
        for signum, handler in previous.items():
            signal.signal(signum, handler)


def parent_death_guard(parent_pid):
    """Linux kills each owned VM/SSH child if this driver dies, even by SIGKILL."""
    def install():
        if LIBC is None or LIBC.prctl(1, signal.SIGKILL, 0, 0, 0) != 0:
            raise OSError(ctypes.get_errno(), "cannot install parent-death SIGKILL")
        # Cover owner death between fork and prctl. These children never daemonize.
        if os.getppid() != parent_pid:
            os.kill(os.getpid(), signal.SIGKILL)
    return install


def require(condition, message):
    if not condition:
        raise FixtureError(message)


def digest_file(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def regular(path, *, private=False):
    path = Path(path).absolute()
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode), f"not a regular file: {path}")
    require(path.resolve() == path, f"symlink in input path: {path}")
    if private:
        require(info.st_uid == os.getuid(), "SSH key is not owned by the current user")
        require(info.st_mode & 0o077 == 0, "SSH private key must have no group/other access")
    return path


def atomic_json(path, value):
    """Publish a complete report and fsync both it and its owned directory."""
    path = Path(path)
    temporary = path.with_name("." + path.name + "." + uuid.uuid4().hex + ".part")
    try:
        with temporary.open("x", encoding="utf-8") as output:
            os.chmod(temporary, 0o600)
            json.dump(value, output, sort_keys=True, indent=2, allow_nan=False)
            output.write("\n")
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
        descriptor = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(descriptor)
        finally:
            os.close(descriptor)
    finally:
        temporary.unlink(missing_ok=True)


def write_bytes(path, value):
    with Path(path).open("xb") as output:
        os.chmod(path, 0o600)
        output.write(value)
        output.flush()
        os.fsync(output.fileno())


def seal_unclean_image(source, destination):
    """Retain the exact unclean data disk before ext4 performs journal replay."""
    regular(source)
    with Path(source).open("rb") as input_file, Path(destination).open("xb") as output:
        shutil.copyfileobj(input_file, output, 1024 * 1024)
        output.flush()
        os.fchmod(output.fileno(), 0o400)
        os.fsync(output.fileno())
    descriptor = os.open(Path(destination).parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)
    require(digest_file(source) == digest_file(destination), "unclean disk copy digest mismatch")
    return {"path": Path(destination).name, "sha256": digest_file(destination),
            "bytes": Path(destination).stat().st_size, "mode": "0400",
            "before_filesystem_replay": True}


def source_fingerprint(sdk):
    paths = [sdk / name for name in SOURCE_FIXED]
    for component in ("med_core", "med_capture"):
        paths.extend((sdk / "core" / component / "lib").rglob("*.ex"))
    require(len(paths) > len(SOURCE_FIXED), "SDK core source files are absent")
    entries = []
    for path in sorted(set(paths), key=lambda item: item.relative_to(sdk).as_posix()):
        regular(path)
        mode = path.stat().st_mode & 0o111
        entries.append(f"{path.relative_to(sdk).as_posix()}\0{digest_file(path)}\0{mode}\n")
    return hashlib.sha256("".join(entries).encode()).hexdigest()


def validate_guest_manifest(value, tool_versions):
    keys = {"schema", "architecture", "boot", "guest_user", "image_sha256",
            "ssh_host_key", "elixir_version", "otp_version", "openssh_version"}
    require(isinstance(value, dict) and set(value) == keys, "guest manifest has wrong keys")
    require(value["schema"] == GUEST_SCHEMA, "guest manifest schema mismatch")
    require(value["architecture"] == "x86_64" and value["boot"] == "bios",
            "fixture requires an x86_64 BIOS-bootable guest")
    require(value["guest_user"] == "root", "disposable guest requires root SSH provisioning")
    require(isinstance(value["image_sha256"], str) and
            re.fullmatch(r"[0-9a-f]{64}", value["image_sha256"]), "invalid image SHA-256")
    key = value["ssh_host_key"]
    require(isinstance(key, str) and
            re.fullmatch(r"ssh-ed25519 [A-Za-z0-9+/]+={0,2}", key),
            "guest manifest requires a pinned ssh-ed25519 host public key")
    try:
        decoded = base64.b64decode(key.split()[1], validate=True)
    except ValueError as error:
        raise FixtureError("invalid SSH host public key base64") from error
    require(len(decoded) == 51 and decoded[:19] == b"\0\0\0\x0bssh-ed25519\0\0\0\x20",
            "invalid SSH ed25519 key encoding")
    require(isinstance(value["openssh_version"], str) and
            re.fullmatch(r"OpenSSH_[0-9]+\.[0-9]+p[0-9]+", value["openssh_version"]),
            "guest OpenSSH version must be pinned exactly")
    require(value["elixir_version"] == tool_versions["elixir"].split("-otp-")[0],
            "guest Elixir differs from SDK .tool-versions")
    require(value["otp_version"] == tool_versions["erlang"],
            "guest OTP differs from SDK .tool-versions")
    return value


def tool_version(executable, flag):
    completed = subprocess.run([executable, flag], capture_output=True, timeout=15,
                               preexec_fn=parent_death_guard(os.getpid()), check=False)
    require(completed.returncode == 0, f"cannot query tool version: {executable}")
    output = completed.stdout + completed.stderr
    require(len(output) <= MAX_LINE, "tool version output exceeded bound")
    return output.decode("utf-8", "replace").splitlines()[0]


def capabilities(args):
    result = {"available": False, "reasons": [], "tools": {}, "checks": {}}
    if sys.platform != "linux":
        result["reasons"].append("Linux host required for owned process groups and QEMU disks")
    else:
        current = ctypes.c_int()
        if LIBC.prctl(2, ctypes.byref(current), 0, 0, 0) != 0:
            result["reasons"].append("Linux parent-death process custody is unavailable")
    for name in ("qemu-system-x86_64", "qemu-img", "ssh"):
        executable = shutil.which(name)
        if executable is None:
            result["reasons"].append(f"missing executable: {name}")
        else:
            try:
                result["tools"][name] = {"path": executable,
                    "version": tool_version(executable, "-V" if name == "ssh" else "--version")}
            except (OSError, FixtureError, subprocess.SubprocessError) as error:
                result["reasons"].append(str(error))
    supplied = (("image", "MED_EX_POWER_LOSS_IMAGE"),
                ("guest_manifest", "MED_EX_POWER_LOSS_GUEST_MANIFEST"),
                ("ssh_key", "MED_EX_POWER_LOSS_SSH_KEY"))
    for name, environment in supplied:
        if not getattr(args, name):
            result["reasons"].append(f"missing --{name.replace('_', '-')} or {environment}")
    try:
        sdk = Path(args.sdk).absolute()
        require(sdk.is_dir() and sdk.resolve() == sdk, "SDK must be a real absolute directory")
        # -fsdev's comma-delimited option syntax is never fed an ambiguous path.
        require(not any(c in str(sdk) for c in ",\n\r\0"), "SDK path contains QEMU option delimiters")
        result["checks"]["source_sha256"] = source_fingerprint(sdk)
        versions = dict(line.split() for line in (sdk / ".tool-versions").read_text().splitlines()
                        if line.strip() and not line.lstrip().startswith("#"))
        require("elixir" in versions and "erlang" in versions, "SDK runtime pins are absent")
        if args.guest_manifest:
            manifest_path = regular(args.guest_manifest)
            require(manifest_path.stat().st_size <= MAX_LINE, "guest manifest exceeds bound")
            manifest = validate_guest_manifest(json.loads(manifest_path.read_text()), versions)
            result["guest_manifest"] = manifest
            result["checks"]["guest_manifest_sha256"] = digest_file(manifest_path)
        if args.ssh_key:
            regular(args.ssh_key, private=True)
            result["checks"]["ssh_key_permissions"] = "private current-user regular file"
        if args.image:
            image = regular(args.image)
            require(image.stat().st_size > 0, "base image is empty")
            result["checks"]["image_sha256"] = digest_file(image)
            if "guest_manifest" in result:
                require(result["checks"]["image_sha256"] ==
                        result["guest_manifest"]["image_sha256"], "base image SHA-256 mismatch")
            if "qemu-img" in result["tools"]:
                completed = subprocess.run([result["tools"]["qemu-img"]["path"], "info",
                    "--output=json", str(image)], capture_output=True, timeout=30,
                    preexec_fn=parent_death_guard(os.getpid()), check=False)
                require(completed.returncode == 0, "qemu-img cannot inspect supplied base image")
                require(len(completed.stdout) <= MAX_LINE, "image metadata exceeds bound")
                info = json.loads(completed.stdout)
                require(info.get("format") == "qcow2", "base image must use qcow2")
                require(not info.get("backing-filename") and not info.get("encrypted"),
                        "base image must be standalone and unencrypted")
                require("data-file" not in json.dumps(info),
                        "base image must not depend on an external data file")
                require(0 < info.get("virtual-size", 0) <= 64 * 1024**3,
                        "guest virtual disk exceeds the 64 GiB fixture bound")
                result["checks"]["base_format"] = "standalone qcow2"
        require(shutil.disk_usage(args.evidence.parent).free >= 2 * 1024**3,
                "evidence filesystem needs at least 2 GiB free")
    except (OSError, ValueError, KeyError, FixtureError, subprocess.SubprocessError) as error:
        result["reasons"].append(str(error))
    result["available"] = not result["reasons"]
    return result


def backing_mount(path):
    selected = None
    target = str(Path(path).resolve())
    for line in Path("/proc/self/mountinfo").read_text().splitlines():
        fields = line.split()
        separator = fields.index("-")
        mount = re.sub(r"\\([0-7]{3})", lambda match: chr(int(match[1], 8)), fields[4])
        if target == mount or target.startswith(mount.rstrip("/") + "/"):
            if selected is None or len(mount) > len(selected["mount_point"]):
                selected = {"mount_point": mount, "filesystem": fields[separator + 1],
                            "major_minor": fields[2], "options": fields[5].split(",")}
    return selected


def terminate_owned(process, *, abrupt=False):
    """Reap only the process group created by this driver; never scan processes."""
    if process is None:
        return None
    if process.poll() is None:
        try:
            os.killpg(process.pid, signal.SIGKILL if abrupt else signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait(timeout=10)
    return process.returncode


class Commands:
    def __init__(self, directory):
        self.directory = Path(directory)
        self.entries = []

    def start(self, name, argv, *, stream=False, input_pipe=False):
        number = len(self.entries) + 1
        prefix = self.directory / f"{number:03d}-{name}"
        stdout = prefix.with_suffix(".stdout.log")
        stderr = prefix.with_suffix(".stderr.log")
        entry = {"child": name, "argv": list(argv), "cwd": str(self.directory),
                 "stdout": stdout.name, "stderr": stderr.name,
                 "started_monotonic": time.monotonic(), "status": "incomplete"}
        self.entries.append(entry)
        out = stdout.open("xb")
        err = stderr.open("xb")
        try:
            process = subprocess.Popen(argv, cwd=self.directory, start_new_session=True,
                preexec_fn=parent_death_guard(os.getpid()),
                stdin=subprocess.PIPE if stream or input_pipe else subprocess.DEVNULL,
                stdout=subprocess.PIPE if stream else out, stderr=err)
        except BaseException:
            out.close()
            raise
        finally:
            err.close()
            if not stream and not out.closed:
                out.close()
        return process, entry, out if stream else None

    @staticmethod
    def finish(process, entry):
        entry.update(status="complete", exit_code=process.returncode,
                     signal=-process.returncode if process.returncode and process.returncode < 0 else None,
                     elapsed_seconds=time.monotonic() - entry["started_monotonic"])

    def run(self, name, argv, *, timeout=60, input_bytes=None, check=True):
        process, entry, _ = self.start(name, argv, input_pipe=input_bytes is not None)
        try:
            if input_bytes is not None:
                entry["stdin_file"] = Path(entry["stdout"]).with_suffix(".stdin").name
                entry["stdin_sha256"] = hashlib.sha256(input_bytes).hexdigest()
                write_bytes(self.directory / entry["stdin_file"], input_bytes)
            process.communicate(input=input_bytes, timeout=timeout)
            require((self.directory / entry["stdout"]).stat().st_size <= MAX_LOG,
                    f"{name} output exceeded fixture bound")
            self.finish(process, entry)
            if check:
                require(process.returncode == 0,
                        f"{name} exited {process.returncode}; see {entry['stderr']}")
            return entry
        except BaseException:
            terminate_owned(process)
            self.finish(process, entry)
            raise
        finally:
            if process.stdin is not None:
                process.stdin.close()


class QMP:
    """Small bounded QMP client; waits on the socket, not a process busy loop."""
    def __init__(self, path, process, timeout=30):
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.socket.settimeout(5)
        self.buffer = b""
        self.sequence = 0
        deadline = time.monotonic() + timeout
        try:
            while True:
                require(process.poll() is None, "QEMU exited before QMP became ready")
                try:
                    self.socket.connect(str(path))
                    break
                except (FileNotFoundError, ConnectionRefusedError):
                    require(time.monotonic() < deadline, "QMP startup deadline exceeded")
                    time.sleep(0.1)
            require("QMP" in self.read(), "invalid QMP greeting")
            self.command("qmp_capabilities")
        except BaseException:
            self.socket.close()
            raise

    def read(self):
        while b"\n" not in self.buffer:
            block = self.socket.recv(65_536)
            require(block, "QMP closed before response")
            self.buffer += block
            require(len(self.buffer) <= 1024 * 1024, "QMP response exceeded bound")
        line, self.buffer = self.buffer.split(b"\n", 1)
        return json.loads(line)

    def command(self, name):
        self.sequence += 1
        identifier = self.sequence
        self.socket.sendall(json.dumps({"execute": name, "id": identifier}).encode() + b"\n")
        for _ in range(128):
            value = self.read()
            if value.get("id") == identifier:
                require("return" in value, f"QMP {name} failed: {value.get('error')}")
                return value["return"]
        raise FixtureError("QMP event bound exceeded")

    def close(self):
        self.socket.close()


def free_tcp_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def qemu_argv(executable, sdk, base, overlay, data, serial, port, qmp):
    require(re.fullmatch(r"medqc-[0-9a-f]{12}", serial), "invalid owned disk serial")
    argv = [executable, "-no-user-config", "-nodefaults", "-machine", "q35,accel=tcg",
            "-cpu", "max", "-m", "2048", "-smp", "2", "-display", "none",
            "-monitor", "none", "-serial", "stdio", "-no-reboot"]
    for name, path, read_only in (("base_file", base, True), ("os_file", overlay, False),
                                  ("data_file", data, False)):
        node = {"driver": "file", "node-name": name, "filename": str(path),
                "read-only": read_only, "cache": {"direct": True, "no-flush": False}}
        argv.extend(["-blockdev", json.dumps(node, separators=(",", ":"))])
    for node in ({"driver": "qcow2", "node-name": "base", "file": "base_file",
                  "read-only": True},
                 {"driver": "qcow2", "node-name": "os", "file": "os_file", "backing": "base"},
                 {"driver": "qcow2", "node-name": "data", "file": "data_file"}):
        argv.extend(["-blockdev", json.dumps(node, separators=(",", ":"))])
    argv.extend(["-device", "virtio-blk-pci,drive=os,bootindex=1,write-cache=on",
                 "-device", f"virtio-blk-pci,drive=data,serial={serial},write-cache=on",
                 "-netdev", f"user,id=network,restrict=on,hostfwd=tcp:127.0.0.1:{port}-:22",
                 "-device", "virtio-net-pci,netdev=network",
                 "-fsdev", f"local,id=source,path={sdk},security_model=none,readonly=on",
                 "-device", "virtio-9p-pci,fsdev=source,mount_tag=medex_source",
                 "-qmp", f"unix:{qmp},server=on,wait=off"])
    return argv


class Guest:
    def __init__(self, args, capability, directory, nonce):
        self.args = args
        self.capability = capability
        self.directory = directory
        self.nonce = nonce
        self.serial = "medqc-" + nonce[:12]
        self.mount = "/var/lib/med-ex-power-loss/" + nonce
        self.root = self.mount + "/custody"
        self.overlay = directory / "os-overlay.qcow2"
        self.data = directory / "owned-data.qcow2"
        self.commands = Commands(directory)
        self.vm = None
        self.vm_entry = None
        self.qmp = None
        self.socket_dir = tempfile.TemporaryDirectory(prefix="medex-qmp-")
        os.chmod(self.socket_dir.name, 0o700)
        self.boots = []
        self.cleanup = []

    def provision_images(self):
        qemu_img = self.capability["tools"]["qemu-img"]["path"]
        self.commands.run("create-os-overlay", [qemu_img, "create", "-f", "qcow2", "-F",
            "qcow2", "-b", str(Path(self.args.image).absolute()), str(self.overlay)], timeout=30)
        self.commands.run("create-owned-disk", [qemu_img, "create", "-f", "qcow2",
            str(self.data), str(DATA_BYTES)], timeout=30)
        for image in (self.overlay, self.data):
            regular(image)
            os.chmod(image, 0o600)

    def boot(self, phase):
        require(self.vm is None or self.vm.poll() is not None, "previous VM has not exited")
        self.port = free_tcp_port()
        host_key = self.capability["guest_manifest"]["ssh_host_key"]
        self.known_hosts = self.directory / (phase + "-known-hosts")
        write_bytes(self.known_hosts, f"[127.0.0.1]:{self.port} {host_key}\n".encode())
        qmp_path = Path(self.socket_dir.name) / (phase + ".socket")
        argv = qemu_argv(self.capability["tools"]["qemu-system-x86_64"]["path"],
            Path(self.args.sdk).absolute(), Path(self.args.image).absolute(), self.overlay,
            self.data, self.serial, self.port, qmp_path)
        self.vm, self.vm_entry, _ = self.commands.start("qemu-" + phase, argv)
        self.qmp = QMP(qmp_path, self.vm)
        status = self.qmp.command("query-status")
        require(status.get("running") is True, "QEMU did not reach running state")
        nodes = self.qmp.command("query-named-block-nodes")
        modes = {node["node-name"]: node.get("ro") for node in nodes}
        caches = {node["node-name"]: node.get("cache", {}) for node in nodes}
        require(modes.get("base") is True and modes.get("base_file") is True,
                "QMP did not confirm a read-only base image")
        require(modes.get("os") is False and modes.get("data") is False,
                "owned overlay/data disk are not writable")
        for name in ("base_file", "os_file", "data_file"):
            require(caches.get(name, {}).get("direct") is True and
                    caches.get(name, {}).get("no-flush") is False,
                    "QMP did not confirm direct I/O with honored flushes")
        boot = {"phase": phase, "pid": self.vm.pid, "qmp_status": status,
                "read_only_nodes": modes, "block_cache": caches}
        self.boots.append(boot)
        deadline = time.monotonic() + self.args.boot_timeout
        last = None
        while time.monotonic() < deadline:
            require(self.vm.poll() is None, "QEMU exited while waiting for guest SSH")
            last = self.commands.run("ssh-ready-" + phase, self.ssh(["true"]),
                                     timeout=8, check=False)
            if last["exit_code"] == 0:
                return
            time.sleep(1)
        raise FixtureError(f"guest SSH readiness deadline exceeded; last command: {last}")

    def ssh(self, arguments):
        return [self.capability["tools"]["ssh"]["path"], "-T", "-p", str(self.port),
                "-F", "/dev/null",
                "-i", str(Path(self.args.ssh_key).absolute()), "-o", "BatchMode=yes",
                "-o", "IdentitiesOnly=yes", "-o", "StrictHostKeyChecking=yes",
                "-o", "UserKnownHostsFile=" + str(self.known_hosts),
                "-o", "GlobalKnownHostsFile=/dev/null", "-o", "PasswordAuthentication=no",
                "-o", "KbdInteractiveAuthentication=no", "-o", "ConnectTimeout=3",
                "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2",
                "-o", "LogLevel=ERROR", "root@127.0.0.1", shlex.join(arguments)]

    def prepare(self, fresh):
        manifest = self.capability["guest_manifest"]
        script = guest_setup(self.serial, self.mount, self.nonce, manifest, fresh)
        self.commands.run("guest-prepare-" + ("capture" if fresh else "recovery"),
            self.ssh(["bash", "-seu", "-o", "pipefail"]),
            input_bytes=script.encode(), timeout=120)

    def cut(self):
        status = self.qmp.command("query-status")
        require(status.get("running") is True, "VM stopped before the requested abrupt cut")
        code = terminate_owned(self.vm, abrupt=True)
        self.commands.finish(self.vm, self.vm_entry)
        self.qmp.close()
        self.qmp = None
        require(code == -signal.SIGKILL, "QEMU was not terminated by the requested SIGKILL")
        return {"method": "SIGKILL owned QEMU process group", "qemu_pid": self.vm.pid,
                "qemu_exit_code": code, "pre_cut_status": status,
                "scope": "guest power loss; host filesystem and physical hardware remain alive"}

    def close(self):
        try:
            if self.vm is not None and self.vm.poll() is None and self.qmp:
                try:
                    self.qmp.command("quit")
                    self.vm.wait(timeout=10)
                except (OSError, ValueError, FixtureError, subprocess.TimeoutExpired):
                    terminate_owned(self.vm)
            code = terminate_owned(self.vm)
            if self.vm_entry is not None:
                self.commands.finish(self.vm, self.vm_entry)
            self.cleanup.append({"owned_qemu_reaped": self.vm is None or self.vm.poll() is not None,
                                 "exit_code": code})
        finally:
            if self.qmp:
                self.qmp.close()
                self.qmp = None
            self.socket_dir.cleanup()


def guest_setup(serial, mount, nonce, manifest, fresh):
    """All writable paths belong to the freshly created guest overlay/data disk."""
    require(re.fullmatch(r"[0-9a-f]{32}", nonce), "invalid fixture nonce")
    require(serial == "medqc-" + nonce[:12] and
            mount == "/var/lib/med-ex-power-loss/" + nonce, "unexpected owned guest path")
    values = {"disk": "/dev/disk/by-id/virtio-" + serial, "target": mount,
              "nonce": nonce, "source": GUEST_SOURCE,
              "elixir_pin": manifest["elixir_version"], "otp_pin": manifest["otp_version"],
              "ssh_pin": manifest["openssh_version"]}
    assignment = "\n".join(f"{key}={shlex.quote(value)}" for key, value in values.items())
    common = r'''
test "$(id -u)" = 0
for program in elixir flock stat mount findmnt mkfs.ext4 blkid blockdev readlink sshd; do
  command -v "$program" >/dev/null || { echo "missing guest tool: $program" >&2; exit 75; }
done
test "$(elixir -e 'IO.write(System.version())')" = "$elixir_pin"
# OTP_VERSION records the exact installed patch release, unlike otp_release.
actual_otp=$(elixir -e 'p = Path.join([to_string(:code.root_dir()), "releases",
to_string(:erlang.system_info(:otp_release)), "OTP_VERSION"]); IO.write(String.trim(File.read!(p)))')
test "$actual_otp" = "$otp_pin"
actual_ssh=$(sshd -V 2>&1)
test "${actual_ssh%%,*}" = "$ssh_pin"
test -b "$disk"
test "$(blockdev --getsize64 "$disk")" = 536870912
if findmnt -rn -S "$(readlink -f "$disk")" >/dev/null; then
  echo 'owned data disk was already mounted' >&2; exit 75
fi
mkdir -p "$source"
mount -t 9p -o trans=virtio,version=9p2000.L,ro medex_source "$source"
case ",$(findmnt -rn -o OPTIONS --target "$source")," in
  *,ro,*) ;; *) echo 'SDK source share is not read-only' >&2; exit 75 ;;
esac
'''
    if fresh:
        disk = r'''
test ! -e "$target"
if blkid -p "$disk" >/dev/null 2>&1; then
  echo 'new owned data disk unexpectedly has a filesystem' >&2; exit 75
else
  test "$?" = 2
fi
mkfs.ext4 -F -q -L medex-qc "$disk"
mkdir -m 700 -p "$target"
mount -t ext4 -o noatime "$disk" "$target"
printf '%s\n' "$nonce" >"$target/.fixture-owner"
chmod 600 "$target/.fixture-owner"
mkdir -m 700 "$target/custody"
sync
'''
    else:
        disk = r'''
test "$(blkid -s TYPE -o value "$disk")" = ext4
test "$(blkid -s LABEL -o value "$disk")" = medex-qc
test -d "$target"
mount -t ext4 -o noatime "$disk" "$target"
test "$(cat "$target/.fixture-owner")" = "$nonce"
test -d "$target/custody/f1"
'''
    return assignment + "\n" + common + disk


def worker_events(process, log, timeout):
    require(process.stdout is not None, "worker stdout pipe absent")
    deadline = time.monotonic() + timeout
    pending = b""
    total = 0
    with selectors.DefaultSelector() as selector:
        selector.register(process.stdout, selectors.EVENT_READ)
        while True:
            remaining = deadline - time.monotonic()
            require(remaining > 0, "guest worker event deadline exceeded")
            events = selector.select(min(remaining, 1))
            if not events:
                require(process.poll() is None, "guest worker exited without expected evidence")
                continue
            block = os.read(process.stdout.fileno(), 65_536)
            if not block:
                require(not pending, "guest worker ended with an incomplete event line")
                return
            total += len(block)
            require(total <= MAX_LOG, "guest worker output exceeded fixture bound")
            log.write(block)
            log.flush()
            pending += block
            while b"\n" in pending:
                line, pending = pending.split(b"\n", 1)
                require(len(line) <= MAX_LINE, "guest worker line exceeded fixture bound")
                if line.startswith(b"MEDQC\t"):
                    value = json.loads(line[6:])
                    require(isinstance(value, dict), "guest worker event is not an object")
                    yield value
            require(len(pending) <= MAX_LINE, "guest worker line exceeded fixture bound")


def validate_event(event, nonce, source_sha):
    require(event.get("nonce") == nonce and event.get("source_sha256") == source_sha,
            "guest worker nonce/source mismatch")
    require(event.get("event") in {"known", "reached", "recovered"}, "unknown worker event")


def known_from_event(event):
    raw = base64.b64decode(event["receipt_base64"], validate=True)
    known = oracle.canonical(raw, oracle.MAX_BODY)
    oracle.receipt(known)
    require(known["journal_generation"] == "3" and known["durable_sequence"] == "2" and
            known["durable_sample"] == "1920" and known["fence"] == "f1",
            "capture did not establish exactly two synced synthetic frames")
    descriptor = base64.b64decode(event["descriptor_base64"], validate=True)
    stream = oracle.canonical(descriptor, oracle.MAX_BODY)
    oracle.descriptor(stream)
    require(stream["descriptor_ref"] == known["descriptor_ref"], "descriptor/receipt mismatch")
    return raw, descriptor, known


def validate_recovered(case, known, recovered):
    oracle.receipt(recovered)
    for key in ("fence", "journal_id", "stream_id", "source_epoch", "descriptor_ref"):
        require(recovered[key] == known[key], "recovery changed receipt identity")
    if case in ("roll_preamble_sync", "roll_directory_sync"):
        require(recovered == known, "uncommitted rollover advanced the logical receipt")
    elif case == "after_sync":
        require((recovered["journal_generation"], recovered["durable_sequence"],
                 recovered["durable_sample"]) == ("4", "3", "2880"),
                "synced group was lost after VM power cut")
    else:
        require(case == "after_append", "unknown power-loss case")
        require(recovered == known or
                (recovered["journal_generation"], recovered["durable_sequence"],
                 recovered["durable_sample"]) == ("4", "3", "2880"),
                "unsynced append recovery is neither known prefix nor complete next group")


def capture(guest, case, source_sha, report):
    process, entry, log = guest.commands.start("capture-worker", guest.ssh([
        "elixir", WORKER, "capture", GUEST_SOURCE, guest.root, guest.nonce, case]), stream=True)
    known = None
    try:
        for event in worker_events(process, log, guest.args.case_timeout):
            validate_event(event, guest.nonce, source_sha)
            if event["event"] == "known":
                require(known is None, "duplicate known receipt event")
                raw, descriptor, known = known_from_event(event)
                write_bytes(guest.directory / "known-receipt.mej1", raw)
                write_bytes(guest.directory / "descriptor.mej1", descriptor)
                report["known_receipt"] = known
                atomic_json(guest.directory / "case.json", report)
                process.stdin.write(b"arm\n")
                process.stdin.flush()
            elif event["event"] == "reached":
                require(known is not None and event.get("point") == HOOKS[case],
                        "fault barrier arrived without the captured known boundary")
                report["fault_barrier"] = event
                report["status"] = "cut_pending"
                atomic_json(guest.directory / "case.json", report)
                report["cut"] = guest.cut()
                return known
            else:
                raise FixtureError("unexpected recovery event during capture")
        raise FixtureError("capture worker ended before fault barrier")
    finally:
        terminate_owned(process)
        guest.commands.finish(process, entry)
        log.close()
        if process.stdin:
            process.stdin.close()
        if process.stdout:
            process.stdout.close()


def copy_chunk(guest, name, destination):
    require(re.fullmatch(r"[0-9]{8}\.mec4", name) and int(name[:8]) in (1, 2),
            "unexpected guest snapshot filename")
    entry = guest.commands.run("snapshot-" + name[:8], guest.ssh([
        "cat", "--", guest.root + "/f1/" + name]), timeout=30)
    source = guest.directory / entry["stdout"]
    require(0 < source.stat().st_size <= oracle.MAX_CHUNK, "snapshot chunk size outside bound")
    write_bytes(destination / name, source.read_bytes())


def recover(guest, case, source_sha, known, report):
    encoded = base64.b64encode(oracle.encode(known)).decode()
    process, entry, log = guest.commands.start("recover-worker", guest.ssh([
        "elixir", WORKER, "recover", GUEST_SOURCE, guest.root, guest.nonce, encoded]), stream=True)
    recovered = None
    try:
        process.stdin.close()
        for event in worker_events(process, log, guest.args.case_timeout):
            validate_event(event, guest.nonce, source_sha)
            require(event["event"] == "recovered" and recovered is None,
                    "unexpected or duplicate recovery event")
            recovered = event
        process.wait(timeout=15)
        require(process.returncode == 0 and recovered is not None,
                "cold SDK recovery did not complete")
    finally:
        terminate_owned(process)
        guest.commands.finish(process, entry)
        log.close()
        process.stdout.close()
    validate_recovered(case, known, recovered["receipt"])
    require(recovered.get("old_fence_rejected") is True, "old fence could be reopened")
    names = recovered.get("chunk_names")
    require(names in [["00000001.mec4"], ["00000001.mec4", "00000002.mec4"]],
            "unexpected physical chunk inventory after recovery")
    guest.commands.run("quiescent-remount", guest.ssh([
        "mount", "-o", "remount,ro", guest.mount]), timeout=30)
    snapshot = guest.directory / "snapshot"
    snapshot.mkdir(mode=0o700)
    attempt = snapshot / "f1"
    attempt.mkdir(mode=0o700)
    for name in names:
        copy_chunk(guest, name, attempt)
    independent = oracle.verify_artifact(attempt, known=known, allow_open=True)
    require(independent["receipt"] == recovered["receipt"], "SDK/Python receipts disagree")
    history = oracle._attempt(attempt, oracle.Budget(), 0, known)
    require(history.segments == recovered["segments"], "SDK/Python physical ranges disagree")
    payloads = []
    for segment in history.segments:
        start = int(segment["first_sequence"])
        stop = int(segment["next_sequence"])
        expected = b"".join(bytes([sequence % 256, 0]) * 960 for sequence in range(start, stop))
        path = attempt / f"{int(segment['chunk']):08d}.mec4"
        with path.open("rb") as source:
            source.seek(int(segment["payload_offset"]))
            payload = source.read(int(segment["byte_size"]))
        require(payload == expected and hashlib.sha256(payload).hexdigest() == segment["sha256"],
                "native bytes differ from the independent synthetic source oracle")
        payloads.append(payload)
    native = b"".join(payloads)
    require(len(native) == int(independent["receipt"]["durable_sequence"]) * 1920,
            "native payload custody is incomplete")
    require(hashlib.sha256(native).hexdigest() == recovered["native_sha256"],
            "SDK/Python native payload digests disagree")
    if case == "roll_directory_sync":
        require(names == ["00000001.mec4", "00000002.mec4"] and
                independent["uncommitted_roll"] is True,
                "synced rollover directory lost its complete empty preamble")
    report.update(sdk_recovery=recovered, independent_verification=independent,
                  synthetic_source={"frame_bytes": 1920, "samples_per_frame": 960,
                                    "native_sha256": hashlib.sha256(native).hexdigest()},
                  snapshot_sha256={name: digest_file(attempt / name) for name in names})


def run_case(args, capability, case):
    directory = args.evidence / case
    directory.mkdir(mode=0o700)
    nonce = uuid.uuid4().hex
    report = {"schema": SCHEMA, "case": case, "nonce": nonce, "status": "incomplete",
              "verdict": "NOT RUN", "fixture_kind": "source internal fault hook",
              "started_monotonic": time.monotonic()}
    atomic_json(directory / "case.json", report)
    guest = Guest(args, capability, directory, nonce)
    try:
        try:
            guest.provision_images()
            guest.boot("capture")
            guest.prepare(fresh=True)
        except FixtureError as unavailable:
            raise CapabilityBlocked("host/guest capability blocked before capture: " +
                                    str(unavailable)) from unavailable
        source_sha = capability["checks"]["source_sha256"]
        known = capture(guest, case, source_sha, report)
        sealed = directory / "unclean-data.qcow2"
        report["unclean_data_snapshot"] = seal_unclean_image(guest.data, sealed)
        atomic_json(directory / "case.json", report)
        guest.boot("recovery")
        require(guest.boots[0]["pid"] != guest.boots[1]["pid"],
                "recovery did not use a fresh QEMU process")
        guest.prepare(fresh=False)
        recover(guest, case, source_sha, known, report)
        require(digest_file(sealed) == report["unclean_data_snapshot"]["sha256"],
                "retained unclean image changed during recovery")
        report.update(status="passed", verdict="PASS")
    except BaseException as error:
        status = ("cancelled" if isinstance(error, KeyboardInterrupt) else
                  "blocked" if isinstance(error, CapabilityBlocked) else "failed")
        report.update(status=status, verdict="NOT RUN" if status == "blocked" else "FAIL",
                      error_type=type(error).__name__, error=str(error),
                      exception=traceback.format_exc(), first_breach_monotonic=time.monotonic())
        raise
    finally:
        try:
            guest.close()
        except BaseException as cleanup_error:
            report.update(status="failed", verdict="FAIL", cleanup_error=str(cleanup_error))
            raise
        finally:
            report.update(commands=guest.commands.entries, boots=guest.boots,
                          cleanup=guest.cleanup,
                          elapsed_seconds=time.monotonic() - report["started_monotonic"])
            atomic_json(directory / "case.json", report)
    return report


def argument_parser():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sdk", type=Path, required=True)
    parser.add_argument("--evidence", type=Path, required=True, help="new private output directory")
    parser.add_argument("--image", type=Path, default=os.environ.get("MED_EX_POWER_LOSS_IMAGE"))
    parser.add_argument("--guest-manifest", type=Path,
                        default=os.environ.get("MED_EX_POWER_LOSS_GUEST_MANIFEST"))
    parser.add_argument("--ssh-key", type=Path, default=os.environ.get("MED_EX_POWER_LOSS_SSH_KEY"))
    parser.add_argument("--check-capabilities", action="store_true")
    parser.add_argument("--boot-timeout", type=int, default=180)
    parser.add_argument("--case-timeout", type=int, default=180)
    return parser


def _main(argv=None):
    args = argument_parser().parse_args(argv)
    args.sdk = args.sdk.absolute()
    args.evidence = args.evidence.absolute()
    previous_mask = os.umask(0o077)
    owned_evidence = False
    report = {"schema": SCHEMA, "status": "incomplete", "verdict": "NOT RUN",
              "executed": False, "fixture_started": False, "coverage": "guest power loss only",
              "physical_host_power_loss": "NOT RUN", "cases": [],
              "disk_policy": {"format": "qcow2", "cache_direct": True,
                              "cache_no_flush": False, "guest_write_cache": "on",
                              "base_read_only": True, "source_share_read_only": True},
              "started_monotonic": time.monotonic(), "sdk": str(args.sdk)}
    try:
        require(10 <= args.boot_timeout <= 900 and 10 <= args.case_timeout <= 900,
                "timeouts must be between 10 and 900 seconds")
        require(args.evidence.parent.resolve() == args.evidence.parent,
                "evidence parent must not contain symlinks")
        args.evidence.mkdir(mode=0o700)
        owned_evidence = True
        report["host_kernel"] = os.uname().release
        report["backing_mount"] = backing_mount(args.evidence)
        atomic_json(args.evidence / "power-loss.json", report)
        capability = capabilities(args)
        report["capabilities"] = capability
        if not capability["available"]:
            report.update(status="blocked", reasons=capability["reasons"])
            return 77
        if args.check_capabilities:
            report.update(status="capability_ready", verdict="NOT RUN")
            return 0
        report["fixture_started"] = True
        atomic_json(args.evidence / "power-loss.json", report)
        for case in CASES:
            report["cases"].append({"case": case, "status": "incomplete",
                                     "report": case + "/case.json"})
            atomic_json(args.evidence / "power-loss.json", report)
            outcome = run_case(args, capability, case)
            report["executed"] = True
            report["cases"][-1].update(status=outcome["status"],
                sha256=digest_file(args.evidence / case / "case.json"))
            atomic_json(args.evidence / "power-loss.json", report)
        require(source_fingerprint(args.sdk) == capability["checks"]["source_sha256"],
                "SDK source changed during the fixture")
        require(digest_file(args.image) == capability["checks"]["image_sha256"],
                "supplied base image changed during the fixture")
        report.update(status="passed", verdict="PASS", base_image_unchanged=True,
                      source_unchanged=True)
        return 0
    except BaseException as error:
        status = ("cancelled" if isinstance(error, KeyboardInterrupt) else
                  "blocked" if isinstance(error, CapabilityBlocked) else "failed")
        report.update(status=status, verdict="NOT RUN" if status == "blocked" else "FAIL",
                      error_type=type(error).__name__, error=str(error),
                      exception=traceback.format_exc(), first_breach_monotonic=time.monotonic())
        print("power-loss fixture: " + str(error), file=sys.stderr)
        return (128 + error.signum if isinstance(error, FixtureCancelled) else
                130 if isinstance(error, KeyboardInterrupt) else
                77 if isinstance(error, CapabilityBlocked) else 1)
    finally:
        report["elapsed_seconds"] = time.monotonic() - report["started_monotonic"]
        # An existing output directory is not ours and must never be overwritten.
        if owned_evidence:
            if report["fixture_started"] and report["status"] != "passed":
                try:
                    report["base_image_unchanged"] = (digest_file(args.image) ==
                        report["capabilities"]["checks"]["image_sha256"])
                    report["source_unchanged"] = (source_fingerprint(args.sdk) ==
                        report["capabilities"]["checks"]["source_sha256"])
                except (OSError, ValueError, FixtureError) as integrity_error:
                    report["input_integrity_check_error"] = str(integrity_error)
            for item in report["cases"]:
                path = args.evidence / item["report"]
                if path.is_file():
                    outcome = json.loads(path.read_text())
                    item.update(status=outcome["status"], sha256=digest_file(path))
                    report["executed"] = report["executed"] or "cut" in outcome
            atomic_json(args.evidence / "power-loss.json", report)
        os.umask(previous_mask)
        print(json.dumps({"status": report["status"], "verdict": report["verdict"],
                          "report": str(args.evidence / "power-loss.json")}, sort_keys=True))


def main(argv=None):
    with cancellation_handlers():
        return _main(argv)


if __name__ == "__main__":
    raise SystemExit(main())
