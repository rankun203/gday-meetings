"""Judges Smart Search answers: citation support, fact coverage and format limits.

Usage: uv run --no-project --with httpx python experiments/agent-search/judge.py <run-dir> [--judge gpt-6-sol]
AGENT_EVAL_DIR and AGENT_EVAL_QUERIES select another evaluation, as for score.py. For queries with a
labelled `latest` state, the judge also checks the latest state and the stated dates.
Reads OPENAI_API_KEY from the environment. A run dir holds one folder per model with one JSON file
per query, written by the Swift harness with `"task": "smart"`. Verdicts are cached next to each
record as `<id>.judge.json`, so a rerun only judges new answers.
"""

import argparse
import json
import os
import re
import statistics
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import httpx

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from score import EVAL, PRICES, QUERIES, candidates, folder_name, gold_sets  # noqa: E402

# The judge sees only what the agent saw under each cited label, so "supported" means the
# answer is faithful to its citations, independent of whether the search found the best meeting.
PROMPT = """You check answers written by a meeting search assistant.

For each point, decide whether its cited passages support every claim in it:
- "full": every claim is stated in or directly implied by the cited passages.
- "partial": the main claim is supported but a detail is not (name, number, date, owner).
- "none": the main claim is not supported by the cited passages.
Then decide whether the lead sentence is supported by the cited passages of all points together.
If facts are listed, mark each fact covered when the lead or a point states it.

If a latest state is given, decide whether the answer conveys it without presenting an earlier state as current
("latest": true|false), and whether every date, weekday or relative time the answer states is correct for the
meetings it names ("dates": true|false, or null when the answer states none).

Reply with JSON only:
{"points": [{"support": "full|partial|none", "unsupported": "the unsupported claim, or empty"}],
 "lead": true|false, "facts": [true|false, ...], "latest": true|false|null, "dates": true|false|null}"""


def words(text):
    # Two CJK characters count as one word, a common approximation; other text splits on whitespace.
    cjk = len(re.findall(r"[\u4e00-\u9fff]", text))
    return round(cjk / 2) + len(re.sub(r"[\u4e00-\u9fff]", " ", text).split())


# Bump when the judge prompt or input changes; cached verdicts from another version are redone.
JUDGE_VERSION = 3


def judge_input(record, query, meetings):
    answer = (record.get("result") or {}).get("answer") or {}
    passages = record.get("passages") or {}
    lines = [f"Search: {query['query']}", f"Lead: {answer.get('lead', '')}"]
    for number, point in enumerate(answer.get("points", []), 1):
        # The app shows each point under its meeting's title and date, so the judge sees them too.
        name = folder_name(point.get("meeting"))
        meeting = next((m for m in meetings.values() if name and m["folder"] == name), None)
        heading = f" (meeting: {meeting['title']}, {meeting['date']})" if meeting else ""
        lines.append(f"\nPoint {number}{heading}: {point.get('text', '')}")
        for label in point.get("cite", []):
            text = (passages.get(label) or {}).get("text") or "(not found)"
            lines.append(f"  [{label}] {text[:1200]}")
    if query.get("latest"):
        lines.append(f"\nLatest state (labelled): {query['latest']}")
    facts = query.get("facts", [])
    if facts:
        lines.append("\nFacts:")
        lines.extend(f"{i}. {fact}" for i, fact in enumerate(facts, 1))
    return "\n".join(lines)


def call(client, model, content):
    body = {"model": model, "messages": [{"role": "system", "content": PROMPT}, {"role": "user", "content": content}],
            "response_format": {"type": "json_object"}, "reasoning_effort": "low"}
    response = client.post("https://api.openai.com/v1/chat/completions", json=body, timeout=120)
    response.raise_for_status()
    data = response.json()
    usage = data.get("usage", {})
    cached = (usage.get("prompt_tokens_details") or {}).get("cached_tokens", 0)
    price = PRICES.get(model, (0, 0, 0))
    cost = ((usage.get("prompt_tokens", 0) - cached) * price[0] + cached * price[1]
            + usage.get("completion_tokens", 0) * price[2]) / 1e6
    return json.loads(data["choices"][0]["message"]["content"]), cost


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("runs", nargs="+")
    parser.add_argument("--judge", default="gpt-6-sol")
    args = parser.parse_args()
    queries = {q["id"]: q for q in json.loads(QUERIES.read_text())["queries"]}
    for query in queries.values():
        # Graded queries keep relevance in `grades`; the report reads `gold` and `also`.
        if "grades" in query:
            gold, relevant = gold_sets(query)
            query["gold"], query["also"] = gold, relevant
    meetings = json.loads((EVAL / "meetings.json").read_text())
    folders = {m["folder"]: key for key, m in meetings.items()}
    client = httpx.Client(headers={"Authorization": f"Bearer {os.environ['OPENAI_API_KEY']}"})
    spend = 0.0
    for run in args.runs:
        for model_dir in sorted(p for p in Path(run).iterdir() if p.is_dir()):
            paths = sorted(p for p in model_dir.glob("*.json") if not p.name.endswith(".judge.json"))
            records = [json.loads(p.read_text()) for p in paths]

            def verdict(pair):
                path, record = pair
                cache = path.with_suffix(".judge.json")
                if cache.exists():
                    cached = json.loads(cache.read_text())
                    if cached.get("version") == JUDGE_VERSION:
                        return cached, 0.0
                answer = (record.get("result") or {}).get("answer")
                if not answer or not answer.get("points"):
                    return None, 0.0
                result, cost = call(client, args.judge, judge_input(record, queries[record["id"]], meetings))
                result["judge"], result["cost"], result["version"] = args.judge, cost, JUDGE_VERSION
                cache.write_text(json.dumps(result, ensure_ascii=False, indent=1))
                return result, cost

            with ThreadPoolExecutor(6) as pool:
                verdicts = list(pool.map(verdict, zip(paths, records)))
            spend += sum(cost for _, cost in verdicts)
            report(model_dir.name, records, [v for v, _ in verdicts], queries, folders)
    print(f"\nJudge spend this run: ${spend:.3f}")


def report(model, records, verdicts, queries, folders):
    answerable = [(r, v) for r, v in zip(records, verdicts) if queries[r["id"]]["gold"]]
    no_answer = [(r, v) for r, v in zip(records, verdicts) if not queries[r["id"]]["gold"]]
    answered = [(r, v) for r, v in answerable if v]
    points = [(p, r) for r, v in answered for p in (v.get("points") or [])]
    written = [p for r, _ in answered for p in r["result"]["answer"]["points"]]
    facts = [f for r, v in answered if queries[r["id"]].get("facts") for f in (v.get("facts") or [])]
    def meeting_key(point):
        return folders.get(folder_name(point.get("meeting")))

    gold_meetings = [p for r, _ in answered for p in r["result"]["answer"]["points"]
                     if meeting_key(p) in set(queries[r["id"]]["gold"]) | set(queries[r["id"]].get("also", []))]
    share = lambda part, whole: len(part) / len(whole) if whole else float("nan")  # noqa: E731

    def rate(values):
        values = [v for v in values if v is not None]
        return f"{sum(1 for v in values if v) / len(values):.2f} ({len(values)})" if values else "—"
    print(f"## {model}\n")
    print("| Metric | Value |\n| --- | --- |")
    rows = [
        ("Answerable queries with an answer", f"{len(answered)} of {len(answerable)}"),
        ("No-answer queries without an answer", f"{sum(1 for r, v in no_answer if not v)} of {len(no_answer)}"),
        ("Points fully supported", f"{share([p for p, _ in points if p.get('support') == 'full'], points):.2f}"),
        ("Points partly supported", f"{share([p for p, _ in points if p.get('support') == 'partial'], points):.2f}"),
        ("Points unsupported", f"{share([p for p, _ in points if p.get('support') == 'none'], points):.2f}"),
        ("Leads supported", f"{share([v for _, v in answered if v.get('lead')], answered):.2f}"),
        ("Facts covered", f"{share([f for f in facts if f], facts):.2f} ({len(facts)} facts)"),
        ("Points about a gold or acceptable meeting", f"{share(gold_meetings, written):.2f}"),
        ("Latest state conveyed (labelled queries)", rate([v.get("latest") for r, v in answered if queries[r["id"]].get("latest")])),
        ("Stated dates correct", rate([v.get("dates") for _, v in answered])),
        ("Points per answer", f"{statistics.mean(len(r['result']['answer']['points']) for r, _ in answered):.1f}" if answered else "—"),
        ("Points over 30 words", f"{sum(1 for p in written if words(p.get('text', '')) > 30)} of {len(written)}"),
        ("Words per point (mean)", f"{statistics.mean(words(p.get('text', '')) for p in written):.1f}" if written else "—"),
        ("Citations per point (mean)", f"{statistics.mean(len(p.get('cite', [])) for p in written):.1f}" if written else "—"),
        ("Citations dropped by validation", str(sum(int((r.get("result") or {}).get("droppedCitations") or 0) for r in records))),
    ]
    for name, value in rows:
        print(f"| {name} | {value} |")
    print()
    for (point, record) in points:
        if point.get("support") != "full":
            print(f"- {record['id']} {point.get('support')}: {point.get('unsupported', '')}")
    missing = [r["id"] for r, v in answerable if not v and candidates(r, folders)]
    if missing:
        print(f"- Items without an answer: {', '.join(missing)}")
    print()


if __name__ == "__main__":
    main()
