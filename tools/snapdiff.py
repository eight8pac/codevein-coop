"""snapdiff.py - compare two in-game snapshots (CoopProbe "t_snap <tag> <Class[,Class...]>", plugins\\snap-<tag>.txt).

  python -I tools/snapdiff.py <before> <after> [--grep TEXT]

<before>/<after> are snapshot files, or tags (looked up in both test copies' plugins folders, the host's first; "guest:tag" for
the guest copy's). Prints the objects only in one of them, then every property whose value changed, grouped by object.
Typical use: snapshot, one action in the game, snapshot again, diff: which objects and properties the action touched.
"""
import os
import sys
import collections

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))   # the test folder (this script sits in its tools folder)
W = {'host': os.path.join(ROOT, 'game', 'CodeVein', 'Binaries', 'Win64', 'plugins'),
     'guest': os.path.join(ROOT, 'game2', 'CodeVein', 'Binaries', 'Win64', 'plugins')}


def path_of(x):
    if os.path.exists(x):
        return x
    who, tag = (x.split(':', 1) if ':' in x and not os.path.isabs(x) else ('host', x))
    return os.path.join(W.get(who, W['host']), 'snap-%s.txt' % tag)


def load(p):
    d = collections.OrderedDict()
    with open(p, encoding='utf-8', errors='replace') as f:
        for l in f:
            if l.startswith('#'):
                continue
            parts = l.rstrip('\n').split('\t', 2)
            if len(parts) == 3:
                d[(parts[0], parts[1])] = parts[2]
    return d


def main():
    args = [a for a in sys.argv[1:] if not a.startswith('--')]
    grep = None
    if '--grep' in sys.argv:
        grep = sys.argv[sys.argv.index('--grep') + 1].lower()
        args = [a for a in args if a.lower() != grep]
    if len(args) != 2:
        print(__doc__)
        return
    pa, pb = path_of(args[0]), path_of(args[1])
    a, b = load(pa), load(pb)
    oa = set(k[0] for k in a)
    ob = set(k[0] for k in b)
    print('before: %s (%d objects, %d values)' % (pa, len(oa), len(a)))
    print('after:  %s (%d objects, %d values)' % (pb, len(ob), len(b)))
    gone, new = sorted(oa - ob), sorted(ob - oa)
    if gone:
        print('\nonly before (%d): %s' % (len(gone), ', '.join(gone[:40]) + (' ...' if len(gone) > 40 else '')))
    if new:
        print('\nonly after (%d): %s' % (len(new), ', '.join(new[:40]) + (' ...' if len(new) > 40 else '')))
    changed = collections.OrderedDict()
    for k, v in b.items():
        if k in a and a[k] != v:
            line = '  %s: %s -> %s' % (k[1], a[k], v)
            if grep and grep not in (k[0] + line).lower():
                continue
            changed.setdefault(k[0], []).append(line)
    n = sum(len(v) for v in changed.values())
    print('\nchanged: %d values in %d objects' % (n, len(changed)))
    for o, lines in changed.items():
        print(o)
        for l in lines:
            print(l[:300])


if __name__ == '__main__':
    main()
