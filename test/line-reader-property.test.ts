/**
 * The one property pinned here: a byte stream fed to `LineReader` in any chunking gives the same
 * lines and the same drops, and the line bound is counted in UTF-8 bytes. The bound half is the
 * regression from `3a3434c`, where the bound counted UTF-16 code units and a wide-character line
 * ran three times past it on the wire before shedding.
 *
 * No property library is installed in this repo, so generation is a seeded PRNG in this file.
 * A fixed seed keeps a failure reproducible.
 */

import assert from 'node:assert/strict';
import test from 'node:test';

import { LineReader, MAX_IPC_LINE_BYTES } from '../companion/ipc.ts';

/** A small deterministic PRNG. The seed is fixed so a failing case can be replayed. */
function mulberry32(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let value = state;
    value = Math.imul(value ^ (value >>> 15), value | 1);
    value ^= value + Math.imul(value ^ (value >>> 7), value | 61);
    return ((value ^ (value >>> 14)) >>> 0) / 4294967296;
  };
}

function readAll(chunks: readonly string[]): { lines: string[]; drops: number[] } {
  const lines: string[] = [];
  const drops: number[] = [];
  const reader = new LineReader(
    (line) => lines.push(line),
    (bytes) => drops.push(bytes),
  );
  for (const chunk of chunks) {
    reader.push(chunk);
  }
  return { lines, drops };
}

/** Split at code point boundaries, the way a UTF-8 decoder hands text on. */
function chunkAtPoints(stream: string, cuts: readonly number[]): string[] {
  const points = [...stream];
  const chunks: string[] = [];
  let from = 0;
  for (const cut of cuts) {
    chunks.push(points.slice(from, cut).join(''));
    from = cut;
  }
  chunks.push(points.slice(from).join(''));
  return chunks;
}

/** Split every `size` code units. Only used on the wide line below, whose characters are one unit each. */
function chunkByUnits(stream: string, size: number): string[] {
  const chunks: string[] = [];
  for (let from = 0; from < stream.length; from += size) {
    chunks.push(stream.slice(from, from + size));
  }
  return chunks;
}

test('LineReader gives the same lines and drops for any chunking, with the bound in UTF-8 bytes', () => {
  const random = mulberry32(0x5eed);
  const tokens = ['a', '€', '漢', '😀', ' ', '\t', '{}', '"x"'];

  // Small streams, many generated shapes and chunkings. Expected lines are the generated lines
  // with blank and whitespace-only ones removed, as the reader drops those.
  for (let iteration = 0; iteration < 256; iteration += 1) {
    const lineCount = Math.floor(random() * 7);
    const generated: string[] = [];
    for (let index = 0; index < lineCount; index += 1) {
      const tokenCount = Math.floor(random() * 25);
      let line = '';
      for (let token = 0; token < tokenCount; token += 1) {
        line += tokens[Math.floor(random() * tokens.length)];
      }
      generated.push(line);
    }
    // A tail with no newline is still pending at the end of every chunking and never arrives.
    const stream = `${generated.join('\n')}${lineCount > 0 ? '\n' : ''}partial€`;
    const expected = generated.filter((line) => line.trim() !== '');
    const points = [...stream].length;
    const cutCount = Math.floor(random() * 8);
    const cuts = Array.from({ length: cutCount }, () => Math.floor(random() * (points + 1))).sort(
      (left, right) => left - right,
    );
    const chunkings: readonly (readonly string[])[] = [
      [stream],
      [...stream],
      chunkAtPoints(stream, cuts),
    ];
    for (const chunks of chunkings) {
      const { lines, drops } = readAll(chunks);
      assert.deepEqual(lines, expected, `iteration ${iteration} stream ${JSON.stringify(stream)}`);
      assert.deepEqual(drops, [], `iteration ${iteration} dropped a line under the bound`);
    }
  }

  // The bound, from both sides. `€` is three UTF-8 bytes and one code unit, so a line of
  // `floor(MAX / 3) + 1` of them is one byte past the bound on the wire and a third of it in
  // code units. Under a unit-counted bound it is delivered whole instead of shed.
  const overUnits = Math.floor(MAX_IPC_LINE_BYTES / 3) + 1;
  const overLine = '€'.repeat(overUnits);
  assert.ok(Buffer.byteLength(overLine, 'utf8') > MAX_IPC_LINE_BYTES, 'the wide line is over in bytes');
  assert.ok(overLine.length <= MAX_IPC_LINE_BYTES, 'the wide line is under in code units');
  const overStream = `${overLine}\n{"type":"leave"}\n`;
  const overChunkings: readonly (readonly string[])[] = [
    [overStream],
    chunkByUnits(overStream, 1024 * 1024),
    chunkByUnits(overStream, 64 * 1024),
  ];
  for (const chunks of overChunkings) {
    const { lines, drops } = readAll(chunks);
    assert.deepEqual(lines, ['{"type":"leave"}'], 'the wide line past the byte bound was shed, not delivered');
    assert.equal(drops.length, 1, 'the wide line was said once');
    assert.ok((drops[0] as number) > MAX_IPC_LINE_BYTES, 'and said in bytes past the bound');
  }

  // Just under the bound in bytes arrives whole in every chunking, and the line after it too.
  const underLine = '€'.repeat(Math.floor(MAX_IPC_LINE_BYTES / 3));
  const underStream = `${underLine}\n{"type":"leave"}\n`;
  for (const chunks of [[underStream], chunkByUnits(underStream, 1024 * 1024)] as const) {
    const { lines, drops } = readAll(chunks);
    assert.deepEqual(lines, [underLine, '{"type":"leave"}'], 'the wide line under the byte bound arrived whole');
    assert.deepEqual(drops, [], 'nothing under the bound was shed');
  }
});
