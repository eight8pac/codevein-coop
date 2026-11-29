"""Merge the host's and the guest's logs of one one-PC run into one timeline of the level changes (11-28, loading screen study).
Both copies run on the same PC, so their clocks are the same. Usage: python -I timeline.py <rec folder> [from HH:MM:SS] [to HH:MM:SS]
The folder holds CoopNative-game.log / CoopNative-game2.log / UE4SS-game.log / UE4SS-game2.log (host = game, guest = game2)."""
import re, sys, os

NATIVE = [
    (r'memory start: PlayMemoryResidue', 'MEMORY START'),
    (r'memory end', 'memory end'),
    (r'ST ScenarioManager:PlayLargePoly ctx=\S+ arg "([^"]+)"', 'cutscene {0}: flow starts'),
    (r'ST ScenarioManager:PlaySpecialPoly ctx=\S+ arg "([^"]+)"', 'blood code scene {0}: starts'),
    (r'TRACE ScenarioManager:PrepareLargePolySequence', 'cutscene: prepare'),
    (r'TRACE ScenarioManager:PlayLargePolySequence', 'cutscene: PLAYS'),
    (r'ST ScenarioActor:OnMovieScenePlay', 'scene sequence plays'),
    (r'ST ScenarioManager:FinishScenario', 'scene finished'),
    (r'ST ScenarioActor:TakeArticle', 'blood code taken'),
    (r'scene: RequestSkipEvent\(\S+\) -> (\d)', 'skip -> {0}'),
    (r'scene start: (.*)', 'sync: {0}'),
    (r'scene flags: ready own (\d) partner (\d)', 'prepared: own {0} partner {1}'),
    (r'player move: game mode spawn for (player 0|another controller|our controller)', 'MOVE ({0}): placeholder'),
    (r'TRACE FadeUIComponentIF:RequestLoadingFade', 'LOADING SCREEN requested'),
    (r'FADE RequestLoadingFade\(.*usage (\d+)', 'LOADING SCREEN (usage {0})'),
    (r'FADE RequestSolidFade\(.*usage (\d+)', 'solid fade (usage {0})'),
    (r'FADE RequestTeleportFade\(.*usage (\d+)', 'teleport fade (usage {0})'),
    (r'FADE SetSolidFadeAsLoadingScreen', 'solid fade as loading screen'),
    (r'FADE RequestUnfade\(.*usage (\d+)', 'UNFADE (usage {0})'),
    (r'tp watch: driver \S+ running \d state \d+ (\w+)', 'teleport driver: {0}'),
    (r'hb: Home Base levels are coming', 'Home Base levels requested'),
    (r'appear lock v6: stuck.*count (\d+)', 'lock reset (count {0})'),
    (r'arrival gate: (.*)', 'GATE {0}'),
    (r'scene: (.*)', '{0}'),
]
LUA = [
    (r'streaming: (\d+) level\(s\) busy', 'levels: {0} still loading'),
    (r'streaming: settled', 'levels: all loaded'),
    (r'guest restore: (.*)', 'restore: {0}'),
    (r'cutscene: guest character', 'guest hidden on host screen'),
    (r'cutscene over', 'guest shown again on host screen'),
    (r'blood-code sync: (.*)', 'blood code: {0}'),
    (r'scene relay: (.*)', 'relay: {0}'),
    (r'arrival gate: (.*)', 'GATE {0}'),
]
def read(path, rules, who, lua):
    out = []
    if not os.path.exists(path): return out
    for line in open(path, encoding='utf-8', errors='replace'):
        if lua:
            m = re.search(r'\] (\d\d:\d\d:\d\d\.\d\d\d) (.*)$', line)
        else:
            m = re.match(r'(\d\d:\d\d:\d\d\.\d\d\d) (.*)$', line)
        if not m: continue
        t, text = m.group(1), m.group(2)
        for pat, fmt in rules:
            r = re.search(pat, text)
            if r:
                out.append((t, who, fmt.format(*r.groups())[:110]))
                break
    return out
d = sys.argv[1]
lo = sys.argv[2] if len(sys.argv) > 2 else '00:00:00'
hi = sys.argv[3] if len(sys.argv) > 3 else '99:99:99'
ev = []
ev += read(os.path.join(d, 'CoopNative-game.log'), NATIVE, 'HOST ', False)
ev += read(os.path.join(d, 'CoopNative-game2.log'), NATIVE, 'GUEST', False)
ev += read(os.path.join(d, 'UE4SS-game.log'), LUA, 'HOST ', True)
ev += read(os.path.join(d, 'UE4SS-game2.log'), LUA, 'GUEST', True)
ev.sort(key=lambda e: e[0])
last = None
for t, who, text in ev:
    if not (lo <= t <= hi): continue
    key = (who, text)
    if key == last: continue
    last = key
    pad = '' if who.startswith('HOST') else ' ' * 48
    print(f'{t} {who} {pad}{text}')
