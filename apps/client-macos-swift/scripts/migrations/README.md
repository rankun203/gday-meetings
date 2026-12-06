---
title: Library migration commands
date: 2026-10-03
status: active
scope: manual-library-migration
---

# Library storage v2

Use `library_storage_v2.py` to move a library to the layout in [the library storage contract](../../../../docs/design/2026-12-06-library-storage-contract.md). It requires Python 3.10 or later and uses only the standard library. Quit every copy of Gday Meetings first and keep it closed until the command finishes.

```sh
uv run --no-project python apps/client-macos-swift/scripts/migrations/library_storage_v2.py \
  "$HOME/.local/share/com.gdaymeetings.macos"
```

The default is a dry run that prints counts for each kind of change, the unknown items that stay in place, and whether the keyword index will be removed. Apply with a new backup folder outside the library:

```sh
uv run --no-project python apps/client-macos-swift/scripts/migrations/library_storage_v2.py \
  "$HOME/.local/share/com.gdaymeetings.macos" \
  --apply --backup "$HOME/.local/share/gday-meetings-backups/before-storage-v2"
```

Apply refuses to run while Gday Meetings is open or while `.document-transaction` holds an interrupted save. It makes a full APFS clone of the library and verifies every file with SHA-256 before moving anything. Then it:

- Assigns each provider in `settings.json` a key from its kind, such as `openai`, `quick-search` or `speaker-diarization`. A second provider of the same kind gets `-2`.
- Moves meeting records into `history/` and `providers/<provider-key>/`, and adds the provider key to `content.json`, the summary and transcript histories, summary records, and transcription records. Records from deleted providers get a key derived from the stored provider name. Every key records use without a provider in settings goes into `retiredProviderKeys`, so a new provider never takes it.
- Moves `transcript.json` and live transcript files into `.archive/` only when `transcript.jsonl` reads the way the app reads it. A saved array without one is converted first. A meeting whose transcript would be lost, such as unsaved live data, is listed for review and apply refuses.
- Converts earlier speaker labeling revisions that match exactly one transcript source into a source plus a speaker label result. Revisions that match none or several stay as they are and are counted.
- Moves the index into `.index/`, local models into `models/`, and task timings into `history/`. Files from earlier formats move into `.archive/` with their relative paths.
- Removes the keyword search tables from `.index/index.db` and compacts it. If the index can't be read, it moves to `.archive/.index/` and the app rebuilds it.

Data event paths stay as recorded. Unknown files stay in place and are listed. Symlinks, existing destinations and files that changed since the dry run stop the command before any change. History and provider folders become 0700 and their files 0600. After moving, it checks every file's bytes and modes against the plan and that the result reads the way the app reads it. A repeated run reports that no migration is needed.

Before changing anything, apply records the plan and the backup's inventory in `.archive/storage-v2-migration.json`. If a run stops partway, keep the app closed and run the same apply command again: it checks the backup against the recorded inventory, rechecks the library, and finishes the recorded steps, including each step of the keyword index removal. A run that stops before the record exists changed nothing; apply again with a new backup folder.

# Quick Search settings and chat removal

Use `settings_quick_search.py` after library storage v2. It renames Local Search to Quick Search in `settings.json` and moves chat data that the app no longer reads. It requires Python 3.10 or later and uses only the standard library. Quit every copy of Gday Meetings first and keep it closed until the command finishes.

```sh
uv run --no-project python apps/client-macos-swift/scripts/migrations/settings_quick_search.py \
  "$HOME/.local/share/com.gdaymeetings.macos"
```

The default is a dry run that lists each change. Apply with a new backup folder outside the library:

```sh
uv run --no-project python apps/client-macos-swift/scripts/migrations/settings_quick_search.py \
  "$HOME/.local/share/com.gdaymeetings.macos" \
  --apply --backup "$HOME/.local/share/gday-meetings-backups/before-quick-search"
```

Apply refuses to run while Gday Meetings is open or while `.document-transaction` holds an interrupted save. It copies every file it will change into the backup folder and verifies the copies before changing anything. Then it:

- Changes provider kind `localSearch` to `quickSearch` and its `localSearch` settings field to `quickSearch`. The names "Local Search", "Local Voice Search" and "Local Voice Search (CLSP)" become "Quick Search"; a name chosen by the person stays. A provider that still points at the retired CLSP worker is turned off.
- Adds `isTextSearchEnabled` (off) unless it is already set.
- Moves `context-chats.json` to `.archive/context-chats.json`.
- Moves meeting chat from `content.json` to `.archive/meetings/<folder>/content-chat.json` and removes the `chat` field. Empty `chat` fields stay; the app ignores them and drops them on its next save of that meeting.
- Moves `providers/library-text-search/` to `providers/text-search/`.

`settings.json` stays 0600 and each file is replaced atomically. After applying, it checks that nothing is left to change. A repeated run reports that no migration is needed. If a run stops partway, keep the app closed and apply again with a new backup folder; each step checks what it finds and skips work already done.

# Connections and providers

Use `settings_connections.py` after the Quick Search migration. It splits the providers in `settings.json` into connections, which hold endpoints and API keys, and providers, which describe how each feature is done. It requires Python 3.10 or later and uses only the standard library. Quit every copy of Gday Meetings first and keep it closed until the command finishes.

```sh
uv run --no-project python apps/client-macos-swift/scripts/migrations/settings_connections.py \
  "$HOME/.local/share/com.gdaymeetings.macos"
```

The default is a dry run that lists each change. Apply with a new backup folder outside the library:

```sh
uv run --no-project python apps/client-macos-swift/scripts/migrations/settings_connections.py \
  "$HOME/.local/share/com.gdaymeetings.macos" \
  --apply --backup "$HOME/.local/share/gday-meetings-backups/before-connections"
```

Apply refuses to run while Gday Meetings is open or while `.document-transaction` holds an interrupted save. It copies every file it will change into the backup folder and verifies the copies before changing anything. Then it:

- Turns OpenAI-compatible and Filedrop providers into connections with the same ID, name, endpoint and model. An image support choice becomes a model fact on the connection.
- Keeps each RunPod and Gday Meetings website provider, with its ID, name and capabilities, and gives it a new connection with the endpoint and upload choice.
- Creates one Summarization provider, which can switch connection and model. It takes the ID, Summary Prompt, Summarization switch and connection of the default OpenAI-compatible provider, or the first one when none is the default, and that connection gets a new ID. Other OpenAI-compatible providers stay as connections; the summary lists any Summary Prompt that is not kept. Without an OpenAI-compatible provider, the Summarization provider uses the connection automatically.
- Gives providers keys that name their kind, such as `this-mac`, `quick-search` and `summarization`. RunPod Transcription, which a library can hold more than once, gets `runpod-transcription-<hex>`, with 6 hex digits from the provider ID.
- Adds This Mac as a provider record and a Smart Search provider that uses the connection automatically. Defaults move to `defaultProviders`, and `autoDiarize` becomes `autoDiarizeOnPowerAdapter`. Settings from earlier versions get the choices the earlier app inferred while reading them.
- Moves `providers/<old key>/` to `providers/<new key>/` in each meeting and in the library for every changed key, and updates `providerKey` in every JSON file of each meeting, such as summary records, transcriptions, summary histories and `content.json`. The folders of every former OpenAI-compatible provider merge into `providers/summarization/`. A record found in more than one of them is kept once when the copies are identical after the update; when they differ, the command stops before changing anything and names both files.
- Updates `providerID` values that name another former OpenAI-compatible provider, in `tasks.jsonl` and in finished summary records, to the Summarization provider. Other references stay unchanged.
- Stops before changing anything while unfinished summary tasks (queued, running or paused) use an OpenAI-compatible provider other than the default. Their requests were prepared for that provider's connection and must not run on another one. The message gives counts only; open the app, let them finish or cancel them, quit, then run again. A cancelled or discarded prepared request doesn't block; it moves with its folder and keeps its provider ID, so it can never be sent to another connection.
- Moves library-wide `providers/<key>/` folders of providers that became connections, such as the cached model list, to `.archive/providers/<key>/`.

API keys never pass through the command. When a key's owner gets a new ID, `settings.json` lists the move in `pendingCredentialMoves`. Open Gday Meetings once after applying: on launch it moves each listed Keychain item to the new connection and removes the list. These are items Gday Meetings created, so macOS does not ask for permission. If a move fails, the app keeps the list, reports the error, and tries again on the next launch.

Folders and records change first and `settings.json` last, so a current `settings.json` marks a finished run. `settings.json` stays 0600 and each file is replaced atomically. After applying, it checks that nothing is left to change. A repeated run reports that no migration is needed. If a run stops partway, keep the app closed and apply again with a new backup folder; each step checks what it finds and skips work already done.

# Saved transcript arrays to JSONL

Use `transcript_jsonl.py` to convert the local `transcript.json` segment arrays used before the canonical JSONL change. This is an explicit maintenance command, not an automatic app migration. It requires Python 3.10 or later and uses only the standard library.

Quit every copy of Gday Meetings before applying. Keep it closed until verification finishes. Run from the repository root, replacing the library path if Data settings points elsewhere:

```sh
uv run --no-project python apps/client-macos-swift/scripts/migrations/transcript_jsonl.py \
  "$HOME/.local/share/com.gdaymeetings.macos"
```

The default is a dry run. Apply with a new backup directory outside the library:

```sh
uv run --no-project python apps/client-macos-swift/scripts/migrations/transcript_jsonl.py \
  "$HOME/.local/share/com.gdaymeetings.macos" \
  --apply --backup "$HOME/.local/share/gday-meetings-backups/before-transcript-jsonl"
```

A normal Python installation can run the same command with `python3` instead of `uv run --no-project python`.

The command copies the entire library and verifies every file with SHA-256 before changing transcripts. Each saved array becomes one JSON object per segment line. Text, times, identities, speaker assignments, and unknown fields are preserved. It verifies decoded rows before removing each old array and checks that every other file remains unchanged. It refuses conflicting existing JSONL, malformed segments, symlinks, and unresolved live-only data. A repeated run after completion makes no changes.

Existing `transcript-revisions.json` and legacy live artifacts remain byte-for-byte unchanged. Older live snapshots are retained on disk; this command does not turn them into new selectable revisions or replay raw recognition events. A saved empty array remains empty only when its legacy snapshot has no saved phrases or edits. If the command reports unresolved live data, recover or review that meeting with the previous app before conversion; it will not guess which version is authoritative. No new live checkpoint is synthesized, so historical live completion or gap metadata is not newly attached to the canonical transcript.

After success, reopen the app and select a meeting. Keep the backup until content and assignments have been reviewed. If interrupted, leave the app closed: rerunning accepts already converted meetings and matching JSON/JSONL pairs. Use a fresh backup destination for another apply. The original full backup remains the recovery source; restore it to a separate library folder and choose that folder in Data settings if needed. Do not overlay it onto an open library.

Run synthetic checks with:

```sh
uv run --no-project python -m unittest discover \
  -s apps/client-macos-swift/scripts/migrations -p 'test_*.py'
```

# Rust library import

Use `rust_library.py` to copy a stopped Rust library into an existing Swift library. It requires Python 3.11 or later. Quit both apps and pause external library editors until verification finishes. An isolated UI Preview bundle may stay open; its library is temporary.

```sh
uv run --no-project python apps/client-macos-swift/scripts/migrations/rust_library.py \
  "$HOME/.local/share/com.gdaymeetings.macos.rust" \
  "$HOME/.local/share/com.gdaymeetings.macos" --embedding-origin runpod
```

The required `--embedding-origin runpod` flag confirms known source provenance; do not use this command for embeddings from an unknown provider. Review the dry-run counts, then add `--apply --backup /path/to/new-backup-folder`. The backup folder must be new and outside both libraries. The command verifies a full destination backup, stages imported files, checks source and destination hashes again, and publishes without replacing existing files. It verifies the resulting inventory and leaves source files unchanged. Both applications and other library writers must remain stopped; filesystem checks do not lock out arbitrary external editors.

Meetings receive stable IDs, canonical `transcript.jsonl`, notes, summaries, to-dos, speaker assignments, and copied audio and attachments. An exact complete audio-file hash match reuses an existing meeting and preserves its current content. Source artifacts remain in that meeting's `legacy-rust/` folder. Unsupported fields, transcript word details, profile history, tag notes, and conversations remain in `legacy-rust/` or `rust-import-archive/`; archived conversations are not added to the current chat interface. Audio is copied once. Settings, secrets, caches, and logs are not imported.

People receive stable separate identities; names alone do not establish that two profiles belong to the same person. All confirmed voice samples, including duplicate confirmations, retain their exact vectors and `legacy:rust:runpod` provenance. Rust samples do not identify the embedding model and revision, so they retain the Swift `unknownLegacy` compatibility type. They are preserved for recovery and future conversion but do not qualify for typed automatic speaker matching. The tool does not normalize vectors or label them as a current model. A sample links to a speaker only when the source meeting, assigned person, and exact vector identify one speaker; otherwise it retains a stable unresolved speaker ID and its source evidence in the archive.

Invalid optional meeting-speaker vectors are omitted from the current speaker record and retained in the archive. References to deleted source profiles remain unresolved instead of creating a person. Existing same-name tags keep the destination's exclusion setting. The dry run reports these cases, and `.rust-library-import.json` records private source mappings, source hashes, output paths, and review details including name overlaps. Review those details after importing.

A repeated run with the same source preserves subsequent destination edits and makes no changes. A changed source or missing imported file stops the command for review. After an interrupted publication, keep both apps closed; a fresh run accepts already published files only when their bytes match the planned import. Use a new backup folder. The original destination backup and unchanged Rust library remain recovery sources. Do not overlay a backup onto an open library.

After the import, rebuild the disposable search index before reviewing the imported library. This command preserves the existing index files; it does not claim that their cached entries include imported meetings. Keep the app closed while moving the old index and event-cache files to a separate recovery folder, then reopen the app to rebuild from the authoritative meeting files.
