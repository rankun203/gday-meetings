#!/usr/bin/env python3
"""Rename Local Search to Quick Search and remove chat data from a stopped library.
Dry run unless --apply is supplied.

Changes, each applied only when needed so a repeated run changes nothing:

- settings.json: provider kind `localSearch` becomes `quickSearch`, its `localSearch`
  configuration field becomes `quickSearch`, and the default names "Local Search",
  "Local Voice Search" and "Local Voice Search (CLSP)" become "Quick Search". A provider
  that still points at the retired CLSP worker is turned off, as the app did when it read
  one. `isTextSearchEnabled` is added, off.
- context-chats.json moves to .archive/context-chats.json.
- Meeting chat stored in content.json moves to .archive/meetings/<folder>/content-chat.json
  and the `chat` field is removed. Empty `chat` fields stay; the app no longer reads or
  writes them.
- providers/library-text-search/ moves to providers/text-search/.

Apply copies every file it will change into a new backup folder and verifies the copies
before changing anything.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess

SETTINGS = 'settings.json'
CONTEXT_CHATS = 'context-chats.json'
ARCHIVE = '.archive'
OLD_TEXT_SEARCH = 'providers/library-text-search'
NEW_TEXT_SEARCH = 'providers/text-search'
OLD_KIND, NEW_KIND = 'localSearch', 'quickSearch'
QUICK_SEARCH_NAME = 'Quick Search'
# Default names the app gave this provider; a name the person chose stays.
OLD_NAMES = {'Local Search', 'Local Voice Search', 'Local Voice Search (CLSP)'}
# Fields of the retired subprocess worker configuration.
RETIRED_WORKER_FIELDS = ('executableURL', 'modelCacheURL')
# Built-in provider keys from ProviderKey in ServiceProviders.swift; no stored provider may use them.
BUILT_IN_KEYS = {'this-mac', 'text-search'}


class MigrationError(ValueError):
    pass


def sha256(payload):
    return hashlib.sha256(payload).hexdigest()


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


def migrate_provider(provider):
    """Returns the migrated provider and whether anything changed. Mirrors what the app
    used to do when decoding a Local Search provider, so no decoder needs the old shape."""
    if provider.get('kind') != OLD_KIND:
        return provider, False
    result = dict(provider)
    result['kind'] = NEW_KIND
    configuration = result.pop(OLD_KIND, None)
    if NEW_KIND in result and configuration is not None:
        raise MigrationError('A Local Search provider has both localSearch and quickSearch settings. Review settings.json.')
    configuration = dict(configuration or result.get(NEW_KIND) or {})
    retired_worker = any(configuration.get(field) is not None for field in RETIRED_WORKER_FIELDS)
    for field in RETIRED_WORKER_FIELDS:
        configuration.pop(field, None)
    model = result.get('model', '')
    uses_clsp = isinstance(model, str) and 'clsp' in model.lower()
    if configuration.get('semanticModel') is None and (uses_clsp or retired_worker):
        # The retired worker can't run; the provider stays off until the person turns it on.
        result['isEnabled'] = False
        result['model'] = ''
        configuration = {}
    elif uses_clsp:
        result['model'] = ''
    result[NEW_KIND] = configuration
    if result.get('name') in OLD_NAMES:
        result['name'] = QUICK_SEARCH_NAME
    return result, True


def migrate_settings(settings):
    """Returns migrated settings and a list of change descriptions (empty when current)."""
    if not isinstance(settings, dict):
        raise MigrationError('settings.json must contain an object.')
    providers = settings.get('serviceProviders', [])
    if not isinstance(providers, list) or not all(isinstance(p, dict) for p in providers):
        raise MigrationError('serviceProviders in settings.json must be a list of objects.')
    result = dict(settings)
    changes = []
    migrated = []
    for provider in providers:
        updated, changed = migrate_provider(provider)
        if changed:
            changes.append(f'provider "{provider.get("name", "")}": kind localSearch → quickSearch')
        migrated.append(updated)
    if changes:
        result['serviceProviders'] = migrated
    if 'isTextSearchEnabled' not in result:
        result['isTextSearchEnabled'] = False
        changes.append('isTextSearchEnabled added (off)')
    clashes = BUILT_IN_KEYS & {p.get('key') for p in migrated}
    if clashes:
        raise MigrationError(f'A stored provider uses the built-in key {sorted(clashes)[0]}. Review settings.json.')
    return result, changes


class Plan:
    def __init__(self):
        self.rewrites = {}  # relative path -> (original bytes, new bytes, description list)
        self.moves = []  # (source, destination, description)
        self.writes = {}  # new relative path -> bytes (archived meeting chats)

    @property
    def empty(self):
        return not (self.rewrites or self.moves or self.writes)

    def touched(self):
        """Existing paths apply changes or removes; the backup holds exactly these."""
        return sorted(set(self.rewrites) | {source for source, _, _ in self.moves})

    def summary(self):
        lines = []
        if SETTINGS in self.rewrites:
            lines += [f'settings.json: {change}' for change in self.rewrites[SETTINGS][2]]
        lines += [description for _, _, description in self.moves]
        chats = [path for path in self.rewrites if path != SETTINGS]
        if chats:
            lines.append(f'{len(chats)} meetings: chat moves from content.json to .archive/meetings/<folder>/content-chat.json')
        return '\n'.join(lines)


def lexists(path):
    return os.path.lexists(path)


def plan(root):
    result = Plan()
    settings_path = root / SETTINGS
    if settings_path.is_symlink():
        raise MigrationError('settings.json is a symlink. Review it before migrating.')
    if settings_path.exists():
        original = settings_path.read_bytes()
        migrated, changes = migrate_settings(load_json(settings_path))
        if changes:
            result.rewrites[SETTINGS] = (original, dump_json(migrated), changes)

    if lexists(root / CONTEXT_CHATS):
        destination = f'{ARCHIVE}/{CONTEXT_CHATS}'
        if lexists(root / destination):
            raise MigrationError(f'{destination} already exists. Move one of the two files away, then run again.')
        tree_hashes(root / CONTEXT_CHATS)
        result.moves.append((CONTEXT_CHATS, destination, f'{CONTEXT_CHATS} → {destination}'))

    if lexists(root / OLD_TEXT_SEARCH):
        if lexists(root / NEW_TEXT_SEARCH):
            raise MigrationError(f'Both {OLD_TEXT_SEARCH}/ and {NEW_TEXT_SEARCH}/ exist. Merge them by hand, then run again.')
        tree_hashes(root / OLD_TEXT_SEARCH)
        result.moves.append((OLD_TEXT_SEARCH, NEW_TEXT_SEARCH, f'{OLD_TEXT_SEARCH}/ → {NEW_TEXT_SEARCH}/'))

    meetings = root / 'meetings'
    for folder in sorted(meetings.iterdir()) if meetings.is_dir() else []:
        content_path = folder / 'content.json'
        if folder.is_symlink() or not folder.is_dir() or not content_path.exists():
            continue
        if content_path.is_symlink():
            raise MigrationError(f'{content_path.relative_to(root)} is a symlink. Review it before migrating.')
        original = content_path.read_bytes()
        content = load_json(content_path)
        if not isinstance(content, dict) or not content.get('chat'):
            continue
        relative = content_path.relative_to(root).as_posix()
        archived = f'{ARCHIVE}/meetings/{folder.name}/content-chat.json'
        payload = dump_json(content['chat'])
        if not lexists(root / archived):
            result.writes[archived] = payload
        elif (root / archived).is_symlink() or (root / archived).read_bytes() != payload:
            # An interrupted run leaves the same bytes here; anything else needs review.
            raise MigrationError(f'{archived} already exists with other content. Review it, then run again.')
        updated = {key: value for key, value in content.items() if key != 'chat'}
        result.rewrites[relative] = (original, dump_json(updated), ['chat removed'])
    return result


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
    """Replaces or creates `path` atomically through an exclusive temporary file."""
    if mode is None:
        mode = stat.S_IMODE(path.stat().st_mode) if path.exists() else 0o600
    temporary = path.with_name(f'.{path.name}.quick-search-{sha256(payload)[:16]}.tmp')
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
    (backup / 'quick-search-migration.json').write_bytes(dump_json({
        'library': str(root), 'paths': expected,
    }))


def verify_unchanged(root, result):
    for relative, (original, _, _) in result.rewrites.items():
        if (root / relative).read_bytes() != original:
            raise MigrationError(f'{relative} changed after planning. No files changed; run the migration again.')


def apply(root, result):
    for relative, payload in result.writes.items():
        make_private_parents(root, relative)
        publish(root / relative, payload, mode=0o600)
    for source, destination, _ in result.moves:
        make_private_parents(root, destination)
        hashes = tree_hashes(root / source)
        os.rename(root / source, root / destination)
        if tree_hashes(root / destination) != hashes:
            raise MigrationError(f'{destination} does not match {source} after moving.')
    for relative, (_, payload, _) in result.rewrites.items():
        # settings.json may hold provider endpoints; it stays private like the app writes it.
        publish(root / relative, payload, mode=0o600 if relative == SETTINGS else None)


def check(root):
    """The library reads the way the new app reads it."""
    remaining = plan(root)
    if not remaining.empty:
        raise MigrationError('Some changes did not apply:\n' + remaining.summary())
    settings_path = root / SETTINGS
    if settings_path.exists():
        settings = load_json(settings_path)
        if any(p.get('kind') == OLD_KIND or OLD_KIND in p for p in settings.get('serviceProviders', [])):
            raise MigrationError('settings.json still names localSearch.')
        if stat.S_IMODE(settings_path.stat().st_mode) != 0o600:
            raise MigrationError('settings.json is not private (0600).')


def migrate(root, backup, result):
    root, backup = root.resolve(strict=True), backup.resolve()
    if lexists(backup) or backup == root or root in backup.parents or backup in root.parents:
        raise MigrationError('Backup must be a new folder outside the library.')
    require_stopped()
    require_no_transaction(root)
    verify_unchanged(root, result)
    back_up(root, backup, result)
    require_stopped()
    require_no_transaction(root)
    verify_unchanged(root, result)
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
            print('The library already uses Quick Search and has no chat data. No files changed.')
            return
        print(result.summary())
        if not args.apply:
            print('Dry run only. No files changed.')
            return
        if not args.backup:
            parser.error('--apply requires --backup.')
        migrate(root, args.backup, result)
        print(f'Migrated and verified. Backup of changed files: {args.backup.resolve()}')
    except MigrationError as error:
        parser.exit(1, f'Migration stopped: {error}\n')


if __name__ == '__main__':
    main()
