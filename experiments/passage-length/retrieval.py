"""Shared encoder, BM25, fusion and metrics for the passage-length experiment."""

import hashlib
import math
import re
import time
from collections import Counter
from pathlib import Path

import numpy as np
from scipy import sparse

# The app's default model (LocalModelRegistry+Semantic.swift converts this checkpoint
# to Core ML). Revision pinned as in experiments/audio-retrieval/encode_text.py.
MODEL = "ibm-granite/granite-embedding-97m-multilingual-r2"
REVISION = "835ad14087e140460703cf0fae09f97d469d65c2"
MAX_TOKENS = 512  # SemanticModelID.maximumTokens
RRF_K = 60
DENSE_CANDIDATES = 1000  # HNSW candidate pool in SemanticSearchIndex+Search.swift
LEXICAL_CANDIDATES = 200  # BM25 top 200 in the app's hybrid lookup


class Encoder:
    """Granite with CLS pooling, L2 normalization and no query or passage prefix, as in the app."""

    def __init__(self, cache_path, device=None):
        import torch
        from transformers import AutoModel, AutoTokenizer

        self.torch = torch
        self.device = device or ("mps" if torch.backends.mps.is_available() else "cpu")
        self.tokenizer = AutoTokenizer.from_pretrained(MODEL, revision=REVISION)
        self.model = AutoModel.from_pretrained(MODEL, revision=REVISION, dtype=torch.float32).to(self.device).eval()
        self.cache_path = Path(cache_path)
        self.cache = {}
        if self.cache_path.exists():
            data = np.load(self.cache_path)
            self.cache = dict(zip(data["keys"].tolist(), data["vectors"]))
        self.seconds = 0.0
        self.encoded = 0

    def count(self, text):
        return len(self.tokenizer(text, add_special_tokens=True)["input_ids"])

    def split(self, text, cs, ce):
        """SemanticEmbedding.passageParts: halve by characters until each part fits 512 tokens."""
        if self.count(text[cs:ce]) <= MAX_TOKENS:
            return [(cs, ce)]
        middle = cs + (ce - cs) // 2
        return self.split(text, cs, middle) + self.split(text, middle, ce)

    @staticmethod
    def key(text):
        return hashlib.sha256(text.encode()).hexdigest()

    def embed(self, texts, batch=32):
        missing = sorted({t for t in texts if self.key(t) not in self.cache}, key=len)
        started = time.perf_counter()
        with self.torch.inference_mode():
            for i in range(0, len(missing), batch):
                chunk = missing[i:i + batch]
                inputs = self.tokenizer(chunk, padding=True, truncation=True, max_length=MAX_TOKENS,
                                        return_tensors="pt").to(self.device)
                vectors = self.model(**inputs).last_hidden_state[:, 0]
                vectors = self.torch.nn.functional.normalize(vectors.float(), dim=-1).cpu().numpy()
                for text, vector in zip(chunk, vectors):
                    self.cache[self.key(text)] = vector
        if missing:
            self.seconds += time.perf_counter() - started
            self.encoded += len(missing)
            self.save()
        return np.stack([self.cache[self.key(t)] for t in texts]) if texts else np.zeros((0, 384), np.float32)

    def save(self):
        keys = list(self.cache)
        np.savez(self.cache_path, keys=np.array(keys), vectors=np.stack([self.cache[k] for k in keys]))


def tokens(text):
    """Latin words and numbers; Han characters and adjacent pairs (the app adds NLTokenizer words)."""
    output = []
    for piece in re.findall(r"[a-z0-9]+|[㐀-鿿]+", text.casefold()):
        if "㐀" <= piece[0] <= "鿿":
            output.extend(piece)
            output.extend(piece[i:i + 2] for i in range(len(piece) - 1))
        else:
            output.append(piece)
    return output


class BM25:
    """FTS5-style BM25 (k1 1.2, b 0.75) with the app's common-term pruning."""

    def __init__(self, documents, k1=1.2, b=0.75):
        vocabulary, rows, cols, values = {}, [], [], []
        for row, document in enumerate(documents):
            for term, count in Counter(tokens(document)).items():
                rows.append(row)
                cols.append(vocabulary.setdefault(term, len(vocabulary)))
                values.append(count)
        n = len(documents)
        self.vocabulary = vocabulary
        tf = sparse.csr_matrix((values, (rows, cols)), shape=(n, len(vocabulary)), dtype=np.float64)
        lengths = np.asarray(tf.sum(axis=1)).ravel()
        self.df = np.bincount(cols, minlength=len(vocabulary))
        self.n = n
        norm = k1 * (1 - b + b * lengths / max(lengths.mean(), 1))
        tf = tf.tocoo()
        weighted = tf.data * (k1 + 1) / (tf.data + norm[tf.row])
        self.matrix = sparse.csc_matrix((weighted, (tf.row, tf.col)), shape=tf.shape)

    def scores(self, query):
        terms = [self.vocabulary[t] for t in set(tokens(query)) if t in self.vocabulary]
        # Drop terms in more than half of the windows and over 1,000 windows, never emptying the query.
        kept = [t for t in terms if not (self.df[t] > self.n / 2 and self.df[t] > 1000)] or terms
        scores = np.zeros(self.n)
        for term in kept:
            idf = math.log(1 + (self.n - self.df[term] + 0.5) / (self.df[term] + 0.5))
            column = self.matrix.getcol(term)
            scores[column.indices] += idf * column.data
        return scores


def rank(scores, limit=None, positive_only=False):
    order = np.argsort(-scores, kind="stable")
    if positive_only:
        order = order[scores[order] > 0]
    return order[:limit] if limit else order


def fuse(dense_scores, lexical_scores):
    """Equal-weight reciprocal rank fusion (k 60); ties keep the dense order."""
    dense = rank(dense_scores, DENSE_CANDIDATES)
    lexical = rank(lexical_scores, LEXICAL_CANDIDATES, positive_only=True)
    fused = Counter()
    for position, index in enumerate(dense):
        fused[index] += 1 / (RRF_K + position + 1)
    for position, index in enumerate(lexical):
        fused[index] += 1 / (RRF_K + position + 1)
    dense_position = {index: position for position, index in enumerate(dense)}
    return np.array(sorted(fused, key=lambda i: (-fused[i], dense_position.get(i, len(dense)))))


def ranked_metrics(gains_by_rank, ideal, k=10):
    """Hit@1/5/10, recall@5/10, MRR@10 and nDCG@10 from per-rank gains over labelled units.

    `gains_by_rank[r]` lists (unit, gain) pairs that the result at rank r covers;
    a unit counts once, at its first covering rank."""
    seen, dcg, first = set(), 0.0, None
    covered = {1: 0, 5: 0, 10: 0}
    for r, gains in enumerate(gains_by_rank[:k], start=1):
        new = [(u, g) for u, g in gains if u not in seen]
        if new and first is None:
            first = r
        for u, g in new:
            seen.add(u)
            dcg += (2 ** g - 1) / math.log2(r + 1)
        for cut in covered:
            if r <= cut:
                covered[cut] = len(seen)
    units = len(ideal)
    idcg = sum((2 ** g - 1) / math.log2(r + 2) for r, g in enumerate(sorted(ideal.values(), reverse=True)[:k]))
    return {
        "hit@1": float(first == 1), "hit@5": float(first is not None and first <= 5),
        "hit@10": float(first is not None), "recall@5": covered[5] / units, "recall@10": covered[10] / units,
        "mrr@10": 1 / first if first else 0.0, "ndcg@10": dcg / idcg if idcg else 0.0,
    }


def overlaps(passage, label, fraction=0.5, floor=0.5):
    """A passage covers a labelled span when at least half of the shorter of the two lies in the other."""
    if passage["stream"] != label["stream"] or passage["start"] is None:
        return False
    inside = min(passage["end"], label["end"]) - max(passage["start"], label["start"])
    shorter = min(max(passage["end"] - passage["start"], floor), max(label["end"] - label["start"], floor))
    return inside >= fraction * shorter


def evaluate(query, ranking, passages):
    """Meeting-level, passage-level (original evidence) and passage-level (graded pool) metrics."""
    meetings = []
    for index in ranking:
        meeting = passages[index]["meeting"]
        if meeting not in meetings:
            meetings.append(meeting)
            if len(meetings) == 10:
                break
    relevant_meetings = {p["meeting"] for p in query["positives"]}
    meeting_gains = [[(m, 1)] if m in relevant_meetings else [] for m in meetings[:10]]
    result = {"meeting": ranked_metrics(meeting_gains, {m: 1 for m in relevant_meetings})}
    for name, labels, grade in [("passage", query["positives"], lambda l: 1), ("graded", query["graded"], lambda l: l["grade"])]:
        if not labels:
            continue
        per_rank = []
        for index in ranking[:10]:
            passage = passages[index]
            per_rank.append([(i, grade(l)) for i, l in enumerate(labels) if overlaps(passage, l)])
        result[name] = ranked_metrics(per_rank, {i: grade(l) for i, l in enumerate(labels)})
    return result


def clustered_bootstrap(differences, clusters, rounds=2000, seed=7):
    """95% interval of a mean paired difference, resampling query scenarios."""
    rng = np.random.default_rng(seed)
    groups = {}
    for value, cluster in zip(differences, clusters):
        groups.setdefault(cluster, []).append(value)
    keys = list(groups)
    means = []
    for _ in range(rounds):
        sample = [v for k in rng.choice(keys, len(keys)) for v in groups[k]]
        means.append(np.mean(sample))
    return float(np.mean(differences)), float(np.percentile(means, 2.5)), float(np.percentile(means, 97.5))
