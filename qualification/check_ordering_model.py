#!/usr/bin/env python3
"""Bounded exhaustive v4 ordering model; qualification only, never runtime.

Three source operations (frame, sample-only gap, frame), two source fences and
one terminal-only fence, two physical unknown outcomes, query/admission/wait
cutoffs, owner/backend failure, reply loss, closure reserve and finalization.
The separate permit model explores two acquisitions and three transaction
owners, including loss without cleanup. Bounds are explicit, never a proof of
unbounded hardware/runtime behavior. A separate finite pressure/credit model
uses actual nondividing and variable frame sizes, a sample-only gap, and one
refusal/reconnect with an outstanding suffix. State-budget exhaustion is failure.
"""
from collections import deque
from dataclasses import dataclass, replace
import argparse
import json
import sys


@dataclass(frozen=True, slots=True)
class Stream:
    fence: int = 1
    writer: str = "empty"
    gate: str = "owned"
    grant: bool = True
    backend: bool = True
    owner: bool = True
    a: int = 0
    j: int = 0
    d: int = 0
    q: int = 0
    w: int = 0
    reclaimed: int = 0
    effect: str = "none"
    group: int = 0
    clock: int = 0
    cutoff: int = 1
    physical_count: int = 0
    admitted_count: int = 0
    authorized_count: int = 0
    used: int = 1
    budget: int = 10
    quiescent: bool = False
    terminal: bool = False
    terminal_only: bool = False
    phase: str = "capturing"
    snapshot: int = -1
    verified: bool = False
    retries: int = 0


def invariant(s):
    assert 0 <= s.reclaimed <= s.w <= s.q <= s.d <= s.j <= 3, "reclaim/witness/projection outruns evidence"
    assert s.d <= s.a <= 3 or s.writer == "retired", "staging progression"
    assert s.physical_count <= s.admitted_count <= s.authorized_count, "physical effect lacks earlier exact admission"
    assert s.cutoff == 1, "pre-query cutoff extended"
    assert s.used <= s.budget, "aggregate history exhausted"
    assert not (s.terminal_only and s.writer == "pending"), "terminal-only source stage"
    assert not (s.writer == "retired" and s.gate == "idle" and not s.quiescent), "unknown effect released gate"
    assert s.writer not in ("empty", "pending") or s.phase != "finalizing", "live writer after freeze"
    assert s.phase not in ("finalizing", "verification_blocked", "sealed") or s.snapshot == s.d, "frozen input mismatch"
    assert s.phase != "sealed" or (s.verified and s.terminal and s.quiescent), "promotion without verified immutable input"
    assert s.snapshot < 0 or s.a == s.d == s.snapshot, "evidence mutation after freeze"
    if s.writer == "pending":
        assert s.used + 4 <= s.budget and s.fence <= 2, "admitted source lacks both closure reserves"
    if s.effect in ("submitted", "admitted", "physical", "known"):
        assert s.group > s.d or s.effect in ("physical", "known"), "mutable/empty authorized group"


def transitions(s):
    def step(label, **changes): return label, replace(s, **changes)
    live = s.owner and s.writer in ("empty", "pending") and s.effect == "none"
    if live and s.phase == "capturing" and not s.terminal_only:
        if s.a < 3 and s.used + 4 <= s.budget and s.fence < 3:
            yield step("stage_frame_or_gap_without_effect", a=s.a + 1, writer="pending")
        if s.a > s.d:
            yield step("discard_without_effect", a=s.d, writer="empty")
            if s.backend:
                yield step("begin_query_pre_monotonic_anchor", effect="query", group=s.a, clock=0)
    if s.effect == "query":
        if s.clock < 2: yield step("query_latency_charged_to_cutoff", clock=s.clock + 1)
        if s.backend and s.grant and s.phase == "capturing" and s.clock < s.cutoff:
            yield step("locked_exact_group_authorization", effect="authorized", authorized_count=s.authorized_count + 1)
        elif s.clock >= s.cutoff or not s.grant or not s.backend or s.phase != "capturing":
            yield step("known_pre_submission_refusal", effect="none", writer="retired", gate="settling", a=s.d)
    if s.effect == "authorized":
        if s.backend and s.owner and s.clock < s.cutoff:
            yield step("submit_exact_authorized_group", effect="submitted")
        if not s.backend:
            yield step("known_backend_loss_forbids_submit", effect="none", writer="retired", gate="settling", a=s.d)
    if s.effect in ("authorized", "submitted", "admitted", "physical", "known") and s.clock < 2:
        yield step("cutoff_then_outcome_wait_elapsed", clock=s.clock + 1)
    if s.effect == "submitted":
        if s.clock < s.cutoff and s.owner:
            yield step("actual_writer_admission", effect="admitted", writer="committing", admitted_count=s.admitted_count + 1)
        else:
            yield step("proven_before_admission_refusal", effect="none", writer="retired", gate="settling", a=s.d)
    if s.effect == "admitted":
        yield step("physical_commit_after_admission_even_after_revoke", effect="physical", j=s.group, used=s.used + 1, physical_count=s.physical_count + 1)
        yield step("unknown_effect_no_physical_progress", effect="unknown", writer="retired", gate="settling", a=s.d)
    if s.effect == "physical":
        yield step("known_storage_barriers", effect="known", d=s.j, a=s.j)
        yield step("lost_reply_unknown_physical_progress", effect="unknown", writer="retired", gate="settling", a=s.d)
    if s.effect == "known":
        if s.backend and s.owner and s.clock < 2:
            yield step("transaction_projects_exact_D", effect="none", q=s.d, writer="empty", a=s.d)
        else:
            yield step("retire_after_outcome_deadline_or_loss", effect="unknown", writer="retired", gate="settling", a=s.d)
    if s.grant: yield step("revoke_commit_prevents_new_authorization", grant=False)
    if s.backend: yield step("backend_loss_does_not_release_gate", backend=False)
    if s.owner and not s.quiescent:
        yield step("owner_loss_requires_actual_quiescence", owner=False, writer="retired", gate="settling", a=s.d,
                   effect="unknown" if s.effect in ("admitted", "physical", "known") else "none")
    if live:
        yield step("owner_retire_no_flush", writer="retired", gate="settling", a=s.d)
    if s.writer == "retired" and not s.quiescent and s.effect in ("none", "unknown"):
        yield step("prove_actual_OS_and_handle_quiescence", quiescent=True)
    if s.writer == "retired" and s.quiescent and s.effect in ("none", "unknown"):
        yield step("verify_known_receipt_and_confirm_surviving_prefix", d=s.j, a=s.j, q=s.j, effect="none", gate="idle")
    if s.gate == "idle" and s.quiescent and s.effect == "none" and s.q == s.d == s.j and not s.terminal and s.snapshot < 0:
        if s.fence < 2 and s.used + 5 <= s.budget and s.phase == "capturing" and s.grant:
            yield step("source_successor_distinct_fence_with_full_reserve", fence=s.fence + 1, used=s.used + 1,
                       writer="empty", gate="owned", quiescent=False, owner=True, backend=True)
        if s.fence < 3 and s.used + 2 <= s.budget:
            yield step("reserved_terminal_only_successor", fence=s.fence + 1, used=s.used + 1, terminal_only=True,
                       writer="empty", gate="owned", quiescent=False, owner=True, backend=True)
        elif s.phase == "settlement_pending":
            yield step("closure_capacity_blocked_preserves_prefix", phase="integrity_blocked")
    if s.owner and s.writer == "empty" and s.effect == "none" and s.used < s.budget:
        if s.terminal_only or (s.phase == "capturing" and s.grant and s.backend and s.d > 0):
            yield step("authorized_terminal_append_and_close", used=s.used + 1, terminal=True, writer="closed", gate="idle", quiescent=True)
    if s.grant and s.backend and s.q == s.d and s.w < s.q:
        yield step("authenticated_current_binding_ACK", w=s.q)
    if s.reclaimed < s.w:
        yield step("whole_batch_reclaim_only_after_witness", reclaimed=s.w)
    if s.phase == "capturing": yield step("close_admission", phase="settlement_pending")
    if s.phase == "settlement_pending" and s.quiescent and s.effect == "none" and s.q == s.d == s.j:
        if s.terminal:
            yield step("atomic_immutable_snapshot_and_finalizing", phase="finalizing", snapshot=s.d, a=s.d)
        elif s.d == 0:
            yield step("no_evidence_disposition", phase="integrity_blocked")
    if s.phase == "finalizing":
        yield step("independent_actual_artifact_verification", verified=True)
        if s.verified: yield step("single_exact_snapshot_compare_and_promote", phase="sealed")
        if s.retries < 1: yield step("one_transient_retry_same_snapshot", retries=s.retries + 1)
        else: yield step("explicit_verification_blocked", phase="verification_blocked")
        yield step("corruption_blocks_without_promotion", phase="integrity_blocked")


def explore(initial, next_states, check, maximum):
    parents = {s: None for s in initial}; pending = deque(initial); edges = 0; actions = set()
    while pending:
        state = pending.popleft()
        try: check(state)
        except AssertionError as error:
            trace = []
            while parents[state] is not None:
                previous, label = parents[state]; trace.append(label); state = previous
            raise AssertionError(str(error) + ": " + " -> ".join(reversed(trace))) from error
        for label, new in next_states(state):
            edges += 1; actions.add(label)
            if new not in parents:
                if len(parents) >= maximum: raise RuntimeError("state budget exhausted: qualification incomplete")
                parents[new] = (state, label); pending.append(new)
    return {"states": len(parents), "transitions": edges, "actions": sorted(actions), "exhausted": True}


def permit_transitions(state):
    # Each owner: (acquisition, kind, lifetime), or (-1,0,0). No wait queue.
    occupied = [slot for slot in state if slot[0] >= 0]
    for owner, slot in enumerate(state):
        if slot[0] < 0:
            for acquisition in (0, 1):
                for kind in (0, 1):  # ordinary, urgent
                    if len(occupied) >= 3: continue
                    if kind == 0 and sum(x[1] == 0 for x in occupied) >= 2: continue
                    if any(x[:2] == (acquisition, kind) for x in occupied): continue
                    new = list(state); new[owner] = (acquisition, kind, 1)
                    yield "try_before_checkout", tuple(new)
        elif slot[2] == 1:
            new = list(state); new[owner] = (slot[0], slot[1], 2)
            yield "owner_or_checkout_lost_permit_retained", tuple(new)
            new[owner] = (-1, 0, 0); yield "known_transaction_end_connection_returned", tuple(new)
        else:
            new = list(state); new[owner] = (-1, 0, 0)
            yield "proved_lost_checkout_cleanup", tuple(new)


def permit_invariant(state):
    active = [slot for slot in state if slot[0] >= 0]
    assert len(active) <= 3 and sum(x[1] == 0 for x in active) <= 2
    assert len({slot[:2] for slot in active}) == len(active)
    assert all(sum(slot[0] == acquisition for slot in active) <= 2 for acquisition in (0, 1))


PRESSURE_PROFILES = {
    # Zero denotes one sample-only gap, not a zero-byte source frame. All frames
    # share a configuration and declare a 60,000-byte profile maximum.
    "nondividing": ((60_000,) * 6, 5, 400_000),
    "variable": ((60_000, 40_000, 60_000, 50_000, 8_000, 60_000), 5, 400_000),
    "byte_window": ((60_000, 60_000, 4_096, 60_000), 5, 120_096),
    "one_slot_gap": ((8_000, 0, 10_000), 1, 65_584),
    "last_credit": ((4_096,) * 3, 3, 100_000),
}


@dataclass(frozen=True, slots=True)
class Pressure:
    profile: str
    sent: int = 0
    a: int = 0
    d: int = 0
    w: int = 0
    reclaimed: int = 0
    phase: str = "open"
    fence: int = 1
    drain_pending: bool = False
    drain_latched: bool = False
    refused_sent: int = -1
    refused_w: int = -1
    refused_d: int = -1
    confirmed: int = -1
    replay_from: int = -1
    crossed_pressure: bool = False


def pressure_wire_bytes(size):
    return size + 48 if size else 512  # Bounded encoded gap, one operation slot.


def pressure_due(s):
    operations, _, _ = PRESSURE_PROFILES[s.profile]
    pending = operations[s.d:s.a]
    return bool(pending) and (pending == (0,) or len(pending) >= 16 or
                              sum(pending) + 60_000 > 262_144)


def pressure_coordinates(operations, cursor):
    # Operation ordinals are deliberately distinct from waveform sequence and
    # sample coordinates: the sample-only gap advances samples but no sequence.
    return (sum(size > 0 for size in operations[:cursor]),
            sum(size // 2 if size else 100 for size in operations[:cursor]))


def pressure_invariant(s):
    operations, slots, wire_limit = PRESSURE_PROFILES[s.profile]
    pending, flight = operations[s.d:s.a], operations[s.w:s.sent]
    assert 0 <= s.reclaimed <= s.w <= s.d <= s.a <= s.sent <= len(operations), "credit/reclaim beyond confirmed operations"
    assert len(flight) <= slots, "operation credit exhausted"
    assert sum(map(pressure_wire_bytes, flight)) <= wire_limit, "independent wire-byte credit exhausted"
    assert len(pending) <= 16 and sum(pending) <= 262_144, "native group capacity exceeded"
    assert 0 not in pending or pending == (0,), "gap mixed with a waveform group"
    assert 0 not in flight or flight == (0,), "gap did not consume exactly one operation slot"
    assert not s.crossed_pressure, "pipelined frame admitted before pressure checkpoint"
    assert len(flight) != slots or s.drain_latched, "last credit did not enqueue a drain"
    assert s.fence in (1, 2), "unbounded reconnects"
    if s.phase != "open":
        assert (s.sent, s.w, s.d) == (s.refused_sent, s.refused_w, s.refused_d), "refusal refunded suffix before confirmed handoff"
    if s.fence == 2:
        assert s.replay_from == s.confirmed == s.refused_d, "replay did not start at confirmed D"
        assert s.a >= s.confirmed and s.d >= s.confirmed, "confirmed prefix regressed"


def pressure_transitions(s):
    operations, slots, wire_limit = PRESSURE_PROFILES[s.profile]
    flight = operations[s.w:s.sent]
    wire_used = sum(map(pressure_wire_bytes, flight))
    due = pressure_due(s)

    def step(label, **changes):
        return label, replace(s, **changes)

    if s.reclaimed < s.w:
        yield step("all_source_operations_reclaimed" if s.w == len(operations) else
                   "reclaim_only_persisted_witness", reclaimed=s.w)
    if s.phase == "closing":
        yield step("close_binding_without_suffix_refund", phase="closed")
    elif s.phase == "closed":
        yield step("quiesce_discard_stage_and_confirm_D", phase="confirmed", a=s.d, confirmed=s.d)
    elif s.phase == "confirmed":
        yield step("reopen_from_positive_confirmed_D" if s.d else "reopen_from_zero_confirmed_D",
                   phase="open", fence=2, sent=s.d, a=s.d, w=s.d,
                   replay_from=s.confirmed, drain_pending=False, drain_latched=False)
    if s.phase != "open":
        return

    if s.w < s.d:
        yield step("durable_ACK_releases_operation_and_byte_credit", w=s.d, drain_latched=False)

    # Native receipt ACKs may be delayed while sends, owner checkpoints and the
    # ordered suffix proceed. Neither stage nor refusal refunds source credit.
    if s.sent < len(operations) and not s.drain_pending and 0 not in flight:
        size = operations[s.sent]
        barrier = size == 0 and bool(flight)
        fits = len(flight) < slots and wire_used + pressure_wire_bytes(size) <= wire_limit
        if fits and not barrier:
            last = len(flight) + 1 == slots
            label = "last_credit_without_next_buffer" if last and s.sent + 1 == len(operations) else (
                "last_credit_enqueues_one_drain" if last else "reserve_one_operation_and_send")
            yield step(label, sent=s.sent + 1,
                       drain_pending=last, drain_latched=s.drain_latched or last)
        elif not s.drain_latched and flight:
            yield step("known_gap_boundary_drain" if barrier else "next_record_byte_fit_drain",
                       drain_pending=True, drain_latched=True)

    if due:
        label = "one_slot_gap_checkpoint" if operations[s.d:s.a] == (0,) else (
            "pressure_checkpoint_before_pipelined_suffix" if s.a < s.sent else "pressure_checkpoint")
        yield step(label, d=s.a)
    elif s.a > s.d:
        # The oldest-pending timer can fire without a fresh packet; there is no
        # idle checkpoint transition. Physical unknown outcomes are in Stream.
        yield step("owner_deadline_checkpoint", d=s.a)

    if s.a < s.sent and not due:
        size = operations[s.a]
        assert size != 0 or s.a == s.d, "source gap crossed uncheckpointed frames"
        yield step("one_slot_gap_stage" if size == 0 else "stage_same_config_frame_without_refund",
                   a=s.a + 1, crossed_pressure=due)
        if s.refused_sent < 0 and size and s.sent - s.a >= 2 and s.a > s.d:
            # One exceptional fresh-frame refusal, with a previously staged
            # prefix and at least one later packet already in the old binding.
            yield step("fresh_refusal_with_outstanding_suffix", phase="closing",
                       refused_sent=s.sent, refused_w=s.w, refused_d=s.d)

    if s.drain_pending and s.a == s.sent:
        # Drain follows every packet already sent on this connection. It is
        # bounded independently of operation credit and may be an empty no-op.
        yield step("consume_ordered_drain", d=s.a, drain_pending=False)


def pressure_model(maximum=100_000):
    result = explore([Pressure(name) for name in PRESSURE_PROFILES],
                     pressure_transitions, pressure_invariant, maximum)
    required = {"pressure_checkpoint_before_pipelined_suffix", "one_slot_gap_stage",
                "one_slot_gap_checkpoint", "last_credit_without_next_buffer",
                "next_record_byte_fit_drain", "fresh_refusal_with_outstanding_suffix",
                "close_binding_without_suffix_refund", "quiesce_discard_stage_and_confirm_D",
                "reopen_from_positive_confirmed_D", "all_source_operations_reclaimed"}
    if not required <= set(result["actions"]):
        raise RuntimeError("mandatory pressure/credit/suffix transitions not reached")
    result["profiles"] = {name: {"native_sizes": list(sizes), "operation_credits": slots,
                                  "wire_byte_credits": byte_limit}
                          for name, (sizes, slots, byte_limit) in PRESSURE_PROFILES.items()}
    result["maximum_frame_bytes"] = 60_000
    result["group_native_bytes"] = 262_144
    result["maximum_reconnects"] = 1
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--max-states", type=int, default=2_000_000)
    parser.add_argument("--pressure-only", action="store_true",
                        help="diagnostic: run only the separate pressure/credit/suffix model")
    args = parser.parse_args()
    try:
        pressure = pressure_model(min(args.max_states, 100_000))
        if args.pressure_only:
            print(json.dumps({"schema": "medex.v4_pressure_credit_model", "bounded": True,
                              "complete_ordering_model": False, "pressure": pressure}, sort_keys=True))
            return 0
        initial = [Stream(budget=n) for n in (5, 7, 10)]
        result = explore(initial, transitions, invariant, args.max_states)
        required = {"reserved_terminal_only_successor", "source_successor_distinct_fence_with_full_reserve",
                    "single_exact_snapshot_compare_and_promote", "lost_reply_unknown_physical_progress",
                    "known_backend_loss_forbids_submit", "query_latency_charged_to_cutoff"}
        if not required <= set(result["actions"]): raise RuntimeError("mandatory transitions not reached")
        permits = explore([((-1, 0, 0),) * 3], permit_transitions, permit_invariant, args.max_states)
        print(json.dumps({"schema": "medex.v4_ordering_model", "bounded": True, "stream": result,
                          "permits": permits, "pressure": pressure}, sort_keys=True))
    except (AssertionError, RuntimeError) as error:
        print("FAIL bounded ordering model: " + str(error), file=sys.stderr); return 1
    return 0


if __name__ == "__main__": raise SystemExit(main())
