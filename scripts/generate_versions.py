#!/usr/bin/python3
"""Version manifest shown in Ztype settings (#31).

  generate_versions.py ENGINE_DIR OUTPUT_JSON   build the manifest from engine/*.lock.json
  generate_versions.py --mark-test MANIFEST     add "channel": "test" (test-package.sh only)

Values come only from the lock files; a missing or malformed field fails the build.
The app version is not copied here: Info.plist is its only source.
"""
import json
import re
import sys
from pathlib import Path


def fail(message):
    sys.stderr.write('generate_versions.py: %s\n' % message)
    sys.exit(1)


def field(data, *keys, pattern=None):
    value = data
    for key in keys:
        if not isinstance(value, dict) or key not in value:
            fail('missing %s' % '.'.join(keys))
        value = value[key]
    if not isinstance(value, str) or not value.strip():
        fail('empty %s' % '.'.join(keys))
    if pattern and not re.fullmatch(pattern, value):
        fail('unexpected %s: %r' % ('.'.join(keys), value))
    return value


def load(path):
    try:
        return json.loads(Path(path).read_text(encoding='utf-8'))
    except (OSError, ValueError) as error:
        fail('cannot read %s: %s' % (path, error))


def build(engine_dir):
    engine_dir = Path(engine_dir)
    downloads = load(engine_dir / 'downloads.lock.json')
    sentence = load(engine_dir / 'sentence-model.lock.json')
    ranking = load(engine_dir / 'ranking-plugin.lock.json')
    librime = field(downloads, 'librime_version', pattern=r'[0-9][0-9A-Za-z.+-]*')
    release_commit = None
    for entry in downloads.get('files', []):
        match = re.search(r'/librime/releases/download/[^/]+/rime-([0-9a-f]{7,40})-macOS', entry.get('url', ''))
        if match:
            release_commit = match.group(1)
            break
    if not release_commit:
        fail('missing librime release archive in downloads.lock.json')
    provider = field(downloads, 'dictionary_provider').split('(')[0].strip()
    if not re.fullmatch(r'[\w.-]+/[\w.-]+', provider):
        fail('unexpected dictionary_provider: %r' % provider)
    model_path = field(sentence, 'model', 'path')
    # #40 professional-domain dictionaries (zhwiki subset, CC BY-SA 4.0).
    domain = load(engine_dir / 'domain-lexicon.lock.json')
    zhwiki = next((e for e in domain.get('inputs', []) if e.get('name') == 'zhwiki'), {})
    match = re.search(r'zhwiki-[0-9]{8}', zhwiki.get('release', ''))
    if not match or not domain.get('outputs'):
        fail('domain-lexicon.lock.json lacks the zhwiki release or outputs')
    return {
        'format_version': 1,
        'engine': {'name': 'librime', 'version': librime, 'release_commit': release_commit},
        'dictionary': {'provider': provider,
                       'commit': field(downloads, 'dictionary_commit', pattern=r'[0-9a-f]{40}')},
        'sentence_model': {
            'name': Path(model_path).stem,
            'repo': field(sentence, 'model', 'repo'),
            'release': field(sentence, 'model', 'release'),
            'sha256': field(sentence, 'model', 'sha256', pattern=r'[0-9a-f]{64}'),
        },
        'domain_lexicon': {
            'source': match.group(0),
            'version': field(domain, 'version'),
            'license': 'CC BY-SA 4.0',
            'sha256': field(domain['outputs'][0], 'sha256', pattern=r'[0-9a-f]{64}'),
        },
        'plugins': {
            field(ranking, 'plugin'): field(ranking, 'source_commit_from_official_release', pattern=r'[0-9a-f]{7,40}'),
            field(sentence, 'plugin', 'name'): field(sentence, 'plugin', 'source_commit_from_official_release', pattern=r'[0-9a-f]{7,40}'),
        },
    }


def write(path, manifest):
    Path(path).write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')


def main(argv):
    if len(argv) == 3 and argv[1] == '--mark-test':
        manifest = load(argv[2])
        if not isinstance(manifest, dict) or manifest.get('format_version') != 1:
            fail('not a version manifest: %s' % argv[2])
        manifest['channel'] = 'test'
        write(argv[2], manifest)
        return
    if len(argv) != 3 or argv[1].startswith('-'):
        fail('usage: generate_versions.py ENGINE_DIR OUTPUT_JSON | --mark-test MANIFEST')
    write(argv[2], build(argv[1]))


if __name__ == '__main__':
    main(sys.argv)
