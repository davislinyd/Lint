#!/usr/bin/env python3
"""Fetch study model data at immutable revisions; verify every file before use."""
import argparse
import hashlib
import json
import pathlib
import subprocess

ROOT = pathlib.Path(__file__).resolve().parents[2]
manifest = json.loads(pathlib.Path(__file__).with_name('models.json').read_text())
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('models', nargs='+', choices=list(manifest['models']) + ['all'])
parser.add_argument('--output', type=pathlib.Path, default=ROOT / '.build/runtime-study/models')
args = parser.parse_args()
args.output = args.output.resolve()
args.output.relative_to(ROOT / '.build')
selected = manifest['models'] if 'all' in args.models else args.models

for name in selected:
    model = manifest['models'][name]
    destination = args.output / name
    destination.mkdir(parents=True, exist_ok=True)
    for file in model['files']:
        path = destination / file['name']
        def verified():
            if not path.is_file() or path.stat().st_size != file['size']:
                return False
            digest = hashlib.sha256()
            with path.open('rb') as stream:
                for chunk in iter(lambda: stream.read(8 * 1_048_576), b''):
                    digest.update(chunk)
            return digest.hexdigest() == file['sha256']
        if not verified():
            partial = path.with_suffix(path.suffix + '.partial')
            url = f"https://huggingface.co/{model['repository']}/resolve/{model['revision']}/{file['name']}?download=true"
            subprocess.run(['curl', '--fail', '--location', '--silent', '--show-error', '--retry', '2',
                            '--connect-timeout', '20', '--max-time', '1800', '-o', str(partial), url], check=True)
            partial.replace(path)
            if not verified():
                raise SystemExit(f"verification failed: {name}/{file['name']}")
        print(f"verified {name}/{file['name']}", flush=True)
