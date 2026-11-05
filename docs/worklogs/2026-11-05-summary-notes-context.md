---
title: Summary notes and image context
date: 2026-11-05
status: implemented
scope: swift-summary-prompt
---

## Problem

The default prompt mentioned image citations but did not ask for complete descriptions of meeting-related image content or connections between notes and discussion.

## User Intention

Update the default summary prompt to relate notes to the meeting, cross-reference sources, and fully describe all related content in attached Notes images. Provide the complete updated prompt so the user can paste it into current app settings.

The user clarified that this should be a small update to the existing Notes-image rule, avoiding additional rules that repeat its guidance.

## Implemented solution

Expanded only the existing Swift Notes-image rule to relate notes and images to the discussion, cross-reference relevant transcript passages, and fully describe meeting-related image content. Retained its image-link requirements and restored all other prompt text. Updated the summarization protocol to describe this addition.

## Reasoning

The initial version expanded the opening and citation guidance and added separate notes and image rules. That approach is superseded by the user's correction: keep the change within the existing Notes-image rule. Saved custom prompts and request preparation remain unchanged. The legacy Rust client retains its text-only default; Swift already has separate image instructions.

## Technical debt

None introduced. The existing separate client defaults remain; this task changes the Swift image-aware summary contract.

## Validation

The revised single-rule change passed formatting, diff review, whitespace checks, all 15 existing tests in SummaryPromptTests and SummaryImageTests, and the required release build in 271.78 seconds, including platform checks, packaging, and strict signature verification. Build: `239733c-dirty`, at `apps/client-macos-swift/.build/macos/Gday Meetings.app`; no installation, commit, or push was performed, so CI was not run. The superseded initial version also passed these checks.

The first sandboxed test attempt could not compile the SwiftPM manifest; the authorized unsandboxed retry passed. Tests and release linking emitted the existing Command Line Tools search-path warnings documented in `2026-09-25-swift-keychain-deprecations.md`. These are toolchain layout warnings, with remediation through an upstream fix or a full Xcode toolchain; no suppression or workaround was added. No deprecation warnings were observed.

Logs remain under ignored `tmp/summary-prompt-2026-11-05/`. The running Applications bundle and saved settings were preserved. No live provider request was made, so model adherence and real-meeting summary quality remain unverified. This is a prompt-only change with no screen or interaction changes. After pasting the full prompt into the provider's Summary Prompt setting, generate a summary for a meeting with notes and an image, then check topic connections, relevant visual details, and source citations.

Pre-commit review confirmed the revised validation logs and a clean whitespace check. The test compilation also reported existing `StreamingPlaybackTests.swift` warnings about calling `wait` from asynchronous contexts; follow-up maintenance should replace those waits with awaited task completion before adopting Swift 6 language mode. The commit includes only the prompt, protocol note, and this worklog.
