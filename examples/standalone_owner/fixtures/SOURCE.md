# Recorded software source trace

This is a reproducible record of a local software source, distinct from Fabric's
paired audio/ECG source profile. It exercises an independent two-channel research
waveform and preserves all declared input bytes. It is not a physical OEM sensor,
patient recording, hardware fidelity claim, or medical calibration evidence.

- Source: integer two-channel software signal defined below.
- Acquisition boundary: little-endian interleaved PCM file, eight sample rows per
  source frame, declared 250 Hz sample rate, no additional source processing.
- Encoding: signed 16-bit, channel A then B, 64 rows, 256 native bytes.
- SHA-256: `40bdf3b81fac45a0c0146a2fc7c4a7aa59e89d80332b90270e27370a5611f265`.
- Source facts: A(i) = 7i − 100; B(i) = 100 − 3i; i = 0..63.

The exact producing process uses Python's standard library:

```python
import struct
pcm = b"".join(struct.pack("<hh", i * 7 - 100, 100 - i * 3) for i in range(64))
assert len(pcm) == 256
```

The captured file is versioned, checked by SHA256SUMS, and supplied verbatim to the
external installed-artifact owner. Qualification proves source-file integration,
multichannel preservation, owner scheduling, interruption/replay and independent
current-format verification. A named real OEM/hardware qualification remains a
separate gate with actual source/provenance and a qualified acquisition boundary.
