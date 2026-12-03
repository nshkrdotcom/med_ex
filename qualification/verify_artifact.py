#!/usr/bin/env python3
"""Read-only, independent MedEx current-format qualification verifier.

This is a qualification oracle, not a supported storage adapter. It uses only
Python's standard library and the published current-format byte specification.
It never opens a writer, repairs evidence, grants authority, or claims fsync
provenance. Success proves the bytes read and supplied trusted identities only.
"""
from __future__ import annotations
import argparse
import base64
import copy
from dataclasses import dataclass, field
import hashlib
import io
import json
import os
from pathlib import Path
import re
import stat
import struct
import sys

U64 = (1 << 64) - 1
U32 = (1 << 32) - 1
MAX_BODY = 65_424
MAX_JOURNAL = 268_435_456
MAX_INDEX = 268_435_456
MAX_NATIVE = 536_870_912
MAX_GENERATIONS = 100_000
MAX_SPANS = 100_000
MAX_FRAMES = 1_000_000
MAX_DEPTH = 32
MAX_PAYLOAD = 262_144
MAX_CHUNK = 16 * 1024 * 1024
MAX_CHUNK_ORDINAL = 99_999_999
HEX = re.compile(r"[0-9a-f]{64}\Z")
KEY = re.compile(r"[A-Za-z0-9_.:-]+\Z")
DECIMAL = re.compile(r"(?:0|[1-9][0-9]*)\Z")
SIGNED = re.compile(r"(?:0|-?[1-9][0-9]*)\Z")


class VerificationError(ValueError):
    """An exact integrity, identity, semantic or resource assertion failed."""


def require(condition, reason):
    if not condition:
        raise VerificationError(reason)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def exact(value, keys, name):
    require(isinstance(value, dict) and set(value) == set(keys.split()), f"{name}: exact keys")
    return value


def uint(value, maximum=U64, positive=False):
    require(isinstance(value, str) and len(value) <= 20 and DECIMAL.fullmatch(value), "canonical unsigned integer")
    result = int(value)
    require((1 if positive else 0) <= result <= maximum, "unsigned integer range")
    return result


def signed(value, maximum=U64):
    require(isinstance(value, str) and len(value) <= 21 and SIGNED.fullmatch(value), "canonical signed integer")
    result = int(value); require(abs(result) <= maximum, "signed integer range")
    return result


def identifier(value):
    require(isinstance(value, str), "identifier type")
    try:
        length = len(value.encode("utf-8"))
    except UnicodeError as error:
        raise VerificationError("invalid UTF-8 identifier") from error
    require(1 <= length <= 256, "identifier length")
    return value


def digest(value):
    require(isinstance(value, str) and HEX.fullmatch(value), "SHA-256 representation")
    return value


def collection(value, maximum, name, minimum=0):
    require(isinstance(value, list) and minimum <= len(value) <= maximum, f"{name}: list bound")
    return value


def config(value):
    if value != "unknown": uint(value, U32 - 1)
    return value


def scalar(value):
    if isinstance(value, bool): return value
    if isinstance(value, str): return identifier(value)
    require(isinstance(value, dict) and len(value) == 1, "tagged scalar")
    if set(value) == {"unknown"}:
        require(value["unknown"] is True, "unknown scalar")
    elif set(value) == {"integer"}:
        signed(value["integer"])
    else:
        raise VerificationError("scalar tag")
    return value


def facts(value, allow_unknown=False):
    if allow_unknown and value == "unknown": return
    for fact in collection(value, 32, "facts"):
        exact(fact, "name origin value", "fact"); identifier(fact["name"])
        require(fact["origin"] in ("claimed", "observed"), "fact origin"); scalar(fact["value"])


def rate(value):
    require(isinstance(value, list) and len(value) == 2, "rational pair")
    return uint(value[0], positive=True), uint(value[1], positive=True)


def _depth_before_parse(raw, limit):
    stack = []; quoted = False; escaped = False
    for c in raw:
        if quoted:
            if escaped: escaped = False
            elif c == 92: escaped = True
            elif c == 34: quoted = False
            continue
        if c in (9, 10, 13, 32):
            continue
        if stack and stack[-1][0] == 91 and stack[-1][2] and c != 93:
            stack[-1][1] += 1; stack[-1][2] = False
            require(stack[-1][1] <= MAX_SPANS, "canonical JSON array entry limit")
        if c == 34:
            quoted = True
        elif c in (91, 123):
            stack.append([c, 0, True])
            require(len(stack) <= limit, "canonical JSON nesting limit")
        elif c in (93, 125):
            require(stack and stack[-1][0] == (91 if c == 93 else 123), "canonical JSON nesting")
            stack.pop()
        elif c == 44 and stack and stack[-1][0] == 91:
            stack[-1][2] = True


def encode(value):
    """Canonical JSON; reject numeric primitives and non-ASCII object keys."""
    def check(v, depth=0):
        require(depth <= 16, "canonical JSON nesting limit")
        if isinstance(v, dict):
            for k, x in v.items():
                require(isinstance(k, str) and KEY.fullmatch(k), "canonical JSON key")
                check(x, depth + 1)
        elif isinstance(v, list):
            require(len(v) <= MAX_SPANS, "canonical JSON array entry limit")
            for x in v: check(x, depth + 1)
        else:
            require(v is None or isinstance(v, (str, bool)), "canonical JSON numeric primitive")
    check(value)
    try:
        return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False).encode("utf-8")
    except (UnicodeError, ValueError, TypeError) as error:
        raise VerificationError("canonical JSON encoding") from error


def canonical(raw, maximum=MAX_INDEX):
    require(isinstance(raw, bytes) and len(raw) <= maximum, "canonical JSON byte limit")
    _depth_before_parse(raw, 16)
    def pairs(items):
        result = {}
        for key, value in items:
            require(key not in result, "duplicate JSON key"); result[key] = value
        return result
    def number(_): raise VerificationError("JSON number forbidden")
    try:
        value = json.loads(raw.decode("utf-8"), object_pairs_hook=pairs,
                           parse_int=number, parse_float=number, parse_constant=number)
        require(encode(value) == raw, "noncanonical JSON bytes")
        return value
    except (ValueError, UnicodeError, RecursionError) as error:
        if isinstance(error, VerificationError): raise
        raise VerificationError("invalid canonical JSON") from error


def descriptor(value):
    exact(value, "schema_version acquisition_id source_ref boot_id stream_id source_epoch descriptor_ref modality encoding channels sample_rate layout clock source_processing capabilities", "descriptor")
    require(value["schema_version"] == "1" and value["layout"] == "interleaved", "descriptor schema/layout")
    for key in ("acquisition_id", "source_ref", "boot_id", "stream_id"): identifier(value[key])
    uint(value["source_epoch"], U32); digest(value["descriptor_ref"])
    identifier(value["modality"])
    require(re.fullmatch(r"[a-z][a-z0-9_.-]*:[a-z][a-z0-9_.-]*", value["modality"]), "modality")
    require(value["encoding"] in ("s16le", "s24le", "s32le"), "PCM encoding")
    rate(value["sample_rate"])
    channels = collection(value["channels"], 32, "channels", 1); ids = set()
    for channel in channels:
        exact(channel, "id label unit calibration", "channel")
        identifier(channel["id"]); identifier(channel["label"]); identifier(channel["unit"])
        require(channel["id"] not in ids, "duplicate channel"); ids.add(channel["id"])
        if channel["calibration"] != "unknown":
            require(channel["unit"] != "unknown", "calibration requires known unit")
            c = exact(channel["calibration"], "zero scale_num scale_den reference", "calibration")
            signed(c["zero"]); require(signed(c["scale_num"]) != 0, "zero calibration scale")
            uint(c["scale_den"], positive=True); identifier(c["reference"])
    c = exact(value["capabilities"], "encodings max_frame_samples max_payload_bytes replay commands", "capabilities")
    for encoding in collection(c["encodings"], 3, "encodings", 1):
        require(encoding in ("s16le", "s24le", "s32le"), "capability encoding")
    require(value["encoding"] in c["encodings"], "descriptor unsupported encoding")
    uint(c["max_frame_samples"], U32, True); uint(c["max_payload_bytes"], 65_536, True)
    require(c["replay"] in ("none", "durable_spool"), "replay capability")
    for command in collection(c["commands"], 32, "commands"):
        identifier(command); require(re.fullmatch(r"[a-z][a-z0-9_.:-]*", command), "command name")
    if value["clock"] != "unknown":
        c = exact(value["clock"], "domain_id boot_id generation tick_rate uncertainty_ticks", "clock")
        identifier(c["domain_id"]); identifier(c["boot_id"]); uint(c["generation"]); rate(c["tick_rate"])
        if c["uncertainty_ticks"] != "unknown": uint(c["uncertainty_ticks"])
    facts(value["source_processing"], True)
    body = {key: v for key, v in value.items() if key != "descriptor_ref"}
    require(sha(encode(body)) == value["descriptor_ref"], "descriptor digest binding")
    return value


def receipt(value):
    exact(value, "stream_id source_epoch descriptor_ref fence journal_id journal_generation journal_digest durable_sequence durable_sample", "receipt")
    for key in ("stream_id", "fence", "journal_id"): identifier(value[key])
    for key in ("descriptor_ref", "journal_digest"): digest(value[key])
    uint(value["source_epoch"], U32); uint(value["journal_generation"], MAX_GENERATIONS, True)
    uint(value["durable_sequence"]); uint(value["durable_sample"])
    return value


def measurement(value):
    exact(value, "schema_version event_id acquisition_id source_ref boot_id stream_id source_epoch gateway_sequence descriptor_ref metrics raw source_record_id device_status device_time receipt_time provenance", "measurement")
    require(value["schema_version"] == "1", "measurement schema")
    for key in ("event_id", "acquisition_id", "source_ref", "boot_id", "stream_id"): identifier(value[key])
    uint(value["source_epoch"], U32); uint(value["gateway_sequence"]); digest(value["descriptor_ref"])
    if value["source_record_id"] is not None: identifier(value["source_record_id"])
    metrics = value["metrics"]; require(isinstance(metrics, dict) and 1 <= len(metrics) <= 32, "metrics bound")
    for key, metric in metrics.items():
        require(KEY.fullmatch(identifier(key)), "metric key")
        require(isinstance(metric, list), "metric value")
        if len(metric) == 2 and metric[0] == "missing": identifier(metric[1])
        elif len(metric) == 4 and metric[0] == "value":
            signed(metric[1]); signed(metric[2], 18); identifier(metric[3])
        else: raise VerificationError("metric tuple")
    raw = value["raw"]; require(isinstance(raw, dict) and len(raw) == 1, "raw shape")
    if set(raw) == {"sha256"}: digest(raw["sha256"])
    elif set(raw) == {"base64"}:
        require(isinstance(raw["base64"], str) and len(raw["base64"]) <= 21_848, "raw base64 limit")
        try: data = base64.b64decode(raw["base64"], validate=True)
        except (ValueError, TypeError) as error: raise VerificationError("raw base64") from error
        require(1 <= len(data) <= 16_384 and base64.b64encode(data).decode() == raw["base64"], "raw canonical base64")
    else: raise VerificationError("raw tag")
    if value["device_status"] != "unknown":
        status = value["device_status"]; require(isinstance(status, dict) and len(status) <= 32, "device status")
        for key, item in status.items():
            require(KEY.fullmatch(identifier(key)), "status key"); scalar(item)
    for key in ("device_time", "receipt_time"):
        time = value[key]
        if time != "unknown":
            exact(time, "clock_id boot_id ticks uncertainty_ticks", "event time")
            identifier(time["clock_id"]); identifier(time["boot_id"]); signed(time["ticks"])
            if time["uncertainty_ticks"] != "unknown": uint(time["uncertainty_ticks"])
    facts(value["provenance"])
    return value


def status_event(value):
    exact(value, "schema_version event_id acquisition_id source_ref boot_id stream_id source_epoch descriptor_ref sequence code observed_interval source_alarm_id state acknowledgement", "status event")
    require(value["schema_version"] == "1", "status schema")
    for key in ("event_id", "acquisition_id", "source_ref", "boot_id", "stream_id", "code"): identifier(value[key])
    uint(value["source_epoch"], U32); uint(value["sequence"]); digest(value["descriptor_ref"])
    if value["source_alarm_id"] is not None: identifier(value["source_alarm_id"])
    scalar(value["state"]); scalar(value["acknowledgement"])
    if value["observed_interval"] != "unknown":
        interval = exact(value["observed_interval"], "clock_id earliest latest", "status interval")
        identifier(interval["clock_id"])
        require(signed(interval["earliest"]) <= signed(interval["latest"]), "status interval ordering")
    return value


def integrity_span(value, stream=None):
    exact(value, "stream_id source_epoch code source first_sample end_sample event_ids record_refs context", "integrity span")
    identifier(value["stream_id"]); uint(value["source_epoch"], U32); identifier(value["source"])
    require(value["code"] in ("source_gap", "clock_unavailable", "configuration_unknown", "device_status_invalid", "source_processing_unverified", "duplicate_conflict"), "span code")
    if value["first_sample"] is None and value["end_sample"] is None:
        for item in collection(value["event_ids"], 256, "span event IDs", 1): identifier(item)
    else:
        require(value["event_ids"] == [], "span subject ambiguity")
        require(uint(value["first_sample"]) < uint(value["end_sample"]), "span sample range")
    for item in collection(value["record_refs"], 64, "record refs"): identifier(item)
    context = value["context"]; require(isinstance(context, dict) and len(context) <= 32, "span context bound")
    for key, item in context.items():
        require(KEY.fullmatch(identifier(key)), "span context key"); scalar(item)
    if stream is not None:
        require((value["stream_id"], value["source_epoch"]) == (stream["stream_id"], stream["source_epoch"]), "span stream")
    return value


def gap(value, stream=None):
    exact(value, "id irreversible span first_sequence next_sequence", "gap")
    identifier(value["id"]); require(value["irreversible"] is True, "gap irreversible")
    integrity_span(value["span"], stream)
    require(value["span"]["code"] == "source_gap" and value["span"]["first_sample"] is not None, "gap sample subject")
    require(uint(value["next_sequence"]) >= uint(value["first_sequence"]), "gap sequence range")
    return value


def native_width(stream):
    return {"s16le": 2, "s24le": 3, "s32le": 4}[stream["encoding"]] * len(stream["channels"])


def segment(value, stream):
    exact(value, "fence chunk record_offset payload_offset sha256 byte_size first_sample end_sample first_sequence next_sequence descriptor_ref config_epoch", "segment")
    digest(value["sha256"]); path_id(value["fence"])
    uint(value["chunk"], MAX_CHUNK_ORDINAL, True)
    start = uint(value["record_offset"], MAX_CHUNK)
    payload = uint(value["payload_offset"], MAX_CHUNK)
    require(84 < payload - start <= 84 + MAX_BODY, "segment physical offsets")
    require(value["descriptor_ref"] == stream["descriptor_ref"], "segment descriptor")
    size = uint(value["byte_size"], 262_144, True); config(value["config_epoch"])
    require(payload + size + 32 <= MAX_CHUNK, "segment physical range")
    first, end = uint(value["first_sample"]), uint(value["end_sample"])
    sequence, next_sequence = uint(value["first_sequence"]), uint(value["next_sequence"])
    require(0 < next_sequence - sequence <= end - first, "segment progression")
    require(next_sequence - sequence <= 64, "segment frame bound")
    require(size == (end - first) * native_width(stream), "segment native width")
    require(end - first <= (next_sequence - sequence) * uint(stream["capabilities"]["max_frame_samples"]), "segment frame sample cap")
    return value


def predecessor(value, stream, fence, journal_id):
    if value is None: return None
    exact(value, "fence journal_id chunk end_offset receipt", "predecessor")
    path_id(value["fence"]); identifier(value["journal_id"])
    uint(value["chunk"], MAX_CHUNK_ORDINAL, True)
    uint(value["end_offset"], MAX_CHUNK, True); previous = receipt(value["receipt"])
    require((previous["fence"], previous["journal_id"]) ==
            (value["fence"], value["journal_id"]), "predecessor attempt identity")
    require((previous["stream_id"], previous["source_epoch"], previous["descriptor_ref"]) == (stream["stream_id"], stream["source_epoch"], stream["descriptor_ref"]), "predecessor stream identity")
    require(previous["fence"] != fence and previous["journal_id"] != journal_id, "predecessor distinct attempt")
    return value


def path_id(value):
    identifier(value)
    require(value not in (".", "..") and not any(c in value for c in ("/", "\\", "\0")),
            "unsafe fence path")
    return value


def stream_index(value):
    exact(value, "schema_version stream fence journal_id journal_generation journal_digest segments spans gaps terminal terminal_reason predecessor next_sequence next_sample", "index")
    require(value["schema_version"] == "4", "index schema"); stream = descriptor(value["stream"])
    path_id(value["fence"]); identifier(value["journal_id"]); identifier(value["terminal_reason"])
    uint(value["journal_generation"], MAX_GENERATIONS, True); digest(value["journal_digest"])
    uint(value["next_sequence"]); uint(value["next_sample"])
    require(value["terminal"] in ("finished", "interrupted", "failed"), "index terminal")
    conflict_reasons = ("duplicate_conflict", "volatile_duplicate_conflict")
    require((value["terminal_reason"] in conflict_reasons) == (value["terminal"] == "failed"),
            "index terminal disposition")
    segments = collection(value["segments"], MAX_GENERATIONS, "index segments")
    spans = collection(value["spans"], MAX_SPANS, "index spans")
    gaps = collection(value["gaps"], MAX_SPANS, "index gaps")
    require(value["terminal"] != "finished" or segments, "finished empty index")
    total_bytes = total_frames = 0
    prior_sample = prior_sequence = 0
    for item in segments:
        segment(item, stream)
        first, sequence = uint(item["first_sample"]), uint(item["first_sequence"])
        require(first >= prior_sample and sequence >= prior_sequence and
                (first > prior_sample or sequence == prior_sequence), "index segment ordering")
        prior_sample, prior_sequence = uint(item["end_sample"]), uint(item["next_sequence"])
        total_bytes += uint(item["byte_size"])
        total_frames += prior_sequence - sequence
    require(total_bytes <= MAX_NATIVE, "index aggregate native bytes")
    require(total_frames <= MAX_FRAMES, "index aggregate frames")
    for item in spans: integrity_span(item, stream)
    ids = set()
    for item in gaps:
        gap(item, stream); require(item["id"] not in ids, "duplicate gap ID"); ids.add(item["id"])
    require([g["span"] for g in gaps] == [s for s in spans if s["code"] == "source_gap"], "index gap spans")
    ranges = [(uint(s["first_sample"]), uint(s["first_sequence"]), uint(s["end_sample"]), uint(s["next_sequence"])) for s in segments]
    ranges.extend((uint(g["span"]["first_sample"]), uint(g["first_sequence"]), uint(g["span"]["end_sample"]), uint(g["next_sequence"])) for g in gaps)
    cursor = (0, 0)
    for first, sequence, end, next_sequence in sorted(ranges):
        require(cursor == (first, sequence), "index coverage overlap/hole"); cursor = (end, next_sequence)
    require(cursor == (uint(value["next_sample"]), uint(value["next_sequence"])), "index final coordinate")
    previous = predecessor(value["predecessor"], stream, value["fence"], value["journal_id"])
    if previous is not None:
        require(uint(previous["receipt"]["durable_sequence"]) <= uint(value["next_sequence"]) and
                uint(previous["receipt"]["durable_sample"]) <= uint(value["next_sample"]),
                "index predecessor beyond terminal")
    return value


def verify_mex1(data, stream=None):
    require(isinstance(data, bytes) and 48 <= len(data) <= 65_584, "MEX1 byte limit")
    magic, version, flags, header, handle, epoch, cfg, sequence, first, count, size, reserved = struct.unpack(">4sBBHIIIQQIII", data[:48])
    require((magic, version, flags, header, reserved) == (b"MEX1", 1, 0, 48, 0), "MEX1 header")
    require(size > 0 and size <= 65_536 and len(data) == 48 + size and count > 0, "MEX1 length/count")
    require(sequence < U64 and first + count <= U64, "MEX1 end-exclusive overflow")
    if stream is not None:
        descriptor(stream)
        require(epoch == uint(stream["source_epoch"], U32), "MEX1 epoch")
        require(count <= uint(stream["capabilities"]["max_frame_samples"], U32), "MEX1 profile samples")
        require(size <= uint(stream["capabilities"]["max_payload_bytes"], 65_536) and size == count * native_width(stream), "MEX1 native format")
    return {"stream_number": handle, "source_epoch": epoch, "config_epoch": "unknown" if cfg == U32 else cfg,
            "sequence": sequence, "first_sample": first, "sample_count": count, "payload_sha256": sha(data[48:])}


def verify_wav(data):
    require(isinstance(data, bytes) and len(data) >= 44, "WAV short header")
    magic, riff, wave, fmt, fmt_size, encoding, channels, sample_rate, byte_rate, alignment, bits, data_id, size = struct.unpack("<4sI4s4sIHHIIHH4sI", data[:44])
    require((magic, wave, fmt, fmt_size, encoding, data_id) == (b"RIFF", b"WAVE", b"fmt ", 16, 1, b"data"), "PCM WAV layout")
    require(1 <= channels <= 32 and bits in (16, 24, 32) and sample_rate > 0, "PCM WAV format")
    require(alignment == channels * (bits // 8) and byte_rate == sample_rate * alignment, "PCM WAV rates")
    require(size <= 0xFFFFFFDA and size % alignment == 0, "WAV size/alignment")
    pad = size % 2
    require(riff == 36 + size + pad and len(data) == 44 + size + pad, "WAV RIFF padding length")
    require(not pad or data[-1:] == b"\0", "WAV zero pad")
    return {"data_bytes": size, "channels": channels, "sample_rate": sample_rate, "bits": bits,
            "pad_bytes": pad, "pcm_sha256": sha(data[44:44 + size])}


def regular(path, maximum, expected_size=None, expected_hash=None):
    try:
        info = path.lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_size <= maximum, "regular file/byte limit: " + path.name)
        require(expected_size is None or info.st_size == expected_size, "file size: " + path.name)
        if expected_hash is not None:
            h = hashlib.sha256()
            with path.open("rb") as source:
                while chunk := source.read(262_144): h.update(chunk)
            require(h.hexdigest() == expected_hash, "file digest: " + path.name)
        return info.st_size
    except OSError as error:
        raise VerificationError("unreadable file: " + path.name) from error


@dataclass
class Budget:
    journal_bytes: int = 0
    generations: int = 0
    journals: set = field(default_factory=set)
    journal_ids: set = field(default_factory=set)
    maximum_depth: int = 0
    physical_bytes: int = 0
    chunks: int = 0


@dataclass
class History:
    stream: dict
    fence: str
    journal_id: str
    predecessor: dict | None
    next_sequence: int = 0
    next_sample: int = 0
    frames: dict = field(default_factory=dict)
    segments: list = field(default_factory=list)
    gaps: list = field(default_factory=list)
    gap_hashes: dict = field(default_factory=dict)
    spans: list = field(default_factory=list)
    native_bytes: int = 0
    terminal: str | None = None
    reason: str | None = None
    generation: int = 0
    journal_digest: str = "0" * 64
    torn: bool = False
    empty_roll: bool = False
    chunk: int = 0
    end_offset: int = 0
    ancestor_receipts: list = field(default_factory=list)

    def receipt(self):
        return {"stream_id": self.stream["stream_id"], "source_epoch": self.stream["source_epoch"],
                "descriptor_ref": self.stream["descriptor_ref"], "fence": self.fence, "journal_id": self.journal_id,
                "journal_generation": str(self.generation), "journal_digest": self.journal_digest,
                "durable_sequence": str(self.next_sequence), "durable_sample": str(self.next_sample)}

    def index(self):
        require(self.terminal is not None, "no index without actual terminal")
        return {"schema_version": "4", "stream": self.stream, "fence": self.fence, "journal_id": self.journal_id,
                "journal_generation": str(self.generation), "journal_digest": self.journal_digest,
                "segments": self.segments, "spans": self.spans, "gaps": self.gaps, "terminal": self.terminal,
                "terminal_reason": self.reason, "predecessor": self.predecessor,
                "next_sequence": str(self.next_sequence), "next_sample": str(self.next_sample)}


def _add_span(history, value):
    require(len(history.spans) < MAX_SPANS, "aggregate span limit")
    integrity_span(value, history.stream); history.spans.append(value)


def _apply(history, record, payload, chunk, record_offset, payload_offset):
    require(history.terminal is None, "record after terminal")
    require(isinstance(record, dict), "journal record object")
    require(record.get("schema") == "medex.journal.v4", "record schema")
    if record.get("type") == "group":
        exact(record, "type schema first_sample end_sample first_sequence next_sequence descriptor_ref config_epoch payload_bytes payload_sha256 frames", "group")
        seg = {key: record[key] for key in ("first_sample", "end_sample", "first_sequence",
               "next_sequence", "descriptor_ref", "config_epoch")}
        seg.update(fence=history.fence, chunk=str(chunk), record_offset=str(record_offset),
                   payload_offset=str(payload_offset), byte_size=record["payload_bytes"],
                   sha256=record["payload_sha256"])
        segment(seg, history.stream)
        frames = collection(record["frames"], 64, "chunk frames", 1)
        require(len(history.frames) + len(frames) <= MAX_FRAMES, "aggregate frame limit")
        size = uint(seg["byte_size"], 262_144, True)
        require(history.native_bytes + size <= MAX_NATIVE, "aggregate native byte limit")
        require((uint(seg["first_sequence"]), uint(seg["first_sample"])) == (history.next_sequence, history.next_sample), "chunk start coverage")
        require(len(payload) == size and sha(payload) == seg["sha256"], "group payload commitment")
        data = payload; offset = 0
        for frame in frames:
            exact(frame, "sequence first_sample sample_count payload_sha256 fingerprint", "frame metadata")
            sequence, first, count = uint(frame["sequence"]), uint(frame["first_sample"]), uint(frame["sample_count"], U32, True)
            require((sequence, first) == (history.next_sequence, history.next_sample), "frame coverage")
            require(sequence < U64 and first + count <= U64, "frame coordinate overflow")
            require(count <= uint(history.stream["capabilities"]["max_frame_samples"], U32), "frame sample cap")
            length = count * native_width(history.stream)
            require(length <= min(65_536, uint(history.stream["capabilities"]["max_payload_bytes"])) and offset + length <= len(data), "frame native length")
            payload = data[offset:offset + length]; digest(frame["payload_sha256"]); digest(frame["fingerprint"])
            require(sha(payload) == frame["payload_sha256"], "frame payload digest")
            identity = {"descriptor_ref": history.stream["descriptor_ref"], "stream_id": history.stream["stream_id"],
                        "source_epoch": history.stream["source_epoch"], "config_epoch": seg["config_epoch"],
                        "sequence": frame["sequence"], "first_sample": frame["first_sample"], "sample_count": frame["sample_count"],
                        "payload_sha256": frame["payload_sha256"]}
            require(sha(b"medex.frame.v1\0" + encode(identity)) == frame["fingerprint"], "semantic frame fingerprint")
            history.frames[sequence] = frame["fingerprint"]; offset += length
            history.next_sequence += 1; history.next_sample += count
        require(offset == len(data), "unconsumed object bytes")
        require((history.next_sequence, history.next_sample) == (uint(seg["next_sequence"]), uint(seg["end_sample"])), "segment end coverage")
        history.segments.append(seg); history.native_bytes += size
        if seg["config_epoch"] == "unknown":
            _add_span(history, {"stream_id": history.stream["stream_id"], "source_epoch": history.stream["source_epoch"],
                               "code": "configuration_unknown", "source": "frame_header", "first_sample": seg["first_sample"],
                               "end_sample": seg["end_sample"], "event_ids": [], "record_refs": [], "context": {}})
    elif record.get("type") == "gap":
        require(not payload, "non-group payload"); exact(record, "type schema gap", "gap record"); value = gap(record["gap"], history.stream)
        require(value["id"] not in history.gap_hashes, "duplicate committed gap")
        require((uint(value["first_sequence"]), uint(value["span"]["first_sample"])) == (history.next_sequence, history.next_sample), "gap start coverage")
        history.next_sequence = uint(value["next_sequence"]); history.next_sample = uint(value["span"]["end_sample"])
        history.gaps.append(value); history.gap_hashes[value["id"]] = sha(encode(value)); _add_span(history, value["span"])
    elif record.get("type") == "terminal":
        require(not payload, "non-group payload")
        if "conflict" in record:
            exact(record, "type schema status reason conflict", "conflict terminal")
            require((record["status"], record["reason"]) == ("failed", "duplicate_conflict"), "durable conflict disposition")
            value = exact(record["conflict"], "family id attempted stored", "conflict")
            identifier(value["id"]); digest(value["attempted"]); digest(value["stored"])
            if value["family"] == "frame": prior = history.frames.get(uint(value["id"]))
            elif value["family"] == "gap": prior = history.gap_hashes.get(value["id"])
            else: raise VerificationError("conflict family")
            require(prior == value["stored"] and value["attempted"] != prior, "conflict committed witness")
            _add_span(history, {"stream_id": history.stream["stream_id"], "source_epoch": history.stream["source_epoch"],
                               "code": "duplicate_conflict", "source": "writer_replay_comparison", "first_sample": None,
                               "end_sample": None, "event_ids": [value["id"]], "record_refs": [],
                               "context": {"identity_family": value["family"], "attempted_sha256": value["attempted"], "stored_sha256": value["stored"]}})
        else: exact(record, "type schema status reason", "terminal")
        require(record["status"] in ("finished", "interrupted", "failed"), "terminal status")
        identifier(record["reason"])
        if record["status"] == "failed":
            require(record["reason"] in ("duplicate_conflict", "volatile_duplicate_conflict"),
                    "failed terminal requires conflict reason")
        else:
            require(record["reason"] not in ("duplicate_conflict", "volatile_duplicate_conflict")
                    and "conflict" not in record, "non-failed conflict disposition")
        require(record["status"] != "finished" or history.segments, "finished without waveform evidence")
        require(record["reason"] != "duplicate_conflict" or "conflict" in record, "missing durable conflict witness")
        require(record["reason"] != "volatile_duplicate_conflict" or record["status"] == "failed", "volatile conflict disposition")
        history.terminal = record["status"]; history.reason = record["reason"]
    else: raise VerificationError("unknown current record")


class TornTail(VerificationError):
    """A partial structure, permissible only at the unacknowledged physical tail."""


def _preamble(source):
    header = source.read(128)
    if len(header) < 128:
        require(header[:min(4, len(header))] == b"MEH4"[:min(4, len(header))],
                "corrupt_chunk_preamble")
        raise TornTail("truncated chunk preamble")
    fixed, check = header[:96], header[96:]
    magic, ordinal, prior, size, generation, length, chunk_hash, previous = struct.unpack(
        ">4sIIQQI32s32s", fixed)
    require(magic == b"MEH4" and 0 < ordinal <= MAX_CHUNK_ORDINAL and
            prior < ordinal and size <= MAX_CHUNK and generation <= MAX_GENERATIONS and
            0 < length <= MAX_BODY, "corrupt_chunk_preamble")
    require(hashlib.sha256(b"medex.chunk.preamble.v4\0" + fixed).digest() == check,
            "corrupt_chunk_preamble")
    body = source.read(length); checksum = source.read(32)
    if len(body) != length or len(checksum) != 32:
        raise TornTail("truncated chunk preamble")
    require(hashlib.sha256(b"medex.chunk.preamble_body.v4\0" + header + body).digest()
            == checksum, "corrupt_chunk_preamble")
    metadata = exact(canonical(body, MAX_BODY), "fence journal_id stream_id", "preamble")
    path_id(metadata["fence"]); identifier(metadata["journal_id"])
    identifier(metadata["stream_id"])
    return {"chunk": ordinal, "prev_chunk": prior, "prev_size": size,
            "prev_generation": generation, "prev_chunk_sha256": chunk_hash,
            "prev_digest": previous, "metadata": metadata, "bytes": header + body + checksum}


def _record(source):
    start = source.tell(); header = source.read(84)
    if not header:
        return None
    if len(header) < 84:
        require(header[:min(4, len(header))] == b"MEC4"[:min(4, len(header))],
                "corrupt record header")
        raise TornTail("truncated record header")
    fixed, check = header[:52], header[52:]
    magic, length, payload_length, generation, previous = struct.unpack(">4sIIQ32s", fixed)
    require(magic == b"MEC4" and 0 < length <= MAX_BODY and
            0 <= payload_length <= MAX_PAYLOAD and 0 < generation <= MAX_GENERATIONS,
            "record header/length")
    require(hashlib.sha256(b"medex.chunk.header.v4\0" + fixed).digest() == check,
            "record header authentication")
    body = source.read(length); payload = source.read(payload_length); checksum = source.read(32)
    if len(body) != length or len(payload) != payload_length or len(checksum) != 32:
        raise TornTail("truncated record body")
    require(hashlib.sha256(b"medex.chunk.record.v4\0" + header + body + payload).digest()
            == checksum, "record digest")
    metadata = canonical(body, MAX_BODY)
    require(isinstance(metadata, dict) and metadata.get("schema") == "medex.journal.v4",
            "record schema")
    return {"metadata": metadata, "payload": payload, "generation": generation,
            "previous": previous, "digest": checksum, "record_offset": start,
            "payload_offset": start + 84 + length, "end_offset": source.tell(),
            "bytes": header + body + payload + checksum}


def decode_preamble(data):
    """Independent isolated MEH4 decoder, including exact-length validation."""
    require(isinstance(data, bytes) and len(data) <= 160 + MAX_BODY, "preamble byte limit")
    source = io.BytesIO(data); value = _preamble(source)
    require(source.tell() == len(data), "preamble trailing bytes")
    return value


def decode_record(data, record_offset=0):
    """Decode one MEC4; its physical position is supplied, never embedded in JSON."""
    require(isinstance(data, bytes) and len(data) <= 116 + MAX_BODY + MAX_PAYLOAD,
            "record byte limit")
    source = io.BytesIO(data); value = _record(source)
    require(value is not None and source.tell() == len(data), "record trailing bytes")
    require(isinstance(record_offset, int) and 0 <= record_offset <= MAX_CHUNK,
            "record offset range")
    for key in ("record_offset", "payload_offset", "end_offset"):
        value[key] += record_offset
    return value


def _directory(path):
    require(path.is_dir() and not path.is_symlink(), "attempt directory")
    require(path.resolve() == path.absolute(), "symlink in trusted path")


def _stamp(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_size,
            info.st_mtime_ns, info.st_ctime_ns)


def _attempt(root, budget, depth, known=None, expected_stream=None, boundary=None):
    _directory(root)
    require(depth <= MAX_DEPTH, "predecessor depth")
    require(str(root) not in budget.journals, "duplicate/cyclic attempt")
    budget.journals.add(str(root)); budget.maximum_depth = max(budget.maximum_depth, depth)
    # Inventory the entire attempt. A current chunk cannot authorize a mixed
    # obsolete layout, and a bounded predecessor cannot hide a chunk hole.
    entries = list(root.iterdir())
    require(len(entries) <= MAX_GENERATIONS + 3, "attempt inventory limit")
    allowed = re.compile(r"(?:[0-9]{8}\.mec4|[0-9a-f]{64}\.index\.mej1|\.[A-Za-z0-9_-]+\.part)")
    require(all(allowed.fullmatch(path.name) for path in entries),
            "unsupported attempt inventory")
    paths = sorted(path for path in entries if path.name.endswith(".mec4"))
    require(paths and len(paths) <= MAX_GENERATIONS + 1, "chunk count/missing chunk")
    for path in paths:
        require(re.fullmatch(r"[0-9]{8}\.mec4", path.name) and int(path.stem) > 0,
                "chunk filename")
    require([int(p.stem) for p in paths] == list(range(1, len(paths) + 1)),
            "missing or reordered chunk")
    if boundary is not None:
        paths = [p for p in paths if int(p.stem) <= uint(boundary["chunk"], MAX_CHUNK_ORDINAL, True)]
    history = None; generation = 1; previous = bytes(32); known_seen = known is None
    prior_size = 0; prior_hash = bytes(32); attempt_identity = None
    for ordinal, path in enumerate(paths, 1):
        size = regular(path, MAX_CHUNK)
        limit = (uint(boundary["end_offset"], MAX_CHUNK, True)
                 if boundary is not None and ordinal == uint(boundary["chunk"]) else size)
        require(limit <= size, "missing committed boundary")
        final = ordinal == len(paths)
        budget.physical_bytes += limit; budget.chunks += 1
        require(budget.physical_bytes <= MAX_JOURNAL + MAX_NATIVE, "aggregate physical byte limit")
        before = path.lstat()
        require(stat.S_ISREG(before.st_mode), "regular chunk required")
        with path.open("rb") as source:
            require(_stamp(before) == _stamp(os.fstat(source.fileno())),
                    "chunk changed before verification")
            try:
                preamble = _preamble(source)
            except TornTail:
                require(history is not None and history.terminal is None and final and boundary is None,
                        "torn nonfinal/missing chunk identity")
                history.torn = True
                break
            require(source.tell() <= limit, "invalid predecessor offset")
            expected = (ordinal, ordinal - 1, prior_size, generation - 1, prior_hash, previous)
            actual = tuple(preamble[k] for k in
                           ("chunk", "prev_chunk", "prev_size", "prev_generation",
                            "prev_chunk_sha256", "prev_digest"))
            require(actual == expected, "corrupt_chunk_preamble")
            if attempt_identity is None:
                attempt_identity = preamble["metadata"]
            require(preamble["metadata"] == attempt_identity, "corrupt_chunk_preamble")
            chunk_digest = hashlib.sha256(preamble["bytes"])
            budget.journal_bytes += len(preamble["bytes"])
            require(budget.journal_bytes <= MAX_JOURNAL, "aggregate preamble metadata limit")
            records = 0
            while source.tell() < limit:
                try:
                    item = _record(source)
                except TornTail:
                    require(history is not None and history.terminal is None and final and boundary is None,
                            "torn nonfinal/committed record")
                    history.torn = True
                    break
                require(item is not None and item["end_offset"] <= limit,
                        "invalid predecessor offset")
                require(item["generation"] == generation and item["previous"] == previous,
                        "record generation/hash chain")
                record = item["metadata"]
                budget.generations += 1
                budget.journal_bytes += len(item["bytes"]) - len(item["payload"])
                require(budget.generations <= MAX_GENERATIONS and budget.journal_bytes <= MAX_JOURNAL,
                        "aggregate generation/metadata limit")
                if generation == 1:
                    exact(record, "type schema stream fence journal_id predecessor", "identity record")
                    require(record["type"] == "identity" and not item["payload"], "identity record")
                    stream = descriptor(record["stream"])
                    path_id(record["fence"]); identifier(record["journal_id"])
                    require(record["journal_id"] not in budget.journal_ids,
                            "duplicate ancestor journal ID")
                    budget.journal_ids.add(record["journal_id"])
                    require(attempt_identity == {"fence": record["fence"],
                            "journal_id": record["journal_id"], "stream_id": stream["stream_id"]},
                            "corrupt_chunk_preamble")
                    require(expected_stream is None or expected_stream == stream,
                            "predecessor descriptor identity")
                    pred = predecessor(record["predecessor"], stream, record["fence"], record["journal_id"])
                    if pred is not None:
                        ancestor = root.parent / path_id(pred["fence"])
                        require(ancestor != root and ancestor.parent == root.parent, "predecessor root")
                        history = _attempt(ancestor, budget, depth + 1, pred["receipt"], stream, pred)
                        require(not history.torn and history.receipt() == pred["receipt"] and
                                (history.chunk, history.end_offset) ==
                                (uint(pred["chunk"]), uint(pred["end_offset"])),
                                "exact predecessor boundary")
                        require(history.terminal not in ("finished", "failed"), "closed predecessor disposition")
                        history.ancestor_receipts.insert(0, history.receipt())
                        history.fence = record["fence"]; history.journal_id = record["journal_id"]
                        history.predecessor = pred; history.terminal = None; history.reason = None
                        history.empty_roll = False
                    else:
                        history = History(stream, record["fence"], record["journal_id"], None)
                else:
                    require(history is not None, "missing journal identity")
                    _apply(history, record, item["payload"], ordinal,
                           item["record_offset"], item["payload_offset"])
                history.generation = generation; history.journal_digest = item["digest"].hex()
                history.chunk = ordinal; history.end_offset = item["end_offset"]
                if known is not None and generation == uint(known["journal_generation"], MAX_GENERATIONS, True):
                    require(history.receipt() == known, "known receipt mismatch/rollback")
                    known_seen = True
                chunk_digest.update(item["bytes"])
                previous = item["digest"]; generation += 1; records += 1
            if records == 0:
                require(ordinal > 1 and history is not None and history.terminal is None and
                        final and boundary is None, "empty nonfinal/initial chunk")
                history.empty_roll = not history.torn
            require(_stamp(before) == _stamp(os.fstat(source.fileno())) == _stamp(path.lstat()),
                    "chunk changed during verification")
            if history is not None and history.terminal is not None:
                require(final and source.tell() == limit, "bytes after terminal")
            if history is not None and history.torn:
                break
            prior_size = limit; prior_hash = chunk_digest.digest()
    require(history is not None, "missing journal identity")
    require(known_seen, "missing_committed_record")
    if boundary is not None:
        require((history.chunk, history.end_offset) ==
                (uint(boundary["chunk"]), uint(boundary["end_offset"])),
                "invalid predecessor offset")
    return history


def read_segment(directory, value, current_fence):
    """Read the exact authenticated payload range, without trusting a path from JSON."""
    root = Path(directory).absolute(); _directory(root)
    attempt = root if value["fence"] == current_fence else root.parent / path_id(value["fence"])
    _directory(attempt)
    ordinal = uint(value["chunk"], MAX_CHUNK_ORDINAL, True)
    path = attempt / f"{ordinal:08d}.mec4"
    regular(path, MAX_CHUNK)
    before = path.lstat()
    require(stat.S_ISREG(before.st_mode), "regular chunk required")
    with path.open("rb") as source:
        require(_stamp(before) == _stamp(os.fstat(source.fileno())),
                "segment changed before verification")
        source.seek(uint(value["record_offset"], MAX_CHUNK)); item = _record(source)
        require(_stamp(before) == _stamp(os.fstat(source.fileno())) == _stamp(path.lstat()),
                "segment changed during verification")
    require(item is not None and item["metadata"].get("type") == "group" and
            item["payload_offset"] == uint(value["payload_offset"], MAX_CHUNK) and
            len(item["payload"]) == uint(value["byte_size"], MAX_PAYLOAD, True) and
            sha(item["payload"]) == value["sha256"], "segment record commitment")
    metadata = item["metadata"]
    exact(metadata, "type schema first_sample end_sample first_sequence next_sequence descriptor_ref config_epoch payload_bytes payload_sha256 frames", "group")
    require(metadata["payload_bytes"] == value["byte_size"] and
            metadata["payload_sha256"] == value["sha256"] and
            all(metadata[key] == value[key] for key in
                ("first_sample", "end_sample", "first_sequence", "next_sequence",
                 "descriptor_ref", "config_epoch")), "segment metadata commitment")
    return item["payload"]


def verify_artifact(directory, *, known=None, require_index=True, allow_open=False, expected_index=None):
    root = Path(directory).absolute(); _directory(root)
    if known is not None: receipt(known)
    budget = Budget(); history = _attempt(root, budget, 0, known)
    installed_digest = None
    indexes = list(root.glob("*.index.mej1"))
    if history.terminal is None:
        require(allow_open and not indexes, "terminal absent or unjustified index")
    else:
        require(not history.torn, "terminal with torn tail")
        value = history.index(); stream_index(value); raw = encode(value)
        require(len(raw) <= MAX_INDEX, "canonical index limit")
        installed_digest = sha(raw)
        require(expected_index is None or digest(expected_index) == installed_digest, "trusted index digest")
        wanted = root / (installed_digest + ".index.mej1")
        require(all(item == wanted for item in indexes), "terminal/index mismatch")
        if require_index or indexes:
            regular(wanted, MAX_INDEX, len(raw), installed_digest)
            require(wanted.read_bytes() == raw, "actual installed index bytes")
            stream_index(canonical(wanted.read_bytes()))
    return {"schema": "medex.independent_verification.v4", "verified_terminal": history.terminal is not None and bool(indexes),
            "terminal_recorded": history.terminal is not None, "torn_tail": history.torn,
            "uncommitted_roll": history.empty_roll, "read_only": True,
            "receipt": history.receipt(), "index_digest": installed_digest,
            "chunk": history.chunk, "end_offset": history.end_offset,
            "native_bytes": history.native_bytes, "frame_count": len(history.frames), "span_count": len(history.spans),
            "aggregate_generations": budget.generations, "aggregate_journal_bytes": budget.journal_bytes,
            "physical_bytes": budget.physical_bytes, "chunks": budget.chunks,
            "predecessor_depth": budget.maximum_depth, "ancestor_receipts": history.ancestor_receipts}

def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="kind", required=True)
    artifact = sub.add_parser("artifact", help="verify revision-4 chunks, predecessor ranges and terminal index")
    artifact.add_argument("directory", type=Path); artifact.add_argument("--known-receipt", type=Path)
    artifact.add_argument("--expected-index"); artifact.add_argument("--allow-open", action="store_true")
    artifact.add_argument("--terminal-recorded", action="store_true", help="allow a recorded terminal with no installed index")
    mex = sub.add_parser("mex1"); mex.add_argument("file", type=Path); mex.add_argument("--descriptor", type=Path)
    wav = sub.add_parser("wav"); wav.add_argument("file", type=Path)
    value = sub.add_parser("value"); value.add_argument("schema", choices=("descriptor", "receipt", "measurement", "status", "gap", "index")); value.add_argument("file", type=Path)
    args = parser.parse_args(argv)
    try:
        if args.kind == "artifact":
            known = canonical(args.known_receipt.read_bytes(), MAX_BODY) if args.known_receipt else None
            result = verify_artifact(args.directory, known=known, require_index=not args.terminal_recorded,
                                     allow_open=args.allow_open, expected_index=args.expected_index)
        elif args.kind == "mex1":
            regular(args.file, 65_584)
            stream = canonical(args.descriptor.read_bytes(), MAX_BODY) if args.descriptor else None
            result = verify_mex1(args.file.read_bytes(), stream)
        elif args.kind == "wav":
            regular(args.file, 0xFFFFFFFF + 8); result = verify_wav(args.file.read_bytes())
        else:
            regular(args.file, MAX_INDEX)
            value = canonical(args.file.read_bytes())
            {"descriptor": descriptor, "receipt": receipt, "measurement": measurement,
             "status": status_event, "gap": gap, "index": stream_index}[args.schema](value)
            result = {"valid": True, "schema": args.schema, "sha256": sha(args.file.read_bytes())}
        print(json.dumps(result, sort_keys=True, separators=(",", ":")))
        return 0
    except (VerificationError, OSError, ValueError, TypeError, KeyError, struct.error) as error:
        print("FAIL independent current-format verification: " + str(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
