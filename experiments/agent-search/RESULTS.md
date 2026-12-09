---
title: Agent search evaluation results
date: 2026-12-09
status: complete
scope: experiment
---

# Agent search evaluation results

## Findings

Findings from the copy of a real library come first. Findings on the synthetic library follow as history; its scores sat near the ceiling, and Smart Search is now evaluated on the private dataset only.

- **gpt-6-sol costs 31 times as much as gpt-6-luna at low effort, for gains no larger than run-to-run variation; gpt-6-luna at low effort stays the default.** On 12 private-dataset queries covering every tier, gpt-6-sol (low effort) cost $0.29 per query against $0.009, and took a median of 50 seconds against 31–33. It found a gold meeting first in every answerable query (result MRR 1.00 against 0.85–0.90) and stated more reference items (item recall 0.17 against 0.05–0.07), but each gap comes from one to three queries, and gpt-6-luna at high effort matched it (result MRR 0.95–1.00, item recall 0.16–0.19). The latest state was conveyed in 3 of 6 labelled queries with gpt-6-sol and in none of 6 in either gpt-6-luna low run, a consistent direction on too few queries to settle.
- **Higher reasoning effort for gpt-6-luna costs 50–80% more and about 20–30 seconds per search, and high effort writes less faithful points.** Medium and high effort wrote 1.6–2.8 times as many output tokens. High effort stated more reference items than low in both runs (0.16–0.19 against 0.05–0.07), but only 45–56% of its points were fully supported, against 67–80% for every other run. That gap is larger than the difference between repeated runs (at most 0.11). Medium effort's quality stayed within run-to-run variation of low effort's, at nearly high effort's cost and time. Answer MRR was 0.90–1.00 for every configuration: the first or second point cited a gold meeting.
- **Smart Search now uses `v12.md`: answers have no point limit and state their scope.** v12 changes v7's answer lines: no "one point per meeting" or 5-point limit, one point per distinct finding, a lead that makes its scope clear, and "Write about what the meetings say, not about your search." It also adds v11's line on covering a topic across time. Over two runs each, retrieval didn't change (MRR 0.88–0.90 against 0.88–0.91). Answers grew from 2.0–2.1 to 2.4–2.5 points and from 83–87 to 115–117 words. Fact coverage (0.39–0.42 against 0.38–0.44) and latest state (0.37–0.41 against 0.32–0.39) moved within run-to-run variation, and fully supported points fell slightly (0.69–0.77 against 0.73–0.77). A query costs 14% more ($0.0077 against $0.0067) and the median run takes 26–27 seconds against 17–21. The output cap per turn now follows the context limit (4,000 tokens at the default, from 1,500), so a long answer isn't cut off.
- **Answers group findings into a few long points.** On a real search that asks for every open issue from one meeting, Claude, reading the meeting directly, listed 8 items. Over 4 runs, Smart Search wrote 1–4 points with v7 and 2–4 with v12, each packing several items into one point, though the best runs stated about 6 of the 8. The kept passages already held the items; the model compresses them. Two further lines changed little over 4 runs each: "one point per item the person would act on or check separately" (`v13.md`) and "Each point states one item" (`v14.md`), so neither is adopted.
- **The kept-passage tools, the Responses API at low effort and the full time context stay.** The kept-passage tools (a `commit` step, a per-request context limit, 24 turns) raised v7 to MRR 0.88–0.89 and nDCG@5 0.69–0.70 over two runs, from 0.77–0.84 and 0.64–0.66 on the previous tools. No run ended on a limit, and 75% of answer points were fully supported, against 62%. Runs now take about 8 turns instead of 4: the median run takes 18–20 seconds instead of 14–15, p90 50–51 seconds instead of 26–30, and a query costs $0.0066–0.0073 instead of $0.0032–0.0034.
- **Restoring reduced passages ended failed commits.** Results from a tool call stay visible for one turn, and the model often reads first and keeps later. At first `commit` refused passages already reduced to their labels: in each of four runs it failed in 27–33 of 105 searches, and the model reread the passages. In the first v7 run those searches took 13.9 turns against 5.6, and a median of 41 seconds against 15. `commit` now restores the saved text instead. Afterwards no commit failed in 41 searches, the slowest searches kept their first passage sooner (p90 from the first search 18–31 seconds against 28–39), and alias searches took 6.4–7.4 turns against 8.4–11.0. On 21 main-set searches, turns stayed at 8.3 against 8.5–8.7, and MRR was 0.92 against 0.87–0.89.
- **The first result appears about 9–14 seconds after the first search.** Results show only kept passages, and the first successful `commit` came at a median of 12.9–14.7 seconds in the full runs, when the first search with passages had returned at 2.3–2.6 seconds. Restoring reduced passages shortened the slow tail but not the median.
- **The leads line (`v10.md`) helps by less than run-to-run variation.** v10 adds one line to v7: "Treat names, renames, and related terms you find while reading as leads, and search for them too." Over two runs each, v10 reached MRR 0.90–0.93 against 0.88–0.89, and returned nothing for 6–7 of 9 no-answer searches against 5–6. Coverage didn't change (0.46–0.48), and v10 costs 20% more ($0.0084 per query). On 10 added searches that name a topic by an alias, v10 covered 61% and 54% of relevant meetings in two runs, against 48% and 47% for v7, and took longer (median 34–39 seconds against 25–28). The one judged pair favoured v10 on the latest state (60% against 47%) and v7 on support (3% unsupported points against 6%). With failed commits gone, v10's edge on alias searches shrank from 13 to 7 points of coverage.
- **The Responses API beats Chat Completions.** On the earlier tools, Chat Completions with reasoning off reached MRR 0.68 against 0.76 for the Responses API at low effort, and its first answer text arrived about 5 seconds later at the median. No reasoning (effort none) lowered MRR to 0.71. Medium effort matched low on retrieval and was slightly more faithful, but took about 4 seconds longer and cost 38% more.
- **Bounding tool output fixed most failed runs.** On the earlier tools, 15 of 105 low-effort runs ended on a limit and returned nothing. Ten were a library-wide `grep` that didn't return within 90 seconds; five used up the 100,000-token budget with long reads. With a fast grep that has a 20-second deadline, reads bounded to about 3,000 characters and search passages capped at 500 characters, limit endings fell to 8–9 and total-time p90 from 76 to 26–30 seconds. Quality held, at 0.6 more turns per run. Showing 10 passages per search instead of 20 didn't lower recall: coverage was 0.45–0.47 against 0.44 before.
- **A per-request context limit ended the token-limit endings.** On the previous tools, all 8–9 remaining limit endings ran out of a token budget summed over the run; in 3 of them one `grep` returned hundreds of thousands of characters after 2 turns. With the limit applied to each request and passages that weren't kept reduced to their labels, no run in 4 × 105 ended on a limit. The largest request of a run had a median of 17,600–19,900 input tokens (p90 33,000–38,000), similar to before, while runs went twice as deep. The fixed prefix (instructions and tool descriptions) fills about 35% of that request; grep, read and search results fill about 17–22% each.
- **Exact-text output now has a 2,000-token budget, and grep's share of each request fell by two thirds.** On the private dataset, grep output stayed in every later request and filled 18–21% of a run's largest request; one call returned a median of 5,200 estimated tokens, as much as a four-query search call. Grep now returns about 2,000 tokens (one search query's 10–15 passages). Many matches come back as counts per meeting, then lines spread across the top meetings, with a cursor for more. Grep's share of the largest request fell to 7%, and retrieval and answer quality held (MRR 0.93–0.95 against 0.94). Whole-run input didn't fall, because runs searched more and a few listed folders in their first turn. A size parameter defeated the budget: the model raised it in 44 of 46 calls, as it set the old line limit in 87% of calls, so the budget is fixed. Counting every match of a common term took most of the 20-second limit when 6 searches ran at once, so counting stops at 200 matching lines, newest meetings first, and a cursor past them counts the next 200.
- **None of the shorter instruction variants beat the current instructions.** Two runs of the same configuration differed by 0.07 MRR and 0.22 no-answer accuracy, which is larger than the retrieval gains of every variant.
  - **Dropping the grep line** made runs about 5 seconds faster to the first answer text (median 7.3 against 12.4–13.0 seconds). But 3 of 9 no-answer searches then returned a meeting, and one answer accepted the false premise of the search.
  - **Dropping "don't return loosely related meetings"** gave the best ranking (MRR 0.88, coverage 0.51). It was the least trustworthy: 5 of 9 no-answer searches returned meetings, 7% of answer points were unsupported, and the latest state was conveyed in 42% of searches.
  - **Loosening the answer limits** (no "one point per meeting", no 30-word guideline) didn't help topics that change across many meetings. Points per answer rose from 1.7–1.8 to 2.2, but fact coverage (0.39) and latest state (0.46) didn't improve. v12 later removed the limits for clearer, more complete answers, with the same small effect on these scores.
- **Topics that change across many meetings remain the main gap.** For these searches the agent returns about 2 meetings out of about 11 relevant ones, and the answer conveys the labelled latest state in 42–58% of them. The answer limits aren't the cause, because loosening them didn't help. The agent stops after finding the first few relevant meetings. Searches for a specific fact do well (nDCG@5 0.85–0.92). Twice as many turns didn't change this: with the kept-passage tools the agent lists 2.4 meetings out of 12.4 relevant ones, covering 21% of them, against 17–19% before.
- **The full time context makes answers correct about time, but its week boundary misleads.** On 31 time-sensitive and evolving searches, every date and relative time stated with the full context was correct, against 92% with plain dates or no time context. The latest state was conveyed in 58% of searches, against 56% and 43%. Retrieval differences between the three were within run-to-run variation. The relative phrases count weeks from Sunday. On a Sunday evening, "last Wednesday" therefore labelled the Wednesday four days earlier, and "上周三" (Wednesday of last week, counting Monday-start weeks) led the model to the wrong meeting.
- **The model rarely shows an early answer.** The `glance` tool, which shows a first cited answer while the search continues, was called once in about 1,000 runs. The instructions don't mention it, and adding a rule to force it was ruled out.
- **Plain-text endings are gone.** On the previous tools, about 1 run in 100 ended with a correct, cited answer written as text instead of a finish call, and the run returned no results. None of the 420 runs on the kept-passage tools did. Separately, 2 of those 420 runs failed because OpenAI flagged the request as a possible policy violation; the two queries differ and succeeded in the other runs.
- **Answers on real meetings are less fully supported than on the synthetic library.** With the app's configuration, 62–64% of answer points were fully supported by their cited passages, 31–32% partly and 6% unsupported. Answers covered about 42% of the labelled facts, against 90% on the synthetic library. Real transcripts state facts less directly than the invented ones.
- **gpt-6-luna is a good default for Smart search.** With the final design it finds the right meeting first in about 92% of queries and in the top 3 in 99%. It returns nothing for every no-answer query. A query costs about $0.0008 and takes about 6 seconds, in 2.7 turns. gpt-6.1-terra and gpt-6-sol are no more accurate on this set and cost 14–22 times as much. gpt-5.4-nano costs more than gpt-6-luna and is worse: it took 5.2 turns, precision dropped to 0.79, and it returned meetings for 1 of 4 no-answer queries.
- **On Chat Completions, native tools need `reasoning_effort: "none"` for gpt-6 and gpt-5.6 models.** These models reject function tools there unless reasoning is off (HTTP 400). The Responses API accepts tools with reasoning on, which is why it is now the default. Without it, the core falls back to JSON replies. That fallback works (MRR 0.99) but writes 60% more output tokens and is about 2 seconds slower.
- **Prompt caching needs byte-identical requests.** The first native runs had 0% cached input, because the request body encoded the tool list with unsorted dictionary keys. Sorting keys raised the cached share to 70% and cut cost per query from $0.0021 to $0.0008, with unchanged quality.
- **Listings that carry names answer structure questions.** Showing tags and people beside each meeting folder in `list` raised MRR on tag, people and date questions from 0.80 to 1.00. Before, the model had to join tag IDs across files.
- **Forgiving tool inputs reduce wasted calls.** Models often write `grep` patterns like `A|B` without `regex: true`. Treating `|` as alternatives in literal search cut zero-match greps from 63% to 44% for gpt-6-luna.
- **Finish must come alone, and be checkable.** A model sometimes sent `finish` in the same turn as a `grep` and ended the run before seeing the results. The loop now runs the other calls and asks for finish again. Separately, a model once mistyped a 25-character meeting folder ID (1 of about 1,200 candidates). Tasks can now validate the finish arguments, and errors go back to the model.
- **AGENTS.md and task instructions both help.** Without AGENTS.md, structure MRR fell to 0.90 and runs took 0.5 more turns. With minimal task instructions, precision fell from 0.97 to 0.94 and structure MRR to 0.80.
- **Smart Search answers stay faithful to their citations.** Across two runs of the app's Smart Search task (v5), a gpt-6-sol judge rated no answer point unsupported. 71% of points were fully supported, 29% partly, and 0% unsupported. Partly supported points state a detail, such as a quarter, a percentage or an owner, from a passage the model read but didn't cite. Answers covered 90% of the labelled facts, and every no-answer query returned neither meetings nor an answer.
- **Adding answers doesn't hurt retrieval.** With items and an answer in one finish call, MRR stayed at 0.99–1.00 and precision at 0.97–0.98. Cost rose from $0.0008 to $0.0010 per query, and median time from 5.9 to about 7.4 seconds, mainly from writing the answer (about 150 more output tokens).
- **Stricter attribution wording didn't help reliably.** An instruction that every fact must appear in a cited passage (v6) scored 0.81 and 0.68 fully supported over two runs, against 0.73 and 0.69 for v5. The difference is within run-to-run variation, and v6 made more tool calls, so the app keeps v5.
- **Citation validation rarely fires with labelled passages.** Short labels (`p12`) replaced folder IDs in citations. Across 522 citations in four runs, validation dropped none. 95–98% of answer points were about a gold or acceptable meeting.
- **The terse-output policy holds.** Every model averaged 160–350 output tokens per query over the whole run, against about 20,000 input tokens. Candidate reasons stayed at 4–8 words.

## References

- Yao et al., *ReAct: Synergizing Reasoning and Acting in Language Models* (2022): interleaving tool calls with model turns; the basis of the loop.
- OpenAI, *Function calling* and *Prompt caching* guides: parallel tool calls, and caching that matches an exact prompt prefix of at least 1,024 tokens. This explains why stable tool and system bytes matter.
- Anthropic, *Building effective agents* (2024) and *Writing effective tools for agents* (2025): few general tools over many narrow ones, high-signal tool responses, forgiving inputs, and evaluation-driven iteration.
- Gao et al., *Enabling Large Language Models to Generate Text with Citations* (ALCE, 2023): citation recall and precision, judged against the cited passages only. The support ratings here follow that definition.
- Es et al., *RAGAS: Automated Evaluation of Retrieval Augmented Generation* (2023): faithfulness as the share of answer claims supported by retrieved context.
- Zheng et al., *Judging LLM-as-a-Judge with MT-Bench and Chatbot Arena* (2023): strong models as judges agree well with people but share biases, such as leniency toward their own family's output.
- Robertson and Zaragoza, *The Probabilistic Relevance Framework: BM25 and Beyond* (2009), and Cormack et al., *Reciprocal Rank Fusion* (2009): the stand-in search ranking.

## Experiment setup

**Smart Search dataset.** From 2026-12-08, Smart Search is evaluated on one private dataset, kept on this Mac only in the ignored `private/` folder (layout and rebuilding in [README.md](README.md#private-smart-search-dataset)). It uses an APFS clone of the library taken on 2026-12-08, with 499 meetings, and fixes "now" to that morning in the Australia/Perth time zone. It has 160 queries in five effort tiers: lookups (38), single-meeting synthesis (25), cross-meeting synthesis (51), filters by person, date or order (25), and no answer or false premise (21). 120 queries came from the earlier real-library sets (the 105 queries, 10 alias and 3 follow-up searches, and 2 real overview searches); they keep their IDs and grades, and time-relative wording was moved to the new reference time. 22 are questions the person actually asked, taken from past assistant sessions and the app's search logs, and 18 were drafted from real meetings for the thinner tiers. By language: 76 English, 61 mixed Chinese and English, 23 Chinese. Each query has a complete reference answer: 1,023 current items in all (means of 1.8, 6.6, 11.7 and 7.3 per query in tiers 1–4) with owners, source meetings and times, plus 158 superseded items that a correct answer must not present as current. gpt-6.2-sol labelled every query through the Codex CLI at medium effort, reading full summaries and transcript ranges. Earlier grades changed only where a newer meeting changed the answer (2 grades). *Item recall* is the share of current reference items an answer states; an answerable query without an answer counts as 0. The exact-text budget comparison below uses 27 of these queries, and the model comparison 12.

**Agent core.** The Swift core in `Sources/GdayMeetings/Agent/`, unchanged between the harness and the app: a turn loop, the OpenAI-compatible client with streamed tool calls, and the tools `list`, `read`, `find`, `grep`, `search` and `finish`. The system message is the core rules, then the app-generated AGENTS.md, then the search task instructions (`instructions/v2.md` unless noted). Limits: 6 turns, 32 tool calls, 1,500 output tokens per turn, 90 seconds.

**Synthetic library (history).** Removed on 2026-12-09, with its generator, its queries and the harness's search stand-in; its results below remain as history. 62 invented meetings from August to November 2026: 22 scenario meetings with distinctive facts, 18 of them in English and 4 in Chinese (one mixes both languages), and 40 recurring filler meetings, 5 of them in Chinese. The library has 12 people with English and Chinese names, 9 tags, summaries, notes, and timed transcripts with speaker IDs resolved through `content.json`. No real meeting data was sent.

**Synthetic search backend (history).** Removed with the synthetic library. A stand-in for Quick search, because the Core ML embedding model isn't available to the test harness without the real library. Passages are 3-row transcript windows (stride 2), summaries and notes. The ranking fuses OpenAI `text-embedding-3-small` (256 dimensions) cosine similarity with BM25 (CJK characters and bigrams) by reciprocal rank (k = 60). This matches the app's fusion of local embeddings with BM25, but the embedding model differs.

**Smart Search task.** The app's `SmartSearchTask`, run unchanged through the harness with `"task": "smart"`. Tools label each passage they return (`p1`, `p2`, …). The finish call returns ranked `items` and an optional `answer`: one lead sentence and up to 5 points of about 30 words, each citing 1–3 labels. The app's check drops unknown folders and citations and trims to the limits. Problems go back to the model while turns remain; on the last turn the repaired answer is accepted. Instructions are `instructions/v5-answer.md`: v2 plus three answer lines. `v6-answer.md` replaces the last two lines with stricter attribution wording.

**Synthetic queries (history).** 51 labelled queries in 9 categories: vague (6), long multi-constraint (5), specific names, codes, dates and phrases (6), person and topic (5), structure, such as tags, people and dates (5), Chinese (4), mixed Chinese and English (4), no-answer (4), and hard multi-hop or indirect (12). Each query has gold meetings and optional acceptable extras. 28 queries also list 1–3 facts that a correct answer should state, such as “Writes were down for 46 minutes.”

**Real library copy.** An APFS clone of a person's library, used with their consent. It has 495 meetings from March to December 2026. About three quarters of the transcripts are mostly Chinese, and the rest are mostly English, often with English terms inside Chinese speech. Everything with real content stays in an ignored folder; this document reports aggregates only. Search uses the app's Quick Search over the clone's own index and local embedding model (granite97M), with batched multi-query search, exactly as Smart Search uses it. The clock is fixed at a Sunday evening in the Mac's time zone, so relative phrases resolve the same way in every run. Limits are the app defaults. On the earlier and final tools they were 6 turns, 32 tool calls, 90 seconds and 100,000 tokens summed over the run. The kept-passage tools allow 24 turns, 128 tool calls, 90 seconds and 100,000 tokens per request. Queries ran 4 at a time on the earlier tools and 8 at a time on later ones.

**Real-library queries.** 105 queries:

| Category | Queries |
| --- | --- |
| Topics that evolved across meetings (latest state, how something changed) | 19 |
| Vague or half-remembered | 13 |
| Real past searches from the library's search log | 13 |
| Specific facts or numbers | 12 |
| Person and topic | 10 |
| Decisions or action items | 10 |
| Time-relative ("last Friday", "前天", "上周三", "before the workshop") | 10 |
| Long multi-constraint | 8 |
| No answer | 9 |
| False premise | 1 |

By language: 53 English, 37 mixed Chinese and English, 15 Chinese. The categories exist only to cover the test set; the app's instructions name none of them.

They were built in four steps:
1. gpt-6-luna condensed each meeting's metadata and summary.
2. gpt-6-sol found 30 topics that changed across meetings, and wrote queries by type from the condensed records.
3. Candidate meetings were pooled from the query sources, a BM25 search over the clone and a gpt-6-luna pass over the whole catalog, about 23 per query.
4. gpt-6.1-terra graded each candidate from 0 to 3 and wrote 1–4 key facts and, where relevant, the latest state with its date. Grade 3 directly answers the search, 2 holds part of the answer, 1 shares the topic only, and 0 is unrelated.

A person spot-checked 12 sampled queries and corrected three time phrases and four labels. After the runs, meetings that agents returned but nobody had graded went to the same grader, which added 14 meetings graded 2 or 3. A second update after the kept-passage runs added 7 more. Every run is scored against these final labels. Answerable queries have on average 2.1 grade-3 and 5.3 grade-2-or-higher meetings. Answers can be checked against 313 key facts, and 41 queries have a labelled latest state.

**Alias queries.** 10 more searches, scored separately, each name a topic by one of its names while most answering meetings use another: a renamed project, a code name, an abbreviation, a Chinese or English name, or a nickname. gpt-6.1-terra found the topics in the catalog and wrote the searches (3 Chinese or mixed); they were pooled and graded the same way. They have on average 1.2 grade-3 and 2.9 grade-2-or-higher meetings. One search has a premise the labels don't fully support.

**Kept-passage tools.** The tools that later landed in the app. A `commit` tool keeps passages by label, each with what it adds. Passages from a tool call stay visible for the next turn; then those that weren't kept are reduced to their labels. Results show kept passages only, and answers may cite only kept passages. `list` output is capped, and the context limit applies to each request instead of the whole run. A later fix lets `commit` restore passages already reduced to their labels; runs after it are marked *fixed*. That build also kept the first word of excerpts and reserved room for the finish turn.

**Metrics.**
- *R@k*: the share of gold meetings among the first k returned candidates, averaged over answerable queries.
- *MRR* (*result MRR* where both appear): mean reciprocal rank of the first gold meeting among the agent's returned result items.
- *Answer MRR*: the same over the answer's points instead of its result items. For each answerable query, the reciprocal of the position of the first point that cites a passage from a gold meeting (grade 3, or grade 2 when a query has none), and 0 when no point does or there's no answer; averaged over answerable queries. Result MRR measures whether the right meeting heads the list; answer MRR measures whether the written overview leads with it. `score.py` computes it from the run records, with no judge.
- *Precision*: the share of returned candidates that are gold or acceptable, over queries with candidates.
- *No-answer empty*: the share of no-answer queries that returned no candidates.
- *Turns*, *calls*, *input and output tokens*: whole-run averages from the API's usage fields.
- *Seconds*: median wall time from start to finish, including network. Queries ran 6 at a time.
- *Cost*: from usage, with standard published prices read on 2026-12-06. Cached input is billed at the cached rate.
- *Point support*: `judge.py` sends a judge model (gpt-6-sol through the API, or gpt-5.6-sol through the Codex CLI for the v12 comparison) (reasoning effort low) the query, the lead, and each point with its meeting title and date and the exact text the agent saw under each cited label. The judge rates each point *fully supported* (every claim stated or directly implied by the cited passages), *partly supported* (the main claim is supported but a detail isn't), or *unsupported*.
- *Lead supported*: the judge's verdict that the cited passages of all points together support the lead.
- *Facts covered*: the share of labelled facts that the lead or a point states, over answers to queries with facts.
- *Words per point* and *words per answer*: whitespace words, with two CJK characters counted as one word. An answer's words include its lead.
- *Kept findings left out*: findings in passages the agent kept but didn't cite that answer the search and that neither the lead nor any point states, as counted by the judge, averaged over answers.

Metrics for the real library, which has graded labels:
- *R@k* (capped): grade-3 meetings among the first k results, divided by the smaller of k and the number of grade-3 meetings. A query with 6 grade-3 meetings can reach 1.0 at k = 3. When a query has no grade-3 meeting, grade 2 counts as gold.
- *nDCG@5*: discounted gain over the first 5 results, with gain 2^grade − 1 for grades 2 and 3, and none for grade 1.
- *Coverage*: the share of grade-2-and-up meetings returned anywhere in the results.
- *Precision*: the share of results graded 2 or 3. Results nobody graded count as not relevant, so precision is a lower bound; the number of such results is reported.
- *Limit endings*: runs stopped by a time, token or turn limit. Results are scored from the agent's finish items only, so these runs count as returning nothing. The app shows the passages they gathered.
- *Latest state conveyed*: the judge's verdict that the answer states the labelled latest state, without presenting an earlier state as current.
- *Dates correct*: the judge's verdict that every date, weekday and relative time the answer states fits the meetings it names.
- *First result*, *first answer text*, *total*: seconds from the start to the first result the app shows, to the first streamed answer text, and to the end of the run. The first result is the first search that returned passages, or with the kept-passage tools the first successful `commit`.
- *Largest request*: the input tokens of a run's largest model request, as reported by the API.

## Real library: API and reasoning effort

gpt-6-luna, the app's instructions (`instructions/v7.md`), full time context, 105 queries, one run each, on the earlier tools: unbounded reads, 20 passages per search, and a grep without a deadline. Scores use the labels after the pool update.

| API | Reasoning effort | R@1 | MRR | nDCG@5 | Coverage | Precision | No-answer empty | Limit endings | Turns | Input tokens | Output tokens | Cost per query |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Responses | low (app default) | 0.74 | 0.76 | 0.62 | 0.43 | 0.90 | 0.78 | 15 | 3.3 | 51,600 | 534 | $0.0032 |
| Responses | none | 0.69 | 0.71 | 0.59 | 0.42 | 0.91 | 1.00 | 23 | 3.3 | 55,000 | 502 | $0.0038 |
| Responses | medium | 0.76 | 0.76 | 0.61 | 0.41 | 0.92 | 0.89 | 21 | 3.2 | 58,900 | 881 | $0.0044 |
| Chat Completions | off | 0.67 | 0.68 | 0.58 | 0.44 | 0.89 | 1.00 | 26 | 2.9 | 54,000 | 524 | $0.0040 |

No-answer accuracy is noisy here, because a no-answer search that ends on a limit counts as empty.

Answers, judged by gpt-6-sol. Chat Completions wasn't judged.

| Reasoning effort | Answers (answerable) | Fully supported | Partly | Unsupported | Facts covered | Latest state conveyed | Dates correct | Points per answer |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| low | 83 of 96 | 0.64 | 0.31 | 0.06 | 0.44 | 0.44 (34) | 1.00 (73) | 2.0 |
| none | 79 of 96 | 0.67 | 0.29 | 0.04 | 0.43 | 0.53 (34) | 0.99 (67) | 2.0 |
| medium | 78 of 96 | 0.70 | 0.27 | 0.03 | 0.42 | 0.58 (33) | 0.98 (64) | 1.9 |

## Real library: tools and instructions

Responses API at low effort, full time context, 105 queries, on the final tools: grep with a fast matcher and a 20-second deadline, reads bounded to about 3,000 characters, and search passages capped at 500 characters, 10 per search. Each variant removes lines from `v7.md`. `v7 (b)` repeats `v7` to show run-to-run variation.

| Instructions | R@1 | MRR | nDCG@5 | Coverage | Precision | No-answer empty | Limit endings | Turns | Input tokens | Output tokens | Cost per query |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| v7 (app) | 0.74 | 0.77 | 0.64 | 0.45 | 0.91 | 1.00 | 9 | 3.9 | 55,900 | 574 | $0.0032 |
| v7 (b) | 0.80 | 0.84 | 0.66 | 0.46 | 0.89 | 0.78 | 8 | 4.0 | 58,900 | 610 | $0.0034 |
| Without the grep line (`v8-nogrep`) | 0.80 | 0.82 | 0.66 | 0.47 | 0.87 | 0.67 | 4 | 4.2 | 53,600 | 558 | $0.0029 |
| Also looser answer limits (`v9-nogrep-loose`) | 0.82 | 0.86 | 0.68 | 0.49 | 0.90 | 0.78 | 4 | 3.6 | 70,600 | 555 | $0.0053 |
| Also returning loosely related meetings (`v9-nogrep-noloose`) | 0.84 | 0.88 | 0.72 | 0.51 | 0.87 | 0.44 | 2 | 4.2 | 59,300 | 596 | $0.0035 |

The looser variant's higher cost comes from a lower cached share in that run (31%, against 53–58%). It isn't caused by the shorter prompt.

| Instructions | Answers (answerable) | No-answer without answer | Fully supported | Unsupported | Facts covered | Latest state conveyed | Dates correct | Points per answer |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| v7 (app) | 88 of 96 | 9 of 9 | 0.62 | 0.06 | 0.42 | 0.56 (36) | 0.99 (75) | 1.7 |
| Without the grep line | 88 of 96 | 6 of 9 | 0.58 | 0.05 | 0.41 | 0.53 (38) | 0.97 (71) | 1.8 |
| Also looser answer limits | 90 of 96 | 7 of 9 | 0.61 | 0.03 | 0.39 | 0.46 (37) | 0.99 (77) | 2.2 |
| Also returning loosely related meetings | 95 of 96 | 5 of 9 | 0.56 | 0.07 | 0.38 | 0.42 (40) | 0.98 (81) | 1.9 |

Latency in seconds (mean / median / p90). Queries ran 8 at a time on the final tools and 4 at a time on the earlier ones.

| Configuration | First result | First answer text | Total |
| --- | --- | --- | --- |
| Earlier tools, Responses low | 2.3 / 2.1 / 3.2 | 15.2 / 11.3 / 33.0 | 24.1 / 13.5 / 76.1 |
| Earlier tools, Chat Completions | 2.8 / 2.4 / 3.5 | 21.1 / 16.5 / 32.4 | 36.4 / 20.1 / 91.2 |
| Final tools, v7 (app) | 3.1 / 2.5 / 4.0 | 13.8 / 12.4 / 24.9 | 16.0 / 13.8 / 29.8 |
| Final tools, v7 (b) | 2.8 / 2.4 / 3.3 | 13.9 / 13.0 / 24.0 | 15.9 / 14.8 / 26.1 |
| Final tools, without the grep line | 2.7 / 2.1 / 3.4 | 9.2 / 7.3 / 15.7 | 10.8 / 9.9 / 18.0 |
| Final tools, looser answer limits | 2.8 / 2.3 / 4.2 | 9.1 / 8.1 / 13.5 | 10.7 / 9.5 / 16.4 |
| Final tools, loosely related meetings | 2.7 / 2.1 / 3.4 | 9.9 / 8.4 / 17.4 | 11.4 / 10.0 / 20.4 |

## Real library: kept passages and leads

Responses API at low effort, full time context, 105 queries, on the kept-passage tools. Each instruction file ran twice. `v10.md` is `v7.md` plus one line about names, renames and related terms as leads. The v7 rows on the final tools come from the previous section.

| Tools | Instructions | R@1 | MRR | nDCG@5 | Coverage | Precision | No-answer empty | Limit endings | Turns | Input tokens | Output tokens | Cost per query |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Final | v7 | 0.74 | 0.77 | 0.64 | 0.45 | 0.91 | 1.00 | 9 | 3.9 | 55,900 | 574 | $0.0032 |
| Final | v7 (b) | 0.80 | 0.84 | 0.66 | 0.46 | 0.89 | 0.78 | 8 | 4.0 | 58,900 | 610 | $0.0034 |
| Kept passages | v7 | 0.88 | 0.89 | 0.70 | 0.47 | 0.91 | 0.56 | 0 | 8.2 | 127,600 | 1,314 | $0.0066 |
| Kept passages | v7 (b) | 0.86 | 0.88 | 0.69 | 0.48 | 0.88 | 0.67 | 0 | 8.1 | 127,500 | 1,402 | $0.0073 |
| Kept passages | v10 | 0.92 | 0.93 | 0.73 | 0.48 | 0.93 | 0.78 | 0 | 8.4 | 147,200 | 1,384 | $0.0084 |
| Kept passages | v10 (b) | 0.85 | 0.90 | 0.70 | 0.46 | 0.88 | 0.67 | 0 | 8.1 | 147,700 | 1,349 | $0.0084 |

Answers from the first run of each, judged by gpt-6-sol:

| Tools | Instructions | Answers (answerable) | No-answer without answer | Fully supported | Unsupported | Facts covered | Latest state conveyed | Dates correct | Points per answer |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Final | v7 | 88 of 96 | 9 of 9 | 0.62 | 0.06 | 0.42 | 0.56 (36) | 0.99 (75) | 1.7 |
| Kept passages | v7 | 94 of 96 | 6 of 9 | 0.75 | 0.03 | 0.40 | 0.47 (40) | 0.94 (78) | 1.8 |
| Kept passages | v10 | 94 of 96 | 8 of 9 | 0.71 | 0.06 | 0.35 | 0.60 (40) | 0.99 (80) | 1.8 |

Latency in seconds (mean / median / p90), 8 queries at a time:

| Tools | Instructions | First result | First answer text | Total |
| --- | --- | --- | --- | --- |
| Final | v7 | 3.1 / 2.5 / 4.0 | 13.8 / 12.4 / 24.9 | 16.0 / 13.8 / 29.8 |
| Final | v7 (b) | 2.8 / 2.4 / 3.3 | 13.9 / 13.0 / 24.0 | 15.9 / 14.8 / 26.1 |
| Kept passages | v7 | 17.5 / 12.9 / 38.6 | 20.3 / 16.6 / 38.0 | 24.5 / 20.1 / 51.1 |
| Kept passages | v7 (b) | 18.2 / 13.8 / 33.8 | 21.7 / 16.6 / 41.2 | 25.9 / 18.1 / 50.4 |
| Kept passages | v10 | 18.3 / 13.0 / 37.2 | 23.0 / 17.6 / 40.9 | 26.6 / 21.9 / 55.3 |
| Kept passages | v10 (b) | 20.6 / 14.7 / 38.5 | 24.1 / 18.3 / 44.7 | 27.3 / 19.6 / 66.1 |

With the kept-passage tools, the first search with passages still returned at a median of 2.3–2.6 seconds. Results wait for the first `commit`, which came at turn 3 in a third of runs and after turn 6 in a third.

**Request size per turn.** Median input tokens of each request, first v7 run on the kept-passage tools. Fewer runs reach later turns: 105 at turn 3, 61 at turn 6, 24 at turn 12, 2 at turn 24.

| Turn | 1 | 2 | 3 | 4 | 6 | 8 | 12 | 16 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Input tokens (median) | 4,400 | 10,900 | 14,400 | 11,700 | 15,500 | 18,000 | 19,500 | 20,500 |

The request shrinks at turn 4 as passages that weren't kept are reduced to their labels, then grows slowly with kept passages and new results. A run's largest request:

| Tools | Instructions | Median | p90 | Max |
| --- | --- | --- | --- | --- |
| Final | v7 | 20,800 | 39,300 | 75,400 |
| Final | v7 (b) | 21,400 | 43,200 | 59,800 |
| Kept passages | v7 | 18,000 | 34,400 | 45,300 |
| Kept passages | v7 (b) | 17,600 | 33,400 | 60,400 |
| Kept passages | v10 | 18,200 | 38,400 | 56,600 |
| Kept passages | v10 (b) | 19,900 | 35,900 | 50,900 |

In the largest request, instructions (AGENTS.md, core rules and task) fill 24–25%, tool descriptions 10–11%, grep results 17–22%, read results 18–19%, search results 17%, and list results 6–7%.

**The commit step.** In the first v7 run, a search made 1.5 `commit` calls on average and kept a median of 4 passages. Of 149 finish items, 145 had a kept passage; the other 4 show the meeting itself. The 6 searches that kept nothing were mostly no-answer searches.

| Run | Searches with a failed commit | Their turns | Other turns | Their median seconds | Other median seconds |
| --- | --- | --- | --- | --- | --- |
| v7 | 33 | 13.9 | 5.6 | 41.3 | 14.5 |

The other runs had 27–33 such searches. After the fix, seconds from the first search to the first kept passage and to the end (mean / median / p90). The 21 main-set searches are every fifth query; their earlier rows are the same searches from the two full v7 runs.

| Searches | Run | Failed commits | Turns | First search to first kept passage | First search to end | Cost per query |
| --- | --- | --- | --- | --- | --- | --- |
| 21 main set | v7 | 7 | 8.7 | 15.2 / 13.8 / 28.1 | 23.0 / 20.4 / 41.0 | $0.0056 |
| 21 main set | v7 (b) | 8 | 8.5 | 18.5 / 16.7 / 30.9 | 25.8 / 21.8 / 49.9 | $0.0080 |
| 21 main set | v7, fixed | 0 | 8.3 | 14.2 / 8.8 / 28.2 | 26.0 / 24.1 / 41.9 | $0.0068 |
| 10 alias | v7 | 3 | 8.4 | 15.1 / 10.6 / 35.3 | 19.8 / 15.0 / 39.7 | $0.0048 |
| 10 alias | v7, fixed | 0 | 6.4 | 10.7 / 8.9 / 18.5 | 15.3 / 15.5 / 22.4 | $0.0051 |
| 10 alias | v10 | 3 | 11.0 | 18.9 / 12.6 / 38.7 | 30.7 / 29.1 / 58.2 | $0.0105 |
| 10 alias | v10, fixed | 0 | 7.4 | 18.8 / 17.6 / 30.7 | 23.3 / 24.4 / 37.3 | $0.0078 |

These small runs start all their searches at once, so the first search waits 8–12 seconds for the local search model; times are counted from the first search to compare them with the full runs. On the 21 main-set searches the fixed run reached MRR 0.92, nDCG@5 0.73 and coverage 0.55, against 0.87–0.89, 0.70–0.72 and 0.51–0.54, and returned nothing for both no-answer searches, against one of two.

**Alias queries.** 10 searches, one run each on the kept-passage tools before and after the fix:

| Instructions | R@1 | MRR | nDCG@5 | Coverage | Precision | Unjudged results | Turns | Median seconds | Cost per query | Fully supported | Latest state conveyed |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| v7 | 0.60 | 0.70 | 0.61 | 0.48 | 0.73 | 2 | 8.4 | 24.6 | $0.0048 | 0.83 | 5 of 7 |
| v10 | 0.60 | 0.73 | 0.69 | 0.61 | 0.73 | 4 | 11.0 | 39.1 | $0.0105 | 0.62 | 4 of 6 |
| v7, fixed | 0.70 | 0.70 | 0.62 | 0.47 | 0.82 | 1 | 6.4 | 27.8 | $0.0051 | — | — |
| v10, fixed | 0.60 | 0.70 | 0.64 | 0.54 | 0.80 | 0 | 7.4 | 33.9 | $0.0078 | — | — |

The fixed runs weren't judged. On 10 searches one meeting moves coverage by about 0.1, so these differences are suggestive only.

## Real library: complete answers

Responses API at low effort, full time context, kept-passage tools, 105 queries, two runs per instruction file, on the build with the larger output cap. All four runs were judged by gpt-5.6-sol through the Codex CLI (reasoning effort low), so these rows aren't comparable with judge rows from gpt-6-sol above. The second v12 run was interrupted by the laptop sleeping; its 30 failed or time-limited queries were rerun.

| Instructions | MRR | nDCG@5 | Coverage | No-answer empty | Turns | Median s | Cost/query |
| --- | --- | --- | --- | --- | --- | --- | --- |
| v7 | 0.88 | 0.70 | 0.49 | 0.67 | 7.0 | 17.1 | $0.0067 |
| v7 (b) | 0.91 | 0.72 | 0.50 | 0.56 | 7.0 | 20.6 | $0.0067 |
| v12 | 0.90 | 0.72 | 0.50 | 0.56 | 7.6 | 26.9 | $0.0076 |
| v12 (b) | 0.88 | 0.71 | 0.50 | 0.56 | 7.7 | 26.1 | $0.0077 |

| Instructions | Fully supported | Unsupported | Facts covered | Latest state | Kept findings left out | Points per answer | Words per answer |
| --- | --- | --- | --- | --- | --- | --- | --- |
| v7 | 0.77 | 0.06 | 0.38 | 0.32 | 0.47 | 2.0 | 83 |
| v7 (b) | 0.73 | 0.07 | 0.44 | 0.39 | 0.68 | 2.1 | 87 |
| v12 | 0.77 | 0.09 | 0.42 | 0.37 | 1.00 | 2.5 | 115 |
| v12 (b) | 0.69 | 0.05 | 0.39 | 0.41 | 0.54 | 2.4 | 117 |

v12 keeps a few more passages, so more uncited findings can be counted against it; "kept findings left out" varies widely between runs of the same file. In the one real search checked by hand, v12 leads named the meeting date the answer covered, which shows that earlier meetings on the topic were found and set aside rather than missed.

## Real library: exact-text output budget

The private dataset, 27 queries: 20 tier 2–4 queries on which earlier runs' grep returned 80 or more matching lines, and the 10 smoke queries (3 overlap). gpt-6-luna on the Responses API at low effort, the app's instructions, the `quick` backend; the gpt-6.2-sol judge through the Codex CLI. *Previous* is the earlier grep (200 matching lines by default, up to 1,000, within 36,000 characters, in file order), run through a temporary harness switch on the same build. The other rows are design iterations of the new grep:

- *Size parameter*: a 2,000-token default with a `tokens` parameter, counting every match.
- *Fixed, full count*: a fixed 2,000-token budget, counting every match.
- *Fixed, count 1,000*: counting stops at 1,000 matching lines; this run coincided with heavy load from other builds on the machine, and 5 runs hit the time limit.
- *Fixed, count 200*: the adopted design.

*Previous (b)* and *Fixed, count 200* ran back to back; latency is comparable only between them. *Answer MRR* was computed later from the same records. *Grep tokens* is the median estimated size of a run's first grep result (UTF-8 bytes / 3, the loop's estimator). *Grep share* is grep's mean share of a run's largest request.

| Grep | MRR | Answer MRR | nDCG@5 | Item recall | Facts covered | Fully supported | Findings left out | Turns | Input tokens per run | Grep calls | Grep tokens | Grep share | Turn-2 input (median / p90) | Median s | Limit endings | Cost/query |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Previous | 0.94 | 0.94 | 0.70 | 0.12 | 0.16 | 0.66 | 4.9 | 9.1 | 148,254 | 39 | 5,204 | 18% | 12,861 / 16,419 | 29.5 | 0 | $0.0088 |
| Previous (b) | 0.94 | 0.94 | 0.72 | 0.12 | 0.17 | 0.73 | 5.7 | 8.4 | 139,160 | 42 | 5,194 | 21% | 13,636 / 17,144 | 26.3 | 0 | $0.0086 |
| Size parameter | 0.87 | 0.82 | 0.69 | 0.11 | 0.12 | 0.67 | 4.7 | 10.6 | 198,545 | 46 | 2,967 | 12% | 13,217 / 24,938 | 43.3 | 2 | $0.0125 |
| Fixed, full count | 0.95 | 0.95 | 0.74 | 0.09 | 0.17 | 0.73 | 6.1 | 8.8 | 135,398 | 36 | 1,941 | 7% | 11,725 / 24,062 | 46.2 | 0 | $0.0095 |
| Fixed, count 1,000 | 0.79 | 0.53 | 0.59 | 0.05 | 0.09 | 0.71 | 4.3 | 6.0 | 88,045 | 29 | 1,934 | 8% | 11,988 / 25,006 | 87.1 | 5 | $0.0068 |
| Fixed, count 200 | 0.93 | 0.92 | 0.70 | 0.12 | 0.16 | 0.72 | 5.2 | 9.1 | 158,582 | 36 | 1,922 | 7% | 12,188 / 25,497 | 36.5 | 0 | $0.0097 |

**Why 2,000 tokens.** Measured on earlier real-library runs, a search passage takes about 130 estimated tokens, so one query's 10 passages take about 1,300 and a typical four-query search call about 5,000. Grep returned a median of 3,800–5,300 tokens per call (p90 about 11,000, at most 24,000), about 70 tokens per matching line, and its output is never reduced, so it stays in every later request: 22–33% of all request bytes in those runs. 2,000 tokens is one query's 10–15 passages, or about 25 average lines. A line keeps at most 600 bytes (200 tokens), around its first match, so a long line can't take the budget.

**Timing.** The 81 distinct grep calls from these runs were replayed on the snapshot, previous (with the line limit of 100 the model usually set) and new on the same calls, 6 at a time. Counting stopped at 200: median 0.55 seconds against 0.51, p75 1.2 against 0.9, p90 11.4 against 6.4, and 6 calls stopped at the time limit against 5. Counting every match took up to 24 seconds, and at 1,000 the slowest quarter took 6–14 seconds. In the evaluation runs, turn-1 tools finished at a median of 4.4 seconds against 3.2 for the back-to-back previous run, and 21.8 when every match was counted.

**Turn-2 p90.** The new grep's results stay near 2,000 tokens, but turn-2 requests at p90 grew from about 17,000 to 25,000 input tokens. In 3–5 of 27 runs with the new grep, the model listed folders in its first turn, which none of 54 previous-grep runs did; listings are bounded at 36,000 characters. This change in first-turn behavior is unexplained, since the model chooses those calls before seeing any grep output.

**Identical calls.** Across the earlier real-library runs, about 1 grep call in 320 repeated an earlier one exactly; in these runs, none of 81 previous-grep calls did, and 1 of 147 new-grep calls (in a later turn). A repeat now reuses the first scan but sends its output again, because the loop may have cut the first copy to fit the context. Two grep calls with the same pattern in one run differed in their arguments in 113 of 114 pairs: the file-name glob in 56, the path in 40, and other combinations in 17. The step list now shows the glob, path, regular expression, match case and cursor beside the text.

## Real library: models and reasoning effort

The private dataset, 12 queries chosen to cover every tier: the 10 smoke queries (2 per tier), the second real overview search and one more no-answer query. That makes 2 lookups, 2 single-meeting syntheses, 3 cross-meeting syntheses (including both real overview searches), 2 filters, 2 no-answer queries and 1 false premise; 10 have a gold meeting. Every configuration ran the same queries on the same build on 2026-12-09: the Responses API, the app's instructions (`v12.md`), the `quick` backend, 6 queries at a time. gpt-6-luna ran twice at each effort, to show run-to-run variation; gpt-6-sol ran once, because one run cost 3.4 times all six gpt-6-luna runs together. The gpt-6.2-sol judge ran through the Codex CLI. Two of the six gpt-6-luna runs (the second medium and high runs) lost their network connection while the Mac slept and were discarded, then rerun under `caffeinate`. Other agents built on the same Mac during the reruns (load averages up to 17 on 10 cores), so latency differences of a few seconds don't mean much.

| Model | Effort | Run | R@1 | Result MRR | Answer MRR | nDCG@5 | Coverage | Precision | No-answer empty | Limit endings | Turns | Input tokens | Output tokens | Median s | p90 s | Cost/query |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| gpt-6-luna | low (app default) | a | 0.80 | 0.85 | 0.90 | 0.60 | 0.35 | 0.74 | 0 of 2 | 0 | 8.9 | 142,800 | 1,479 | 33.3 | 52.7 | $0.0092 |
| gpt-6-luna | low (app default) | b | 0.90 | 0.90 | 0.90 | 0.67 | 0.41 | 0.76 | 0 of 2 | 0 | 10.2 | 176,259 | 1,888 | 30.6 | 63.6 | $0.0092 |
| gpt-6-luna | medium | a | 0.90 | 0.90 | 0.90 | 0.59 | 0.33 | 0.78 | 0 of 2 | 0 | 8.2 | 169,070 | 3,096 | 49.9 | 79.6 | $0.0141 |
| gpt-6-luna | medium | b | 0.90 | 0.93 | 1.00 | 0.65 | 0.37 | 0.67 | 0 of 2 | 0 | 8.3 | 179,940 | 3,626 | 56.1 | 77.5 | $0.0162 |
| gpt-6-luna | high | a | 0.90 | 0.95 | 1.00 | 0.70 | 0.43 | 0.84 | 1 of 2 | 1 | 8.3 | 191,973 | 3,925 | 53.8 | 86.6 | $0.0167 |
| gpt-6-luna | high | b | 1.00 | 1.00 | 0.90 | 0.68 | 0.40 | 0.76 | 0 of 2 | 0 | 8.2 | 184,431 | 4,121 | 66.1 | 80.9 | $0.0165 |
| gpt-6-sol | low | a | 1.00 | 1.00 | 0.90 | 0.73 | 0.45 | 0.86 | 1 of 2 | 0 | 11.5 | 203,612 | 1,516 | 50.0 | 77.7 | $0.2875 |

Answers, judged by gpt-6.2-sol. *Item recall* counts an answerable query without an answer as 0; facts, latest state, support, findings left out and dates are over the answers written.

| Model | Effort | Run | Answers | Item recall | Facts covered | Latest state conveyed | Fully supported | Findings left out | Dates correct | Points per answer |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| gpt-6-luna | low | a | 12 of 12 | 0.05 | 0.20 | 0 of 6 | 0.70 | 4.2 | 9 of 10 | 3.4 |
| gpt-6-luna | low | b | 12 of 12 | 0.07 | 0.20 | 0 of 6 | 0.80 | 3.9 | 10 of 10 | 3.3 |
| gpt-6-luna | medium | a | 12 of 12 | 0.14 | 0.28 | 2 of 6 | 0.67 | 3.6 | 10 of 10 | 2.9 |
| gpt-6-luna | medium | b | 12 of 12 | 0.06 | 0.23 | 1 of 6 | 0.70 | 5.0 | 10 of 10 | 3.1 |
| gpt-6-luna | high | a | 11 of 12 | 0.19 | 0.24 | 1 of 6 | 0.56 | 4.1 | 9 of 9 | 3.0 |
| gpt-6-luna | high | b | 10 of 12 | 0.16 | 0.33 | 2 of 6 | 0.45 | 3.8 | 8 of 9 | 3.1 |
| gpt-6-sol | low | a | 10 of 12 | 0.17 | 0.36 | 3 of 6 | 0.70 | 5.8 | 8 of 8 | 3.8 |

**Run-to-run variation.** Between the two runs of one gpt-6-luna configuration, result MRR differed by up to 0.05, answer MRR by 0.10, nDCG@5 by 0.07, coverage by 0.06, precision by 0.11, item recall by 0.08, facts covered by 0.09, fully supported points by 0.11, and median seconds by 3–12. With 10 answerable queries, one query moves result MRR or answer MRR by up to 0.10.

**What exceeds that variation.** Cost, output tokens and time do: gpt-6-sol costs 31 times as much per query as gpt-6-luna at low effort, medium and high effort cost 1.5–1.8 times as much and write 1.6–2.8 times the output tokens, and every configuration other than gpt-6-luna at low effort takes a median of 50–66 seconds against 31–33. Among quality measures, only high effort's lower support (0.45–0.56 fully supported against 0.67–0.80) and its higher item recall (0.16–0.19 against 0.05–0.07 at low effort) exceed it in both runs. Item recall rests on a few queries where one configuration stated several items the others missed; every configuration stated few of the reference items overall. gpt-6-sol's retrieval lead over gpt-6-luna at low effort (result MRR 1.00 against 0.85–0.90, nDCG@5 0.73 against 0.60–0.67) is one or two queries and stays within what a single query can move.

## Real library: time context

v7 on the final tools, 31 time-sensitive and evolving queries. *Full* gives the current time with weekday and time zone, and a relative phrase on every date. *Absolute* gives today's date and plain dates. *None* gives no current time and plain dates. The full row is the matching subset of the `v7 (app)` run.

| Time context | R@1 | MRR | nDCG@5 | Coverage | Fully supported | Facts covered | Latest state conveyed | Dates correct | Cost per query |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Full | 0.74 | 0.76 | 0.55 | 0.26 | 0.67 | 0.45 | 0.58 (19) | 1.00 (24) | $0.0040 |
| Absolute | 0.77 | 0.80 | 0.61 | 0.33 | 0.63 | 0.39 | 0.56 (18) | 0.92 (25) | $0.0043 |
| None | 0.84 | 0.87 | 0.64 | 0.34 | 0.61 | 0.47 | 0.43 (21) | 0.92 (25) | $0.0043 |

On 31 queries one query moves MRR by about 0.03, so the retrieval differences are within run-to-run variation. Among the 10 time-relative queries, the full context lost one to the week boundary (上周三) and one to a plain-text ending.

## Synthetic library (history): model comparison

Final design (v4: names in listings, sorted request keys, `|` alternatives in grep, finish validation). gpt-6-sol and gpt-5.4-nano ran on v3, which differs only by finish validation; that check fired once in about 1,200 candidates. gpt-6-luna native is the mean of two runs.

| Model | Mode | R@1 | R@3 | MRR | Precision | No-answer empty | Turns | Calls | Input tokens | Output tokens | Seconds (median) | Cost per query |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| gpt-6-luna | native, reasoning none | 0.92 | 0.99 | 0.99 | 0.98 | 1.00 | 2.8 | 3.4 | 21,000 | 211 | 5.9 | $0.0008 |
| gpt-6-luna | JSON replies, default reasoning | 0.92 | 1.00 | 0.99 | 0.99 | 1.00 | 2.6 | 3.8 | 19,900 | 344 | 7.9 | $0.0009 |
| gpt-6.1-terra | native, reasoning none | 0.90 | 1.00 | 0.98 | 1.00 | 1.00 | 2.1 | 3.4 | 19,100 | 162 | 6.5 | $0.0115 |
| gpt-6-sol | native, reasoning none | 0.90 | 1.00 | 0.98 | 0.99 | 1.00 | 2.3 | 3.5 | 17,600 | 193 | 5.2 | $0.0175 |
| gpt-5.4-nano | native, default | 0.88 | 0.98 | 0.96 | 0.79 | 0.75 | 5.2 | 9.4 | 60,700 | 613 | 11.4 | $0.0054 |

Remaining misses for the larger models are mostly ranking choices between two related meetings, such as the SSO roadmap ranked above the customer call that requested SSO. gpt-6-luna's misses vary between runs: an occasional empty finish on a structure question, or an extra related meeting.

## Synthetic library (history): answer faithfulness

gpt-6-luna, native tools with reasoning off, the Smart Search task, all 51 queries. Two runs per instruction version.

| Instructions | Run | MRR | Precision | Answers (answerable) | No-answer without answer | Fully supported | Partly | Unsupported | Lead supported | Facts covered | Words per point | Citations per point | Over 30 words | Output tokens | Seconds (median) | Cost per query |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| v5 (app) | a | 0.99 | 0.98 | 46 of 47 | 4 of 4 | 0.73 | 0.27 | 0.00 | 0.80 | 0.93 | 20.9 | 2.3 | 2 of 56 | 342 | 7.2 | $0.0009 |
| v5 (app) | b | 1.00 | 0.97 | 47 of 47 | 4 of 4 | 0.69 | 0.31 | 0.00 | 0.83 | 0.88 | 21.3 | 2.3 | 2 of 58 | 373 | 7.6 | $0.0010 |
| v6 | a | 0.98 | 0.98 | 46 of 47 | 4 of 4 | 0.81 | 0.19 | 0.00 | 0.80 | 0.91 | 21.8 | 2.2 | 4 of 57 | 399 | 8.1 | $0.0011 |
| v6 | b | 0.97 | 0.99 | 46 of 47 | 4 of 4 | 0.68 | 0.32 | 0.00 | 0.87 | 0.88 | 21.2 | 2.4 | 3 of 57 | 395 | 8.0 | $0.0011 |

The missing answer is a structure query (both named people present) where the model returned the meeting without an answer. Typical partly supported points:
- Adding “in the first quarter” from a summary that wasn't cited.
- Naming the Team plan when the cited row says only “twelve dollars per seat”.
- Calling a threshold a disk alert when the cited row says only “the alert threshold”.

The judge's first input showed points without their meeting titles. It then rated titles and dates, which the app shows beside each point, as unsupported: 0.64 fully supported for v5 run a. The table uses the corrected input.

## Synthetic library (history): design iterations

gpt-6-luna, native tools with reasoning off. v1 and v2 used the first 39 queries; later rows use all 51.

| Version | Change | Queries | MRR | Precision | Structure MRR | Cached input | Cost per query | Mechanism measure |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| v0 smoke | First live run, default reasoning | 3 | 0.67 | 1.00 | 0.00 | — | $0.0011 | Tools rejected (HTTP 400): ran in JSON fallback; finish sent with grep ended the run early |
| v1 | Reasoning off; finish must come alone; provider error detail kept in the trace | 39 | 0.97 | 0.99 | 0.80 | 0% | $0.0021 | — |
| v2 | Tags and people in meeting listings | 39 | 1.00 | 0.97 | 1.00 | 0% | $0.0025 | — |
| v2 | Same, with 12 hard queries | 51 | 1.00 | 0.98 | 1.00 | 0% | $0.0021 | — |
| v2 | Request body with sorted keys | 51 | 0.99 | 0.97 | 1.00 | 70% | $0.0008 | Cost −62% |
| v3 | Literal grep treats `\|` as alternatives (2 runs) | 51 | 0.98, 0.97 | 0.99, 0.97 | 0.80, 1.00 | 69% | $0.0008 | Zero-match greps 63% → 44% |
| v4 | Finish validation hook (2 runs) | 51 | 0.97, 1.00 | 0.99, 0.96 | 0.80, 1.00 | 69% | $0.0008 | Mistyped folder IDs go back to the model |

Between repeated runs of one configuration, MRR varies by about ±0.03, and structure MRR by 0.2, one query out of five. Quality differences between v2 and v4 are within that noise. Each change is justified by its mechanism measure: cache share, zero-match rate, or a failure that the change prevents.

## Synthetic library (history): ablations

gpt-6-luna, native, v2 design with sorted keys, 51 queries, one run each.

| Configuration | MRR | Precision | Structure MRR | Turns | Input tokens | Seconds (median) | Cost per query |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Baseline | 0.99 | 0.97 | 1.00 | 2.6 | 19,800 | 5.6 | $0.0008 |
| Without AGENTS.md | 0.98 | 0.97 | 0.90 | 3.1 | 16,700 | 6.1 | $0.0009 |
| Minimal task instructions (`v0-minimal.md`) | 0.97 | 0.94 | 0.80 | 2.9 | 18,900 | 4.9 | $0.0007 |
| At most 3 turns | 0.97 | 0.98 | 0.80 | 2.6 | 19,100 | 5.3 | $0.0011 |
| JSON replies, default reasoning (v4) | 0.99 | 0.99 | 1.00 | 2.6 | 19,900 | 7.9 | $0.0009 |

AGENTS.md adds about 3,000 input tokens per request but saves half a turn, so it costs nothing extra and makes runs faster. The 3-turn limit rarely binds; its higher cost reflects a lower cache share in that run.

## Spend

Agent design and model comparison: $6.60 in chat completions across all runs, from the API's usage fields and published prices: gpt-6-sol $2.59, gpt-6.1-terra $2.75, gpt-5.4-nano $0.49, and gpt-6-luna $0.77. Embeddings for the stand-in search cost under $0.01. The budget was $10.

Answer evaluation: $0.21 for four gpt-6-luna Smart Search runs, and $0.34 for gpt-6-sol judging, including one discarded judge pass. Total $0.55, within a $2 budget.

Real library: $8.99 of a $10 budget:
- Building and labelling the test set: $2.24. Condensing $0.20, topic discovery $0.10, query generation $0.39, pooling $0.04, labelling $1.42, and grading meetings the runs returned that the pool missed $0.10.
- Agent runs: $3.82, for 9 full runs, 2 time-context runs and a smoke run.
- Judging with gpt-6-sol: $2.93.

Kept-passage tools: $4.88 of $5:
- Alias queries, their labels, and grading meetings the runs returned that the pool missed: $0.37.
- Agent runs: $3.64, for 4 runs of 105 queries, 4 runs of the 10 alias queries, and one run of 21 queries.
- Judging with gpt-6-sol: $0.86.

Complete answers: $3.11 recorded in gpt-6-luna agent runs, of a $5 budget: $3.03 for 4 runs of 105 queries and $0.08 for 4 runs each of one real search with v7, v12, v13 and v14. The 30 interrupted queries the rerun replaced cost up to about $0.25 more, which their overwritten records no longer show. Judging ran through the Codex CLI and isn't billed to the API.

Exact-text output budget: $1.64 recorded in gpt-6-luna agent runs, of a $5 budget: $1.51 for 6 runs of 27 queries and $0.13 for a smoke run after review fixes. Judging ran through the Codex CLI and isn't billed to the API.

Models and reasoning effort: $4.58 recorded in agent runs, of a $5 budget: gpt-6-sol $3.45 for one run of 12 queries; gpt-6-luna $0.98 for six runs of 12 queries ($0.11 each at low, $0.17–0.19 at medium, $0.20 at high); and $0.15 for the two runs discarded after the network loss. Judging ran through the Codex CLI and isn't billed to the API.

## Limitations

- The synthetic library is small: 62 meetings, with facts written to be findable. Scores are near the ceiling and separate models weakly. A real library has thousands of meetings, longer transcripts and more ambiguity.
- The search backend is a stand-in. OpenAI embeddings are likely stronger than the local Core ML model on vague queries, so the agent may need more searches with Quick search.
- Most configurations ran once. Run-to-run variance (±0.03 MRR) is as large as most differences between configurations.
- Gold labels involve judgment. Several "misses" return a related meeting, such as the SSO roadmap, first.
- The real-library labels come from an LLM judge over a pooled candidate set, with only a small hand-checked sample. Meetings that no pooling source found are unlabelled, so coverage and precision may be understated.
- The real library is one person's: mostly work meetings on a few projects, in Chinese and English. Results may differ for other libraries.
- On the earlier tools, the slow grep and the token budget stopped 14–25% of runs before they finished. On the final tools they stopped 2–9%, nearly all by the token budget, and on the kept-passage tools none. Limit endings count as returning nothing, while the app shows the passages gathered so far.
- The 10 alias queries ran once per instruction file and were labelled by the same LLM grader without a hand check. They show a direction only.
- Only the first run of each instruction file on the kept-passage tools was judged.
- Most configurations on the real library ran once. Two runs of the same configuration differed by 0.07 MRR and 0.22 no-answer accuracy.
- The 9 no-answer queries count only an empty result as correct. Some answers that return a related meeting say plainly that no meeting answers the search.
- Latency includes OpenAI network time and 6 concurrent queries. It doesn't include warming the local search model.
- Answer support is judged by one model, gpt-6-sol, from the same family as the agent model. No person checked the verdicts. The judge sees only the text under cited labels, so a point is partly supported when it uses context from a passage the agent read but didn't cite, even if the fact is true.
- Transcripts in the synthetic library are short and explicit. Real meetings bury facts in longer, less direct speech, which likely lowers answer coverage and support.
- The complete-answers comparison uses a different judge (gpt-5.6-sol through the Codex CLI) from earlier sections. Its "kept findings left out" count depends on the judge's reading of what answers the search.
- v13 and v14 ran only on one real search, 4 times each.
- The exact-text comparison ran each configuration once or twice on 27 queries, while other agents built and tested on the same Mac (load averages of 4–45 on 10 cores). Latency is comparable only between runs taken back to back, and the replay measures grep alone.
- The model comparison used 12 queries, with two runs per gpt-6-luna configuration and one gpt-6-sol run. It shows large cost and latency differences reliably; quality differences smaller than about 0.1 can't be told apart from noise at this size.
- Costs use list prices read on 2026-12-06 and the API's usage fields. Billing could differ slightly.
