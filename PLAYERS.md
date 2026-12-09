# Code Vein seamless co-op: player guide (draft)

This is the short version for players. The developer notes, the full switch list and the research are in `README.md`.

**Status:** not released yet. Tested from a New Game to the first boss, Home Base and the Ridge of Frozen Souls boss with
its memory. Expect rough edges in later stages and tell us about them (see Reporting a problem).

## What it does

- One continuous session: the guest stays in the host's world through deaths, boss kills, memories, Mistle teleports,
  Home Base trips and walking between stages.
- Cutscenes are watched together, whoever starts them. Skips by the host count for both.
- The story is the host's. A conversation the host has is kept for the guest until he has heard it himself, and a
  cutscene that needs it waits until he has caught up (short notice in the top-left corner). Blood codes from
  conversations are each player's own.
- Resting at a Mistle resets the enemies for everyone, as in single player. Everyone can open their own Mistle menu,
  level up and change gear.
- The guest can open doors and light Mistles in the host's world; they count in his own world too.
- Items on the ground are per player: each player sees what their own save has not picked up yet.
- Boss rewards and the story position reached together also count in the guest's own world.

## Install (game closed, on every PC)

Everything goes into `<game folder>\CodeVein\Binaries\Win64`.

1. Unpack the kit there (UE4SS, the ASI loader, `plugins\CoopNative.asi`, `plugins\CoopNative.ini` and the three mods
   under `ue4ss\Mods`).
2. Copy `seamless_coop_settings.ini.example` to `seamless_coop_settings.ini` in the same folder and set the same
   `cooperative_password` on every PC.
3. Start the game as usual (Steam). The title screen shows the kit version next to the game's.

Everyone in a group needs the same kit version; a different version is noted in the log at the join.

## Playing

- **Host:** send a distress signal once (or set `auto_host = always`). After that the mod opens your world again by itself.
- **Guest:** search for distress signals once (or set `auto_join = always`). The search joins the first host with the
  same password and re-joins after a disconnect.
- Mistle teleports and Home Base trips ask everyone first (vote). A memory also asks before it starts.
- **Stuck?** Press **F8** (either player): the guest's character is put beside the host's, with the health it had.
  It waits while a cutscene plays and works once every 20 seconds. The key can be changed (`unstuck_key`).

## Settings (`seamless_coop_settings.ini`)

Each line is explained in the file. The main ones:

| Section | Setting | Choices |
|---|---|---|
| Session | `cooperative_password` | the same text on every PC |
| Session | `auto_host`, `auto_join` | `auto`, `always`, `off` |
| Votes | `teleport_vote`, `memory_vote`, `partner_vote` | `on`, `off` |
| Rewards | `shared_boss_rewards`, `guest_story_progress` | `on`, `off` |
| Difficulty | `enemy_health_per_player` and the three others | percent per extra player, 0 to 1000 |
| Story | `story_mode` | `host` (the host's story, conversations kept for the guest), `off` |
| Story | `story_scene_gate` | `block`, `warn`, `off` |
| World | `rest_resets_enemies` | `on`, `off` |
| Help | `unstuck_key` | a key (`F8`), keys joined with `+`, or `off` |

## Your saves

- At every start the mod copies your saves to `ue4ss\Mods\CoopProgress\backups\<date-time>\` before anything is written.
- As a guest, your game saves whenever the host's game saves (when the host rests at a Mistle or quits). Your level,
  Haze, items and blood codes are kept, and when you load alone you start at the Mistle where the group last rested.
- If your character's name or look ever changes after a co-op session (a known bug we are hunting), the mod stops the
  game's saving and shows a message: restart the game, and your own character loads from your save again.
- Keep your own backups too while the mod is in testing.

## Known issues

- Rarely, a cutscene or a memory start is slightly out of step between the two screens.

## Reporting a problem

The mod collects the logs of the previous game run at every start into `plugins\CoopLogs\` (a zip with the game's log,
UE4SS's log, CoopNative's log and the story journal). After a problem, start the game once more on both PCs, then send
the newest zip from the host and from the guest with a few words about what happened and roughly when. The logs contain
your Steam names; share them privately, not in public posts.
