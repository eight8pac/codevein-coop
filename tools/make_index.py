"""make_index.py - the mods' own wiring as one generated file (notes/INDEX.md).

Owner 12-26: "go ahead with the index". Built from the sources every time (never edited by hand):
  - CoopNative.cmd commands: who sends them (Lua) and which native handler takes them; a name handled twice (the first
    branch wins, the later one is dead) or sent without a handler is a WARNING
  - guest -> host message kinds (fsToHost(kind, ...)) and their handlers (kind == N in the host's dispatcher)
  - host -> guest ClientMessage texts ("Coop...") and where they are read
  - ini switches: where each is read (Lua iniHas / native strstr), its default (on unless "=1" is needed), and whether
    the kit ini, the test inis and the repo example have it; a switch that only the test inis turn on and that is read
    by more than log code is listed for a look (the scene_trace case of 12-12)
  - files the mods pass to each other (plugins\\CoopNative.* / CoopProbe.*): writers and readers
Usage: python -I tools/make_index.py   (writes notes/INDEX.md, prints the warnings)
"""
import re
import os
import collections

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))   # the test folder (this script sits in its tools folder)
# the repo checkout next to the test folder (its kit\CoopNative.ini.example), and the newest friend kit in share\
REPO = os.path.join(os.path.dirname(ROOT), 'codevein-coop')


def newest_kit_ini():
    best, bv = None, -1
    share = os.path.join(ROOT, 'share')
    for d in (os.listdir(share) if os.path.isdir(share) else []):
        m = re.match(r'^seamless-coop-v0\.(\d+)-friend$', d)
        if m and int(m.group(1)) > bv:
            best, bv = os.path.join(share, d, 'Win64', 'plugins', 'CoopNative.ini'), int(m.group(1))
    return best or ''


W64 = os.path.join(ROOT, r'game\CodeVein\Binaries\Win64')
SRC = {
    'native': os.path.join(ROOT, r'native\coopnative.c'),
    'CoopProbe': os.path.join(W64, r'ue4ss\Mods\CoopProbe\Scripts\main.lua'),
    'CoopSeamless': os.path.join(W64, r'ue4ss\Mods\CoopSeamless\Scripts\main.lua'),
    'CoopProgress': os.path.join(W64, r'ue4ss\Mods\CoopProgress\Scripts\main.lua'),
}
INIS = {
    'kit': newest_kit_ini(),
    'test host': os.path.join(W64, r'plugins\CoopNative.ini'),
    'test guest': os.path.join(ROOT, r'game2\CodeVein\Binaries\Win64\plugins\CoopNative.ini'),
    'repo example': os.path.join(REPO, 'kit', 'CoopNative.ini.example'),
}
OUT = os.path.join(ROOT, r'notes\INDEX.md')


def lines(path):
    with open(path, encoding='utf-8', errors='replace') as f:
        return f.read().splitlines()


src = {k: lines(v) for k, v in SRC.items() if os.path.exists(v)}
warnings = []


def where(mod, i):
    return '%s:%d' % (mod, i + 1)


# ---------- CoopNative.cmd commands ----------
# native handlers: the command dispatcher compares buf with literals
handlers = collections.defaultdict(list)
pat_h = [re.compile(r'strncmp\(buf,\s*"([a-z_0-9]+)[ "]'), re.compile(r'sscanf\(buf,\s*"([a-z_0-9]+)[ %]'),
         re.compile(r'strcmp\(buf,\s*"([a-z_0-9]+)"\)'), re.compile(r'strncmp\(buf,\s*"([a-z_0-9]+)",')]
for i, l in enumerate(src['native']):
    # only lines that open a branch of the dispatcher ("if (" / "} else if ("): a second sscanf inside the same branch is no handler
    # a branch of the dispatcher: "} else if (...buf" (a plain "if (" inside a branch is that branch's own detail)
    if not re.match(r'\s*\} else if \((strncmp|sscanf|strcmp)\(buf', l):
        continue
    for p in pat_h:
        for m in p.finditer(l):
            handlers[m.group(1)].append(i)
# senders: Lua lines that write commands for CoopNative
senders = collections.defaultdict(list)
pat_s = [re.compile(r'vmCmd\(\s*(?:string\.format\()?"([a-z_0-9]+)'), re.compile(r'tgCmd\(\s*(?:string\.format\()?"([a-z_0-9]+)'),
         re.compile(r'write\(\s*(?:string\.format\()?"([a-z_0-9]+)[ %\\]'), re.compile(r'"(trigbtn|chestbtn|itembtn|seats)\b')]
for mod in ('CoopProbe', 'CoopSeamless', 'CoopProgress'):
    for i, l in enumerate(src.get(mod, [])):
        if 'CoopNative.cmd' in l or 'vmCmd(' in l or 'tgCmd(' in l or 'c:write(' in l:
            for p in pat_s:
                for m in p.finditer(l):
                    senders[m.group(1)].append((mod, i))
# senders, second way: a Lua string literal that starts with a handler's name ("name ", "name %", "name\\n" or "name") on a line
# that is no comment and no log text
for mod in ('CoopProbe', 'CoopSeamless', 'CoopProgress'):
    for i, l in enumerate(src.get(mod, [])):
        t = l.lstrip()
        if t.startswith('--') or 'log(' in l or 'print(' in l:
            continue
        for m in re.finditer(r'"([a-z_0-9]+)(?:[ %"]|\\n)', l):
            nm = m.group(1)
            if nm in handlers and (mod, i) not in senders[nm]:
                senders[nm].append((mod, i))
cmd_rows = []
for name in sorted(set(handlers) | set(senders)):
    h = handlers.get(name, [])
    s = senders.get(name, [])
    note = ''
    if len(set(h)) > 1:
        note = 'handled %d times (only the first branch runs)' % len(set(h))
        warnings.append('command "%s" has %d native handlers (lines %s): only the first runs' % (name, len(set(h)), ', '.join(str(x + 1) for x in sorted(set(h)))))
    if s and not h:
        # prefix matches: a handler may take a longer name ("guest" vs "guestmem")
        pref = [k for k in handlers if name.startswith(k) or k.startswith(name)]
        if not pref:
            note = 'sent but no native handler found'
            warnings.append('command "%s" is sent (%s) but no native handler was found' % (name, ', '.join(where(m, i) for m, i in s[:3])))
    if h and not s and not note:
        note = 'manual (typed into CoopProbe.cmd, no mod sends it)'
    cmd_rows.append((name, ', '.join('native:%d' % (x + 1) for x in sorted(set(h))[:4]) or '-',
                     ', '.join(where(m, i) for m, i in s[:4]) or '-', note))

# ---------- guest -> host kinds ----------
kind_send = collections.defaultdict(list)
kind_recv = collections.defaultdict(list)
# kinds CoopNative takes itself on the host (kind == N / k == N in the native source)
for i, l in enumerate(src['native']):
    for m in re.finditer(r'\b(?:kind|k|fk) == (\d+)\b|16777216 == (\d+)', l):
        kind_recv[int(m.group(1) or m.group(2))].append(('native', i))
for mod in ('CoopProbe', 'CoopProgress'):
    for i, l in enumerate(src.get(mod, [])):
        if l.lstrip().startswith('--'):
            continue
        # fsToHost(N, ...), pcall(fsToHost, N, ...) and the fallback tables (kind = N)
        for m in re.finditer(r'fsToHost(?:\(|,)\s*(\d+)\s*,|\bkind = (\d+)\b', l):
            kind_send[int(m.group(1) or m.group(2))].append((mod, i))
        if 'msgs' in l:   # fsStrSend's message list ({ 40, ... })
            for m in re.finditer(r'\{ (\d+), ', l):
                kind_send[int(m.group(1))].append((mod, i))
        for m in re.finditer(r'kind == (\d+)', l):
            kind_recv[int(m.group(1))].append((mod, i))
kind_rows = []
for k in sorted(set(kind_send) | set(kind_recv)):
    s, r = kind_send.get(k, []), kind_recv.get(k, [])
    note = ''
    if s and not r:
        note = 'sent, no handler'
        warnings.append('message kind %d is sent (%s) but nothing handles it' % (k, ', '.join(where(m, i) for m, i in s[:3])))
    kind_rows.append((k, ', '.join(where(m, i) for m, i in s[:4]) or '-', ', '.join(where(m, i) for m, i in r[:4]) or '-', note))

# ---------- host -> guest ClientMessage texts ----------
cm_send = collections.defaultdict(list)
cm_recv = collections.defaultdict(list)
for mod in ('CoopProbe', 'CoopSeamless', 'CoopProgress'):
    for i, l in enumerate(src.get(mod, [])):
        for m in re.finditer(r'ClientMessage\(\s*(?:string\.format\()?"(Coop[A-Za-z]+)', l):
            cm_send[m.group(1)].append((mod, i))
        for m in re.finditer(r'(?:find|match|sub)\(\s*"\^?(Coop[A-Za-z]+)', l):
            cm_recv[m.group(1)].append((mod, i))
        for m in re.finditer(r'== "(Coop[A-Za-z]+)"', l):
            cm_recv[m.group(1)].append((mod, i))
cm_rows = []
for k in sorted(set(cm_send) | set(cm_recv)):
    s, r = cm_send.get(k, []), cm_recv.get(k, [])
    note = 'sent, never read' if s and not r else ''
    cm_rows.append((k, ', '.join(where(m, i) for m, i in s[:3]) or '-', ', '.join(where(m, i) for m, i in r[:3]) or '-', note))

# ---------- ini switches ----------
sw_read = collections.defaultdict(list)
for mod in ('CoopProbe', 'CoopSeamless', 'CoopProgress'):
    for i, l in enumerate(src.get(mod, [])):
        for m in re.finditer(r'iniHas\(\s*"([a-z_0-9]+)=([0-9a-z]+)"', l):
            sw_read[m.group(1)].append((mod, i, m.group(2)))
for i, l in enumerate(src['native']):
    for m in re.finditer(r'strstr\(\s*[a-z_0-9]+\s*,\s*"([a-z_0-9]+)=([0-9a-z]+)"\)', l):
        sw_read[m.group(1)].append(('native', i, m.group(2)))


def ini_keys(path):
    out = {}
    if not os.path.exists(path):
        return out
    for l in lines(path):
        t = l.strip()
        if not t or t[0] in ';#[' or '=' not in t:
            continue
        k, v = t.split('=', 1)
        out[k.strip()] = v.strip()
    return out


inis = {k: ini_keys(v) for k, v in INIS.items()}
LOGWORDS = ('trace', 'census', 'watch', 'probe', 'rec', 'log', 'study', 'diag', 'dump', 'test_')
TEST_AIDS = ('auto_boss_hp1', 'auto_continue')   # known test conveniences: on in the test inis on purpose
sw_rows = []
for k in sorted(sw_read):
    reads = sw_read[k]
    vals = sorted(set(v for _, _, v in reads))
    default = 'on (off with %s=0)' % k if vals == ['0'] else ('off (on with %s=1)' % k if '1' in vals and '0' not in vals else 'see code (' + '/'.join(vals) + ')')
    state = ' / '.join('%s %s' % (n, inis[n].get(k, '-')) for n in ('kit', 'test host', 'test guest', 'repo example'))
    mods = sorted(set(m for m, _, _ in reads))
    sw_rows.append((k, default, state, ', '.join(where(m, i) for m, i, _ in reads[:4]), ', '.join(mods)))
    # a switch the test inis turn on and the kit lacks, read by code that is not a log/trace switch: worth a look
    if '1' in vals and inis['test host'].get(k) == '1' and inis['kit'].get(k) != '1' and not any(w in k for w in LOGWORDS) and k not in TEST_AIDS:
        warnings.append('switch "%s" is on in the test inis but not in the kit (read at %s): does a kit feature depend on it?' % (k, ', '.join(where(m, i) for m, i, _ in reads[:3])))

# ---------- the test copies' inis against the kit's ----------
# a setting that differs only by an explicit "=0" for a default-off switch (or "=1" for a default-on one) changes nothing; the rest
# is how our tests run differently from the players' games
dflt = {}
for k, reads in sw_read.items():
    vals = set(v for _, _, v in reads)
    dflt[k] = '1' if vals == {'0'} else ('0' if '1' in vals and '0' not in vals else None)
diff_rows = []
for k in sorted(set(inis['test host']) | set(inis['test guest'])):
    kv = inis['kit'].get(k, dflt.get(k))
    for who in ('test host', 'test guest'):
        tv = inis[who].get(k)
        if tv is None:
            continue
        if tv != kv:
            diff_rows.append((k, who, tv, inis['kit'].get(k, '(not set: %s)' % ('on' if dflt.get(k) == '1' else 'off' if dflt.get(k) == '0' else '?'))))

# ---------- files between the mods ----------
f_w = collections.defaultdict(set)
f_r = collections.defaultdict(set)
for mod, ls in src.items():
    for i, l in enumerate(ls):
        for m in re.finditer(r'(Coop(?:Native|Probe|Seamless|Progress)\.[a-z_0-9]+)', l):
            fn = m.group(1)
            if fn.endswith('.ini') or fn.endswith('.log') or fn.endswith('.asi'):
                continue
            mode_w = ('"w"' in l or '"a"' in l or 'fopen' in l and ('"w"' in l or '"a"' in l) or 'write' in l)
            (f_w if mode_w else f_r)[fn].add(mod)
file_rows = [(fn, ', '.join(sorted(f_w.get(fn, []))) or '-', ', '.join(sorted(f_r.get(fn, []))) or '-') for fn in sorted(set(f_w) | set(f_r))]


def table(head, rows):
    out = ['| ' + ' | '.join(head) + ' |', '|' + '---|' * len(head)]
    for r in rows:
        out.append('| ' + ' | '.join(str(x).replace('|', '/') for x in r) + ' |')
    return '\n'.join(out)


doc = ['# Mod wiring index (generated by tools/make_index.py - do not edit by hand)', '',
       'Sources: ' + ', '.join('%s (%d lines)' % (k, len(v)) for k, v in src.items()), '',
       '## Warnings (%d)' % len(warnings), ''] + ['- ' + w for w in warnings] + [
       '', '## CoopNative.cmd commands (%d)' % len(cmd_rows), '', table(('command', 'native handler', 'sent from', 'note'), cmd_rows),
       '', '## Guest -> host message kinds (%d)' % len(kind_rows), '', table(('kind', 'sent from', 'handled at', 'note'), kind_rows),
       '', '## Host -> guest ClientMessage texts (%d)' % len(cm_rows), '', table(('text', 'sent from', 'read at', 'note'), cm_rows),
       '', '## Ini switches (%d)' % len(sw_rows), '', table(('switch', 'default', 'kit / test host / test guest / repo example', 'read at', 'mods'), sw_rows),
       '', '## Test copies against the kit (%d real differences)' % len(diff_rows), '',
       'Settings where a test copy runs differently from the kit (explicit values equal to the default left out).', '',
       table(('switch', 'copy', 'test value', 'kit value'), diff_rows),
       '', '## Files between the mods (%d)' % len(file_rows), '', table(('file', 'written by', 'read by'), file_rows), '']
with open(OUT, 'w', encoding='utf-8') as f:
    f.write('\n'.join(doc))
print('%d commands, %d kinds, %d client messages, %d switches, %d files -> %s' % (len(cmd_rows), len(kind_rows), len(cm_rows), len(sw_rows), len(file_rows), OUT))
print('WARNINGS (%d):' % len(warnings))
for w in warnings:
    print(' - ' + w)
