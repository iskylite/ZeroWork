#!/usr/bin/env python3
"""Build or reuse the stable signed Keychain agent independently of the app build."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
CACHE_DIR = Path.home() / 'Library/Application Support/com.zerowork.signing/credential-agent-cache'
SOURCE_FILES = (
    'src/platform/macos_credential_agent.m',
    'src/platform/macos_credentials.m',
    'src/platform/credential_agent_protocol.h',
)
COMPILER_SPEC = 'arm64-apple-macos13.0|-Os|-Wall -Wextra -Werror|-framework Security -framework CoreFoundation'


def source_sha256(sources=SOURCE_FILES, root=ROOT):
    digest = hashlib.sha256()
    spec = COMPILER_SPEC.encode()
    digest.update(len(spec).to_bytes(8, 'big'))
    digest.update(spec)
    for rel in sorted(sources):
        path = Path(root) / rel
        rel_bytes = rel.encode()
        data = path.read_bytes()
        digest.update(len(rel_bytes).to_bytes(8, 'big'))
        digest.update(rel_bytes)
        digest.update(len(data).to_bytes(8, 'big'))
        digest.update(data)
    return digest.hexdigest()


def _file_sha256(path):
    digest = hashlib.sha256()
    with Path(path).open('rb') as handle:
        for chunk in iter(lambda: handle.read(65536), b''):
            digest.update(chunk)
    return digest.hexdigest()


def _codesign_info(path):
    result = subprocess.run(
        ['/usr/bin/codesign', '-dvvv', str(path)],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if result.returncode != 0:
        return None
    output = result.stdout + '\n' + result.stderr
    ident_match = re.search(r'^Identifier=(.+)$', output, re.M)
    cdhash_match = re.search(r'^CDHash=([0-9a-fA-F]+)$', output, re.M)
    if not ident_match or not cdhash_match:
        return None
    return {
        'identifier': ident_match.group(1).strip(),
        'cdhash': cdhash_match.group(1).strip().lower(),
    }


def _atomic_write_bytes(target, data, mode):
    target = Path(target)
    fd, temp_name = tempfile.mkstemp(prefix=f'.{target.name}.', dir=str(target.parent))
    temp_path = Path(temp_name)
    try:
        with os.fdopen(fd, 'wb') as handle:
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(temp_path, mode)
        os.replace(temp_path, target)
    except Exception:
        temp_path.unlink(missing_ok=True)
        raise


def _cache_paths(cache_dir, src_hash, identifier, identity):
    key = hashlib.sha256(f'{src_hash}:{identifier}:{identity.upper()}'.encode()).hexdigest()[:24]
    return (
        cache_dir / f'ZeroWorkCredentials-{key}',
        cache_dir / f'ZeroWorkCredentials-{key}.json',
    )


def _valid_cached_artifact(cached_bin, cached_meta, src_hash, full_identifier, identity):
    if not cached_bin.is_file() or not cached_meta.is_file():
        return False
    try:
        meta = json.loads(cached_meta.read_text())
    except (OSError, ValueError):
        return False
    if (
        not isinstance(meta, dict)
        or meta.get('source_sha256') != src_hash
        or meta.get('identifier') != full_identifier
        or str(meta.get('identity', '')).upper() != identity.upper()
        or not isinstance(meta.get('binary_sha256'), str)
        or not isinstance(meta.get('cdhash'), str)
    ):
        return False
    if _file_sha256(cached_bin) != meta['binary_sha256']:
        return False
    verify = subprocess.run(
        ['/usr/bin/codesign', '--verify', '--strict', str(cached_bin)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    if verify.returncode != 0:
        return False
    info = _codesign_info(cached_bin)
    if not info:
        return False
    return info['identifier'] == full_identifier and info['cdhash'] == meta['cdhash'].lower()


def build(app, identifier, identity, *, rebuild=False, cache_dir=None):
    app = Path(app)
    plist = app / 'Contents/Info.plist'
    info = plistlib.loads(plist.read_bytes())
    info['ZeroWorkCredentialAgent'] = True
    plist.write_bytes(plistlib.dumps(info))
    helper = app / 'Contents/Helpers/ZeroWorkCredentials'
    helper.parent.mkdir(parents=True, exist_ok=True)

    full_identifier = identifier + '.credentials'
    src_hash = source_sha256()
    target_cache = Path(cache_dir) if cache_dir is not None else CACHE_DIR
    cached_bin, cached_meta = _cache_paths(target_cache, src_hash, full_identifier, identity)

    if not rebuild and _valid_cached_artifact(cached_bin, cached_meta, src_hash, full_identifier, identity):
        shutil.copy2(cached_bin, helper)
        os.chmod(helper, 0o755)
        subprocess.run(['/usr/bin/codesign', '--verify', '--strict', str(helper)], check=True)
        return helper

    subprocess.run([
        '/usr/bin/xcrun', 'clang', '-target', 'arm64-apple-macos13.0', '-Os',
        '-Wall', '-Wextra', '-Werror', str(ROOT / 'src/platform/macos_credential_agent.m'),
        '-framework', 'Security', '-framework', 'CoreFoundation', '-o', str(helper),
    ], check=True)
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', identity,
                    '--identifier', full_identifier, str(helper)], check=True)
    subprocess.run(['/usr/bin/codesign', '--verify', '--strict', str(helper)], check=True)

    signed_info = _codesign_info(helper)
    if not signed_info or signed_info['identifier'] != full_identifier:
        raise RuntimeError('Failed to read signed ZeroWorkCredentials metadata')

    target_cache.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(target_cache, 0o700)
    metadata = {
        'source_sha256': src_hash,
        'identifier': full_identifier,
        'identity': identity.upper(),
        'binary_sha256': _file_sha256(helper),
        'cdhash': signed_info['cdhash'],
    }
    _atomic_write_bytes(cached_bin, helper.read_bytes(), 0o755)
    _atomic_write_bytes(cached_meta, (json.dumps(metadata, sort_keys=True, indent=2) + '\n').encode(), 0o600)
    return helper


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path)
    parser.add_argument('--identifier', required=True)
    parser.add_argument('--identity', required=True)
    parser.add_argument('--rebuild', action='store_true', help='Ignore cache and recompile/re-sign ZeroWorkCredentials')
    parser.add_argument('--cache-dir', type=Path, default=None, help='Override credential agent cache directory')
    args = parser.parse_args()
    build(args.app, args.identifier, args.identity, rebuild=args.rebuild, cache_dir=args.cache_dir)
