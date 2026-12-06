import json
import uuid
import re
import os
import signal
import sqlite3
import subprocess
import sys
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import library_storage_v2 as migration

LLM = 'AAAAAAAA-0000-4000-8000-000000000001'
RUNPOD = 'AAAAAAAA-0000-4000-8000-000000000002'
LABELER = 'AAAAAAAA-0000-4000-8000-000000000003'
SEARCH = 'AAAAAAAA-0000-4000-8000-000000000004'
DELETED = 'AAAAAAAA-0000-4000-8000-000000000005'
MEETING = 'BBBBBBBB-0000-4000-8000-000000000001'
SUMMARY = 'CCCCCCCC-0000-4000-8000-000000000001'
OLD_SUMMARY = 'CCCCCCCC-0000-4000-8000-000000000002'
EDITED_SUMMARY = 'CCCCCCCC-0000-4000-8000-000000000003'
SOURCE = 'DDDDDDDD-0000-4000-8000-000000000001'
LABELS = 'EEEEEEEE-0000-4000-8000-000000000001'
LEGACY = 'EEEEEEEE-0000-4000-8000-000000000002'
SPACE = 'a' * 64
VOICE = 'b' * 64


class Stop(BaseException):
    """Stands in for the process being killed: nothing in the migration catches it."""


def write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(value if isinstance(value, bytes) else json.dumps(value).encode())


class MigrationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.root = self.base / 'library'
        self.folder = self.root / 'meetings' / '20260101_sample'
        self.build()

    def build(self):
        root, folder = self.root, self.folder
        write(root / 'settings.json', {'autoSummarize': True, 'serviceProviders': [
            {'id': LLM, 'kind': 'openAICompatible', 'name': 'Example LLM'},
            {'id': RUNPOD, 'kind': 'runpod', 'name': 'Example Transcription'},
            {'id': LABELER, 'kind': 'speakerLabeling', 'name': 'Speaker Diarization'},
            {'id': SEARCH, 'kind': 'localSearch', 'name': 'Local Search'},
        ]})
        self.make_index(root / 'index.db')
        write(root / 'index.db.md', b'guide')
        write(root / '.index-events.json', b'{}')
        write(root / '.index-search-graphs' / 'graph.usearch', b'graph')
        write(root / 'task-performance-v1.json', b'{}')
        write(root / 'retired-voice-search-v1', b'1')
        write(root / 'migration-manifest.json', b'{}')
        write(root / 'LocalModels' / 'objects' / 'weights', b'weights')
        write(root / 'providers' / LLM / 'models.json', b'[]')
        write(root / 'providers' / SEARCH / 'search-log.jsonl', b'{}\n')
        write(root / 'providers' / DELETED / 'models.json', b'[]')
        write(root / 'tasks.jsonl', b'')
        write(root / '.task-awake-time.json', b'{}')

        rows = [{'id': 'F0000000-0000-4000-8000-000000000001', 'start': 0, 'end': 1, 'speaker': 'A',
                 'text': 'Synthetic line'}]
        write(folder / 'metadata.json', {'id': MEETING, 'title': 'Synthetic', 'createdAt': 10})
        write(folder / 'transcript.jsonl', b''.join(json.dumps(r).encode() + b'\n' for r in rows))
        write(folder / 'content.json', {
            'transcriptSource': {'id': SOURCE, 'providerName': 'This Mac', 'generatedAt': 20},
            'speakerLabelSource': {'resultID': LABELS, 'providerName': 'Speaker Diarization', 'generatedAt': 30},
        })
        write(folder / f'summary-generation-{SUMMARY}.json', {
            'version': 1, 'id': SUMMARY, 'providerID': LLM, 'providerName': 'Example LLM', 'messages': []})
        write(folder / f'summary-generation-{OLD_SUMMARY}.json', {
            'version': 1, 'id': OLD_SUMMARY, 'providerID': DELETED, 'providerName': 'Old Service', 'messages': []})
        write(folder / f'summary-generation-{EDITED_SUMMARY}.json', {
            'version': 1, 'id': EDITED_SUMMARY, 'providerName': 'Edited', 'messages': []})
        write(folder / 'summary-history.json', {'version': 1, 'entries': [
            {'id': SUMMARY, 'providerName': 'Example LLM', 'prepared': True, 'completedAt': 1},
            {'id': OLD_SUMMARY, 'providerName': 'Old Service', 'prepared': True, 'completedAt': 1},
            {'id': EDITED_SUMMARY, 'providerName': 'Edited', 'prepared': True, 'completedAt': 1},
        ]})
        write(folder / f'transcription-source-{SOURCE}.json', {
            'version': 1, 'source': {'id': SOURCE, 'providerName': 'This Mac', 'generatedAt': 20}, 'segments': rows})
        write(folder / f'speaker-labels-{LABELS}.json', {'id': LABELS, 'providerName': 'Community-1'})
        write(folder / f'diarization-projection-{LABELS}.json', {'resultID': LABELS, 'sourceID': SOURCE})
        write(folder / 'voice-analysis' / f'{VOICE}.json', b'{}')
        os.chmod(folder / 'voice-analysis' / f'{VOICE}.json', 0o644)
        write(folder / 'transcript-revisions.json', {'version': 1, 'revisions': [
            {'id': SOURCE, 'savedAt': 20, 'title': 'This Mac', 'segments': rows,
             'source': {'id': SOURCE, 'providerName': 'This Mac', 'generatedAt': 20}},
            {'id': LEGACY, 'savedAt': 40, 'title': 'Labels', 'segments': rows,
             'source': {'id': LEGACY, 'providerName': 'Community-1 Speaker Labeling', 'generatedAt': 40}},
        ]})
        self.events = b'{"dataFlow":{"filePaths":["summary-generation-x.json"]}}\n'
        write(folder / 'data-events.jsonl', self.events)
        write(folder / 'notes-image-previews.json', b'{}')
        write(folder / 'providers' / 'local-search' / SPACE / 'embeddings.packed', b'vectors')
        write(folder / 'legacy-rust' / 'old.json', b'{}')
        write(folder / 'custom.txt', b'user file')
        write(folder / 'audio.opus', b'audio')

    @staticmethod
    def make_index(path):
        path.parent.mkdir(parents=True, exist_ok=True)
        connection = sqlite3.connect(path)
        connection.executescript("""
            CREATE TABLE index_modules(namespace TEXT PRIMARY KEY,version INTEGER NOT NULL,revision INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE index_module_tables(name TEXT PRIMARY KEY,namespace TEXT NOT NULL);
            CREATE TABLE provider_semantic_windows(key INTEGER PRIMARY KEY, metadata BLOB);
            CREATE TABLE entities(kind TEXT, name TEXT, id TEXT);
            CREATE INDEX entity_kind ON entities(kind);
            CREATE VIRTUAL TABLE provider_semantic_terms_windows USING fts5(terms);
            CREATE TABLE provider_semantic_terms_state(id INTEGER PRIMARY KEY, complete INTEGER);
            INSERT INTO provider_semantic_terms_state VALUES(1,0);
            INSERT INTO provider_semantic_windows VALUES(1, x'00');
            INSERT INTO provider_semantic_terms_windows(rowid,terms) VALUES(1,'synthetic words');
            INSERT INTO index_modules(namespace,version) VALUES('provider_semantic_terms',1),('provider_semantic',1);
            INSERT INTO index_module_tables VALUES('provider_semantic_terms_windows','provider_semantic_terms'),
                ('provider_semantic_terms_state','provider_semantic_terms'),('provider_semantic_windows','provider_semantic');
        """)
        # An app collation the migration can't load; its index must not block VACUUM.
        connection.create_collation('GDAY_NAME', lambda a, b: (a > b) - (a < b))
        connection.execute('CREATE INDEX entity_name ON entities(kind,name COLLATE GDAY_NAME,id)')
        connection.execute("INSERT INTO entities VALUES('person','Example','1')")
        connection.commit()
        connection.close()

    def tables(self, path):
        connection = sqlite3.connect(path)
        try:
            return {name for (name,) in connection.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        finally:
            connection.close()

    def indexes(self, path):
        connection = sqlite3.connect(path)
        try:
            return {name for (name,) in connection.execute("SELECT name FROM sqlite_master WHERE type='index'")}
        finally:
            connection.close()

    def apply(self):
        with patch.object(migration, 'require_stopped'):
            migration.migrate(self.root, self.base / 'backup', migration.plan(self.root))

    def read(self, relative):
        return json.loads((self.folder / relative).read_bytes())

    def test_dry_run_reports_and_changes_nothing(self):
        before = migration.inventory(self.root)
        plan = migration.plan(self.root)
        self.assertEqual(plan.keys.assigned, 4)
        self.assertEqual(plan.counts['summary records'], 3)
        self.assertEqual(plan.counts['legacy labeling converted'], 1)
        self.assertIn('meetings/20260101_sample/custom.txt', plan.unknown)
        self.assertNotIn('.task-awake-time.json', plan.unknown)
        self.assertIn('summary records: 3', plan.summary())
        self.assertEqual(migration.inventory(self.root), before)

    def test_apply_moves_files_and_keys_references(self):
        before = migration.inventory(self.root)
        self.apply()
        self.assertEqual(migration.inventory(self.base / 'backup'), before)
        settings = json.loads((self.root / 'settings.json').read_bytes())
        self.assertEqual([p['key'] for p in settings['serviceProviders']],
                         ['openai', 'runpod', 'speaker-diarization', 'quick-search'])
        self.assertTrue(settings['autoSummarize'])

        root, folder = self.root, self.folder
        for path in ('.index/index.db', '.index/index.db.md', '.index/events.json',
                     '.index/search-graphs/graph.usearch', 'history/task-performance.json', 'models/objects/weights',
                     'providers/openai/models.json', 'providers/quick-search/search-log.jsonl',
                     f'.archive/providers/{DELETED}/models.json', '.archive/retired-voice-search-v1',
                     '.archive/migration-manifest.json'):
            self.assertTrue((root / path).is_file(), path)
        self.assertFalse((root / 'LocalModels').exists())
        self.assertFalse((root / 'providers' / LLM).exists())

        self.assertEqual(self.read(f'providers/openai/summaries/{SUMMARY}.json')['providerKey'], 'openai')
        self.assertEqual(self.read(f'providers/old-service/summaries/{OLD_SUMMARY}.json')['providerKey'], 'old-service')
        self.assertIsNone(self.read(f'history/summaries/{EDITED_SUMMARY}.json')['providerKey'])
        entries = self.read('history/summary-history.json')['entries']
        self.assertEqual([e['providerKey'] for e in entries], ['openai', 'old-service', None])
        transcription = self.read(f'providers/this-mac/transcriptions/{SOURCE}.json')
        self.assertEqual(transcription['source']['providerKey'], 'this-mac')
        for path in (f'providers/speaker-diarization/speaker-labels/{LABELS}.json',
                     f'providers/speaker-diarization/diarization-projections/{LABELS}.json',
                     f'providers/speaker-diarization/voice-analysis/{VOICE}.json',
                     f'providers/quick-search/search/{SPACE}/embeddings.packed',
                     '.cache/notes-image-previews.json', '.archive/legacy-rust/old.json'):
            target = root / '.archive' / 'meetings' / folder.name / 'legacy-rust/old.json' \
                if path.startswith('.archive') else folder / path
            self.assertTrue(target.is_file(), path)
        self.assertFalse((folder / 'voice-analysis').exists())
        self.assertFalse((folder / 'providers' / 'local-search').exists())
        self.assertEqual((folder / 'history' / 'data-events.jsonl').read_bytes(), self.events)
        self.assertEqual((folder / 'custom.txt').read_bytes(), b'user file')
        self.assertEqual((root / '.task-awake-time.json').read_bytes(), b'{}')

        content = self.read('content.json')
        self.assertEqual(content['transcriptSource']['providerKey'], 'this-mac')
        self.assertEqual(content['speakerLabelSource']['providerKey'], 'speaker-diarization')
        legacy = self.read('history/transcript-revisions.json')['revisions'][1]
        self.assertEqual(legacy['source']['id'], SOURCE)
        self.assertEqual(legacy['savedAt'], 20)
        self.assertEqual(legacy['speakerLabelSource'], {
            'resultID': LEGACY, 'providerKey': 'speaker-diarization', 'providerName': 'Community-1', 'generatedAt': 40})
        self.assertEqual(oct((folder / 'history').stat().st_mode & 0o777), '0o700')
        voice = folder / f'providers/speaker-diarization/voice-analysis/{VOICE}.json'
        self.assertEqual(oct(voice.stat().st_mode & 0o777), '0o600')
        self.assertEqual(oct((folder / 'providers/speaker-diarization').stat().st_mode & 0o777), '0o700')
        self.assertEqual(settings['retiredProviderKeys'], ['old-service'])
        record = json.loads((root / migration.MANIFEST).read_bytes())
        self.assertEqual(record['state'], 'complete')
        self.assertTrue(record['rewrites'] and all(payload is None for *_, payload in record['rewrites']))
        self.assertEqual(migration.check_loads(root), [])

    def test_keyword_index_dropped_after_move(self):
        plan = migration.plan(self.root)
        self.assertTrue(plan.drop_terms)
        self.assertIn('keyword index', plan.summary())
        self.apply()
        database = self.root / '.index' / 'index.db'
        tables = self.tables(database)
        self.assertFalse([t for t in tables if t.startswith('provider_semantic_terms')])
        self.assertIn('provider_semantic_windows', tables)
        self.assertNotIn('entity_name', self.indexes(database))
        self.assertIn('entity_kind', self.indexes(database))
        connection = sqlite3.connect(database)
        try:
            self.assertEqual(connection.execute('SELECT namespace FROM index_modules').fetchall(), [('provider_semantic',)])
            self.assertEqual(connection.execute('SELECT name FROM index_module_tables').fetchall(),
                             [('provider_semantic_windows',)])
            self.assertEqual(connection.execute('SELECT count(*) FROM provider_semantic_windows').fetchone(), (1,))
        finally:
            connection.close()
        # The backup keeps the keyword index as it was.
        self.assertIn('provider_semantic_terms_windows', self.tables(self.base / 'backup' / 'index.db'))

    def test_keyword_index_in_migrated_library_is_dropped_on_repeat(self):
        self.apply()
        self.make_index(self.base / 'fresh.db')
        os.replace(self.base / 'fresh.db', self.root / '.index' / 'index.db')
        plan = migration.plan(self.root)
        self.assertTrue(plan.drop_terms)
        self.assertFalse(plan.moves)
        with patch.object(migration, 'require_stopped'):
            migration.migrate(self.root, self.base / 'backup-2', plan)
        self.assertFalse([t for t in self.tables(self.root / '.index' / 'index.db')
                          if t.startswith('provider_semantic_terms')])

    def test_unreadable_index_is_archived(self):
        (self.root / 'index.db').write_bytes(b'not a database')
        self.apply()
        self.assertTrue((self.root / '.archive' / '.index' / 'index.db').is_file())
        self.assertFalse((self.root / '.index' / 'index.db').exists())

    def test_repeat_run_changes_nothing(self):
        self.apply()
        after = migration.inventory(self.root)
        self.assertTrue(migration.plan(self.root).empty)
        self.assertEqual(migration.inventory(self.root), after)

    def test_conflict_refused_before_changes(self):
        write(self.folder / 'history' / 'summary-history.json', b'{"version":1,"entries":[]}')
        before = migration.inventory(self.root)
        with self.assertRaisesRegex(migration.MigrationError, 'Destination already exists'):
            migration.plan(self.root)
        self.assertEqual(migration.inventory(self.root), before)

    def test_symlink_refused(self):
        os.symlink(self.folder / 'audio.opus', self.folder / 'linked.opus')
        with self.assertRaisesRegex(migration.MigrationError, 'symlinks'):
            migration.plan(self.root)

    def test_backup_inside_library_refused(self):
        with self.assertRaisesRegex(migration.MigrationError, 'outside the library'):
            with patch.object(migration, 'require_stopped'):
                migration.migrate(self.root, self.root / 'backup', migration.plan(self.root))

    def test_document_transaction_refused(self):
        write(self.root / '.document-transaction' / 'journal.json', b'{}')
        with self.assertRaisesRegex(migration.MigrationError, 'document-transaction'):
            self.apply()
        self.assertTrue((self.folder / 'summary-history.json').exists())

    def test_deleted_provider_key_avoids_settings_keys(self):
        record = self.folder / f'summary-generation-{OLD_SUMMARY}.json'
        value = json.loads(record.read_bytes())
        value['providerName'] = 'OpenAI'
        write(record, value)
        self.apply()
        self.assertTrue((self.folder / f'providers/openai-2/summaries/{OLD_SUMMARY}.json').is_file())

    def test_ambiguous_legacy_labeling_is_left_and_reported(self):
        revisions = self.read('transcript-revisions.json')
        other = dict(revisions['revisions'][0])
        other['id'] = 'DDDDDDDD-0000-4000-8000-000000000002'
        other['source'] = {'id': other['id'], 'providerName': 'Example Transcription', 'generatedAt': 25}
        revisions['revisions'].insert(1, other)
        write(self.folder / 'transcript-revisions.json', revisions)
        plan = migration.plan(self.root)
        self.assertEqual(plan.counts['legacy labeling left unresolved'], 1)
        self.apply()
        legacy = self.read('history/transcript-revisions.json')['revisions'][2]
        self.assertNotIn('speakerLabelSource', legacy)
        self.assertEqual(legacy['source']['providerKey'], 'speaker-diarization')
        self.assertEqual(self.read('history/transcript-revisions.json')['revisions'][1]['source']['providerKey'],
                         'runpod')

    def test_settings_steps_run_before_keys_and_repeat_cleanly(self):
        def add_provider(settings):
            providers = settings['serviceProviders']
            if any(p['id'] == DELETED for p in providers):
                return None
            providers.append({'id': DELETED, 'kind': 'openAICompatible', 'name': 'Second LLM'})
            return 'added a provider'
        with patch.object(migration, 'SETTINGS_STEPS', [add_provider]):
            plan = migration.plan(self.root)
            self.assertEqual(plan.counts['settings: added a provider'], 1)
            self.apply()
            keys = {p['id']: p['key'] for p in json.loads((self.root / 'settings.json').read_bytes())['serviceProviders']}
            self.assertEqual(keys[DELETED], 'openai-2')
            # The record of that provider now resolves through its settings key.
            self.assertTrue((self.folder / f'providers/openai-2/summaries/{OLD_SUMMARY}.json').is_file())
            self.assertTrue(migration.plan(self.root).empty)

    def test_index_without_retirement_marker_is_archived(self):
        (self.root / 'retired-voice-search-v1').unlink()
        self.apply()
        self.assertTrue((self.root / '.archive' / 'index.db').is_file())
        self.assertFalse((self.root / '.index' / 'index.db').exists())
        self.assertTrue((self.root / '.index' / 'events.json').is_file())

    def interrupt(self, phase, occurrence=1):
        seen = []

        def stop(name):
            if name == phase:
                seen.append(name)
                if len(seen) == occurrence:
                    raise Stop(name)
        with patch.object(migration, 'checkpoint', stop), self.assertRaises(Stop):
            self.apply()

    def resume(self):
        with patch.object(migration, 'require_stopped'):
            migration.resume(self.root, migration.read_manifest(self.root))

    def test_interrupted_run_resumes_from_each_phase(self):
        reference_root = self.root
        self.apply()
        expected = {k: v for k, v in migration.inventory(reference_root).items() if not k.startswith('.index/')}
        for phase, occurrence in (('move', 1), ('move', 5), ('moves', 1), ('rewrite', 2), ('rewrites', 1),
                                  ('verified', 1)):
            with self.subTest(phase=phase, occurrence=occurrence):
                self.root = self.base / f'library-{phase}-{occurrence}'
                self.folder = self.root / 'meetings' / '20260101_sample'
                self.build()
                backup = self.base / 'backup'
                if backup.exists():
                    os.system(f'rm -rf "{backup}"')
                self.interrupt(phase, occurrence)
                # A dry run reports the recorded run instead of planning over a half-moved library.
                self.assertNotEqual(migration.read_manifest(self.root)['state'], 'complete')
                self.resume()
                found = {k: v for k, v in migration.inventory(self.root).items() if not k.startswith('.index/')}
                self.assertEqual(found, expected)
                self.assertEqual(self.read(f'providers/openai/summaries/{SUMMARY}.json')['providerKey'], 'openai')
                self.assertIsNone(self.read(f'history/summaries/{EDITED_SUMMARY}.json')['providerKey'])
                self.assertEqual([e['providerKey'] for e in self.read('history/summary-history.json')['entries']],
                                 ['openai', 'old-service', None])
                self.assertEqual(migration.read_manifest(self.root)['state'], 'complete')
                self.assertTrue(migration.plan(self.root).empty)

    def test_killed_process_resumes_through_the_command(self):
        # A real SIGKILL after the moves, before any rewrite; then the documented rerun.
        driver = (
            'import os, signal, sys, library_storage_v2 as m\n'
            'm.require_stopped = lambda: None\n'
            'if sys.argv[3] == "kill":\n'
            '    m.checkpoint = lambda phase: phase == "moves" and os.kill(os.getpid(), signal.SIGKILL)\n'
            'sys.argv = ["m", sys.argv[1], "--apply", "--backup", sys.argv[2]]\n'
            'm.main()\n')
        here = Path(migration.__file__).parent
        command = [sys.executable, '-c', driver, str(self.root), str(self.base / 'backup')]
        killed = subprocess.run(command + ['kill'], cwd=here, capture_output=True)
        self.assertEqual(killed.returncode, -signal.SIGKILL)
        self.assertTrue((self.folder / f'providers/openai/summaries/{SUMMARY}.json').is_file())
        self.assertNotIn('providerKey', self.read(f'providers/openai/summaries/{SUMMARY}.json'))
        finished = subprocess.run(command + ['finish'], cwd=here, capture_output=True, text=True)
        self.assertEqual(finished.returncode, 0, finished.stderr)
        self.assertIn('Finished the interrupted migration', finished.stdout)
        self.assertEqual(self.read(f'providers/openai/summaries/{SUMMARY}.json')['providerKey'], 'openai')
        self.assertEqual(migration.check_loads(self.root), [])

    def test_file_changed_after_planning_stops_before_backup(self):
        plan = migration.plan(self.root)
        write(self.folder / 'content.json', {'transcriptSource': None})
        before = migration.inventory(self.root)
        with self.assertRaisesRegex(migration.MigrationError, 'changed after planning'):
            with patch.object(migration, 'require_stopped'):
                migration.migrate(self.root, self.base / 'backup', plan)
        self.assertEqual(migration.inventory(self.root), before)
        self.assertFalse((self.base / 'backup').exists())

    def test_file_changed_during_run_stops_its_rewrite(self):
        self.interrupt('moves')
        write(self.folder / 'content.json', {'transcriptSource': None})
        with self.assertRaisesRegex(migration.MigrationError, 'content.json changed after planning'):
            self.resume()

    def test_saved_array_without_jsonl_is_converted_before_archiving(self):
        rows = [json.loads(line) for line in (self.folder / 'transcript.jsonl').read_bytes().splitlines()]
        (self.folder / 'transcript.jsonl').unlink()
        write(self.folder / 'transcript.json', rows)
        write(self.folder / 'live-transcript-word-speakers.json', b'{}')
        plan = migration.plan(self.root)
        self.assertEqual(plan.counts['transcripts converted to JSONL'], 1)
        self.apply()
        saved = [json.loads(line) for line in (self.folder / 'transcript.jsonl').read_bytes().splitlines()]
        self.assertEqual(saved, rows)
        archived = self.root / '.archive' / 'meetings' / self.folder.name
        self.assertEqual(json.loads((archived / 'transcript.json').read_bytes()), rows)
        self.assertTrue((archived / 'live-transcript-word-speakers.json').is_file())

    def test_live_transcript_without_saved_transcript_is_refused(self):
        (self.folder / 'transcript.jsonl').unlink()
        write(self.folder / 'live-transcript.json', {'phrases': [{'text': 'Unsaved'}]})
        plan = migration.plan(self.root)
        self.assertEqual([folder for folder, _ in plan.refused], ['meetings/20260101_sample'])
        self.assertIn('need review', plan.summary())
        before = migration.inventory(self.root)
        with self.assertRaisesRegex(migration.MigrationError, 'need review'):
            with patch.object(migration, 'require_stopped'):
                migration.migrate(self.root, self.base / 'backup', plan)
        self.assertEqual(migration.inventory(self.root), before)

    def test_invalid_record_key_is_refused(self):
        record = self.folder / f'summary-generation-{SUMMARY}.json'
        value = json.loads(record.read_bytes())
        value['providerKey'] = '../../outside'
        write(record, value)
        with self.assertRaisesRegex(migration.MigrationError, 'invalid provider key'):
            migration.plan(self.root)

    def test_paths_outside_the_library_are_refused(self):
        plan = migration.plan(self.root)
        plan.moves.append(('audio.opus', '../outside.opus'))
        with self.assertRaisesRegex(migration.MigrationError, 'leaves the library'):
            migration.check_destinations(self.root, plan)

    def test_retired_keys_are_not_reused(self):
        settings = json.loads((self.root / 'settings.json').read_bytes())
        settings['retiredProviderKeys'] = ['openai']
        write(self.root / 'settings.json', settings)
        self.apply()
        settings = json.loads((self.root / 'settings.json').read_bytes())
        self.assertEqual(settings['serviceProviders'][0]['key'], 'openai-2')
        self.assertEqual(settings['retiredProviderKeys'], ['old-service', 'openai'])
        self.assertTrue((self.folder / f'providers/openai-2/summaries/{SUMMARY}.json').is_file())

    def reset(self, name):
        self.root = self.base / name
        self.folder = self.root / 'meetings' / '20260101_sample'
        self.build()

    def test_stop_during_backup_leaves_the_library_unchanged(self):
        before = migration.inventory(self.root)
        self.interrupt('backup')
        self.assertEqual(migration.inventory(self.root), before)
        self.assertIsNone(migration.read_manifest(self.root))
        with patch.object(migration, 'require_stopped'):
            migration.migrate(self.root, self.base / 'backup-2', migration.plan(self.root))
        self.assertEqual(migration.check_loads(self.root), [])

    def test_stop_after_writing_the_record_resumes(self):
        self.interrupt('manifest')
        record = migration.read_manifest(self.root)
        self.assertEqual(record['state'], 'applying')
        self.assertEqual(record['before'], migration.inventory(self.base / 'backup'))
        self.resume()
        self.assertEqual(migration.read_manifest(self.root)['state'], 'complete')

    def test_stop_while_writing_the_record_is_cleaned_up(self):
        write(self.root / migration.MANIFEST_TEMPORARY, b'partial')
        self.apply()
        self.assertFalse((self.root / migration.MANIFEST_TEMPORARY).exists())

    def test_stops_inside_index_cleanup_resume(self):
        for phase in ('index-drop-committed', 'index-dropped'):
            with self.subTest(phase=phase):
                self.reset(f'library-{phase}')
                if (self.base / 'backup').exists():
                    subprocess.run(['rm', '-rf', str(self.base / 'backup')], check=True)
                self.interrupt(phase)
                self.resume()
                database = self.root / '.index' / 'index.db'
                self.assertFalse([t for t in self.tables(database) if t.startswith('provider_semantic_terms')])
                connection = sqlite3.connect(database)
                try:
                    self.assertEqual(connection.execute('PRAGMA integrity_check').fetchone(), ('ok',))
                finally:
                    connection.close()
                self.assertEqual(migration.read_manifest(self.root)['index'], 'done')

    def test_stop_while_archiving_the_index_resumes_with_its_wal(self):
        (self.root / 'index.db').write_bytes(b'not a database')
        write(self.root / 'index.db-wal', b'wal')
        write(self.root / 'index.db-shm', b'shm')
        self.interrupt('index-archive-file')
        self.resume()
        for name in ('index.db', 'index.db-wal', 'index.db-shm'):
            self.assertTrue((self.root / '.archive' / '.index' / name).is_file(), name)
            self.assertFalse((self.root / '.index' / name).exists(), name)

    def test_resume_after_verification_rechecks_files(self):
        self.interrupt('verified')
        (self.folder / 'audio.opus').unlink()
        with self.assertRaisesRegex(migration.MigrationError, 'does not match the recorded plan'):
            self.resume()

    def test_resume_refuses_a_linked_index(self):
        self.interrupt('verified')
        outside = self.base / 'outside-index'
        os.rename(self.root / '.index', outside)
        os.symlink(outside, self.root / '.index')
        with self.assertRaisesRegex(migration.MigrationError, 'symlinks'):
            self.resume()
        self.assertIn('provider_semantic_terms_windows', self.tables(outside / 'index.db'))

    def test_resume_refuses_a_changed_backup(self):
        self.interrupt('moves')
        (self.base / 'backup' / 'meetings' / self.folder.name / 'content.json').unlink()
        with self.assertRaisesRegex(migration.MigrationError, 'backup no longer matches'):
            self.resume()

    def test_expected_files_require_the_planned_original_in_the_backup(self):
        plan = migration.plan(self.root)
        before = migration.inventory(self.root)
        del before[f'meetings/{self.folder.name}/content.json']
        with self.assertRaisesRegex(migration.MigrationError, 'planned original'):
            migration.expected_inventory(before, plan.moves, plan.rewrites)

    def test_only_the_runs_own_temporary_files_are_removed(self):
        unrelated = self.folder / '.storage-migration-notes'
        write(unrelated, b'kept')
        self.interrupt('moves')
        record = migration.read_manifest(self.root)
        path, _, _, payload = record['rewrites'][0]
        own = migration.temporary_for(self.root / path, payload.encode('utf-8'))
        write(own, b'partial')
        self.resume()
        self.assertFalse(own.exists())
        self.assertEqual(unrelated.read_bytes(), b'kept')

    def test_transcript_jsonl_must_match_the_app_reader(self):
        cases = {
            'blank line': b'\n',
            'missing id': b'{"start":0,"end":1,"speaker":"A","text":"Line"}\n',
            'missing speaker': b'{"id":"F0000000-0000-4000-8000-000000000001","start":0,"end":1,"text":"Line"}\n',
            'wrong type': b'{"id":"F0000000-0000-4000-8000-000000000001","start":0,"end":1,"speaker":"A",'
                          b'"text":"Line","sourcePlaceholder":"yes"}\n',
        }
        for name, payload in cases.items():
            with self.subTest(name):
                self.reset(f'library-jsonl-{name.replace(" ", "-")}')
                write(self.folder / 'transcript.json', [])
                write(self.folder / 'transcript.jsonl', payload)
                plan = migration.plan(self.root)
                self.assertEqual(len(plan.refused), 1)
                self.assertFalse([m for m in plan.moves if m[0].endswith('transcript.json')])

    def test_empty_jsonl_does_not_hide_earlier_transcripts(self):
        rows = [json.loads(line) for line in (self.folder / 'transcript.jsonl').read_bytes().splitlines()]
        write(self.folder / 'transcript.jsonl', b'')
        write(self.folder / 'transcript.json', rows)
        self.assertIn('saved array has segments', migration.plan(self.root).refused[0][1])
        self.reset('library-empty-live')
        write(self.folder / 'transcript.jsonl', b'')
        write(self.folder / 'live-transcript.json', {'phrases': [{'text': 'Unsaved'}]})
        self.assertIn('live transcript data', migration.plan(self.root).refused[0][1])

    def test_every_observed_key_without_a_provider_is_retired(self):
        settings = json.loads((self.root / 'settings.json').read_bytes())
        settings['serviceProviders'] = [p for p in settings['serviceProviders'] if p['id'] != LABELER]
        write(self.root / 'settings.json', settings)
        record = self.folder / f'summary-generation-{SUMMARY}.json'
        value = json.loads(record.read_bytes())
        value['providerKey'] = 'earlier-service'
        write(record, value)
        self.apply()
        retired = json.loads((self.root / 'settings.json').read_bytes())['retiredProviderKeys']
        self.assertEqual(retired, ['earlier-service', 'old-service', 'speaker-diarization'])

    def test_permissions_alone_make_a_plan(self):
        self.apply()
        loose = self.folder / 'history' / 'summary-history.json'
        os.chmod(loose, 0o644)
        plan = migration.plan(self.root)
        self.assertTrue(plan.fix_modes)
        with patch.object(migration, 'require_stopped'):
            migration.migrate(self.root, self.base / 'backup-2', plan)
        self.assertEqual(oct(loose.stat().st_mode & 0o777), '0o600')

    def test_running_app_stops_the_apply(self):
        with patch.object(migration.subprocess, 'check_output', return_value='/Applications/X.app/GdayMeetings\n'):
            with self.assertRaisesRegex(migration.MigrationError, 'Quit all'):
                migration.migrate(self.root, self.base / 'backup', migration.plan(self.root))
        self.assertFalse((self.base / 'backup').exists())

    def test_segments_must_decode_like_the_app(self):
        base = {'id': 'F0000000-0000-4000-8000-000000000001', 'start': 0, 'end': 1, 'speaker': 'A', 'text': 'Line'}
        span = {'range': {'location': 0, 'length': 4}, 'start': 0, 'end': 1, 'granularity': 'word'}
        good = [dict(base), dict(base, source='system', timing={'text': 'Line', 'spans': [span]}),
                dict(base, sourceSpans=[{'rowID': base['id'], 'range': {'location': 0, 'length': 4}, 'text': 'Line'}])]
        bad = [dict(base, source='unknown'), dict(base, timing={}),
               dict(base, timing={'text': 'Line', 'spans': [dict(span, granularity='letter')]}),
               dict(base, timing={'text': 'Line', 'spans': [dict(span, range={'location': 0.5, 'length': 4})]}),
               dict(base, sourceSpans=[{'rowID': 'not-a-uuid', 'range': {'location': 0, 'length': 4}, 'text': 'x'}])]
        for row in good:
            self.assertEqual(migration.jsonl_rows(json.dumps(row).encode()), [row])
        for row in bad:
            with self.subTest(row=row), self.assertRaises(migration.MigrationError):
                migration.jsonl_rows(json.dumps(row).encode())
        # A saved array is converted only when its segments decode too.
        (self.folder / 'transcript.jsonl').unlink()
        write(self.folder / 'transcript.json', [dict(base, timing={})])
        plan = migration.plan(self.root)
        self.assertEqual(len(plan.refused), 1)
        self.assertNotIn(f'meetings/{self.folder.name}/transcript.jsonl', plan.rewrites)

    def test_segment_shape_matches_the_swift_types(self):
        sources = Path(migration.__file__).resolve().parents[2] / 'Sources' / 'GdayMeetings' / 'Core'
        text = (sources / 'LiveTranscript.swift').read_text() + (sources / 'TranscriptTiming.swift').read_text() \
            + (sources / 'Models.swift').read_text()

        def enum_cases(name):
            body = re.search(rf'enum {name}: String[^{{]*{{(.*?)}}', text, re.S).group(1)
            return {case.strip() for line in re.findall(r'\bcase ([\w, ]+)', body) for case in line.split(',')}

        def stored(name):
            body = re.search(rf'struct {name}: [^{{]*{{(.*?)\n}}', text, re.S).group(1)
            # Stored properties: one per line, with no accessor body.
            return set(re.findall(r'^    var (\w+)(?:: [^={\n]+)?(?: = [^{\n]+)?$', body, re.M))
        self.assertEqual(enum_cases('LiveAudioSource'), migration.LIVE_AUDIO_SOURCES)
        self.assertEqual(enum_cases('TranscriptTimingGranularity'), migration.TIMING_GRANULARITIES)
        timing = migration.SEGMENT[1]['timing'][1][1]
        self.assertEqual(stored('TranscriptTextTiming'), set(timing))
        self.assertEqual(stored('TranscriptTimedSpan'), set(timing['spans'][1][1]))
        self.assertEqual(stored('TranscriptTextRange'), set(migration.TEXT_RANGE[1]))
        self.assertEqual(stored('TranscriptSourceSpan'), set(migration.SEGMENT[1]['sourceSpans'][1][1][1]))
        keys = re.search(r'struct TranscriptSegment:.*?enum CodingKeys: String, CodingKey \{(.*?)\}', text, re.S)
        self.assertEqual({k.strip() for k in re.sub(r'case', '', keys.group(1)).split(',')}, set(migration.SEGMENT[1]))

    def test_keyless_provider_never_takes_a_key_a_recovery_file_uses(self):
        # Only the current, dot-prefixed recovery file names the deleted provider's key.
        write(self.folder / '.recording-finalization-recovery.json', {
            'baseline': {'transcriptionAttempt': {
                'providerKey': 'openai', 'providerID': str(uuid.uuid4()), 'kind': 'openAICompatible'}},
            'proposed': None})
        self.apply()
        settings = json.loads((self.root / 'settings.json').read_bytes())
        self.assertEqual(settings['serviceProviders'][0]['key'], 'openai-2')
        self.assertIn('openai', settings['retiredProviderKeys'])

    def test_keyless_provider_never_takes_a_key_records_use(self):
        # Records of a deleted provider already carry the key the new provider would get.
        record = self.folder / f'summary-generation-{OLD_SUMMARY}.json'
        value = json.loads(record.read_bytes())
        value['providerKey'] = 'openai'
        write(record, value)
        self.apply()
        settings = json.loads((self.root / 'settings.json').read_bytes())
        self.assertEqual(settings['serviceProviders'][0]['key'], 'openai-2')
        self.assertIn('openai', settings['retiredProviderKeys'])
        self.assertTrue((self.folder / f'providers/openai/summaries/{OLD_SUMMARY}.json').is_file())
        self.assertTrue((self.folder / f'providers/openai-2/summaries/{SUMMARY}.json').is_file())

    def test_archived_paths_never_become_retired_keys(self):
        write(self.root / 'providers' / LLM / 'extra.json', b'{}')
        write(self.folder / 'providers' / LLM.lower() / 'file.json', b'{}')
        self.apply()
        retired = json.loads((self.root / 'settings.json').read_bytes())['retiredProviderKeys']
        self.assertEqual(retired, ['old-service'])
        self.assertTrue((self.root / '.archive' / 'providers' / LLM / 'extra.json').is_file())


if __name__ == '__main__':
    unittest.main()
