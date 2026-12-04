# Durability and guarantees

Recording exposes four distinct levels of evidence. `Staged` reports volatile
accepted coordinates; the nine-field `Receipt` identifies the last proven
durable prefix; `Closed` establishes terminal sync and known resource closure.
Only an independently verified, installed index establishes the verified
terminal artifact. Do not use one result in place of another.

For each explicit nonempty checkpoint, File appends one complete MEC4 record
containing canonical metadata and native waveform payload, checks the exact
resulting offset, syncs that chunk, then advances the durable receipt. A normal
checkpoint needs one data barrier. Gaps append one record with empty payload.
A chunk roll exclusively creates the next name, writes and syncs its MEH4
preamble, and syncs the directory before appending its first generation. The
preamble binds the preceding chunk's exact digest/length and last record receipt;
it consumes no generation or source coordinates. File existence, accepted
progress, SQL rows and OS cache are not acknowledgments.

Staging is pure with respect to storage. A full group, duplicate conflict,
configuration boundary, owner death, termination and timeout never flush it.
Conflict terminalization is explicit; a volatile conflicting comparison cannot
be turned into fabricated committed evidence. Native samples are never filled,
resampled, rounded or silently discarded inside the recording.

Admission and outcome waiting use separate absolute monotonic deadlines. The
writer checks actual handling and physical admission; an admitted operation may
settle later. If its outcome becomes unknown, the owner uses only retirement and
monitoring, retains its effect gate and establishes actual resource/root/OS
quiescence before recovery. A timeout neither kills a process nor cancels a kernel operation. A local lock
release or process `DOWN` alone does not establish quiescence.

Recovery verifies the exact journal chain, canonical identity/records,
end-exclusive coverage, all logical PCM occurrences and any imported history.
It checks a supplied known receipt and rejects rollback/corruption. An
unterminated prefix has no index. Torn final records are tolerated only under
the authenticated header/length and known-prefix rules. A complete valid empty
rolled preamble preserves the preceding chunk's exact receipt; a known receipt
requiring a missing record fails integrity. A complete conflicting preamble is
corruption. Every recovered old fence stays read-only. No chunk is rewritten or
truncated to hide a conflict or rollback.

Read-only recovery is not a new durability ACK for surviving formerly uncertain
writes. `confirm_prefix` reestablishes referenced chunk and directory barriers.
A `retire_with_prefix` result already proves its writes and quiescent closure;
matching same-root receipt, sealed chunk identities and nanosecond change stamps
permit warm reuse without historical reads or syncs. Changed or uncertain history
must validate cold. `reconcile_terminal` independently verifies and confirms the
history and exclusively installs/verifies the exact terminal index. If index installation or verification fails, the terminal-recorded evidence
remains pending, not complete. Recovery and
verification have bounded positive timeouts up to 300 seconds; workers retain
ownership until actual quiescence after caller timeout.

A successor references an exact verified same-descriptor sibling-fence chunk
boundary with a new fence and journal ID. It copies no historical data. Aggregate frame/native/span/journal-generation/journal-byte/index
budgets and predecessor depth survive import. Source admission always reserves a
separate terminal-only successor. Terminal-only attempts import exact proof,
accept no source and can only interrupt. Further crashes can exhaust the reserve;
report the confirmed unclosed prefix and blocked disposition without inventing an
interrupted artifact or a larger depth.

Generic verified reads bind expected technical identity and root incarnation,
verify immutable index bytes/stamp and hash the bounded bytes actually returned.
Application-level manifest validation and actor authorization belong to the host
before every read.
A token does not survive root restart or prove resistance to a malicious local
UID modifying files. The supported deployment is one trusted service root with
real OS ownership, no simultaneous writable clone, and explicit host gates.

Hashes establish exact byte integrity relative to trusted prior identity; they
do not establish physical source fidelity, calibration or correct
application-level source attribution. Tests with simulated faults do not
establish hardware power-loss behavior. The separate
[disposable guest test](power_loss_qualification.md) interrupts guest RAM and
page cache while the physical host and its storage remain powered. Run the
real filesystem, installed artifact and named source qualification gates, and
record unavailable gates as **NOT RUN**.
