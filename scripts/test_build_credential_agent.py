#!/usr/bin/env python3
"""Regression tests for stable ZeroWorkCredentials cache reuse."""
import hashlib
import json
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_credential_agent as agent
import macos_signing


def _make_app(root, name):
    app = Path(root) / name
    plist = app / 'Contents/Info.plist'
    plist.parent.mkdir(parents=True, exist_ok=True)
    plist.write_bytes(plistlib.dumps({'CFBundleIdentifier': 'com.zerowork.app.test'}))
    return app


def _sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def main():
    identity = macos_signing.resolve()
    identifier = 'com.zerowork.app.test'
    full_identifier = identifier + '.credentials'

    with tempfile.TemporaryDirectory(prefix='zerowork-agent-cache-test-') as tmp:
        cache_dir = Path(tmp) / 'cache'

        # 1. Cold build compiles, signs, populates cache, and passes strict verification.
        app1 = _make_app(tmp, 'First.app')
        helper1 = agent.build(app1, identifier, identity, cache_dir=cache_dir)
        assert helper1.is_file()
        assert plistlib.loads((app1 / 'Contents/Info.plist').read_bytes())['ZeroWorkCredentialAgent'] is True
        sha1 = _sha256(helper1)
        info1 = agent._codesign_info(helper1)
        assert info1 and info1['identifier'] == full_identifier
        cached_bins = list(cache_dir.glob('ZeroWorkCredentials-*'))
        cached_bins = [p for p in cached_bins if p.suffix != '.json']
        assert len(cached_bins) == 1
        meta_path = cached_bins[0].with_suffix('.json')
        assert meta_path.is_file()
        meta = json.loads(meta_path.read_text())
        assert meta['binary_sha256'] == sha1
        assert meta['cdhash'] == info1['cdhash']
        assert meta['identifier'] == full_identifier
        assert meta['identity'] == identity.upper()
        print('PASS: cold build compiles, signs, and populates cache')

        # 2. Second build reuses cached binary without invoking clang or codesign --force.
        app2 = _make_app(tmp, 'Second.app')
        real_run = subprocess.run

        def guarded_run(args, *a, **kw):
            joined = ' '.join(str(x) for x in args)
            if 'clang' in joined or '--force' in args:
                raise AssertionError(f'Unexpected rebuild on cache hit: {joined}')
            return real_run(args, *a, **kw)

        agent.subprocess.run = guarded_run
        try:
            helper2 = agent.build(app2, identifier, identity, cache_dir=cache_dir)
        finally:
            agent.subprocess.run = real_run
        assert _sha256(helper2) == sha1
        assert agent._codesign_info(helper2)['cdhash'] == info1['cdhash']
        print('PASS: cache hit reuses exact signed binary without invoking clang or codesign --force')

        # 3. Changing source hash invalidates cache and triggers a fresh compile.
        app3 = _make_app(tmp, 'Third.app')
        real_source_sha256 = agent.source_sha256
        seen_clang = []

        def tracking_run(args, *a, **kw):
            if any('clang' in str(x) for x in args):
                seen_clang.append(list(args))
            return real_run(args, *a, **kw)

        agent.source_sha256 = lambda *a, **kw: 'f' * 64
        agent.subprocess.run = tracking_run
        try:
            helper3 = agent.build(app3, identifier, identity, cache_dir=cache_dir)
        finally:
            agent.source_sha256 = real_source_sha256
            agent.subprocess.run = real_run
        assert len(seen_clang) == 1
        assert agent._codesign_info(helper3)['identifier'] == full_identifier
        print('PASS: source hash change invalidates cache and recompiles')

        # 4. Tampering with the cached binary forces validation failure and rebuild.
        orig_cache_bin = cached_bins[0]
        orig_cache_bin.write_bytes(orig_cache_bin.read_bytes() + b'tampered')
        app4 = _make_app(tmp, 'Fourth.app')
        seen_clang.clear()
        agent.subprocess.run = tracking_run
        try:
            helper4 = agent.build(app4, identifier, identity, cache_dir=cache_dir)
        finally:
            agent.subprocess.run = real_run
        assert len(seen_clang) == 1
        assert real_run(['/usr/bin/codesign', '--verify', '--strict', str(helper4)]).returncode == 0
        assert agent._codesign_info(helper4)['identifier'] == full_identifier
        assert _sha256(orig_cache_bin) == _sha256(helper4)
        print('PASS: tampered cache binary fails verification and rebuilds cleanly')

        # 5. rebuild=True forces rebuild even when cache is valid.
        app5 = _make_app(tmp, 'Fifth.app')
        seen_clang.clear()
        agent.subprocess.run = tracking_run
        try:
            helper5 = agent.build(app5, identifier, identity, rebuild=True, cache_dir=cache_dir)
        finally:
            agent.subprocess.run = real_run
        assert len(seen_clang) == 1
        assert real_run(['/usr/bin/codesign', '--verify', '--strict', str(helper5)]).returncode == 0
        print('PASS: rebuild=True forces fresh compile and signature refresh')

    print('All build_credential_agent cache tests passed')


if __name__ == '__main__':
    main()
