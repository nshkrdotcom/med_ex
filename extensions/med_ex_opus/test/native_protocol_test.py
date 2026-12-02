"""Exercise the built encoder without BEAM: python3 test/native_protocol_test.py PATH."""

import ctypes
import ctypes.util
import math
import os
import select
import signal
import struct
import subprocess
import sys
import time
import unittest
from pathlib import Path


ENCODER = None
if __name__ == "__main__" and len(sys.argv) > 1:
    ENCODER = str(Path(sys.argv.pop(1)).resolve())

TONE = b"".join(struct.pack("<h", int(12000 * math.sin(i / 20))) for i in range(960))
EXTREMES = b"".join(struct.pack("<h", value) * 240 for value in (-32768, -1, 0, 32767))


def packet(payload):
    return struct.pack(">I", len(payload)) + payload


def unpack(data):
    frames = []
    while data:
        if len(data) < 4:
            raise AssertionError("truncated output header")
        size = struct.unpack(">I", data[:4])[0]
        if len(data) < 4 + size:
            raise AssertionError("truncated output payload")
        frames.append(data[4:4 + size])
        data = data[4 + size:]
    return frames


def read_packet(stream):
    deadline = time.monotonic() + 3

    def exact(size):
        data = b""
        while len(data) < size:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([stream], [], [], remaining)[0]:
                raise AssertionError("native packet deadline expired")
            chunk = os.read(stream.fileno(), size - len(data))
            if not chunk:
                raise AssertionError("truncated native packet")
            data += chunk
        return data

    size, = struct.unpack(">I", exact(4))
    if size > 1275:
        raise AssertionError("native output exceeded the packet bound")
    return exact(size)



def decoder_library():
    """Resolve exactly the explicit private oracle, or the system decoder."""
    override = os.environ.get("MED_EX_OPUS_DECODER")
    if override is not None:
        path = Path(override)
        if not path.is_absolute() or not path.is_file():
            raise RuntimeError("MED_EX_OPUS_DECODER must name an existing absolute shared library")
        selected = str(path.resolve(strict=True))
    else:
        selected = ctypes.util.find_library("opus")
        if selected is None:
            raise RuntimeError("decoder unavailable; run python3 build_support/host_inputs.py prepare opus-decoder")
    try:
        library = ctypes.CDLL(selected)
        library.opus_get_version_string.argtypes = ()
        library.opus_get_version_string.restype = ctypes.c_char_p
        version = library.opus_get_version_string()
        if not version or not version.startswith(b"libopus "):
            raise RuntimeError("decoder returned an invalid libopus identity")
        # Resolve all symbols used by the real oracle before reporting readiness.
        for symbol in ("opus_decoder_create", "opus_decoder_destroy", "opus_decode"):
            getattr(library, symbol)
    except (OSError, AttributeError) as error:
        raise RuntimeError("selected Opus decoder is unloadable or lacks the required ABI") from error
    return library, selected, version.decode("ascii", errors="strict")


class NativeProtocolTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not ENCODER or not Path(ENCODER).is_file() or not os.access(ENCODER, os.X_OK):
            raise RuntimeError("native qualification requires the actual built executable")

    def require_linux_lifetime_capability(self):
        children = Path(f"/proc/{os.getpid()}/task/{os.getpid()}/children")
        if not children.is_file() or not os.access(children, os.R_OK):
            raise RuntimeError("required Linux child-reap proof needs readable procfs children")
        if not hasattr(os, "pidfd_open") or not hasattr(signal, "pidfd_send_signal"):
            raise RuntimeError("required Linux parent-death proof needs Python/kernel pidfd support")
        # Check the actual kernel capability, not only Python/platform labels.
        descriptor = os.pidfd_open(os.getpid())
        os.close(descriptor)

    def run_encoder(self, data):
        result = subprocess.run([ENCODER], input=data, capture_output=True, timeout=5)
        frames = unpack(result.stdout)
        self.assertTrue(frames[0].startswith(b"med_ex_opus/1 libopus "))
        return result.returncode, frames[1:]

    def test_clean_eof_is_success(self):
        self.assertEqual(self.run_encoder(b""), (0, []))

    @unittest.skipUnless(sys.platform.startswith("linux"), "uses procfs to observe the codec child")
    def test_retirement_reaps_a_stopped_codec(self):
        self.require_linux_lifetime_capability()
        with subprocess.Popen([ENCODER], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as port:
            children = Path(f"/proc/{port.pid}/task/{port.pid}/children")
            try:
                size = struct.unpack(">I", port.stdout.read(4))[0]
                self.assertTrue(port.stdout.read(size).startswith(b"med_ex_opus/1 "))
                worker, = map(int, children.read_text().split())
                os.kill(worker, signal.SIGSTOP)
                port.stdout.close()
                self.assertEqual(port.wait(timeout=2), 128 + signal.SIGKILL)
                self.assertFalse(Path(f"/proc/{worker}").exists())
            finally:
                if port.poll() is None:
                    port.stdin.close()
                    for child in children.read_text().split():
                        try:
                            os.kill(int(child), signal.SIGCONT)
                        except ProcessLookupError:
                            pass
                    port.wait(timeout=2)

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux parent-death signal")
    def test_supervisor_kill_terminates_stopped_codec(self):
        self.require_linux_lifetime_capability()
        # Adopt and reap the orphan ourselves so this also works in containers
        # whose PID 1 does not reap adopted children.
        libc = ctypes.CDLL(None)
        self.assertEqual(libc.prctl(36, 1, 0, 0, 0), 0)  # PR_SET_CHILD_SUBREAPER
        self.addCleanup(libc.prctl, 36, 0, 0, 0, 0)
        with subprocess.Popen([ENCODER], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as port:
            size = struct.unpack(">I", port.stdout.read(4))[0]
            self.assertTrue(port.stdout.read(size).startswith(b"med_ex_opus/1 "))
            children = Path(f"/proc/{port.pid}/task/{port.pid}/children")
            child, = map(int, children.read_text().split())
            os.kill(child, signal.SIGSTOP)
            fd = os.pidfd_open(child)
            try:
                port.kill()
                port.wait(timeout=2)
                self.assertTrue(select.select([fd], [], [], 2)[0], "codec survived supervisor")
            finally:
                try:
                    if not select.select([fd], [], [], 0)[0]:
                        signal.pidfd_send_signal(fd, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                finally:
                    os.close(fd)
                    _, status = os.waitpid(child, 0)
            self.assertEqual(os.waitstatus_to_exitcode(status), -signal.SIGKILL)

    def test_partial_header_is_a_protocol_failure(self):
        for length in (1, 2, 3):
            with self.subTest(length=length):
                self.assertEqual(self.run_encoder(b"\0" * length), (4, []))

    def test_bad_lengths_and_partial_payload_are_rejected(self):
        for length in (0, 1919, 1921, 0xFFFFFFFF):
            with self.subTest(length=length):
                self.assertEqual(self.run_encoder(struct.pack(">I", length)), (4, []))
        self.assertEqual(self.run_encoder(struct.pack(">I", 1920) + b"\0" * 1919), (4, []))

    def test_tone_decodes_to_one_non_silent_frame(self):
        pcm = TONE
        status, packets = self.run_encoder(packet(pcm))
        self.assertEqual(status, 0)
        encoded, = packets

        samples = self.decode_packet(encoded)
        self.assertGreater(sum(s * s for s in samples) / len(samples), 1000 ** 2)

    def decode_packet(self, encoded):
        opus, selected, version = decoder_library()
        print(f"OPUS_DECODER path={selected!r} version={version!r}")
        opus.opus_decoder_create.argtypes = (ctypes.c_int32, ctypes.c_int, ctypes.POINTER(ctypes.c_int))
        opus.opus_decoder_create.restype = ctypes.c_void_p
        opus.opus_decoder_destroy.argtypes = (ctypes.c_void_p,)
        opus.opus_decoder_destroy.restype = None
        opus.opus_decode.argtypes = (ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int32,
                                     ctypes.POINTER(ctypes.c_int16), ctypes.c_int, ctypes.c_int)
        opus.opus_decode.restype = ctypes.c_int
        error = ctypes.c_int()
        decoder = opus.opus_decoder_create(48000, 1, ctypes.byref(error))
        self.assertEqual(error.value, 0)
        self.assertTrue(decoder)
        self.addCleanup(opus.opus_decoder_destroy, decoder)
        samples = (ctypes.c_int16 * 960)()
        self.assertTrue(encoded)
        self.assertEqual(opus.opus_decode(decoder, encoded, len(encoded), samples, 960, 0), 960)
        return samples

    def test_signed_pcm_extremes_form_one_decodable_frame(self):
        status, packets = self.run_encoder(packet(EXTREMES))
        self.assertEqual(status, 0)
        encoded, = packets
        self.assertEqual(len(self.decode_packet(encoded)), 960)

    def test_fragmented_header_and_payload_preserve_two_frame_boundaries(self):
        with subprocess.Popen([ENCODER], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as port:
            try:
                self.assertTrue(read_packet(port.stdout).startswith(b"med_ex_opus/1 libopus "))
                data = packet(TONE) + packet(EXTREMES)
                for offset in range(0, len(data), 7):
                    port.stdin.write(data[offset:offset + 7])
                    port.stdin.flush()
                port.stdin.close()
                frames = [read_packet(port.stdout), read_packet(port.stdout)]
                self.assertEqual(port.wait(timeout=3), 0)
                self.assertEqual(port.stdout.read(), b"")
                self.assertTrue(all(0 < len(frame) <= 1275 for frame in frames))
            finally:
                if port.poll() is None:
                    port.stdout.close()
                    port.wait(timeout=3)

    def test_closed_output_exits_without_a_hung_codec(self):
        with subprocess.Popen([ENCODER], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as port:
            try:
                self.assertTrue(read_packet(port.stdout).startswith(b"med_ex_opus/1 libopus "))
            finally:
                port.stdout.close()
            self.assertNotEqual(port.wait(timeout=3), 0)

    def test_one_opus_packet_is_returned_per_pcm_frame(self):
        pcm = TONE
        status, frames = self.run_encoder(packet(pcm) + packet(pcm))
        self.assertEqual(status, 0)
        self.assertEqual(len(frames), 2)
        self.assertTrue(all(0 < len(frame) <= 1275 for frame in frames))


if __name__ == "__main__":
    if ENCODER is None:
        raise SystemExit("Usage: python3 test/native_protocol_test.py PATH_TO_ENCODER")
    unittest.main()
