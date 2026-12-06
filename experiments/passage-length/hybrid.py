"""Keyword (BM25) weighting and coverage against dense-only retrieval, using the app's lexical path.

Terms come from the app's own SearchTermTokenizer (compiled into `termprobe`), and
lookups use an FTS5 table built like SemanticTermIndex: unicode61 over space-joined
terms, an OR of quoted query terms, common-term pruning and bm25() top 200.
Fusion follows SemanticSearchIndex+Search.swift: candidates are the dense top 1,000
plus the lexical matches, each scored 1/(60 + dense rank) + w/(60 + lexical rank).
"""

import argparse
import hashlib
import json
import re
import sqlite3
import subprocess
import unicodedata
from collections import defaultdict
from pathlib import Path

import numpy as np
from chunking import Stream
from retrieval import Encoder, clustered_bootstrap, evaluate
from run import document_passages, transcript_passages

HERE = Path(__file__).parent
LIMIT = 200  # SemanticTermIndex.limit
COMMON_FLOOR = 1000  # SemanticTermIndex.commonTermFloor
DENSE_CANDIDATES = 1000  # graph.searchMatches(count: 1000)
K = 60.0
WEIGHTS = [0.1, 0.2, 0.3, 0.5, 1.0]
TIE_MARGINS = [0.005, 0.01, 0.02]
QUOTES = re.compile(r"[\"“”「」『』]")


class Terms:
    """Runs the real tokenizer once per distinct text and caches the result."""

    def __init__(self, probe, cache_path):
        self.probe, self.cache_path = probe, Path(cache_path)
        self.cache = json.loads(self.cache_path.read_text()) if self.cache_path.exists() else {}

    def get(self, texts, query):
        key = lambda t: ("q:" if query else "p:") + hashlib.sha256(t.encode()).hexdigest()
        missing = sorted({t for t in texts if key(t) not in self.cache})
        if missing:
            payload = "".join(json.dumps({"text": t, "query": query}, ensure_ascii=False) + "\n" for t in missing)
            result = subprocess.run([str(self.probe)], input=payload, capture_output=True, text=True, check=True)
            lines = result.stdout.rstrip("\n").split("\n")
            assert len(lines) == len(missing)
            for text, line in zip(missing, lines):
                self.cache[key(text)] = json.loads(line)
            self.cache_path.write_text(json.dumps(self.cache, ensure_ascii=False))
        return [self.cache[key(t)] for t in texts]


def single_token(term):
    """SearchTermTokenizer.isSingleToken: letters, marks, digits or private-use characters only."""
    return all(unicodedata.category(c)[0] in "LMN" or unicodedata.category(c) == "Co" for c in term)


class TermIndex:
    """FTS5 table and lookup shaped like SemanticTermIndex (one model space, no tag exclusions)."""

    def __init__(self, passage_terms, rows):
        self.db = sqlite3.connect(":memory:")
        self.db.execute("CREATE VIRTUAL TABLE windows USING fts5(terms, tokenize='unicode61 remove_diacritics 0')")
        self.db.execute("CREATE VIRTUAL TABLE vocab USING fts5vocab(windows, row)")
        self.db.executemany("INSERT INTO windows(rowid, terms) VALUES(?, ?)",
                            [(row + 1, " ".join(passage_terms[row])) for row in rows])
        self.size = len(rows)
        self.pruned = 0

    def search(self, query_terms):
        kept, common = [], []
        for term in query_terms:
            if not single_token(term):
                kept.append(term)
                continue
            found = self.db.execute("SELECT doc FROM vocab WHERE term=?", (term,)).fetchone()
            documents = found[0] if found else 0
            if documents == 0:
                continue
            if documents > COMMON_FLOOR and documents * 2 > self.size:
                common.append((term, documents))
                continue
            kept.append(term)
        if not kept and common:
            kept.append(min(common, key=lambda c: c[1])[0])
            common = [c for c in common if c[0] != kept[0]]
        self.pruned += len(common)
        if not kept:
            return []
        expression = " OR ".join('"' + t.replace('"', '""') + '"' for t in kept)
        rows = self.db.execute("SELECT rowid FROM windows WHERE windows MATCH ? ORDER BY bm25(windows) LIMIT ?",
                               (expression, LIMIT)).fetchall()
        return [r[0] - 1 for r in rows]


def fused(dense, lexical, weight):
    """App fusion with a lexical weight; ties keep the dense order."""
    top = np.argsort(-dense, kind="stable")[:DENSE_CANDIDATES]
    candidates = set(top.tolist()) | set(lexical)
    dense_order = sorted(candidates, key=lambda i: (-dense[i], i))
    dense_rank = {i: r + 1 for r, i in enumerate(dense_order)}
    lexical_rank = {}
    for r, i in enumerate(lexical):
        lexical_rank.setdefault(i, r + 1)
    score = {i: 1 / (K + dense_rank[i]) + (weight / (K + lexical_rank[i]) if i in lexical_rank else 0)
             for i in candidates}
    return np.array(sorted(candidates, key=lambda i: (-score[i], dense_rank[i])))


def tie_break(dense, lexical, margin):
    """Dense order, where a lexical match can only overturn cosine gaps smaller than `margin`."""
    bonus = np.zeros_like(dense)
    for r, i in enumerate(lexical):
        bonus[i] = max(bonus[i], margin * (1 - r / LIMIT))
    return np.argsort(-(dense + bonus), kind="stable")


def categories(query, query_terms):
    text = query["text"]
    out = ["all", "en" if query["language"] == "en" else "zh"]
    if any(unicodedata.category(c) == "Co" for t in query_terms for c in t):
        out.append("identifier")
    if QUOTES.search(text):
        out.append("quoted")
    if re.search(r"\d", text):
        out.append("number")
    if re.search(r"[A-Z]{2,}", text):
        out.append("acronym")
    if query["language"] != "en" and re.search(r"[A-Za-z]{2,}", text):
        out.append("zh+latin")
    if query["language"] == "en" and re.search(r"(?<=[a-z,] )[A-Z][a-z]+", text):
        out.append("capitalized word")
    return out


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="private output of build.py")
    parser.add_argument("output", type=Path, help="private output directory")
    parser.add_argument("--probe", type=Path, required=True, help="compiled termprobe binary")
    args = parser.parse_args()
    source = json.loads(args.source.read_text())
    streams = [Stream(s["id"], s["scenario"], s["text"], [tuple(x) for x in s["segments"]]) for s in source["streams"]]
    meeting_of = {s.id: s.scenario for s in streams}
    queries = source["queries"]
    for query in queries:
        for label in query["positives"] + query["graded"]:
            label["meeting"] = meeting_of[label["stream"]]
    encoder = Encoder(args.output / "embedding-cache.npz")
    terms = Terms(args.probe, args.output / "terms-cache.private.json")
    query_vectors = encoder.embed([q["text"] for q in queries])
    query_terms = terms.get([q["text"] for q in queries], query=True)
    groups = {q["id"]: categories(q, t) for q, t in zip(queries, query_terms)}
    clusters = [q["scenario"] for q in queries]

    indexes = {
        "transcript only": lambda: transcript_passages(streams, "app", encoder),
        "app + whole summary": lambda: transcript_passages(streams, "app", encoder)
        + document_passages(source["documents"], "whole", encoder),
        "app + heading sections": lambda: transcript_passages(streams, "app", encoder)
        + document_passages(source["documents"], "sections", encoder),
    }
    report = {"queries": len(queries), "groups": defaultdict(int), "indexes": {}}
    for q in queries:
        for g in groups[q["id"]]:
            report["groups"][g] += 1
    with (args.output / "per-query-hybrid.private.jsonl").open("w") as per_query:
        for index_name, build in indexes.items():
            passages = build()
            vectors = encoder.embed([p["text"] for p in passages])
            passage_terms = terms.get([p["text"] for p in passages], query=False)
            full = TermIndex(passage_terms, range(len(passages)))
            documents = [i for i, p in enumerate(passages) if p["kind"] != "transcript"]
            summary_only = TermIndex(passage_terms, documents) if documents else None
            results = defaultdict(list)
            for query, vector, qterms in zip(queries, query_vectors, query_terms):
                dense = vectors @ vector
                lexical = full.search(qterms)
                rankings = {"dense only": np.argsort(-dense, kind="stable"), "BM25 only": np.array(lexical, dtype=int)}
                for w in WEIGHTS:
                    rankings[f"RRF w={w}"] = fused(dense, lexical, w)
                if summary_only:
                    doc_lexical = summary_only.search(qterms)
                    for w in [0.3, 1.0]:
                        rankings[f"summary-only BM25, w={w}"] = fused(dense, doc_lexical, w)
                gate = "identifier" in groups[query["id"]] or "quoted" in groups[query["id"]]
                rankings["gated (identifier or quotes), w=1"] = fused(dense, lexical, 1.0) if gate else rankings["dense only"]
                for margin in TIE_MARGINS:
                    rankings[f"tie-break, margin {margin}"] = tie_break(dense, lexical, margin)
                for method, ranking in rankings.items():
                    metrics = evaluate(query, ranking, passages)
                    metrics["crowding"] = float(np.mean([passages[i]["kind"] != "transcript" for i in ranking[:10]])) if len(ranking) else 0.0
                    results[method].append(metrics)
                    per_query.write(json.dumps({"index": index_name, "method": method, "query": query["id"],
                                                "metrics": metrics}) + "\n")
            table = {}
            base = results["dense only"]
            for method, rows in results.items():
                entry = {"meeting": {k: float(np.mean([r["meeting"][k] for r in rows])) for k in rows[0]["meeting"]},
                         "passage_recall@10": float(np.mean([r["passage"]["recall@10"] for r in rows])),
                         "graded_ndcg@10": float(np.mean([r["graded"]["ndcg@10"] for r in rows])),
                         "crowding": float(np.mean([r["crowding"] for r in rows])),
                         "groups": {}}
                for g in report["groups"]:
                    chosen = [r["meeting"]["mrr@10"] for r, q in zip(rows, queries) if g in groups[q["id"]]]
                    entry["groups"][g] = float(np.mean(chosen))
                if method != "dense only":
                    for name, pick in [("meeting_mrr@10", lambda r: r["meeting"]["mrr@10"]),
                                       ("meeting_ndcg@10", lambda r: r["meeting"]["ndcg@10"]),
                                       ("passage_recall@10", lambda r: r["passage"]["recall@10"]),
                                       ("graded_ndcg@10", lambda r: r["graded"]["ndcg@10"])]:
                        entry[f"diff_{name}"] = clustered_bootstrap([pick(a) - pick(b) for a, b in zip(rows, base)], clusters)
                table[method] = entry
            report["indexes"][index_name] = {"passages": len(passages), "pruned_terms": full.pruned, "methods": table}
            print(index_name, len(passages), {m: round(v["meeting"]["mrr@10"], 3) for m, v in table.items()}, flush=True)
    (args.output / "metrics-hybrid.json").write_text(json.dumps(report, indent=1))


if __name__ == "__main__":
    main()
