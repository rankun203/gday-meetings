import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import settings_quick_search as migration

SEARCH = 'AAAAAAAA-0000-4000-8000-000000000004'
LLM = 'AAAAAAAA-0000-4000-8000-000000000001'
CHAT = [{'id': 'C0000000-0000-4000-8000-000000000001', 'role': 'user', 'content': 'Synthetic question',
         'createdAt': 10}]


def write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(value if isinstance(value, bytes) else json.dumps(value).encode())


class SettingsQuickSearchTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.root = self.base / 'library'
        stopped = patch.object(migration, 'require_stopped', lambda: None)
        stopped.start()
        self.addCleanup(stopped.stop)
        write(self.root / 'settings.json', {'autoSummarize': True, 'searchProviderID': SEARCH, 'serviceProviders': [
            {'id': LLM, 'key': 'openai', 'kind': 'openAICompatible', 'name': 'Example LLM', 'endpoint': '',
             'model': 'model-a', 'isEnabled': True, 'enabledCapabilities': ['summarization']},
            {'id': SEARCH, 'key': 'quick-search', 'kind': 'localSearch', 'name': 'Local Search', 'endpoint': '',
             'model': '', 'isEnabled': True, 'enabledCapabilities': ['search'],
             'localSearch': {'semanticModel': 'granite97M', 'speakerMatchBoost': 0.1}},
        ]})
        write(self.root / 'context-chats.json', {'library': CHAT})
        write(self.root / 'providers' / 'library-text-search' / 'search-log.jsonl', b'{}\n')
        self.chatting = self.root / 'meetings' / 'first'
        write(self.chatting / 'content.json', {'language': 'en', 'chat': CHAT, 'todos': []})
        write(self.root / 'meetings' / 'second' / 'content.json', {'language': 'en', 'chat': [], 'todos': []})

    def settings(self):
        return json.loads((self.root / 'settings.json').read_bytes())

    def apply(self, name='backup'):
        result = migration.plan(self.root)
        migration.migrate(self.root, self.base / name, result)
        return result

    def snapshot(self):
        return {path.relative_to(self.root).as_posix(): path.read_bytes()
                for path in self.root.rglob('*') if path.is_file()}

    def test_dry_run_reports_every_change_and_writes_nothing(self):
        before = self.snapshot()
        summary = migration.plan(self.root).summary()
        self.assertIn('kind localSearch → quickSearch', summary)
        self.assertIn('isTextSearchEnabled added', summary)
        self.assertIn('context-chats.json → .archive/context-chats.json', summary)
        self.assertIn('providers/library-text-search/ → providers/text-search/', summary)
        self.assertIn('1 meetings: chat moves', summary)
        self.assertEqual(self.snapshot(), before)

    def test_apply_migrates_settings_and_files(self):
        original_settings = (self.root / 'settings.json').read_bytes()
        original_chats = (self.root / 'context-chats.json').read_bytes()
        original_content = (self.chatting / 'content.json').read_bytes()
        empty_chat = (self.root / 'meetings' / 'second' / 'content.json').read_bytes()
        self.apply()

        settings = self.settings()
        search = settings['serviceProviders'][1]
        self.assertEqual(search['kind'], 'quickSearch')
        self.assertEqual(search['name'], 'Quick Search')
        self.assertEqual(search['key'], 'quick-search')
        self.assertEqual(search['quickSearch'], {'semanticModel': 'granite97M', 'speakerMatchBoost': 0.1})
        self.assertNotIn('localSearch', search)
        self.assertTrue(search['isEnabled'])
        self.assertEqual(settings['serviceProviders'][0]['kind'], 'openAICompatible')
        self.assertIs(settings['isTextSearchEnabled'], False)
        self.assertEqual(settings['searchProviderID'], SEARCH)
        self.assertEqual(stat.S_IMODE((self.root / 'settings.json').stat().st_mode), 0o600)

        self.assertFalse((self.root / 'context-chats.json').exists())
        self.assertEqual((self.root / '.archive' / 'context-chats.json').read_bytes(), original_chats)
        self.assertFalse((self.root / 'providers' / 'library-text-search').exists())
        self.assertEqual((self.root / 'providers' / 'text-search' / 'search-log.jsonl').read_bytes(), b'{}\n')

        content = json.loads((self.chatting / 'content.json').read_bytes())
        self.assertEqual(content, {'language': 'en', 'todos': []})
        archived = self.root / '.archive' / 'meetings' / 'first' / 'content-chat.json'
        self.assertEqual(json.loads(archived.read_bytes()), CHAT)
        self.assertEqual(stat.S_IMODE(archived.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(archived.parent.stat().st_mode), 0o700)
        # An empty chat field is left for the app to drop on its next save.
        self.assertEqual((self.root / 'meetings' / 'second' / 'content.json').read_bytes(), empty_chat)

        backup = self.base / 'backup'
        self.assertEqual((backup / 'settings.json').read_bytes(), original_settings)
        self.assertEqual((backup / 'context-chats.json').read_bytes(), original_chats)
        self.assertEqual((backup / 'meetings' / 'first' / 'content.json').read_bytes(), original_content)
        self.assertTrue((backup / 'providers' / 'library-text-search' / 'search-log.jsonl').exists())
        self.assertFalse((backup / 'meetings' / 'second').exists())

    def test_repeated_run_changes_nothing(self):
        self.apply()
        before = self.snapshot()
        self.assertTrue(migration.plan(self.root).empty)
        self.assertEqual(self.snapshot(), before)

    def test_current_library_needs_nothing(self):
        (self.root / 'context-chats.json').unlink()
        (self.root / 'providers' / 'library-text-search' / 'search-log.jsonl').unlink()
        (self.root / 'providers' / 'library-text-search').rmdir()
        write(self.chatting / 'content.json', {'language': 'en', 'todos': []})
        settings = self.settings()
        settings['serviceProviders'][1] = migration.migrate_provider(settings['serviceProviders'][1])[0]
        settings['isTextSearchEnabled'] = False
        write(self.root / 'settings.json', settings)
        self.assertTrue(migration.plan(self.root).empty)

    def test_custom_name_and_existing_text_search_choice_stay(self):
        settings = self.settings()
        settings['serviceProviders'][1]['name'] = 'Team Search'
        settings['isTextSearchEnabled'] = True
        write(self.root / 'settings.json', settings)
        self.apply()
        settings = self.settings()
        self.assertEqual(settings['serviceProviders'][1]['name'], 'Team Search')
        self.assertIs(settings['isTextSearchEnabled'], True)

    def test_retired_worker_configuration_turns_the_provider_off(self):
        settings = self.settings()
        settings['serviceProviders'][1].update({
            'name': 'Local Voice Search', 'model': 'CLSP',
            'localSearch': {'executableURL': 'file:///synthetic/worker', 'modelCacheURL': 'file:///synthetic/cache'},
        })
        write(self.root / 'settings.json', settings)
        self.apply()
        search = self.settings()['serviceProviders'][1]
        self.assertFalse(search['isEnabled'])
        self.assertEqual(search['model'], '')
        self.assertEqual(search['quickSearch'], {})
        self.assertEqual(search['name'], 'Quick Search')

    def test_leftover_worker_fields_do_not_disable_a_semantic_model(self):
        settings = self.settings()
        settings['serviceProviders'][1].update({
            'model': 'CLSP',
            'localSearch': {'semanticModel': 'granite97M', 'executableURL': 'file:///synthetic/worker'},
        })
        write(self.root / 'settings.json', settings)
        self.apply()
        search = self.settings()['serviceProviders'][1]
        self.assertTrue(search['isEnabled'])
        self.assertEqual(search['model'], '')
        self.assertEqual(search['quickSearch'], {'semanticModel': 'granite97M'})

    def test_interrupted_run_finishes(self):
        result = migration.plan(self.root)
        migration.back_up(self.root, self.base / 'first', result)
        # Stop after the archived chat and the folder move, before rewrites.
        original = migration.publish

        def stop_on_rewrite(path, payload, mode=None):
            if path.name in ('settings.json', 'content.json'):
                raise KeyboardInterrupt
            original(path, payload, mode)

        with patch.object(migration, 'publish', stop_on_rewrite), self.assertRaises(KeyboardInterrupt):
            migration.apply(self.root, result)
        self.assertTrue((self.root / '.archive' / 'meetings' / 'first' / 'content-chat.json').exists())
        self.assertTrue((self.root / 'providers' / 'text-search').exists())
        self.apply('second')
        self.assertTrue(migration.plan(self.root).empty)
        self.assertNotIn('chat', json.loads((self.chatting / 'content.json').read_bytes()))

    def test_killed_write_leaves_a_temporary_file_that_the_next_run_discards(self):
        # A kill between creating the temporary file and replacing the target leaves it behind.
        original_replace = migration.os.replace

        def killed(source, destination):
            if Path(destination).name == 'settings.json':
                raise SystemExit('killed')
            original_replace(source, destination)

        with patch.object(migration.os, 'replace', killed), \
                patch.object(migration.os, 'unlink', lambda path: None), self.assertRaises(SystemExit):
            self.apply('first')
        leftovers = list(self.root.glob('.settings.json.quick-search-*.tmp'))
        self.assertEqual(len(leftovers), 1)
        self.apply('second')
        self.assertTrue(migration.plan(self.root).empty)
        self.assertEqual(list(self.root.glob('.settings.json.quick-search-*.tmp')), [])

    def test_conflicting_destinations_stop_before_changes(self):
        write(self.root / 'providers' / 'text-search' / 'search-log.jsonl', b'{}\n')
        with self.assertRaisesRegex(migration.MigrationError, 'Merge them by hand'):
            migration.plan(self.root)
        (self.root / 'providers' / 'text-search' / 'search-log.jsonl').unlink()
        (self.root / 'providers' / 'text-search').rmdir()
        write(self.root / '.archive' / 'context-chats.json', b'{}')
        with self.assertRaisesRegex(migration.MigrationError, 'already exists'):
            migration.plan(self.root)

    def test_built_in_key_clash_is_refused(self):
        settings = self.settings()
        settings['serviceProviders'][0]['key'] = 'text-search'
        write(self.root / 'settings.json', settings)
        with self.assertRaisesRegex(migration.MigrationError, 'built-in key'):
            migration.plan(self.root)

    def test_apply_requires_a_new_backup_outside_the_library(self):
        result = migration.plan(self.root)
        for backup in (self.root / 'backup', self.root):
            with self.assertRaisesRegex(migration.MigrationError, 'new folder outside'):
                migration.migrate(self.root, backup, result)
        (self.base / 'existing').mkdir()
        with self.assertRaisesRegex(migration.MigrationError, 'new folder outside'):
            migration.migrate(self.root, self.base / 'existing', result)

    def test_changes_after_planning_stop_the_run(self):
        result = migration.plan(self.root)
        write(self.root / 'settings.json', {'serviceProviders': []})
        with self.assertRaisesRegex(migration.MigrationError, 'changed after planning'):
            migration.migrate(self.root, self.base / 'backup', result)
        self.assertTrue((self.root / 'context-chats.json').exists())

    def test_interrupted_document_save_stops_the_run(self):
        write(self.root / '.document-transaction' / 'state.json', b'{}')
        with self.assertRaisesRegex(migration.MigrationError, 'document-transaction'):
            self.apply()

    def test_symlinks_are_refused(self):
        os.symlink(self.base, self.root / 'providers' / 'library-text-search' / 'link')
        with self.assertRaisesRegex(migration.MigrationError, 'symlink'):
            migration.plan(self.root)

    def test_command_line_dry_run_and_apply(self):
        script = Path(migration.__file__)
        dry = subprocess.run([sys.executable, str(script), str(self.root)], capture_output=True, text=True,
                             check=True)
        self.assertIn('Dry run only', dry.stdout)
        self.assertTrue((self.root / 'context-chats.json').exists())
        missing = subprocess.run([sys.executable, str(script), str(self.root), '--apply'], capture_output=True,
                                 text=True)
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn('--backup', missing.stderr)


if __name__ == '__main__':
    unittest.main()
