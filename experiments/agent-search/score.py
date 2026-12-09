"""Scores agent search runs against the labelled queries and prints Markdown tables.

Usage: uv run --no-project python experiments/agent-search/score.py <run-dir> [<run-dir> ...]
A run dir holds one folder per model with one JSON file per query (written by the Swift harness).
`--spend` prints the total cost of every run under the evaluation folder's runs/.

Default evaluation: the private Smart Search dataset in experiments/agent-search/private when it
exists, else the retired synthetic library. AGENT_EVAL_DIR and AGENT_EVAL_QUERIES select another one. Queries with `grades` ({meeting folder: 1-3}) are scored with graded relevance.
"""

import json
import math
import os
import re
import statistics
import sys
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
# The private Smart Search dataset is the default when present (it is git-ignored, so a fresh
# checkout falls back to the retired synthetic library).
PRIVATE = HERE / "private"
_default_eval = PRIVATE if (PRIVATE / "queries.json").exists() else ROOT / "tmp/agent-core/eval"
EVAL = Path(os.environ.get("AGENT_EVAL_DIR", _default_eval))
QUERIES = Path(os.environ.get("AGENT_EVAL_QUERIES",
                              EVAL / "queries.json" if (EVAL / "queries.json").exists() else HERE / "queries.json"))
LIMIT_FALLBACK = os.environ.get("AGENT_EVAL_LIMIT_FALLBACK") == "1"

# USD per 1M tokens: input, cached input, output. Standard tier, from
# developers.openai.com/api/docs/pricing, read 2026-12-06.
PRICES = {
    "gpt-6-luna": (0.10, 0.01, 0.50), "gpt-6-sol": (2.00, 0.20, 10.00), "gpt-6.1-sol": (2.00, 0.10, 10.00),
    "gpt-6.1-terra": (1.00, 0.05, 5.00), "gpt-6.2-sol": (2.00, 0.10, 10.00), "gpt-6-astra": (10.00, 1.00, 50.00),
    "gpt-5.6-luna": (0.20, 0.02, 1.20), "gpt-5.6-terra": (2.00, 0.20, 12.00), "gpt-5.5": (5.00, 0.50, 30.00),
    "gpt-5.4-mini": (0.75, 0.075, 4.50), "gpt-5.4-nano": (0.20, 0.02, 1.25), "gpt-4.1-mini": (0.40, 0.10, 1.60),
}
FOLDER = re.compile(r"\d{8}_[0-9a-z]{10,25}")
# App folder names vary in shape (dated, or bare IDs of several lengths), so match the path segment.
MEETING_PATH = re.compile(r"meetings/([^/\s\"'`,)]+)")


def folder_name(text):
    """Folder name from `meetings/<name>[/file]` or a bare dated name; None when absent."""
    text = str(text or "")
    match = MEETING_PATH.search(text) or FOLDER.search(text)
    return match.group(1 if match.re is MEETING_PATH else 0) if match else None


def cost(record):
    price = PRICES.get(record["model"])
    if not price:
        return 0.0
    cached = record.get("cachedTokens", 0)
    return ((record["inputTokens"] - cached) * price[0] + cached * price[1] + record["outputTokens"] * price[2]) / 1e6


def candidates(record, folders):
    result = record.get("result") or {}
    found = []
    # Smart Search runs return `items`; earlier candidate-only runs return `candidates`.
    items = (result.get("items") or result.get("candidates") or []) if isinstance(result, dict) else []
    for item in items:
        key = folders.get(folder_name(item.get("meeting")))
        if key and key not in found:
            found.append(key)
    if not items and LIMIT_FALLBACK and str(record.get("ending", "")).startswith("limit"):
        # Opt-in: a run stopped by a limit shows the passages it gathered, as the app does. Label
        # order (p1, p2, …) follows the order the tools returned them, not the app's fused ranking.
        labelled = sorted((record.get("passages") or {}).items(), key=lambda pair: int(pair[0][1:] or 0))
        for _, passage in labelled:
            key = folders.get(folder_name(passage.get("path")))
            if key and key not in found:
                found.append(key)
    return found


def score(run_dir):
    queries = {q["id"]: q for q in json.loads(QUERIES.read_text())["queries"]}
    if any("grades" in q for q in queries.values()):
        return score_graded(run_dir, queries)
    folders = {m["folder"]: key for key, m in json.loads((EVAL / "meetings.json").read_text()).items()}
    rows = {}
    for model_dir in sorted(p for p in Path(run_dir).iterdir() if p.is_dir()):
        # `<id>.judge.json` files hold judge.py verdicts, not run records.
        records = [json.loads(p.read_text()) for p in sorted(model_dir.glob("*.json"))
                   if not p.name.endswith(".judge.json")]
        per = []
        for record in records:
            query = queries[record["id"]]
            gold, also = query["gold"], set(query.get("also", []))
            found = candidates(record, folders)
            entry = {"id": record["id"], "category": query["category"], "cost": cost(record),
                     "turns": record["turns"], "calls": record["toolCalls"], "input": record["inputTokens"],
                     "output": record["outputTokens"], "seconds": record["seconds"], "ending": record["ending"],
                     "found": found, "gold": gold}
            if gold:
                ranks = [found.index(g) + 1 for g in gold if g in found]
                for k in (1, 3, 5):
                    entry[f"r@{k}"] = sum(1 for g in gold if g in found[:k]) / len(gold)
                entry["mrr"] = 1 / min(ranks) if ranks else 0.0
            else:
                entry["empty"] = 1.0 if not found else 0.0
            if found:
                entry["precision"] = sum(1 for f in found if f in gold or f in also) / len(found)
            per.append(entry)
        rows[model_dir.name] = per
    return rows


def gold_sets(query):
    """Grade 3 meetings are gold; a query with none uses grade 2. Grade 2 and up counts as relevant."""
    grades = query.get("grades", {})
    gold = [m for m, g in grades.items() if g == 3] or [m for m, g in grades.items() if g == 2]
    return gold, [m for m, g in grades.items() if g >= 2]


def score_graded(run_dir, queries):
    folders = {m["folder"]: key for key, m in json.loads((EVAL / "meetings.json").read_text()).items()}
    rows = {}
    for model_dir in sorted(p for p in Path(run_dir).iterdir() if p.is_dir()):
        per = []
        for path in sorted(model_dir.glob("*.json")):
            if path.name.endswith(".judge.json"):
                continue
            record = json.loads(path.read_text())
            query = queries[record["id"]]
            grades = query["grades"]
            gold, relevant = gold_sets(query)
            found = candidates(record, folders)
            entry = {"id": record["id"], "category": query["category"], "lang": query.get("lang", ""),
                     "time": query.get("timeSensitive", False), "tier": query.get("tier", ""),
                     "source": query.get("source", ""), "cost": cost(record), "turns": record["turns"],
                     "calls": record["toolCalls"], "input": record["inputTokens"], "output": record["outputTokens"],
                     "seconds": record["seconds"], "ending": record["ending"], "found": found, "gold": gold,
                     "first": record.get("firstResultSeconds"), "glance": record.get("firstGlanceSeconds"),
                     "answerText": record.get("firstAnswerTextSeconds"), "contexts": record.get("contexts") or [
                         # Older runs: per-request input from the recorded replies, without the parts.
                         {"turn": i + 1, "inputTokens": r.get("input"), "bytes": {}}
                         for i, r in enumerate((record.get("transcript") or {}).get("replies", []))]}
            if gold:
                ranks = [found.index(g) + 1 for g in gold if g in found]
                for k in (1, 3, 5):
                    # Capped recall: a query with 6 gold meetings can still reach 1.0 at k = 3.
                    entry[f"r@{k}"] = sum(1 for g in gold if g in found[:k]) / min(k, len(gold))
                entry["mrr"] = 1 / min(ranks) if ranks else 0.0
                entry["coverage"] = sum(1 for m in relevant if m in found) / len(relevant)
                # Grade 1 (same topic, doesn't help) earns no gain.
                gain = lambda g: 2 ** g - 1 if g >= 2 else 0  # noqa: E731
                gains = [gain(grades.get(m, 0)) for m in found[:5]]
                ideal = sorted((gain(g) for g in grades.values()), reverse=True)[:5]
                dcg = lambda values: sum(v / math.log2(i + 2) for i, v in enumerate(values))  # noqa: E731
                entry["ndcg@5"] = dcg(gains) / dcg(ideal) if ideal else 0.0
            else:
                entry["empty"] = 1.0 if not found else 0.0
            # Pooled labels: `judged` lists every graded meeting, including grade 0. Unjudged results
            # count as not relevant in precision, so precision is a lower bound until they are labelled.
            judged = set(query.get("judged", [])) | set(grades)
            entry["unjudged"] = sum(1 for m in found if m not in judged)
            if found:
                entry["precision"] = sum(1 for m in found if grades.get(m, 0) >= 2) / len(found)
            per.append(entry)
        rows[model_dir.name] = per
    return rows


def graded_table(rows):
    lines = ["| Model | Queries | R@1 | R@3 | R@5 | MRR | nDCG@5 | Coverage | Precision | Unjudged | No-answer empty | Limit endings | Turns | Calls | Input tok | Output tok | First result (median s) | First glance (median s) | Seconds (median) | Cost/query | Cost total |",
             "| --- |" + " --- |" * 20]
    for model, per in rows.items():
        answered = [e for e in per if e["gold"]]
        firsts = [e["first"] for e in per if e.get("first") is not None]
        glances = [e["glance"] for e in per if e.get("glance") is not None]
        lines.append("| {} | {} | {:.2f} | {:.2f} | {:.2f} | {:.2f} | {:.2f} | {:.2f} | {:.2f} | {} | {:.2f} | {} | {:.1f} | {:.1f} | {:,.0f} | {:,.0f} | {} | {} | {:.1f} | ${:.4f} | ${:.3f} |".format(
            model, len(per), mean(e["r@1"] for e in answered), mean(e["r@3"] for e in answered),
            mean(e["r@5"] for e in answered), mean(e["mrr"] for e in answered), mean(e["ndcg@5"] for e in answered),
            mean(e["coverage"] for e in answered), mean(e["precision"] for e in per if "precision" in e),
            sum(e["unjudged"] for e in per), mean(e["empty"] for e in per if "empty" in e),
            sum(1 for e in per if str(e["ending"]).startswith("limit")), mean(e["turns"] for e in per), mean(e["calls"] for e in per), mean(e["input"] for e in per),
            mean(e["output"] for e in per), f"{statistics.median(firsts):.1f}" if firsts else "—",
            f"{statistics.median(glances):.1f}" if glances else "—",
            statistics.median(e["seconds"] for e in per) if per else 0, mean(e["cost"] for e in per),
            sum(e["cost"] for e in per)))
    return "\n".join(lines)


def p90(values):
    values = sorted(values)
    return values[min(len(values) - 1, round(0.9 * (len(values) - 1)))]


def spread(values, fmt="{:.1f}"):
    values = [v for v in values if isinstance(v, (int, float))]
    return " / ".join(fmt.format(v) for v in (statistics.mean(values), statistics.median(values), p90(values))) if values else "—"


def limit_kind(ending):
    """`limit(GdayMeetings.AgentLimitKind.tokens)` -> `tokens`; None for other endings."""
    ending = str(ending)
    return ending.rstrip(")").rsplit(".", 1)[-1] if ending.startswith("limit") else None


def latency_table(rows):
    """Mean / median / p90 seconds. First result is the first kept passage in runs that stage
    passages, else the first search with results."""
    lines = ["| Model | First result | First answer text | Total | Limit endings by kind |", "| --- | --- | --- | --- | --- |"]
    for model, per in rows.items():
        kinds = defaultdict(int)
        for e in per:
            if limit_kind(e["ending"]):
                kinds[limit_kind(e["ending"])] += 1
        lines.append(f"| {model} | {spread(e['first'] for e in per)} | {spread(e['answerText'] for e in per)} | "
                     f"{spread(e['seconds'] for e in per)} | {', '.join(f'{k} {v}' for k, v in sorted(kinds.items())) or 'none'} |")
    return "\n".join(lines)


def context_table(rows):
    """Per-turn request size (reported input tokens) and what fills the largest request of each run."""
    lines = []
    for model, per in rows.items():
        by_turn = defaultdict(list)
        peaks, parts = [], defaultdict(list)
        for e in per:
            sizes = [c for c in e["contexts"] if c.get("inputTokens") is not None]
            for c in sizes:
                by_turn[c["turn"]].append(c["inputTokens"])
            if sizes:
                peak = max(sizes, key=lambda c: c["inputTokens"])
                peaks.append(peak["inputTokens"])
                total = sum(peak["bytes"].values()) or 1
                for part, size in peak["bytes"].items():
                    parts[part.split(".")[0] if not part.startswith("results.") else part].append(size / total)
        if not peaks:
            continue
        turns = sorted(by_turn)
        lines += [f"{model}: peak request input tokens {spread(peaks, "{:,.0f}")} (mean / median / p90), max {max(peaks):,}",
                  "| Turn | " + " | ".join(str(t) for t in turns) + " |", "| --- |" + " --- |" * len(turns),
                  "| Runs | " + " | ".join(str(len(by_turn[t])) for t in turns) + " |",
                  "| Input tokens (median) | " + " | ".join(f"{statistics.median(by_turn[t]):,.0f}" for t in turns) + " |",
                  ("Share of the peak request by part (mean): " if parts else "") + ", ".join(
                      f"{part} {statistics.fmean(v) * len(v) / len(peaks):.0%}" for part, v in sorted(parts.items(), key=lambda x: -sum(x[1]))), ""]
    return "\n".join(lines)


def breakdown(rows, field):
    names = sorted({str(e[field]) for per in rows.values() for e in per})
    lines = [f"| Model ({field}) | " + " | ".join(names) + " |", "| --- |" + " --- |" * len(names)]
    for model, per in rows.items():
        cells = []
        for name in names:
            group = [e for e in per if str(e[field]) == name]
            # nDCG@5 for answerable queries, empty rate for no-answer queries.
            cells.append(f"{mean(e.get('ndcg@5', e.get('empty', 0)) for e in group):.2f} (n={len(group)})")
        lines.append(f"| {model} | " + " | ".join(cells) + " |")
    return "\n".join(lines)


def mean(values):
    values = list(values)
    return statistics.mean(values) if values else float("nan")


def table(rows):
    lines = ["| Model | Queries | R@1 | R@3 | R@5 | MRR | Precision | No-answer empty | Turns | Calls | Input tok | Output tok | Seconds (median) | Cost/query | Cost total |",
             "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"]
    for model, per in rows.items():
        answered = [e for e in per if e["gold"]]
        lines.append("| {} | {} | {:.2f} | {:.2f} | {:.2f} | {:.2f} | {:.2f} | {:.2f} | {:.1f} | {:.1f} | {:,.0f} | {:,.0f} | {:.1f} | ${:.4f} | ${:.3f} |".format(
            model, len(per), mean(e["r@1"] for e in answered), mean(e["r@3"] for e in answered),
            mean(e["r@5"] for e in answered), mean(e["mrr"] for e in answered),
            mean(e["precision"] for e in per if "precision" in e), mean(e["empty"] for e in per if "empty" in e),
            mean(e["turns"] for e in per), mean(e["calls"] for e in per), mean(e["input"] for e in per),
            mean(e["output"] for e in per), statistics.median(e["seconds"] for e in per) if per else 0,
            mean(e["cost"] for e in per), sum(e["cost"] for e in per)))
    return "\n".join(lines)


def categories(rows):
    names = sorted({e["category"] for per in rows.values() for e in per})
    lines = ["| Model | " + " | ".join(names) + " |", "| --- |" + " --- |" * len(names)]
    for model, per in rows.items():
        cells = []
        for name in names:
            group = [e for e in per if e["category"] == name]
            metric = mean(e.get("mrr", e.get("empty", 0)) for e in group)
            cells.append(f"{metric:.2f}")
        lines.append(f"| {model} | " + " | ".join(cells) + " |")
    return "\n".join(lines)


def misses(rows):
    out = []
    for model, per in rows.items():
        for e in per:
            bad = (e["gold"] and e.get("mrr", 0) < 1) or (not e["gold"] and e["found"]) or e.get("precision", 1) < 1
            if bad:
                out.append(f"{model} {e['id']}: found {e['found'][:5]} gold {e['gold']} ({e['ending']})")
    return "\n".join(out)


def spend():
    total = 0.0
    # Labelling and other direct calls for a private evaluation keep their own ledger.
    ledger = EVAL / "ledger.jsonl"
    if ledger.exists():
        total += sum(json.loads(line)["cost"] for line in ledger.open() if line.strip())
    for path in (EVAL / "runs").rglob("*.json"):
        try:
            record = json.loads(path.read_text())
            # Judge verdicts record their own cost.
            total += record["cost"] if path.name.endswith(".judge.json") else cost(record)
        except (json.JSONDecodeError, KeyError):
            pass
    return total


if __name__ == "__main__":
    if sys.argv[1:] == ["--spend"]:
        print(f"Total chat spend: ${spend():.3f}")
        sys.exit()
    for run in sys.argv[1:]:
        rows = score(run)
        if any("ndcg@5" in e for per in rows.values() for e in per):
            print(f"## {Path(run).name}\n\n{graded_table(rows)}\n\n{latency_table(rows)}\n\n{context_table(rows)}\n\n"
                  f"{breakdown(rows, 'tier')}\n\n{breakdown(rows, 'source')}\n\n{breakdown(rows, 'category')}\n\n"
                  f"{breakdown(rows, 'lang')}\n\n{breakdown(rows, 'time')}\n\nMisses:\n{misses(rows)}\n")
            continue
        print(f"## {Path(run).name}\n\n{table(rows)}\n\nMRR (or empty rate for no-answer) by category:\n\n{categories(rows)}\n\nMisses:\n{misses(rows)}\n")
    print(f"Total chat spend so far: ${spend():.3f}")
