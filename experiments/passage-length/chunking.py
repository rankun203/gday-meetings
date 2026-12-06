"""Passage builders for the passage-length experiment.

Every builder returns character spans over one stream's text, so relevance
labels can be mapped to any chunking by time or character overlap.
"""

import re
from dataclasses import dataclass, field

HAN = "㐀-鿿豈-﫿"
# Sentence ends: CJK and Latin terminal punctuation. Chinese ASR output often
# has no punctuation; segment boundaries then remain the only sentence breaks.
SENTENCE_END = re.compile(r"[。！？!?；;…]+[”\"')]*|(?<=[A-Za-z0-9)\"'])\.(?=\s|$)")


@dataclass
class Stream:
    """One timed transcript (a meeting or an excerpt) joined like the app joins segments."""

    id: str
    scenario: str
    text: str = ""
    segments: list = field(default_factory=list)  # (char_start, char_end, start_s, end_s)

    @classmethod
    def from_segments(cls, id, scenario, rows):
        stream = cls(id, scenario)
        parts, offset = [], 0
        for row in sorted(rows, key=lambda r: r["start"]):
            text = row["text"]
            if not text:
                continue
            if parts:
                parts.append(" ")
                offset += 1
            stream.segments.append((offset, offset + len(text), float(row["start"]), float(row["end"])))
            parts.append(text)
            offset += len(text)
        stream.text = "".join(parts)
        return stream

    def time_at(self, offset, right=False):
        """Linear time inside the segment that holds the character offset."""
        for cs, ce, s, e in self.segments:
            if (cs <= offset < ce) or (right and cs < offset <= ce):
                return s + (e - s) * (offset - cs) / max(ce - cs, 1)
            if offset < cs:
                return s
        return self.segments[-1][3] if self.segments else 0.0


def trim(text, cs, ce):
    while cs < ce and text[cs].isspace():
        cs += 1
    while ce > cs and text[ce - 1].isspace():
        ce -= 1
    return cs, ce


def hard_split(text, cs, ce, limit):
    """Split a span into pieces of at most `limit` characters, preferring whitespace for Latin text."""
    pieces = []
    while ce - cs > limit:
        cut = cs + limit
        space = text.rfind(" ", cs + int(limit * 0.7), cut + 1)
        if space > cs and not re.match(f"[{HAN}]", text[cut - 1]):
            cut = space
        pieces.append(trim(text, cs, cut))
        cs = cut
    pieces.append(trim(text, cs, ce))
    return [p for p in pieces if p[1] > p[0]]


def segment_units(stream):
    return [(cs, ce) for cs, ce, _, _ in stream.segments]


def sentence_units(stream):
    units = []
    for cs, ce, _, _ in stream.segments:
        start = cs
        for match in SENTENCE_END.finditer(stream.text, cs, ce):
            if match.end() - start > 1:
                units.append(trim(stream.text, start, match.end()))
                start = match.end()
        if ce > start:
            units.append(trim(stream.text, start, ce))
    return [u for u in units if u[1] > u[0]]


def pack(stream, units, max_chars=None, max_seconds=None, gap=5.0, overlap=0.0):
    """Greedy packing with the app's rule shape: close before a unit that would
    exceed the span, gap or character cap. `overlap` carries trailing units up to
    that fraction of `max_chars` into the next passage."""
    text, chunks, current = stream.text, [], []

    def length(units):
        return sum(ce - cs for cs, ce in units)

    for unit in units:
        if current:
            first, last = current[0], current[-1]
            span = stream.time_at(unit[1], right=True) - stream.time_at(first[0])
            silence = stream.time_at(unit[0]) - stream.time_at(last[1], right=True)
            if ((max_seconds and span > max_seconds) or silence > gap
                    or (max_chars and length(current) + unit[1] - unit[0] > max_chars)):
                chunks.append((current[0][0], current[-1][1]))
                carry = []
                if overlap and max_chars and silence <= gap:
                    for previous in reversed(current[1:]):
                        if length(carry) + previous[1] - previous[0] > overlap * max_chars:
                            break
                        carry.insert(0, previous)
                current = carry
        current.append(unit)
    if current:
        chunks.append((current[0][0], current[-1][1]))
    return [trim(text, cs, ce) for cs, ce in chunks]


def app_windows(stream, max_chars=1000):
    """The app's rule: whole segments, split at >30 s span, >5 s gap or >1000 characters."""
    return pack(stream, segment_units(stream), max_chars=max_chars, max_seconds=30, gap=5)


def sentence_windows(stream, max_chars, overlap=0.0):
    units = [p for u in sentence_units(stream) for p in hard_split(stream.text, *u, max_chars)]
    return pack(stream, units, max_chars=max_chars, gap=5, overlap=overlap)


def time_windows(stream, seconds):
    units = []
    for cs, ce in sentence_units(stream):
        duration = stream.time_at(ce, right=True) - stream.time_at(cs)
        parts = max(1, int(duration // seconds) + (duration % seconds > 0))
        units.extend(hard_split(stream.text, cs, ce, max(1, -(-(ce - cs) // parts))))
    return pack(stream, units, max_seconds=seconds, gap=5)


def fixed_windows(stream, size, stride=None):
    """Naive character windows over the whole stream, ignoring segment and sentence boundaries."""
    stride = stride or size
    text, spans, cs = stream.text, [], 0
    while cs < len(text):
        ce = min(cs + size, len(text))
        if ce < len(text) and not re.match(f"[{HAN}]", text[ce - 1]):
            space = text.rfind(" ", cs + int(size * 0.85), ce + 1)
            ce = space if space > cs else ce
        spans.append(trim(text, cs, ce))
        if ce >= len(text):
            break
        cs = cs + stride if stride < size else ce
    return [s for s in spans if s[1] > s[0]]


TRANSCRIPT_CONFIGS = {
    "app": lambda s: app_windows(s),
    "app-cap500": lambda s: app_windows(s, 500),
    "app-cap250": lambda s: app_windows(s, 250),
    "sent-1000": lambda s: sentence_windows(s, 1000),
    "sent-500": lambda s: sentence_windows(s, 500),
    "sent-250": lambda s: sentence_windows(s, 250),
    "sent-500-ov": lambda s: sentence_windows(s, 500, overlap=0.25),
    "sent-250-ov": lambda s: sentence_windows(s, 250, overlap=0.25),
    "fixed-1000": lambda s: fixed_windows(s, 1000),
    "fixed-500": lambda s: fixed_windows(s, 500),
    "fixed-250": lambda s: fixed_windows(s, 250),
    "fixed-500-ov50": lambda s: fixed_windows(s, 500, 250),
    "fixed-250-ov50": lambda s: fixed_windows(s, 250, 125),
    "time-30": lambda s: time_windows(s, 30),
    "time-20": lambda s: time_windows(s, 20),
    "time-10": lambda s: time_windows(s, 10),
}


# Notes and summaries -------------------------------------------------------

def markdown_blocks(markdown):
    """Approximate NotesReadingDocument.searchableText: one plain line per block,
    remembering which lines are headings."""
    blocks = []
    for raw in markdown.splitlines():
        line = raw.strip()
        if not line or re.fullmatch(r"[-*_]{3,}", line):
            continue
        heading = bool(re.match(r"#{1,6}\s", line))
        line = re.sub(r"^#{1,6}\s+|^>\s*|^[-*+]\s+(\[[ xX]\]\s+)?|^\d+[.)]\s+", "", line)
        line = re.sub(r"!?\[([^\]]*)\]\([^)]*\)", r"\1", line)
        line = re.sub(r"(\*\*|__|\*|`)", "", line)
        if line:
            blocks.append((line, heading))
    return blocks


def document_text(markdown):
    """Plain text plus each block's character span, joined with newlines like the app."""
    lines, spans, offset = [], [], 0
    for line, heading in markdown_blocks(markdown):
        spans.append((offset, offset + len(line), heading))
        lines.append(line)
        offset += len(line) + 1
    return "\n".join(lines), spans


def document_whole(text, spans):
    return [(0, len(text))] if text.strip() else []


def document_sections(text, spans):
    """One passage per heading section; the heading stays with its body."""
    sections, start = [], None
    for cs, ce, heading in spans:
        if heading and start is not None:
            sections.append((start, previous_end))
            start = None
        if start is None:
            start = cs
        previous_end = ce
    if start is not None:
        sections.append((start, previous_end))
    return sections


def document_packed(text, spans, max_chars):
    """Pack blocks up to `max_chars` without crossing headings; a heading opens a new passage."""
    chunks, current = [], []
    for cs, ce, heading in spans:
        units = hard_split(text, cs, ce, max_chars)
        for index, unit in enumerate(units):
            size = sum(b - a for a, b in current)
            if current and ((heading and index == 0) or size + unit[1] - unit[0] > max_chars):
                chunks.append((current[0][0], current[-1][1]))
                current = []
            current.append(unit)
    if current:
        chunks.append((current[0][0], current[-1][1]))
    return chunks


def document_blocks(text, spans):
    """One passage per paragraph or list item, with each heading attached to its first block."""
    chunks, pending = [], None
    for cs, ce, heading in spans:
        if heading:
            pending = cs if pending is None else pending
            continue
        chunks.append((pending if pending is not None else cs, ce))
        pending = None
    if pending is not None:
        chunks.append((pending, spans[-1][1]))
    return chunks


DOCUMENT_CONFIGS = {
    "whole": document_whole,
    "sections": document_sections,
    "packed-500": lambda t, s: document_packed(t, s, 500),
    "packed-250": lambda t, s: document_packed(t, s, 250),
    "blocks": document_blocks,
}
