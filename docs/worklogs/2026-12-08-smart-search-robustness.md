---
title: Smart Search retries transient model failures and shows why a run failed
date: 2026-12-08
status: implemented
scope: swift-smart-search
---

## Problem

A Smart Search run (Responses API, high effort) completed turns 1 and 2. Turn 3 (26k tokens in, 438 out, no tool calls) ended with the step row "Couldn’t finish" and the answer pane "Couldn’t write an answer." with Try Again. The error text was not shown anywhere, so the cause could not be identified.

The agent loop already recovers from model behavior: a length cut-off, a plain-text reply, malformed JSON, and rejected native tools. A run fails only when the model request itself throws: an HTTP 429 or 5xx, a `response.failed` event, a network drop, or a stream that ends before its terminal event. Two defects followed:

1. No retry. One transient error on a late turn discarded every earlier turn.
2. Hidden error. The run recorded the message, but the answer pane showed only a title. The step row showed a shortened reason, and its tooltip covered only the title text, so hovering "Couldn’t finish" showed nothing.

The same run showed two smaller step-list problems:

3. Turn 2’s header said "listed 1 folder", but the person found no matching list row.
4. The status line said "after 3 turns and 6 searches", although two exact-text searches also appeared as rows.

## User Intention

- "agent robustness issue, please address", after the run failed on turn 3 with no visible error.
- Hovering the failed step’s "Couldn’t finish" showed no tooltip; one appeared nearby only sometimes. A tooltip alone is not enough. The answer pane must show the error as text. The failed step row must show it under the row as secondary, selectable text, like the run details line. Keep the full text in the accessibility label. Find why `.help` on step rows is unreliable and fix it if the fix is small.
- Every tool call counted in a turn header must appear as a step. Decide whether exact-text calls count as searches in the run summary, so the header matches the visible steps.

## Implemented solution

### Retry inside the turn (`Agent/AgentLoop.swift`, `Agent/AgentRetry.swift`)

- `AgentLoop.request` already looped once for the JSON-reply fallback. It now also sends the same request again after a transient failure, up to `AgentLimits.maxRetries` (2) times per turn.
- The wait is `AgentLimits.retryDelay` (1 s), doubling per retry, or the provider’s `retry-after-ms` / `Retry-After` (seconds or HTTP date) when present. A retry whose wait would end past the run’s wall-clock deadline is not attempted, and the original error ends the run.
- Transient: HTTP 408, 409, 429, 500, 502, 503 and 504; stream errors with code `server_error` or `rate_limit_exceeded`; `URLError` `networkConnectionLost`, `timedOut` and `cannotConnectToHost`; and a stream that ended before completion. Not transient: other statuses (400, 401, 403, 404, 422), the reasoning-effort rejection (`ServiceError`), rejected tools (the JSON fallback handles them), cancellation, the deadline, and offline or unknown-host errors.
- Nothing from a failed attempt joins the conversation, and no tool runs from it. Usage comes only from successful replies, so the failed attempt is never counted twice. An attempt that may have started a billed reply (anything except an HTTP status error) sets the run’s cost to unknown, as a failed request already did.
- Before each attempt the loop checks for cancellation and the deadline, so a backoff that resumes late sends nothing. This came from the Codex review.
- On a retry, Smart Search restores the draft answer shown when the turn began. The failed attempt's streamed draft could otherwise end a failed run as an incomplete answer. This came from the Codex review, and `aRetryDropsTheDraftItsFailedAttemptStreamed` covers it.
- The loop emits `AgentEvent.modelRetrying(turn:)`, adds a `retry` trace entry (`turn 3: HTTP 503; retry 1 after 1000 ms`), and logs each retry and the final failure to the `network` `os.Logger` category. Log lines carry the task name, turn, error kind and wait only; never provider messages or library text.

### Typed model errors (`Agent/AgentModel.swift`)

- New `AgentModelError` cases: `httpStatus(statusCode:message:retryAfter:)`, `providerFailed(code:message:)` and `streamEnded`. They replace `ServiceHTTPStatusError` and string-matched `invalidResponse` messages in the agent client, so retry decisions use types, not message text.
- `httpStatus` describes the status for the person, followed by the provider’s error message: "The provider had a server error (HTTP 503).", "The provider is limiting requests (HTTP 429).", "The provider rejected the API key (HTTP 401).", or "The provider rejected the request (HTTP 400). Invalid value for input." An HTML error page is left out.
- `AgentHTTPTransport` passes an `AgentHTTPHead` (status, MIME type, parsed retry wait) in place of separate status and MIME arguments. Request-body construction is unchanged.

### Visible errors (`Agent/SmartSearchRuntime.swift`, `Agent/SmartSearchProgress.swift`, `UI/SmartSearchViews.swift`)

- `SmartSearchAnswerPhase.failed` carries the message. The answer pane shows it as selectable description text under "Couldn’t write an answer.", above Try Again. An incomplete answer from a failed run adds the message to its note.
- `SmartSearchStep.error` holds the full message when the trailing reason shortens it. The row shows it on up to two secondary, selectable lines aligned with the title. The row’s tooltip and accessibility label include it. The expanded list’s height accounts for these lines.
- Tooltip cause: `.help` was attached to the title text’s `HStack`, which is only as wide as the text. The trailing reason had no tooltip, and a failed turn row without usage had an empty one. `.help` now covers the whole row line with `contentShape(Rectangle())`.
- During a retry, the turn row returns to running with the detail "Retrying…". A write row from the failed attempt is removed, and streaming state is discarded. The run’s end clears "Retrying…".

### Step list counts

- List calls always had a row, titled "Listing <folder>" with the generic document symbol. When the listed folder is a meeting, the title shows only the meeting’s title, so the row looks like a read. While a run is in progress, the list also folds finished turns into summary rows and a wide turn ends in "+N more", so a counted call can be hidden until the run ends. List rows now have their own kind (`.list`) with a folder symbol. The header counts that kind instead of matching title text. The synthetic test confirms that the expanded list contains every call the header counts.
- Exact-text searches now count in `SmartSearchProgress.searches`, so "N searches" in the status line and the running text matches the search rows shown. The search log’s `searches` count follows the same definition from now on.

## Reasoning

- The loop owns the turn, its deadline and its message history, so retrying there keeps earlier turns, never duplicates tool runs, and respects the time limit. Restarting the run would repeat every turn and its cost. Retrying in the HTTP client would hide the retry from progress and the deadline.
- No shared HTTP retry helper exists. Transcription polling has a private classifier (`isTransientTranscriptionError`) and an exponential delay. The agent follows the same conventions (429 and 5xx, `URLError`, doubling delay) with its own small policy type, because it also needs to classify stream events and honor `Retry-After`.
- Two retries with 1 s and 2 s waits cover brief outages and rate limits while keeping a failing run under the 90 s limit. The original error is better than a "Time limit" ending when a requested wait cannot fit.
- The answer pane shows the error itself, because a tooltip is easy to miss and cannot be copied.
- Rejected: one generic “retry everything except 4xx” rule. It would retry offline errors and effort rejections that need the person’s action.

## Technical debt

None. The `AgentHTTPTransport` signature change updates the single production transport and the single test mock.

## Notes

### Tests

New `AgentRetryTests` (synthetic data, `MockAgentTransport` and `ScriptedAgentModel`):

- 503 on turn 3, then success: the run finishes, each tool runs once, the retried body is byte-identical, only the three successful replies count toward usage, and a `retry` trace entry is recorded.
- 429 with a 300 ms retry wait: the run waits at least that long, then finishes.
- A stream cut off mid-call is retried; the cut-off call never runs, and the cost becomes unknown.
- A 400 is not retried (after the existing JSON fallback), and the run fails with the provider’s message.
- A `Retry-After` past the deadline fails at once. Repeated stream failures stop after two retries.
- Cancellation during a request is not retried.
- Smart Search: a failed run shows the message in the answer phase, the failing row’s `error`, tooltip and accessibility text. A retry shows "Retrying…" on the turn row and removes the failed attempt’s write row. A turn with exact text, a list and a search shows every counted call as a row, and the run counts three searches.
- Classification and `Retry-After` parsing unit checks.
- Renders of the failed answer and step list in light and dark appearances, saved under ignored `tmp/smart-search-robustness/`.

Updated: `AgentResponsesTests` (typed errors), `SmartSearchTests` (answer phase carries the message; a persistent timeout now fails after the retries).

### Validation

- `bash scripts/test-macos.sh --filter "AgentRetryTests|AgentResponsesTests|AgentCoreTests|SmartSearch|ReasoningEffortTests|ProviderValidityTests|ModelPriceTests"`: 176 tests in 12 suites. All pass except `grepOutputIsBoundedInCharacters`. That test expects grep output text ("Output limit reached") that no source file contains yet; it belongs to another agent's uncommitted grep work, and this change doesn't touch grep.
- `xcrun swift-format lint --strict` passes on every changed Swift file.
- Rendered checks (debug build, offscreen `NSHostingView`): the failed answer pane shows the message under the title, above Try Again, in light and dark. The failed step row shows the message on two secondary lines aligned with the title, under the "Couldn’t finish" reason.
- Codex review (gpt-6-astra, high) found two P2s in this work: the retry draft and the late backoff. Both are fixed. The new draft test fails without the fix and passes with it. The deadline check has no test, because a late resume can't be produced deterministically. `AgentRetryTests`, `AgentCoreTests` and `SmartSearchProgressiveTests` pass (70 tests).
- Not checked: hovering the tooltip in the running app (offscreen renders can't show tooltips), text selection by pointer, a real provider returning 429 or 503, and a release build. The main agent runs the full suite and the release build.

## Time spent

- Planning and code reading: about 30 minutes.
- Implementation: about 45 minutes.
- Tests, renders and worklog: about 40 minutes.
