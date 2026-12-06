"""Builds a synthetic Gday Meetings library and a labelled query set for the agent search evaluation.

All names, meetings and passages are invented. Output is deterministic for a given seed.

Usage: uv run --no-project python experiments/agent-search/generate_library.py [output-dir]
Default output: tmp/agent-core/eval/library and tmp/agent-core/eval/queries.json
"""

import json
import random
import sys
import uuid
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OUT = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "tmp/agent-core/eval"
REFERENCE = datetime(2001, 1, 1, tzinfo=timezone.utc)
rng = random.Random(20261206)

PEOPLE = {
    "dana": "Dana Whitfield", "marcus": "Marcus Oyelaran", "priya": "Priya Raman", "leo": "Leo Fontaine",
    "sam": "Sam Okafor", "ingrid": "Ingrid Solberg", "tomas": "Tomás Ibarra", "wei": "Wei Zhang",
    "fang": "王芳", "lei": "李磊", "chen": "陈静", "hao": "刘浩",
}
TAGS = {"hiring": "Hiring", "pricing": "Pricing", "launch": "Launch", "incident": "Incident", "design": "Design",
        "finance": "Finance", "board": "Board", "cn": "中国团队", "personal": "Personal"}


def uid(key):
    return uuid.uuid5(uuid.NAMESPACE_URL, "gday-agent-eval/" + key)


def base36(value):
    digits = "0123456789abcdefghijklmnopqrstuvwxyz"
    number = value.int
    out = ""
    while True:
        number, rest = divmod(number, 36)
        out = digits[rest] + out
        if number == 0:
            return out


# Each scenario: key, title, date, tags, language, summary, notes, transcript [(person, text)].
# Scenarios carry the facts queries ask about; fillers add realistic distractors.
SCENARIOS = [
    ("pricing-debate", "Q4 packaging review", "2026-09-17", ["pricing"], "en",
     "## Decisions\n\n- Keep the Team plan at $12 per seat.\n- Revisit the usage-based add-on in January.\n\n## Open questions\n\n- Whether annual discounts cannibalize upgrades.",
     "Tense discussion. Marcus pushed back hard on usage pricing.",
     [("dana", "Let's settle the per-seat number for the Team plan today."),
      ("marcus", "Honestly I think usage-based billing would be a disaster for our smaller customers."),
      ("priya", "The data says heavy users subsidize everyone else right now."),
      ("marcus", "I don't care what the spreadsheet says, people hate surprise invoices."),
      ("dana", "Okay, this is getting heated. Let's keep twelve dollars per seat and park usage billing."),
      ("priya", "Fine, but I want it back on the agenda in January."),
      ("leo", "I'll model the annual discount so we can see if it eats into upgrades.")]),
    ("launch-retro", "Bluefin launch retrospective", "2026-10-08", ["launch"], "en",
     "## What went well\n\n- Launch day traffic held up.\n\n## What to change\n\n- Start the press list earlier.\n- Ship risky features behind a flag.",
     "Dana: next time ship it behind a flag.",
     [("dana", "Overall the Bluefin launch went better than I feared."),
      ("dana", "My main lesson: ship it behind a flag, so we can turn things off without a hotfix."),
      ("sam", "Support tickets doubled on day one but most were about the new export button."),
      ("ingrid", "The press list was finalized two days late, that hurt coverage."),
      ("dana", "Agreed. Next launch, press list locks a week before."),
      ("leo", "Server costs were eleven percent over forecast during launch week.")]),
    ("launch-plan", "Bluefin launch go/no-go", "2026-09-29", ["launch"], "en",
     "## Decision\n\n- Go for October 1 launch.\n- Dana owns the launch checklist.",
     "Checklist owner: Dana. Rollback plan reviewed.",
     [("dana", "I've gone through the launch checklist twice, everything is green except the help center."),
      ("sam", "Help center articles will be done Wednesday morning."),
      ("tomas", "Rollback plan is tested, we can revert in under ten minutes."),
      ("dana", "Then I'm a go for October first. Does anyone object?"),
      ("marcus", "No objection, but let's keep the pricing page unchanged until after launch.")]),
    ("db-incident", "INC-4471 database outage review", "2026-10-21", ["incident"], "en",
     "## Timeline\n\n- 09:12 primary database stopped accepting writes.\n- 09:58 failover completed.\n\n## Actions\n\n- Add disk space alerts at 80%.\n- Tomás to write the runbook.",
     "Root cause: disk full on primary. Customer impact 46 minutes.",
     [("tomas", "INC-4471: the primary database ran out of disk at 09:12 and stopped accepting writes."),
      ("sam", "Customers were really upset, we got over two hundred tickets in an hour."),
      ("tomas", "Failover finished at 09:58. Total write outage was forty-six minutes."),
      ("ingrid", "Why didn't we get an alert before the disk filled up?"),
      ("tomas", "The alert threshold was 95 percent, which was too late. I'll move it to 80."),
      ("tomas", "I'll also write a runbook for manual failover.")]),
    ("cache-incident", "INC-4502 stale cache follow-up", "2026-11-04", ["incident"], "en",
     "## Summary\n\n- Stale prices shown for 3 hours after a cache config change.\n- Add cache purge to the deploy checklist.",
     "Minor incident, no data loss.",
     [("tomas", "INC-4502 was smaller: the CDN served stale prices for about three hours."),
      ("marcus", "Some customers saw last quarter's prices, which is embarrassing for the pricing team."),
      ("tomas", "We'll add a cache purge step to the deploy checklist.")]),
    ("design-onboarding", "Onboarding flow design review", "2026-09-10", ["design"], "en",
     "## Decisions\n\n- Drop the tutorial video.\n- Replace it with three inline tips.\n\n## Disagreement\n\n- Priya and Marcus disagreed on whether to require workspace setup first.",
     "Video completion was 9%. Inline tips prototype by Leo.",
     [("priya", "The tutorial video has a nine percent completion rate. Nobody watches it."),
      ("marcus", "I still think forcing workspace setup first is the right call."),
      ("priya", "I disagree, forcing setup first is why people drop off on day one."),
      ("leo", "What if we drop the video and add three inline tips instead?"),
      ("priya", "Yes. Let's drop the tutorial video."),
      ("marcus", "Okay on the video, but I'm not convinced about skipping setup.")]),
    ("design-icons", "Icon set refresh", "2026-10-15", ["design"], "en",
     "## Decisions\n\n- Adopt rounded icon style.\n- Leo to deliver 40 icons by November.",
     "Rounded style won the hallway test 7 to 2.",
     [("leo", "The rounded icons won the hallway test seven to two."),
      ("priya", "Rounded fits the new onboarding tips better too."),
      ("leo", "I'll deliver forty icons by mid November.")]),
    ("hiring-backend", "Backend engineer hiring sync", "2026-11-12", ["hiring"], "en",
     "## Candidates\n\n- Two candidates moving to onsite.\n- Offer target: before December 15.",
     "Wei is the hiring manager.",
     [("wei", "We have two strong backend candidates moving to onsite interviews."),
      ("ingrid", "Recruiting can schedule onsites the week of November 24."),
      ("wei", "I'd like an offer out before December fifteenth."),
      ("sam", "Please include a support rotation question, it's part of the job.")]),
    ("hiring-design", "Product designer hiring debrief", "2026-11-19", ["hiring", "design"], "en",
     "## Decision\n\n- Extend an offer to the second candidate.\n\n## Notes\n\n- Portfolio review was the deciding factor.",
     "Strong portfolio, weaker whiteboard.",
     [("priya", "The second candidate's portfolio was the strongest I've seen this year."),
      ("leo", "Their whiteboard exercise was weaker, but I think that's nerves."),
      ("priya", "I vote we extend an offer."),
      ("ingrid", "I'll prepare the offer letter tomorrow.")]),
    ("hiring-plan-oct", "2027 headcount planning", "2026-10-02", ["hiring", "finance"], "en",
     "## Plan\n\n- Six new roles in 2027: 3 engineering, 1 design, 1 support, 1 sales.\n- Finance approval pending.",
     "Headcount request goes to the board in October.",
     [("ingrid", "The 2027 plan asks for six new roles."),
      ("leo", "Finance can support six if revenue stays on forecast."),
      ("dana", "Engineering needs three of those to hit the roadmap."),
      ("ingrid", "We'll take the headcount request to the board prep on October fourteenth.")]),
    ("board-prep", "Board meeting prep", "2026-10-14", ["board", "finance"], "en",
     "## Agenda\n\n- Revenue update.\n- 2027 headcount request.\n- Bluefin launch results.\n\n## Owners\n\n- Leo: revenue slides. Dana: launch slides.",
     "Board meets October 20.",
     [("leo", "Revenue is four percent ahead of plan for the quarter."),
      ("dana", "I'll present the Bluefin launch results, including the support spike."),
      ("ingrid", "The headcount request is the main ask for the board."),
      ("leo", "Let's keep the deck under fifteen slides.")]),
    ("budget-cut", "Marketing budget cut", "2026-11-06", ["finance"], "en",
     "## Decision\n\n- Cut paid ads by 30% for Q1.\n- Keep conference sponsorships.",
     "Leo presented three options.",
     [("leo", "We need to cut Q1 marketing by about thirty percent."),
      ("ingrid", "I'd cut paid ads before touching conferences, conferences bring our best leads."),
      ("leo", "Agreed, paid ads take the full thirty percent cut.")]),
    ("office-move", "Office relocation options", "2026-08-20", ["finance"], "en",
     "## Options\n\n- Stay and renew lease.\n- Move to the Harbor Street building.\n\n## Decision\n\n- Tour Harbor Street in September.",
     "Lease ends March 2027.",
     [("ingrid", "Our lease ends in March, so we need to decide about moving soon."),
      ("leo", "The Harbor Street building is cheaper per desk but farther from the train."),
      ("sam", "Half the support team commutes by train, that matters."),
      ("ingrid", "Let's tour Harbor Street in September before deciding.")]),
    ("one-on-one", "Dana / Sam weekly", "2026-11-25", ["personal"], "en",
     "## Notes\n\n- Sam wants to lead the support tooling project.\n- Dana to discuss promotion timeline in January.",
     "Career conversation.",
     [("sam", "I'd like to lead the support tooling project next quarter."),
      ("dana", "I think you're ready. Let's talk about the promotion timeline in January."),
      ("sam", "Also, the launch week was exhausting, I'd like a quieter December.")]),
    ("customer-acme", "Northwind Logistics renewal call", "2026-11-17", [], "en",
     "## Outcome\n\n- Northwind renews for 2 years at a 10% discount.\n- They asked for SSO by Q2.",
     "Contract code NW-2027-118.",
     [("marcus", "Northwind is ready to renew for two years if we can do ten percent off."),
      ("dana", "SSO is their main feature request, they want it by Q2."),
      ("marcus", "I'll send the contract, reference NW-2027-118.")]),
    ("cn-budget", "预算削减讨论", "2026-11-10", ["cn", "finance"], "zh",
     "## 决定\n\n- 第一季度差旅预算削减百分之二十。\n- 培训预算保持不变。",
     "王芳主持。",
     [("fang", "第一季度我们需要把差旅预算削减百分之二十。"),
      ("lei", "培训预算能不能不动？新人很需要培训。"),
      ("fang", "可以，培训预算保持不变，只削减差旅。"),
      ("chen", "我会更新预算表，周五前发给大家。")]),
    ("cn-hiring", "上海团队招聘进展", "2026-11-20", ["cn", "hiring"], "zh",
     "## 进展\n\n- 前端工程师已发出两份录用通知。\n- 测试工程师岗位还在面试。",
     "刘浩负责招聘。",
     [("hao", "前端工程师我们已经发出两份录用通知。"),
      ("fang", "测试工程师的面试进展怎么样？"),
      ("hao", "还在第二轮，下周应该能确定人选。"),
      ("fang", "招聘的时候请多关注候选人的沟通能力。")]),
    ("cn-okr", "Q3 OKR 复盘", "2026-10-09", ["cn"], "zh",
     "## 结果\n\n- 完成率 72%。\n- 移动端性能目标未达成。\n\n## 下一步\n\n- Q4 重点：启动速度优化。",
     "Mixed Chinese and English meeting.",
     [("chen", "Q3 的 OKR 完成率是百分之七十二。"),
      ("lei", "移动端 performance 的目标没有达成，启动时间还是太慢。"),
      ("wei", "Q4 我们应该把 startup time 作为第一优先级。"),
      ("chen", "同意，启动速度优化放在 Q4 第一位。")]),
    ("cn-launch", "海外发布本地化", "2026-09-24", ["cn", "launch"], "zh",
     "## 决定\n\n- Bluefin 中文版延后两周发布。\n- 翻译质量需要人工复核。",
     "本地化问题较多。",
     [("lei", "Bluefin 的中文翻译还有很多问题，机器翻译不够准确。"),
      ("fang", "那中文版延后两周发布吧。"),
      ("chen", "我来安排人工复核翻译。"),
      ("wei", "Dana 那边英文版照常十月一日发布。")]),
    ("security-review", "SSO and security roadmap", "2026-11-26", [], "en",
     "## Plan\n\n- SAML SSO in Q2 2027.\n- Pen test scheduled for February.",
     "Driven by Northwind request.",
     [("tomas", "SAML SSO is feasible for Q2 if we start in January."),
      ("dana", "Northwind made it a condition of their renewal, so it's committed."),
      ("tomas", "We also need the annual pen test, I've booked it for February.")]),
    ("offsite", "Team offsite planning", "2026-08-27", [], "en",
     "## Plan\n\n- Offsite in the mountains, October 22-23.\n- Theme: product strategy 2027.",
     "Budget approved by Leo.",
     [("ingrid", "The offsite will be October twenty-second and twenty-third in the mountains."),
      ("dana", "Let's make product strategy for 2027 the theme."),
      ("leo", "Budget is approved, keep it under fifteen thousand.")]),
    ("pricing-followup", "Usage add-on revisit", "2026-11-30", ["pricing"], "en",
     "## Decisions\n\n- Pilot the usage add-on with 20 customers in February.",
     "Calmer than September.",
     [("priya", "As promised, usage billing is back on the agenda."),
      ("marcus", "I'm more open to it as an optional add-on, not a replacement."),
      ("dana", "Let's pilot the add-on with twenty customers in February.")]),
]

FILLER_TOPICS = [
    ("Weekly engineering standup", ["dana", "tomas", "wei", "sam"], "en",
     ["Yesterday I finished the export refactor.", "Today I'm reviewing pull requests.", "No blockers on my side.",
      "The build pipeline was slow again this morning.", "I'll pair with Tomás on the flaky tests."]),
    ("Support queue review", ["sam", "dana", "ingrid"], "en",
     ["Ticket volume is back to normal this week.", "Most tickets are about password resets.",
      "We should add a help article for exports.", "Response time median is four hours."]),
    ("Sales pipeline review", ["marcus", "leo", "dana"], "en",
     ["Pipeline is healthy for next quarter.", "Two enterprise deals are in legal review.",
      "We lost one deal on price to a competitor.", "Marketing qualified leads are up."]),
    ("Design critique", ["priya", "leo", "marcus"], "en",
     ["The settings page feels cluttered.", "Let's try a two-column layout.", "Color contrast fails on the dark theme.",
      "I'll mock up two alternatives by Friday."]),
    ("Finance monthly close", ["leo", "ingrid"], "en",
     ["Monthly close is on schedule.", "Cloud costs were slightly above budget.", "Accounts receivable look fine.",
      "Payroll changes go in next week."]),
    ("周会", ["fang", "lei", "chen", "hao"], "zh",
     ["这周主要在修复移动端的问题。", "测试环境又不稳定了。", "下周开始做性能测试。", "文档已经更新到最新版本。"]),
    ("Product roadmap sync", ["dana", "priya", "wei"], "en",
     ["Roadmap for Q1 is mostly locked.", "Search improvements are the top request.", "We need to cut one feature from Q1.",
      "Mobile offline mode moves to Q2."]),
    ("All hands", ["ingrid", "dana", "leo", "marcus", "sam"], "en",
     ["Welcome to the new folks who joined this month.", "Revenue is on track.", "Reminder: holiday schedule is posted.",
      "Thanks to everyone who helped with customer calls."]),
]


def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def stamp(date):
    moment = datetime.fromisoformat(date + "T10:00:00+00:00")
    return (moment - REFERENCE).total_seconds()


def make_meeting(library, key, title, date, tags, people_keys, summary, notes, lines, language):
    meeting_id = uid("meeting/" + key)
    folder = date.replace("-", "") + "_" + base36(meeting_id)
    speakers = {}
    for person in dict.fromkeys(p for p, _ in lines):
        speakers[person] = {"id": str(uid(f"speaker/{key}/{person}")), "label": f"Speaker {len(speakers) + 1}",
                            "track": "mixed", "providerName": "Synthetic", "personID": str(uid("person/" + person))}
    rows, time = [], 0.0
    for person, text in lines:
        duration = round(4 + len(text) / (6 if language == "en" else 3), 1)
        rows.append({"id": str(uid(f"row/{key}/{time}")), "start": time, "end": round(time + duration, 1),
                     "text": text, "speaker": speakers[person]["label"], "speakerID": speakers[person]["id"]})
        time = round(time + duration + rng.uniform(0.5, 3), 1)
    base = library / "meetings" / folder
    write(base / "metadata.json", json.dumps({
        "id": str(meeting_id), "title": title, "createdAt": stamp(date), "duration": time,
        "personIDs": [str(uid("person/" + p)) for p in people_keys], "tagIDs": [str(uid("tag/" + t)) for t in tags],
        "audioFiles": ["audio.opus"], "summary": summary.split("\n")[2][:80] if summary else ""}, ensure_ascii=False))
    write(base / "content.json", json.dumps({"language": language, "speakers": list(speakers.values()),
                                             "todos": []}, ensure_ascii=False))
    write(base / "transcript.jsonl", "".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows))
    if summary:
        write(base / "summary.md", f"# {title}\n\n{summary}\n")
    write(base / "notes.md", notes + "\n")
    (base / "audio.opus").write_bytes(b"OggS" + bytes(64))
    return {"key": key, "id": str(meeting_id), "folder": folder, "title": title, "date": date, "tags": tags,
            "people": people_keys, "rows": rows}


def main():
    library = OUT / "library"
    if library.exists():
        import shutil
        shutil.rmtree(library)
    library.mkdir(parents=True)
    # AGENTS.md is written by the Swift harness with the app's own generator (AgentGuides.ensure).
    write(library / "settings.json", json.dumps({"providers": [{"key": "openai", "name": "Synthetic AI"}]}))
    for key, name in PEOPLE.items():
        write(library / "people" / f"{uid('person/' + key)}.json",
              json.dumps({"id": str(uid("person/" + key)), "name": name, "tagIDs": []}, ensure_ascii=False))
    for key, name in TAGS.items():
        write(library / "tags" / f"{uid('tag/' + key)}.json",
              json.dumps({"id": str(uid("tag/" + key)), "name": name, "isExcluded": key == "personal"},
                         ensure_ascii=False))
    meetings = {}
    for key, title, date, tags, language, summary, notes, lines in SCENARIOS:
        people = list(dict.fromkeys(p for p, _ in lines))
        meetings[key] = make_meeting(library, key, title, date, tags, people, summary, notes, lines, language)
    # Fillers: recurring meetings between August and November.
    for index in range(40):
        title, people, language, pool = FILLER_TOPICS[index % len(FILLER_TOPICS)]
        month = 8 + index % 4
        day = 1 + (index * 7) % 27
        date = f"2026-{month:02d}-{day:02d}"
        lines = [(rng.choice(people), rng.choice(pool)) for _ in range(rng.randint(5, 9))]
        summary = "## Notes\n\n- " + lines[0][1] + "\n- " + lines[-1][1]
        key = f"filler-{index:02d}"
        meetings[key] = make_meeting(library, key, title, date, [], people, summary if index % 5 else "",
                                     "Routine meeting.", lines, language)
    (OUT / "meetings.json").write_text(json.dumps(
        {k: {kk: v for kk, v in m.items() if kk != "rows"} for k, m in meetings.items()}, ensure_ascii=False,
        indent=1), encoding="utf-8")
    print(f"{len(meetings)} meetings in {library}")


if __name__ == "__main__":
    main()
