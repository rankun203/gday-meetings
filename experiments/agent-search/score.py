"""Scores agent search runs against the labelled queries and prints Markdown tables.

Usage: uv run --no-project python experiments/agent-search/score.py <run-dir> [<run-dir> ...]
A run dir holds one folder per model with one JSON file per query (written by the Swift harness).
`--spend` prints the total cost of every run under tmp/agent-core/eval/runs.
"""

import json
import re
import statistics
import sys
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
EVAL = ROOT / "tmp/agent-core/eval"

# USD per 1M tokens: input, cached input, output. Standard tier, from
# developers.openai.com/api/docs/pricing, read 2026-12-06.
PRICES = {
    "gpt-6-luna": (0.10, 0.01, 0.50), "gpt-6-sol": (2.00, 0.20, 10.00), "gpt-6.1-sol": (2.00, 0.10, 10.00),
    "gpt-6.1-terra": (1.00, 0.05, 5.00), "gpt-6.2-sol": (2.00, 0.10, 10.00), "gpt-6-astra": (10.00, 1.00, 50.00),
    "gpt-5.6-luna": (0.20, 0.02, 1.20), "gpt-5.6-terra": (2.00, 0.20, 12.00), "gpt-5.5": (5.00, 0.50, 30.00),
    "gpt-5.4-mini": (0.75, 0.075, 4.50), "gpt-5.4-nano": (0.20, 0.02, 1.25), "gpt-4.1-mini": (0.40, 0.10, 1.60),
}
FOLDER = re.compile(r"\d{8}_[0-9a-z]{10,25}")


def cost(record):
    price = PRICES.get(record["model"])
    if not price:
        return 0.0
    cached = record.get("cachedTokens", 0)
    return ((record["inputTokens"] - cached) * price[0] + cached * price[1] + record["outputTokens"] * price[2]) / 1e6


def candidates(record, folders):
    result = record.get("result") or {}
    found = []
    for item in result.get("candidates", []) if isinstance(result, dict) else []:
        match = FOLDER.search(str(item.get("meeting", "")))
        key = folders.get(match.group(0)) if match else None
        if key and key not in found:
            found.append(key)
    return found


def score(run_dir):
    queries = {q["id"]: q for q in json.loads((HERE / "queries.json").read_text())["queries"]}
    folders = {m["folder"]: key for key, m in json.loads((EVAL / "meetings.json").read_text()).items()}
    rows = {}
    for model_dir in sorted(p for p in Path(run_dir).iterdir() if p.is_dir()):
        records = [json.loads(p.read_text()) for p in sorted(model_dir.glob("*.json"))]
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
    for path in (EVAL / "runs").rglob("*.json"):
        try:
            total += cost(json.loads(path.read_text()))
        except (json.JSONDecodeError, KeyError):
            pass
    return total


if __name__ == "__main__":
    if sys.argv[1:] == ["--spend"]:
        print(f"Total chat spend: ${spend():.3f}")
        sys.exit()
    for run in sys.argv[1:]:
        rows = score(run)
        print(f"## {Path(run).name}\n\n{table(rows)}\n\nMRR (or empty rate for no-answer) by category:\n\n{categories(rows)}\n\nMisses:\n{misses(rows)}\n")
    print(f"Total chat spend so far: ${spend():.3f}")
