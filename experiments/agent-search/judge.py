"""Judges Smart Search answers: citation support, fact coverage and format limits.

Usage: uv run --no-project --with httpx python experiments/agent-search/judge.py <run-dir> [--judge gpt-6-sol]
AGENT_EVAL_DIR and AGENT_EVAL_QUERIES select another evaluation, as for score.py. For queries with a
labelled `latest` state, the judge also checks the latest state and the stated dates. For queries with
reference `items`, it reports item recall: the share of current items the answer states, and answers
that state a superseded item as current. Graded query files also get a table per effort `tier`.
`--judge codex:<model>` runs the judge through the Codex CLI (`codex exec`) instead of the API; its
spend is reported as $0 because it is billed to the Codex plan. Otherwise reads OPENAI_API_KEY from the
environment. A run dir holds one folder per model with one JSON file
per query, written by the Swift harness with `"task": "smart"`. Verdicts are cached next to each
record as `<id>.judge.json`, so a rerun only judges new answers.
"""

import argparse
import hashlib
import json
import os
import re
import statistics
import subprocess
import sys
import tempfile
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
Other passages the assistant kept but didn't cite may follow. Count the distinct findings in all passages shown, cited
or not, that answer the search but that neither the lead nor any point states ("missed": a number, 0 when none).
When findings are missed, decide whether the answer says that more exists and where to find it ("acknowledged": true|false,
or null when nothing is missed).

If reference items are listed, mark each current item covered when the lead or a point states it; wording may differ,
but the same task, issue, decision or fact must be there, with its owner when the item names one ("items": [true|false, ...],
one per current item). Count the superseded items the answer presents as current ("stale": a number, 0 when none).

If a latest state is given, decide whether the answer conveys it without presenting an earlier state as current
("latest": true|false), and whether every date, weekday or relative time the answer states is correct for the
meetings it names ("dates": true|false, or null when the answer states none).

Reply with JSON only:
{"points": [{"support": "full|partial|none", "unsupported": "the unsupported claim, or empty"}],
 "lead": true|false, "facts": [true|false, ...], "items": [true|false, ...], "stale": 0, "missed": 0, "acknowledged": true|false|null, "latest": true|false|null, "dates": true|false|null}"""


def words(text):
    # Two CJK characters count as one word, a common approximation; other text splits on whitespace.
    cjk = len(re.findall(r"[\u4e00-\u9fff]", text))
    return round(cjk / 2) + len(re.sub(r"[\u4e00-\u9fff]", " ", text).split())


# Bump when the judge prompt or input changes; cached verdicts from another version are redone.
JUDGE_VERSION = 8


def point_folders(point, passages):
    """Meeting folder names of a point: its `meeting` in older records, else its cited passages' paths."""
    if point.get("meeting"):
        return [name] if (name := folder_name(point["meeting"])) else []
    names = []
    for label in point.get("cite", []):
        name = folder_name((passages.get(label) or {}).get("path"))
        if name and name not in names:
            names.append(name)
    return names


def reference_items(query):
    """A reference answer's items, split by status; the judge scores recall over current items only."""
    items = query.get("items") or []
    return ([i for i in items if i.get("status", "current") != "superseded"],
            [i for i in items if i.get("status") == "superseded"])


def item_line(item):
    owner = f" (owner: {item['owner']})" if item.get("owner") else ""
    return f"{item.get('text', '')}{owner}"


def judge_input(record, query, meetings):
    answer = (record.get("result") or {}).get("answer") or {}
    passages = record.get("passages") or {}
    lines = [f"Search: {query['query']}", f"Lead: {answer.get('lead', '')}"]
    by_folder = {m["folder"]: m for m in meetings.values()}
    for number, point in enumerate(answer.get("points", []), 1):
        # The app shows each point's meetings (a heading in older answers, dated chips now),
        # so the judge sees their titles and dates too.
        named = [by_folder[name] for name in point_folders(point, passages) if name in by_folder]
        heading = "".join(f" (meeting: {m['title']}, {m['date']})" for m in named)
        lines.append(f"\nPoint {number}{heading}: {point.get('text', '')}")
        for label in point.get("cite", []):
            passage = passages.get(label) or {}
            # Each citation names its own meeting, so a point citing several stays attributable.
            source = by_folder.get(folder_name(passage.get("path")) or "")
            where = f" ({source['title']}, {source['date']})" if source else ""
            lines.append(f"  [{label}]{where} {(passage.get('text') or '(not found)')[:3000]}")
    # Kept passages the answer didn't cite: what the agent judged useful, so a complete answer
    # states what in them answers the search.
    cited = {label for point in answer.get("points", []) for label in point.get("cite", [])}
    uncited = [k["label"] for k in record.get("kept") or [] if k.get("label") not in cited]
    if uncited:
        lines.append("\nOther kept passages:")
        lines.extend(f"  [{label}] {((passages.get(label) or {}).get('text') or '(not found)')[:3000]}"
                     for label in uncited)
    current, superseded = reference_items(query)
    if current:
        lines.append("\nCurrent reference items:")
        lines.extend(f"{i}. {item_line(item)}" for i, item in enumerate(current, 1))
    if superseded:
        lines.append("\nSuperseded items (earlier states; wrong if presented as current):")
        lines.extend(f"- {item_line(item)}" for item in superseded)
    if query.get("latest"):
        lines.append(f"\nLatest state (labelled): {query['latest']}")
    facts = query.get("facts", [])
    if facts:
        lines.append("\nFacts:")
        lines.extend(f"{i}. {fact}" for i, fact in enumerate(facts, 1))
    return "\n".join(lines)


def call(client, model, content):
    if model.startswith("codex:"):
        return call_codex(model.removeprefix("codex:"), content), 0.0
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


def call_codex(model, content):
    # A fresh, read-only, ephemeral session per verdict, so judgments stay independent.
    with tempfile.TemporaryDirectory() as folder:
        out = Path(folder) / "verdict.json"
        prompt = f"{PROMPT}\n\nDo not run tools. Judge only the input below.\n\n{content}"
        subprocess.run(
            ["codex", "exec", "-m", model, "-c", 'model_reasoning_effort="low"', "-s", "read-only",
             "--ephemeral", "--skip-git-repo-check", "-C", folder, "-o", str(out), "-"],
            input=prompt, text=True, capture_output=True, timeout=600, check=True)
        text = out.read_text().strip()
    # Tolerate a fenced reply; the verdict is the outermost JSON object.
    return json.loads(text[text.index("{"):text.rindex("}") + 1])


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
    client = None if args.judge.startswith("codex:") else httpx.Client(
        headers={"Authorization": f"Bearer {os.environ['OPENAI_API_KEY']}"})
    spend = 0.0
    for run in args.runs:
        for model_dir in sorted(p for p in Path(run).iterdir() if p.is_dir()):
            paths = sorted(p for p in model_dir.glob("*.json") if not p.name.endswith(".judge.json"))
            records = [json.loads(p.read_text()) for p in paths]

            def verdict(pair):
                path, record = pair
                cache = path.with_suffix(".judge.json")
                answer = (record.get("result") or {}).get("answer")
                if not answer or not answer.get("points"):
                    return None, 0.0
                # The verdict is reused only for the same input: a rerun into the same folder or a
                # changed reference answer must be judged again.
                prompt = judge_input(record, queries[record["id"]], meetings)
                digest = hashlib.sha256(prompt.encode()).hexdigest()
                if cache.exists():
                    cached = json.loads(cache.read_text())
                    if (cached.get("version"), cached.get("judge"), cached.get("input")) == (
                            JUDGE_VERSION, args.judge, digest):
                        return cached, 0.0
                result, cost = call(client, args.judge, prompt)
                result["judge"], result["cost"], result["version"] = args.judge, cost, JUDGE_VERSION
                result["input"] = digest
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
    def about_gold(point, record):
        accepted = set(queries[record["id"]]["gold"]) | set(queries[record["id"]].get("also", []))
        keys = {folders.get(name) for name in point_folders(point, record.get("passages") or {})}
        return bool(keys & accepted)

    answerable_items = [(r, v) for r, v in answerable if reference_items(queries[r["id"]])[0]]
    gold_meetings = [p for r, _ in answered for p in r["result"]["answer"]["points"] if about_gold(p, r)]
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
        ("Answers that acknowledge left-out findings", rate([v.get("acknowledged") for _, v in answered if int(v.get("missed") or 0) > 0])),
        ("Findings left out (mean per answer)", f"{statistics.mean(int(v.get('missed') or 0) for _, v in answered):.2f}" if answered else "—"),
        ("Points about a gold or acceptable meeting", f"{share(gold_meetings, written):.2f}"),
        ("Item recall (answered; current items)", item_recall(answered, queries)),
        ("Item recall (all queries with items; no answer = 0)", item_recall(answerable_items, queries)),
        ("Answers stating a superseded item as current", rate([int(v.get("stale") or 0) > 0 for r, v in answered if reference_items(queries[r["id"]])[1]])),
        ("Latest state conveyed (labelled queries)", rate([v.get("latest") for r, v in answered if queries[r["id"]].get("latest")])),
        ("Stated dates correct", rate([v.get("dates") for _, v in answered])),
        ("Points per answer", f"{statistics.mean(len(r['result']['answer']['points']) for r, _ in answered):.1f}" if answered else "—"),
        ("Points over 30 words", f"{sum(1 for p in written if words(p.get('text', '')) > 30)} of {len(written)}"),
        ("Words per answer (mean)", f"{statistics.mean(words(r['result']['answer'].get('lead', '')) + sum(words(p.get('text', '')) for p in r['result']['answer']['points']) for r, _ in answered):.0f}" if answered else "—"),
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
    if any("tier" in queries[r["id"]] for r in records):
        print(tier_table(records, verdicts, queries))
    missing = [r["id"] for r, v in answerable if not v and candidates(r, folders)]
    if missing:
        print(f"- Items without an answer: {', '.join(missing)}")
    print()


def item_share(record, verdict, query):
    """Share of current reference items the answer states; an answerable query without an answer scores 0."""
    current = reference_items(query)[0]
    if not current:
        return None
    marks = (verdict or {}).get("items") or []
    return sum(1 for m in marks[:len(current)] if m) / len(current)


def item_recall(pairs, queries):
    values = [v for r, verdict in pairs if (v := item_share(r, verdict, queries[r["id"]])) is not None]
    return f"{statistics.mean(values):.2f} ({len(values)})" if values else "—"


def tier_table(records, verdicts, queries):
    """Answer quality per effort tier: item recall counts unanswered answerable queries as 0."""
    lines = ["| Tier | Queries | Answered | Item recall | Facts covered | Latest state | Points fully supported | Stale answers | No-answer without an answer |",
             "| --- |" + " --- |" * 8]
    pairs = list(zip(records, verdicts))
    for tier in sorted({queries[r["id"]].get("tier") for r in records}, key=str):
        group = [(r, v) for r, v in pairs if queries[r["id"]].get("tier") == tier]
        answerable = [(r, v) for r, v in group if queries[r["id"]]["gold"]]
        answered = [(r, v) for r, v in answerable if v]
        facts = [f for r, v in answered if queries[r["id"]].get("facts") for f in (v.get("facts") or [])]
        points = [p for _, v in answered for p in (v.get("points") or [])]
        latest = [v.get("latest") for r, v in answered if queries[r["id"]].get("latest") and v.get("latest") is not None]
        empty = [r for r, v in group if not queries[r["id"]]["gold"]]
        lines.append("| {} | {} | {} | {} | {} | {} | {} | {} | {} |".format(
            tier, len(group), len(answered), item_recall(answerable, queries),
            f"{sum(facts) / len(facts):.2f}" if facts else "—",
            f"{sum(latest) / len(latest):.2f}" if latest else "—",
            f"{sum(1 for p in points if p.get('support') == 'full') / len(points):.2f}" if points else "—",
            sum(1 for _, v in answered if int(v.get("stale") or 0) > 0),
            f"{sum(1 for r, v in group if not queries[r['id']]['gold'] and not v)} of {len(empty)}" if empty else "—"))
    return "\n".join(lines) + "\n"


if __name__ == "__main__":
    main()
