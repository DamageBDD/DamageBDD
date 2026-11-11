#!/usr/bin/env python3
"""Install additive Flow files and three guarded integration edits. Dry-run by default."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import tempfile

PACKAGE = Path(__file__).resolve().parents[2]

def digest(data):
    return hashlib.sha256(data).hexdigest()

def contained(root, relative):
    path = root/relative
    if Path(relative).is_absolute() or '..' in Path(relative).parts:
        raise ValueError(f'Invalid manifest path: {relative}')
    if path.is_symlink() or any(p.is_symlink() for p in path.parents if p != root.parent):
        raise ValueError(f'Refusing a symlink destination: {path}')
    if not path.resolve().is_relative_to(root):
        raise ValueError(f'Destination escapes repository: {relative}')
    return path

def add_before(text, anchor, line, already):
    if already in text:
        return text
    matches = list(re.finditer(anchor, text, re.MULTILINE))
    if len(matches) != 1:
        raise ValueError(f'Expected one integration anchor for {already}; found {len(matches)}. No files were written.')
    m = matches[0]
    return text[:m.start()] + m.group(1) + line + '\n' + text[m.start():]

def integrations(repo):
    edits = {}
    relative = 'apps/ecai/src/ecai_app.erl'; path = contained(repo, relative)
    text = path.read_text()
    edits[relative] = add_before(text, r'^([ \t]*)ecai_dashboard,[ \t]*$', 'ecai_flow_http,', 'ecai_flow_http,')
    relative = 'apps/ecai/src/ecai_sup.erl'; path = contained(repo, relative)
    text = path.read_text()
    edits[relative] = add_before(text, r'^([ \t]*)conversation_history_specs\(\) \+\+[ \t]*$', 'ecai_flow_srv:child_specs() ++', 'ecai_flow_srv:child_specs()')
    relative = 'apps/ecai/priv/templates/ui/dashboard/ecai_console.mustache'; path = contained(repo, relative)
    text = path.read_text()
    if 'id="ecaiFlowNav"' not in text:
        link = '<a href="/flow" class="nav-link" id="ecaiFlowNav"><span class="nav-icon" aria-hidden="true">↗</span>ECAI Flow <small>Sandbox</small></a>'
        # Prefer the newer Applications group, otherwise the inspected snapshot's tool area.
        applications = re.search(r'(?m)^([ \t]*)<div[^>]*id="navApplicationsLabel"[^>]*>[^\n]*</div>[ \t]*$', text)
        if applications:
            text = text[:applications.end()]+'\n'+applications.group(1)+link+text[applications.end():]
        else:
            text = add_before(text, r'^([ \t]*)<details class="sidebar-tools"[^\n]*$', link, 'id="ecaiFlowNav"')
    edits[relative] = text
    return edits

def plan(repo):
    manifest = json.loads((PACKAGE/'FLOW-INSTALL-MANIFEST.json').read_text())
    changes = {}; original = {}
    for entry in manifest['additions']:
        relative = entry['path']; source = PACKAGE/relative
        content = source.read_bytes()
        if digest(content) != entry['sha256']:
            raise ValueError(f'Bundle checksum mismatch: {relative}')
        target = contained(repo, relative)
        if target.exists():
            if not target.is_file() or target.read_bytes() != content:
                raise ValueError(f'Existing file differs; refusing to overwrite: {relative}')
        else:
            changes[relative] = content; original[relative] = None
    for relative, text in integrations(repo).items():
        before = contained(repo, relative).read_bytes(); after = text.encode()
        if before != after:
            changes[relative] = after; original[relative] = before
    return changes, original

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', type=Path, required=True, help='Existing DamageBDD umbrella repository')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--check', action='store_true', help='Validate without writing (default)')
    mode.add_argument('--apply', action='store_true', help='Apply after validating every destination')
    args = parser.parse_args(); repo = args.repo.resolve()
    try:
        if repo == PACKAGE: raise ValueError('Choose the existing umbrella repository, not this bundle directory.')
        changes, original = plan(repo)
        print(f'{len(changes)} planned file changes; existing divergent files are never overwritten.')
        for relative in sorted(changes): print(('ADD  ' if original[relative] is None else 'EDIT ')+relative)
        if not args.apply:
            print('Dry-run complete. Re-run with --apply to install.'); return
        if not changes:
            print('Already installed.'); return
        # A complete preflight precedes any write. Backup and rollback protect a partial I/O failure.
        backup = Path(tempfile.mkdtemp(prefix='ecai-flow-backup-'))
        for relative, before in original.items():
            if before is not None:
                dest = backup/relative; dest.parent.mkdir(parents=True, exist_ok=True); dest.write_bytes(before)
        written = []
        try:
            for relative, content in changes.items():
                target = contained(repo, relative)
                expected = original[relative]
                actual = target.read_bytes() if target.exists() else None
                if actual != expected: raise ValueError(f'File changed after preflight: {relative}')
                target.parent.mkdir(parents=True, exist_ok=True)
                written.append(relative)
                target.write_bytes(content)
        except Exception:
            for relative in reversed(written):
                target = repo/relative; before = original[relative]
                if before is None: target.unlink(missing_ok=True)
                else: target.write_bytes(before)
            raise
        print(f'Installed. Original integration files backed up to {backup}')
        print('No commands were executed in your repository. Review git diff, then compile and test.')
    except (OSError, ValueError, KeyError) as error:
        parser.exit(1, f'Installation stopped: {error}\n')

if __name__ == '__main__':
    main()
