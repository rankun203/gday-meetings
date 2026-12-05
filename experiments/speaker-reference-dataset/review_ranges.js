/* Range edits preserve intervals outside the selection and flag cropped speech. */
(function (root) {
  'use strict';
  const kinds = new Set(['speech', 'non_speech', 'unclear']);

  function time(value) {
    if (typeof value !== 'number' || !Number.isFinite(value) || value < 0) {
      throw new Error('Range times must be finite nonnegative numbers.');
    }
    return value;
  }

  function normalized(segment) {
    if (!segment || typeof segment !== 'object' || Array.isArray(segment)) {
      throw new Error('Each segment must be an object.');
    }
    const start = time(segment.start), end = time(segment.end);
    if (end <= start) throw new Error('Each segment needs a positive duration.');
    const kind = segment.kind === undefined ? 'speech' : segment.kind;
    if (!kinds.has(kind)) throw new Error('Choose speech, non_speech, or unclear.');
    const speaker = segment.speaker === undefined || segment.speaker === null ? '' : segment.speaker;
    const text = segment.text === undefined ? '' : segment.text;
    if (typeof speaker !== 'string' || typeof text !== 'string') {
      throw new Error('Segment speaker and text must be strings.');
    }
    return {...segment, start, end, kind, speaker, text};
  }

  function crop(segment, start, end) {
    const changed = start !== segment.start || end !== segment.end;
    return {...segment, start, end, ...(changed && segment.kind === 'speech' ? {clipped: true} : {})};
  }

  function outside(segment, start, end) {
    if (segment.end <= start || segment.start >= end) return [{...segment}];
    const result = [];
    if (segment.start < start) result.push(crop(segment, segment.start, start));
    if (segment.end > end) result.push(crop(segment, end, segment.end));
    return result;
  }

  function gaps(segments, start, end) {
    const intervals = segments
      .filter(segment => segment.start < end && segment.end > start)
      .map(segment => [Math.max(start, segment.start), Math.min(end, segment.end)])
      .sort((a, b) => a[0] - b[0] || a[1] - b[1]);
    const result = [];
    let cursor = start;
    for (const [left, right] of intervals) {
      if (left > cursor) result.push([cursor, left]);
      cursor = Math.max(cursor, right);
    }
    if (cursor < end) result.push([cursor, end]);
    return result;
  }

  function apply(segments, start, end, action, options = {}) {
    if (!Array.isArray(segments)) throw new Error('Segments must be an array.');
    if (!options || typeof options !== 'object' || Array.isArray(options)) {
      throw new Error('Range options must be an object.');
    }
    start = time(start);
    end = time(end);
    if (start > end) [start, end] = [end, start];
    if (start === end) throw new Error('Select a range with a positive duration.');
    if (!['clear', 'copy', ...kinds].includes(action)) throw new Error('Choose a supported range action.');
    const existing = segments.map(normalized);
    let result;
    if (action === 'copy') {
      if (!Array.isArray(options.segments)) throw new Error('Copy needs source segments.');
      const source = options.segments.map(normalized);
      const mode = options.mode === undefined ? 'replace' : options.mode;
      if (mode !== 'replace' && mode !== 'fill') throw new Error('Choose fill or replace for copying.');
      const windows = mode === 'fill' ? gaps(existing, start, end) : [[start, end]];
      result = mode === 'fill' ? existing : existing.flatMap(segment => outside(segment, start, end));
      for (const [left, right] of windows) {
        for (const segment of source) {
          const from = Math.max(left, segment.start), to = Math.min(right, segment.end);
          if (from < to) result.push(crop(segment, from, to));
        }
      }
    } else {
      result = existing.flatMap(segment => outside(segment, start, end));
      if (action !== 'clear') {
        const added = normalized({start, end, kind: action, speaker: options.speaker ?? '', text: options.text ?? ''});
        if (options.clipped !== undefined) {
          if (typeof options.clipped !== 'boolean') throw new Error('The clipped marker must be true or false.');
          added.clipped = options.clipped;
        }
        result.push(added);
      }
    }
    return result.sort((a, b) => a.start - b.start || a.end - b.end || a.speaker.localeCompare(b.speaker));
  }

  const api = Object.freeze({apply});
  root.ReviewRanges = api;
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
