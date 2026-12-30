"""Shared by the suites of republish-previous.sh: republish-previous.test.sh (the packages and the state that
--prepare leaves), republish-previous-index.test.sh (the index a run is checked against, and the end-to-end run),
republish-previous-record.test.sh (the publication record and the verify mode) and republish-previous-binding.test.sh
(the binding to history and to the bucket).

build(work, root) makes the fixtures of one run: the archive keys, the fake gh and aws on PATH, the reader stand-in,
and run_case, stub_tree and refusal, which run the script over a case directory. It returns the names as a
namespace, so a suite takes them with globals().update(vars(build(work, root))). check(condition, message) counts
each passing case into passed[0].
"""
import fnmatch
import hashlib
import json
import os
import shutil
import subprocess
from pathlib import Path
from types import SimpleNamespace


def sha(data):
    return hashlib.sha256(data).hexdigest()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def make_deb(work, product, version, arch, body):
    tree = work / f'tree-{product}-{version}-{arch}-{sha(body)[:8]}'
    (tree / 'DEBIAN').mkdir(parents=True)
    (tree / 'DEBIAN/control').write_text(
        f'Package: {product}\nVersion: {version}\nArchitecture: {arch}\n'
        'Maintainer: fixture <fixture@test.invalid>\nDescription: fixture\n')
    (tree / 'usr/share/doc' / product).mkdir(parents=True)
    (tree / 'usr/share/doc' / product / 'body').write_bytes(body)
    deb = work / f'{product}_{version}_{arch}-{sha(body)[:8]}.deb'
    subprocess.run(['dpkg-deb', '--root-owner-group', '--build', str(tree), str(deb)],
                   check=True, capture_output=True)
    return deb.read_bytes()


KEYRING_ROW = ('glyndor-archive-keyring', '1.0.0', 'all',
               'pool/main/g/glyndor-archive-keyring/glyndor-archive-keyring_1.0.0_all.deb', 'a' * 64, '1234')


def build(work, root):
    passed = [0]
    def check(condition, message):
        assert condition, message
        passed[0] += 1
        print('ok   ', message, flush=True)

    (work / 'bin').mkdir()
    (work / 'bin/aws').symlink_to(root / 'tests/fixtures/publish/aws.py')
    (work / 'bin/gh').write_text(
        '#!/usr/bin/env python3\n'
        'import fnmatch, json, os, shutil, sys\n'
        'from pathlib import Path\n'
        'args = sys.argv[1:]\n'
        'with open(os.environ["GH_LOG"], "a") as log:\n'
        '    log.write(json.dumps(args) + "\\n")\n'
        'fixture = Path(os.environ["GH_FIXTURE"])\n'
        'def product(args):\n'
        '    return args[args.index("--repo") + 1].split("/", 1)[1]\n'
        'if args[:2] == ["release", "list"]:\n'
        '    if os.environ.get("GH_FAIL_LIST") == product(args): sys.exit(1)\n'
        '    base = fixture / product(args)\n'
        '    for tag in sorted(base.iterdir(), reverse=True) if base.is_dir() else []:\n'
        '        print(tag.name)\n'
        '    sys.exit(0)\n'
        'if args[:2] == ["release", "view"]:\n'
        '    if os.environ.get("GH_FAIL_VIEW") == product(args): sys.exit(1)\n'
        '    for asset in sorted(p for p in (fixture / product(args) / args[2]).iterdir() if not p.name.endswith(".size")):\n'
        '        if ".size" in args[args.index("--jq") + 1]:\n'
        '            sized = asset.parent / (asset.name + ".size")\n'
        '            print(sized.read_text().strip() if sized.exists() else asset.stat().st_size, asset.name)\n'
        '        else:\n'
        '            print(asset.name)\n'
        '    sys.exit(0)\n'
        'if args[:2] == ["release", "download"]:\n'
        '    if os.environ.get("GH_FAIL_DOWNLOAD") == product(args): sys.exit(1)\n'
        '    dest = Path(args[args.index("--dir") + 1])\n'
        '    dest.mkdir(parents=True, exist_ok=True)\n'
        '    patterns = [args[i + 1] for i, a in enumerate(args) if a == "--pattern"]\n'
        '    root = next((p for p in dest.parents if p.name == "candidates"), dest.parent)\n'
        '    held = sum(p.stat().st_size for p in root.rglob("*") if p.is_file()) if root.exists() else 0\n'
        '    with open(os.environ["GH_LOG"], "a") as log:\n'
        '        log.write(json.dumps(["disk-before-download", held]) + "\\n")\n'
        '    for asset in (fixture / product(args) / args[2]).iterdir():\n'
        '        skip = os.environ.get("GH_SKIP", "").split(",")\n'
        '        if any(fnmatch.fnmatchcase(asset.name, p) for p in patterns) and asset.name not in skip:\n'
        '            shutil.copy2(asset, dest / asset.name)\n'
        '    sys.exit(0)\n'
        'print("fake gh: unsupported", args, file=sys.stderr)\n'
        'sys.exit(2)\n')
    (work / 'bin/gh').chmod(0o755)

    def make_key(uid):
        home = work / f'gnupg-{uid}'
        home.mkdir(mode=0o700)
        subprocess.run(['gpg', '--batch', '--quiet', '--passphrase', '', '--quick-generate-key',
                        f'{uid} <{uid}@test.invalid>', 'default', 'default', 'never'],
                       env=dict(os.environ, GNUPGHOME=str(home)), check=True, capture_output=True)
        return home

    KEY_A = make_key('archive-a')
    KEY_B = make_key('archive-b')
    ARCHIVE_PUB = work / 'archive.asc'
    ARCHIVE_PUB.write_bytes(subprocess.run(['gpg', '--batch', '--armor', '--export', 'archive-a'],
                                           env=dict(os.environ, GNUPGHOME=str(KEY_A)), check=True,
                                           capture_output=True).stdout)
    JUNK_PUB = work / 'junk.asc'
    JUNK_PUB.write_text('not a key\n')

    def clearsign(home, uid, body):
        src = work / 'sign-in.txt'
        dst = work / 'sign-out.asc'
        src.write_bytes(body)
        dst.unlink(missing_ok=True)
        subprocess.run(['gpg', '--batch', '--yes', '--quiet', '--pinentry-mode', 'loopback', '--passphrase', '',
                        '--local-user', uid, '--clearsign', '--output', str(dst), str(src)],
                       env=dict(os.environ, GNUPGHOME=str(home)), check=True, capture_output=True)
        return dst.read_bytes()

    def built_at(day):
        body = (f'Origin: Glyndor\nSuite: stable\nDate: {day}\nValid-Until: Thu, 31 Dec 2099 10:00:00 UTC\nSHA256:\n').encode()
        return clearsign(KEY_A, 'archive-a', body)
    served_body = built_at('Wed, 23 Dec 2026 10:00:00 UTC')

    def stanzas(tsv_text):
        """The Packages of an index that the rows describe: the stanzas a publication would have signed."""
        out = ''
        for line in tsv_text.splitlines():
            fields = line.split('\t')
            if len(fields) >= 6:
                p, v, a, path, s, size = fields[:6]
                out += (f'Package: {p}\nVersion: {v}\nArchitecture: {a}\nFilename: {path}\nSize: {size}\n'
                        f'SHA256: {s}\nDescription: fixture\n\n')
        return out.encode()

    # The record reader is a stand-in in every tree these cases run: it answers from the chain the case wrote, or fails.
    # The reader itself is tested by its own suite.
    READER_STAND_IN = ('#!/usr/bin/env bash\n'
                       'printf \'%s\\n\' "$*" >> "$CHAIN_LOG"\n'
                       '[ -z "${CHAIN_FAIL:-}" ] || { echo "::error::cannot list the runs of the publish" >&2; exit 1; }\n'
                       '[ "$#" -eq 5 ] && [ "$1" = --chain ] && [ "$3" = --self ] || exit 2\n'
                       'cp "$CHAIN_FILE" "$5"\n')
    reader_tree = work / 'reader-tree'
    shutil.copytree(root, reader_tree, ignore=shutil.ignore_patterns('.git', 'tests', 'node_modules', 'target'))
    (reader_tree / 'scripts/verify/read-publication-record.sh').write_text(READER_STAND_IN)
    (reader_tree / 'scripts/publish/extra-packages.txt').write_text('')

    def write_asset(release, name, value):
        # value: the bytes; (bytes, advertised size); or ('sparse', size, advertised size), a file of that size with no
        # bytes behind it. The advertised size is what the release reports; the file is what the download delivers.
        if isinstance(value, bytes):
            (release / name).write_bytes(value)
        elif value[0] == 'sparse':
            with open(release / name, 'wb') as f:
                f.truncate(value[1])
            (release / (name + '.size')).write_text(str(value[2]))
        else:
            (release / name).write_bytes(value[0])
            (release / (name + '.size')).write_text(str(value[1]))

    def run_case(name, rows, debs, sigs=True, bucket_index=b'torn index\n', served_sha=None,
                 served_tsv=None, key=True, products='podup epistle', pubkey=None,
                 env_extra=None, args=None, tree=None, wrong_key=False, kept_packages=None,
                 kept_tamper=False, kept_extra=None, kept_from=None, kept_drop=None, chain=None, run='50', self_run='99', tamper=None,
                 reader_fail=False, bucket_missing=False, publish_extra=None, base_url='https://apt.invalid', bucket_files=None):
        """rows: product rows as (product, version, arch, sha) for the manifest;
        debs: {(product, tag): bytes served by the release}. The kept index is signed by the archive key, as the
        keep step would have left it, unless the case says otherwise: bucket_index 'MISSING' is no index in the
        bucket, served_sha 'MISSING' is no sha256 file, served_tsv 'MISSING' is no index file."""
        case = work / name
        case.mkdir()
        previous = case / 'previous'
        previous.mkdir()
        bucket = case / 'bucket'
        (bucket / 'dists/stable').mkdir(parents=True)
        # The objects the bucket holds before the run: bucket_files maps a key to its bytes.
        for key, body in (bucket_files or {}).items():
            (bucket / key).parent.mkdir(parents=True, exist_ok=True)
            (bucket / key).write_bytes(body)
        if served_tsv is None:
            served_tsv = ''.join(
                '\t'.join([p, v, a, f'pool/main/{p[0]}/{p}/{p}_{v}_{a}.deb', s, str(SIZE_OF.get(s, 1))]) + '\n'
                for p, v, a, s in rows)
        indexed = served_tsv if served_tsv not in ('MISSING', 'none\n') else ''.join(
            '\t'.join([p, v, a, f'pool/main/{p[0]}/{p}/{p}_{v}_{a}.deb', s, str(SIZE_OF.get(s, 1))]) + '\n'
            for p, v, a, s in rows)
        if served_tsv != 'MISSING':
            (previous / 'served-index.tsv').write_text(served_tsv)
        kept = previous / 'dists/stable'
        (kept / 'main/binary-amd64').mkdir(parents=True)
        packages = stanzas(indexed if kept_from is None else kept_from) if kept_packages is None else kept_packages
        body = b'Origin: Glyndor\nSuite: stable\nSHA256:\n' + \
            f' {sha(packages)} {len(packages)} main/binary-amd64/Packages\n'.encode()
        if kept_extra is not None:
            body += kept_extra.encode()
        if wrong_key:
            inrelease = clearsign(KEY_B, 'archive-b', body)
        else:
            inrelease = clearsign(KEY_A, 'archive-a', body)
        (kept / 'InRelease').write_bytes(inrelease)
        (kept / 'Release').write_bytes(body)
        (kept / 'Release.gpg').write_bytes(b'gpg fixture')
        (kept / 'main/binary-amd64/Packages').write_bytes(packages + (b'tampered' if kept_tamper else b''))
        if kept_drop:
            (kept / kept_drop).unlink()
        if bucket_index != 'MISSING':
            (bucket / 'dists/stable/InRelease').write_bytes(inrelease if bucket_index is None else bucket_index)
        kept_sha = sha(inrelease)
        if callable(chain):
            chain = chain(kept_sha)
        if chain is None:
            chain = (f'newest 30 2026-11-26T16:00:00Z {kept_sha}\n'
                     f'before 30 2026-11-26T16:00:00Z {kept_sha}\n')
        (case / 'chain').write_text(chain)
        if served_sha != 'MISSING':
            (previous / 'served-inrelease.sha256').write_text(
                (served_sha if served_sha is not None else sha(inrelease)) + '\n')
        fixture = case / 'gh'
        for (product, tag), body_deb in debs.items():
            release = fixture / product / tag
            release.mkdir(parents=True, exist_ok=True)
            if isinstance(body_deb, dict):
                for name_deb, value in body_deb.items():
                    write_asset(release, name_deb, value)
                    if sigs and not name_deb.endswith('.sig') and name_deb + '.sig' not in body_deb:
                        (release / (name_deb + '.sig')).write_bytes(b'not a signature')
                continue
            name_deb = f'{product}_{tag[1:]}_{"amd64" if product != "glyndor-archive-keyring" else "all"}.deb'
            (release / name_deb).write_bytes(body_deb)
            if sigs:
                (release / (name_deb + '.sig')).write_bytes(b'not a signature')
        env = dict(os.environ, PATH=str(work / 'bin') + ':' + os.environ['PATH'],
                   GH_FIXTURE=str(fixture), GH_LOG=str(case / 'gh-log'),
                   AWS_ACCESS_KEY_ID='fixture', AWS_SECRET_ACCESS_KEY='fixture',
                   AWS_ENDPOINT_URL='https://r2.invalid', AWS_DEFAULT_REGION='auto',
                   BUCKET=str(bucket), FAKE_BUCKET=str(bucket), AWS_STATE=str(case / 'state'),
                   AWS_CALLS=str(case / 'aws-calls'), AWS_WRITES=str(case / 'writes'),
                   GH_TOKEN='fixture', GLYNDOR_APT_GPG_PRIVATE_KEY='fixture-not-used',
                   CHAIN_FILE=str(case / 'chain'), CHAIN_LOG=str(case / 'chain-log'))
        if reader_fail:
            env['CHAIN_FAIL'] = '1'
        if not key:
            env.pop('GLYNDOR_APT_GPG_PRIVATE_KEY')
        env.update(env_extra or {})
        if args is None:
            args = ['--previous', str(previous), '--products', products, '--base-url', base_url,
                    '--pubkey', pubkey or str(ARCHIVE_PUB), '--out', str(case / 'out'), '--run', run,
                    '--self', self_run]
        # The two steps of a run: --prepare holds no archive key, --publish holds it, and runs only if prepare passed.
        script = str((tree or reader_tree)) + '/scripts/publish/republish-previous.sh'
        cwd = tree or reader_tree
        state = case / 'state'
        prepare_env = dict(env)
        prepare_env.pop('GLYNDOR_APT_GPG_PRIVATE_KEY', None)
        result = subprocess.run(['bash', script, '--prepare', str(state), *args], cwd=cwd, env=prepare_env,
                                capture_output=True, text=True)
        text = result.stdout + result.stderr
        if result.returncode == 0:
            if tamper is not None:
                tamper(state)
            result = subprocess.run(['bash', script, '--publish', str(state), *args, *(publish_extra or [])], cwd=cwd, env=env,
                                    capture_output=True, text=True)
            text += result.stdout + result.stderr
        gh_log = (case / 'gh-log').read_text() if (case / 'gh-log').exists() else ''
        return result, text, gh_log, case

    podup_body = b'podup as released'
    epistle_body = b'epistle as released'
    podup_deb = make_deb(work, 'podup', '1.2.3', 'amd64', podup_body)
    epistle_deb = make_deb(work, 'epistle', '0.18.0', 'amd64', epistle_body)
    # The sizes the signed index declares are the real ones of the packages it names.
    SIZE_OF = {sha(podup_deb): len(podup_deb), sha(epistle_deb): len(epistle_deb)}
    rows = [('podup', '1.2.3', 'amd64', sha(podup_deb)),
            ('epistle', '0.18.0', 'amd64', sha(epistle_deb))]
    # The manifest of the previous index: its keyring row carries a sha that
    # matches nothing, because the keyring is never downloaded and never compared.
    keyring_row = '\t'.join(KEYRING_ROW) + '\n'
    tsv = keyring_row + ''.join(
        '\t'.join([p, v, a, f'pool/main/{p[0]}/{p}/{p}_{v}_{a}.deb', s, str(SIZE_OF.get(s, 1))]) + '\n' for p, v, a, s in rows)
    served = {('podup', 'v1.2.3'): podup_deb, ('epistle', 'v0.18.0'): epistle_deb}

    KEYRING_TSV = '\t'.join(KEYRING_ROW) + '\n'
    counter = [0]

    keyring_real_deb = work / 'keyring-real.deb'
    keyring_real_deb.write_bytes(make_deb(work, 'glyndor-archive-keyring', '1.0.0', 'all', b'keyring'))
    named_keyring = ": <<'EOF'\nPackage: glyndor-archive-keyring\nEOF\n"
    real_keyring_body = (named_keyring + 'mkdir -p "$1"\ncp "' + str(keyring_real_deb)
                         + '" "$1/glyndor-archive-keyring.deb"\necho "$1/glyndor-archive-keyring.deb"\n')

    def stub_tree(name, verify=0, attest=0, build='ok', publish_yml=None):
        """A copy of the script in a root of its own, with the verifiers and the keyring builder replaced by stubs:
        the script itself is the real one; what it calls after the checks it makes is what a test controls."""
        tree = work / name
        for sub in ('scripts/publish', 'scripts/verify', 'scripts/build', 'keyring'):
            (tree / sub).mkdir(parents=True)
        shutil.copy(root / 'scripts/publish/republish-previous.sh', tree / 'scripts/publish/republish-previous.sh')
        shutil.copy(root / 'scripts/publish/served-index-lib.sh', tree / 'scripts/publish/served-index-lib.sh')
        shutil.copy(root / 'scripts/publish/asset-caps.sh', tree / 'scripts/publish/asset-caps.sh')
        shutil.copy(root / 'scripts/publish/extra-packages.sh', tree / 'scripts/publish/extra-packages.sh')
        # A case writes its own list: the committed one is not what these cases are about.
        (tree / 'scripts/publish/extra-packages.txt').write_text('')
        shutil.copy(root / 'scripts/verify/check-index-baseline.sh', tree / 'scripts/verify/check-index-baseline.sh')
        shutil.copy(root / 'scripts/verify/index-floor.txt', tree / 'scripts/verify/index-floor.txt')
        (tree / '.github/workflows').mkdir(parents=True)
        shutil.copy(root / '.github/workflows/publish.yml', tree / '.github/workflows/publish.yml')
        if publish_yml is not None:
            (tree / '.github/workflows/publish.yml').write_text(publish_yml)
        (tree / 'keyring/glyndor-release-ed25519.b64').write_text('')
        shutil.copy(root / 'keyring/glyndor-apt-key.asc', tree / 'keyring/glyndor-apt-key.asc')

        def stub(path, body):
            (tree / path).write_text('#!/usr/bin/env bash\n' + body)
            (tree / path).chmod(0o755)
        stub('scripts/verify/read-publication-record.sh', READER_STAND_IN[len('#!/usr/bin/env bash\n'):])
        # The build of the index: it writes the index a test names, as the real build writes the one it signs.
        stub('scripts/build/build-repo.sh', 'mkdir -p "$3/dists/stable/main/binary-amd64"\ncp "$BUILT_INRELEASE" "$3/dists/stable/InRelease"\n'
             '[ -z "${BUILT_PACKAGES:-}" ] || cp "$BUILT_PACKAGES" "$3/dists/stable/main/binary-amd64/Packages"\n'
             '[ -z "${BUILT_POOL:-}" ] || while IFS= read -r p; do mkdir -p "$3/$(dirname "$p")"; : > "$3/$p"; done < "$BUILT_POOL"\n')
        stub('scripts/verify/verify-debs.sh', f'exit {verify}\n')
        stub('scripts/verify/verify-attestations.sh', f'exit {attest}\n')
        named = ": <<'EOF'\nPackage: glyndor-archive-keyring\nEOF\n"
        stub('scripts/build/build-keyring.sh', {
            'ok': named + 'mkdir -p "$1"\n: > "$1/glyndor-archive-keyring.deb"\necho "$1/glyndor-archive-keyring.deb"\n',
            # A keyring package that dpkg-deb can read, for the cases that reach the build of the index.
            'real': real_keyring_body,
            'fail': named + 'exit 1\n',
            'silent': named + 'mkdir -p "$1"\n',
            'noname': 'mkdir -p "$1"\n'}[build])
        return tree

    def refusal(what, expect, rc=1, manifest=None, debs=None, served_tsv=None, **kw):
        counter[0] += 1
        result, text, gh_log, case = run_case(f'refusal-{counter[0]:02d}', manifest or rows, served if debs is None else debs,
                                              served_tsv=(tsv if manifest is None else None) if served_tsv is None else served_tsv,
                                              **kw)
        ok = result.returncode == rc and expect in text and not (case / 'out/public').exists()
        check(ok, what if ok else f'{what}: rc={result.returncode}, output ends: {text[-240:]!r}')
    return SimpleNamespace(**{name: value for name, value in locals().items() if not name.startswith("__")})
