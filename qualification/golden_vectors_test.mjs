import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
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
  assert.equal(vectors.schema, 'medex.current_golden.v3');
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
test('MEJ1 independently authenticates header, body, hash chain and semantic frame', () => {
  const bytes = read('terminal-v3/stream.mejournal');
  let pos = 0, generation = 1n, previous = Buffer.alloc(32), stream;
  while (pos < bytes.length) {
    const fixed = bytes.subarray(pos, pos + 48), check = bytes.subarray(pos + 48, pos + 80);
    const n = fixed.readUInt32BE(4), body = bytes.subarray(pos + 80, pos + 80 + n);
    const digest = bytes.subarray(pos + 80 + n, pos + 112 + n);
    assert.equal(fixed.toString('ascii', 0, 4), 'MEJ1');
    assert.equal(fixed.readBigUInt64BE(8), generation); assert.deepEqual(fixed.subarray(16), previous);
    assert.equal(sha(Buffer.concat([Buffer.from('medex.header.v1\0'), fixed])), check.toString('hex'));
    assert.equal(sha(Buffer.concat([Buffer.from('medex.journal.v1\0'), fixed, check, body])), digest.toString('hex'));
    const record = JSON.parse(body); assert.equal(canonical(record), body.toString());
    if (record.type === 'identity') { assert.equal(record.schema, 'medex.journal.v3'); stream = record.stream; }
    if (record.type === 'chunk') {
      const frame = record.frames[0];
      const fields = {descriptor_ref:stream.descriptor_ref, stream_id:stream.stream_id, source_epoch:stream.source_epoch,
        sequence:frame.sequence, first_sample:frame.first_sample, sample_count:frame.sample_count,
        config_epoch:record.segment.config_epoch, payload_sha256:frame.payload_sha256};
      assert.equal(sha(Buffer.concat([Buffer.from('medex.frame.v1\0'), Buffer.from(canonical(fields))])), vectors.expected.frame_fingerprint);
    }
    previous = digest; pos += 112 + n; generation += 1n;
  }
  assert.equal(pos, bytes.length); assert.equal(generation - 1n, BigInt(vectors.expected.journal_generation));
  assert.equal(previous.toString('hex'), vectors.expected.receipt.journal_digest);
});
test('odd s24 WAV size includes one zero pad without changing native bytes', () => {
  const b = read('odd-s24.wav');
  assert.equal(b.readUInt32LE(4), b.length - 8); assert.equal(b.readUInt16LE(34), 24);
  assert.equal(b.readUInt32LE(40), 3); assert.equal(b.length, 48); assert.equal(b.at(-1), 0);
  assert.equal(sha(b.subarray(44, 47)), vectors.expected.pcm_sha256);
});
