#!/usr/bin/env python3
"""Split service providers into connections and providers in a stopped library.
Dry run unless --apply is supplied. Run after settings_quick_search.py.

Changes, each applied only when needed so a repeated run changes nothing:

- settings.json: `serviceProviders` becomes `connections` (where requests go) and
  `providers` (how each feature is done), with the shape in
  docs/design/2026-12-06-providers-and-smart-search.md. OpenAI-compatible and Filedrop
  providers become connections. RunPod and website providers keep their ID and get a new
  connection. A library has one Summarization provider, which can switch connection and model:
  it takes the ID, Summary Prompt and connection of the default OpenAI-compatible provider (or
  the first one), and that connection gets a new ID. Other OpenAI-compatible providers stay as
  connections only. This Mac becomes a provider record, a Smart Search provider is added, and
  defaults move to `defaultProviders`.
- Provider keys follow the kind: `this-mac`, `quick-search`, `summarization`, and for RunPod,
  which a library can hold more than once, `runpod-transcription-<hex>` with hex digits from the
  provider ID (ProviderKey.make).
- Keychain items whose owner ID changes are listed in `pendingCredentialMoves`. API keys
  never pass through this script; the app moves each item on its next launch.
- meetings/*/providers/<old key>/ moves to providers/<new key>/ for each changed key, and
  `providerKey` in every JSON file of the meeting follows. The folders of every former
  OpenAI-compatible provider merge into providers/summarization/: a record found in two of
  them is kept once when both copies end up identical, and the migration stops when they
  differ. Library-wide providers/<key>/ folders move the same way, except those of
  OpenAI-compatible and Filedrop providers, which held connection data such as model lists and
  move to .archive/providers/<key>/.
- `providerID` values naming another former OpenAI-compatible provider, in tasks.jsonl and in
  finished summary records, name the Summarization provider instead. Unfinished summary tasks for
  such a provider, and the requests prepared for them, stop the migration: they were prepared for
  its connection and must not run on another one. A cancelled or discarded prepared request keeps
  its provider ID, so it can never be sent to another connection.

Apply copies every file it will change into a new backup folder and verifies the copies
before changing anything.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import uuid

SETTINGS = 'settings.json'
ARCHIVE = '.archive'
THIS_MAC_ID = '5987605A-1329-46E3-906D-2EC2D08B4D16'
THIS_MAC_CAPABILITIES = ['liveTranscription', 'transcription']
TEXT_SEARCH_ID = '838E72BD-5E66-4A76-956B-A90A979DEAB2'  # TextSearchProvider.id; built in, not stored
CAPABILITIES = {'transcription', 'liveTranscription', 'diarization', 'summarization', 'search', 'playback'}
# Kinds that become connections, and the connection kind of each worker provider.
CONNECTION_KINDS = {'openAICompatible', 'filedrop'}
WORKER_KINDS = {'runpod', 'gdayWebsite'}
CONNECTION_TITLES = {'openAICompatible': 'OpenAI-Compatible LLM', 'runpod': 'RunPod',
                     'gdayWebsite': 'Gday Meetings Website', 'filedrop': 'Filedrop'}
KEY_BASES = {'appleSpeech': 'this-mac', 'speakerLabeling': 'speaker-diarization', 'quickSearch': 'quick-search',
             'smartSearch': 'smart-search', 'summarization': 'summarization', 'runpod': 'runpod-transcription',
             'gdayWebsite': 'gday-meetings-website'}
INSTANCE_KINDS = {'runpod'}  # Kinds a library can hold more than once.
RESERVED_KEYS = {'text-search'}
# Old fields whose values move elsewhere; anything else at the top level is copied unchanged.
OLD_FIELDS = {'serviceProviders', 'liveTranscriptionProviderID', 'transcriptionProviderID',
              'speakerDiarizationProviderID', 'summaryProviderID', 'searchProviderID', 'thisMacCapabilities',
              'thisMacFavorAccuracy', 'thisMacCapabilityVersion', 'searchDefaultsVersion',
              'initializedProviderCapabilities', 'autoDiarize'}
# Behavior switches and their names in explicitlyDisabledFeatures (GeneralSettingsPolicy.featureNames).
FEATURE_NAMES = {'showLiveTranscript': 'liveTranscription', 'recognizeSpeakers': 'recordedAssociation',
                 'autoTranscribe': 'recordedTranscription', 'autoSummarize': 'summary', 'autoExtractTodos': 'todos'}
BEHAVIOR_DEFAULTS = {'showLiveTranscript': True, 'recognizeSpeakers': False, 'autoTranscribe': False,
                     'autoSummarize': False, 'autoExtractTodos': True}
KEY_PATTERN = re.compile(r'^[a-z0-9]+(-[a-z0-9]+)*$')


class MigrationError(ValueError):
    pass


def sha256(payload):
    return hashlib.sha256(payload).hexdigest()


def keychain_account(owner_id, kind, endpoint):
    """ProviderCredentialPersistence.account(id:kind:endpoint:)."""
    return f'provider-{owner_id}-{sha256((kind + chr(10) + endpoint).encode())}'


def make_key(kind, provider_id, taken):
    """ProviderKey.make: the kind key for single-instance kinds while free; otherwise the kind key
    and 6 hex digits of the ID, extended by 2 digits while taken."""
    base = KEY_BASES[kind]
    taken = set(taken) | RESERVED_KEYS
    if kind not in INSTANCE_KINDS and base not in taken:
        return base
    digits = provider_id.replace('-', '').lower()
    length = 6
    while length < len(digits) and f'{base}-{digits[:length]}' in taken:
        length += 2
    return f'{base}-{digits[:length]}'


def new_id():
    return str(uuid.uuid4()).upper()


def tree_hashes(path):
    """Hashes of every file below `path`, keyed by relative path. Refuses symlinks."""
    if path.is_symlink():
        raise MigrationError(f'{path.name} is a symlink. Review it before migrating.')
    if path.is_file():
        return {'': sha256(path.read_bytes())}
    result = {}
    for directory, folders, files in os.walk(path):
        for name in folders + files:
            if os.path.islink(os.path.join(directory, name)):
                raise MigrationError(f'{os.path.join(directory, name)} is a symlink. Review it before migrating.')
        for name in files:
            file = Path(directory) / name
            result[file.relative_to(path).as_posix()] = sha256(file.read_bytes())
    return result


def load_json(path):
    try:
        return json.loads(path.read_bytes())
    except (OSError, json.JSONDecodeError) as error:
        raise MigrationError(f'{path.name} is not readable JSON: {error}') from error


def dump_json(value):
    return json.dumps(value, ensure_ascii=False, separators=(',', ':'), allow_nan=False).encode('utf-8')


def capabilities(values):
    return sorted(set(values or []) & CAPABILITIES)


class SettingsMigration:
    """The old settings mapped to the new shape. `key_moves` maps an old provider key to the
    key whose folders take over its records; `id_moves` maps a removed provider ID to the
    provider that takes over its queued work."""

    def __init__(self, old):
        self.old = old
        self.changes = []
        self.connections = []
        self.providers = []
        self.credential_moves = []
        self.key_moves = {}
        self.id_moves = {}
        self.archived_keys = []

    def taken(self):
        return {p['key'] for p in self.providers} | set(self.retired) | RESERVED_KEYS

    def add(self, kind, **fields):
        provider_id = fields.pop('id', None) or new_id()
        provider = {'id': provider_id, 'key': make_key(kind, provider_id, self.taken()), 'kind': kind, 'name': fields.pop('name'), 'isEnabled': fields.pop('isEnabled', True),
                    'capabilities': fields.pop('capabilities')}
        if 'connection' in fields:
            provider['connection'] = fields.pop('connection')
        provider['settings'] = fields.pop('settings', {})
        assert not fields, fields
        self.providers.append(provider)
        return provider

    def connection_name(self, kind, preferred=None):
        names = {c['name'] for c in self.connections}
        base = preferred or CONNECTION_TITLES[kind]
        return unique_key_name(base, names)

    def run(self):
        old = self.old
        providers = old['serviceProviders']
        self.retired = list(old.get('retiredProviderKeys', []))
        by_id = {p['id']: p for p in providers}
        summary_id = old.get('summaryProviderID')
        default_llm = by_id.get(summary_id) if by_id.get(summary_id, {}).get('kind') == 'openAICompatible' else None
        explicit_initialized = 'initializedProviderCapabilities' in old
        initialized = set(capabilities(old.get('initializedProviderCapabilities')))
        defaults = {'liveTranscription': old.get('liveTranscriptionProviderID'),
                    'transcription': old.get('transcriptionProviderID'),
                    'diarization': old.get('speakerDiarizationProviderID'),
                    'summarization': None, 'search': old.get('searchProviderID')}

        # This Mac comes first, as in a new library.
        this_mac_capabilities = set(old.get('thisMacCapabilities', THIS_MAC_CAPABILITIES))
        if old.get('thisMacCapabilityVersion', 1) < 2:
            this_mac_capabilities.add('transcription')
        self.add('appleSpeech', id=THIS_MAC_ID, name='This Mac', capabilities=capabilities(this_mac_capabilities),
                 settings={'favorAccuracy': bool(old.get('thisMacFavorAccuracy', False))})

        connection_ids = {}
        for provider in providers:
            kind = provider['kind']
            if kind in CONNECTION_KINDS:
                connection = {'id': provider['id'], 'kind': kind, 'name': self.connection_name(kind, provider['name']),
                              'isEnabled': provider['isEnabled'], 'endpoint': provider['endpoint']}
                if kind == 'openAICompatible':
                    connection['model'] = provider.get('model', '')
                    override = provider.get('summaryImageOverride')
                    if override:
                        connection['modelFacts'] = [{'endpoint': override['endpoint'], 'model': override['model'],
                                                     'supportsImages': override['supported']}]
                self.connections.append(connection)
                connection_ids[provider['id']] = connection
                self.archived_keys.append(provider['key'])
                self.changes.append(f'"{provider["name"]}" becomes {article(CONNECTION_TITLES[kind])} connection')
            elif kind in WORKER_KINDS:
                connection = {'id': new_id(), 'kind': kind, 'name': self.connection_name(kind),
                              'isEnabled': provider['isEnabled'], 'endpoint': provider['endpoint']}
                self.connections.append(connection)
                connection_ids[provider['id']] = connection
                self.credential_moves.append({
                    'from': keychain_account(provider['id'], kind, provider['endpoint']),
                    'to': keychain_account(connection['id'], kind, provider['endpoint'])})
                settings = {'voiceMatching': provider['voiceMatching']} if kind == 'runpod' and provider.get(
                    'voiceMatching') else {}
                self.keep(provider, connection={'connectionID': connection['id']}, settings=settings)
                self.changes.append(
                    f'"{provider["name"]}" keeps its provider and gets {article(CONNECTION_TITLES[kind])} connection')
            elif kind == 'speakerLabeling':
                settings = {'model': provider.get('model') or 'community1'}
                if provider.get('voiceMatching'):
                    settings['voiceMatching'] = provider['voiceMatching']
                self.keep(provider, settings=settings)
            elif kind == 'quickSearch':
                configuration = provider.get('quickSearch') or {}
                self.keep(provider, settings={
                    k: configuration[k] for k in ('semanticModel', 'speakerMatchBoost') if k in configuration})
            elif kind == 'localSearch':
                raise MigrationError('settings.json still has a Local Search provider. Run settings_quick_search.py first.')
            else:
                raise MigrationError(f'settings.json has a provider of unknown kind {kind}. Review settings.json.')
        for provider in providers:
            if provider['kind'] == 'runpod' and provider.get('uploadProviderID'):
                upload = connection_ids.get(provider['uploadProviderID'])
                if upload and upload['kind'] == 'filedrop':
                    connection_ids[provider['id']]['uploadConnectionID'] = upload['id']

        # One Summarization provider takes the default OpenAI-compatible provider's ID, so queued
        # summaries, prepared requests and summary records still name it. Its connection gets a
        # new ID, and the Keychain item follows. Other OpenAI-compatible providers stay connections
        # with their IDs and Keychain items; their queued work and records follow the provider.
        llms = [p for p in providers if p['kind'] == 'openAICompatible']
        llms.sort(key=lambda p: p is not default_llm)
        if llms:
            llm = llms[0]
            connection = connection_ids[llm['id']]
            old_connection_id = connection['id']
            connection['id'] = new_id()
            self.credential_moves.append({
                'from': keychain_account(old_connection_id, 'openAICompatible', connection['endpoint']),
                'to': keychain_account(connection['id'], 'openAICompatible', connection['endpoint'])})
            provider = self.add(
                'summarization', id=llm['id'], name='Summarization',
                isEnabled='summarization' in llm['enabledCapabilities'], capabilities=['summarization'],
                connection={'connectionID': connection['id']},
                settings={'prompt': llm['summarizationPrompt']} if llm.get('summarizationPrompt') else {})
            self.changes.append(f'Summarization provider uses "{connection["name"]}"'
                                + (' with its Summary Prompt' if llm.get('summarizationPrompt') else ''))
            for other in llms:
                self.key_moves[other['key']] = provider['key']
                if other is llm:
                    continue
                self.id_moves[other['id']] = provider['id']
                prompt = other.get('summarizationPrompt')
                dropped = ' (its Summary Prompt is not kept)' if prompt and prompt != llm.get(
                    'summarizationPrompt') else ''
                self.changes.append(f'"{connection_ids[other["id"]]["name"]}" summaries move to the Summarization '
                                    f'provider{dropped}')
        if default_llm is not None:
            defaults['summarization'] = default_llm['id']
        if not llms:
            self.add('summarization', name='Summarization', capabilities=['summarization'],
                     connection={'connectionID': None})
            self.changes.append('Summarization provider added, using the OpenAI-compatible connection automatically')

        if not any(p['kind'] == 'quickSearch' for p in self.providers):
            self.add('quickSearch', name='Quick Search', capabilities=['search'])
            self.changes.append('Quick Search provider added')
        self.add('smartSearch', name='Smart Search', capabilities=['search'], connection={'connectionID': None})
        self.changes.append('Smart Search provider added, using the OpenAI-compatible connection automatically')

        # Behavior the earlier app inferred while reading older files, applied once here.
        power_adapter = old.get('autoDiarize', True)
        disabled = set(old.get('explicitlyDisabledFeatures', []))
        if 'explicitlyDisabledFeatures' not in old:
            for field, name in FEATURE_NAMES.items():
                if field in old and not old[field]:
                    disabled.add(name)
            if 'recognizeSpeakers' in old and not power_adapter:
                disabled.add('recordedLabeling')
        if not explicit_initialized:
            initialized |= {capability for capability, value in defaults.items() if value is not None}
            if summary_id is not None:
                initialized.add('summarization')
        if defaults['diarization'] is None and ('autoDiarize' not in old or 'diarization' not in initialized):
            local = next((p for p in self.providers if p['kind'] == 'speakerLabeling'), None)
            if local is None:
                local = self.add('speakerLabeling', name='Speaker Diarization', capabilities=['diarization'],
                                 settings={'model': 'community1'})
            defaults['diarization'] = local['id']
            initialized.add('diarization')
        # The earlier app chose the only enabled search provider while reading settings.
        searchable = [p for p in providers if p['kind'] == 'quickSearch' and p['isEnabled']
                      and 'search' in p.get('enabledCapabilities', [])]
        if len(searchable) == 1:
            defaults['search'] = searchable[0]['id']
        known = {p['id'] for p in self.providers} | {TEXT_SEARCH_ID}
        for capability, value in defaults.items():
            if value is not None and value not in known:
                # A default that names a removed provider would leave the capability without one.
                defaults[capability] = None

        # Keys of providers that became connections or moved stay retired, so a new provider
        # never takes a folder name that records still use.
        retired = (set(self.retired) | {p['key'] for p in providers}) - {p['key'] for p in self.providers}

        result = {
            'connections': self.connections,
            'providers': self.providers,
            'retiredProviderKeys': sorted(retired),
            'defaultProviders': {k: v for k, v in defaults.items() if v is not None},
            'isTextSearchEnabled': bool(old.get('isTextSearchEnabled', False)),
            'autoDiarizeOnPowerAdapter': bool(power_adapter),
            'autoDiarizeOnBattery': bool(old.get('autoDiarizeOnBattery', power_adapter)),
            'recognizeSpeakers': bool(old.get('recognizeSpeakers', False)),
            'initializedCapabilities': sorted(initialized),
            'explicitlyDisabledFeatures': sorted(disabled),
        }
        if self.credential_moves:
            result['pendingCredentialMoves'] = self.credential_moves
        for key, value in old.items():
            if key not in OLD_FIELDS and key not in result:
                result[key] = value
        return result

    def keep(self, provider, **fields):
        """Keeps a provider's ID, name and capabilities; its key follows the kind."""
        kept = {'id': provider['id'], 'key': make_key(provider['kind'], provider['id'], self.taken()),
                'kind': provider['kind'], 'name': provider['name'], 'isEnabled': provider['isEnabled'],
                'capabilities': capabilities(provider['enabledCapabilities'])}
        kept.update(fields)
        self.providers.append(kept)
        if kept['key'] != provider['key']:
            self.key_moves[provider['key']] = kept['key']
        return kept


def article(title):
    return f'{"an" if title[0] in "AEIOU" else "a"} {title}'


def unique_key_name(base, taken):
    if base not in taken:
        return base
    number = 2
    while f'{base} {number}' in taken:
        number += 1
    return f'{base} {number}'


def validate_old(settings):
    if not isinstance(settings, dict):
        raise MigrationError('settings.json must contain an object.')
    providers = settings.get('serviceProviders')
    if not isinstance(providers, list) or not all(isinstance(p, dict) for p in providers):
        raise MigrationError('serviceProviders in settings.json must be a list of objects.')
    for provider in providers:
        for field in ('id', 'key', 'kind', 'name', 'endpoint', 'isEnabled'):
            if field not in provider:
                raise MigrationError(f'A provider in settings.json has no {field}. Review settings.json.')
        if not KEY_PATTERN.match(provider['key']):
            raise MigrationError(f'Provider key {provider["key"]} is not valid. Review settings.json.')
    keys = [p['key'] for p in providers]
    ids = [p['id'] for p in providers]
    if len(set(keys)) != len(keys) or len(set(ids)) != len(ids):
        raise MigrationError('Two providers in settings.json share a key or ID. Review settings.json.')


def migrate_settings(settings):
    """Returns (new settings, change descriptions, key moves, ID moves, archived keys);
    unchanged settings return empty changes."""
    if isinstance(settings, dict) and 'connections' in settings and 'providers' in settings \
            and 'serviceProviders' not in settings:
        return settings, [], {}, {}, []
    validate_old(settings)
    migration = SettingsMigration(settings)
    result = migration.run()
    changes = migration.changes + ['defaults move to defaultProviders; This Mac becomes a provider record']
    if migration.credential_moves:
        changes.append(f'{len(migration.credential_moves)} Keychain items move on the next app launch')
    return result, changes, migration.key_moves, migration.id_moves, migration.archived_keys


class Plan:
    def __init__(self):
        self.settings = None  # (original bytes, new bytes, changes)
        self.moves = []  # (source, destination), folders or files
        self.rewrites = {}  # final relative path -> (current relative path, original bytes, new bytes)
        self.duplicates = {}  # relative path -> bytes; a merged record whose copy is already kept
        self.emptied = []  # folders left empty by file moves, removed after them

    @property
    def empty(self):
        return not (self.settings or self.moves or self.rewrites or self.duplicates)

    def touched(self):
        """Existing paths apply changes or removes; the backup holds exactly these."""
        paths = {source for source, _ in self.moves} | set(self.duplicates)
        paths |= {current for current, _, _ in self.rewrites.values()
                  if not any(Path(current).is_relative_to(source) for source, _ in self.moves)}
        if self.settings:
            paths.add(SETTINGS)
        return sorted(paths)

    def summary(self):
        lines = [f'settings.json: {change}' for change in (self.settings[2] if self.settings else [])]
        counts = {}
        for source, destination in self.moves:
            if source.startswith('meetings/'):
                label = f'{"/".join(Path(source).parts[2:])}/ → {"/".join(Path(destination).parts[2:])}/'
                counts[label] = counts.get(label, 0) + 1
            else:
                lines.append(f'{source}/ → {destination}/')
        lines += [f'{count} meetings: {label}' for label, count in counts.items()]
        if self.duplicates:
            lines.append(f'{len(self.duplicates)} merged records already kept once are removed')
        kinds = {}
        for path in self.rewrites:
            parts = Path(path).parts
            # Records under a provider folder count by record kind; other files by name.
            if parts[0] != 'meetings':
                label = path
            elif parts[2] == 'providers':
                label = re.sub(r'^providers/[^/]+', 'providers/<key>', '/'.join(parts[2:-1]) + '/')
            else:
                label = '/'.join(parts[2:])
            kinds[label] = kinds.get(label, 0) + 1
        for label, count in sorted(kinds.items()):
            lines.append(f'{count} × {label}: provider references follow the new provider')
        return '\n'.join(lines)


def lexists(path):
    return os.path.lexists(path)


def rewrite_references(payload, key_moves, id_moves):
    """Returns the JSON with every `providerKey` in `key_moves` and `providerID` in `id_moves`
    replaced, at any depth, or None when nothing changes."""
    if not (key_moves and b'providerKey' in payload or id_moves and b'providerID' in payload):
        return None
    value = json.loads(payload)
    changed = False

    def visit(item):
        nonlocal changed
        if isinstance(item, dict):
            if item.get('providerKey') in key_moves:
                item['providerKey'] = key_moves[item['providerKey']]
                changed = True
            provider_id = item.get('providerID')
            # A request prepared for another connection keeps its provider, so it never runs elsewhere.
            prepared = 'endpointFingerprint' in item and item.get('completedAt') is None
            if isinstance(provider_id, str) and provider_id.upper() in id_moves and not prepared:
                item['providerID'] = id_moves[provider_id.upper()]
                changed = True
            for child in item.values():
                visit(child)
        elif isinstance(item, list):
            for child in item:
                visit(child)

    visit(value)
    return dump_json(value) if changed else None


def plan_move(root, result, source, destination):
    """Adds a folder move; returns the folder that holds the files now."""
    if lexists(root / source):
        if lexists(root / destination):
            raise MigrationError(f'Both {source}/ and {destination}/ exist. Merge them by hand, then run again.')
        tree_hashes(root / source)
        result.moves.append((source, destination))
    return destination


def json_files(folder, root):
    """Every JSON file below a meeting folder. Refuses symlinks, which the app never writes."""
    for directory, folders, files in os.walk(folder):
        for name in folders + files:
            if os.path.islink(os.path.join(directory, name)):
                path = Path(directory, name).relative_to(root)
                raise MigrationError(f'{path} is a symlink. Review it before migrating.')
        for name in sorted(files):
            if name.endswith('.json'):
                yield Path(directory, name)


def rewrite(payload, path, key_moves, id_moves):
    try:
        return rewrite_references(payload, key_moves, id_moves)
    except json.JSONDecodeError as error:
        raise MigrationError(f'{path} is not readable JSON: {error}') from error


def plan_merge(root, result, sources, destination, key_moves, id_moves):
    """Merges provider folders into `destination`, file by file in a fixed order: records
    already there first, then each source in key order. A record found more than once is kept
    once when the copies end up identical after rewriting, and refused when they differ."""
    kept = {}  # path below destination -> (current relative path, final bytes)
    for folder in [destination] + sources:
        if not lexists(root / folder):
            continue
        for file in sorted(json_files_and_others(root / folder, root)):
            current = file.relative_to(root).as_posix()
            below = file.relative_to(root / folder).as_posix()
            payload = file.read_bytes()
            updated = rewrite(payload, current, key_moves, id_moves) if file.suffix == '.json' else None
            final_bytes = payload if updated is None else updated
            if below in kept:
                if kept[below][1] != final_bytes:
                    raise MigrationError(
                        f'{kept[below][0]} and {current} differ and would both become {destination}/{below}. '
                        'Keep one of them, then run again.')
                result.duplicates[current] = payload
                continue
            kept[below] = (current, final_bytes)
            final = f'{destination}/{below}'
            if current != final:
                result.moves.append((current, final))
            if updated is not None:
                result.rewrites[final] = (current, payload, updated)
    for source in sources:
        for directory, _, _ in sorted(os.walk(root / source), key=lambda item: -len(item[0])):
            result.emptied.append(Path(directory).relative_to(root).as_posix())


def json_files_and_others(folder, root):
    """Every file below a folder, refusing symlinks."""
    tree_hashes(folder)
    for directory, _, files in os.walk(folder):
        for name in files:
            yield Path(directory, name)


UNFINISHED_TASK_STATES = {'queued', 'running', 'paused'}


def require_no_pending_summaries(root, id_moves, merged_keys):
    """Refuses while unfinished summary work names an LLM other than the default. Its request was
    prepared for that connection, so after the merge it would fail the endpoint check or, worse,
    send meeting text to another connection."""
    if not id_moves:
        return
    tasks = {}
    path = root / 'tasks.jsonl'
    if path.exists():
        for line in path.read_bytes().splitlines():
            if not line.strip():
                continue
            try:
                event = json.loads(line)
            except json.JSONDecodeError as error:
                raise MigrationError(f'tasks.jsonl is not readable JSON: {error}') from error
            if event.get('operation') == 'delete':
                tasks.pop(event.get('taskID'), None)
            for record in [event['record']] if 'record' in event else event.get('records', []):
                tasks[record.get('id', event.get('taskID'))] = record
    unfinished = {str(task_id): record for task_id, record in tasks.items()
                  if record.get('kind') == 'summary' and record.get('state') in UNFINISHED_TASK_STATES}
    queued = sum(1 for record in unfinished.values() if str(record.get('providerID', '')).upper() in id_moves)
    prepared, meetings = 0, set()
    for folder in sorted((root / 'meetings').glob('*/providers/*/summaries')):
        if folder.parent.name not in merged_keys:
            continue
        for file in sorted(folder.glob('*.json')):
            record = load_json(file)
            # A cancelled or discarded request keeps its file but has no unfinished task; it can't run.
            if str(record.get('providerID', '')).upper() in id_moves and record.get('completedAt') is None \
                    and str(record.get('taskID')) in unfinished:
                prepared += 1
                meetings.add(folder.parents[2].name)
    if queued or prepared:
        raise MigrationError(
            f'{queued} unfinished summary tasks and {prepared} prepared summary requests in {len(meetings)} '
            'meetings use an OpenAI-compatible provider other than the default. After the merge they would run '
            'on the default connection. Open the app, let them finish or cancel them, quit, then run again.')


def plan(root):
    result = Plan()
    settings_path = root / SETTINGS
    if settings_path.is_symlink():
        raise MigrationError('settings.json is a symlink. Review it before migrating.')
    if not settings_path.exists():
        raise MigrationError('The library has no settings.json.')
    original = settings_path.read_bytes()
    migrated, changes, key_moves, id_moves, archived = migrate_settings(load_json(settings_path))
    if changes:
        result.settings = (original, dump_json(migrated), changes)
    else:
        # Settings are written last, so a current settings.json means folders and records are done.
        return result
    key_moves = {old: new for old, new in key_moves.items() if old != new}
    require_no_pending_summaries(root, id_moves, set(archived) & set(key_moves))

    for key in archived:
        source = f'providers/{key}'
        if lexists(root / source):
            destination = f'{ARCHIVE}/providers/{key}'
            if lexists(root / destination):
                raise MigrationError(f'{destination} already exists. Move one of the two away, then run again.')
            tree_hashes(root / source)
            result.moves.append((source, destination))
    for old, new in key_moves.items():
        if old not in archived:
            plan_move(root, result, f'providers/{old}', f'providers/{new}')

    tasks = root / 'tasks.jsonl'
    if tasks.is_symlink():
        raise MigrationError('tasks.jsonl is a symlink. Review it before migrating.')
    if id_moves and tasks.exists():
        payload = tasks.read_bytes()
        lines = payload.split(b'\n')
        changed = False
        for index, line in enumerate(lines):
            updated = rewrite(line, 'tasks.jsonl', {}, id_moves) if line.strip() else None
            if updated is not None:
                lines[index], changed = updated, True
        if changed:
            result.rewrites['tasks.jsonl'] = ('tasks.jsonl', payload, b'\n'.join(lines))

    targets = {}
    for old, new in key_moves.items():
        targets.setdefault(new, []).append(old)
    meetings = root / 'meetings'
    for folder in sorted(meetings.iterdir()) if meetings.is_dir() else []:
        if folder.is_symlink() or not folder.is_dir():
            continue
        relative = folder.relative_to(root).as_posix()
        moved = {}
        for new, olds in targets.items():
            sources = [f'{relative}/providers/{old}' for old in sorted(olds) if lexists(root / relative / 'providers' / old)]
            destination = f'{relative}/providers/{new}'
            if len(sources) == 1 and not lexists(root / destination):
                moved[sources[0]] = plan_move(root, result, sources[0], destination)
            elif sources:
                plan_merge(root, result, sources, destination, key_moves, id_moves)
                moved.update({source: None for source in sources})
        for file in json_files(folder, root):
            current = file.relative_to(root).as_posix()
            merged = any(Path(current).is_relative_to(source) for source, target in moved.items() if target is None)
            if merged or current in result.rewrites:
                continue  # Merged records were planned with their folders.
            payload = file.read_bytes()
            updated = rewrite(payload, current, key_moves, id_moves)
            if updated is None:
                continue
            final = current
            for source, destination in moved.items():
                if destination and Path(current).is_relative_to(source):
                    final = destination + current[len(source):]
            result.rewrites[final] = (current, payload, updated)
    validate_paths(root, result)
    return result


def require_inside(root, relative):
    """Refuses a path whose folders include a symlink or that leads outside the library, so a
    move or write never reaches files elsewhere."""
    path = root
    for part in Path(relative).parts[:-1]:
        path = path / part
        if path.is_symlink():
            raise MigrationError(f'{path.relative_to(root)} is a symlink. Review it before migrating.')
    if not (root / relative).resolve().is_relative_to(root.resolve()):
        raise MigrationError(f'{relative} leads outside the library. Review it before migrating.')


def validate_paths(root, result):
    paths = [path for move in result.moves for path in move] + list(result.duplicates) + result.emptied
    paths += [path for final, (current, _, _) in result.rewrites.items() for path in (final, current)]
    for relative in paths + ([SETTINGS] if result.settings else []):
        require_inside(root, relative)


def require_stopped():
    processes = subprocess.check_output(['ps', '-axo', 'comm='], text=True)
    if any(Path(line.strip()).name == 'GdayMeetings' for line in processes.splitlines()):
        raise MigrationError('Quit all Gday Meetings app copies before applying migration.')


def require_no_transaction(root):
    if lexists(root / '.document-transaction'):
        raise MigrationError('An interrupted document save remains in .document-transaction. '
                             'Open the app once to recover it, quit, then run the migration again.')


def make_private_parents(root, relative):
    """Creates missing parent folders as 0700, refusing anything that is not a plain folder."""
    path = root
    for part in Path(relative).parts[:-1]:
        path = path / part
        if not lexists(path):
            os.mkdir(path, 0o700)
        elif path.is_symlink() or not path.is_dir():
            raise MigrationError(f'{path.relative_to(root)} is not a plain folder.')


def publish(path, payload, mode=None):
    """Replaces `path` atomically through an exclusive temporary file."""
    if mode is None:
        mode = stat.S_IMODE(path.stat().st_mode) if path.exists() else 0o600
    temporary = path.with_name(f'.{path.name}.connections-{sha256(payload)[:16]}.tmp')
    # The name depends only on the target and these bytes, so a leftover with this exact name
    # comes from an interrupted write of the same change and is safe to discard.
    if lexists(temporary):
        if temporary.is_symlink() or not temporary.is_file():
            raise MigrationError(f'{temporary.name} is not a plain file.')
        os.unlink(temporary)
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


def back_up(root, backup, result):
    """Copies every existing path the plan changes into `backup`, keeping relative paths,
    and verifies the copies byte for byte."""
    backup.mkdir(parents=True, mode=0o700)
    expected = {}
    for relative in result.touched():
        source, destination = root / relative, backup / relative
        destination.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        expected[relative] = tree_hashes(source)
        # APFS clones keep the backup fast and space-efficient; bytes are verified below.
        subprocess.run(['cp', '-c', '-R', '-p', str(source), str(destination)], check=True)
    for relative, hashes in expected.items():
        if tree_hashes(backup / relative) != hashes:
            raise MigrationError(f'The backup of {relative} does not match. No files changed.')
    (backup / 'connections-migration.json').write_bytes(dump_json({'library': str(root), 'paths': expected}))


def verify_unchanged(root, result):
    if result.settings and (root / SETTINGS).read_bytes() != result.settings[0]:
        raise MigrationError('settings.json changed after planning. No files changed; run the migration again.')
    for name, (current, original, _) in result.rewrites.items():
        if (root / current).read_bytes() != original:
            raise MigrationError(f'{current} changed after planning. No files changed; run the migration again.')
    for name, original in result.duplicates.items():
        if (root / name).read_bytes() != original:
            raise MigrationError(f'{name} changed after planning. No files changed; run the migration again.')


def apply(root, result):
    """Folders and records first, settings last: a current settings.json marks a finished run."""
    for source, destination in result.moves:
        make_private_parents(root, destination)
        hashes = tree_hashes(root / source)
        os.rename(root / source, root / destination)
        if tree_hashes(root / destination) != hashes:
            raise MigrationError(f'{destination} does not match {source} after moving.')
    for name, (_, original, payload) in result.rewrites.items():
        if (root / name).read_bytes() != original:
            raise MigrationError(f'{name} changed while migrating. Review it, then run again.')
        publish(root / name, payload)
    for name, original in result.duplicates.items():
        # The backup holds this copy; an identical record is kept in the merged folder.
        if (root / name).read_bytes() != original:
            raise MigrationError(f'{name} changed while migrating. Review it, then run again.')
        os.unlink(root / name)
    for folder in result.emptied:
        if lexists(root / folder) and not any((root / folder).iterdir()):
            os.rmdir(root / folder)
    if result.settings:
        # settings.json holds endpoints; it stays private like the app writes it.
        publish(root / SETTINGS, result.settings[1], mode=0o600)


def check(root):
    """The library reads the way the new app reads it."""
    remaining = plan(root)
    if not remaining.empty:
        raise MigrationError('Some changes did not apply:\n' + remaining.summary())
    settings_path = root / SETTINGS
    settings = load_json(settings_path)
    if 'serviceProviders' in settings:
        raise MigrationError('settings.json still has serviceProviders.')
    this_mac = [p for p in settings['providers'] if p['kind'] == 'appleSpeech']
    if [p['id'] for p in this_mac] != [THIS_MAC_ID] or this_mac[0]['key'] != 'this-mac':
        raise MigrationError('settings.json needs exactly one This Mac provider.')
    ids = [p['id'] for p in settings['providers'] + settings['connections']]
    keys = [p['key'] for p in settings['providers']]
    if len(set(ids)) != len(ids) or len(set(keys)) != len(keys) or RESERVED_KEYS & set(keys):
        raise MigrationError('settings.json has a repeated ID or key.')
    if [p['key'] for p in settings['providers'] if p['kind'] == 'summarization'] != ['summarization']:
        raise MigrationError('settings.json needs exactly one Summarization provider.')
    if stat.S_IMODE(settings_path.stat().st_mode) != 0o600:
        raise MigrationError('settings.json is not private (0600).')


def migrate(root, backup, result):
    root, backup = root.resolve(strict=True), backup.resolve()
    if lexists(backup) or backup == root or root in backup.parents or backup in root.parents:
        raise MigrationError('Backup must be a new folder outside the library.')
    require_stopped()
    require_no_transaction(root)
    verify_unchanged(root, result)
    validate_paths(root, result)
    back_up(root, backup, result)
    require_stopped()
    require_no_transaction(root)
    verify_unchanged(root, result)
    validate_paths(root, result)
    apply(root, result)
    check(root)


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
        result = plan(root)
        if result.empty:
            print('The library already uses connections and providers. No files changed.')
            return
        print(result.summary())
        if not args.apply:
            print('Dry run only. No files changed. New connection IDs are chosen when applying.')
            return
        if not args.backup:
            parser.error('--apply requires --backup.')
        migrate(root, args.backup, result)
        print(f'Migrated and verified. Backup of changed files: {args.backup.resolve()}')
        if result.settings and b'pendingCredentialMoves' in result.settings[1]:
            print('Open Gday Meetings once to move the API keys to their connections.')
    except MigrationError as error:
        parser.exit(1, f'Migration stopped: {error}\n')


if __name__ == '__main__':
    main()
