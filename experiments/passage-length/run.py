"""Evaluate transcript and summary chunkings with Granite 97M, BM25 and RRF fusion.

Inputs and every per-query output stay in the private output directory; the
printed report contains aggregate numbers only.
"""

import argparse
import importlib.metadata
import json
import statistics
from collections import defaultdict
from pathlib import Path

import numpy as np
from chunking import DOCUMENT_CONFIGS, TRANSCRIPT_CONFIGS, Stream, document_text, document_whole, trim
from retrieval import BM25, Encoder, clustered_bootstrap, evaluate, fuse, rank

PASSAGE_SECONDS = 0.0101  # Warm Core ML passage512 prediction, experiments/search-index-scale
VECTOR_BYTES = 384 * 4 + 384  # FP32 and INT8 copies per window


def transcript_passages(streams, config, encoder):
    passages = []
    for stream in streams:
        for cs, ce in TRANSCRIPT_CONFIGS[config](stream):
            for a, b in encoder.split(stream.text, cs, ce):
                a, b = trim(stream.text, a, b)
                if b > a:
                    passages.append({"stream": stream.id, "meeting": stream.scenario, "kind": "transcript",
                                     "text": stream.text[a:b], "start": stream.time_at(a),
                                     "end": stream.time_at(b, right=True)})
    return passages


def document_passages(documents, config, encoder):
    passages = []
    for meeting, document in documents.items():
        if document["title"].strip():
            passages.append({"stream": None, "meeting": meeting, "kind": "title", "text": document["title"], "start": None})
        for kind, builder in [("notes", document_whole), ("summary", DOCUMENT_CONFIGS[config])]:
            text, spans = document_text(document[kind])
            for cs, ce in builder(text, spans) if spans else []:
                for a, b in encoder.split(text, cs, ce):
                    a, b = trim(text, a, b)
                    if b > a:
                        passages.append({"stream": None, "meeting": meeting, "kind": kind, "text": text[a:b], "start": None})
    return passages


def size_stats(passages, encoder):
    lengths = [len(p["text"]) for p in passages]
    token_counts = [encoder.count(p["text"]) for p in passages]
    return {"passages": len(passages), "mean_chars": statistics.mean(lengths), "median_chars": statistics.median(lengths),
            "mean_tokens": statistics.mean(token_counts), "total_tokens": sum(token_counts),
            "app_index_seconds": len(passages) * PASSAGE_SECONDS, "vector_mb": len(passages) * VECTOR_BYTES / 1e6}


def run(name, passages, queries, query_vectors, encoder, per_query):
    vectors = encoder.embed([p["text"] for p in passages])
    dense_all = query_vectors @ vectors.T
    bm25 = BM25([p["text"] for p in passages])
    results, document_hits = defaultdict(list), defaultdict(list)
    for query, dense in zip(queries, dense_all):
        lexical = bm25.scores(query["text"])
        for method, ranking in [("dense", rank(dense)), ("bm25", rank(lexical, positive_only=True)),
                                ("hybrid", fuse(dense, lexical))]:
            metrics = evaluate(query, ranking, passages)
            results[method].append(metrics)
            top = ranking[:10]
            document_hits[method].extend(passages[i]["kind"] != "transcript" for i in top)
            per_query.write(json.dumps({"config": name, "method": method, "query": query["id"], "metrics": metrics,
                                        "top_kinds": [passages[i]["kind"] for i in top],
                                        "top_chars": [len(passages[i]["text"]) for i in top]}) + "\n")
    return results, {m: float(np.mean(v)) for m, v in document_hits.items()}


def aggregate(results, queries, subset=None):
    table = {}
    for method, rows in results.items():
        chosen = [r for r, q in zip(rows, queries) if subset is None or subset(q)]
        table[method] = {level: {metric: float(np.mean([r[level][metric] for r in chosen if level in r]))
                                 for metric in chosen[0][level]}
                         for level in ["meeting", "passage", "graded"] if any(level in r for r in chosen)}
    return table


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="private output of build.py")
    parser.add_argument("output", type=Path, help="private output directory")
    parser.add_argument("--part", choices=["transcript", "full"], default="transcript")
    parser.add_argument("--transcripts", default="app,sent-500,sent-250,time-20",
                        help="transcript chunkings combined with summaries in --part full")
    args = parser.parse_args()
    source = json.loads(args.source.read_text())
    args.output.mkdir(parents=True, exist_ok=True)
    streams = [Stream(s["id"], s["scenario"], s["text"], [tuple(x) for x in s["segments"]]) for s in source["streams"]]
    meeting_of = {s.id: s.scenario for s in streams}
    queries = source["queries"]
    for query in queries:
        for label in query["positives"] + query["graded"]:
            label["meeting"] = meeting_of[label["stream"]]
    encoder = Encoder(args.output / "embedding-cache.npz")
    query_vectors = encoder.embed([q["text"] for q in queries])

    if args.part == "transcript":
        configs = {name: lambda name=name: transcript_passages(streams, name, encoder) for name in TRANSCRIPT_CONFIGS}
    else:
        configs = {}
        for transcript in args.transcripts.split(","):
            configs[f"{transcript}+none"] = lambda t=transcript: transcript_passages(streams, t, encoder)
            for document in DOCUMENT_CONFIGS:
                configs[f"{transcript}+{document}"] = (
                    lambda t=transcript, d=document: transcript_passages(streams, t, encoder)
                    + document_passages(source["documents"], d, encoder))

    report = {"model": "granite-embedding-97m-multilingual-r2", "device": encoder.device,
              "versions": {p: importlib.metadata.version(p) for p in ["torch", "transformers", "numpy", "scipy"]},
              "queries": len(queries), "configs": {}}
    all_results = {}
    with (args.output / f"per-query-{args.part}.private.jsonl").open("w") as per_query:
        for name, build in configs.items():
            passages = build()
            results, shares = run(name, passages, queries, query_vectors, encoder, per_query)
            all_results[name] = results
            stats = size_stats(passages, encoder)
            stats["kinds"] = {k: sum(p["kind"] == k for p in passages) for k in {p["kind"] for p in passages}}
            report["configs"][name] = {
                "size": stats, "all": aggregate(results, queries), "summary_share": shares,
                "en": aggregate(results, queries, lambda q: q["language"] == "en"),
                "zh": aggregate(results, queries, lambda q: q["language"] != "en"),
            }
            print(name, stats["passages"], {m: round(report["configs"][name]["all"][m]["meeting"]["mrr@10"], 3)
                                            for m in results}, flush=True)

    # Paired differences against the current app chunking, clustered by meeting.
    baseline = "app" if args.part == "transcript" else None
    clusters = [q["scenario"] for q in queries]
    for name, results in all_results.items():
        base = baseline or name.split("+")[0] + "+whole"
        if base not in all_results or base == name:
            continue
        report["configs"][name]["vs_baseline"] = {"baseline": base}
        for method in results:
            for level, metric in [("meeting", "mrr@10"), ("meeting", "hit@1"), ("passage", "recall@10"),
                                  ("passage", "mrr@10"), ("graded", "ndcg@10")]:
                pairs = [(r[level][metric], b[level][metric]) for r, b in zip(results[method], all_results[base][method])
                         if level in r]
                if len(pairs) != len(queries):
                    continue
                mean, low, high = clustered_bootstrap([a - b for a, b in pairs], clusters)
                report["configs"][name]["vs_baseline"][f"{method}:{level}:{metric}"] = [mean, low, high]
    report["embedding"] = {"seconds": encoder.seconds, "encoded_new": encoder.encoded}
    (args.output / f"metrics-{args.part}.json").write_text(json.dumps(report, indent=1))


if __name__ == "__main__":
    main()
