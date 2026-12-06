<p align="center">
  <img src="https://raw.githubusercontent.com/nshkrdotcom/med_ex/main/extensions/med_ex_opus/assets/med_ex_opus.svg" alt="MedEx Opus logo" width="200" />
</p>

# MedEx Opus

<p align="center">
  <a href="https://github.com/nshkrdotcom/med_ex/tree/main/extensions/med_ex_opus"><img src="https://img.shields.io/badge/GitHub-med__ex__opus-345366" alt="GitHub source" /></a>
  <a href="https://github.com/nshkrdotcom/med_ex/blob/main/extensions/med_ex_opus/LICENSE"><img src="https://img.shields.io/badge/license-MIT-458f8b" alt="MIT license" /></a>
  <a href="https://hex.pm/packages/med_ex_opus"><img src="https://img.shields.io/hexpm/v/med_ex_opus" alt="med_ex_opus Hex version" /></a>
  <a href="https://hexdocs.pm/med_ex_opus/"><img src="https://img.shields.io/badge/HexDocs-documentation-blue" alt="med_ex_opus HexDocs documentation" /></a>
</p>

`med_ex_opus` encodes mono PCM into Opus for applications that own their media
pipeline. It uses a native Port and pinned libopus, and requires Elixir
`~> 1.20` and `elixir_make`. It does not depend on `med_ex`, `med_ex_rtc`,
Phoenix or a host registry. Add `{:med_ex_opus, "~> 0.4.1"}` to the host's
dependencies. Build from `extensions/med_ex_opus` when working from source.

The 0.4.0 release archive remains immutable. The 0.4.1 candidate has a new
package identity and requires fresh source, native and installed qualification.

## One encoder, one owner

```elixir
{:ok, encoder} = MedEx.Opus.Provider.start_link(owner: self())
:ok = MedEx.Opus.Provider.offer(encoder, 1, source_sample, pcm)
receive do
  {:med_ex_encoded, 1, ^source_sample, opus} -> send_to_viewer(opus)
  {:med_ex_encode_failed, 1, reason} -> retire_preview(reason)
end
:ok = MedEx.Opus.Provider.stop(encoder)
```

The PCM contract is fixed: 48 kHz, mono, signed 16-bit little-endian, 960 samples
and exactly 1,920 bytes per offer. Source sample and operation ID are supplied
by the host. Operation IDs are positive uint64 integers, consecutive from `1` in each
encoder incarnation. Busy, expired or otherwise known-refused offers do not
consume an ID. Reused, skipped, zero, string and overflowing IDs are refused
before native submission. Source samples are uint64 integers.
The provider does no resampling, source-clock conversion, storage or RTP work.

One GenServer owns one native Port. The native executable owns and supervises
one libopus child. `offer/4` admits at most one operation; it returns `:ok` for
admission, `{:error, :busy}` if one is pending, and a structured rejection for
invalid input or a non-owner caller. The explicit owner receives exactly one
successful completion or failure notification for a completed admitted offer.
A timeout or unknown outcome retires the encoder; it must not be retried in the
same pipeline. Stop, owner death, caller abandonment, native exit and protocol
failure retire the Port and native codec. The startup caller may differ from
the owner; both lifetimes are tracked.

Native hello has a five-second monotonic deadline and OTP startup has a
six-second outer deadline, including scheduling delay. Each encode and public
call has a one-second bound. The provider reports
`{:error, {:outcome_unknown, reason}}` when a call cannot prove its outcome.
Encoded packets are 1–1,275 bytes. No work is queued behind a pending encode.
The provider retains only the last admitted ID and one pending operation.
The maximum uint64 operation can complete, after which the encoder retires
instead of wrapping.
An owner must correlate provider incarnation/monitor lifetime as well as ID and
sample, and must not accept an old queued completion after replacing an encoder.
The owner admission handshake shares that same one-second call deadline. A
handshake timeout submits no encode and returns a known
`encoder_authorization_unavailable` refusal; it cannot retire an unrelated
owner's encoder. Uncertainty after an authorized submission retires the encoder.
Hosts drop preview data when unavailable; authoritative source storage is a
separate caller-owned operation.

## Checksum-pinned native build

The package pins libopus 1.5.2 with the real SHA-256 in
`c_src/vendor/SHA256SUMS`. `elixir_make` builds a static archive and links
`priv/opus_encoder`. An offline build can set:

```sh
MED_EX_OPUS_TARBALL=/absolute/path/opus-1.5.2.tar.gz mix compile
```

An explicit archive must be an absolute, readable regular file and cannot be a
symlink. A missing or invalid explicit file fails without fetching. Otherwise
the helper uses the download cache, verifies the primary or mirror download
before installing it, and extracts a unique verified snapshot. Every build,
including a warm build, checks the selected archive before reusing output.
Archive paths must stay under the pinned source root and cannot contain `..`,
symlinks, hard links or special entries.

The Linux build requires a C11 compiler, GNU make, GNU tar, POSIX shell, `flock`,
`ar`, `ranlib`, and `sha256sum` or `shasum`; `curl` is needed only for downloads.
A per-application `flock` serializes archive/build/install/clean operations.
The reuse key covers archive bytes and pin, Makefile and helper, compiler
identity and target, compiler/linker flags, archive tools and configure options.
Only complete successful builds install success stamps. C source has its own
binary key. Revalidating unchanged input preserves stamps. Use a build path
without whitespace. `MIX_APP_PATH` is required for direct make calls.

The native lifetime implementation has Linux-specific parent-death protection.
Linux, native codec decoding and process-lifetime checks must be qualified on
the actual deployment architecture and filesystem. Other systems are not
qualified by Linux fixture results; macOS requires an explicit supported build
and lifetime qualification before use. Windows is unsupported.

## Verification

```sh
mix test
mix compile
python3 test/build_test.py
python3 test/native_io_test.py
python3 test/native_protocol_test.py _build/dev/lib/med_ex_opus/priv/opus_encoder
```

The ExUnit tests exercise this concrete API and decode a real packet using a
separate executable linked to the pinned library. Startup/lifetime tests use
explicit test-only GenServer initialization fixtures; production startup always
selects the installed `priv/opus_encoder`. There is no production ExUnit detection,
process-dictionary executable override or start-at-ID option. Pure admission tests
exercise more than 100,000 consecutive IDs and the u64 edge without billions of
live encodes. These fixtures do not qualify the installed libopus artifact. The Python build
suite uses a local configure/install fixture to test archive validation, reuse,
failure recovery and concurrency.
The native protocol suite independently decodes with a system libopus shared
library and checks Linux supervisor/codec death using procfs and pidfds.
Missing BEAM, toolchain, archive, decoder or kernel capability means the
applicable gate was **NOT RUN**, never a passing native qualification.

**License:** [MIT](LICENSE).

## Submission characterization for the breaking ecosystem release

The encoder remains the 0.4.0 single-flight production implementation until the
pinned OTP host establishes the non-suspending submission gate. From this source
project, run `mix test test/characterization/port_submit.exs` to compile the
**test-only** busy-port driver and exercise real ERTS `Port.command/3` refusal.
It verifies that a false result delivers no command and that an unblocked Port
accepts the same payload. The emitted `OPUS_BUSY_PORT` record identifies OTP,
ERTS and the observed delivery counts. This does not substitute for the real
encoder stall test in `test/provider_test.exs` or prove the production provider's
new refusal/error/operation-ID contract. Complete both branches before applying
the conditional `:nosuspend` change in the current 0.4.1 candidate. No native change is claimed here.

The independent Python decoder honors the exact absolute
`MED_EX_OPUS_DECODER` shared-library override. A missing, invalid or unloadable
explicit override fails without falling back to the system library. Without an
override, the oracle resolves the system libopus. Provision a private decoder
with `python3 build_support/host_inputs.py prepare opus-decoder` from either
repository root. `python3 test/decoder_input_test.py` covers input refusal and
selection; `python3 test/native_protocol_test.py PATH_TO_ENCODER` performs the
real native protocol and decode checks. A mocked input test is not codec proof.
