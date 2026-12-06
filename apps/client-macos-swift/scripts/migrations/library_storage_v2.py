#!/usr/bin/env python3
"""Move a stopped library to the v2 storage layout. Dry run unless --apply is supplied.

The layout is defined in docs/design/2026-12-06-library-storage-contract.md:
content keeps named files, history moves to history/, provider data moves to
providers/<provider-key>/, and app state uses dot-prefixed names. References
gain the provider key that locates their records.

An applied run records its plan in .archive/storage-v2-migration.json before it
changes anything. If the run stops, running it again with --apply finishes the
recorded plan; every step checks the bytes it finds before acting.
"""
import argparse
import collections
import hashlib
import json
import math
import os
from pathlib import Path, PurePosixPath
import re
import sqlite3
import stat
import subprocess

from transcript_jsonl import MigrationError as TranscriptError, live_is_empty, rows_from_json

UUID = r'[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
HEX64 = re.compile(r'^[0-9a-f]{64}$')
UUID_NAME = re.compile(rf'^{UUID}$')
KEY = re.compile(r'^[a-z0-9]+(-[a-z0-9]+)*$')

# Mirrors ProviderKey in ServiceProviders.swift.
THIS_MAC, LIBRARY_TEXT_SEARCH = 'this-mac', 'library-text-search'
BUILT_IN = {THIS_MAC, LIBRARY_TEXT_SEARCH}
KIND_BASE = {
    'appleSpeech': THIS_MAC, 'runpod': 'runpod', 'openAICompatible': 'openai', 'gdayWebsite': 'gday-website',
    'filedrop': 'filedrop', 'speakerLabeling': 'speaker-diarization', 'localSearch': 'quick-search',
}
# Names the app gave sources that have no settings provider.
THIS_MAC_SOURCE_NAMES = {'This Mac', 'Transcript'}
LEGACY_LABELING_NAME = 'Community-1 Speaker Labeling'
RETIRED_VOICE_SEARCH_PROVIDER = 'E21BE59C-BDBE-4525-9379-D21066E08E8A'

# Meeting root files that move into history/ or app state unchanged in name.
MEETING_RENAMES = {
    'summary-history.json': 'history/summary-history.json',
    'transcript-revisions.json': 'history/transcript-revisions.json',
    'data-events.jsonl': 'history/data-events.jsonl',
    'notes-image-previews.json': '.cache/notes-image-previews.json',
    'recording-finalization-recovery.json': '.recording-finalization-recovery.json',
}
MEETING_ARCHIVE = re.compile(r'^(legacy-rust|transcript\.json|live-transcript.*|speaker-evidence.*)$')
MEETING_CONTENT = re.compile(
    r'^(metadata\.json|content\.json|transcript\.jsonl|transcript-checkpoint\.json|summary\.md|notes\.md'
    r'|notes \(changed on disk\)\.md|server-archive\.json|assets|history|providers|\.cache|\.DS_Store'
    r'|\.recording-finalization-recovery\.json|.*\.(opus|m4a|wav|mp3|caf|aac|flac|ogg|webm|mp4))$')
LIBRARY_CONTENT = {
    'AGENTS.md', 'settings.json', 'tasks.jsonl', 'context-chats.json', 'meetings', 'people', 'tags',
    'voice-library', 'models', 'providers', 'history', '.index', '.archive', '.DS_Store',
    '.task-awake-time.json',  # app state written by the new app; never moved
}
LIBRARY_ARCHIVE = {
    '.rust-library-import.json', 'migration-manifest.json', 'rust-import-archive', '.migration-backups', '.backups',
    'retired-voice-search-v1',
}
INDEX_RENAMES = {
    'index.db': '.index/index.db', 'index.db-wal': '.index/index.db-wal', 'index.db-shm': '.index/index.db-shm',
    'index.db.md': '.index/index.db.md', '.index-events.json': '.index/events.json',
    '.index-search-graphs': '.index/search-graphs', 'search-index-rebuild.json': '.index/search-index-rebuild.json',
}
PROVIDER_CACHE_FILES = {'models.json', 'languages.json', 'search-log.jsonl'}
# Search no longer keeps a keyword index. Its FTS5 table, the FTS5 shadow tables,
# the backfill state and their module registry rows are removed from the index.
TERM_NAMESPACE = 'provider_semantic_terms'
# The recorded plan of an applied run; it lets an interrupted run finish.
MANIFEST = '.archive/storage-v2-migration.json'
MANIFEST_TEMPORARY = '.archive/.storage-v2-migration.json.tmp'
# Disposable index files: checked for links, but their bytes change during the index phases.
DISPOSABLE = ('.index/', '.archive/.index/')


def term_tables(database):
    """Keyword index tables present in an index database, or None when it can't be read."""
    if not database.exists():
        return []
    try:
        connection = sqlite3.connect(database.as_uri() + '?mode=ro', uri=True)
        try:
            return [name for (name,) in connection.execute(
                "SELECT name FROM sqlite_master WHERE type='table' AND (name=? OR name LIKE ? ESCAPE '\\')",
                (TERM_NAMESPACE, TERM_NAMESPACE.replace('_', '\\_') + '\\_%'))]
        finally:
            connection.close()
    except sqlite3.Error:
        return None


def drop_term_tables(database):
    """Drops the keyword index tables and their registry rows in one transaction.
    The app must be stopped. Dropping is idempotent: a second call finds nothing to drop."""
    connection = sqlite3.connect(database, isolation_level=None)
    try:
        tables = [name for (name,) in connection.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND (name=? OR name LIKE ? ESCAPE '\\')",
            (TERM_NAMESPACE, TERM_NAMESPACE.replace('_', '\\_') + '\\_%'))]
        # Dropping an FTS5 table also drops its shadow tables; drop virtual tables first.
        virtual = [name for (name,) in connection.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND sql LIKE 'CREATE VIRTUAL TABLE%'") if name in tables]
        connection.execute('BEGIN IMMEDIATE')
        try:
            for name in virtual + [t for t in tables if t not in virtual]:
                connection.execute(f'DROP TABLE IF EXISTS "{name}"')
            registry = {name for (name,) in connection.execute("SELECT name FROM sqlite_master WHERE type='table'")}
            if 'index_modules' in registry:
                connection.execute('DELETE FROM index_modules WHERE namespace=?', (TERM_NAMESPACE,))
            if 'index_module_tables' in registry:
                connection.execute('DELETE FROM index_module_tables WHERE namespace=?', (TERM_NAMESPACE,))
            # VACUUM rebuilds indexes, and the app's collations exist only in the app. Those
            # indexes are dropped here; the app recreates them when it registers its modules.
            for name, sql in connection.execute("SELECT name, sql FROM sqlite_master WHERE type='index'").fetchall():
                collations = set(re.findall(r'COLLATE\s+(\w+)', sql or '', re.IGNORECASE))
                if {c.upper() for c in collations} - {'BINARY', 'NOCASE', 'RTRIM'}:
                    connection.execute(f'DROP INDEX "{name}"')
            connection.execute('COMMIT')
        except sqlite3.Error:
            connection.execute('ROLLBACK')
            raise
    finally:
        connection.close()


def compact_index(database):
    """Reclaims the dropped tables' space and checks the result. Safe to repeat."""
    connection = sqlite3.connect(database, isolation_level=None)
    try:
        connection.execute('VACUUM')
        connection.execute('PRAGMA wal_checkpoint(TRUNCATE)')
        if connection.execute('PRAGMA integrity_check').fetchone()[0] != 'ok':
            raise MigrationError('The index failed its integrity check after removing the keyword index.')
    finally:
        connection.close()


class MigrationError(ValueError):
    pass


def checkpoint(phase):
    """Marks a point an interrupted run can resume from. Tests stop the run here."""


def checked_key(value, where, keys=None):
    """Provider keys become path components, so every key read from a file is validated.
    Keys records use are observed, so the ones without a provider in settings are retired."""
    if not isinstance(value, str) or len(value) > 64 or not KEY.match(value):
        raise MigrationError(f'{where} has an invalid provider key.')
    if keys is not None:
        keys.observed.add(value)
    return value


def contained(relative):
    """A plain relative path that stays inside the library."""
    path = PurePosixPath(relative)
    return bool(relative) and '\\' not in relative and not path.is_absolute() \
        and os.path.normpath(relative) == relative and not any(part in ('.', '..') for part in path.parts)


def sha256(payload):
    return hashlib.sha256(payload).hexdigest()


def file_hash(path):
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


# Steps that restructure settings.json before provider keys are assigned. Each step takes the
# parsed settings, changes them in place, and returns a short description when it changed
# something (None otherwise). Steps must be idempotent: a repeated run returns None. New
# providers a step adds get keys from their kind like every other provider, and references to
# provider IDs a step keeps resolve through those keys.
SETTINGS_STEPS = []


def load_json(path):
    try:
        return json.loads(path.read_bytes())
    except (OSError, json.JSONDecodeError) as error:
        raise MigrationError(f'{path.name} is not readable JSON: {error}') from error


def dump_json(value):
    return json.dumps(value, ensure_ascii=False, separators=(',', ':'), allow_nan=False).encode('utf-8')


def slug(name):
    text = re.sub(r'[^a-z0-9]+', '-', (name or '').lower()).strip('-')
    return text[:64].strip('-')


def unique(base, taken):
    taken = set(taken) | BUILT_IN
    if base not in taken:
        return base
    suffix = 2
    while f'{base}-{suffix}' in taken:
        suffix += 1
    return f'{base}-{suffix}'


class Keys:
    """Provider keys for settings providers, plus stable derived keys for deleted providers."""

    def __init__(self, settings, reserved=frozenset()):
        """`reserved` holds keys that folders and records already use; new keys avoid them."""
        self.settings = settings
        self.by_id, self.by_name, self.kind_key = {}, {}, {}
        self.derived_by_id, self.derived_by_name = {}, {}
        self.observed = set()  # every key a record or reference uses after migration
        providers = settings.get('serviceProviders') or []
        retired = settings.get('retiredProviderKeys') or []
        if not isinstance(retired, list):
            raise MigrationError('settings.json has invalid retired provider keys.')
        self.retired = {checked_key(key, 'settings.json') for key in retired}
        # Keys of deleted providers still name their folders, so new keys avoid them.
        taken = set(self.retired)
        seen = set()
        for provider in providers:
            key = provider.get('key')
            if key is not None and (not isinstance(key, str) or not KEY.match(key) or len(key) > 64
                                    or key in BUILT_IN or key in seen):
                raise MigrationError('settings.json has an invalid or repeated provider key.')
            if key:
                seen.add(key)
        taken |= seen
        self.reserved = set(reserved) - seen
        taken |= self.reserved
        self.assigned = 0
        for provider in providers:
            if not provider.get('key'):
                base = KIND_BASE.get(provider.get('kind'))
                if base is None:
                    raise MigrationError('settings.json has a provider of an unknown kind.')
                provider['key'] = unique(base, taken)
                taken.add(provider['key'])
                self.assigned += 1
            self.by_id[str(provider.get('id', '')).upper()] = provider['key']
            self.by_name.setdefault(provider.get('name'), provider['key'])
            self.kind_key.setdefault(provider.get('kind'), provider['key'])
        self.taken = taken
        self.speaker_labeling = self.kind_key.get('speakerLabeling', KIND_BASE['speakerLabeling'])
        self.local_search = self.kind_key.get('localSearch', KIND_BASE['localSearch'])

    def _derive(self, name, fallback):
        key = unique(slug(name) or fallback, self.taken)
        self.taken.add(key)
        return key

    def for_provider(self, provider_id, name, fallback):
        """A summary or attempt provider: its settings key, or a key derived once per deleted provider."""
        if provider_id:
            identity = str(provider_id).upper()
            if identity in self.by_id:
                return self.by_id[identity]
            if identity not in self.derived_by_id:
                self.derived_by_id[identity] = self._derive(name, fallback)
            return self.derived_by_id[identity]
        return self.for_name(name, fallback)

    def for_name(self, name, fallback):
        if name in self.by_name:
            return self.by_name[name]
        if name not in self.derived_by_name:
            self.derived_by_name[name] = self._derive(name, fallback)
        return self.derived_by_name[name]

    def for_source(self, name):
        """A transcript source records only its provider's display name."""
        if name in THIS_MAC_SOURCE_NAMES:
            return THIS_MAC
        if name == LEGACY_LABELING_NAME:
            return self.speaker_labeling
        return self.for_name(name, 'transcription')

    @property
    def derived(self):
        return len(self.derived_by_id) + len(self.derived_by_name)

    @property
    def derived_keys(self):
        return set(self.derived_by_id.values()) | set(self.derived_by_name.values())


def key_source(source, keys):
    if isinstance(source, dict):
        if source.get('providerKey') is not None:
            checked_key(source['providerKey'], 'A transcript source', keys)
        else:
            source['providerKey'] = keys.for_source(source.get('providerName'))
            keys.observed.add(source['providerKey'])


def key_label_source(source, keys):
    if isinstance(source, dict):
        if source.get('providerKey') is not None:
            checked_key(source['providerKey'], 'A speaker label source', keys)
        else:
            source['providerKey'] = keys.speaker_labeling
            keys.observed.add(source['providerKey'])


def key_meeting(meeting, keys):
    """Adds keys to the references a saved meeting carries."""
    if not isinstance(meeting, dict):
        return
    key_source(meeting.get('transcriptSource'), keys)
    key_label_source(meeting.get('speakerLabelSource'), keys)
    attempt = meeting.get('transcriptionAttempt')
    if isinstance(attempt, dict):
        if attempt.get('providerKey') is not None:
            checked_key(attempt['providerKey'], 'A transcription attempt', keys)
        else:
            attempt['providerKey'] = keys.for_provider(
                attempt.get('providerID'), None, KIND_BASE.get(attempt.get('kind'), 'transcription'))
            keys.observed.add(attempt['providerKey'])


def same_text(lhs, rhs):
    fields = ('id', 'text', 'start', 'end', 'source', 'session', 'analysisTrackID')
    return len(lhs) == len(rhs) and all(
        all(a.get(field) == b.get(field) for field in fields) for a, b in zip(lhs, rhs))


def is_legacy_labeling(revision):
    return not revision.get('speakerLabelSource') and (revision.get('source') or {}).get('providerName') \
        == LEGACY_LABELING_NAME


def resolve_legacy(revision, candidates, keys):
    """Ports the former app interpretation: a legacy labeling run with exactly one
    matching text source becomes that source plus a speaker label result."""
    matches = [c for c in candidates if same_text(c.get('segments') or [], revision.get('segments') or [])]
    sources = {(c.get('source') or {}).get('id') or c.get('id') for c in matches}
    if len(sources) != 1:
        return None
    parent = matches[0]
    parent_source = dict(parent['source']) if parent.get('source') else {
        'id': parent.get('id'), 'providerName': 'Transcript', 'generatedAt': parent.get('savedAt')}
    key_source(parent_source, keys)
    return parent, parent_source


def convert_legacy(meeting_folder, content, rows, metadata, history, keys):
    """Returns the number of converted revisions and the number left ambiguous."""
    transcript_source = content.get('transcriptSource') if content else None
    label_source = content.get('speakerLabelSource') if content else None
    current = None
    if rows:
        current = {
            'id': (label_source or {}).get('resultID') or (transcript_source or {}).get('id') or metadata.get('id'),
            'savedAt': (transcript_source or {}).get('generatedAt', metadata.get('createdAt')),
            'source': transcript_source, 'speakerLabelSource': label_source, 'segments': rows,
        }
    revisions = (history or {}).get('revisions') or []
    values = [r for r in revisions if not current or r.get('id') != current['id']]
    if current:
        values.append(current)
    originals = [r for r in values if not is_legacy_labeling(r)]
    converted = ambiguous = 0
    for revision in values:
        if not is_legacy_labeling(revision):
            continue
        resolved = resolve_legacy(revision, originals, keys)
        if resolved is None:
            ambiguous += 1
            continue
        parent, parent_source = resolved
        label = {'resultID': revision.get('id'), 'providerKey': keys.speaker_labeling,
                 'providerName': 'Community-1', 'generatedAt': revision.get('savedAt')}
        if revision is current:
            content['speakerLabelSource'] = label
            content['transcriptSource'] = parent_source
        else:
            revision['speakerLabelSource'] = label
            revision['savedAt'] = parent.get('savedAt')
            revision['source'] = parent_source
        converted += 1
    return converted, ambiguous


class Plan:
    def __init__(self, root):
        self.root = root
        self.moves = []        # (source, destination) relative paths; files or folders
        self.rewrites = {}     # destination relative path -> (new bytes, SHA-256 expected there first or None)
        self.sources = {}      # relative path -> SHA-256 of the bytes planning read
        self.unknown = []
        self.refused = []      # (meeting folder, reason): the run refuses to apply
        self.counts = collections.Counter()
        self.settings = None
        self.keys = None
        self.drop_terms = False
        self.fix_modes = False

    def read(self, relative):
        payload = (self.root / relative).read_bytes()
        self.sources[relative] = sha256(payload)
        return payload

    def read_json(self, relative):
        try:
            return json.loads(self.read(relative))
        except (OSError, json.JSONDecodeError) as error:
            raise MigrationError(f'{relative} is not readable JSON: {error}') from error

    def move(self, source, destination, category):
        self.moves.append((source, destination))
        self.counts[category] += 1

    def archive(self, source, category='archived'):
        self.move(source, f'.archive/{source}', category)

    def rewrite(self, destination, value, original, category, source):
        """Plans new bytes for a file planning read at `source`; it may have moved to `destination`."""
        if value != original:
            self.rewrites[destination] = (dump_json(value), self.sources[source])
            self.counts[category] += 1

    def create(self, destination, payload, category):
        self.rewrites[destination] = (payload, None)
        self.counts[category] += 1

    def refuse(self, folder, reason):
        self.refused.append((folder, reason))

    @property
    def empty(self):
        return not (self.moves or self.rewrites or self.drop_terms or self.refused or self.fix_modes)

    def summary(self):
        lines = [f'{len(self.moves)} moves, {len(self.rewrites)} rewritten files.']
        lines += [f'  {name}: {count}' for name, count in sorted(self.counts.items())]
        lines.append(f'  provider keys assigned in settings: {self.keys.assigned}')
        lines.append(f'  keys derived for deleted providers: {self.keys.derived}')
        if self.fix_modes:
            lines.append('  history and provider permissions: set folders to 0700 and files to 0600')
        if self.drop_terms:
            lines.append('  keyword index: drop provider_semantic_terms tables from .index/index.db, then VACUUM')
        if self.unknown:
            lines.append(f'{len(self.unknown)} unknown items stay in place:')
            lines += [f'  {path}' for path in self.unknown]
        if self.refused:
            lines.append(f'{len(self.refused)} meetings need review before migration can apply:')
            lines += [f'  {folder}: {reason}' for folder, reason in self.refused]
        return '\n'.join(lines)


def lexists(path):
    return os.path.lexists(path)


def refuse_links(root):
    for directory, folders, files in os.walk(root):
        for name in folders + files:
            if os.path.islink(os.path.join(directory, name)):
                raise MigrationError('Library symlinks require manual review before migration.')


def plan(root):
    root = root.resolve(strict=True)
    refuse_links(root)
    result = Plan(root)
    settings = result.read_json('settings.json') if (root / 'settings.json').exists() else {}
    original_settings = json.loads(json.dumps(settings))
    for step in SETTINGS_STEPS:
        description = step(settings)
        if description:
            result.counts[f'settings: {description}'] += 1
    result.keys = keys = Keys(settings, folder_keys(root) | record_keys(root))

    plan_library(root, result, keys)
    # The index is checked where it is now; it is dropped after it moves to .index/.
    index_moves = dict(result.moves)
    if index_moves.get('index.db') == '.index/index.db':
        tables = term_tables(root / 'index.db')
    elif 'index.db' in index_moves or lexists(root / 'index.db'):
        tables = []
    else:
        tables = term_tables(root / '.index' / 'index.db')
    result.drop_terms = tables is None or bool(tables)
    meetings = root / 'meetings'
    for folder in sorted(meetings.iterdir()) if meetings.is_dir() else []:
        if folder.is_dir():
            plan_meeting(root, folder, result, keys)
    # Every key that names a folder or a reference without a provider in settings is retired, so a
    # new provider never takes it: derived keys, keys records already carry, and the fallback
    # speaker labeling and search keys.
    retire = observed_keys(root, result, keys) - {p['key'] for p in settings.get('serviceProviders') or []} - BUILT_IN
    if retire - keys.retired:
        settings['retiredProviderKeys'] = sorted(keys.retired | retire)
    if settings != original_settings:
        result.settings = settings
        result.rewrites['settings.json'] = (dump_json(settings), result.sources.get('settings.json'))
    result.fix_modes = bool(permission_problems(root))
    check_destinations(root, result)
    return result


# Active provider folders: library-wide or in a meeting. Archived paths never name a key.
PROVIDER_PATH = re.compile(r'^(?:meetings/[^/]+/)?providers/([^/]+)/')


def folder_keys(root):
    """Keys that already name provider folders. The former search folder moves to the quick search key."""
    found = set()
    folders = [root / 'providers'] + [folder / 'providers' for folder in sorted((root / 'meetings').iterdir())]
    for folder in folders:
        if folder.is_dir():
            found |= {name for name in os.listdir(folder)
                      if KEY.match(name) and not UUID_NAME.match(name) and name != 'local-search'}
    return found


def record_keys(root):
    """Provider keys records already carry, read before settings keys are assigned so a keyless
    provider never takes a key that belongs to another provider's records."""
    found = set()

    def collect(value, where):
        if isinstance(value, dict):
            for name, item in value.items():
                if name == 'providerKey' and item is not None:
                    found.add(checked_key(item, where))
                else:
                    collect(item, where)
        elif isinstance(value, list):
            for item in value:
                collect(item, where)
    meetings = root / 'meetings'
    for folder in sorted(meetings.iterdir()) if meetings.is_dir() else []:
        if not folder.is_dir():
            continue
        for name in sorted(os.listdir(folder)):
            if re.match(r'^(summary-generation|transcription-source)-.*\.json$', name) or name in (
                    'content.json', 'summary-history.json', 'transcript-revisions.json',
                    'recording-finalization-recovery.json', '.recording-finalization-recovery.json'):
                collect(load_json(folder / name), f'{folder.name}/{name}')
        for name in ('summary-history.json', 'transcript-revisions.json'):
            if (folder / 'history' / name).is_file():
                collect(load_json(folder / 'history' / name), f'{folder.name}/history/{name}')
        for path in sorted(folder.glob('providers/*/summaries/*.json')) + sorted(
                folder.glob('providers/*/transcriptions/*.json')):
            collect(load_json(path), f'{folder.name}/{path.relative_to(folder)}')
    return found


def observed_keys(root, result, keys):
    keys_in_paths = set(keys.observed) | keys.derived_keys | keys.reserved
    for path in [destination for _, destination in result.moves] + list(result.rewrites):
        if match := PROVIDER_PATH.match(path):
            keys_in_paths.add(match.group(1))
    if bad := sorted(key for key in keys_in_paths if not isinstance(key, str) or not KEY.match(key) or len(key) > 64):
        raise MigrationError(f'A planned provider folder has an invalid key: {bad[0]!r}')
    return keys_in_paths


def plan_library(root, result, keys):
    index_retired = (root / 'retired-voice-search-v1').exists()
    for name in sorted(os.listdir(root)):
        path = root / name
        if name in INDEX_RENAMES:
            # Without the retirement marker the index may still hold retired voice search tables.
            if index_retired or name not in ('index.db', 'index.db-wal', 'index.db-shm'):
                result.move(name, INDEX_RENAMES[name], 'index files')
            else:
                result.archive(name, 'archived index files')
        elif name in LIBRARY_ARCHIVE:
            result.archive(name)
        elif name == 'task-performance-v1.json':
            result.move(name, 'history/task-performance.json', 'history files')
        elif name == 'LocalModels':
            if (path / 'clsp').exists():
                result.archive('LocalModels/clsp', 'archived retired models')
            result.move('LocalModels', 'models', 'model folders')
        elif name == 'providers':
            plan_library_providers(root, result, keys)
        elif name not in LIBRARY_CONTENT and name != '.document-transaction':
            result.unknown.append(name)


def plan_library_providers(root, result, keys):
    for name in sorted(os.listdir(root / 'providers')):
        if not UUID_NAME.match(name):
            if not KEY.match(name) and name != '.DS_Store':
                result.unknown.append(f'providers/{name}')
            continue
        key = keys.by_id.get(name.upper())
        if key is None:
            result.archive(f'providers/{name}', 'archived deleted provider data')
            continue
        for file in sorted(os.listdir(root / 'providers' / name)):
            source = f'providers/{name}/{file}'
            if file in PROVIDER_CACHE_FILES:
                result.move(source, f'providers/{key}/{file}', 'provider files')
            else:
                result.archive(source)


def plan_meeting(root, folder, result, keys):
    relative = folder.relative_to(root).as_posix()

    def at(name):
        return f'{relative}/{name}'

    names = sorted(os.listdir(folder))
    metadata = result.read_json(at('metadata.json')) if (folder / 'metadata.json').exists() else {}
    content = result.read_json(at('content.json')) if (folder / 'content.json').exists() else None
    original_content = json.loads(json.dumps(content))
    rows = plan_transcript(folder, names, content, result, at)

    # Summary generation records locate their provider through providerID.
    summary_keys = {}
    for name in names:
        match = re.match(rf'^summary-generation-({UUID})\.json$', name)
        if not match:
            continue
        record = result.read_json(at(name))
        original = json.loads(json.dumps(record))
        provider_id = record.get('providerID')
        if record.get('providerKey') is not None:
            key = checked_key(record['providerKey'], at(name), keys)
        else:
            key = keys.for_provider(provider_id, record.get('providerName'), 'openai') if provider_id else None
        record['providerKey'] = key
        identity = match.group(1).upper()
        summary_keys[identity] = key
        destination = f'providers/{key}/summaries/{identity}.json' if key else f'history/summaries/{identity}.json'
        result.move(at(name), at(destination), 'summary records')
        result.rewrite(at(destination), record, original, 'summary records keyed', at(name))

    for name in names:
        source = at(name)
        if match := re.match(rf'^transcription-source-({UUID})\.json$', name):
            record = result.read_json(source)
            original = json.loads(json.dumps(record))
            key_source(record.get('source'), keys)
            key = (record.get('source') or {}).get('providerKey') or THIS_MAC
            destination = at(f'providers/{key}/transcriptions/{match.group(1).upper()}.json')
            result.move(source, destination, 'transcription records')
            result.rewrite(destination, record, original, 'transcription records keyed', source)
        elif match := re.match(rf'^speaker-labels-({UUID})\.json$', name):
            result.move(source, at(f'providers/{keys.speaker_labeling}/speaker-labels/{match.group(1).upper()}.json'),
                        'speaker label records')
        elif match := re.match(rf'^diarization-projection-({UUID})\.json$', name):
            result.move(source, at(f'providers/{keys.speaker_labeling}/diarization-projections/'
                                   f'{match.group(1).upper()}.json'), 'diarization projections')
        elif name == 'voice-analysis' and (folder / name).is_dir():
            for file in sorted(os.listdir(folder / name)):
                stem = file[:-5] if file.endswith('.json') else ''
                if HEX64.match(stem):
                    result.move(at(f'voice-analysis/{file}'),
                                at(f'providers/{keys.speaker_labeling}/voice-analysis/{file}'), 'voice analyses')
                else:
                    result.archive(at(f'voice-analysis/{file}'))
        elif name in MEETING_RENAMES and name not in ('summary-history.json', 'transcript-revisions.json',
                                                      'recording-finalization-recovery.json'):
            result.move(source, at(MEETING_RENAMES[name]), 'history and state files')
        elif MEETING_ARCHIVE.match(name):
            pass  # plan_transcript archives these once a verified transcript.jsonl holds the transcript
        elif name == 'providers' and (folder / name).is_dir():
            plan_meeting_providers(folder, at, result, keys)
        elif re.match(r'^summary-generation-', name) or name in MEETING_RENAMES:
            pass
        elif not MEETING_CONTENT.match(name):
            result.unknown.append(source)

    # History files: move from the root if needed, then add keys wherever they are.
    history_name = 'summary-history.json'
    history_path = existing(folder, history_name, MEETING_RENAMES[history_name], result, at)
    if history_path:
        history = result.read_json(at(history_path))
        original = json.loads(json.dumps(history))
        for entry in history.get('entries') or []:
            if 'providerKey' in entry:
                if entry['providerKey'] is not None:
                    checked_key(entry['providerKey'], at(history_path), keys)
                continue
            identity = str(entry.get('id', '')).upper()
            if identity in summary_keys:
                entry['providerKey'] = summary_keys[identity]
            elif (folder / f'history/summaries/{identity}.json').exists():
                entry['providerKey'] = None  # an edited summary has no provider
            else:
                entry['providerKey'] = existing_summary_key(folder, identity) or keys.for_name(
                    entry.get('providerName'), 'openai')
        result.rewrite(at(MEETING_RENAMES[history_name]), history, original, 'summary histories keyed',
                       at(history_path))

    revisions_name = 'transcript-revisions.json'
    revisions_path = existing(folder, revisions_name, MEETING_RENAMES[revisions_name], result, at)
    revisions = result.read_json(at(revisions_path)) if revisions_path else None
    original_revisions = json.loads(json.dumps(revisions))
    converted, ambiguous = convert_legacy(folder, content, rows, metadata, revisions, keys)
    result.counts['legacy labeling converted'] += converted
    result.counts['legacy labeling left unresolved'] += ambiguous
    if revisions is not None:
        for revision in revisions.get('revisions') or []:
            key_source(revision.get('source'), keys)
            key_label_source(revision.get('speakerLabelSource'), keys)
        result.rewrite(at(MEETING_RENAMES[revisions_name]), revisions, original_revisions,
                       'transcript histories keyed', at(revisions_path))

    if content is not None:
        key_meeting(content, keys)
        result.rewrite(at('content.json'), content, original_content, 'meeting contents keyed', at('content.json'))

    recovery_name = 'recording-finalization-recovery.json'
    recovery_path = existing(folder, recovery_name, MEETING_RENAMES[recovery_name], result, at)
    if recovery_path:
        recovery = result.read_json(at(recovery_path))
        original = json.loads(json.dumps(recovery))
        key_meeting(recovery.get('baseline'), keys)
        key_meeting(recovery.get('proposed'), keys)
        result.rewrite(at(MEETING_RENAMES[recovery_name]), recovery, original, 'recovery files keyed',
                       at(recovery_path))


# Raw values of the Swift enums a segment decodes; a test reads them from the Swift source.
LIVE_AUDIO_SOURCES = {'microphone', 'system'}                 # LiveAudioSource
TIMING_GRANULARITIES = {'word', 'run'}                        # TranscriptTimingGranularity


def decodes(value, shape):
    """Whether `value` decodes as the Swift type `shape` describes, the way JSONDecoder does for
    the synthesized Codable types TranscriptSegment uses. Unknown keys are ignored, as in Swift."""
    kind = shape[0]
    if kind == 'optional':
        return value is None or decodes(value, shape[1])
    if kind == 'string':
        return isinstance(value, str)
    if kind == 'bool':
        return isinstance(value, bool)
    if kind == 'int':
        return isinstance(value, int) and not isinstance(value, bool) and -2**63 <= value < 2**63
    if kind == 'double':
        return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)
    if kind == 'uuid':
        return isinstance(value, str) and UUID_NAME.match(value) is not None
    if kind == 'enum':
        return value in shape[1]
    if kind == 'array':
        return isinstance(value, list) and all(decodes(item, shape[1]) for item in value)
    if kind == 'object':
        return isinstance(value, dict) and all(
            decodes(value.get(name), field) if name in value or field[0] != 'optional' else True
            for name, field in shape[1].items()) and all(
            name in value for name, field in shape[1].items() if field[0] != 'optional')
    raise ValueError(kind)


TEXT_RANGE = ('object', {'location': ('int',), 'length': ('int',)})
# TranscriptSegment's own decoder uses decodeIfPresent for every field, so each is optional here;
# the identity, speaker, text and time rules shared with transcript_jsonl.py require the core fields.
SEGMENT = ('object', {
    'id': ('optional', ('uuid',)), 'start': ('optional', ('double',)), 'end': ('optional', ('double',)),
    'speaker': ('optional', ('string',)), 'text': ('optional', ('string',)),
    'speakerID': ('optional', ('uuid',)), 'source': ('optional', ('enum', LIVE_AUDIO_SOURCES)),
    'session': ('optional', ('uuid',)), 'sourcePlaceholder': ('optional', ('bool',)),
    'personID': ('optional', ('uuid',)), 'associationUncertain': ('optional', ('bool',)),
    'analysisTrackID': ('optional', ('string',)),
    'timing': ('optional', ('object', {                                  # TranscriptTextTiming
        'text': ('string',),
        'spans': ('array', ('object', {                                   # TranscriptTimedSpan
            'range': TEXT_RANGE, 'start': ('double',), 'end': ('double',),
            'granularity': ('enum', TIMING_GRANULARITIES)}))})),
    'sourceSpans': ('optional', ('array', ('object', {                   # TranscriptSourceSpan
        'rowID': ('uuid',), 'range': TEXT_RANGE, 'text': ('string',),
        'separatorBefore': ('optional', ('string',))}))),
})


def checked_segments(rows):
    """Segments the app can read: shared transcript_jsonl.py rules plus the Swift decoder shape."""
    rows_from_json(dump_json(rows))
    for row in rows:
        if not decodes(row, SEGMENT):
            raise MigrationError('a transcript segment does not decode in the app')
    return rows


def jsonl_rows(payload):
    """Rows of a transcript.jsonl, checked against TranscriptStorage.readRows: every line ending in
    a newline, and a final line without one, decodes as a segment. A blank line fails in the app,
    so it fails here."""
    lines = payload.split(b'\n')
    if lines[-1] == b'':
        lines.pop()
    return checked_segments([json.loads(line) for line in lines])


def plan_transcript(folder, names, content, result, at):
    """Returns the canonical transcript rows. Earlier transcript files move to .archive/ only when
    a verified transcript.jsonl holds the transcript; a saved array without one is converted first,
    following transcript_jsonl.py. Anything else is refused for review."""
    legacy = [name for name in names if MEETING_ARCHIVE.match(name)]
    has_jsonl, has_checkpoint = 'transcript.jsonl' in names, 'transcript-checkpoint.json' in names
    rows = []
    try:
        if has_jsonl:
            rows = jsonl_rows(result.read(at('transcript.jsonl')))
            # An empty transcript.jsonl holds nothing the earlier files might have.
            if not rows and 'transcript.json' in names and rows_from_json(result.read(at('transcript.json'))):
                raise MigrationError('transcript.jsonl is empty but the saved array has segments')
            if not rows and not live_is_empty(folder):
                raise MigrationError('transcript.jsonl is empty and live transcript data is unresolved')
        elif 'transcript.json' in names:
            if has_checkpoint:
                raise MigrationError('a saved array and a transcript checkpoint exist without transcript.jsonl')
            rows = checked_segments(rows_from_json(result.read(at('transcript.json'))))
            if not rows and not live_is_empty(folder):
                raise MigrationError('an empty saved array has unresolved live transcript data')
            result.create(at('transcript.jsonl'), b''.join(dump_json(row) + b'\n' for row in rows),
                          'transcripts converted to JSONL')
        else:
            if (content or {}).get('transcript'):
                raise MigrationError('content.json holds a transcript and there is no transcript.jsonl')
            if any(name.startswith('live-transcript') for name in legacy) and not live_is_empty(folder):
                raise MigrationError('live transcript data has no saved transcript.jsonl')
    except (MigrationError, TranscriptError, json.JSONDecodeError, OSError, AttributeError) as error:
        result.refuse(at('').rstrip('/'), str(error))
        return rows
    for name in legacy:
        result.archive(at(name))
    return rows


def existing(folder, legacy, current, result, at):
    """The relative path that holds a history file now, planning its move from the root."""
    if (folder / legacy).exists():
        result.move(at(legacy), at(current), 'history and state files')
        return legacy
    return current if (folder / current).exists() else None


def existing_summary_key(folder, identity):
    """A record already in a provider folder names its key by location."""
    for path in sorted(folder.glob(f'providers/*/summaries/{identity}.json')):
        if KEY.match(path.parent.parent.name):
            return path.parent.parent.name
    return None


def plan_meeting_providers(folder, at, result, keys):
    providers = folder / 'providers'
    for name in sorted(os.listdir(providers)):
        path = providers / name
        if name == '.DS_Store':
            continue
        if name.upper() == RETIRED_VOICE_SEARCH_PROVIDER:
            result.archive(at(f'providers/{name}'), 'archived retired voice search data')
        elif not KEY.match(name):
            result.archive(at(f'providers/{name}'))
        elif path.is_dir():
            for child in sorted(os.listdir(path)):
                # The former search layout put model-space folders directly in providers/local-search/.
                if name == 'local-search' and HEX64.match(child) and (path / child).is_dir():
                    for file in sorted(os.listdir(path / child)):
                        source = at(f'providers/{name}/{child}/{file}')
                        if file == 'embeddings.packed':
                            result.move(source, at(f'providers/{keys.local_search}/search/{child}/{file}'),
                                        'search embeddings')
                        else:
                            result.archive(source)


def check_destinations(root, result):
    """Refuses plans that would leave the library, overwrite anything or move one item twice."""
    paths = [path for move in result.moves for path in move] + list(result.rewrites)
    if bad := [path for path in paths if not contained(path)]:
        raise MigrationError(f'A planned path leaves the library: {bad[0]!r}')
    sources, destinations = set(), set()
    for source, destination in result.moves:
        if source in sources or destination in destinations:
            raise MigrationError(f'Two moves share a path: {source} -> {destination}')
        sources.add(source)
        destinations.add(destination)
    for source, destination in result.moves:
        if lexists(root / destination):
            raise MigrationError(f'Destination already exists: {destination}. Review both copies before migration.')
        # A destination inside a file that stays would be an unreachable path.
        parent = Path(destination).parent
        while parent != Path('.'):
            if (root / parent).exists() and not (root / parent).is_dir():
                raise MigrationError(f'Destination folder is a file: {parent}')
            parent = parent.parent


def inventory(root):
    result = {}
    for directory, folders, files in os.walk(root):
        folders.sort()
        for name in sorted(files):
            path = Path(directory) / name
            if path.is_symlink():
                raise MigrationError('Library symlinks require manual review before backup.')
            relative = path.relative_to(root).as_posix()
            if relative not in (MANIFEST, MANIFEST_TEMPORARY):
                result[relative] = file_hash(path)
        for name in folders:
            if os.path.islink(os.path.join(directory, name)):
                raise MigrationError('Library symlinks require manual review before backup.')
    return result


def expected_inventory(before, moves, rewrites):
    """The library after the plan, derived from the backup inventory. A rewrite replaces only a file
    the backup holds with the bytes planning read; a new file replaces nothing."""
    moved = {}
    for path, digest in before.items():
        target = path
        for source, destination in moves:
            if path == source or path.startswith(source + '/'):
                target = destination + path[len(source):]
                break
        moved[target] = digest
    for path, (payload, first) in rewrites.items():
        if moved.get(path) != first:
            raise MigrationError(f'The backup does not hold the planned original of {path}.')
        moved[path] = sha256(payload)
    return moved


def authoritative(entries):
    return {path: digest for path, digest in entries.items() if not path.startswith(DISPOSABLE)}


def require_stopped():
    processes = subprocess.check_output(['ps', '-axo', 'comm='], text=True)
    if any(Path(line.strip()).name == 'GdayMeetings' for line in processes.splitlines()):
        raise MigrationError('Quit all Gday Meetings app copies before applying migration.')


def require_no_transaction(root):
    if lexists(root / '.document-transaction'):
        raise MigrationError('An interrupted document save remains in .document-transaction. '
                             'Open the app once to recover it, quit, then run the migration again.')


def temporary_for(path, payload):
    """The run's own temporary file for one rewrite, named from its target and bytes."""
    return path.with_name(f'.{path.name}.storage-v2-{sha256(payload)[:16]}.tmp')


def publish(path, payload, temporary=None):
    """Replaces `path` atomically through a temporary file this run names and creates exclusively."""
    temporary = temporary or temporary_for(path, payload)
    mode = stat.S_IMODE(path.stat().st_mode) if path.exists() else 0o600
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(payload)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(temporary, mode)
        os.replace(temporary, path)
    finally:
        if lexists(temporary):
            os.unlink(temporary)


def make_parents(root, relative):
    """Creates missing parent folders privately, refusing anything that is not a plain folder."""
    path = root
    for part in Path(relative).parts[:-1]:
        path = path / part
        if not lexists(path):
            os.mkdir(path, 0o700)
        elif path.is_symlink() or not path.is_dir():
            raise MigrationError(f'Destination folder is not a plain folder: {path.relative_to(root)}')


def prune(root, moves):
    """Removes legacy folders emptied by the moves; anything left inside stays."""
    folders = set()
    for source, _ in moves:
        parent = Path(source).parent
        while parent != Path('.'):
            folders.add(parent)
            parent = parent.parent
    for folder in sorted(folders, key=lambda p: len(p.parts), reverse=True):
        path = root / folder
        if path.is_dir() and not path.is_symlink() and not any(path.iterdir()):
            if folder.name in ('meetings', 'providers', 'history') or folder.parent.name == 'meetings':
                continue
            os.rmdir(path)


def check_loads(root):
    """Checks that the migrated library reads the way the app reads it."""
    problems = []
    settings = load_json(root / 'settings.json') if (root / 'settings.json').exists() else {}
    keys = [p.get('key') for p in settings.get('serviceProviders') or []]
    if any(not isinstance(k, str) or not KEY.match(k) or k in BUILT_IN for k in keys) or len(set(keys)) != len(keys):
        problems.append('settings.json provider keys are missing, invalid or repeated')
    if any(not isinstance(k, str) or not KEY.match(k) for k in settings.get('retiredProviderKeys') or []):
        problems.append('settings.json retired provider keys are invalid')
    if modes := permission_problems(root):
        problems.append(f'{len(modes)} history or provider items are not private, such as {modes[0]}')
    for name in INDEX_RENAMES:
        if lexists(root / name):
            problems.append(f'{name} remains at the library root')
    if term_tables(root / '.index' / 'index.db'):
        problems.append('the keyword index remains in .index/index.db')
    meetings = root / 'meetings'
    for folder in sorted(meetings.iterdir()) if meetings.is_dir() else []:
        if not folder.is_dir():
            continue
        relative = folder.relative_to(root).as_posix()
        for name in os.listdir(folder):
            if re.match(r'^(summary-generation|transcription-source|speaker-labels|diarization-projection)-', name) \
                    or name in MEETING_RENAMES or name == 'voice-analysis':
                problems.append(f'{relative}/{name} remains in the former layout')
        content = load_json(folder / 'content.json') if (folder / 'content.json').exists() else {}
        for field in ('transcriptSource', 'speakerLabelSource', 'transcriptionAttempt'):
            value = content.get(field)
            if isinstance(value, dict) and not KEY.match(str(value.get('providerKey', ''))):
                problems.append(f'{relative}/content.json {field} has no provider key')
        history = folder / 'history' / 'summary-history.json'
        for entry in (load_json(history).get('entries') or []) if history.exists() else []:
            key, identity = entry.get('providerKey'), str(entry.get('id', '')).upper()
            path = folder / (f'providers/{key}/summaries/{identity}.json' if key else f'history/summaries/{identity}.json')
            if path.exists():
                record = load_json(path)
                if str(record.get('id', '')).upper() != identity or record.get('providerKey') != key:
                    problems.append(f'{relative}: summary record {identity} does not match its entry')
            elif entry.get('prepared') is not False or entry.get('completedAt'):
                problems.append(f'{relative}: summary record {identity} is missing')
        revisions = folder / 'history' / 'transcript-revisions.json'
        for revision in (load_json(revisions).get('revisions') or []) if revisions.exists() else []:
            for field in ('source', 'speakerLabelSource'):
                value = revision.get(field)
                if isinstance(value, dict) and not KEY.match(str(value.get('providerKey', ''))):
                    problems.append(f'{relative}: a saved transcript {field} has no provider key')
        for path in folder.glob('providers/*/transcriptions/*.json'):
            source = load_json(path).get('source') or {}
            if source.get('providerKey') != path.parent.parent.name:
                problems.append(f'{relative}: transcription record {path.stem} is in another provider folder')
    return problems


def owned_trees(root):
    """History and provider folders hold private records: folders 0700, files 0600."""
    yield root / 'history'
    yield root / 'providers'
    meetings = root / 'meetings'
    for folder in sorted(meetings.iterdir()) if meetings.is_dir() else []:
        yield folder / 'history'
        yield folder / 'providers'


def owned_entries(root):
    for tree in owned_trees(root):
        if not tree.is_dir() or tree.is_symlink():
            continue
        yield tree, True
        for directory, folders, files in os.walk(tree):
            for name in folders:
                yield Path(directory) / name, True
            for name in files:
                yield Path(directory) / name, False


def normalize_permissions(root):
    for path, is_folder in owned_entries(root):
        os.chmod(path, 0o700 if is_folder else 0o600, follow_symlinks=False)


def permission_problems(root):
    return [path.relative_to(root).as_posix() for path, is_folder in owned_entries(root)
            if stat.S_IMODE(path.lstat().st_mode) != (0o700 if is_folder else 0o600)]


def write_manifest(root, manifest):
    make_parents(root, MANIFEST)
    temporary = root / MANIFEST_TEMPORARY
    if lexists(temporary):
        os.unlink(temporary)  # left by a run stopped while writing the record; the name is the run's own
    publish(root / MANIFEST, json.dumps(manifest, ensure_ascii=False, separators=(',', ':')).encode('utf-8'),
            temporary)


def read_manifest(root):
    if not (root / MANIFEST).exists():
        return None
    manifest = load_json(root / MANIFEST)
    if manifest.get('version') != 2:
        raise MigrationError(f'{MANIFEST} has an unknown version.')
    return manifest


def manifest_for(result, backup, before):
    rewrites = {path: value for path, value in result.rewrites.items()}
    return {
        'version': 2, 'state': 'applying', 'index': 'pending' if result.drop_terms else 'done',
        'backup': str(backup),
        # The backup inventory anchors every later check, including after an interruption.
        'before': before,
        'expected': expected_inventory(before, result.moves, rewrites),
        'moves': [list(move) for move in result.moves],
        'rewrites': [[path, first, sha256(payload), payload.decode('utf-8')]
                     for path, (payload, first) in rewrites.items()],
    }


def recorded_plan(manifest):
    moves = [tuple(move) for move in manifest['moves']]
    rewrites = {path: ((payload or '').encode('utf-8'), first) for path, first, _, payload in manifest['rewrites']}
    paths = [p for move in moves for p in move] + list(rewrites) + list(manifest['expected'])
    if bad := [p for p in paths if not contained(p)]:
        raise MigrationError(f'The recorded plan leaves the library: {bad[0]!r}')
    return moves, rewrites


def verify_authoritative(root, manifest):
    """Rechecks links and every content, history and provider file against the recorded plan."""
    refuse_links(root)
    if authoritative(inventory(root)) != authoritative(manifest['expected']):
        raise MigrationError('The library does not match the recorded plan. Keep the app closed and restore '
                             'from the backup.')


def apply_changes(root, manifest):
    """Moves and rewrites. Each step checks what it finds, so a resumed run skips finished steps
    and stops on anything unexpected."""
    moves, rewrites = recorded_plan(manifest)
    before = manifest['before']
    for source, destination in moves:
        has_source, has_destination = lexists(root / source), lexists(root / destination)
        if has_source and not has_destination:
            make_parents(root, destination)
            os.rename(root / source, root / destination)
            checkpoint('move')
        elif has_source or not has_destination:
            raise MigrationError(f'{source} -> {destination} found an unexpected state. '
                                 'Keep the app closed and restore from the backup.')
    checkpoint('moves')
    for path, (payload, first) in rewrites.items():
        target = root / path
        found = file_hash(target) if lexists(target) else None
        if found == sha256(payload):
            continue
        if found != first:
            raise MigrationError(f'{path} changed after planning. Keep the app closed and restore from the backup.')
        make_parents(root, path)
        temporary = temporary_for(target, payload)
        if lexists(temporary):
            # Only this run creates that exact name; a file the backup holds is never removed.
            if temporary.relative_to(root).as_posix() in before:
                raise MigrationError(f'{temporary.relative_to(root)} existed before the migration.')
            os.unlink(temporary)
        publish(target, payload, temporary)
        checkpoint('rewrite')
    checkpoint('rewrites')
    prune(root, moves)
    normalize_permissions(root)
    if inventory(root) != manifest['expected']:
        raise MigrationError('Moved bytes do not match the plan. Keep the app closed and restore from the backup.')
    # The applied payloads are verified; the record keeps their hashes, not their bytes.
    manifest['state'] = 'verified'
    manifest['rewrites'] = [[path, first, after, None] for path, first, after, _ in manifest['rewrites']]
    write_manifest(root, manifest)
    checkpoint('verified')


def set_index_phase(root, manifest, phase):
    manifest['index'] = phase
    write_manifest(root, manifest)
    checkpoint(f'index-{phase}')


def run_index_phases(root, manifest):
    """Removes the keyword index in recorded phases: drop the tables, then VACUUM, checkpoint and
    check integrity. An index that can't be read or fixed moves to .archive/.index/ with its WAL
    and shared-memory files. Each phase is safe to repeat after an interruption."""
    database = root / '.index' / 'index.db'
    for path in (root / '.index', database):
        if os.path.islink(path):
            raise MigrationError(f'{path.relative_to(root)} is a link. Restore from the backup.')
    while manifest['index'] != 'done':
        phase = manifest['index']
        if phase == 'pending':
            tables = term_tables(database) if database.exists() else []
            if not database.exists():
                set_index_phase(root, manifest, 'done')
            elif tables is None:
                set_index_phase(root, manifest, 'archiving')
            else:
                # Tables already gone means a run stopped after the drop committed; compact anyway.
                require_stopped()
                try:
                    if tables:
                        drop_term_tables(database)
                        checkpoint('index-drop-committed')
                    set_index_phase(root, manifest, 'dropped')
                except sqlite3.Error:
                    set_index_phase(root, manifest, 'archiving')
        elif phase == 'dropped':
            require_stopped()
            try:
                compact_index(database)
                set_index_phase(root, manifest, 'done')
            except (sqlite3.Error, MigrationError):
                set_index_phase(root, manifest, 'archiving')
        elif phase == 'archiving':
            # WAL and shared memory first, so the database never stays behind without them.
            for name in ('index.db-wal', 'index.db-shm', 'index.db'):
                source, destination = root / '.index' / name, root / '.archive' / '.index' / name
                if lexists(source):
                    if lexists(destination):
                        raise MigrationError(f'.archive/.index/{name} already exists. Review both copies.')
                    make_parents(root, f'.archive/.index/{name}')
                    os.rename(source, destination)
                    checkpoint('index-archive-file')
            print('The index could not be read, so it moved to .archive/.index/. The app rebuilds it.')
            set_index_phase(root, manifest, 'done')
        else:
            raise MigrationError(f'{MANIFEST} has an unknown index phase.')


def finish(root, manifest):
    run_index_phases(root, manifest)
    problems = check_loads(root)
    if problems:
        raise MigrationError('The migrated library does not load: ' + '; '.join(problems[:10]))
    manifest['state'] = 'complete'
    write_manifest(root, manifest)


def verify_sources(before, result):
    """Planning read these bytes; the run applies only if the library still holds them."""
    changed = [path for path, digest in result.sources.items() if before.get(path) != digest]
    if changed:
        raise MigrationError(f'{changed[0]} changed after planning. No files changed; run the migration again.')


def migrate(root, backup, result):
    root, backup = root.resolve(strict=True), backup.resolve()
    if lexists(backup) or backup == root or root in backup.parents or backup in root.parents:
        raise MigrationError('Backup must be a new folder outside the library.')
    if result.refused:
        raise MigrationError(f'{len(result.refused)} meetings need review before migration. No files changed.')
    require_stopped()
    require_no_transaction(root)
    before = inventory(root)
    verify_sources(before, result)
    backup.parent.mkdir(parents=True, exist_ok=True)
    # APFS clones make the full backup fast and space-efficient; bytes are verified below.
    subprocess.run(['cp', '-c', '-R', '-p', str(root), str(backup)], check=True)
    checkpoint('backup')
    if inventory(backup) != before or inventory(root) != before:
        raise MigrationError('Library changed during backup or backup verification failed. No files moved.')
    require_stopped()
    require_no_transaction(root)
    check_destinations(root, result)
    manifest = manifest_for(result, backup, before)
    write_manifest(root, manifest)
    checkpoint('manifest')
    apply_changes(root, manifest)
    finish(root, manifest)


def resume(root, manifest):
    """Finishes an interrupted run from its recorded plan. The backup must still match the
    inventory recorded when it was taken, and the library is rechecked before each later phase."""
    backup = Path(manifest['backup'])
    if not backup.is_dir():
        raise MigrationError(f'The backup of the interrupted run is missing: {backup}')
    require_stopped()
    require_no_transaction(root)
    recorded_plan(manifest)
    refuse_links(root)
    if inventory(backup) != manifest['before']:
        raise MigrationError('The backup no longer matches the inventory recorded when it was taken.')
    if manifest['state'] == 'applying':
        apply_changes(root, manifest)
    else:
        verify_authoritative(root, manifest)
    finish(root, manifest)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('library', type=Path)
    parser.add_argument('--apply', action='store_true')
    parser.add_argument('--backup', type=Path, help='New folder outside the library, required with --apply')
    args = parser.parse_args()
    root = args.library.resolve(strict=True)
    if not (root / 'meetings').is_dir():
        parser.error('Expected a library containing meetings/.')
    try:
        manifest = read_manifest(root)
        if manifest and manifest['state'] != 'complete':
            if not args.apply:
                print(f'An interrupted migration is recorded in {MANIFEST}. Run again with --apply to finish it.')
                return
            resume(root, manifest)
            print(f'Finished the interrupted migration and verified it. Full backup: {manifest["backup"]}')
            return
        result = plan(root)
        if lexists(root / '.document-transaction'):
            print('An interrupted document save remains in .document-transaction; apply will refuse until it is recovered.')
        if result.empty:
            print('The library already uses the v2 layout. No files changed.')
            return
        print(result.summary())
        if not args.apply:
            print('Dry run only. No files changed.')
            return
        if not args.backup:
            parser.error('--apply requires --backup.')
        migrate(root, args.backup, result)
        print(f'Migrated and verified. Full backup: {args.backup.resolve()}')
    except MigrationError as error:
        parser.exit(1, f'Migration stopped: {error}\n')


if __name__ == '__main__':
    main()
