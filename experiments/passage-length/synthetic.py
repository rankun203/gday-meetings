"""Summary chunking on synthetic summaries, where each query names its evidence sentence."""

import argparse
import json
import statistics
from pathlib import Path

import numpy as np
from chunking import DOCUMENT_CONFIGS, document_text, trim
from retrieval import BM25, Encoder, fuse, rank, ranked_metrics

HERE = Path(__file__).parent


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="output directory (embedding cache and metrics)")
    parser.add_argument("--fixture", type=Path, default=HERE / "synthetic_summaries.json")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    fixture = json.loads(args.fixture.read_text())
    encoder = Encoder(args.output / "embedding-cache.npz")
    documents = {m["id"]: (m, *document_text(m["summary"])) for m in fixture["meetings"]}
    queries = fixture["queries"]
    for query in queries:
        text = documents[query["meeting"]][1]
        start = text.find(query["evidence"])
        assert start >= 0, query["id"]
        query["span"] = (start, start + len(query["evidence"]))
    query_vectors = encoder.embed([q["text"] for q in queries])
    report = {}
    for config, builder in DOCUMENT_CONFIGS.items():
        passages = []
        for meeting, (entry, text, spans) in documents.items():
            passages.append({"meeting": meeting, "kind": "title", "text": entry["title"], "span": None})
            for cs, ce in builder(text, spans):
                for a, b in encoder.split(text, cs, ce):
                    a, b = trim(text, a, b)
                    passages.append({"meeting": meeting, "kind": "summary", "text": text[a:b], "span": (a, b)})
        vectors = encoder.embed([p["text"] for p in passages])
        bm25 = BM25([p["text"] for p in passages])
        rows = {"dense": [], "bm25": [], "hybrid": []}
        hit_chars = {"dense": [], "bm25": [], "hybrid": []}
        for query, vector in zip(queries, query_vectors):
            dense, lexical = vectors @ vector, bm25.scores(query["text"])
            for method, ranking in [("dense", rank(dense)), ("bm25", rank(lexical, positive_only=True)),
                                    ("hybrid", fuse(dense, lexical))]:
                meetings, per_rank, first_hit = [], [], None
                for index in ranking:
                    if passages[index]["meeting"] not in meetings:
                        meetings.append(passages[index]["meeting"])
                for index in ranking[:10]:
                    p = passages[index]
                    a, b = p["span"] or (0, 0)
                    inside = min(b, query["span"][1]) - max(a, query["span"][0])
                    covered = p["meeting"] == query["meeting"] and p["span"] and inside >= 0.5 * (query["span"][1] - query["span"][0])
                    per_rank.append([(0, 1)] if covered else [])
                    if covered and first_hit is None:
                        first_hit = len(p["text"])
                if first_hit is not None:
                    hit_chars[method].append(first_hit)
                rows[method].append({
                    "meeting": ranked_metrics([[(0, 1)] if m == query["meeting"] else [] for m in meetings[:10]], {0: 1}),
                    "passage": ranked_metrics(per_rank, {0: 1}),
                })
        lengths = [len(p["text"]) for p in passages if p["kind"] == "summary"]
        report[config] = {
            "passages": len(passages), "summary_passages": len(lengths), "mean_chars": statistics.mean(lengths),
            "methods": {m: {level: {k: float(np.mean([r[level][k] for r in rs])) for k in rs[0][level]}
                            for level in ["meeting", "passage"]} | {"mean_hit_chars": statistics.mean(hit_chars[m]) if hit_chars[m] else None}
                        for m, rs in rows.items()},
            "by_language": {lang: {m: {level: float(np.mean([r[level]["mrr@10"] for r, q in zip(rs, queries)
                                                            if documents[q["meeting"]][0]["language"] == lang]))
                                       for level in ["meeting", "passage"]} for m, rs in rows.items()}
                            for lang in ["en", "zh-cn"]},
        }
        print(config, len(passages), {m: round(report[config]["methods"][m]["passage"]["mrr@10"], 3) for m in rows})
    (args.output / "metrics-synthetic.json").write_text(json.dumps(report, indent=1, ensure_ascii=False))


if __name__ == "__main__":
    main()
