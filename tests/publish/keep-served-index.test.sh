#!/usr/bin/env bash
# Exercise keep-served-index.sh against a local model of the bucket. The archive
# key is a throwaway generated here, passed as the public key argument; the bucket
# is read through the fake AWS CLI, so no credentials, sockets or real AWS calls
# are involved, and nothing is written back to the bucket.
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1
cd "$(dirname "$0")/../.."
python3 - <<'PY'
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path.cwd()
passed = 0


def check(condition, message):
    global passed
    assert condition, message
    passed += 1
    print('ok   ', message, flush=True)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def tree(path):
    return {p.relative_to(path).as_posix(): p.read_bytes()
            for p in path.rglob('*') if p.is_file()}


def pool(product, version, arch):
    return f'pool/main/{product[0]}/{product}/{product}_{version}_{arch}.deb'


DEBS = {('podup', '6.1.0', 'amd64'): b'podup amd64 bytes',
        ('podup', '6.1.0', 'arm64'): b'podup arm64 bytes',
        ('epistle', '0.18.0', 'amd64'): b'epistle amd64 bytes'}


def stanza(product, version, arch):
    data = DEBS[(product, version, arch)]
    return (f'Package: {product}\nVersion: {version}\nArchitecture: {arch}\n'
            f'Filename: {pool(product, version, arch)}\nSize: {len(data)}\n'
            f'SHA256: {sha(data)}\nDescription: fixture\n\n')


PACKAGES = {
    'main/binary-amd64/Packages': (stanza('podup', '6.1.0', 'amd64') + stanza('epistle', '0.18.0', 'amd64')).encode(),
    'main/binary-arm64/Packages': stanza('podup', '6.1.0', 'arm64').encode(),
}
PACKAGES['main/binary-amd64/Packages.gz'] = b'gzip fixture amd64'
PACKAGES['main/binary-arm64/Packages.gz'] = b'gzip fixture arm64'
EXPECTED = sorted(line.replace(' ', '\t') for line in [
    f'podup 6.1.0 amd64 {pool("podup", "6.1.0", "amd64")} {sha(DEBS[("podup", "6.1.0", "amd64")])} {len(DEBS[("podup", "6.1.0", "amd64")])}',
    f'epistle 0.18.0 amd64 {pool("epistle", "0.18.0", "amd64")} {sha(DEBS[("epistle", "0.18.0", "amd64")])} {len(DEBS[("epistle", "0.18.0", "amd64")])}',
    f'podup 6.1.0 arm64 {pool("podup", "6.1.0", "arm64")} {sha(DEBS[("podup", "6.1.0", "arm64")])} {len(DEBS[("podup", "6.1.0", "arm64")])}',
])


def release(files):
    lines = ['Origin: Glyndor', 'Suite: stable', 'SHA256:']
    lines += [f' {sha(data)} {len(data)} {path}' for path, data in files.items()]
    return ('\n'.join(lines) + '\n').encode()


with tempfile.TemporaryDirectory() as temp:
    work = Path(temp)
    (work / 'bin').mkdir()
    (work / 'bin/aws').symlink_to(root / 'tests/fixtures/publish/aws.py')
    bucket = work / 'bucket'
    out = work / 'out'
    writes = work / 'writes'
    calls = work / 'aws-calls'

    # Two throwaway keys: A is the archive key the test passes in, B signs a bucket it must refuse.
    homes = {}
    for uid in ('keep-a', 'keep-b'):
        home = work / f'gnupg-{uid}'
        home.mkdir(mode=0o700)
        homes[uid] = home
        subprocess.run(['gpg', '--batch', '--quiet', '--passphrase', '', '--quick-generate-key',
                        f'{uid} <{uid}@test.invalid>', 'default', 'default', 'never'],
                       env=dict(os.environ, GNUPGHOME=str(home)), check=True, capture_output=True)
    pubkey = work / 'archive-key.asc'
    pubkey.write_bytes(subprocess.run(['gpg', '--batch', '--armor', '--export', 'keep-a'],
                                      env=dict(os.environ, GNUPGHOME=str(homes['keep-a'])),
                                      check=True, capture_output=True).stdout)

    def clearsign(uid, body):
        src = work / 'release.txt'
        src.write_bytes(body)
        dst = work / 'InRelease'
        dst.unlink(missing_ok=True)
        subprocess.run(['gpg', '--batch', '--yes', '--quiet', '--pinentry-mode', 'loopback', '--passphrase', '',
                        '--local-user', uid, '--clearsign', '--output', str(dst), str(src)],
                       env=dict(os.environ, GNUPGHOME=str(homes[uid])), check=True, capture_output=True)
        return dst.read_bytes()

    def build_bucket(signer='keep-a', tamper=None, packages=PACKAGES, body=None):
        for directory in (bucket, out):
            shutil.rmtree(directory, ignore_errors=True)
        bucket.mkdir()
        body = release(packages) if body is None else body
        files = {'dists/stable/Release': body,
                 'dists/stable/InRelease': clearsign(signer, body),
                 'dists/stable/Release.gpg': b'gpg fixture'}
        files.update({f'dists/stable/{k}': v for k, v in packages.items()})
        if tamper:
            files[tamper[0]] = tamper[1]
        for key, data in files.items():
            target = bucket / key
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)

    def run(keep_endpoint=True):
        for name in ('aws-calls', 'writes'):
            (work / name).unlink(missing_ok=True)
        env = dict(os.environ, PATH=str(work / 'bin') + ':' + os.environ['PATH'],
                   AWS_ACCESS_KEY_ID='fixture', AWS_SECRET_ACCESS_KEY='fixture',
                   BUCKET=str(bucket), FAKE_BUCKET=str(bucket), AWS_STATE=str(work / 'state'),
                   AWS_CALLS=str(calls), AWS_WRITES=str(writes))
        if keep_endpoint:
            env['AWS_ENDPOINT_URL'] = 'https://r2.invalid'
        else:
            env.pop('AWS_ENDPOINT_URL', None)
        return subprocess.run(['bash', 'scripts/publish/keep-served-index.sh', str(out), str(pubkey)],
                              cwd=root, env=env, capture_output=True, text=True)

    def combined(result):
        return result.stdout + result.stderr

    def unkept(result, reason):
        """The served index is not kept: a warning names the reason, served-index.tsv says none, and the run succeeds."""
        return (result.returncode == 0 and 'the served index cannot be kept' in combined(result) and reason in combined(result)
                and (out / 'served-index.tsv').read_text() == 'none\n'
                and not (out / 'served-inrelease.sha256').exists())

    # 1. A signed bucket: the index, every file it declares and the manifest are kept.
    build_bucket()
    result = run()
    kept = sorted(line for line in (out / 'served-index.tsv').read_text().splitlines() if line)
    served = {k[len('dists/stable/'):]: v for k, v in tree(bucket).items() if k.startswith('dists/stable/')}
    check(result.returncode == 0 and kept == EXPECTED and tree(out / 'dists/stable') == {k: v for k, v in served.items() if k not in ('Release', 'Release.gpg')}
          and (out / 'served-inrelease.sha256').read_text().strip() == sha(served['InRelease'])
          and 'kept the served index: 3 package(s), 4 index file(s)' in result.stdout,
          'a signed bucket keeps the index, the declared files and the package manifest')

    # 2. A declared Packages file whose bytes differ from the signed index is refused.
    build_bucket(tamper=('dists/stable/main/binary-amd64/Packages',
                         PACKAGES['main/binary-amd64/Packages'].replace(b'Package: podup', b'Package: pOdup', 1)))
    result = run()
    check(unkept(result, 'hash mismatch: main/binary-amd64/Packages'),
          'an index file that does not match the signed index is not kept; the publication goes on with none')

    # 3. An InRelease that the archive key does not verify is refused.
    build_bucket(signer='keep-b')
    result = run()
    check(result.returncode == 1 and 'does not verify against the archive key' in combined(result)
          and not (out / 'served-index.tsv').exists() and not (out / 'served-inrelease.sha256').exists(),
          'an InRelease whose signature does not verify is refused, and no served index is written')

    # 4. A bucket with no index is a first publication: "none", and the run succeeds.
    shutil.rmtree(bucket, ignore_errors=True)
    bucket.mkdir()
    shutil.rmtree(out, ignore_errors=True)
    result = run()
    check(result.returncode == 0 and 'no index is served yet' in result.stdout
          and (out / 'served-index.tsv').read_text() == 'none\n',
          'a bucket with no index writes none and exits 0')

    # 5. A run without AWS_ENDPOINT_URL is refused before the bucket is read.
    build_bucket()
    result = run(keep_endpoint=False)
    check(result.returncode == 1 and '::error::AWS_ENDPOINT_URL is not configured.' in combined(result)
          and not calls.exists(),
          'a missing AWS_ENDPOINT_URL is refused before any call to the bucket')

    # 6. A successful run writes nothing to the bucket: no upload, no delete, the same bytes.
    build_bucket()
    before = tree(bucket)
    result = run()
    check(result.returncode == 0 and tree(bucket) == before and not writes.exists(),
          'the bucket is not written: no upload or delete, and the same objects after the run')

    def invoke(args, **changes):
        """The script with other arguments or environment, against the bucket as built last."""
        for name in ('aws-calls', 'writes'):
            (work / name).unlink(missing_ok=True)
        env = dict(os.environ, PATH=str(work / 'bin') + ':' + os.environ['PATH'],
                   AWS_ACCESS_KEY_ID='fixture', AWS_SECRET_ACCESS_KEY='fixture',
                   AWS_ENDPOINT_URL='https://r2.invalid', BUCKET=str(bucket), FAKE_BUCKET=str(bucket),
                   AWS_STATE=str(work / 'state'), AWS_CALLS=str(calls), AWS_WRITES=str(writes))
        for name, value in changes.items():
            if value is None:
                env.pop(name, None)
            else:
                env[name] = value
        return subprocess.run(['bash', 'scripts/publish/keep-served-index.sh', *args],
                              cwd=root, env=env, capture_output=True, text=True)

    # 8. No arguments: the usage, at once, with status 2 and no call to the bucket.
    build_bucket()
    result = invoke([])
    check(result.returncode == 2 and 'usage: keep-served-index.sh <out-dir>' in combined(result)
          and not calls.exists(), 'without an output directory the script prints its usage and exits 2')

    # 9. A public key that is not there is refused before the bucket is read.
    result = invoke([str(out), str(work / 'no-such-key.asc')])
    check(result.returncode == 1 and 'archive public key' in combined(result) and 'not found' in combined(result)
          and not calls.exists(), 'a public key that is not there is refused before the bucket is read')

    # 10. An AWS CLI too old to read AWS_ENDPOINT_URL is refused.
    result = invoke([str(out), str(pubkey)], FAKE_AWS_VERSION='aws-cli/1.28.0')
    check(result.returncode == 1 and 'does not read AWS_ENDPOINT_URL' in combined(result),
          'an AWS CLI that does not read the endpoint from the environment is refused')

    # 11. AWS_ENDPOINT_URL_S3 would decide the endpoint instead, and is refused.
    result = invoke([str(out), str(pubkey)], AWS_ENDPOINT_URL_S3='https://other.invalid')
    check(result.returncode == 1 and 'AWS_ENDPOINT_URL_S3 is set' in combined(result),
          'a second endpoint variable that would decide the endpoint is refused')

    # 12. A download that fails is refused: the first object asked for is the InRelease.
    result = invoke([str(out), str(pubkey)], FAIL_DOWNLOAD='1')
    check(unkept(result, 'dists/stable/InRelease cannot be downloaded'),
          'an InRelease that the bucket does not give is not kept, and the publication goes on with none')

    # 13. A bucket that cannot be listed is refused, and nothing is written.
    build_bucket()
    shutil.rmtree(bucket)
    result = invoke([str(out), str(pubkey)])
    check(result.returncode == 1 and 'could not list the bucket' in combined(result) and not writes.exists(),
          'a bucket that cannot be listed is refused')

    # 14. A public key that gpg cannot import is refused.
    junk = work / 'junk.asc'
    junk.write_text('not a key\n')
    build_bucket()
    result = invoke([str(out), str(junk)])
    check(result.returncode == 1 and 'could not import the archive public key' in combined(result),
          'a public key that cannot be imported is refused')

    # 15. A signed index that declares a path out of the archive is refused before anything is downloaded from it.
    body = release(PACKAGES) + b' ' + sha(b'x').encode() + b' 1 ../evil\n'
    build_bucket(body=body)
    result = invoke([str(out), str(pubkey)])
    check(unkept(result, 'not a plain relative path: ../evil'),
          'a signed index that declares a path that climbs out of the archive is not kept')

    # 16. A declared path with characters outside the plain set is refused.
    body = release(PACKAGES) + b' ' + sha(b'x').encode() + b' 1 main/bin%x\n'
    build_bucket(body=body)
    result = invoke([str(out), str(pubkey)])
    check(unkept(result, 'unexpected characters: main/bin%x'),
          'a signed index that declares a path with unexpected characters is not kept')

    # 17. A file whose size differs from the signed index is refused.
    gz = PACKAGES['main/binary-amd64/Packages.gz']
    body = release(PACKAGES).replace(f' {sha(gz)} {len(gz)} main/binary-amd64/Packages.gz'.encode(),
                                     f' {sha(gz)} {len(gz) + 1} main/binary-amd64/Packages.gz'.encode())
    build_bucket(body=body)
    result = invoke([str(out), str(pubkey)])
    check(unkept(result, 'size mismatch: main/binary-amd64/Packages.gz'),
          'a file whose size differs from the signed index is not kept, and the publication goes on')

    # 18. A signed Packages file with a stanza that has no Size is refused: the package set cannot be read.
    arm = PACKAGES['main/binary-arm64/Packages']
    bad = dict(PACKAGES)
    bad['main/binary-arm64/Packages'] = b'Package: podup\nVersion: 6.1.0\nArchitecture: arm64\n' \
        b'Filename: pool/main/p/podup/podup_6.1.0_arm64.deb\nSHA256: ' + sha(b'x').encode() + b'\n\n'
    build_bucket(packages=bad)
    result = invoke([str(out), str(pubkey)])
    check(unkept(result, 'could not read main/binary-arm64/Packages')
          and arm != bad['main/binary-arm64/Packages'], 'a signed Packages file whose stanza lacks its size is not kept')

    # 19-21. A component that starts with a dash or a dot, or that is '..' in the middle of a path, is refused.
    for label, declared, expect in (
            ('a declared path with a component that starts with a dash', 'main/-x', 'starts with a dot or a dash: main/-x'),
            ('a declared path with a component that starts with a dot', 'main/.x', 'starts with a dot or a dash: main/.x'),
            ('a declared path with .. in the middle', 'main/../x', 'not a plain relative path: main/../x')):
        body = release(PACKAGES) + b' ' + sha(b'x').encode() + b' 1 ' + declared.encode() + b'\n'
        build_bucket(body=body)
        result = invoke([str(out), str(pubkey)])
        check(unkept(result, expect), 'the signed index is not kept, and the publication goes on: ' + label)

    # A declared file that the bucket does not hold is not kept either, and a file the signature does not declare is
    # never asked for: the bucket is listed by the signature's own list.
    build_bucket()
    (bucket / 'dists/stable/main/binary-arm64/Packages.gz').unlink()
    result = invoke([str(out), str(pubkey)])
    check(unkept(result, 'main/binary-arm64/Packages.gz is declared by the signed index but cannot be downloaded'),
          'a file the signed index declares that the bucket does not hold is not kept, and the publication goes on')

    # Only the InRelease is read: a bucket that holds it alone is kept, and so is one without Release or Release.gpg,
    # which nothing reads. A bucket with other index files but no InRelease is not kept, and the publication goes on.
    build_bucket()
    (bucket / 'dists/stable/Release').unlink()
    (bucket / 'dists/stable/Release.gpg').unlink()
    result = invoke([str(out), str(pubkey)])
    check(result.returncode == 0 and 'kept the served index' in combined(result)
          and (out / 'served-index.tsv').read_text().count('\n') == 3,
          'a bucket without Release or Release.gpg is kept: they are not read')

    build_bucket()
    (bucket / 'dists/stable/InRelease').unlink()
    result = invoke([str(out), str(pubkey)])
    check(unkept(result, 'dists/stable/InRelease is not in the bucket, but other files of the index are'),
          'a bucket with other index files and no InRelease is not kept, and the publication goes on')

print(f'{passed} passed, 0 failed')
print(f'DONE keep-served-index.test.sh {passed} 0')
PY
