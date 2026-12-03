import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync, readdirSync} from 'node:fs';
import {createHash} from 'node:crypto';
import {fileURLToPath} from 'node:url';
import {dirname, join} from 'node:path';
const root = join(dirname(fileURLToPath(import.meta.url)), '../core/med_core/test/fixtures/current_format');
const vectors = JSON.parse(readFileSync(join(root, 'golden_vectors.json')));
const sha = bytes => createHash('sha256').update(bytes).digest('hex');
const read = name => readFileSync(join(root, 'golden', name));
const canonical = value => {
  if (Array.isArray(value)) return `[${value.map(canonical).join(',')}]`;
  if (value && typeof value === 'object') return `{${Object.keys(value).sort().map(k => `${JSON.stringify(k)}:${canonical(value[k])}`).join(',')}}`;
  assert.ok(value === null || typeof value === 'string' || typeof value === 'boolean');
  return JSON.stringify(value);
};
test('all frozen current golden bytes have independent pinned digests', () => {
  assert.equal(vectors.schema, 'medex.current_golden.v4');
  for (const [name, expected] of Object.entries(vectors.files)) {
    const bytes = read(name);
    assert.equal(bytes.length, expected.bytes, name);
    assert.equal(sha(bytes), expected.sha256, name);
    if (name.endsWith('.mej1')) assert.equal(canonical(JSON.parse(bytes)), bytes.toString(), name);
  }
});
test('MEX1 uses BigInt and retains native bytes and framing', () => {
  const b = read('mex1-u64.bin');
  assert.equal(b.toString('ascii', 0, 4), 'MEX1');
  assert.equal(b.readUInt8(4), 1); assert.equal(b.readUInt8(5), 0);
  assert.equal(b.readUInt16BE(6), 48); assert.equal(b.readUInt32BE(8), 17);
  assert.equal(b.readUInt32BE(12), 7); assert.equal(b.readUInt32BE(16), 0xffffffff);
  assert.equal(b.readBigUInt64BE(20).toString(), vectors.expected.mex1_sequence);
  assert.equal(b.readBigUInt64BE(28).toString(), vectors.expected.mex1_first_sample);
  assert.equal(b.readUInt32BE(36), 1); assert.equal(b.readUInt32BE(40), 3); assert.equal(b.readUInt32BE(44), 0);
  assert.equal(sha(b.subarray(48)), vectors.expected.pcm_sha256);
});
test('descriptor, nine-field receipt and field-specific unknown values', () => {
  const descriptor = JSON.parse(read('descriptor.mej1'));
  delete descriptor.descriptor_ref;
  assert.equal(sha(canonical(descriptor)), vectors.expected.descriptor_ref);
  const receipt = JSON.parse(read('receipt.mej1'));
  assert.equal(Object.keys(receipt).length, 9); assert.deepEqual(receipt, vectors.expected.receipt);
  const m = JSON.parse(read('measurement.mej1'));
  assert.deepEqual(m.device_status.unknown_sentinel, {unknown:true});
  assert.equal(m.device_status.literal, 'unknown'); assert.equal(m.metrics.value[3], 'unknown');
  assert.equal(BigInt(m.gateway_sequence), 9007199254740993n);
});
test('odd s24 WAV size includes one zero pad without changing native bytes', () => {
  const b = read('odd-s24.wav');
  assert.equal(b.readUInt32LE(4), b.length - 8); assert.equal(b.readUInt16LE(34), 24);
  assert.equal(b.readUInt32LE(40), 3); assert.equal(b.length, 48); assert.equal(b.at(-1), 0);
  assert.equal(sha(b.subarray(44, 47)), vectors.expected.pcm_sha256);
});

const domainHash = (domain, ...parts) => sha(Buffer.concat([Buffer.from(domain + '\0'), ...parts]));
const exactKeys = (value, keys) => assert.deepEqual(Object.keys(value).sort(), keys.split(' ').sort());
const hex = value => assert.match(value, /^[0-9a-f]{64}$/);
const uint = value => { assert.match(value, /^(0|[1-9][0-9]*)$/); return BigInt(value); };
function preamble(bytes) {
  assert.ok(bytes.length >= 160, 'truncated chunk preamble');
  const fixed = bytes.subarray(0, 96), check = bytes.subarray(96, 128);
  assert.equal(fixed.toString('ascii', 0, 4), 'MEH4');
  const ordinal = fixed.readUInt32BE(4), prior = fixed.readUInt32BE(8), length = fixed.readUInt32BE(28);
  assert.ok(ordinal >= 1 && ordinal <= 99999999 && prior < ordinal);
  assert.ok(length > 0 && length <= 65424, 'bounded preamble length');
  assert.equal(domainHash('medex.chunk.preamble.v4', fixed), check.toString('hex'), 'corrupt_chunk_preamble');
  const end = 160 + length;
  assert.ok(end <= bytes.length, 'truncated chunk preamble');
  const body = bytes.subarray(128, 128 + length), digest = bytes.subarray(128 + length, end);
  assert.equal(domainHash('medex.chunk.preamble_body.v4', fixed, check, body), digest.toString('hex'), 'corrupt_chunk_preamble');
  const metadata = JSON.parse(body); assert.equal(canonical(metadata), body.toString());
  exactKeys(metadata, 'fence journal_id stream_id');
  return {ordinal, prior, size:fixed.readBigUInt64BE(12), generation:fixed.readBigUInt64BE(20),
    chunkHash:fixed.subarray(32, 64), previous:fixed.subarray(64, 96), metadata, end};
}
function record(bytes, offset = 0, absoluteOffset = offset) {
  assert.ok(bytes.length >= offset + 84, 'truncated record header');
  const fixed = bytes.subarray(offset, offset + 52), check = bytes.subarray(offset + 52, offset + 84);
  assert.equal(fixed.toString('ascii', 0, 4), 'MEC4');
  const n = fixed.readUInt32BE(4), m = fixed.readUInt32BE(8), generation = fixed.readBigUInt64BE(12);
  assert.ok(n > 0 && n <= 65424 && m <= 262144 && generation > 0n && generation <= 100000n, 'record header/length');
  assert.equal(domainHash('medex.chunk.header.v4', fixed), check.toString('hex'), 'record header authentication');
  const end = offset + 116 + n + m;
  assert.ok(end <= bytes.length, 'truncated record body');
  const body = bytes.subarray(offset + 84, offset + 84 + n);
  const payload = bytes.subarray(offset + 84 + n, offset + 84 + n + m);
  const digest = bytes.subarray(end - 32, end);
  assert.equal(domainHash('medex.chunk.record.v4', fixed, check, body, payload), digest.toString('hex'), 'record digest');
  const metadata = JSON.parse(body); assert.equal(canonical(metadata), body.toString());
  assert.equal(metadata.schema, 'medex.journal.v4');
  return {metadata, payload, digest, generation, previous:fixed.subarray(20, 52), end,
    recordOffset:absoluteOffset, payloadOffset:absoluteOffset + 84 + n, metaLength:n};
}
function terminal(metadata, frames, segmentCount) {
  const witness = metadata.conflict;
  exactKeys(metadata, 'schema type status reason' + (witness ? ' conflict' : ''));
  assert.ok(['finished', 'interrupted', 'failed'].includes(metadata.status));
  assert.ok(typeof metadata.reason === 'string' && Buffer.byteLength(metadata.reason) > 0 && Buffer.byteLength(metadata.reason) <= 256);
  if (metadata.status === 'failed') {
    assert.ok(['duplicate_conflict', 'volatile_duplicate_conflict'].includes(metadata.reason), 'failed terminal requires conflict reason');
    if (metadata.reason === 'duplicate_conflict') {
      assert.ok(witness); exactKeys(witness, 'family id attempted stored');
      assert.equal(witness.family, 'frame'); hex(witness.stored); hex(witness.attempted);
      assert.equal(frames.get(witness.id), witness.stored); assert.notEqual(witness.attempted, witness.stored);
    } else assert.equal(witness, undefined);
  } else {
    assert.ok(!['duplicate_conflict', 'volatile_duplicate_conflict'].includes(metadata.reason));
    assert.equal(witness, undefined);
    if (metadata.status === 'finished') assert.ok(segmentCount > 0);
  }
}
function scan(directory, stack = new Set(), boundary = null) {
  assert.ok(!stack.has(directory), 'cyclic predecessor'); stack.add(directory);
  const names = readdirSync(directory).filter(name => name.endsWith('.mec4')).sort();
  assert.ok(names.length > 0 && names.length <= 100001);
  let previous = Buffer.alloc(32), generation = 1n, priorChunk = Buffer.alloc(0), identity;
  let segments = [], frames = new Map(), sequence = 0n, sample = 0n, status, last, emptyRoll = false;
  for (let i = 0; i < names.length; i++) {
    assert.equal(names[i], String(i + 1).padStart(8, '0') + '.mec4');
    if (boundary && i + 1 > Number(boundary.chunk)) break;
    let bytes = readFileSync(join(directory, names[i]));
    if (boundary && i + 1 === Number(boundary.chunk)) bytes = bytes.subarray(0, Number(boundary.end_offset));
    const head = preamble(bytes);
    assert.equal(head.ordinal, i + 1); assert.equal(head.prior, i);
    assert.equal(head.size, BigInt(priorChunk.length)); assert.equal(head.generation, generation - 1n);
    assert.equal(head.chunkHash.toString('hex'), i ? sha(priorChunk) : '0'.repeat(64));
    assert.deepEqual(head.previous, previous);
    let offset = head.end;
    if (offset === bytes.length) { assert.ok(i > 0 && i === names.length - 1); emptyRoll = true; }
    while (offset < bytes.length) {
      assert.equal(status, undefined, 'record after terminal');
      const item = record(bytes, offset), m = item.metadata;
      assert.equal(item.generation, generation); assert.deepEqual(item.previous, previous);
      if (generation === 1n) {
        exactKeys(m, 'schema type stream fence journal_id predecessor');
        assert.equal(m.type, 'identity'); assert.equal(item.payload.length, 0); identity = m;
        const descriptor = {...m.stream}; delete descriptor.descriptor_ref;
        assert.equal(sha(canonical(descriptor)), m.stream.descriptor_ref);
        if (m.predecessor) {
          const pred = m.predecessor; exactKeys(pred, 'fence journal_id chunk end_offset receipt');
          assert.ok(pred.fence !== '.' && pred.fence !== '..' && !/[\/\\\0]/.test(pred.fence));
          const inherited = scan(join(dirname(directory), pred.fence), stack, pred);
          assert.deepEqual(inherited.receipt, pred.receipt);
          assert.ok(!['finished', 'failed'].includes(inherited.status));
          ({segments, frames, sequence, sample} = inherited);
        }
      } else if (m.type === 'group') {
        exactKeys(m, 'schema type first_sample end_sample first_sequence next_sequence descriptor_ref config_epoch payload_bytes payload_sha256 frames');
        assert.equal(m.descriptor_ref, identity.stream.descriptor_ref);
        assert.equal(uint(m.payload_bytes), BigInt(item.payload.length)); assert.equal(sha(item.payload), m.payload_sha256);
        assert.equal(uint(m.first_sample), sample); assert.equal(uint(m.first_sequence), sequence);
        assert.ok(m.frames.length > 0 && m.frames.length <= 64);
        let consumed = 0;
        for (const f of m.frames) {
          exactKeys(f, 'sequence first_sample sample_count payload_sha256 fingerprint');
          assert.equal(uint(f.sequence), sequence); assert.equal(uint(f.first_sample), sample);
          const width = {s16le:2, s24le:3, s32le:4}[identity.stream.encoding] * identity.stream.channels.length;
          const size = Number(uint(f.sample_count)) * width;
          assert.equal(sha(item.payload.subarray(consumed, consumed + size)), f.payload_sha256);
          const fields = {descriptor_ref:m.descriptor_ref, stream_id:identity.stream.stream_id,
            source_epoch:identity.stream.source_epoch, config_epoch:m.config_epoch, sequence:f.sequence,
            first_sample:f.first_sample, sample_count:f.sample_count, payload_sha256:f.payload_sha256};
          assert.equal(domainHash('medex.frame.v1', Buffer.from(canonical(fields))), f.fingerprint);
          frames.set(f.sequence, f.fingerprint); sequence++; sample += uint(f.sample_count); consumed += size;
        }
        assert.equal(consumed, item.payload.length); assert.equal(uint(m.next_sequence), sequence); assert.equal(uint(m.end_sample), sample);
        segments.push({fence:identity.fence, chunk:String(i + 1), record_offset:String(offset),
          payload_offset:String(item.payloadOffset), byte_size:m.payload_bytes, sha256:m.payload_sha256,
          first_sample:m.first_sample, end_sample:m.end_sample, first_sequence:m.first_sequence,
          next_sequence:m.next_sequence, descriptor_ref:m.descriptor_ref, config_epoch:m.config_epoch});
      } else if (m.type === 'gap') {
        exactKeys(m, 'schema type gap'); assert.equal(item.payload.length, 0);
        assert.equal(uint(m.gap.first_sequence), sequence); assert.equal(uint(m.gap.span.first_sample), sample);
        sequence = uint(m.gap.next_sequence); sample = uint(m.gap.span.end_sample);
      } else if (m.type === 'terminal') {
        assert.equal(item.payload.length, 0); terminal(m, frames, segments.length); status = m.status;
      } else assert.fail('unknown current record');
      assert.deepEqual(head.metadata, {fence:identity.fence, journal_id:identity.journal_id, stream_id:identity.stream.stream_id});
      previous = item.digest; generation++; offset = item.end; last = {chunk:i + 1, end_offset:offset};
    }
    assert.equal(offset, bytes.length); priorChunk = bytes;
  }
  stack.delete(directory);
  assert.ok(identity);
  const receipt = {stream_id:identity.stream.stream_id, source_epoch:identity.stream.source_epoch,
    descriptor_ref:identity.stream.descriptor_ref, fence:identity.fence, journal_id:identity.journal_id,
    journal_generation:String(generation - 1n), journal_digest:previous.toString('hex'),
    durable_sequence:String(sequence), durable_sample:String(sample)};
  for (const file of readdirSync(directory).filter(name => name.endsWith('.index.mej1'))) {
    const raw = readFileSync(join(directory, file)), index = JSON.parse(raw);
    assert.equal(file, sha(raw) + '.index.mej1'); assert.equal(index.schema_version, '4');
    assert.deepEqual(index.segments, segments); assert.equal(index.journal_digest, receipt.journal_digest);
    assert.equal(index.journal_generation, receipt.journal_generation); assert.equal(index.fence, receipt.fence);
    assert.equal(index.journal_id, receipt.journal_id); assert.equal(index.terminal, status);
    assert.equal(index.next_sample, receipt.durable_sample); assert.equal(index.next_sequence, receipt.durable_sequence);
  }
  return {receipt, segments, frames, sequence, sample, status, last, emptyRoll};
}
test('worked two-frame MEC4 vector has exact checksums and noncircular offsets', () => {
  const bytes = read('worked-group-v4.mec4'), expected = JSON.parse(read('worked-group-v4.json'));
  const value = record(bytes, 0, 1024);
  assert.equal(bytes.length, 912); assert.equal(value.metaLength, 780); assert.equal(value.payloadOffset, 1888);
  assert.equal(value.digest.toString('hex'), '795594ff41d778ff5c7809a622ad1e90691489ea623f908ddccd22852aed83e1');
  assert.equal(bytes.subarray(52, 84).toString('hex'), 'ea0506aafe2bca482e0bccd409fb3f9a104886fd7fe68c96aeff8bb223ea167e');
  assert.deepEqual(value.metadata, expected.metadata); assert.equal(value.metadata.record_offset, undefined);
  assert.equal(value.metadata.payload_offset, undefined); assert.equal(expected.segment.payload_offset, '1888');
  for (const [i, f] of value.metadata.frames.entries()) {
    const fields = {descriptor_ref:value.metadata.descriptor_ref, stream_id:'audio', source_epoch:'1',
      config_epoch:'1', sequence:f.sequence, first_sample:f.first_sample, sample_count:f.sample_count,
      payload_sha256:f.payload_sha256};
    assert.equal(domainHash('medex.frame.v1', Buffer.from(canonical(fields))), f.fingerprint);
    assert.equal(sha(value.payload.subarray(i * 8, i * 8 + 8)), f.payload_sha256);
  }
});
test('complete chunks authenticate descriptors, generations, samples and index ranges', () => {
  const value = scan(join(root, 'golden/terminal-v4'));
  assert.deepEqual(value.receipt, vectors.expected.receipt); assert.equal(value.status, 'finished');
  assert.equal(value.segments.length, 1);
});
test('roll preamble binds previous complete chunk and consumes zero generations', () => {
  const value = scan(join(root, 'golden/rollover-v4'));
  assert.equal(value.receipt.journal_generation, '4'); assert.equal(value.last.chunk, 2);
  assert.equal(value.receipt.durable_sample, '2');
});
test('empty synced rollover preserves receipt at prior chunk boundary', () => {
  const value = scan(join(root, 'golden/empty-roll-v4'));
  assert.deepEqual(value.receipt, vectors.expected.empty_roll_receipt);
  assert.equal(value.last.chunk, 1); assert.equal(value.emptyRoll, true);
});
test('successor references actual predecessor without historical file clones', () => {
  const value = scan(join(root, 'golden/successor-v4/f_next'));
  assert.deepEqual(value.receipt, vectors.expected.successor_receipt);
  assert.equal(value.segments.length, 2); assert.equal(value.segments[0].fence, 'f_prior');
  assert.equal(value.segments[1].fence, 'f_next');
});
test('durable conflict retains exact committed fingerprint witness', () => {
  const value = scan(join(root, 'golden/conflict-v4'));
  assert.deepEqual(value.receipt, vectors.expected.conflict_receipt); assert.equal(value.status, 'failed');
});
test('shared negative header, payload, length, preamble and terminal vectors fail', () => {
  for (const value of vectors.negative_vectors) {
    assert.throws(() => {
      if (value.kind === 'artifact') scan(join(root, 'golden', value.path));
      else if (value.kind === 'record') record(read(value.path));
      else preamble(read(value.path));
    }, undefined, value.path);
  }
});
