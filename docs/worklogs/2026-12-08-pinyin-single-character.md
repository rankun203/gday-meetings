---
title: Single-character pinyin name matches
date: 2026-12-08
status: implemented
---

# Single-character pinyin name matches

## Problem

A Smart Search for a Chinese to-do phrase identified an unrelated person. The tokenizer split out 待 as its own word; the People matcher read it as the pinyin "dai", matched one person's surname alias exactly as pinyin (0.97, above the 0.906 confident threshold), and Smart Search then received "People named in the search", which steered its searches and answer.

## User Intention

The user asked to implement the proposed matcher fix: single-syllable pinyin evidence that matches only one word of a name becomes a suggestion, while full-name pinyin, multi-syllable and typed Latin matches stay confident.

## Implemented solution

`Core/PeopleNameIndex.swift` `baseMatches`: a pinyin match scores 0.85 (a suggestion) when the phrase is one syllable, came from non-Latin text, and the alias is a partial name word. Test `oneChineseCharacterMatchingOneNameWordStaysASuggestion` covers a to-do phrase, a full Chinese name and a typed surname.

## Reasoning

One Chinese character has many readings and homophones, so a single-syllable pinyin match to a surname is weak evidence; as a suggestion it still appears under Possible Matches but never reaches the agent. Fixing it in the matcher keeps every consumer (People chip, Smart Search input, Quick Search boosts) consistent. Tradeoff: typing only a one-character surname now suggests the person instead of identifying them.

## Technical debt

None added. The October name-search worklog's accepted limit on polyphonic characters and mixed-language text still applies to multi-character cases.

## Notes

- `PeopleNameIndexTests`, `PeopleNamePerformanceTests`, `LibrarySearchTests`: 26 passed; lint clean.
- Not run: the new test against the code without the fix (the check was interrupted by sleep and dropped); the scores make the earlier result a confident 0.97 match, which the test rejects.
- Not run against the real People list.

## Time spent

About 20 minutes.

## Independent review

Codex flagged that the test's Latin word matched the private library's vocabulary; it now uses a generic word.
