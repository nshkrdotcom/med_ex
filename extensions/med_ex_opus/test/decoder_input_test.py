"""Offline resolution/refusal tests; actual decoder audio proof remains native_protocol_test.py."""

import ctypes
import importlib.util
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SPEC = importlib.util.spec_from_file_location("native_protocol", Path(__file__).with_name("native_protocol_test.py"))
ORACLE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ORACLE)


class DecoderInputTest(unittest.TestCase):
    def test_bad_explicit_override_never_falls_back(self):
        for value in ("", "relative.so", "/missing/med-ex-decoder.so"):
            with self.subTest(value=value), mock.patch.dict(os.environ, MED_EX_OPUS_DECODER=value), \
                    mock.patch.object(ctypes.util, "find_library") as lookup:
                with self.assertRaisesRegex(RuntimeError, "absolute shared library"):
                    ORACLE.decoder_library()
                lookup.assert_not_called()

    def test_existing_unloadable_override_fails_without_fallback(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "invalid.so"
            path.write_bytes(b"not a shared object")
            with mock.patch.dict(os.environ, MED_EX_OPUS_DECODER=str(path)), \
                    mock.patch.object(ctypes.util, "find_library") as lookup:
                with self.assertRaisesRegex(RuntimeError, "unloadable"):
                    ORACLE.decoder_library()
                lookup.assert_not_called()

    def test_missing_system_decoder_prints_setup_entry(self):
        environment = dict(os.environ)
        environment.pop("MED_EX_OPUS_DECODER", None)
        with mock.patch.dict(os.environ, environment, clear=True), \
                mock.patch.object(ctypes.util, "find_library", return_value=None):
            with self.assertRaisesRegex(RuntimeError, "prepare opus-decoder"):
                ORACLE.decoder_library()

    def test_absolute_override_is_the_exact_library_loaded(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "decoder.so"
            path.write_bytes(b"fixture: loading is mocked for path-selection proof only")
            library = mock.Mock()
            library.opus_get_version_string.return_value = b"libopus fixture"
            with mock.patch.dict(os.environ, MED_EX_OPUS_DECODER=str(path)), \
                    mock.patch.object(ctypes, "CDLL", return_value=library) as load, \
                    mock.patch.object(ctypes.util, "find_library") as lookup:
                actual, selected, version = ORACLE.decoder_library()
                self.assertIs(actual, library)
                self.assertEqual(selected, str(path.resolve()))
                self.assertEqual(version, "libopus fixture")
                load.assert_called_once_with(str(path.resolve()))
                lookup.assert_not_called()


if __name__ == "__main__":
    unittest.main()
