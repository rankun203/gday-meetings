"""Print aggregate Markdown tables from the metrics files (no query or passage text)."""

import argparse
import json
from pathlib import Path


def pct(x):
    return f"{100 * x:.1f}"


def interval(entry):
    mean, low, high = entry
    return f"{mean:+.3f} [{low:+.3f}, {high:+.3f}]"


def transcript_tables(report):
    print("### Size\n")
    print("| Chunking | Vectors | Mean chars | Median chars | Mean tokens | App index time (s) | Vectors (MB) |")
    print("| --- | ---: | ---: | ---: | ---: | ---: | ---: |")
    for name, entry in report["configs"].items():
        s = entry["size"]
        print(f"| {name} | {s['passages']:,} | {s['mean_chars']:.0f} | {s['median_chars']:.0f} | {s['mean_tokens']:.0f} "
              f"| {s['app_index_seconds']:.0f} | {s['vector_mb']:.1f} |")
    for method in ["dense", "bm25", "hybrid"]:
        print(f"\n### {method}\n")
        print("| Chunking | Meeting hit@1 | Meeting R@5 | Meeting MRR@10 | Passage hit@1 | Passage R@10 | Passage MRR@10 "
              "| Graded nDCG@10 | MRR@10 en / zh (meeting) |")
        print("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
        for name, entry in report["configs"].items():
            a = entry["all"][method]
            m, p, g = a["meeting"], a["passage"], a["graded"]
            en, zh = entry["en"][method]["meeting"]["mrr@10"], entry["zh"][method]["meeting"]["mrr@10"]
            print(f"| {name} | {pct(m['hit@1'])} | {pct(m['recall@5'])} | {m['mrr@10']:.3f} | {pct(p['hit@1'])} "
                  f"| {pct(p['recall@10'])} | {p['mrr@10']:.3f} | {g['ndcg@10']:.3f} | {en:.3f} / {zh:.3f} |")


def differences(report, keys):
    print("\n### Paired difference against baseline (mean [95% scenario bootstrap])\n")
    print("| Configuration | Baseline | " + " | ".join(keys) + " |")
    print("| --- | --- | " + " | ".join("---:" for _ in keys) + " |")
    for name, entry in report["configs"].items():
        diff = entry.get("vs_baseline")
        if diff:
            print(f"| {name} | {diff['baseline']} | " + " | ".join(interval(diff[k]) if k in diff else "—" for k in keys) + " |")


def full_tables(report):
    print("| Index | Vectors | Summary vectors | Dense meeting hit@1 | Dense meeting MRR@10 | Hybrid meeting MRR@10 "
          "| Dense passage R@10 | Summary share of dense top 10 |")
    print("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
    for name, entry in report["configs"].items():
        s, d, h = entry["size"], entry["all"]["dense"], entry["all"]["hybrid"]
        share = entry.get("summary_share", {}).get("dense")
        print(f"| {name} | {s['passages']:,} | {s['kinds'].get('summary', 0):,} | {pct(d['meeting']['hit@1'])} "
              f"| {d['meeting']['mrr@10']:.3f} | {h['meeting']['mrr@10']:.3f} | {pct(d['passage']['recall@10'])} "
              f"| {pct(share) if share is not None else '—'} |")


def synthetic_tables(report):
    print("| Summary chunking | Summary vectors | Mean chars | Method | Meeting hit@1 | Meeting MRR@10 | Passage hit@1 "
          "| Passage hit@5 | Passage MRR@10 | Chars in first hit |")
    print("| --- | ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |")
    for name, entry in report.items():
        for method, m in entry["methods"].items():
            print(f"| {name} | {entry['summary_passages']} | {entry['mean_chars']:.0f} | {method} | {pct(m['meeting']['hit@1'])} "
                  f"| {m['meeting']['mrr@10']:.3f} | {pct(m['passage']['hit@1'])} | {pct(m['passage']['hit@5'])} "
                  f"| {m['passage']['mrr@10']:.3f} | {m['mean_hit_chars']:.0f} |")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    for part in ["transcript", "full"]:
        path = args.output / "out" / f"metrics-{part}.json"
        if path.exists():
            report = json.loads(path.read_text())
            print(f"\n## {part}\n")
            transcript_tables(report) if part == "transcript" else full_tables(report)
            differences(report, ["dense:meeting:mrr@10", "dense:passage:recall@10", "dense:graded:ndcg@10",
                                 "hybrid:meeting:mrr@10"])
    path = args.output / "synthetic" / "metrics-synthetic.json"
    if path.exists():
        print("\n## synthetic\n")
        synthetic_tables(json.loads(path.read_text()))


if __name__ == "__main__":
    main()
