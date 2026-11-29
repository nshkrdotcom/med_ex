# Standalone owner with installed MedEx

Copy this complete directory outside both SDK and Fabric repositories. Resolve
`med_ex ~> 0.5.0` against the exact authenticated candidate registry (or the
qualified official artifact), retain the genuine generated lock, then run:

```sh
mix deps.get
mix deps.get --check-locked
mix compile --warnings-as-errors
mix test
mix run capture.exs -- /absolute/new/output-root /absolute/recorded-input.pcm
```

The optional input is whole eight-row frames of interleaved signed little-endian
16-bit, two-channel PCM at a declared 250 Hz. The acquisition boundary is the
input file. The included 256-byte software trace is a recorded non-reference software source for integration,
explicitly **not a physical sensor recording**; its exact producing process and
digest are in `fixtures/SOURCE.md`. Supply and retain separately named hardware
recording and provenance when qualifying a real OEM acquisition boundary.

The caller is the owner; this example is not another SDK abstraction. It creates
its own one-shot timer, uses the pure schedule, checkpoints synchronously on
pressure before reading the next record, ignores stale timer tokens, and uses
explicit discard and retirement. An independent guardian owns the Linux `flock`
Port throughout capture and independent verification. It keeps the lock when the
root owner dies and stops the entire VM, including detached filesystem workers.
The root owner checks effective UID, trusted ancestors, the root directory inode,
and the lock file inode before giving SDK ownership proof.

Orderly shutdown uses `StandaloneOwner.RootOwner.stop/1` from the serialized
creator. Every other process requesting SDK root proof is monitored, so a live
writer or detached verification worker makes shutdown return `:root_busy`.
After their normal exits, shutdown waits for the OS lock holder to exit. An
abnormal consumer exit or explicitly marked unknown outcome prevents graceful
release for that root lifetime. `GenServer.stop/1`, killing the root owner, or
losing its guardian triggers VM fail-stop; it is not a cleanup shortcut.
Fault/timeout results initiate retirement and preserve the root until the VM
exits. Recovery requires a fresh host process after that exit has established
actual worker and OS quiescence. Do not restart another writer in the failed VM.

The capture command refuses an existing output root. It writes a terminal attempt
to `OUTPUT_ROOT/attempt`, a nine-field `receipt.mej1`, an independently typed sparse
`event-only.mej1` and verified segment WAV projections. Run the independent Python
current-format verifier against the terminal attempt. Normal finish only syncs
and closes; explicit `reconcile_terminal` installs the verified index.

Tests exercise timer/pressure collisions, oldest-group timeout, owner death,
retirement, read-only recovery plus durability confirmation, successor replay,
multichannel native preservation and event-only use. Root-death and directory
replacement cases run in child BEAM processes, while safe-release tests retain
the real guardian and OS lock. These tests must run from the
external Mix directory against installed artifact bytes; a source-tree run alone
is not installed-artifact evidence. No Fabric, Phoenix, database, codec or RTC
package is involved.
