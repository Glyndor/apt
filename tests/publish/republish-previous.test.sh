#!/usr/bin/env bash
# Exercise republish-previous.sh up to the point where it refuses. Every case
# here must stop before anything is built or uploaded, so no case needs
# reprepro, a release signature or a live archive. The release is a fake gh on
# PATH, the bucket a fake aws, and the .deb files real packages built with
# dpkg-deb. No credentials, sockets or network calls are involved.
#
# This part holds the packages a run proves: the rows of the signed index, the release that carries each
# one, the state --prepare leaves for --publish, and the previous index that holds no package set. The
# index being built and the one the archive serves are in republish-previous-index.test.sh; the publication
# record and the verify mode are in republish-previous-record.test.sh. The binding to history and to the
# bucket is in republish-previous-binding.test.sh. The fixtures all of them use are in
# tests/fixtures/publish/republish_harness.py.
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1
python3 - <<'PY'
import json
import sys
import tempfile
from pathlib import Path

root = Path.cwd()
sys.path.insert(0, str(root / 'tests/fixtures/publish'))
from republish_harness import build, make_deb, sha

with tempfile.TemporaryDirectory() as temp:
    work = Path(temp)
    globals().update(vars(build(work, root)))

    # 1. The keyring row is not downloaded; the two product rows are, and then
    #    the signature check refuses the fake signatures, before any build.
    result, text, gh_log, case = run_case('keyring', rows, served, served_tsv=tsv)
    downloads = [line for line in gh_log.splitlines() if '"download"' in line]
    check(result.returncode != 0 and 'do not verify against the release key' in text
          and any('podup_1.2.3_amd64.deb' in d for d in downloads)
          and any('epistle_0.18.0_amd64.deb' in d for d in downloads)
          and not any('glyndor-archive-keyring' in d for d in downloads)
          and not (case / 'out/public').exists(),
          'a keyring row is not downloaded; the product rows are, and nothing is built after a refusal: '
          + repr(text[-200:]))

    # 2. A product row whose bytes differ from the index is refused.
    altered = dict(served)
    altered[('epistle', 'v0.18.0')] = make_deb(work, 'epistle', '0.18.0', 'amd64', b'changed')
    result, text, gh_log, case = run_case('differ', rows, altered, served_tsv=tsv)
    check(result.returncode != 0 and 'no release of Glyndor/epistle carries the bytes the signed index names for epistle 0.18.0 (tried 1 candidates)' in text
          and not (case / 'out/public').exists() and not (case / 'writes').exists(),
          'a product row whose bytes differ from the index refuses before anything is built or uploaded')

    # 3. A product row that the release does not carry is refused.
    missing = {('podup', 'v1.2.3'): podup_deb}
    result, text, gh_log, case = run_case('missing', rows, missing, served_tsv=tsv)
    check(result.returncode != 0 and 'no release of Glyndor/epistle carries epistle 0.18.0' in text
          and not (case / 'out/public').exists(),
          'a product row that is missing from the release refuses before anything is built')

    # 4. A .deb without its signature beside it is not selected from any release.
    result, text, gh_log, case = run_case('unsigned', rows, served, sigs=False, served_tsv=tsv)
    check(result.returncode != 0 and 'no release of Glyndor/podup carries podup 1.2.3' in text
          and not (case / 'out/public').exists(),
          'a .deb without its signature beside it is not admitted, and nothing is built')

    # 5b. A product declared with its architectures is republished only for those: its arm64 row is refused, and its
    #     amd64 row goes on to the releases.
    arm_row = '\t'.join(['podup', '1.2.3', 'arm64', 'pool/main/p/podup/podup_1.2.3_arm64.deb', sha(podup_deb), '1']) + '\n'
    result, text, gh_log, case = run_case('narrowed-arch', rows, served, served_tsv=tsv + arm_row,
                                          products='podup:amd64 epistle')
    check(result.returncode == 1 and 'names podup with an architecture the roster does not declare: arm64' in text and not gh_log,
          'a row of a product declared for other architectures is refused before any download')
    result, text, gh_log, case = run_case('narrowed-arch-ok', rows, served, served_tsv=tsv, products='podup:amd64 epistle')
    check('"download"' in gh_log and 'does not declare' not in text,
          'a product declared for its own architecture goes on to the releases')

    # 6. A previous index that was never kept: nothing to publish again.
    result, text, gh_log, case = run_case('none', rows, served, served_tsv='none\n')
    check(result.returncode != 0 and 'first publication' in text and not gh_log,
          'a previous index of none refuses: there is no package set to publish again')


    # 7. The preparation holds no archive key, so it runs without one; the publication refuses without it, before
    #    anything is built or uploaded.
    result, text, gh_log, case = run_case('nokey', rows, served, served_tsv=tsv, key=False,
                                          tree=stub_tree('tree-nokey'))
    check(result.returncode != 0 and 'GLYNDOR_APT_GPG_PRIVATE_KEY is not set' in text and '"download"' in gh_log
          and not (case / 'out/public').exists(),
          'without the archive signing key the preparation runs and the publication refuses before anything is built')

    # 9. A release rebuilt under the asset names of the index: the candidate whose bytes the signed index names is taken,
    #    the newest first, and no other is read as a package.
    rebuilt = {'podup_1.2.3_amd64.deb': b'rebuilt bytes'}
    result, text, gh_log, case = run_case('tags-walk', rows, served_tsv=tsv, tree=stub_tree('tree-tags-walk'),
                                          debs={('podup', 'v2.0.0'): rebuilt, ('podup', 'v1.2.3'): podup_deb,
                                                ('epistle', 'v0.18.0'): epistle_deb})
    check((case / 'state/debs/podup/podup_1.2.3_amd64.deb').exists()
          and (case / 'state/debs/podup/podup_1.2.3_amd64.deb').read_bytes() == podup_deb,
          'a release whose bytes do not match is passed over, and the older one whose bytes match is taken')
    # 10. No candidate carries the bytes the index names: refused, and the count of candidates tried is said.
    result, text, gh_log, case = run_case('tags-none', rows, served_tsv=tsv, tree=stub_tree('tree-tags-none'),
                                          debs={('podup', 'v2.0.0'): rebuilt, ('podup', 'v1.9.0'): {'podup_1.2.3_amd64.deb': b'other'},
                                                ('epistle', 'v0.18.0'): epistle_deb})
    check(result.returncode == 1 and 'no release of Glyndor/podup carries the bytes the signed index names for podup 1.2.3 (tried 2 candidates)' in text
          and not (case / 'state').exists(),
          'no release that carries the asset names has the bytes the index names: refused, and the candidates tried are counted')
    # 11. At most ten candidates are tried for a product.
    many = {('podup', f'v3.0.{i}'): {'podup_1.2.3_amd64.deb': (b'x%d' % i) * 2000000} for i in range(11)}
    many[('epistle', 'v0.18.0')] = epistle_deb
    result, text, gh_log, case = run_case('tags-bound', rows, served_tsv=tsv, tree=stub_tree('tree-tags-bound'),
                                          debs=many)
    check(result.returncode == 1 and 'for podup 1.2.3 (tried 10 candidates)' in text and gh_log.count('"download"') == 10,
          'the candidates are tried ten at most, and the refusal says how many')
    held = [json.loads(l)[1] for l in gh_log.splitlines() if l.startswith('["disk-before-download"')]
    check(len(held) == 10 and all(n == 0 for n in held),
          'no candidate bytes are on disk when the next candidate is downloaded: one candidate at a time')
    # 11b. An asset whose name has a space is one name: beside the expected assets it is ignored, and it alone does not
    #      make a candidate complete.
    result, text, gh_log, case = run_case('space-name', rows, served_tsv=tsv, tree=stub_tree('tree-space-name'),
                                          debs={('podup', 'v1.2.3'): {'podup_1.2.3_amd64.deb': podup_deb,
                                                                      'podup_1.2.3_amd64.deb extra': b'extra'},
                                                ('epistle', 'v0.18.0'): epistle_deb})
    check((case / 'state/debs/podup/podup_1.2.3_amd64.deb').exists()
          and 'non-numeric size' not in text,
          'a release asset whose name has a space beside the expected one is ignored, and the expected one is taken')
    result, text, gh_log, case = run_case('space-only', rows, served_tsv=tsv, tree=stub_tree('tree-space-only'),
                                          debs={('podup', 'v1.2.3'): {'podup_1.2.3_amd64.deb extra': b'extra'},
                                                ('epistle', 'v0.18.0'): epistle_deb})
    check(result.returncode == 1 and 'no release of Glyndor/podup carries podup 1.2.3 for every architecture the index declares' in text,
          'a release that carries only an asset named with a space is not complete for the expected name')
    # 11c. An asset whose name differs from the expected one only by a space at either end is another asset: the size
    #      checked before the download is the one of the expected asset, and a decoy alone does not make a candidate complete.
    result, text, gh_log, case = run_case('space-trailing', rows, served_tsv=tsv, tree=stub_tree('tree-space-trailing'),
                                          debs={('podup', 'v1.2.3'): {'podup_1.2.3_amd64.deb': (podup_deb, 10),
                                                                      'podup_1.2.3_amd64.deb ': (b'decoy', 314572801)},
                                                ('epistle', 'v0.18.0'): epistle_deb})
    check((case / 'state/debs/podup/podup_1.2.3_amd64.deb').exists()
          and (case / 'state/debs/podup/podup_1.2.3_amd64.deb').read_bytes() == podup_deb
          and 'over the cap' not in text,
          'a decoy whose name ends in a space is ignored: the expected asset is the one measured and downloaded')
    result, text, gh_log, case = run_case('space-leading', rows, served_tsv=tsv, tree=stub_tree('tree-space-leading'),
                                          debs={('podup', 'v1.2.3'): {'podup_1.2.3_amd64.deb': (podup_deb, 10),
                                                                      ' podup_1.2.3_amd64.deb': (b'decoy', 314572801)},
                                                ('epistle', 'v0.18.0'): epistle_deb})
    check((case / 'state/debs/podup/podup_1.2.3_amd64.deb').exists()
          and (case / 'state/debs/podup/podup_1.2.3_amd64.deb').read_bytes() == podup_deb
          and 'over the cap' not in text,
          'a decoy whose name starts with a space is ignored: the expected asset is the one measured and downloaded')
    result, text, gh_log, case = run_case('space-both', rows, served_tsv=tsv, tree=stub_tree('tree-space-both'),
                                          debs={('podup', 'v1.2.3'): {'podup_1.2.3_amd64.deb': (podup_deb, 10),
                                                                      ' podup_1.2.3_amd64.deb': (b'decoy', 314572801),
                                                                      'podup_1.2.3_amd64.deb ': (b'decoy', 314572801)},
                                                ('epistle', 'v0.18.0'): epistle_deb})
    check((case / 'state/debs/podup/podup_1.2.3_amd64.deb').exists()
          and (case / 'state/debs/podup/podup_1.2.3_amd64.deb').read_bytes() == podup_deb
          and 'over the cap' not in text,
          'decoys on both sides of the expected name are ignored: the expected asset is measured and downloaded')
    result, text, gh_log, case = run_case('space-only-leading', rows, served_tsv=tsv, tree=stub_tree('tree-space-only-leading'),
                                          debs={('podup', 'v1.2.3'): {' podup_1.2.3_amd64.deb': (b'decoy', 10)},
                                                ('epistle', 'v0.18.0'): epistle_deb})
    check(result.returncode == 1 and 'no release of Glyndor/podup carries podup 1.2.3 for every architecture the index declares' in text,
          'a release that carries only a decoy whose name starts with a space is not complete for the expected name')
    # 12. An advertised size over the cap of a package is refused before the download.
    result, text, gh_log, case = run_case('cap-advertised', rows, served_tsv=tsv, tree=stub_tree('tree-cap-advertised'),
                                          debs={('podup', 'v1.2.3'): {'podup_1.2.3_amd64.deb': (podup_deb, 314572801)},
                                                ('epistle', 'v0.18.0'): epistle_deb})
    check(result.returncode == 1 and 'advertises 314572801 bytes, over the cap of 314572800 bytes for a .deb' in text
          and '"download"' not in gh_log,
          'a release asset that advertises more than the cap of a package is refused before any download')
    # 12b. An advertised size that is not a number is refused, as publish.yml refuses it.
    result, text, gh_log, case = run_case('size-words', rows, served_tsv=tsv, tree=stub_tree('tree-size-words'),
                                          debs={('podup', 'v1.2.3'): {'podup_1.2.3_amd64.deb': (podup_deb, 'abc')},
                                                ('epistle', 'v0.18.0'): epistle_deb})
    check(result.returncode == 1 and "has a non-numeric size (abc)" in text and '"download"' not in gh_log,
          'a release asset whose advertised size is not a number is refused before any download')
    # 13. The bytes that arrive over the cap are refused after the download, for a package and for a signature.
    result, text, gh_log, case = run_case('cap-delivered', rows, served_tsv=tsv, tree=stub_tree('tree-cap-delivered'),
                                          debs={('podup', 'v1.2.3'): {'podup_1.2.3_amd64.deb': ('sparse', 314572801, 1024)},
                                                ('epistle', 'v0.18.0'): epistle_deb})
    check(result.returncode == 1 and 'is 314572801 bytes after the download, over the cap of 314572800 bytes for a .deb' in text,
          'a package that arrives over its cap is refused after the download')
    result, text, gh_log, case = run_case('cap-sig', rows, served_tsv=tsv, tree=stub_tree('tree-cap-sig'),
                                          debs={('podup', 'v1.2.3'): {'podup_1.2.3_amd64.deb': (podup_deb, 10),
                                                                      'podup_1.2.3_amd64.deb.sig': (b'x' * 4097, 10)},
                                                ('epistle', 'v0.18.0'): epistle_deb})
    check(result.returncode == 1 and 'is 4097 bytes after the download, over the cap of 4096 bytes for a .sig' in text,
          'a signature that arrives over its cap is refused after the download')
    # 14. A product named twice in the state is refused, whatever the list it is compared with.
    def names_twice(state):
        (state / 'names').write_text('podup\nepistle\npodup\n')
    result, text, gh_log, case = run_case('names-twice', rows, served, served_tsv=tsv, tamper=names_twice,
                                          tree=stub_tree('tree-names-twice'))
    check(result.returncode == 1 and 'the prepared product list names podup twice' in text and 'keyring/glyndor-archive-keyring.deb' not in text,
          'a product named twice in the state is refused before the key is used')
    # 8. --publish reads only the state --prepare left, and signs nothing that the rows do not name: a .deb whose bytes
    #    changed, one the rows do not name, and a state that is gone are each refused before the archive key is used.
    def changed_deb(state):
        (state / 'debs/podup/podup_1.2.3_amd64.deb').write_bytes(b'other bytes')
    def extra_deb(state):
        (state / 'debs/podup/podup_9.9.9_amd64.deb').write_bytes(b'extra')
    def no_state(state):
        (state / 'names').unlink()
    def missing_deb(state):
        (state / 'debs/podup/podup_1.2.3_amd64.deb').unlink()
    def other_version(state):
        # rows.tsv names podup 1.2.4, with a .deb that matches that row: the signed index names 1.2.3.
        new = b'podup 1.2.4 bytes'
        (state / 'debs/podup/podup_1.2.4_amd64.deb').write_bytes(new)
        (state / 'debs/podup/podup_1.2.3_amd64.deb').unlink()
        rows = []
        for line in (state / 'rows.tsv').read_text().splitlines():
            f = line.split('\t')
            if f[0] == 'podup':
                f[1], f[3], f[4] = '1.2.4', 'pool/main/p/podup/podup_1.2.4_amd64.deb', sha(new)
            rows.append('\t'.join(f))
        (state / 'rows.tsv').write_text('\n'.join(rows) + '\n')
    def replaced_and_rows_edited(state):
        # One .deb is other bytes, and rows.tsv is edited to the sha256 of those bytes.
        new = b'other bytes'
        (state / 'debs/podup/podup_1.2.3_amd64.deb').write_bytes(new)
        rows = []
        for line in (state / 'rows.tsv').read_text().splitlines():
            f = line.split('\t')
            if f[0] == 'podup':
                f[4] = sha(new)
            rows.append('\t'.join(f))
        (state / 'rows.tsv').write_text('\n'.join(rows) + '\n')
    def names_changed(state):
        (state / 'names').write_text('podup\n')
    def unverified_kept_index(state):
        # The kept index is the previous artifact's, a sibling of the state: it no longer verifies at publish time.
        (state.parent / 'previous/dists/stable/InRelease').write_bytes(b'not signed\n')
    for name, change, expect in (
            ('changed', changed_deb, 'the .deb of podup 1.2.3 amd64 differs from the row it was proved against'),
            ('extra', extra_deb, 'the state holds a .deb that its rows do not name'),
            ('missing', missing_deb, 'podup 1.2.3 amd64 is not in the state of --prepare'),
            ('other-version', other_version, 'the prepared package set is not the one the kept index names'),
            ('replaced-rows-edited', replaced_and_rows_edited,
             'the prepared package set is not the one the kept index names'),
            ('names', names_changed, 'the prepared product list is not the one the kept index names'),
            ('unverified-kept', unverified_kept_index, 'the kept index does not verify against the archive key'),
            ('gone', no_state, 'holds no state of --prepare')):
        result, text, gh_log, case = run_case('publish-' + name, rows, served, served_tsv=tsv, tamper=change,
                                              tree=stub_tree('tree-publish-' + name))
        check(result.returncode == 1 and expect in text and not (case / 'out/public').exists()
              and 'keyring/glyndor-archive-keyring.deb' not in text,
              f'a --publish whose state or kept index is changed ({name}) is refused before the key is used')
    # A .deb of the right bytes that the signed index gives another size for is refused before the key is used.
    bad_size = KEYRING_TSV + '\t'.join(['podup', '1.2.3', 'amd64', f'pool/main/p/podup/podup_1.2.3_amd64.deb', sha(podup_deb), '7']) + '\n' \
        + '\t'.join(['epistle', '0.18.0', 'amd64', 'pool/main/e/epistle/epistle_0.18.0_amd64.deb', sha(epistle_deb),
                      str(len(epistle_deb))]) + '\n'
    result, text, gh_log, case = run_case('publish-size', rows, served, served_tsv=bad_size,
                                          tree=stub_tree('tree-publish-size'))
    check(result.returncode == 1 and 'the .deb of podup 1.2.3 amd64 is not the size the kept index gives' in text
          and 'keyring/glyndor-archive-keyring.deb' not in text,
          'a .deb whose size the signed index does not give is refused before the key is used')
    # The untouched state goes on: the keyring is built, which is the first step after every check.
    result, text, gh_log, case = run_case('publish-untouched', rows, served, served_tsv=tsv,
                                          tree=stub_tree('tree-publish-untouched'))
    check('keyring/glyndor-archive-keyring.deb' in text,
          'an untouched state, checked against its signed kept index, goes on to the keyring build')

print(f'{passed[0]} passed, 0 failed')
print(f'DONE republish-previous.test.sh {passed[0]} 0')
PY
