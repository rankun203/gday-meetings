"""Synthetic checks for the passage builders and metrics."""

import unittest

from chunking import (Stream, app_windows, document_blocks, document_packed, document_sections, document_text,
                      fixed_windows, sentence_windows, time_windows)
from retrieval import fuse, overlaps, ranked_metrics

import numpy as np


def stream(rows):
    return Stream.from_segments("s", "m", [{"text": t, "start": a, "end": b} for t, a, b in rows])


class ChunkingTests(unittest.TestCase):
    def test_app_rule_splits_on_span_gap_and_length(self):
        s = stream([("one.", 0, 10), ("two.", 10, 20), ("three.", 20, 31), ("four.", 40, 45), ("x" * 994, 45, 50), ("yy", 50, 51)])
        texts = [s.text[a:b] for a, b in app_windows(s)]
        # "three." would make the span 31 s; "four." follows a 9 s gap; "yy" passes 1,000 characters.
        self.assertEqual(texts, ["one. two.", "three.", "four. " + "x" * 994, "yy"])

    def test_sentence_windows_respect_cap_and_cover_text(self):
        s = stream([("Alpha beta. Gamma delta. Epsilon zeta.", 0, 9), ("Eta theta.", 9, 12)])
        spans = sentence_windows(s, 25)
        self.assertTrue(all(b - a <= 25 for a, b in spans))
        self.assertEqual(" ".join(s.text[a:b] for a, b in spans), s.text)

    def test_overlap_repeats_trailing_sentences(self):
        s = stream([("A1. B2. C3. D4. E5. F6.", 0, 12)])
        spans = sentence_windows(s, 12, overlap=0.5)
        self.assertGreater(sum(b - a for a, b in spans), len(s.text))

    def test_time_windows_split_long_segment_by_duration(self):
        s = stream([("字" * 300, 0, 30)])
        spans = time_windows(s, 10)
        self.assertEqual(len(spans), 3)
        self.assertAlmostEqual(s.time_at(spans[1][0]), 10, places=5)

    def test_fixed_windows_with_stride(self):
        s = stream([("字" * 100, 0, 10)])
        self.assertEqual(len(fixed_windows(s, 50)), 2)
        self.assertEqual(len(fixed_windows(s, 50, 25)), 3)

    def test_document_sections_keep_heading_with_body(self):
        text, spans = document_text("## Plan\n- Ship it.\n\n## Risks\nLate vendor.\nMore detail.")
        sections = [text[a:b] for a, b in document_sections(text, spans)]
        self.assertEqual(sections, ["Plan\nShip it.", "Risks\nLate vendor.\nMore detail."])
        self.assertEqual([text[a:b] for a, b in document_blocks(text, spans)],
                         ["Plan\nShip it.", "Risks\nLate vendor.", "More detail."])
        self.assertEqual(len(document_packed(text, spans, 500)), 2)


class MetricTests(unittest.TestCase):
    def test_unit_counts_once(self):
        metrics = ranked_metrics([[(0, 1)], [(0, 1)], [], [(1, 1)]], {0: 1, 1: 1})
        self.assertEqual(metrics["mrr@10"], 1.0)
        self.assertEqual(metrics["recall@5"], 1.0)
        self.assertLess(metrics["ndcg@10"], 1.0)

    def test_overlap_rule(self):
        label = {"stream": "s", "start": 10, "end": 30}
        self.assertTrue(overlaps({"stream": "s", "start": 12, "end": 18}, label))
        self.assertTrue(overlaps({"stream": "s", "start": 0, "end": 60}, label))
        self.assertFalse(overlaps({"stream": "s", "start": 25, "end": 45}, label))

    def test_fusion_prefers_agreement(self):
        dense = np.array([0.9, 0.8, 0.1])
        lexical = np.array([0.0, 5.0, 1.0])
        self.assertEqual(fuse(dense, lexical)[0], 1)


if __name__ == "__main__":
    unittest.main()
