#!/usr/bin/env bash
# The index a run is checked against, and what it names: the dates of the index being built against the one the
# archive serves, served-index.tsv and the kept index (its signature, its declared files and paths, the roster),
# the keyring builder, and the end-to-end run of the keep step and the recovery over a signed bucket. Every case
# stops before anything is downloaded, built or uploaded, so before the signing key is used. The fakes are the
# ones of republish-previous.test.sh. The other parts are republish-previous.test.sh and
# republish-previous-record.test.sh; the fixtures are in tests/fixtures/publish/republish_harness.py.
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1
python3 - <<'PY'
import os
import subprocess
import sys
import tempfile
from pathlib import Path

root = Path.cwd()
sys.path.insert(0, str(root / 'tests/fixtures/publish'))
from republish_harness import build, make_deb, sha

with tempfile.TemporaryDirectory() as temp:
    work = Path(temp)
    globals().update(vars(build(work, root)))

    # 15. The index this recovery built must be newer than the one the archive serves; otherwise nothing is uploaded, unless
    #     the one the archive serves is dated ahead of the clock, which the cases below cover.
    for label, day, expect_refusal in (('older', 'Tue, 22 Dec 2026 10:00:00 UTC', True),
                                       ('newer', 'Thu, 24 Dec 2026 10:00:00 UTC', False)):
        built = work / f'built-{label}'
        built.write_bytes(built_at(day))
        result, text, gh_log, case = run_case(f'date-{label}', rows, served, served_tsv=tsv, bucket_index=served_body,
                                              env_extra={'BUILT_INRELEASE': str(built), 'INDEX_NOW': '1800000000'},
                                              tree=stub_tree(f'tree-date-{label}', build='real'))
        refused = 'the index this recovery built is not newer than the index the archive serves' in text
        if expect_refusal:
            check(result.returncode == 1 and refused and not (case / 'writes').exists()
                  and 'this run did not publish an index that is not newer than the one being served: `accept_old_index` is not an input of this workflow; publish forward instead' in text,

                  'an index built older than the one the archive serves is refused before anything is uploaded')
        else:
            check(not refused and 'build-installers.sh' in text,
                  'an index built newer than the one the archive serves goes on to the upload')
    # The index built must verify, must not be the one served, and the one served must have a Date the check can read.
    built_bad = work / 'built-unsigned'
    built_bad.write_bytes(b'not signed\n')
    result, text, gh_log, case = run_case('date-unsigned', rows, served, served_tsv=tsv, bucket_index=served_body,
                                          env_extra={'BUILT_INRELEASE': str(built_bad), 'INDEX_NOW': '1800000000'},
                                          tree=stub_tree('tree-date-unsigned', build='real'))
    check(result.returncode == 1 and 'the index this recovery built does not verify against the archive key' in text
          and not (case / 'writes').exists(),
          'an index built that does not verify with the archive key is refused before anything is uploaded')
    same = work / 'built-same'
    same.write_bytes(served_body)
    result, text, gh_log, case = run_case('date-same', rows, served, served_tsv=tsv, bucket_index=served_body,
                                          env_extra={'BUILT_INRELEASE': str(same), 'INDEX_NOW': '1800000000'},
                                          tree=stub_tree('tree-date-same', build='real'))
    check(result.returncode == 1 and 'the index this recovery built is the index the archive serves' in text
          and not (case / 'writes').exists() and 'this run did not publish an index that is not newer than the one being served: `accept_old_index` is not an input of this workflow; publish forward instead' in text,
          'an index built that is the one the archive serves is refused before anything is uploaded')
    undated = clearsign(KEY_A, 'archive-a', b'Origin: Glyndor\nSuite: stable\nDate: not a date\nValid-Until: Thu, 31 Dec 2099 10:00:00 UTC\nSHA256:\n')
    newer = work / 'built-for-undated'
    newer.write_bytes(built_at('Fri, 15 Jan 2027 08:00:00 UTC'))
    result, text, gh_log, case = run_case('date-undated', rows, served, served_tsv=tsv, bucket_index=undated,
                                          env_extra={'BUILT_INRELEASE': str(newer), 'INDEX_NOW': '1800000000'},
                                          tree=stub_tree('tree-date-undated', build='real'))
    check('is not used as the baseline' in text and 'cannot be read' in text and 'build-installers.sh' in text
          and 'not newer than the index the archive serves' not in text,
          'a served index whose Date cannot be read is not a baseline: a notice says so, and the recovery goes on')
    # A served index dated ahead of this clock is not a baseline: a notice says how far ahead, and the recovery goes on.
    # Every date of these cases is derived from the injected clock, NOW_EPOCH, which is also INDEX_NOW.
    from email.utils import formatdate
    NOW_EPOCH = 1800000000
    def at(offset):
        return formatdate(NOW_EPOCH + offset, usegmt=True)
    def case_ahead(label, served_offset, built_offset, expect_refusal, notice):
        served_index = clearsign(KEY_A, 'archive-a', (f'Origin: Glyndor\nSuite: stable\nDate: {at(served_offset)}\n'
                                                 'Valid-Until: Thu, 31 Dec 2099 10:00:00 UTC\nSHA256:\n').encode())
        built = work / f'built-ahead-{label}'
        built.write_bytes(built_at(at(built_offset)))
        result, text, gh_log, case = run_case(f'ahead-{label}', rows, served, served_tsv=tsv, bucket_index=served_index,
                                              env_extra={'BUILT_INRELEASE': str(built), 'INDEX_NOW': str(NOW_EPOCH)},
                                              tree=stub_tree(f'tree-ahead-{label}', build='real'))
        refused = 'not newer than the index the archive serves' in text
        # Without a notice, the served index is not ahead of the clock and is read: nothing about the baseline is said.
        noticed = 'is not used as the baseline' in text
        if notice is None:
            notice_ok = not noticed
        else:
            notice_ok = notice in text
        ok = (refused == expect_refusal) and notice_ok and ('build-installers.sh' in text or refused)
        check(ok, label)
    case_ahead('one-day', 86400, 0, False,
               '::notice::the index the archive serves is dated 86400 seconds ahead of this clock; it is not used as the baseline, and the index this recovery publishes will be dated before the one it replaces')
    case_ahead('one-second', 1, 0, False,
               '::notice::the index the archive serves is dated 1 seconds ahead of this clock')
    case_ahead('equal-now-built-older', 0, -1, True, None)
    case_ahead('one-behind-built-now', -1, 0, False, None)

    def row(p, v, a, s, size='1'):
        return '\t'.join([p, v, a, f'pool/main/{p[0]}/{p}/{p}_{v}_{a}.deb', s, size]) + '\n'

    ok_podup = row('podup', '1.2.3', 'amd64', sha(podup_deb))
    ok_epistle = row('epistle', '0.18.0', 'amd64', sha(epistle_deb))
    # served-index.tsv is a convenience: without it the rows come from the signed index, and the run goes on to the releases.
    counter[0] += 1
    result, text, gh_log, case = run_case(f'refusal-{counter[0]:02d}', rows, served, served_tsv='MISSING')
    check('"release", "list"' in gh_log and '"Glyndor/podup"' in gh_log
          and 'served-index.tsv' not in text and not (case / 'out/public').exists(),
          'without served-index.tsv the rows are read from the signed index, and the run goes on to the releases')
    # An artifact whose served-index.tsv names another package, or another sha256, than the signed index does is refused.
    refusal('a served-index.tsv that names another package than the signed index is refused',
            'served-index.tsv does not match the signed index it was kept from',
            served_tsv=tsv.replace('podup\t1.2.3', 'podux\t1.2.3'), kept_from=tsv)
    refusal('a served-index.tsv that names another sha256 than the signed index is refused',
            'served-index.tsv does not match the signed index it was kept from',
            served_tsv=tsv.replace(sha(podup_deb), sha(b'other')), kept_from=tsv)
    refusal('a public key that is not there is refused', 'archive public key no-such.asc not found',
            pubkey='no-such.asc')
    refusal('a product named twice in --products is refused', 'podup is named twice in --products',
            products='podup podup epistle')
    refusal('an index line with five fields is refused', 'served-index.tsv does not match the signed index it was kept from',
            served_tsv=KEYRING_TSV + '\t'.join(['podup', '1.2.3', 'amd64', 'pool/main/p/podup/podup_1.2.3_amd64.deb',
                                                 sha(podup_deb)]) + '\n' + ok_epistle)
    refusal('an architecture that is not served is refused', 'with an architecture that is not served: i386',
            served_tsv=KEYRING_TSV + row('podup', '1.2.3', 'i386', sha(podup_deb)) + ok_epistle)
    refusal('a name that is not a Debian name is refused', 'not a Debian name: Podup',
            served_tsv=KEYRING_TSV + row('Podup', '1.2.3', 'amd64', sha(podup_deb)) + ok_epistle)
    refusal('a version that is not a Debian version is refused', 'a version that is not a Debian version: x',
            served_tsv=KEYRING_TSV + row('podup', 'x', 'amd64', sha(podup_deb)) + ok_epistle)
    refusal('a pool path that climbs out of pool/ is refused', 'climbs out of pool/',
            served_tsv=KEYRING_TSV + '\t'.join(['podup', '1.2.3', 'amd64', 'pool/../x.deb', sha(podup_deb), '1']) + '\n'
            + ok_epistle)
    refusal('a sha256 that is not one is refused', 'a sha256 that is not one: zz',
            served_tsv=KEYRING_TSV + row('podup', '1.2.3', 'amd64', 'zz') + ok_epistle)
    refusal('a size that is not a number is refused', 'a size that is not a number: abc',
            served_tsv=KEYRING_TSV + row('podup', '1.2.3', 'amd64', sha(podup_deb), size='abc') + ok_epistle)
    refusal('a product the --products do not name is refused', 'the roster changed since that publication: the previous index holds other, which is not in --products; the recovery has to wait until the roster is the one that index held, or the bad publication is corrected by publishing forward',
            served_tsv=tsv + row('other', '1.0', 'amd64', sha(b'x')))
    refusal('a product with two versions is refused', 'names podup twice with different versions',
            served_tsv=tsv + row('podup', '1.2.4', 'amd64', sha(b'y')))
    refusal('a product and architecture named twice is refused', 'names podup amd64 twice',
            served_tsv=tsv + row('podup', '1.2.3', 'amd64', sha(b'other copy')))
    refusal('a product with no row in the index is refused', 'the roster changed since that publication: --products names podman, which the previous index does not hold; the recovery has to wait until the roster is the one that index held, or the bad publication is corrected by publishing forward',
            products='podup epistle podman')
    refusal('releases that cannot be listed are refused', 'could not list the releases of Glyndor/epistle',
            env_extra={'GH_FAIL_LIST': 'epistle'})
    refusal('assets that cannot be listed are refused', 'could not list the assets of Glyndor/epistle',
            env_extra={'GH_FAIL_VIEW': 'epistle'})
    refusal('packages that cannot be downloaded are refused', 'could not download the packages of Glyndor/epistle',
            env_extra={'GH_FAIL_DOWNLOAD': 'epistle'})
    refusal('a package the download did not deliver is refused', 'no release of Glyndor/epistle carries the bytes the signed index names for epistle 0.18.0 (tried 1 candidates)',
            env_extra={'GH_SKIP': 'epistle_0.18.0_amd64.deb'})
    refusal('no arguments print the usage and exit 2', 'usage: republish-previous.sh --prepare', rc=2, args=[])

    refusal('a pool path with a component that starts with a dash is refused',
            'a pool path with a component that starts with a dot or a dash: pool/-x/podup_1.2.3_amd64.deb',
            served_tsv=KEYRING_TSV + '\t'.join(['podup', '1.2.3', 'amd64', 'pool/-x/podup_1.2.3_amd64.deb', sha(podup_deb), '1']) + '\n' + ok_epistle)
    refusal('a pool path with a component that starts with a dot is refused',
            'a pool path with a component that starts with a dot or a dash: pool/.x/podup_1.2.3_amd64.deb',
            served_tsv=KEYRING_TSV + '\t'.join(['podup', '1.2.3', 'amd64', 'pool/.x/podup_1.2.3_amd64.deb', sha(podup_deb), '1']) + '\n' + ok_epistle)
    refusal('a pool path with .. in the middle is refused', 'climbs out of pool/',
            served_tsv=KEYRING_TSV + '\t'.join(['podup', '1.2.3', 'amd64', 'pool/main/../x.deb', sha(podup_deb), '1']) + '\n' + ok_epistle)
    refusal('a previous index without its InRelease sha256 is refused', 'could not read',
            served_sha='MISSING')

    # The kept index is verified again by this run, with the archive key of this tree: the artifact is not trusted,
    # and nothing is downloaded, built or uploaded before its signature, its declared files and its own sha256 agree.
    # Each of these stops before the first call to GitHub or to the bucket: nothing is fetched on the word of the artifact.
    for label, expect, extra in (
            ('a kept index that the archive key does not verify is refused',
             'the kept index does not verify against the archive key', dict(wrong_key=True)),
            ('a kept copy of a file that the kept index declares is refused',
             'the kept copy of main/binary-amd64/Packages is not what the kept index declares', dict(kept_tamper=True)),
            ('a kept index that is not the one its sha256 file names is refused',
             'the kept index is not the one its served-inrelease.sha256 names', dict(served_sha='0' * 64))):
        counter[0] += 1
        result, text, gh_log, case = run_case(f'refusal-{counter[0]:02d}', rows, served, served_tsv=tsv, **extra)
        check(result.returncode == 1 and expect in text and not gh_log and not (case / 'aws-calls').exists()
              and not (case / 'out/public').exists(), label)
    refusal('a served index that the kept index does not hold is refused',
            'served-index.tsv does not match the signed index it was kept from',
            kept_from=tsv.replace(sha(podup_deb), sha(b'other')))
    refusal('a kept index that declares a path out of the archive is refused',
            'the kept index declares a path that is not a plain relative path: ../x',
            kept_extra=f' {sha(b"x")} 1 ../x\n')
    refusal('a kept Packages file that cannot be read is refused',
            'could not read the kept Packages main/binary-amd64/Packages',
            kept_packages=b'Package: podup\nVersion: 1.2.3\nArchitecture: amd64\nFilename: pool/x.deb\nSHA256: '
            + sha(b'x').encode() + b'\n\n')
    counter[0] += 1
    result, text, gh_log, case = run_case(f'refusal-{counter[0]:02d}', rows, served, served_tsv=tsv, kept_drop='InRelease')
    check(result.returncode == 1 and 'the kept index has no InRelease' in text and not gh_log
          and not (case / 'aws-calls').exists(), 'a kept index with no InRelease is refused before anything is fetched')

    refusal('a kept index whose declared file is not kept is refused',
            'the kept index declares main/binary-amd64/Packages, which is not kept',
            kept_drop='main/binary-amd64/Packages')
    refusal('a public key that cannot be imported is refused',
            'could not import the archive public key from', pubkey=str(JUNK_PUB))

    # After the checks, with the verifiers and the keyring builder stubbed in a root of their own.
    # The architectures are the ones publish.yml declares: a publish.yml without them is refused before anything is fetched.
    refusal('a publish.yml that declares no architectures is refused', 'publish.yml declares no ARCHITECTURES',
            tree=stub_tree('tree-no-archs', publish_yml='name: Publish\n'), )
    # The kept index's own paths, signed by the archive: an odd character or a dash-led component is refused.
    refusal('a kept index that declares a path with an odd character is refused',
            'the kept index declares a path with unexpected characters or a component that starts with a dot or a dash: main/bin%x',
            kept_extra=f' {sha(b"x")} 1 main/bin%x\n')
    refusal('a kept index that declares a dash-led component is refused',
            'the kept index declares a path with unexpected characters or a component that starts with a dot or a dash: main/-x',
            kept_extra=f' {sha(b"x")} 1 main/-x\n')
    refusal('a keyring builder that names no package is refused', 'build-keyring.sh does not name exactly one package',
            tree=stub_tree('tree-noname', build='noname'))
    refusal('a provenance attestation that does not verify is refused', 'have no provenance attestation',
            tree=stub_tree('tree-attest', attest=1))
    refusal('a .deb that is not a package is refused after the bytes are proved', 'dpkg-deb cannot read',
            manifest=[rows[0], ('epistle', '0.18.0', 'amd64', sha(b'not a package'))],
            debs={('podup', 'v1.2.3'): podup_deb, ('epistle', 'v0.18.0'): b'not a package'},
            tree=stub_tree('tree-garbage'))
    other = make_deb(work, 'other', '0.18.0', 'amd64', b'other package')
    refusal('a .deb that declares other fields than the index is refused',
            "declares 'other 0.18.0 amd64', not epistle 0.18.0 amd64",
            manifest=[rows[0], ('epistle', '0.18.0', 'amd64', sha(other))],
            debs={('podup', 'v1.2.3'): podup_deb, ('epistle', 'v0.18.0'): other}, tree=stub_tree('tree-fields'))
    refusal('a keyring builder that fails is refused', 'build-keyring.sh did not build the keyring package',
            tree=stub_tree('tree-fail', build='fail'))
    refusal('a keyring builder that writes no package is refused', 'build-keyring.sh did not write glyndor-archive-keyring.deb',
            tree=stub_tree('tree-silent', build='silent'))
    # End to end: the real keep step over a signed bucket, then the real recovery over the directory the keep step wrote.
    # The bucket and GitHub are the fakes of this suite (the network); nothing else is stubbed. The recovery must read
    # every row the keep step wrote, verify them against the signed index, and reach the release lookup of each product.
    e2e = work / 'e2e'
    (e2e / 'bucket/dists/stable').mkdir(parents=True)
    e2e_tsv = tsv
    e2e_body = b'Origin: Glyndor\nSuite: stable\nSHA256:\n' + \
        f' {sha(stanzas(e2e_tsv))} {len(stanzas(e2e_tsv))} main/binary-amd64/Packages\n'.encode()
    e2e_inrelease = clearsign(KEY_A, 'archive-a', e2e_body)
    (e2e / 'bucket/dists/stable/InRelease').write_bytes(e2e_inrelease)
    (e2e / 'bucket/dists/stable/Release').write_bytes(e2e_body)
    (e2e / 'bucket/dists/stable/Release.gpg').write_bytes(b'gpg fixture')
    (e2e / 'bucket/dists/stable/main/binary-amd64').mkdir(parents=True)
    (e2e / 'bucket/dists/stable/main/binary-amd64/Packages').write_bytes(stanzas(e2e_tsv))
    (e2e / 'gh').mkdir()
    env = dict(os.environ, PATH=str(work / 'bin') + ':' + os.environ['PATH'], BUCKET=str(e2e / 'bucket'),
               FAKE_BUCKET=str(e2e / 'bucket'), AWS_STATE=str(e2e / 'state'), AWS_CALLS=str(e2e / 'aws-calls'),
               AWS_WRITES=str(e2e / 'writes'), AWS_ACCESS_KEY_ID='fixture', AWS_SECRET_ACCESS_KEY='fixture',
               AWS_ENDPOINT_URL='https://r2.invalid', AWS_DEFAULT_REGION='auto', GH_TOKEN='fixture',
               GH_FIXTURE=str(e2e / 'gh'), GH_LOG=str(e2e / 'gh-log'), GLYNDOR_APT_GPG_PRIVATE_KEY='fixture-not-used')
    kept_out = e2e / 'kept'
    kept_run = subprocess.run(['bash', 'scripts/publish/keep-served-index.sh', str(kept_out), str(ARCHIVE_PUB)],
                              cwd=root, env=env, capture_output=True, text=True)
    kept_rows = (kept_out / 'served-index.tsv').read_text().splitlines() if kept_run.returncode == 0 else []
    check(kept_run.returncode == 0 and len(kept_rows) == 3 and all(len(r.split('\t')) == 6 for r in kept_rows),
          'the keep step writes the three rows of the signed index, tab-separated')
    # The bad publication replaced the bucket's index after the keep step: a torn one stands in for it. The record
    # before run 50 names the kept index, and nothing is newer.
    (e2e / 'bucket/dists/stable/InRelease').write_bytes(b'torn index\n')
    (e2e / 'chain').write_text(f'newest 30 2026-11-26T16:00:00Z {sha(e2e_inrelease)}\n'
                               f'before 30 2026-11-26T16:00:00Z {sha(e2e_inrelease)}\n')
    env.update(CHAIN_FILE=str(e2e / 'chain'), CHAIN_LOG=str(e2e / 'chain-log'))
    recover_run = subprocess.run(['bash', 'scripts/publish/republish-previous.sh', '--prepare', str(e2e / 'state'), '--previous', str(kept_out),
                                  '--products', 'podup epistle', '--base-url', 'https://apt.invalid',
                                  '--pubkey', str(ARCHIVE_PUB), '--run', '50', '--self', '99', '--out', str(e2e / 'out')],
                                 cwd=reader_tree, env=env, capture_output=True, text=True)
    gh_calls = (e2e / 'gh-log').read_text() if (e2e / 'gh-log').exists() else ''
    check(recover_run.returncode == 1 and 'no release of Glyndor/podup carries podup 1.2.3' in recover_run.stdout
          + recover_run.stderr and '"Glyndor/podup"' in gh_calls and not (e2e / 'out/public').exists(),
          'the recovery reads, verifies and matches every row the keep step wrote, and reaches the release of podup')
    # --- the packages to remove are read from the bucket: the pool/ objects it holds that this run does not build, which
    # is what the sync deletes. Each case puts its objects in the fake bucket and reads the list the run writes.
    import json as _json
    BAD = 'pool/main/p/podup/podup_9.9.9_amd64.deb'
    CURRENT = {'pool/main/p/podup/podup_1.2.3_amd64.deb': b'current', 'pool/main/e/epistle/epistle_0.18.0_amd64.deb': b'current'}
    pool_inrelease = work / 'built-inrelease-pool'
    pool_inrelease.write_bytes(built_at('Fri, 15 Jan 2027 08:00:00 UTC'))

    def pool_case(label, bucket, built=(), listing=None, env_extra=None):
        built_file = work / f'built-pool-{label}'
        built_file.write_text(''.join(key + '\n' for key in list(CURRENT) + list(built)))
        env = {'BUILT_INRELEASE': str(pool_inrelease), 'BUILT_POOL': str(built_file), 'INDEX_NOW': '1800000000',
               'FAKE_LIST_ERROR_PREFIX': 'pool/'}
        if listing is not None:
            listing_file = work / f'listing-{label}.json'
            listing_file.write_text(_json.dumps(listing))
            env['LIST_EXTRA_KEYS'] = str(listing_file)
        env.update(env_extra or {})
        result, text, gh_log, case = run_case(f'pool-{label}', rows, served, served_tsv=tsv, bucket_files={**CURRENT, **bucket},
                                              env_extra=env, tree=stub_tree(f'tree-pool-{label}', build='real'))
        listed_file = case / 'state/removed-pool.txt'
        return result, text, case, (listed_file.read_text().splitlines() if listed_file.exists() else None)

    # THE case: a package the bucket serves that the index a bad publication built names and this run does not build, and that
    # the kept index does not name either. It is listed, so the sync removes it and the purge and the read-back cover it.
    bad_bucket = {BAD: b'bad publication'}
    result, text, case, listed = pool_case('bad-package', bad_bucket)
    check(listed == [BAD] and 'podup_1.2.3' not in ' '.join(listed),
          'a package the bucket serves that neither index names is listed for removal, and the current packages are not: '
          + repr((result.returncode, text[-200:], listed)))
    # The listing of pool/ is one page, as prune-installers.sh reads its own: every call of it carries --no-paginate.
    pool_calls = [c for c in (_json.loads(line) for line in (case / 'aws-calls').read_text().splitlines())
                  if 'list-objects-v2' in c and 'pool/' in c]
    check(pool_calls and all('--no-paginate' in c for c in pool_calls),
          'the listing of pool/ asks for one page: every call of it carries --no-paginate: ' + repr(pool_calls))
    # A file under pool/ that no index names at all, and a second architecture of a current package.
    result, text, case, listed = pool_case('stray-file', {'pool/main/z/zz/zz_1.0_amd64.deb': b'stray'})
    check(listed == ['pool/main/z/zz/zz_1.0_amd64.deb'], 'a file under pool/ that no index names is listed for removal')
    result, text, case, listed = pool_case('second-arch', {'pool/main/p/podup/podup_1.2.3_arm64.deb': b'arm'})
    check(listed == ['pool/main/p/podup/podup_1.2.3_arm64.deb'], 'a second architecture the bucket serves and the run does not build is listed')
    # The served index is torn here, as every case of this block is: the list does not depend on it, and it is complete.
    result, text, case, listed = pool_case('torn-index', bad_bucket)
    check(listed == [BAD], 'the list is complete when the served index is torn or does not verify')
    # More than one page: the listing is one page of 1,000 keys, and a pool of more than that is refused, not read in part.
    pages = [f'pool/main/p/pkg{number}/pkg{number}_1.0_amd64.deb' for number in range(1, 1201)]
    result, text, case, listed = pool_case('pages', {}, built=pages, listing=pages + [BAD])
    check(result.returncode == 1 and 'the listing of pool/ in the bucket is not complete' in text and listed is None
          and 'build-installers.sh' not in text,
          'a pool of more than one page of listing is refused, and nothing is read in part')
    # The listing refused: nothing is replaced, and the run says it cannot know what to remove.
    result, text, case, listed = pool_case('listing-refused', bad_bucket, env_extra={'FAKE_LIST_ERROR': 'AccessDenied'})
    check(result.returncode == 1 and 'cannot list pool/ in the bucket' in text and listed is None
          and 'build-installers.sh' not in text and not (case / 'writes').exists(),
          'a listing of pool/ that is refused replaces nothing and says so')
    # A key that is not a package path: a '..' climbs out of pool/, and a key with a newline holds two lines. Both are refused
    # before anything is replaced.
    result, text, case, listed = pool_case('hostile-dots', {}, listing=['pool/../x.deb'])
    check(result.returncode == 1 and 'not a package path this recovery can remove' in text and listed is None
          and 'build-installers.sh' not in text and not (case / 'writes').exists(),
          'a key under pool/ that climbs out of it is refused before anything is replaced')
    newline_key = 'pool/main/p/podup/podup_9.9.9_amd64.deb\npool/main/p/podup/podup_8.8.8_amd64.deb'
    result, text, case, listed = pool_case('hostile-newline', {}, listing=[newline_key])
    check(result.returncode == 1 and 'the listing of pool/ in the bucket is not a list of keys' in text and listed is None
          and 'build-installers.sh' not in text and not (case / 'writes').exists(),
          'a key with a newline in the bucket listing is refused before anything is replaced')
    # The listing of pool/ is read as one complete list of keys. A listing that says it is truncated, that is not one object,
    # or whose Contents is not a list of objects with a string key is refused before anything is replaced.
    for label, body, what in (
            ('truncated', '{"IsTruncated": true, "Contents": []}', 'not complete'),
            ('empty-object', '{}', 'not complete'),
            ('two-objects', '{"IsTruncated": false}\n{"IsTruncated": false}', 'not complete'),
            ('contents-not-array', '{"IsTruncated": false, "Contents": "pool/x.deb"}', 'not a list of keys'),
            ('key-not-string', '{"IsTruncated": false, "Contents": [{"Key": 5}]}', 'not a list of keys')):
        response = work / f'listing-response-{label}.json'
        response.write_text(body)
        result, text, case, listed = pool_case(f'shape-{label}', {}, env_extra={'LIST_RESPONSE': str(response)})
        check(result.returncode == 1 and f'the listing of pool/ in the bucket is {what}' in text and listed is None
              and 'build-installers.sh' not in text and not (case / 'writes').exists(),
              f'a listing of pool/ that is {label} is refused before anything is replaced')
    # A real empty listing is complete and holds no key: the list is written empty, and the run says so.
    response = work / 'listing-response-empty.json'
    response.write_text('{"IsTruncated": false}')
    result, text, case, listed = pool_case('shape-empty', {}, env_extra={'LIST_RESPONSE': str(response)})
    check(listed == [] and 'removed: 0 package(s)' in text,
          'a complete listing of pool/ with no key writes an empty list, and says so')
    # The check requests every spelling of every removed path: a name with '+' and '~' is nine addresses, a name with one of
    # them three, a plain name one. 66 names with both characters and six plain names are 600 addresses, and the bound is 600.
    def both(number):
        return f'pool/main/p/pkg{number}/pkg{number}+x~y_9.0_amd64.deb'
    def plain(number):
        return f'pool/main/q/qkg{number}/qkg{number}_9.0_amd64.deb'
    at_bound = [both(n) for n in range(1, 67)] + [plain(n) for n in range(1, 7)]
    result, text, case, listed = pool_case('spellings-600', {}, listing=at_bound)
    check(listed is not None and sorted(listed) == sorted(at_bound) and 'addresses, over the 600' not in text,
          'names whose spellings add up to 600 are not refused: ' + repr(text[-200:]))
    over_bound = [both(n) for n in range(1, 67)] + [plain(n) for n in range(1, 8)]
    result, text, case, listed = pool_case('spellings-601', {}, listing=over_bound)
    check(result.returncode == 1 and 'would check 601 addresses, over the 600 its check covers; nothing is replaced' in text
          and listed is None and 'build-installers.sh' not in text and not (case / 'writes').exists(),
          'names whose spellings add up to 601 are refused before anything is replaced')
    many_both = [both(n) for n in range(1, 68)]
    result, text, case, listed = pool_case('spellings-603', {}, listing=many_both)
    check(result.returncode == 1 and 'would check 603 addresses, over the 600 its check covers; nothing is replaced' in text
          and listed is None and 'build-installers.sh' not in text,
          '67 names with + and ~ are 603 addresses, and are refused before anything is replaced')
    # Nothing to remove: the list is written empty, and the run says so.
    result, text, case, listed = pool_case('nothing', {}, built=[BAD])
    check(listed == [] and 'removed: 0 package(s)' in text,
          'a bucket with nothing to remove writes an empty list, and says so')

print(f'{passed[0]} passed, 0 failed')
print(f'DONE republish-previous-index.test.sh {passed[0]} 0')
PY
