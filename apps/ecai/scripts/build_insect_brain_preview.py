#!/usr/bin/env python3
"""Build one offline HTML preview; production dashboard assets need no build.

Requires esbuild 0.25.12 (developer tooling only). Supply its executable with
--esbuild; the generated HTML has no external runtime dependencies.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--esbuild', default='esbuild')
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    static = Path(__file__).resolve().parents[1] / 'priv' / 'static'
    data_dir = static / 'data' / 'insect-brain'
    manifest = json.loads((data_dir / 'manifest.json').read_text())
    expected = manifest['sha256']
    if not re.fullmatch(r'[a-f0-9]{64}', expected) or manifest['dataset'] != f'brain-{expected}.json':
        raise SystemExit('Invalid dataset manifest')
    raw_bytes = (data_dir / manifest['dataset']).read_bytes()
    if hashlib.sha256(raw_bytes).hexdigest() != expected or len(raw_bytes) != manifest['byteLength']:
        raise SystemExit('Anatomy integrity check failed')
    embedded = json.dumps({'manifest': manifest, 'raw': raw_bytes.decode()}, separators=(',', ':')).replace('<', '\\u003c')
    entry_text = f"""import {{initInsectBrain}} from {json.dumps(str(static / 'js' / 'ecai-insect-brain.js'))};
const embedded=JSON.parse(document.getElementById('ib-embedded-data').textContent);
let controller;
function mount(){{controller=initInsectBrain({{embedded}});controller.setVisible(true);}}
mount();
window.addEventListener('pagehide',()=>controller?.dispose());
window.addEventListener('pageshow',event=>{{if(event.persisted)mount();}});
"""
    with tempfile.TemporaryDirectory(prefix='ecai-insect-build-') as directory:
        entry = Path(directory) / 'entry.js'
        bundle = Path(directory) / 'bundle.js'
        entry.write_text(entry_text)
        subprocess.run([args.esbuild, str(entry), '--bundle', '--minify', '--format=esm',
                        '--target=es2022', '--legal-comments=inline', '--outfile=' + str(bundle)], check=True)
        javascript = bundle.read_text().replace('</script', '<\\/script')
    html = (static / 'insect-brain.html').read_text()
    css = (static / 'css' / 'ecai-insect-brain.css').read_text()
    html = re.sub(r'  <link rel="icon"[^>]+>\n', '', html)
    html = re.sub(r'  <link rel="stylesheet"[^>]+>', lambda _: '<style>\n' + css + '\n</style>', html)
    html = html.replace('<a href="/dashboard#insect-brain">Open in the dashboard ↗</a>', '<span>Local preview · bundled anatomy</span>')
    scripts = '<script type="application/json" id="ib-embedded-data">' + embedded + '</script>\n<script type="module">' + javascript + '</script>'
    html = re.sub(r'  <script type="module">.*?</script>', lambda _: scripts, html, flags=re.S)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(html)
    print(json.dumps({'file': str(args.output.resolve()), 'bytes': args.output.stat().st_size,
                      'dataset_sha256': expected, 'external_runtime_dependencies': 0}))


if __name__ == '__main__':
    main()
