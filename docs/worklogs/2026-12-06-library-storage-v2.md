---
title: Library storage v2
date: 2026-12-06
status: implemented
scope: swift-storage
---

# Problem

Each feature added its own files to the meeting root and joined its own path strings in code. A meeting root mixed content with summary prompts, provenance records, history and caches. Provider folders used UUIDs, so their names didn't say what they held, and references in `content.json` and the history files didn't say where their records were.

# User Intention

"On practice for the library storage, we should ensure a universal contract with readable structure. For library wide data, having library wide structure, per meeting data we should have per meeting structure. And it should be providers compatible, and note that we can add more providers as well. Use provider key in file names, not their uuid. No backward compatibility, just migrate data yourself while the main app is closed."

Later decisions:

- Fast search no longer uses keyword matching, so the migration also removes the keyword index tables from the index database.
- "Rename local search (from every where, all code) to quick search." The built-in search provider key is `quick-search`, so earlier `providers/local-search/` embeddings move straight to `providers/quick-search/search/`. Swift type names keep `localSearch` until a later rename.
- A follow-up settings restructure will split an OpenAI-compatible connection into a summarization provider and a default smart search provider, in the same single migration run.

# Implemented solution

The layout follows [the library storage contract](../design/2026-12-06-library-storage-contract.md).

- **Provider keys.** `ServiceProvider.key` is assigned from the provider kind when the provider is created (`openai`, then `openai-2`), is required when decoding, and doesn't change on rename. Settings reject repeated keys and the built-in keys `this-mac` and `library-text-search`.
- **One resolver.** `LibraryPaths.swift` holds `LibraryPaths`, `IndexPaths`, `MeetingPaths`, `LibraryFile` and `MeetingFile`. Every reader and writer listed in the contract asks them for URLs. `PrivateTranscriptFile` moved there and now writes relative paths: it creates missing folders with 0700, files with 0600, and rejects symlinks in every component.
- **References.** `TranscriptSource`, `SpeakerLabelSource`, `ProviderTranscriptionAttempt`, summary history entries and summary records store the provider key. Readers open `providers/<key>/<kind>/<id>.json` directly. Speaker label history lists `providers/*/speaker-labels/`.
- **Monitor.** `LibraryFileMonitor` ignores `history/`, `providers/`, `models/` and every dot-prefixed path at both levels.
- **Rollback.** `LibraryFileTransaction` records the folders a save creates and removes them on rollback.
- **Removed.** Legacy readers: the old transcript array check, legacy labeling interpretation in `TranscriptRevisions.snapshots`, the retired voice search migration and its index namespace removal, and the old model cleanup in `LocalModelManager`.
- **Retired keys.** `AppSettings.retiredProviderKeys` records the keys of deleted providers, and `AppSettings.newProvider(kind:)` skips them. A restored provider takes its key back.
- **Resolver coverage.** Numbered notes conflict copies use `MeetingPaths.notesConflictCopy(_:)`, and the guard test matches each file as a whole, so it finds joins split across lines. The task journal, meeting pages, notes, directory records, the search log and the monitor's meeting exclusions ask `LibraryPaths` or `MeetingPaths` for paths. `LibraryStorageLayoutTests` fails when code outside the resolver joins a library file name; export staging and the Rust import are exempt.
- **Guide and docs.** `AgentGuides.storageLayout` lists every resolver path and is appended once to existing guides. The large-library design document now shows the v2 layout.
- **Migration.** `scripts/migrations/library_storage_v2.py` performs the move. After review it also:
  - records the plan in `.archive/storage-v2-migration.json` before changing anything, and checks every move and rewrite against the bytes it finds. A rerun with `--apply` after a stop finishes the recorded plan. Once the run is verified, the record keeps hashes and drops the planned bytes.
  - stores the SHA-256 of every file planning read. It stops before the backup if any changed, and checks each file again immediately before rewriting it.
  - archives `transcript.json` and live transcript files only when a valid `transcript.jsonl` exists. A saved array without one is converted first, using `transcript_jsonl.py`. A meeting with unsaved live data, or a transcript only in `content.json`, is reported for review, and the run refuses to apply.
  - validates every provider key read from records and refuses planned paths that leave the library, before any change.
  - sets history and provider folders to 0700 and their files to 0600, and checks the modes along with the bytes.
  - adds every key records use without a provider in settings to `retiredProviderKeys`: derived keys, keys already in records, and the fallback speaker labeling and search keys.
  - Second review round:
    - The record now holds the backup inventory taken at backup time and the expected result. A rewrite must replace a file the backup holds with the planned original.
    - Resuming checks the backup against the recorded inventory, refuses links anywhere in the library including `.index`, and in later states rechecks every non-index file before continuing.
    - Keyword index removal runs as recorded phases: drop the tables, then compact (`VACUUM`, checkpoint, integrity check), or archive the database with its WAL and shared-memory files.
    - Temporary files have names derived from each rewrite and are created exclusively. Only those exact names, and never a file in the backup inventory, are removed.
    - `transcript.jsonl` must decode line by line as `TranscriptStorage.readRows` does, including failing on blank lines, with the id, speaker, text and time fields the app writes. An empty JSONL can't hide segments in a saved array or unresolved live data.
    - Permission problems alone make a plan.
  - Third review round:
    - Segments must match the Swift decoder: `source` takes a `LiveAudioSource` raw value, and `timing` and `sourceSpans` must have the shapes of `TranscriptTextTiming` and `TranscriptSourceSpan`. Converted saved arrays get the same check. A test reads the enum values and field names from the Swift source so the two can't drift.
    - Keys that folders and records already use are reserved before settings keys are assigned. A keyless provider can't take a deleted provider's key.
    - Retired keys come only from active provider folders, matched from the start of the path, and are validated before any change. `SETTINGS_STEPS` is the hook for settings restructures: each step runs on `settings.json` before provider keys are assigned, must be idempotent, and is reported in the dry run. The [migration README](../../apps/client-macos-swift/scripts/migrations/README.md) describes it.

Edits in files other agents were changing were limited to path calls: `SemanticSearchProvider.swift` (search log and packed artifact read pass the index's provider key) and `LocalSearchController.swift` (rebuild file through `IndexPaths`; three index constructions pass the provider key). `SearchIndexRebuildTests` now blocks the index folder instead of the data folder, because the rebuild file moved there.

# Reasoning

- Records live under the provider that produced them, so adding a provider adds a folder and nothing else. References carry the key, so readers never search.
- Edited summaries have no provider, so they go to `history/summaries/`. This extends the contract, which now lists it.
- Transcript sources record only a provider name. The migration maps names to keys: `This Mac` and `Transcript` to `this-mac`, the earlier speaker labeling name to the speaker labeling provider, settings names to their keys, and other names to a derived key.
- The search embeddings folder is the SHA-256 of the model space string, as before, because the string contains colons.
- `server-archive.json` stays a content file at the meeting root. The recording recovery file became `.recording-finalization-recovery.json` because it is app state.
- Custom library folders keep the index in the local cache with the same `IndexPaths` names. Old cache names there are disposable and rebuild.
- The migration drops indexes that use the app's `GDAY_NAME` collation before `VACUUM`, because Python can't load that collation. Recreating them in Python with a different ordering would corrupt them; the app recreates them with `CREATE INDEX IF NOT EXISTS` when it registers the directory module.

# Technical debt

- **Deleted provider keys can be reused** (resolved): retired keys are now kept in settings and skipped.
- **Kept outside the library format.** `LegacyImport` (Rust library import) and `LocalModelManager` import and consolidation of models from Application Support remain because they read sources outside the library.

# Notes

- Clone validation (aggregate counts only), rerun after the review fixes on a fresh APFS clone of the real library:
  - The dry run planned 2208 moves and 661 rewritten files. It assigned 5 provider keys and derived none for deleted providers.
  - No meeting needs review: the 8 meetings with earlier transcript files all have a valid `transcript.jsonl`, so none needed conversion.
  - After the second review round, one apply took 4 min 0 s, including the clone backup, SHA-256 checks, the permission check, the index phases and the load check. The strict JSONL check refused no meeting, and no keys needed retiring. The run record holds the backup inventory of 180,589 files, so it is 50 MB once verified.
  - A repeated dry run reported no remaining changes.
  - One earlier speaker labeling revision stayed unresolved because its text matches no saved source. Three user files in meeting folders stayed in place.
- A temporary Swift harness, since removed, read the migrated clone through the app's readers: settings, 495 meetings, summary records, transcript revisions, current transcription and speaker label records, labeling history, and data events. Its one warning came from a speaker label record over the history reader's 8 MB limit, which it also exceeded before migration.
- The first keyword index removal failed at `VACUUM` because of the app collation. The fix above was validated on a copy of that index and then on the fresh clone.
- Tests: 42 migration unittests (71 with the transcript and Rust import suites). They cover the dry run, apply, repeat run, conflicts, symlinks, deleted providers, ambiguous labeling, an index without the retirement marker, document transactions, keyword index removal, an unreadable index and settings steps. Since the review they also cover: stops at six points then resume, a SIGKILL followed by the documented rerun, files changed after planning or during the run, saved-array conversion, refused live-only data, invalid record keys, paths leaving the library, and retired keys. The full Swift suite ran 2007 tests with 2 failures outside storage: an agent tool-call limit test in another agent's work and a timing-dependent live source recovery case that passed on rerun. `LibraryStorageLayoutTests` covers the resolver, path validation, permissions, monitor exclusion, rollback in new folders, provider keys, reference resolution, and that the agent guide and both design documents list the resolver layout.
