"""Collect timed source transcripts, summaries and relevance labels for the frozen October set.

Reads the private October dataset and the meeting folders it references, and
writes one private JSON file. Nothing here is meant to be committed.
"""

import argparse
import json
from collections import defaultdict
from pathlib import Path

from chunking import Stream, app_windows


def rows(path):
    return [json.loads(line) for line in Path(path).read_text().splitlines() if line.strip()]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("october", type=Path, help="tmp/audio-retrieval-expanded-2026-10-06")
    parser.add_argument("output", type=Path, help="private JSON output")
    args = parser.parse_args()
    dataset = args.october / "dataset"
    manifest = json.loads((dataset / "private-manifest.json").read_text())
    config = json.loads((dataset / "build-config.private.json").read_text())
    corpus = {r["segment_id"]: r for r in rows(dataset / "corpus.jsonl")}
    queries = rows(dataset / "queries.jsonl")

    streams = {}
    # Full meeting transcripts, exactly as the app reads them.
    for scenario, entry in manifest.items():
        if scenario.startswith("S"):
            segments = rows(Path(entry["meeting_directory"]) / "transcript.jsonl")
            streams[scenario] = Stream.from_segments(scenario, scenario, segments)
    # Fresh Apple excerpts; labels on these refer to the excerpt transcript, not the meeting's.
    for spec in config["excerpts"]:
        root = Path(spec["run"])
        if not root.is_absolute():
            root = args.october.parent.parent / root
        windows = [r for r in corpus.values() if r["segment_id"].startswith(spec["id"] + "-w")]
        scenario = windows[0]["scenario_id"]
        if (root / "apple" / f"{spec['id']}.json").exists():
            recording = next(r for r in rows(root / "audio/recordings.jsonl") if r["id"] == spec["id"])
            apple = json.loads((root / "apple" / f"{spec['id']}.json").read_text())
            offset = recording["source_start"]
            segments = [{"text": s["text"].strip(), "start": s["start"] + offset, "end": s["end"] + offset}
                        for s in apple["segments"] if s.get("final", True)]
        else:
            # The recognizer output is gone; its 20 s October windows are the finest timed text left.
            segments = [{"text": r["transcript_evidence"], "start": r["source_start_s"], "end": r["source_end_s"]}
                        for r in windows]
        streams[spec["id"]] = Stream.from_segments(spec["id"], scenario, segments)

    def stream_of(window_id):
        return window_id if window_id in streams else window_id.rsplit("-w", 1)[0]

    def span(window_id):
        row = corpus[window_id]
        return {"stream": row["scenario_id"] if row["scenario_id"].startswith("S") else stream_of(window_id),
                "start": row["source_start_s"], "end": row["source_end_s"], "window": window_id}

    grades = defaultdict(dict)
    keys = {r["review_id"]: r for r in rows(args.october / "comparison/pool-key.jsonl")}
    for judgment in rows(args.october / "judgments/judgments.jsonl"):
        key = keys[judgment["review_id"]]
        grades[key["query_id"]][key["segment_id"]] = judgment["grade"]

    labelled = []
    for query in queries:
        positives = [span(p["window_id"]) for p in query["positives"]]
        judged = [dict(span(w), grade=g) for w, g in grades[query["query_id"]].items() if g > 0]
        labelled.append({
            "id": query["query_id"], "text": query["query"], "language": query["language"],
            "scenario": query["scenario_id"], "positives": positives, "graded": judged,
        })

    documents = {}
    for scenario, entry in manifest.items():
        folder = Path(entry["meeting_directory"])
        metadata = json.loads((folder / "metadata.json").read_text())
        read = lambda name: (folder / name).read_text() if (folder / name).exists() else ""
        documents[scenario] = {"title": metadata.get("title", ""), "notes": read("notes.md"), "summary": read("summary.md")}

    # Sanity check: the app rule should reproduce the October windows of the full meetings.
    reproduced = total = 0
    for scenario, stream in streams.items():
        if not scenario.startswith("S"):
            continue
        made = {(round(stream.time_at(cs), 2), round(stream.time_at(ce, right=True), 2)) for cs, ce in app_windows(stream)}
        for window in manifest[scenario].get("windows", []):
            total += 1
            reproduced += (round(window["start_s"], 2), round(window["end_s"], 2)) in made

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps({
        "streams": [{"id": s.id, "scenario": s.scenario, "text": s.text, "segments": s.segments} for s in streams.values()],
        "queries": labelled, "documents": documents,
    }, ensure_ascii=False))
    print(json.dumps({"streams": len(streams), "characters": sum(len(s.text) for s in streams.values()),
                      "queries": len(labelled), "graded_pairs": sum(len(q["graded"]) for q in labelled),
                      "october_windows_reproduced": f"{reproduced}/{total}"}))


if __name__ == "__main__":
    main()
