'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const ranges = require('./review_ranges.js');
const speech = (start, end, speaker = 'Speaker 1') => ({start, end, speaker, text: 'Example speech.', kind: 'speech'});

test('clear splits speech and requires review for both text fragments', () => {
  const result = ranges.apply([speech(0, 10)], 3, 7, 'clear');
  assert.deepEqual(result.map(s => [s.start, s.end, s.clipped]), [[0, 3, true], [7, 10, true]]);
  assert.equal(result[0].text, 'Example speech.');
});

test('reverse drag has the same result and touching intervals stay unchanged', () => {
  const source = [speech(0, 3), speech(3, 10), speech(10, 12)];
  assert.deepEqual(ranges.apply(source, 7, 3, 'clear'), ranges.apply(source, 3, 7, 'clear'));
  const result = ranges.apply(source, 3, 7, 'clear');
  assert.equal(result[0].clipped, undefined);
  assert.equal(result[2].clipped, undefined);
});

test('add replaces the selected range while retaining concurrent outside speech', () => {
  const result = ranges.apply([speech(0, 10), speech(2, 8, 'Speaker 2')], 4, 6, 'non_speech');
  assert.deepEqual(result.map(s => [s.start, s.end, s.kind]), [[0, 4, 'speech'], [2, 4, 'speech'], [4, 6, 'non_speech'], [6, 8, 'speech'], [6, 10, 'speech']]);
  assert.equal(result.filter(s => s.kind === 'speech').every(s => s.clipped), true);
});

test('speech and unclear additions accept draft text and identity', () => {
  assert.deepEqual(ranges.apply([], 1, 2, 'speech', {speaker: 'Speaker 3', text: 'Hello.'}), [{start: 1, end: 2, kind: 'speech', speaker: 'Speaker 3', text: 'Hello.'}]);
  assert.equal(ranges.apply([], 1, 2, 'unclear')[0].kind, 'unclear');
});

test('copy replace clips source and keeps overlapping source voices', () => {
  const result = ranges.apply([speech(0, 20)], 4, 10, 'copy', {segments: [speech(2, 7, 'Speaker 2'), speech(6, 12, 'Speaker 3')]});
  assert.deepEqual(result.map(s => [s.start, s.end, s.speaker, s.clipped]), [[0, 4, 'Speaker 1', true], [4, 7, 'Speaker 2', true], [6, 10, 'Speaker 3', true], [10, 20, 'Speaker 1', true]]);
});

test('copy fill uses the existing union, preserving overlapping original voices', () => {
  const existing = [speech(2, 6), speech(4, 8, 'Speaker 2')];
  const result = ranges.apply(existing, 0, 10, 'copy', {mode: 'fill', segments: [speech(0, 10, 'Speaker 3')]});
  assert.deepEqual(result.map(s => [s.start, s.end, s.speaker, s.clipped]), [[0, 2, 'Speaker 3', true], [2, 6, 'Speaker 1', undefined], [4, 8, 'Speaker 2', undefined], [8, 10, 'Speaker 3', true]]);
});

test('copy keeps complete source text unflagged and retains prior clipping markers', () => {
  const result = ranges.apply([], 0, 10, 'copy', {segments: [speech(2, 4), {...speech(5, 7), clipped: true}]});
  assert.equal(result[0].clipped, undefined);
  assert.equal(result[1].clipped, true);
});

test('operations do not mutate arrays or segment objects', () => {
  const original = Object.freeze([Object.freeze(speech(0, 10))]);
  const source = Object.freeze([Object.freeze(speech(0, 10, 'Speaker 2'))]);
  const result = ranges.apply(original, 3, 7, 'copy', Object.freeze({segments: source}));
  result[0].text = 'Edited.';
  assert.equal(original[0].text, 'Example speech.');
  assert.equal(source[0].start, 0);
});

test('reject invalid selections, segments, and copy modes', () => {
  for (const [start, end] of [[NaN, 1], [0, Infinity], [-1, 2], [1, 1], ['0', 1]]) {
    assert.throws(() => ranges.apply([], start, end, 'clear'));
  }
  assert.throws(() => ranges.apply([speech(2, 1)], 0, 4, 'clear'));
  assert.throws(() => ranges.apply([], 0, 4, 'copy', {segments: [], mode: 'unknown'}));
  assert.throws(() => ranges.apply([], 0, 4, 'copy'));
  assert.throws(() => ranges.apply([], 0, 4, 'unknown'));
});
