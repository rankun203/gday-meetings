import json
import os
from pathlib import Path
import stat
import tempfile
import unittest
from unittest.mock import patch

import settings_connections as migration

LLM = 'AAAAAAAA-0000-4000-8000-000000000001'
SECOND_LLM = 'AAAAAAAA-0000-4000-8000-000000000002'
RUNPOD = 'AAAAAAAA-0000-4000-8000-000000000003'
FILEDROP = 'AAAAAAAA-0000-4000-8000-000000000004'
SPEAKER = 'AAAAAAAA-0000-4000-8000-000000000005'
SEARCH = 'AAAAAAAA-0000-4000-8000-000000000006'
LLM_ENDPOINT = 'https://llm.example.invalid/v1'
SUMMARIZATION_KEY = 'summarization'
# RunPod keys take 6 hex digits of the ID.
RUNPOD_KEY = 'runpod-transcription-aaaaaa'
RUNPOD_ENDPOINT = 'https://api.runpod.example.invalid/v2/worker'


def write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(value if isinstance(value, bytes) else json.dumps(value).encode())


def old_settings(**overrides):
    settings = {
        'serviceProviders': [
            {'id': LLM, 'key': 'openai', 'kind': 'openAICompatible', 'name': 'Example LLM',
             'endpoint': LLM_ENDPOINT, 'model': 'model-a', 'isEnabled': True,
             'enabledCapabilities': ['summarization'], 'summarizationPrompt': 'Synthetic prompt A',
             'summaryImageOverride': {'endpoint': LLM_ENDPOINT, 'model': 'model-a', 'supported': True}},
            {'id': RUNPOD, 'key': 'runpod', 'kind': 'runpod', 'name': 'Example Worker', 'endpoint': RUNPOD_ENDPOINT,
             'model': '', 'isEnabled': True, 'enabledCapabilities': ['transcription', 'diarization'],
             'uploadProviderID': FILEDROP},
            {'id': FILEDROP, 'key': 'filedrop', 'kind': 'filedrop', 'name': 'Example Files',
             'endpoint': 'https://files.example.invalid', 'model': '', 'isEnabled': True,
             'enabledCapabilities': ['fileTransfer']},
            {'id': SPEAKER, 'key': 'speaker-diarization', 'kind': 'speakerLabeling', 'name': 'Speaker Diarization',
             'endpoint': '', 'model': 'community1', 'isEnabled': True, 'enabledCapabilities': ['diarization']},
            {'id': SEARCH, 'key': 'quick-search', 'kind': 'quickSearch', 'name': 'Quick Search', 'endpoint': '',
             'model': '', 'isEnabled': True, 'enabledCapabilities': ['search'], 'quickSearch': {}},
        ],
        'summaryProviderID': LLM, 'transcriptionProviderID': RUNPOD, 'speakerDiarizationProviderID': SPEAKER,
        'liveTranscriptionProviderID': migration.THIS_MAC_ID, 'searchProviderID': SEARCH,
        'thisMacCapabilities': ['liveTranscription'], 'thisMacFavorAccuracy': True, 'thisMacCapabilityVersion': 2,
        'searchDefaultsVersion': 1, 'autoDiarize': True, 'autoDiarizeOnBattery': False,
        'initializedProviderCapabilities': ['liveTranscription', 'transcription', 'diarization', 'summarization',
                                            'search'],
        'explicitlyDisabledFeatures': ['recordedAssociation'], 'autoSummarize': True, 'isTextSearchEnabled': False,
        'defaultLanguage': 'en', 'captureMicrophone': True,
    }
    settings.update(overrides)
    return settings


class SettingsMappingTests(unittest.TestCase):
    def migrate(self, settings):
        result, changes, key_moves, id_moves, archived = migration.migrate_settings(settings)
        self.assertTrue(changes)
        self.id_moves = id_moves
        return result, key_moves, archived

    def provider(self, result, kind):
        return [p for p in result['providers'] if p['kind'] == kind]

    def test_splits_connections_and_providers(self):
        result, key_moves, archived = self.migrate(old_settings())
        kinds = [c['kind'] for c in result['connections']]
        self.assertEqual(sorted(kinds), ['filedrop', 'openAICompatible', 'runpod'])
        llm = next(c for c in result['connections'] if c['kind'] == 'openAICompatible')
        self.assertNotEqual(llm['id'], LLM)  # The Summarization provider keeps the old ID.
        self.assertEqual(llm['model'], 'model-a')
        self.assertEqual(llm['modelFacts'], [{'endpoint': LLM_ENDPOINT, 'model': 'model-a', 'supportsImages': True}])
        summarization = self.provider(result, 'summarization')
        self.assertEqual(len(summarization), 1)
        self.assertEqual(summarization[0]['id'], LLM)
        self.assertEqual(summarization[0]['key'], SUMMARIZATION_KEY)
        self.assertEqual(summarization[0]['connection'], {'connectionID': llm['id']})
        self.assertEqual(summarization[0]['settings'], {'prompt': 'Synthetic prompt A'})
        self.assertEqual(result['defaultProviders']['summarization'], LLM)
        self.assertEqual(key_moves, {'openai': SUMMARIZATION_KEY, 'runpod': RUNPOD_KEY})
        self.assertEqual(archived, ['openai', 'filedrop'])

    def test_runpod_keeps_provider_and_gets_connection(self):
        result, _, _ = self.migrate(old_settings())
        runpod = self.provider(result, 'runpod')[0]
        self.assertEqual((runpod['id'], runpod['key'], runpod['name']), (RUNPOD, RUNPOD_KEY, 'Example Worker'))
        self.assertEqual(runpod['capabilities'], ['diarization', 'transcription'])
        connection = next(c for c in result['connections'] if c['id'] == runpod['connection']['connectionID'])
        self.assertEqual(connection['endpoint'], RUNPOD_ENDPOINT)
        self.assertEqual(connection['uploadConnectionID'], FILEDROP)
        self.assertEqual(result['defaultProviders']['transcription'], RUNPOD)

    def test_credential_moves_name_old_and_new_keychain_items(self):
        result, _, _ = self.migrate(old_settings())
        moves = result['pendingCredentialMoves']
        runpod = next(c for c in result['connections'] if c['kind'] == 'runpod')
        llm = next(c for c in result['connections'] if c['kind'] == 'openAICompatible')
        self.assertIn({'from': migration.keychain_account(RUNPOD, 'runpod', RUNPOD_ENDPOINT),
                       'to': migration.keychain_account(runpod['id'], 'runpod', RUNPOD_ENDPOINT)}, moves)
        self.assertIn({'from': migration.keychain_account(LLM, 'openAICompatible', LLM_ENDPOINT),
                       'to': migration.keychain_account(llm['id'], 'openAICompatible', LLM_ENDPOINT)}, moves)
        # Filedrop keeps its ID, kind and endpoint, so its item stays.
        self.assertEqual(len(moves), 2)

    def test_keychain_account_matches_the_app(self):
        # ProviderCredentialPersistence.account: "provider-<ID>-<sha256(kind + newline + endpoint)>".
        self.assertEqual(
            migration.keychain_account(LLM, 'runpod', 'https://example.invalid'),
            f'provider-{LLM}-' + migration.sha256(b'runpod\nhttps://example.invalid'))

    def test_this_mac_smart_search_and_defaults(self):
        result, _, _ = self.migrate(old_settings())
        this_mac = result['providers'][0]
        self.assertEqual((this_mac['id'], this_mac['key']), (migration.THIS_MAC_ID, 'this-mac'))
        self.assertEqual(this_mac['capabilities'], ['liveTranscription'])
        self.assertEqual(this_mac['settings'], {'favorAccuracy': True})
        smart = self.provider(result, 'smartSearch')
        self.assertEqual(len(smart), 1)
        self.assertEqual(smart[0]['connection'], {'connectionID': None})
        self.assertEqual(result['defaultProviders'], {
            'liveTranscription': migration.THIS_MAC_ID, 'transcription': RUNPOD, 'diarization': SPEAKER,
            'summarization': LLM, 'search': SEARCH})
        self.assertEqual(result['autoDiarizeOnPowerAdapter'], True)
        for old in migration.OLD_FIELDS:
            self.assertNotIn(old, result)
        self.assertEqual(result['captureMicrophone'], True)
        self.assertIn('filedrop', result['retiredProviderKeys'])
        self.assertIn('openai', result['retiredProviderKeys'])

    def second_llm(self, **fields):
        settings = old_settings()
        settings['serviceProviders'].append(dict(
            {'id': SECOND_LLM, 'key': 'openai-2', 'kind': 'openAICompatible', 'name': 'Second LLM',
             'endpoint': 'https://second.example.invalid/v1', 'model': 'model-b', 'isEnabled': True,
             'enabledCapabilities': []}, **fields))
        return settings

    def test_all_llms_merge_into_one_summarization_provider(self):
        result, key_moves, _ = self.migrate(self.second_llm(summarizationPrompt='Synthetic prompt B'))
        summarization = self.provider(result, 'summarization')
        self.assertEqual([(p['id'], p['key'], p['name']) for p in summarization],
                         [(LLM, SUMMARIZATION_KEY, 'Summarization')])
        # The default's connection, model and prompt.
        connection = next(c for c in result['connections'] if c['id'] == summarization[0]['connection']['connectionID'])
        self.assertEqual((connection['endpoint'], connection['model']), (LLM_ENDPOINT, 'model-a'))
        self.assertEqual(summarization[0]['settings'], {'prompt': 'Synthetic prompt A'})
        # The second LLM stays a connection with its ID, so its Keychain item stays.
        second = next(c for c in result['connections'] if c['id'] == SECOND_LLM)
        self.assertEqual((second['kind'], second['model']), ('openAICompatible', 'model-b'))
        self.assertEqual(len(result['pendingCredentialMoves']), 2)
        self.assertEqual(key_moves['openai'], SUMMARIZATION_KEY)
        self.assertEqual(key_moves['openai-2'], SUMMARIZATION_KEY)
        self.assertEqual(self.id_moves, {SECOND_LLM: LLM})
        changes = migration.migrate_settings(self.second_llm(summarizationPrompt='Synthetic prompt B'))[1]
        self.assertIn('"Second LLM" summaries move to the Summarization provider (its Summary Prompt is not kept)',
                      changes)

    def test_merged_provider_follows_the_default_llm(self):
        settings = self.second_llm()
        settings['summaryProviderID'] = SECOND_LLM
        result, _, _ = self.migrate(settings)
        summarization = self.provider(result, 'summarization')[0]
        self.assertEqual(summarization['id'], SECOND_LLM)
        connection = next(c for c in result['connections'] if c['id'] == summarization['connection']['connectionID'])
        self.assertEqual(connection['model'], 'model-b')
        self.assertEqual(self.id_moves, {LLM: SECOND_LLM})
        self.assertEqual(result['defaultProviders']['summarization'], SECOND_LLM)
        self.assertIn(LLM, [c['id'] for c in result['connections']])

    def test_without_default_each_llm_keeps_its_id_and_no_default_is_chosen(self):
        result, _, _ = self.migrate(old_settings(summaryProviderID=None))
        summarization = self.provider(result, 'summarization')
        self.assertEqual([p['id'] for p in summarization], [LLM])
        self.assertNotIn('summarization', result['defaultProviders'])

    def test_without_llm_summarization_uses_automatic(self):
        settings = old_settings(summaryProviderID=None)
        settings['serviceProviders'].pop(0)
        result, key_moves, _ = self.migrate(settings)
        summarization = self.provider(result, 'summarization')
        self.assertEqual([p['connection'] for p in summarization], [{'connectionID': None}])
        self.assertEqual(summarization[0]['key'], SUMMARIZATION_KEY)
        self.assertNotIn('openai', key_moves)

    def test_keys_match_the_app_rule(self):
        # ProviderKey.make in Services/ServiceProviders.swift.
        identifier = 'ABCDEF12-3456-7890-ABCD-EF1234567890'
        self.assertEqual(migration.make_key('summarization', identifier, []), 'summarization')
        self.assertEqual(migration.make_key('runpod', identifier, []), 'runpod-transcription-abcdef')
        self.assertEqual(migration.make_key('runpod', identifier, ['runpod-transcription-abcdef']),
                         'runpod-transcription-abcdef12')
        self.assertEqual(migration.make_key('quickSearch', identifier, []), 'quick-search')
        self.assertEqual(migration.make_key('appleSpeech', identifier, ['this-mac']), 'this-mac-abcdef')

    def test_infers_what_earlier_versions_inferred_while_reading(self):
        settings = old_settings()
        for key in ('explicitlyDisabledFeatures', 'initializedProviderCapabilities', 'autoDiarizeOnBattery',
                    'thisMacCapabilityVersion', 'speakerDiarizationProviderID'):
            settings.pop(key)
        settings.update(autoTranscribe=False, recognizeSpeakers=False, autoDiarize=False)
        result, _, _ = self.migrate(settings)
        self.assertEqual(result['explicitlyDisabledFeatures'],
                         ['recordedAssociation', 'recordedLabeling', 'recordedTranscription'])
        self.assertIn('summarization', result['initializedCapabilities'])
        self.assertEqual(result['autoDiarizeOnBattery'], False)
        self.assertEqual(result['providers'][0]['capabilities'], ['liveTranscription', 'transcription'])

    def test_refuses_local_search_and_duplicate_keys(self):
        settings = old_settings()
        settings['serviceProviders'][4]['kind'] = 'localSearch'
        with self.assertRaisesRegex(migration.MigrationError, 'settings_quick_search'):
            migration.migrate_settings(settings)
        settings = old_settings()
        settings['serviceProviders'][1]['key'] = 'openai'
        with self.assertRaisesRegex(migration.MigrationError, 'share a key'):
            migration.migrate_settings(settings)

    def test_current_settings_are_unchanged(self):
        result, _, _ = self.migrate(old_settings())
        self.assertEqual(migration.migrate_settings(result)[1], [])


class LibraryMigrationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.root = self.base / 'library'
        stopped = patch.object(migration, 'require_stopped', lambda: None)
        stopped.start()
        self.addCleanup(stopped.stop)
        write(self.root / 'settings.json', old_settings())
        os.chmod(self.root / 'settings.json', 0o600)
        write(self.root / 'providers' / 'openai' / 'models.json', {'models': []})
        write(self.root / 'providers' / 'quick-search' / 'search-log.jsonl', b'{}\n')
        meeting = self.root / 'meetings' / 'first'
        write(meeting / 'content.json', {'language': 'en'})
        write(meeting / 'providers' / 'openai' / 'summaries' / 'S1.json',
              {'providerKey': 'openai', 'providerID': LLM, 'result': 'Synthetic summary', 'completedAt': 1.0})
        write(meeting / 'history' / 'summary-history.json', {
            'version': 1, 'entries': [{'providerKey': 'openai', 'generation': 1},
                                      {'providerKey': 'removed-provider', 'generation': 2}]})
        write(meeting / 'providers' / 'runpod' / 'transcriptions' / 'T1.json', {'providerKey': 'runpod'})
        # A reference without a provider folder in this meeting still follows the new key.
        write(self.root / 'meetings' / 'second' / 'content.json',
              {'language': 'en', 'transcriptSource': {'providerKey': 'runpod', 'providerName': 'Example Worker'}})
        self.tasks = json.dumps({'record': {'kind': 'summary', 'state': 'queued', 'providerID': RUNPOD}}) + '\n'
        write(self.root / 'tasks.jsonl', self.tasks.encode())

    def settings(self):
        return json.loads((self.root / 'settings.json').read_bytes())

    def snapshot(self):
        return {path.relative_to(self.root).as_posix(): path.read_bytes()
                for path in self.root.rglob('*') if path.is_file()}

    def apply(self, name='backup'):
        result = migration.plan(self.root)
        migration.migrate(self.root, self.base / name, result)
        return result

    def test_dry_run_reports_changes_and_writes_nothing(self):
        before = self.snapshot()
        summary = migration.plan(self.root).summary()
        self.assertIn(f'providers/openai/ → providers/{SUMMARIZATION_KEY}/', summary)
        self.assertIn(f'providers/runpod/ → providers/{RUNPOD_KEY}/', summary)
        self.assertIn('providers/openai/ → .archive/providers/openai/', summary)
        self.assertIn('1 × history/summary-history.json', summary)
        self.assertIn('1 × providers/<key>/summaries/', summary)
        self.assertIn('1 × providers/<key>/transcriptions/', summary)
        self.assertIn('1 × content.json', summary)
        self.assertIn('Keychain items move', summary)
        self.assertEqual(self.snapshot(), before)

    def test_apply_moves_folders_rewrites_keys_and_backs_up(self):
        self.apply()
        meeting = self.root / 'meetings' / 'first'
        self.assertFalse((meeting / 'providers' / 'openai').exists())
        record = json.loads((meeting / 'providers' / SUMMARIZATION_KEY / 'summaries' / 'S1.json').read_bytes())
        self.assertEqual((record['providerKey'], record['providerID']), (SUMMARIZATION_KEY, LLM))
        history = json.loads((meeting / 'history' / 'summary-history.json').read_bytes())
        self.assertEqual([e['providerKey'] for e in history['entries']], [SUMMARIZATION_KEY, 'removed-provider'])
        transcription = json.loads((meeting / 'providers' / RUNPOD_KEY / 'transcriptions' / 'T1.json').read_bytes())
        self.assertEqual(transcription['providerKey'], RUNPOD_KEY)
        content = json.loads((self.root / 'meetings' / 'second' / 'content.json').read_bytes())
        self.assertEqual(content['transcriptSource']['providerKey'], RUNPOD_KEY)
        self.assertEqual((self.root / 'tasks.jsonl').read_text(), self.tasks)
        self.assertTrue((self.root / '.archive' / 'providers' / 'openai' / 'models.json').exists())
        self.assertFalse((self.root / 'providers' / 'openai').exists())
        self.assertIn('connections', self.settings())
        self.assertEqual(stat.S_IMODE((self.root / 'settings.json').stat().st_mode), 0o600)
        backup = self.base / 'backup'
        self.assertEqual(json.loads((backup / 'settings.json').read_bytes()), old_settings())
        self.assertTrue((backup / 'meetings' / 'first' / 'providers' / 'openai' / 'summaries' / 'S1.json').exists())
        self.assertTrue((backup / 'meetings' / 'first' / 'history' / 'summary-history.json').exists())

    def test_repeated_run_changes_nothing(self):
        self.apply()
        before = self.snapshot()
        self.assertTrue(migration.plan(self.root).empty)
        self.assertEqual(self.snapshot(), before)

    def test_interrupted_run_resumes(self):
        result = migration.plan(self.root)
        # Stop after the folder moves, before records and settings.
        with patch.object(migration, 'publish', side_effect=OSError('Simulated stop')):
            with self.assertRaises(OSError):
                migration.migrate(self.root, self.base / 'first', result)
        self.assertIn('serviceProviders', self.settings())
        self.apply('second')
        record = self.root / 'meetings' / 'first' / 'providers' / SUMMARIZATION_KEY / 'summaries' / 'S1.json'
        self.assertEqual(json.loads(record.read_bytes())['providerKey'], SUMMARIZATION_KEY)
        self.assertTrue(migration.plan(self.root).empty)

    def add_second_llm(self, second_record):
        """A second LLM whose finished records merge into the first's folder, and finished tasks on it."""
        second_record.setdefault('completedAt', 1.0)
        settings = old_settings()
        settings['serviceProviders'].append(
            {'id': SECOND_LLM, 'key': 'openai-2', 'kind': 'openAICompatible', 'name': 'Second LLM',
             'endpoint': 'https://second.example.invalid/v1', 'model': 'model-b', 'isEnabled': True,
             'enabledCapabilities': ['summarization']})
        write(self.root / 'settings.json', settings)
        meeting = self.root / 'meetings' / 'first'
        write(meeting / 'providers' / 'openai-2' / 'summaries' / 'S1.json', second_record)
        write(meeting / 'providers' / 'openai-2' / 'summaries' / 'S2.json',
              {'providerKey': 'openai-2', 'providerID': SECOND_LLM, 'result': 'Finished', 'completedAt': 1.0})
        lines = [{'operation': 'upsert', 'taskID': 'T2',
                  'record': {'id': 'T2', 'kind': 'summary', 'state': 'completed', 'providerID': SECOND_LLM.lower()}},
                 {'operation': 'batch', 'records': [{'id': 'T3', 'kind': 'summary', 'state': 'failed',
                                                    'providerID': SECOND_LLM}, {'id': 'T4', 'providerID': RUNPOD}]}]
        self.tasks = self.tasks + ''.join(json.dumps(line) + '\n' for line in lines)
        write(self.root / 'tasks.jsonl', self.tasks.encode())

    def test_second_llm_records_and_queued_work_follow_the_summarization_provider(self):
        # Identical after rewriting: the copy in openai-2 is kept once.
        self.add_second_llm({'providerKey': 'openai-2', 'providerID': SECOND_LLM, 'result': 'Synthetic summary'})
        summary = migration.plan(self.root).summary()
        self.assertIn('1 merged records already kept once are removed', summary)
        self.assertIn('1 × tasks.jsonl', summary)
        self.apply()
        folder = self.root / 'meetings' / 'first' / 'providers'
        self.assertEqual(sorted(p.name for p in folder.iterdir()), [RUNPOD_KEY, SUMMARIZATION_KEY])
        records = {p.name: json.loads(p.read_bytes()) for p in (folder / SUMMARIZATION_KEY / 'summaries').iterdir()}
        self.assertEqual(sorted(records), ['S1.json', 'S2.json'])
        for record in records.values():
            self.assertEqual((record['providerKey'], record['providerID']), (SUMMARIZATION_KEY, LLM))
        lines = [json.loads(line) for line in (self.root / 'tasks.jsonl').read_text().splitlines()]
        self.assertEqual(lines[0]['record']['providerID'], RUNPOD)  # Other providers keep their references.
        self.assertEqual(lines[1]['record']['providerID'], LLM)
        self.assertEqual([r['providerID'] for r in lines[2]['records']], [LLM, RUNPOD])
        # Unchanged lines keep their bytes.
        self.assertEqual((self.root / 'tasks.jsonl').read_text().splitlines()[0], self.tasks.splitlines()[0])
        backup = self.base / 'backup' / 'meetings' / 'first' / 'providers'
        self.assertTrue((backup / 'openai-2' / 'summaries' / 'S1.json').exists())
        self.assertTrue((self.base / 'backup' / 'tasks.jsonl').exists())
        self.assertTrue(migration.plan(self.root).empty)

    def test_refuses_unfinished_summary_work_on_another_llm(self):
        self.add_second_llm({'providerKey': 'openai-2', 'providerID': SECOND_LLM, 'result': 'Synthetic summary',
                             'completedAt': 1.0})
        prepared = self.root / 'meetings' / 'first' / 'providers' / 'openai-2' / 'summaries' / 'S3.json'
        write(prepared, {'providerKey': 'openai-2', 'providerID': SECOND_LLM, 'endpointFingerprint': 'b',
                         'taskID': 'T5'})
        queued = {'operation': 'upsert', 'taskID': 'T5',
                  'record': {'id': 'T5', 'kind': 'summary', 'state': 'paused', 'providerID': SECOND_LLM}}
        write(self.root / 'tasks.jsonl', (self.tasks + json.dumps(queued) + '\n').encode())
        blocked = self.snapshot()
        with self.assertRaisesRegex(migration.MigrationError, '1 unfinished summary tasks and 1 prepared summary '
                                                              'requests in 1 meetings'):
            migration.plan(self.root)
        self.assertEqual(self.snapshot(), blocked)  # Refusing changes nothing.
        # After the user cancels the task, the prepared file stays but no longer blocks.
        cancelled = dict(queued, record=dict(queued['record'], state='cancelled'))
        write(self.root / 'tasks.jsonl',
              (self.tasks + json.dumps(queued) + '\n' + json.dumps(cancelled) + '\n').encode())
        self.apply()
        moved = self.root / 'meetings' / 'first' / 'providers' / SUMMARIZATION_KEY / 'summaries' / 'S3.json'
        record = json.loads(moved.read_bytes())
        # Its folder merged, but it keeps the old provider ID, so it can never run on another connection.
        self.assertEqual((record['providerKey'], record['providerID']), (SUMMARIZATION_KEY, SECOND_LLM))

    def test_deleted_summary_task_no_longer_blocks(self):
        self.add_second_llm({'providerKey': 'openai-2', 'providerID': SECOND_LLM, 'result': 'Synthetic summary'})
        queued = {'operation': 'upsert', 'taskID': 'T5',
                  'record': {'id': 'T5', 'kind': 'summary', 'state': 'queued', 'providerID': SECOND_LLM}}
        write(self.root / 'tasks.jsonl', (self.tasks + json.dumps(queued) + '\n').encode())
        with self.assertRaisesRegex(migration.MigrationError, '1 unfinished summary tasks and 0 prepared'):
            migration.plan(self.root)
        deleted = {'operation': 'delete', 'taskID': 'T5'}
        write(self.root / 'tasks.jsonl',
              (self.tasks + json.dumps(queued) + '\n' + json.dumps(deleted) + '\n').encode())
        self.assertFalse(migration.plan(self.root).empty)

    def test_merge_resumes_after_an_interruption(self):
        self.add_second_llm({'providerKey': 'openai-2', 'providerID': SECOND_LLM, 'result': 'Synthetic summary'})
        result = migration.plan(self.root)
        with patch.object(migration, 'publish', side_effect=OSError('Simulated stop')):
            with self.assertRaises(OSError):
                migration.migrate(self.root, self.base / 'first', result)
        self.apply('second')
        summaries = self.root / 'meetings' / 'first' / 'providers' / SUMMARIZATION_KEY / 'summaries'
        self.assertEqual(sorted(p.name for p in summaries.iterdir()), ['S1.json', 'S2.json'])
        self.assertTrue(migration.plan(self.root).empty)

    def test_refuses_merged_records_that_differ(self):
        self.add_second_llm({'providerKey': 'openai-2', 'providerID': SECOND_LLM, 'result': 'Different summary'})
        before = self.snapshot()
        with self.assertRaisesRegex(migration.MigrationError, 'differ and would both become'):
            migration.plan(self.root)
        self.assertEqual(self.snapshot(), before)

    def test_existing_destination_merges_and_never_overwrites(self):
        destination = self.root / 'meetings' / 'first' / 'providers' / SUMMARIZATION_KEY
        write(destination / 'other.json', {})
        self.apply()
        self.assertTrue((destination / 'other.json').exists())
        self.assertTrue((destination / 'summaries' / 'S1.json').exists())
        write(self.root / 'settings.json', old_settings())
        write(self.root / 'meetings' / 'first' / 'providers' / 'openai' / 'summaries' / 'S1.json', {'changed': 1})
        with self.assertRaisesRegex(migration.MigrationError, 'differ and would both become'):
            migration.plan(self.root)

    def test_refuses_a_symlinked_folder_above_a_moved_path(self):
        # Library-wide providers/ points outside the library; archiving providers/openai would move it.
        outside = self.base / 'outside'
        os.rename(self.root / 'providers', outside)
        os.symlink(outside, self.root / 'providers')
        before = sorted(p.relative_to(self.base).as_posix() for p in outside.rglob('*'))
        with self.assertRaisesRegex(migration.MigrationError, 'providers is a symlink'):
            migration.plan(self.root)
        self.assertEqual(sorted(p.relative_to(self.base).as_posix() for p in outside.rglob('*')), before)

    def test_refuses_pending_transaction_and_changed_files(self):
        result = migration.plan(self.root)
        write(self.root / '.document-transaction', b'{}')
        with self.assertRaisesRegex(migration.MigrationError, 'document-transaction'):
            migration.migrate(self.root, self.base / 'backup', result)
        os.unlink(self.root / '.document-transaction')
        write(self.root / 'settings.json', old_settings(autoSummarize=False))
        with self.assertRaisesRegex(migration.MigrationError, 'changed after planning'):
            migration.migrate(self.root, self.base / 'other', result)

    def test_refuses_backup_inside_library(self):
        with self.assertRaisesRegex(migration.MigrationError, 'outside the library'):
            migration.migrate(self.root, self.root / 'backup', migration.plan(self.root))


if __name__ == '__main__':
    unittest.main()
