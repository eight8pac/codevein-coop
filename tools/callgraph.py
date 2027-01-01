"""callgraph.py - instant call-graph lookups from the one-time full Ghidra analysis (local/callgraph/*.tsv, ExportCalls.java).

  python -I tools/callgraph.py func 0x146AD66E0          the function containing an address (entry, size, name)
  python -I tools/callgraph.py who 0x146AD66E0           who calls / jumps to that function (call sites and their functions)
  python -I tools/callgraph.py calls 0x146AD66E0         what that function calls
  python -I tools/callgraph.py up 0x146AD66E0 [depth]    caller tree upwards (default depth 3)
  python -I tools/callgraph.py stats

The first run builds local/callgraph/index.pickle from the .tsv files (a minute); later runs load it in seconds.
"""
import bisect
import os
import pickle
import sys
import collections

DIR = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'local', 'callgraph')
IDX = os.path.join(DIR, 'index.pickle')


def h(s):
    return int(s.split(':')[-1], 16)


def build():
    entries, sizes, names = [], {}, {}
    with open(os.path.join(DIR, 'functions.tsv'), encoding='utf-8', errors='replace') as f:
        next(f)
        for l in f:
            p = l.rstrip('\n').split('\t')
            if len(p) < 3:
                continue
            e = h(p[0])
            entries.append(e)
            sizes[e] = int(p[1])
            names[e] = p[2]
    entries.sort()
    callers = collections.defaultdict(list)   # to_func -> [(site, from_func, kind)]
    callees = collections.defaultdict(list)   # from_func -> [(site, to_func, kind)]
    with open(os.path.join(DIR, 'calls.tsv'), encoding='utf-8', errors='replace') as f:
        next(f)
        for l in f:
            p = l.rstrip('\n').split('\t')
            if len(p) < 4:
                continue
            site = h(p[0]) if ':' in p[0] or p[0][:1].isdigit() or p[0][:1] in 'abcdef' else 0
            frm = h(p[1]) if p[1] != '-' else 0
            to = h(p[2])
            callers[to].append((site, frm, p[3]))
            if frm:
                callees[frm].append((site, to, p[3]))
    d = {'entries': entries, 'sizes': sizes, 'names': names, 'callers': dict(callers), 'callees': dict(callees)}
    with open(IDX, 'wb') as f:
        pickle.dump(d, f, protocol=pickle.HIGHEST_PROTOCOL)
    return d


def load():
    tsv = os.path.join(DIR, 'calls.tsv')
    if os.path.exists(IDX) and os.path.getmtime(IDX) >= os.path.getmtime(tsv):
        with open(IDX, 'rb') as f:
            return pickle.load(f)
    print('(building the index from the .tsv files ...)', file=sys.stderr)
    return build()


def containing(d, a):
    i = bisect.bisect_right(d['entries'], a) - 1
    if i < 0:
        return None
    e = d['entries'][i]
    return e if a < e + max(d['sizes'].get(e, 1), 1) or a == e else None


def fname(d, e):
    return '0x%X %s (%d bytes)' % (e, d['names'].get(e, '?'), d['sizes'].get(e, 0)) if e else '(outside any function)'


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return
    d = load()
    cmd = sys.argv[1]
    if cmd == 'stats':
        print('%d functions, %d called functions, %d references' % (len(d['entries']), len(d['callers']), sum(len(v) for v in d['callers'].values())))
        return
    a = int(sys.argv[2], 16)
    f = containing(d, a)
    if cmd == 'func':
        print(fname(d, f))
    elif cmd == 'who':
        print('callers of', fname(d, f))
        for site, frm, kind in sorted(d['callers'].get(f, [])):
            print('  %-5s at 0x%X in %s' % (kind, site, fname(d, frm)))
    elif cmd == 'calls':
        print('called from', fname(d, f))
        seen = set()
        for site, to, kind in sorted(d['callees'].get(f, [])):
            print('  %-5s at 0x%X -> %s%s' % (kind, site, fname(d, to), '' if to not in seen else ' (again)'))
            seen.add(to)
    elif cmd == 'up':
        depth = int(sys.argv[3]) if len(sys.argv) > 3 else 3

        def walk(e, lvl, seen):
            for site, frm, kind in sorted(set(d['callers'].get(e, []))):
                print('  ' * lvl + '<- %s at 0x%X in %s' % (kind, site, fname(d, frm)))
                if frm and frm not in seen and lvl < depth:
                    walk(frm, lvl + 1, seen | {frm})
        print(fname(d, f))
        walk(f, 1, {f})
    else:
        print(__doc__)


if __name__ == '__main__':
    main()
