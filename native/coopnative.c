// CoopNative: native (C) hooks for the Code Vein co-op project, loaded by Ultimate ASI Loader (winmm.dll proxy).
// Probe stage: inline MinHook detours. GetRescueSignalState (exec thunk) logs state changes; the session state-machine
// handler logs every internal event with a backtrace and can veto event 0x1F (only when explicitly enabled, see below).
// A command file lets Lua ask for memory reads (vtable lookups) that UE4SS Lua cannot do itself.
// The exe has no ASLR (DYNAMIC_BASE off), so UFunction exec thunk addresses from the UE4SS object dump are fixed.
#include <windows.h>
#include <shlobj.h>
#include <stdio.h>
#include <time.h>
#include <stdint.h>
#include <share.h>
#include <io.h>
#include <string.h>
#include <ctype.h>
#include <math.h>
#include "MinHook.h"

#define ADDR_EXEC_GET_RESCUE_SIGNAL_STATE 0x140A04EC0ULL

static FILE *g_log;
static char g_log_name[24] = "CoopNative.log";   // the file this session writes (CoopNative.log.1 when the first one is held)
static CRITICAL_SECTION g_log_lock;

static void logf_(const char *fmt, ...) {
    SYSTEMTIME t; GetLocalTime(&t);
    EnterCriticalSection(&g_log_lock);
    if (g_log) {
        fprintf(g_log, "%02d:%02d:%02d.%03d ", t.wHour, t.wMinute, t.wSecond, t.wMilliseconds);
        va_list ap; va_start(ap, fmt); vfprintf(g_log, fmt, ap); va_end(ap);
        fputc('\n', g_log); fflush(g_log);
    }
    LeaveCriticalSection(&g_log_lock);
}

// UE 4.18 exec thunk: static void execX(UObject* Context, FFrame& Stack, void* const Result)
typedef void (*exec_fn)(void *context, void *stack, void *result);
static void trace_reset(void);   // boot trace (defined with the trace slots)
static exec_fn g_orig_get_state;
static volatile LONG g_calls;
static volatile LONG g_last_state = -1;

// Replay of a vetoed end (session 7): a guest held by the veto never retries leaving, so after a boss kill the host's outro waits
// for him forever. CoopProbe sends "replay" when the boss rewards arrive and its own character is dead; the vetoed call is then
// made for real here, on the game thread (Lua polls GetRescueSignalState from it), and only on the same session manager object.
typedef void (*endcoop_fn)(void *sm);
static void *volatile g_vetoed_sm;
static volatile LONG g_vetoed_kind, g_replay_pending;   // kind 1 = SwitchToEndCoop, 2 = EndCooperativeMode
static endcoop_fn g_orig_end_coop, g_orig_switch_end_coop;

// R4 stage 1 (vestige_menu=1): the Mistle menu WDT_CheckpointMenu_C disables its memory/restoration pieces whenever
// GetRescueSignalState(self) is not Idle. Answer Idle (0) only when the calling Blueprint frame's object (FFrame + 0x18) is of the
// menu's class (UObject + 0x10), whose address CoopProbe sends once ("menuclass <hex>"). A Lua hook on this function froze the game
// when the distress signal was sent (2026-10-27), hence native.
static volatile LONG g_vestige_enabled, g_vestige_overrides;
static volatile uintptr_t g_menu_class;
static int readable(uintptr_t a, size_t len);
static int from_menu(void *stack) {
    uintptr_t cls = g_menu_class;
    if (!cls || !stack || !readable((uintptr_t)stack + 0x18, 8)) return 0;
    uintptr_t obj = *(uintptr_t *)((uintptr_t)stack + 0x18);
    return obj && readable(obj + 0x10, 8) && *(uintptr_t *)(obj + 0x10) == cls;
}

// Guest level-up (R6, session 8). CheckPointUIComponent:LevelUpPlayer (thunk 0x140A842C0) -> 0x14099C350(context, UpLevel) fetches
// "the player character" with 0x141DF4530(context, 0) and sends it the level-up message (0x2c). On a guest that lands on his network
// copy: the haze goes, the level does not. So the host does it on the guest's character: the guest's game sends Server_AddExp(0) once
// per level (harmless), the host's CoopNative counts those from a component that is not its own and runs 0x14099C350 with the player
// lookup redirected to the guest's pawn (first address in CoopNative.protect) for the duration of the call, on the game thread.
#define ADDR_GET_PLAYER_CHAR 0x141DF4530ULL
#define ADDR_LEVEL_UP 0x14099C350ULL
#define ADDR_EXEC_SERVER_ADDEXP 0x140ADA400ULL
#define ADDR_EXEC_OTHER_PLAYER_NUM 0x140A04E10ULL   // AppOnlineWrapper::GetOnlineOtherPlayerNum exec thunk
#define ADDR_EXEC_IS_CREATE_SESSION 0x140A053D0ULL  // AppSessionManager::IsCreateSession exec thunk
#define ADDR_EXEC_SPAWN_TO_CHECKPOINT 0x140A846B0ULL  // CheckPointUIComponent::RequestPlayerSpawnToCheckPoint exec thunk
#define ADDR_EXEC_FINISH_BOSS 0x140A44990ULL
#define ADDR_EXEC_FLOW_DIAGRAM 0x140A448E0ULL   // BossAreaBase::MulticastExecuteFlowDiagramWithCallback(EBossAreaFlowDiagramType) thunk   // BossAreaBase::MulticastFinishBossBattle(bool bWithDisconnect) exec thunk
typedef void *(*getplayerchar_fn)(void *ctx, int index);
typedef uint8_t (*levelup_fn)(void *ctx, int uplevel);
static getplayerchar_fn g_orig_get_player_char;
static levelup_fn g_orig_level_up;
static volatile uintptr_t g_override_player;
static volatile DWORD g_override_tid;
static volatile uintptr_t g_levelup_ctx, g_levelup_pawn;
static volatile LONG g_levelup_n, g_levelup_pending, g_guest_levelups;
static volatile LONG g_levelup_relay;   // set from the ini in read_settings
static volatile LONG g_vestige_keep;    // vestige_keep=1: the restoration screen sees no session (R4 stage 2, session 9)
static volatile uintptr_t g_restore_class;  // BP_BCRestorationUIComponent_C class, sent by CoopProbe ("restclass <hex>")
static volatile LONG g_keep_outro;        // keep_outro=1: keep the guest through a boss kill (outro/memory work, sessions 8-10)
static volatile LONG g_fog_free;          // fog_free=1: the area-entry end of co-op is skipped for every field change (walking through the opened co-op fog), not only in a teleport window
static volatile LONG g_guest_outro;       // guest_outro=1 (guest): play the outro along, block his own copy of the memory
// Vestige memories for the guest (vestige_relay=1, guest; owner 2026-11-24: "i'd prefer we do the memory together"): a memory he
// starts from his restoration screen cannot run on his PC alone (no memory ground on the host = he falls, 10-30). When his
// PlayMemoryResidue comes right after calls from his restoration screen, its symbol goes to CoopNative.memreq; CoopProbe sends it to
// the host, whose game plays the same memory, and the memory-start group teleport brings him in next to the host (as after a boss).
static volatile ULONGLONG g_restore_seen_at;
static int g_vest_relay;
static int g_mem_vote;                        // memory_vote=1
// (kit 253) the restoration list is open with other players around (CoopProbe: "restui 1 host" / "restui 1 guest" every second,
// "restui 0" when closed): the confirm's Yes waits for the memory vote, the scenario hooks go in early, and on the host the
// restoration's session check arms the memory start (before its teleport: 11-25 the arming came after the host's new character)
static volatile LONG g_restui_on, g_restui_host;
static volatile ULONGLONG g_restui_at;
static int restui_fresh(void) { return g_restui_on && GetTickCount64() - g_restui_at < 3000; }
static volatile LONG g_coop_on;
static volatile LONG g_coop_host;
static volatile ULONGLONG g_coop_at, g_vest_menu_at;
static volatile ULONGLONG g_coop_since;   // (11-27) when co-op came on (g_coop_at is the last "coop" line, refreshed all the time)
static volatile LONG g_partner_vote;   // partner vote (defined again with its code further down)
static volatile LONG g_guest_story_partner_skip;   // guest_story_partner_skip=1 (guest only; story audit 11-27)
static volatile LONG g_guest_flow_dedupe;          // guest_flow_dedupe=1 (guest only; 11-27 co-op chain trace)
static volatile LONG g_coop_keep;                  // coop_keep=1 (both roles; 11-27 owner: the connection should persist)
static volatile LONG g_guest_skip_bc;              // guest_skip_bc_scene=1 (guest only; fallback B, 11-27)
static volatile LONG g_mem_solo;                   // memory_solo_setup=1 (both roles, 11-27): memory characters take the solo setup, v5 off
static volatile LONG g_guest_restore;              // guest_restore=1 (host, 11-27): the game's own player move for the guests too
static volatile LONG g_gr_together;                // guest_restore_together=1 (host): his move started in the same call as ours (crashed 11-27 21:08)
static volatile uintptr_t g_gh_char;               // guest: the host's character on this PC (CoopProbe "hostchar"), 0 while there is none
static volatile ULONGLONG g_gh_char_at;            // when it last changed
static volatile LONG g_gw_host = 1;                // guest_wait_host_move (guest, default on; 0 = off)
static volatile ULONGLONG g_special_poly_at;       // ScenarioManager:PlaySpecialPoly seen here (the blood code scene)
static volatile ULONGLONG g_hb_npc_at;             // (11-27) Home Base levels coming (CoopProbe "hbnpc"): its NPCs take the solo setup, 5 min
static volatile uintptr_t g_player_vt;             // vtable of a player character (our own pawn when it is one), for "every character but players"
static volatile LONG g_bc_order = 1;               // bc_order_wait (both, default on; 0 = off)
static volatile LONG g_host_guard = 1;             // host_actor_guard (both, default on; 0 = off)
static volatile LONG g_arr_on;                     // arrival_sync=1 (both, default off): the shared loading-screen release (11-28)
static volatile uintptr_t g_bc_actor;              // the blood code scene's actor (ScenarioActor:TakeArticle)
static volatile ULONGLONG g_bc_fadein_at;          // its closing fade began (ScenarioActor:LocalFadeInEx on it)
static volatile LONG g_iface_guard;                // iface_guard (both, default on; 11-27): interface lookups on freed objects answer "none"
static volatile LONG g_guest_talk_prompt;
static volatile LONG g_guest_mem;                  // (12-09) guest_memory=1 (both): a guest may restore a vestige; the host's game makes the trip
static volatile ULONGLONG g_guestmem_block_at;     // guest: his own restoration's trip is not made (the next restoration loading screen, 20 s)
static volatile LONG g_restdlg_name;              // (12-09) name index of 'VestigeRestoreConfirmDialog' (CoopProbe)
static volatile LONG g_rsync_on;                   // (12-09) restore_sync=1 (both): a restoration memory starts on both PCs together (owner blueprint)
// (12-10) party framework (more than one guest), defined with the lobby code further down; used by the command reader
static volatile LONG g_max_players;
static volatile LONG g_game_open;
static volatile ULONGLONG g_game_open_at;
static volatile uintptr_t g_host_char;   // a guest's PC: the host's character (CoopProbe, "hostchar")
static volatile LONG g_vest_vote_confirm;           // (12-09) vestige_vote_confirm=1: the restoration's vote at its confirm, not at the menu           // (12-09) guest_talk_prompt=1: NPC talk prompts on the guest
static volatile LONG g_arrival_shown;               // (12-09) the join notice of this session was shown
static volatile LONG g_quiet_arrival;              // quiet_arrival=1 (both, 11-27): "{guestname} has rushed over" / "You have come to the aid" only at the join
static volatile LONG g_in_spawn_impl;              // inside the Mistle / menu teleport (RequestPlayerSpawnToCheckPoint impl)
static volatile ULONGLONG g_quiet_until;
static volatile ULONGLONG g_own_death_at, g_keep_veto_at;
static volatile ULONGLONG g_window_processed_at, g_buddymenu_at, g_partner_hold_at;
static volatile uintptr_t g_talk_scenes[16];   // talk/menu scenes for the partner vote (defined again further down)
static volatile LONG g_talk_scene_n;
static int coop_fresh(void) { return g_coop_on && GetTickCount64() - g_coop_at < 6000; }
static char g_dir[MAX_PATH];   // tentative definition (also further down)
static int memvote_pass_fresh(int consume) {
    char pp[MAX_PATH + 32];
    snprintf(pp, sizeof pp, "%sCoopNative.memvotepass", g_dir);
    WIN32_FILE_ATTRIBUTE_DATA fa;
    if (!GetFileAttributesExA(pp, GetFileExInfoStandard, &fa)) return 0;
    FILETIME now; GetSystemTimeAsFileTime(&now);
    ULONGLONG ft = ((ULONGLONG)fa.ftLastWriteTime.dwHighDateTime << 32) | fa.ftLastWriteTime.dwLowDateTime;
    ULONGLONG nt = ((ULONGLONG)now.dwHighDateTime << 32) | now.dwLowDateTime;
    int fresh = nt >= ft && nt - ft < 120ULL * 10000000ULL;
    if (consume || !fresh) DeleteFileA(pp);
    return fresh;
}
static char g_dir[MAX_PATH];   // tentative definition (also further down)
static void note_restore_seen(void) {
    static ULONGLONG last;
    ULONGLONG now = GetTickCount64();
    g_restore_seen_at = now;
    if (now - last < 5000) return;
    last = now;
    char p[MAX_PATH + 32];
    snprintf(p, sizeof p, "%sCoopNative.restseen", g_dir);
    FILE *f = fopen(p, "w");
    if (f) { fprintf(f, "%llu\n", (unsigned long long)now); fclose(f); }
}
static volatile uintptr_t g_mem_held_actor;   // the scenario actor whose memory waits for the vote
static volatile ULONGLONG g_mem_held_at;
static void mem_held_release(const char *why) {
    uintptr_t a = g_mem_held_actor;
    if (!a) return;
    g_mem_held_actor = 0;
    if (readable(a + 0x430, 4)) *(volatile uint32_t *)(a + 0x430) &= ~0x100u;
    logf_("memory vote: held memory released without playing it (%s); the flow goes on", why);
}
// The companions' talk menus (BP_Scenario_Base01_<Io|leda|cyllene|thebe|themisto|relics>_Menu_C) ask IsOnlineMultiplay once (their
// only call) and show CommonDialogText_UnavailableInMultiplayer for "Restore vestiges" (Event_RecoverBC) instead of opening the
// restoration screen (2026-11-24, both PCs). With vestige_keep=1 the IsOnlineMultiplay exec thunk answers false when the calling object
// is one of those classes (class addresses from CoopProbe: "vestmenu <hex>").
#define VEST_MENU_N 16
static volatile uintptr_t g_vest_menu_cls[VEST_MENU_N];
static volatile LONG g_vest_menu_n, g_vest_menu_answers;
// (kit 250) by class NAME instead: CoopProbe sends the FName comparison index of each class name once at start ("vestmenuname <n>",
// "restname <n>"); a name index never changes, so nothing has to be looked up in a world that may be torn down (kit 249 looked the
// classes up by path every few seconds and crashed the guest at his join, 19:01:37, after Cyllene's menu class of his own world unloaded)
static volatile LONG g_vest_menu_names[VEST_MENU_N], g_vest_menu_names_n;
static volatile LONG g_restore_name = -1;
static int class_name_is(uintptr_t cls, LONG idx) { return idx > 0 && cls && readable(cls + 0x18, 4) && *(int *)(cls + 0x18) == idx; }
static volatile LONG g_guest_mem_block;   // guest_memory_block=1: block the guest's own memory copy (step a); off = both run it (step 2)
static volatile LONG g_partner_override = 1;
static volatile LONG g_scene_wait = 1;   // scene_start_wait=0: scenes in the memory window start without waiting for the other player
// (11-27, owner: the blood-code prompt goes on only when each player presses continue, so the next cutscene could start on one PC
// while the other still reads the prompt) CoopProbe sends "otherbusy 1" every second while the OTHER player's game reports that
// its blood-code scene still runs ("otherbusy 0" when it ends); the scene-start wait then goes on past its 10 s for as long as those
// reports stay fresh (4 s), 2 minutes at most, and writes plugins\CoopNative.waiting "1 <tick>" so CoopProbe shows a message.
static volatile ULONGLONG g_other_busy_at;
static volatile ULONGLONG g_memory_start_at;   // PlayMemoryResidue seen (both PCs): option A answers the partner checks for 15 min
static volatile LONG g_mem_solo_over;            // (11-27) the memory ended: memory_solo_setup stops (host: FinishMuseum / museum gone; guest: CoopMemoryEnd)
static void mem_solo_end(const char *why) {
    if (g_mem_solo && g_memory_start_at && !InterlockedExchange(&g_mem_solo_over, 1))
        logf_("memory: solo setup over (%s); characters set up the normal way again (setup count %d)", why, *(volatile int *)0x14413C404ULL);
}
static volatile LONG g_memstart_tp = 1;   // memory_start_teleport=0: no group teleport of the guest at the memory start (step 2)   // outro_partner_override=0: the four "partner ready" answers off (session 10)
// Player 0 on the host (session 10): the museum (memory) asks GetPlayerController(ctx, 0) whether "the player" is ready and stayed
// "not ready" on the host while a guest was connected. If the host's controller list put the guest first, index 0 would be the
// guest. The host's own controller and pawn come from CoopNative.tpinfo ("host <pc>", then "host <pawn>"); every index-0 answer
// that is not the host's is logged (always) and replaced by the host's own (only with keep_outro).
static volatile uintptr_t g_host_pc, g_host_pawn;
static volatile ULONGLONG g_outro_at_early;   // mirror of g_outro_at (set later in the file) for the player-0 override window
static int g_outro_window(void) { ULONGLONG t = g_outro_at_early; return t && GetTickCount64() - t < 600000; }
static volatile LONG g_pc0_swaps, g_pawn0_swaps;
static volatile ULONGLONG g_last_pc0_log, g_last_pawn0_log;
#define ADDR_GET_PLAYER_CONTROLLER 0x141DF42C0ULL
typedef void *(*getpc_fn)(void *ctx, int index);
static getpc_fn g_orig_get_player_controller;
static void *detour_get_player_controller(void *ctx, int index) {
    void *r = g_orig_get_player_controller(ctx, index);
    uintptr_t host = g_host_pc;
    if (index == 0 && host && r && (uintptr_t)r != host) {
        LONG n = InterlockedIncrement(&g_pc0_swaps);
        ULONGLONG now = GetTickCount64();
        if (now - g_last_pc0_log > 2000) {
            g_last_pc0_log = now;
            logf_("player 0: GetPlayerController(0) = 0x%llX, not the host's 0x%llX (%ld times)", (unsigned long long)(uintptr_t)r,
                  (unsigned long long)host, n);
        }
    }
    return r;
}
static void *detour_get_player_char(void *ctx, int index) {
    if (g_override_player && index == 0 && GetCurrentThreadId() == g_override_tid) return (void *)g_override_player;
    void *r = g_orig_get_player_char(ctx, index);
    // 10-30 09:42: replacing the character by the host pawn from tpinfo returned a destroyed pawn (tpinfo lags behind the
    // cutscene's respawns) and crashed the host; the controller check showed index 0 is the host anyway -> no character check
    uintptr_t host = 0;
    if (index == 0 && host && r && (uintptr_t)r != host && readable(host, 8)) {
        LONG n = InterlockedIncrement(&g_pawn0_swaps);
        ULONGLONG now = GetTickCount64();
        if (now - g_last_pawn0_log > 2000) {
            g_last_pawn0_log = now;
            logf_("player 0: GetPlayerCharacter(0) = 0x%llX, not the host's 0x%llX (%ld times)%s", (unsigned long long)(uintptr_t)r,
                  (unsigned long long)host, n, g_keep_outro ? " -> host's returned (keep_outro)" : "");
        }
    }
    return r;
}
// The level-up check 0x140593A20(iface, N) also needs haze >= cost, and on the host the guest's copy has haze 0 (his haze lives on
// his PC; Server_AddExp on the host does not change the copy). During our relayed level-up (override active on this thread) the
// check is answered "yes"; his menu has already spent the haze on his side.
#define ADDR_LEVEL_CHECK 0x140593A20ULL
typedef uint8_t (*lvlcheck_fn)(void *iface, int n);
static lvlcheck_fn g_orig_level_check;
static uint8_t detour_level_check(void *iface, int n) {
    if (g_override_player && GetCurrentThreadId() == g_override_tid) {
        uint8_t real = g_orig_level_check(iface, n);
        if (!real) logf_("level check for the relayed level-up: real answer 0 (haze), answering 1");
        return 1;
    }
    return g_orig_level_check(iface, n);
}
typedef void *(*getiface_fn)(void *obj, void *cls);   // (also declared with the lvlinfo code below)
static volatile uintptr_t g_lvlinfo_comp[4];
static volatile LONG g_lvlinfo_pending;
// The level getter (base+0x90 = 0x1461074C0) returns the stored level only when 0x140456A00(owner) is true (authority-like);
// otherwise it derives the level from the player data. The setter (0x14634EB80) stores the new level and writes GetLevel() into
// the player data, so on the guest it wrote the old, derived level back (update 45). During our direct level-up on this thread
// answer true for the guest's own pawn, so the new level reaches his player data.
#define ADDR_IN_CHARGE 0x140456A00ULL
typedef uint8_t (*incharge_fn)(void *owner);
static incharge_fn g_orig_in_charge;
static volatile uintptr_t g_force_in_charge;
static volatile DWORD g_force_tid;
static uint8_t detour_in_charge(void *owner) {
    if (g_force_in_charge && (uintptr_t)owner == g_force_in_charge && GetCurrentThreadId() == g_force_tid) return 1;
    return g_orig_in_charge(owner);
}
static void run_levelup(void) {
    uintptr_t ctx = g_levelup_ctx, pawn = g_levelup_pawn;
    LONG n = InterlockedExchange(&g_levelup_n, 0);   // reset: the relay adds one per Server_AddExp(0)
    if (!ctx || n <= 0) return;
    if (pawn) {
        // relay from a guest: ctx is his HumanContextComponent in our world. The message path (0x14099C350) never reached the real
        // level-up (update 44/45), so call HumanContextIF 0x1405A2E20 directly; the check is bypassed (thread override) because his
        // copy has no haze here.
        void *ifcls = ((void *(*)(void))0x140AD6680ULL)();
        uintptr_t iface = (uintptr_t)((getiface_fn)0x140EBF6A0ULL)((void *)ctx, ifcls);
        if (iface && readable(iface, 8)) {
            // update 47 levelled him up on his side (his status showed the new stats) but his max HP bar stayed: the host's copy
            // still had the old level. Set it here with the setter (base+0x88) while 0x140456A00 is forced true for his pawn (so
            // the setter's GetLevel uses the new value), then recompute his stats (base+0xB8 -> base+0xA0) like the level-up does;
            // no haze is spent here, he paid on his side.
            uintptr_t base = iface - 0x368, bvt = *(uintptr_t *)base;
            g_force_tid = GetCurrentThreadId(); g_force_in_charge = pawn;
            int lvl = ((int (*)(void *))*(uintptr_t *)(bvt + 0x90))((void *)base);
            ((void (*)(void *, int))*(uintptr_t *)(bvt + 0x88))((void *)base, lvl + (int)n);
            uint64_t st = ((uint64_t (*)(void *))*(uintptr_t *)(bvt + 0xB8))((void *)base);
            ((void (*)(void *, uint64_t))*(uintptr_t *)(bvt + 0xA0))((void *)base, st);
            int after = ((int (*)(void *))*(uintptr_t *)(bvt + 0x90))((void *)base);
            g_force_in_charge = 0;
            logf_("levelup (host, set): guest component 0x%llX level %d -> %d (stored, read while forced: %d)", (unsigned long long)ctx, lvl,
                  lvl + (int)n, after);
            // (12-01 00:03:04, owner: "leveling up kills the character") right after the stat recompute his character counted as dead on
            // both PCs (health 0) until his PC's keep-full set 1974: the recompute leaves current health at 0. He levels up at a Mistle,
            // where he is full anyway: his health goes to the new maximum here, in the same call, before the game's next tick sees 0.
            // CharacterHelper::GetMaxHealth 0x1404EA220(character) / SetHealth 0x14050D7B0(character, value) (the exec thunks' calls)
            {
                float mx = ((float (*)(void *))0x1404EA220ULL)((void *)pawn);
                if (mx > 1.0f && mx < 1000000.0f) {
                    ((void (*)(void *, float))0x14050D7B0ULL)((void *)pawn, mx);
                    logf_("levelup (host, set): his health set to the new maximum %.0f (the recompute leaves it at 0)", mx);
                } else logf_("levelup (host, set): his maximum health reads %.1f -> health left alone", mx);
            }
            g_lvlinfo_comp[0] = ctx; InterlockedExchange(&g_lvlinfo_pending, 1);
            return;
        }
    }
    if (pawn) { g_override_tid = GetCurrentThreadId(); g_override_player = pawn; }
    uint8_t r = ((levelup_fn)ADDR_LEVEL_UP)((void *)ctx, (int)n);
    g_override_player = 0;
    logf_("levelup: +%ld level(s) for %s0x%llX -> %u", n, pawn ? "pawn " : "the local player via ", (unsigned long long)(pawn ? pawn : ctx), r);
}
// Resync after the guest's Mistle menu: the join-time sender is stub 0x140465CA0 -> 0x145DC5E40(character) ("SyncAll": the
// character's ServerInitialDataSync via 0x1404634D0, which sends only while +0xB82 (bIsInitialSynced) is clear, then every component).
// CoopProbe clears the flags and sends "syncall <pawn>"; the call is made here on the game thread.
#define ADDR_SYNC_ALL 0x140465CA0ULL
static volatile uintptr_t g_syncall_pawn;
static volatile LONG g_syncall_pending;
static volatile LONG g_seatcam_pending;
static volatile uintptr_t g_seatcam_pc, g_seatcam_pawn;
static volatile LONG g_vols_pending;
static void run_volcheck(void);
static volatile LONG g_lsvon_n;
static void run_lsvon(void);
// Death notices (12-10, first 3-player session; owner: "the distress signal isnt actually lost. the message is wrong because it assumes
// native behavior"). The multiplayer notices come through UIHelper::MultiplayIconShow(context, FName key) (stub 0x1409C7CD0 ->
// 0x14735E740), the key naming the MultiplayTextTable line. With coop_keep a death no longer ends co-op, so the lines that say it
// does are wrong: CoopProbe sends "notekeys <from>:<to> ..." (name indices; to 0 = not shown), e.g. 0550 "{guestname} lost their
// strength... / A distress signal is being sent..." -> the game's own 0551 "{guestname} lost their strength...". Every key shown is
// logged (the first 60), so a notice still wrong shows up in the log with its key.
#define ADDR_MPICON_SHOW 0x1409C7CD0ULL
typedef void (*mpicon_fn)(void *ctx, uint64_t key);
static mpicon_fn g_orig_mpicon;
static volatile LONG g_note_n;
static volatile int32_t g_note_from[16], g_note_to[16];
static void detour_mpicon(void *ctx, uint64_t key) {
    int32_t idx = (int32_t)(uint32_t)key, num = (int32_t)(key >> 32);
    static volatile LONG logged;
    LONG lg = InterlockedIncrement(&logged);
    if (g_coop_keep && num == 0) {
        for (LONG i = 0; i < g_note_n && i < 16; i++) if (g_note_from[i] == idx) {
            if (!g_note_to[i]) { if (lg <= 60) logf_("notice: multiplayer notice (name #%d) not shown: it says co-op ends, but it goes on (coop_keep)", idx); return; }
            if (lg <= 60) logf_("notice: multiplayer notice (name #%d) -> the game's own #%d (without the part about co-op ending / the distress signal)", idx, g_note_to[i]);
            key = (uint64_t)(uint32_t)g_note_to[i];
            g_orig_mpicon(ctx, key);
            return;
        }
    }
    if (lg <= 60) logf_("notice: multiplayer notice (name #%d) shown as the game has it", idx);
    g_orig_mpicon(ctx, key);
}
// (01-01) the death messages do not come through MultiplayIconShow: the death code (0x146354A80) takes the line's name as text from a
// table (0510 / 0520 the host's own death, 0530 the host's death on a guest's PC, 0550 a guest's death) and calls 0x1409D10B0(character,
// name, arguments). So the rules above never applied: a guest still read "Your time as a guest has come to an end. You will be returned
// to the point at which you started". Same rules here, on while CoopProbe has sent its rules (death_notice_fix=0 = none sent).
#define ADDR_DEATH_MSG 0x1409D10B0ULL
typedef uint64_t (*deathmsg_fn)(void *ctx, const wchar_t *key, void *args);
static deathmsg_fn g_orig_deathmsg;
static uint64_t death_message(void *ctx, const wchar_t *key, void *args) {
    static volatile LONG logged;
    if (g_coop_keep && g_note_n > 0 && key && readable((uintptr_t)key, 38)) {
        LONG lg = InterlockedIncrement(&logged);
        // the same list as DN_RULES in CoopProbe: our own death as host 0510 / 0520, as guest 0130 / 0560 / 0570, the host's on a guest 0140 / 0530 / 0540
        static const wchar_t *const hide[] = { L"MultiplayText_0510", L"MultiplayText_0520", L"MultiplayText_0130", L"MultiplayText_0560", L"MultiplayText_0570",
                                               L"MultiplayText_0140", L"MultiplayText_0530", L"MultiplayText_0540" };
        int hit = 0;
        for (int i = 0; i < (int)(sizeof hide / sizeof *hide); i++) if (!wcscmp(key, hide[i])) hit = 1;
        if (hit) {
            if (lg <= 60) logf_("notice: death message %ls not shown: it says co-op ends, but it goes on (coop_keep)", key);
            return 0;
        }
        if (!wcscmp(key, L"MultiplayText_0550")) {
            if (lg <= 60) logf_("notice: death message %ls -> 0551 (without the part about the distress signal)", key);
            return g_orig_deathmsg(ctx, L"MultiplayText_0551", args);
        }
        if (lg <= 60) logf_("notice: message %ls shown as the game has it", key);
    }
    return g_orig_deathmsg(ctx, key, args);
}
// (01-01, I-35) a guest who fell for good first and watches has no character any more when the host falls too, so his game never starts
// its death screen: only the colour, then the camera jumped to the respawn. CoopProbe sends "deathfade <controller> <fade component>";
// the call is the one the game's own death makes (0x146334979: usage 102 = DeathPC, last flag 0). "unfade <component>" ends it.
#define ADDR_UI_REQUEST_DEATH_FADE 0x1409CB8E0ULL
typedef void (*uideathfade_fn)(void *ctx, void *caller, uint8_t usage, uint8_t up_count);
static volatile LONG g_dfade_pending;
static volatile uintptr_t g_dfade_ctx, g_dfade_comp;
static int obj_alive(uintptr_t o);
static void run_deathfade(void) {
    uintptr_t c = g_dfade_ctx, f = g_dfade_comp;
    if (!obj_alive(c) || !obj_alive(f)) { logf_("deathfade: controller or fade component gone -> nothing done"); return; }
    ((uideathfade_fn)ADDR_UI_REQUEST_DEATH_FADE)((void *)c, (void *)f, 102, 0);
    logf_("deathfade: the game's own death screen asked for (caller 0x%llX)", (unsigned long long)f);
}
// Own look after a respawn (12-10, first 3-player session: "after respawning, we took on the appearance of the host", on every
// screen; Rikka's report too). The game sends a character's look with the component's own sender (AvatarCustomizeComponent vtable
// +0x420, stub 0x140485360 -> 0x145E0FDF0): it builds the RPC's detail from the component's CURRENT look (0x14047BEB0(detail,
// component + 0x140)) and calls ServerParameterSync (stub 0x140A1D6F0), then the mask flag (0x140A1D780). A character the host spawns
// for a guest starts with the host's look, so after a respawn the guest's game sent that look back. Weapons, blood codes and stats
// come with the initial data sync from the guest's own save and were right. Fix on the guest (CoopProbe drives it): "lookcap <comp>"
// keeps a copy of our look from our first character of the session (the join, look right); while "lookguest 1", the sender sends that
// copy for every later character instead of the component's look, and "looksend <comp>" sends it once more for a new character. The
// host applies it and multicasts it to every player, ours included, as at the join.
#define ADDR_LOOK_SENDER   0x140485360ULL
#define ADDR_LOOK_RPC      0x140A1D6F0ULL
#define ADDR_LOOK_DETAIL   0x140479530ULL
#define ADDR_LOOK_CONVERT  0x14047BEB0ULL
#define ADDR_LOOK_MASK     0x140A1D780ULL
#define LOOK_DETAIL_SIZE   0xD00
typedef void (*look_sender_fn)(void *comp);
static look_sender_fn g_orig_look_sender;
static void *volatile g_look_saved;
static volatile LONG g_look_guest;
static volatile uintptr_t g_look_cap_comp, g_look_send_comp;
static volatile LONG g_look_cap_pending, g_look_send_pending;
static uintptr_t g_look_last_comp;
static ULONGLONG g_look_last_at;
static int read_small_file(const char *name, char *buf, size_t size);
static int g_look_apply_own;   // game thread: look_apply is for the character this PC controls
static void look_op_queue(int op, uintptr_t comp, uintptr_t mine);
static uint8_t *g_look_saved_refs;
static void look_send_saved(uintptr_t comp, const char *why) {
    void *d = g_look_saved;
    if (!d || !comp || !readable(comp + 0x140, 0x10)) return;
    ((void (*)(void *, void *))ADDR_LOOK_RPC)((void *)comp, d);
    ((void (*)(void *, uint8_t))ADDR_LOOK_MASK)((void *)comp, readable(comp + 0x15F8, 1) ? *(uint8_t *)(comp + 0x15F8) : 0);
    g_look_last_comp = comp; g_look_last_at = GetTickCount64();
    static volatile LONG n;
    if (InterlockedIncrement(&n) <= 60) logf_("look: our own look (kept from our first character of the session) sent for 0x%llX (%s)", (unsigned long long)comp, why);
}
static void detour_look_sender(void *comp) {
    if (g_look_guest && g_look_saved) {
        look_send_saved((uintptr_t)comp, "the game's own look sync");
        // the first moment of a new character of ours: another sex or first part than ours = it came with the host's look -> ours at once
        // (CoopProbe's check of the drawn parts follows a little later and covers the rest); look_mine=0 switches both off
        uintptr_t c = (uintptr_t)comp; const uint8_t *d = (const uint8_t *)g_look_saved;
        static char lini[32768];
        if (g_look_saved_refs && readable(c + 0x148, 0x38) && (*(uint8_t *)(c + 0x148) != d[0] || *(uint64_t *)(c + 0x178) != *(uint64_t *)(d + 0x30))
            && !(read_small_file("CoopNative.ini", lini, sizeof lini) && strstr(lini, "look_mine=0"))) {
            logf_("look: our new character came with another look -> ours put on here at once");
            look_op_queue(4, c, 0);
        }
        return;
    }
    g_orig_look_sender(comp);
}
// (12-31, owner: "each player should see their own character") our look in our scenes (on by default, scene_own_look=0 = off; CoopProbe drives it on a
// guest): while a scene has his camera, the host's character on HIS screen gets his own look (the copy kept since the join,
// g_look_saved), applied locally through the component's own handler of the look multicast (vtable +0x438, the call the
// MulticastParameterSync thunk 0x140A20C90 -> 0x1477F0C60 makes when a look arrives): no RPC, no other PC changes. The character's
// look before that is kept ("lookkeep <comp>") and put back when the scene ends ("lookrestore <comp>"); "lookown <comp>" applies ours.
#define LOOK_APPLY_SLOT 0x438
#define LOOK_KEEP_N 6
static struct { uintptr_t comp; void *d; uint8_t *refs; } g_look_keep[LOOK_KEEP_N];
static struct { int op; uintptr_t comp, mine; } g_look_ops[16];
// (12-31) live call (test_commands=1 only, test copies): "ncall <address> [a b c d]" = a function of the game's own code, on the game
// thread, up to 4 whole-number arguments; its result is logged. For trying a step before it is built in.
static volatile LONG g_nc_pending; static uintptr_t g_nc[5];
// The look data names hair, face, eyes ... by table row only; the meshes / textures themselves are references in the component's
// parameter (+0x140), filled when a character is set up. So the references go with the look: from our own character for ours, from
// the kept copy for the host's. Offsets inside the parameter from the header dump (58 TSoftObjectPtr, 12 anim classes).
static const uint16_t LOOK_SOFT[] = { 0x10,0x68,0xD0,0x138,0x168,0x1C0,0x208,0x260,0x290,0x2D8,0x330,0x360,0x398,0x3E0,0x440,0x488,0x4E8,0x530,
    0x598,0x668,0x6A8,0x6E8,0x718,0x7E8,0x828,0x868,0x898,0x968,0x9A8,0x9E8,0xA18,0xAE8,0xB28,0xB68,0xB98,0xC68,0xCA8,0xCE8,0xD18,0xDE8,0xE28,
    0xE68,0xE98,0xF68,0xFA8,0xFE8,0x1018,0x10E8,0x1128,0x1168,0x1190,0x11E0,0x1220,0x1260,0x12A0,0x12E0,0x1320,0x1360 };
static const uint16_t LOOK_CLS[] = { 0x38,0x98,0x100,0x5D0,0x750,0x8D0,0xA50,0xBD0,0xD50,0xED0,0x1050,0x11C0 };
#define LOOK_PARAM_SIZE 0x13C8
#define LOOK_KEEPARR 0x13B8   // TArray<UObject*> KeepInstances: holds the parts' assets against the engine's clean-up
static void look_refs_copy(uint8_t *dst, const uint8_t *src) {   // game thread
    for (size_t i = 0; i < sizeof LOOK_SOFT / sizeof *LOOK_SOFT; i++) {
        uint8_t *a = dst + LOOK_SOFT[i]; const uint8_t *b = src + LOOK_SOFT[i];
        memcpy(a, b, 12);   // the weak pointer and its tag; the path (a name + a string) with the engine's own copy
        ((void (*)(void *, const void *))0x140EAD180ULL)(a + 0x10, b + 0x10);
    }
    for (size_t i = 0; i < sizeof LOOK_CLS / sizeof *LOOK_CLS; i++) memcpy(dst + LOOK_CLS[i], src + LOOK_CLS[i], 8);
}
static void look_hold(uintptr_t param, uintptr_t obj) {   // one more object in KeepInstances
    if (!obj) return;
    uintptr_t arr = param + LOOK_KEEPARR; int n = *(int *)(arr + 8);
    *(int *)(arr + 8) = n + 1;
    if (*(int *)(arr + 12) < n + 1) ((void (*)(void *, int))0x1418EAF30ULL)((void *)arr, n);
    (*(uintptr_t **)arr)[n] = obj;
}
static volatile LONG g_look_ops_n, g_look_op_pending, g_look_ops_lock_init;
static CRITICAL_SECTION g_look_ops_lock;
static void look_ops_lock(void) {
    if (InterlockedCompareExchange(&g_look_ops_lock_init, 1, 0) == 0) { InitializeCriticalSection(&g_look_ops_lock); InterlockedExchange(&g_look_ops_lock_init, 2); }
    while (g_look_ops_lock_init != 2) Sleep(0);
    EnterCriticalSection(&g_look_ops_lock);
}
static void look_op_queue(int op, uintptr_t comp, uintptr_t mine) {   // any thread
    look_ops_lock();
    if (g_look_ops_n < 16) { g_look_ops[g_look_ops_n].op = op; g_look_ops[g_look_ops_n].comp = comp; g_look_ops[g_look_ops_n].mine = mine; g_look_ops_n++; }
    LeaveCriticalSection(&g_look_ops_lock);
    InterlockedExchange(&g_look_op_pending, 1);
}
static int look_apply(uintptr_t comp, void *d, const uint8_t *refs, const char *what) {   // game thread
    if (!comp || !d || !readable(comp, 8) || !readable(comp + 0x140, 0x13C8)) { logf_("scene look: %s for 0x%llX skipped (the component is gone)", what, (unsigned long long)comp); return 0; }
    uintptr_t vt = *(uintptr_t *)comp;
    if (!readable(vt + LOOK_APPLY_SLOT, 8)) return 0;
    uintptr_t fn = *(uintptr_t *)(vt + LOOK_APPLY_SLOT);
    if (fn < 0x140000000ULL || fn > 0x160000000ULL) { logf_("scene look: %s for 0x%llX skipped (no look handler at the expected place)", what, (unsigned long long)comp); return 0; }
    uintptr_t owner = readable(comp + 0xE8, 8) ? *(uintptr_t *)(comp + 0xE8) : 0;
    if (g_look_apply_own && owner) {
        // the handler (0x145D8B480) drops every look for a character this PC controls (0x1404F7CA0 = IsLocallyControlled): its own game
        // sets it. So for our own character its steps without that question: write the data (0x145DFEC10({component, look})), the
        // component's listener (vtable +0x410), the owner's (0x14044B170)
        uintptr_t two[2] = {comp, (uintptr_t)d}, lis = *(uintptr_t *)(vt + 0x410);
        ((void (*)(void *))0x145DFEC10ULL)(two);
        if (lis > 0x140000000ULL && lis < 0x160000000ULL) ((void (*)(void *))lis)((void *)comp);
        ((void (*)(void *, void *))0x14044B170ULL)((void *)owner, (void *)comp);
    } else
    ((void (*)(void *, void *))fn)((void *)comp, d);
    // (12-31, t_look: the look was written, the male body / hair / face stayed drawn) the handler only writes the data. The component's
    // own listener (0x1404953B0 -> 0x145E3F770) then loads the references into KeepInstances (0x140493E30(look)) and, only while a new
    // character is being set up (+0x1508), shows them (0x1404B06B0(component): body, hair, face, 8 accessories). Both made here; the
    // meshes are loaded: our own character wears them.
    uintptr_t param = comp + 0x140, held[96]; int nh = 0;
    // what the character wears now stays loaded (the engine drops unused assets every minute; a scene can last longer)
    int na = *(int *)(param + LOOK_KEEPARR + 8); uintptr_t *da = *(uintptr_t **)(param + LOOK_KEEPARR);
    for (int i = 0; i < na && i < 80 && da && readable((uintptr_t)(da + i), 8); i++) if (da[i]) held[nh++] = da[i];
    for (size_t i = 0; i < sizeof LOOK_CLS / sizeof *LOOK_CLS; i++) { uintptr_t o = *(uintptr_t *)(param + LOOK_CLS[i]); if (o) held[nh++] = o; }
    look_refs_copy((uint8_t *)param, refs);
    ((void (*)(void *))0x140493E30ULL)((void *)param);
    for (int i = 0; i < nh; i++) look_hold(param, held[i]);
    for (size_t i = 0; i < sizeof LOOK_CLS / sizeof *LOOK_CLS; i++) look_hold(param, *(uintptr_t *)(param + LOOK_CLS[i]));
    ((void (*)(void *))0x1404B06B0ULL)((void *)comp);
    logf_("scene look: %s applied to 0x%llX and its model rebuilt (here only)", what, (unsigned long long)comp);
    return 1;
}
// (12-31, owner: "for the guest, his appearance was copied after the first wipe") on his own PC a character that came after a wipe kept
// the host's look: the kept look reaches the host, who has it already and does not send it back. So our own character gets it here too,
// with the meshes of our first character: their references are copied at the capture, and the objects stay loaded for the session (the
// engine's root flag, bit 30 of the object's entry in the object array).
static void look_root(uintptr_t obj) {
    if (!obj || !readable(obj + 0xC, 4)) return;
    int idx = *(int *)(obj + 0xC); uintptr_t arr = *(uintptr_t *)0x14429EC50ULL; int num = *(int *)0x14429EC5CULL;
    if (idx < 0 || idx >= num || !arr || !readable(arr + (uintptr_t)idx * 0x18, 0x18)) return;
    if (*(uintptr_t *)(arr + (uintptr_t)idx * 0x18) != obj) return;
    InterlockedOr((volatile LONG *)(arr + (uintptr_t)idx * 0x18 + 8), 0x40000000);
}
static void look_refs_capture(uintptr_t comp) {   // game thread
    uint8_t *r = (uint8_t *)calloc(1, LOOK_PARAM_SIZE);
    if (!r) return;
    uintptr_t param = comp + 0x140;
    look_refs_copy(r, (const uint8_t *)param);
    for (size_t i = 0; i < sizeof LOOK_CLS / sizeof *LOOK_CLS; i++) look_root(*(uintptr_t *)(param + LOOK_CLS[i]));
    int na = *(int *)(param + LOOK_KEEPARR + 8); uintptr_t *da = *(uintptr_t **)(param + LOOK_KEEPARR);
    for (int i = 0; i < na && i < 80 && da && readable((uintptr_t)(da + i), 8); i++) look_root(da[i]);
    g_look_saved_refs = r;
    logf_("look: its models kept too (%d parts)", na);
}
static int look_apply(uintptr_t comp, void *d, const uint8_t *refs, const char *what);
static void look_ops_run(void) {   // game thread
    int ops[16]; uintptr_t comps[16], mines[16]; LONG n;
    look_ops_lock();
    n = g_look_ops_n;
    for (LONG i = 0; i < n; i++) { ops[i] = g_look_ops[i].op; comps[i] = g_look_ops[i].comp; mines[i] = g_look_ops[i].mine; }
    g_look_ops_n = 0;
    LeaveCriticalSection(&g_look_ops_lock);
    for (LONG i = 0; i < n; i++) {
        uintptr_t comp = comps[i];
        int k = -1, free_k = -1;
        for (int j = 0; j < LOOK_KEEP_N; j++) { if (g_look_keep[j].comp == comp) k = j; else if (!g_look_keep[j].comp && free_k < 0) free_k = j; }
        if (ops[i] == 1) {   // keep its look now
            if (!readable(comp + 0x140, 0x13C8)) continue;
            if (k < 0) k = free_k;
            if (k < 0) { logf_("scene look: no free slot to keep the look of 0x%llX", (unsigned long long)comp); continue; }
            uint8_t *d = (uint8_t *)g_look_keep[k].d;
            if (!d) { d = (uint8_t *)_aligned_malloc(LOOK_DETAIL_SIZE + 0x40, 16); if (!d) continue; g_look_keep[k].d = d; }
            memset(d, 0, LOOK_DETAIL_SIZE + 0x40);
            ((void (*)(void *))ADDR_LOOK_DETAIL)(d);
            ((void (*)(void *, void *))ADDR_LOOK_CONVERT)(d, (void *)(comp + 0x140));
            if (!g_look_keep[k].refs) g_look_keep[k].refs = (uint8_t *)calloc(1, LOOK_PARAM_SIZE);
            if (!g_look_keep[k].refs) continue;
            look_refs_copy(g_look_keep[k].refs, (const uint8_t *)(comp + 0x140));
            g_look_keep[k].comp = comp;
            logf_("scene look: the look of 0x%llX kept", (unsigned long long)comp);
        } else if (ops[i] == 2) {   // our own look on it
            if (!g_look_saved) { logf_("scene look: we have no kept look of our own (not a guest, or before our first character)"); continue; }
            uintptr_t m = mines[i];
            if (!m || m == comp || !readable(m + 0x140, LOOK_PARAM_SIZE)) { logf_("scene look: our own character is not here to take the meshes from -> skipped"); continue; }
            look_apply(comp, g_look_saved, (const uint8_t *)(m + 0x140), "our own look");
        } else if (ops[i] == 4) {   // our own new character, on our own PC
            if (!g_look_saved || !g_look_saved_refs) { logf_("look: no kept look with models -> our character stays as it is"); continue; }
            g_look_apply_own = 1;
            look_apply(comp, g_look_saved, g_look_saved_refs, "our kept look (our own new character)");
            g_look_apply_own = 0;
        } else if (ops[i] == 3) {   // its own look back
            if (k < 0) { logf_("scene look: no kept look for 0x%llX to put back", (unsigned long long)comp); continue; }
            look_apply(comp, g_look_keep[k].d, g_look_keep[k].refs, "its own look back");
            g_look_keep[k].comp = 0;   // the copy's memory is reused by the next keep
        }
    }
}
static void look_pump(void) {   // game thread
    if (g_look_cap_pending && InterlockedExchange(&g_look_cap_pending, 0)) {
        uintptr_t comp = g_look_cap_comp;
        if (comp && readable(comp + 0x140, 0x13C8)) {
            uint8_t *d = (uint8_t *)_aligned_malloc(LOOK_DETAIL_SIZE + 0x40, 16);
            if (d) {
                memset(d, 0, LOOK_DETAIL_SIZE + 0x40);
                ((void (*)(void *))ADDR_LOOK_DETAIL)(d);
                ((void (*)(void *, void *))ADDR_LOOK_CONVERT)(d, (void *)(comp + 0x140));
                g_look_saved = d;   // an earlier copy stays allocated (a few KB once per session)
                look_refs_capture(comp);
                logf_("look: our own look kept from 0x%llX (our first character of this session)", (unsigned long long)comp);
            }
        }
    }
    if (g_look_send_pending && InterlockedExchange(&g_look_send_pending, 0)) {
        uintptr_t comp = g_look_send_comp;
        if (comp == g_look_last_comp && GetTickCount64() - g_look_last_at < 10000) return;   // the game's own sync just did it
        if (g_look_guest) look_send_saved(comp, "our new character");
    }
}
static void run_syncall(void) {
    uintptr_t pawn = g_syncall_pawn;
    if (!pawn) return;
    ((void (*)(void *))ADDR_SYNC_ALL)((void *)pawn);
    logf_("syncall: initial data sync sent again for 0x%llX", (unsigned long long)pawn);
}
// Level-up check (session 8 research): the HumanContextIF level-up 0x1405A2E20(iface, N) refuses when its check 0x140593A20 fails:
// base = iface - 0x368; level = base->vt[0x90](), max = base->vt[0x98](); level + N <= max; cost = iface->vt[0x138](level + N)
// (float, != 0); exp = iface->vt[0x118]() >= cost. "lvlinfo <component> [component ...]" logs those values for each
// HumanContextComponent, on the game thread. The interface pointer comes from 0x140EBF6A0(component, HumanContextIF class 0x140AD6680()).
static volatile uintptr_t g_lvlinfo_comp[4];
static volatile LONG g_lvlinfo_pending;
typedef void *(*getiface_fn)(void *obj, void *cls);
typedef int (*int0_fn)(void *self);
typedef float (*fint_fn)(void *self, int x);
static void run_lvlinfo(void) {
    void *ifcls = ((void *(*)(void))0x140AD6680ULL)();
    for (int k = 0; k < 4; k++) {
        uintptr_t comp = g_lvlinfo_comp[k];
        if (!comp) continue;
        g_lvlinfo_comp[k] = 0;
        uintptr_t iface = (uintptr_t)((getiface_fn)0x140EBF6A0ULL)((void *)comp, ifcls);
        if (!iface || !readable(iface, 8)) { logf_("lvlinfo 0x%llX: no HumanContextIF", (unsigned long long)comp); continue; }
        uintptr_t base = iface - 0x368;
        uintptr_t ivt = *(uintptr_t *)iface, bvt = *(uintptr_t *)base;
        int level = ((int0_fn)*(uintptr_t *)(bvt + 0x90))((void *)base);
        int maxl = ((int0_fn)*(uintptr_t *)(bvt + 0x98))((void *)base);
        float cost = ((fint_fn)*(uintptr_t *)(ivt + 0x138))((void *)iface, level + 1);
        int exp = ((int0_fn)*(uintptr_t *)(ivt + 0x118))((void *)iface);
        logf_("lvlinfo 0x%llX (iface 0x%llX, base 0x%llX = comp+0x%llX): level %d, max %d, cost(level+1) %.0f, haze %d", (unsigned long long)comp,
              (unsigned long long)iface, (unsigned long long)base, (unsigned long long)(base - comp), level, maxl, cost, exp);
    }
}
static int read_small_file(const char *name, char *buf, size_t size);
static uintptr_t first_protected(void) {
    char buf[128];
    if (!read_small_file("CoopNative.protect", buf, sizeof buf)) return 0;
    return (uintptr_t)strtoull(buf, NULL, 16);
}

// End the death fade after a group respawn (session 8). The native trace showed a death's input lock belongs to the guest's own
// BP_FadeUIComponent: it calls RequestDeathFade + SetTemporaryInputMask at the death and releases the lock only after its own
// RequestUnfade. The exec thunk 0x140AC76F0 (body 0x1483E02A0) ends in a virtual call on the context: (*(iface) + 0x38)(iface, Caller,
// Usage, DownCount, Time), and the context in the trace was always the component + 0x120 (its FadeUIComponentIF part). Calling it on
// the interface's default object from Lua crashed the game. CoopProbe sends "unfade <component hex>" once the guest has his new pawn;
// the call is made here on the game thread with Caller = the component, Usage = DeathPC (102), DownCount = true, Time = 0.3 s.
typedef void (*unfade_fn)(void *iface, void *caller, uint8_t usage, uint8_t down_count, float time);
static volatile uintptr_t g_unfade_obj, g_unfade_caller;   // caller 0 = the component itself
static volatile LONG g_unfade_pending, g_unfade_usage = 102;
// (2027-01-02, seen in the frames) the death screen was lifted as soon as our new character existed; with levels still loading he appeared
// 3-4 s later: a picture without him and without the HUD. "unfade <component> <time> <pawn>" waits until the pawn's appear is through
// (+0xC12 clears in the moment the game lifts its own screen, see detour_appear_finish), at most 10 s
static volatile uintptr_t g_unfade_wait;
static volatile ULONGLONG g_unfade_wait_at;
// (11-29 15:45 study, test command "scenready <ctx> <own>") the scene handshake's ready flags set on this PC the way a game without the
// scenario player component does (0x140914130(ctx, own): scenario manager +0x20C own / +0x20D partner)
static volatile LONG g_scenready_pending, g_scenready_own;
static volatile uintptr_t g_scenready_ctx;
static volatile float g_unfade_time = 0.3f;
// UIHelper::RequestUnfade's native implementation (thunk 0x140B6F290): (WorldContext, Caller, Usage, DownCount, Time); it finds the
// fade component from the world context itself. memunfade calls it with the memory's scenario actor as context and caller.
#define ADDR_UI_REQUEST_UNFADE 0x1409CC650ULL
typedef void (*uiunfade_fn)(void *ctx, void *caller, uint8_t usage, uint8_t down_count, float time);
static volatile LONG g_memunfade_pending, g_memunfade_usage = 106;
// Partner change (11-26 20:22): the chooser's scene raised a loading screen before SetBuddy and lifts it only after the partner has
// spawned; with the change held (and the scene ended) nobody lifted it, the guest stayed on a black loading screen. "partnerunfade
// <pawn> <scene>" lifts the loading-screen usages on the game thread with the game's own RequestUnfade: Invalid 0 (the host's unfade
// after its own Louis spawn, 18:48:18), LongLoading 64, ResetField 32, Application 100; caller = the scene and the pawn.
static volatile uintptr_t g_punfade_ctx, g_punfade_caller;
static volatile LONG g_punfade_pending;
// Item 8 (2026-10-30): on a group teleport the guest saw his world unload around him ("going through nothingness"). CoopProbe on the
// guest sends "tpfade <pawn> 1" when the host's character is replaced (teleport) and "tpfade <pawn> 0" once his own new character
// stands next to the host (or after 25 s); the game thread then runs the game's own teleport fade (usage 48, as the vanilla
// teleport 0x1466A7EF3 calls it) / the unfade for it, with his pawn as world context.
#define ADDR_UI_REQUEST_TELEPORT_FADE 0x1409CC360ULL
typedef void (*uitpfade_fn)(void *ctx, void *caller, uint8_t usage, uint8_t flag);
static volatile LONG g_tpfade_pending = -1;
static volatile uintptr_t g_tpfade_ctx;
#define ADDR_UI_REQUEST_LOADING_FADE 0x1409CBDB0ULL
static volatile LONG g_tp_loading, g_tpfade_req_usage, g_tpfade_usage_on = 48;
static volatile LONG g_tpf_step;            // 1: loading screen due (black fade made), 2: black fade lift due (loading screen lifted)
static volatile ULONGLONG g_tpf_step_at;
static volatile uintptr_t g_tpf_step_ctx;
// Leaving Home Base (owner 11-07: a loading screen until the world is there, then fade out): the game lifts its teleport fade at arrival, with the stage not loaded yet. Between
// "fadehold 1 0" and "fadehold 0 <pawn>" all unfades are kept back and made afterwards, on the game thread. At most 60 s.
static volatile LONG g_fade_hold, g_fade_held_n, g_fade_release_pending;
static volatile ULONGLONG g_fade_hold_at;
static volatile uintptr_t g_fade_ctx, g_fade_release_ctx;
static uint8_t g_fade_held[8], g_fade_held_flag[8];
static uintptr_t g_fade_held_ctx[8], g_fade_held_caller[8];   // (12-09) per held unfade, for the restoration memory gate's replay
static volatile uintptr_t g_memory_actor;
static volatile ULONGLONG g_memory_at;   // PlayMemoryResidue seen (v4 keeps the appear lock open for 3 minutes after it)   // ctx of the last WaitForMemoryResidueFinished (the scenario actor), for memunfade
static int readable(uintptr_t a, size_t len);
static void run_unfade(void) {
    uintptr_t obj = g_unfade_obj, iface = obj + 0x120;
    if (!obj || !readable(iface, 8)) { logf_("unfade: component 0x%llX not readable", (unsigned long long)obj); return; }
    uintptr_t vt = *(uintptr_t *)iface;
    if (!readable(vt + 0x38, 8)) { logf_("unfade: vtable 0x%llX not readable", (unsigned long long)vt); return; }
    uintptr_t fn = *(uintptr_t *)(vt + 0x38);
    uintptr_t caller = g_unfade_caller ? g_unfade_caller : obj;
    uint8_t usage = (uint8_t)g_unfade_usage;
    logf_("unfade: RequestUnfade(caller 0x%llX, usage %u) on component 0x%llX (iface vtable 0x%llX, fn 0x%llX)",
          (unsigned long long)caller, usage, (unsigned long long)obj, (unsigned long long)vt, (unsigned long long)fn);
    ((unfade_fn)fn)((void *)iface, (void *)caller, usage, 1, g_unfade_time);
}

// Appear lock (session 10, the memory's root cause): a global refcount. Acquire 0x1404448B0(obj) (body 0x145D7A4F0): obj+0xB85 = 1,
// [0x14413C404]++ and [0x14413C408]++, [0x14413C410] = -1 ("loading blocked until frame forever"). Release 0x140448D40(obj)
// (body 0x145D85C60; engine check if obj+0xB85 == 0): obj+0xB85 = 0, counters--, and when [0x14413C404] reaches 0 the block ends at
// the current frame. While it is blocked, 0x140456550 says "loading" and no character finishes its appear (the memory's loading
// fade waits for the host's memory character to appear). In co-op an object kept the lock until the guest left. Every acquire and
// release is logged; with keep_outro, within 10 min after a boss kill, holders older than 5 s are released while the loading check
// stays busy (on the game thread, only if obj+0xB85 == 1).
typedef void (*lock_fn)(void *obj);
static lock_fn g_orig_lock_acquire, g_orig_lock_release;
#define LOCK_MAX 32
static volatile uintptr_t g_lock_obj[LOCK_MAX];
static volatile ULONGLONG g_lock_at[LOCK_MAX];
static volatile LONG g_lock_logs;
static void lock_note(uintptr_t obj, int add) {
    for (int i = 0; i < LOCK_MAX; i++) if (g_lock_obj[i] == obj) { if (!add) g_lock_obj[i] = 0; else g_lock_at[i] = GetTickCount64(); return; }
    if (!add) return;
    for (int i = 0; i < LOCK_MAX; i++) if (!g_lock_obj[i]) { g_lock_obj[i] = obj; g_lock_at[i] = GetTickCount64(); return; }
}
static void detour_lock_acquire(void *obj) {
    uintptr_t ret = (uintptr_t)__builtin_return_address(0);
    g_orig_lock_acquire(obj);
    lock_note((uintptr_t)obj, 1);
    if (InterlockedIncrement(&g_lock_logs) <= 400)
        logf_("appear lock ACQUIRE by 0x%llX (count now %d) from 0x%llX", (unsigned long long)(uintptr_t)obj, *(volatile int *)0x14413C404ULL,
              (unsigned long long)ret);
}
static void detour_lock_release(void *obj) {
    uintptr_t ret = (uintptr_t)__builtin_return_address(0);
    g_orig_lock_release(obj);
    lock_note((uintptr_t)obj, 0);
    if (InterlockedIncrement(&g_lock_logs) <= 400)
        logf_("appear lock release by 0x%llX (count now %d) from 0x%llX", (unsigned long long)(uintptr_t)obj, *(volatile int *)0x14413C404ULL,
              (unsigned long long)ret);
}
// Second lock kind (+0xB83, same counter [0x14413C404]): taken when a character's appear sequence starts (inline, 0x145D7BE97)
// and given back when it ends (0x145D78720) or by 0x140447ED0(obj, alsoB85) (body 0x145D831E0; it also drops +0xB84 via
// 0x140448000). The guest's character on the host starts its appear but never ends it there (his game drives it), so the lock
// stayed until he left. While the loading check stays busy, the guest's objects from tpinfo are checked and released this way.
typedef void (*lockrel2_fn)(void *obj, char also_b85);
static void release_guest_appear_locks(void) {
    char buf[4096];   // (12-13) tpinfo grows with every guest
    if (!read_small_file("CoopNative.tpinfo", buf, sizeof buf)) return;
    for (char *p = strtok(buf, "\r\n"); p; p = strtok(NULL, "\r\n")) {
        // only characters have these fields: "gpawn" = the guest's pawn, "hpawn" = the host's (CoopProbe)
        unsigned long long a; int guest = sscanf(p, "gpawn %llx", &a) == 1, host = !guest && sscanf(p, "hpawn %llx", &a) == 1;
        if ((!guest && !host) || !readable((uintptr_t)a + 0xB80, 8)) continue;
        uint8_t b83 = *(uint8_t *)((uintptr_t)a + 0xB83), b84 = *(uint8_t *)((uintptr_t)a + 0xB84), b85 = *(uint8_t *)((uintptr_t)a + 0xB85);
        static ULONGLONG last_flag_log;
        if (GetTickCount64() - last_flag_log > 2000) {
            if (!guest) last_flag_log = GetTickCount64();
            logf_("appear lock flags of %s 0x%llX: b83 %u b84 %u b85 %u (count %d)", guest ? "GUEST" : "host", a, b83, b84, b85,
                  *(volatile int *)0x14413C404ULL);
        }
        if (guest && (b83 == 1 || b85 == 1)) {
            ((lockrel2_fn)0x140447ED0ULL)((void *)(uintptr_t)a, b85 == 1);
            logf_("appear lock: released the guest's 0x%llX (b83 %u b85 %u) -> count %d (keep_outro)", a, b83, b85,
                  *(volatile int *)0x14413C404ULL);
        }
    }
}
static volatile ULONGLONG g_busy_since;
static void release_stale_locks(void) {
    ULONGLONG now = GetTickCount64();
    for (int i = 0; i < LOCK_MAX; i++) {
        uintptr_t o = g_lock_obj[i];
        if (!o || now - g_lock_at[i] < 5000) continue;
        if (readable(o + 0xB85, 1) && *(uint8_t *)(o + 0xB85) == 1) {
            logf_("appear lock: releasing 0x%llX (held %llu ms) so the memory can start (keep_outro)", (unsigned long long)o,
                  (unsigned long long)(now - g_lock_at[i]));
            g_orig_lock_release((void *)o);
            logf_("appear lock: count now %d", *(volatile int *)0x14413C404ULL);
        }
        g_lock_obj[i] = 0;
    }
}

// Appear finish per character (0x1405B07B0 -> body 0x1463440D0, session 10): runs while +0xC12 (appear pending) is set and
// nothing is loading; it clears +0xC12, then only if APawn::IsPlayerControlled (bit 3 of +0x3C8, engine 0x14204C650) is true
// does it RequestUnfade(101) and end the appear (dropping the +0xB83 lock). The host's memory character took the other branch.
// Every real attempt (+0xC12 set) is logged before and after: player-controlled bits, lock flags, is it the host's pawn.
static volatile LONG g_busy_count;   // calls of the loading check that said busy (defined here for the appear-finish log)
typedef void (*appearfin_fn)(void *pawn);
static appearfin_fn g_orig_appear_finish;
static volatile LONG g_appear_logs;
static void detour_appear_finish(void *pawn) {
    uintptr_t p = (uintptr_t)pawn;
    int pend = readable(p + 0xC12, 1) ? *(uint8_t *)(p + 0xC12) : -1;
    if (pend <= 0) { g_orig_appear_finish(pawn); return; }
    uint8_t pc0 = readable(p + 0x3C8, 1) ? *(uint8_t *)(p + 0x3C8) : 0, b83_0 = readable(p + 0xB83, 1) ? *(uint8_t *)(p + 0xB83) : 0;
    LONG busy0 = g_busy_count;
    // fix attempt: the host's own memory character (the host controller's +0x388 points to it) without the player-controlled bit
    // -> set it (bit 2 "set" + bit 3 "player controlled") so the finish ends the appear and lifts the loading fade (keep_outro)
    int fixed = 0;
    uintptr_t hpc = g_host_pc;
    if (g_keep_outro && g_outro_at_early && GetTickCount64() - g_outro_at_early < 600000 && !((pc0 >> 3) & 1) && hpc &&
        readable(hpc + 0x388, 8) && *(uintptr_t *)(hpc + 0x388) == p) {
        *(volatile uint8_t *)(p + 0x3C8) = (uint8_t)(pc0 | 0x0C);
        fixed = 1;
    }
    g_orig_appear_finish(pawn);
    uint8_t pend1 = *(uint8_t *)(p + 0xC12), pc1 = *(uint8_t *)(p + 0x3C8), b83_1 = *(uint8_t *)(p + 0xB83);
    if (InterlockedIncrement(&g_appear_logs) <= 300)
        logf_("appear finish on 0x%llX%s%s: pending %d->%u, +0x3C8 0x%02X->0x%02X (playerControlled %u, set %u), b83 %u->%u, busy calls %ld->%ld",
              (unsigned long long)p, p == g_host_pawn ? " (HOST pawn)" : "", fixed ? " [player-controlled bit SET by CoopNative]" : "", pend,
              pend1, pc0, pc1, (pc1 >> 3) & 1, (pc1 >> 2) & 1, b83_0, b83_1, busy0, g_busy_count);
}

// 2026-11-02 (both PCs crashed at a host rest: "BitArrayIndex" assert, Actor.cpp:88, right after "+0xB84 holders -1/-2"): zeroing
// the counters in v5 while other characters still had their lock flags set let those characters decrement again later -> the
// counters went negative -> the engine used them as an index. Every reset now also clears the flags of all known player
// characters, and the worker keeps the three counters from staying below 0.
static void clear_one_lock_flags(uintptr_t a) {
    if (a > 0x10000 && readable(a + 0xB80, 8)) {
        *(volatile uint8_t *)(a + 0xB83) = 0; *(volatile uint8_t *)(a + 0xB84) = 0; *(volatile uint8_t *)(a + 0xB85) = 0;
    }
}
// 2026-11-06: v6 freed the players only. The 22 other holders are the Home Base NPCs: their flags stayed, so they stayed unfinished and invisible
// until the session ended (12:47:01, all at once; 44 releases on counters already at 0). CoopProbe lists every character in CoopNative.holders.
static int clear_holder_flags(void) {
    static char hb[16384];
    if (!read_small_file("CoopNative.holders", hb, sizeof hb)) return 0;
    int n = 0;
    char *q = hb;
    while (*q) {
        char *end; unsigned long long v = strtoull(q, &end, 16);
        if (end == q) break;
        uintptr_t a = (uintptr_t)v;
        if (a > 0x10000 && readable(a + 0xB80, 8) && readable(a + 0x28, 0x10) && readable(a + 0xC10, 4)) {
            uint8_t b83 = *(volatile uint8_t *)(a + 0xB83), b84 = *(volatile uint8_t *)(a + 0xB84), b85 = *(volatile uint8_t *)(a + 0xB85);
            if ((b83 == 1 || b84 == 1 || b85 == 1) && b83 <= 1 && b84 <= 1 && b85 <= 1) {
                if (n < 4) logf_("appear lock: holder 0x%llX b83 %u b84 %u b85 %u, tick registered %u enabled %u, pending %u", v, b83, b84, b85,
                                 *(volatile uint8_t *)(a + 0x35), *(volatile uint8_t *)(a + 0x37), *(volatile uint8_t *)(a + 0xC12));
                clear_one_lock_flags(a);
                n++;
            }
        }
        q = end; while (*q == ' ') q++;
    }
    return n;
}
// only character addresses: "hpawn"/"gpawn" lines of tpinfo (it also lists controllers and drivers) and CoopNative.pawns
static void clear_player_lock_flags(void) {
    char buf[4096];   // (12-13) tpinfo grows with every guest
    if (read_small_file("CoopNative.tpinfo", buf, sizeof buf)) {
        for (char *line = strtok(buf, "\r\n"); line; line = strtok(NULL, "\r\n")) {
            unsigned long long a;
            if (sscanf(line, "gpawn %llx", &a) == 1 || sscanf(line, "hpawn %llx", &a) == 1) clear_one_lock_flags((uintptr_t)a);
        }
    }
    if (read_small_file("CoopNative.pawns", buf, sizeof buf)) {
        char *q = buf;
        while (*q) {
            char *end; unsigned long long v = strtoull(q, &end, 16);
            if (end == q) break;
            clear_one_lock_flags((uintptr_t)v);
            q = end; while (*q == ' ') q++;
        }
    }
}
static void clamp_lock_counters(void) {
    static ULONGLONG last_log;
    volatile int *c[3] = {(volatile int *)0x14413C404ULL, (volatile int *)0x14413C408ULL, (volatile int *)0x14413C40CULL};
    int fixed = 0;
    for (int i = 0; i < 3; i++) if (*c[i] < 0) { *c[i] = 0; fixed = 1; }
    if (fixed && GetTickCount64() - last_log > 1000) { last_log = GetTickCount64(); logf_("appear lock: negative counter(s) set back to 0"); }
}

// Assert guard (session 10, 12:46:55 crash): after the v5 reset a leftover holder released its lock and the engine check
// "NumInCharacterSetupBeforeAppBeginPlay > 0" (AppCharacter.cpp) aborted the game. [0x14413C404] is exactly that counter. The fatal
// assert 0x140C3EEC0 is skipped (logged) only when called from the lock code (return address 0x145D78000..0x145D86200); the code
// then decrements below 0 and sets the block to the current frame, which is harmless. Every other engine check is untouched.
typedef uint64_t (*assert_fn)(void *a, void *b, void *c, void *d, void *e, void *f, void *g, void *h);
static assert_fn g_orig_assert_fatal;
static volatile LONG g_assert_skips;
static uint64_t detour_assert_fatal(void *a, void *b, void *c, void *d, void *e, void *f, void *g, void *h) {
    uintptr_t ret = (uintptr_t)__builtin_return_address(0);
    // (11-27 09:28 guest, after skipping memory e01900: CodeVein.log "Assertion failed: NumInCharacterSetup > 0 [AppCharacter.cpp]
    // [Line: 823]" = the same check the guard skips, raised from an inlined copy in the obfuscated code (lea of the check's text at
    // 0x149F040A5 / 0x14808EDE9 / 0x146928FC2; their return addresses cannot be listed). The guard recognises the check by its text
    // (first argument = the expression string) as well: same treatment as below, the counter it tests is set to 1 first so the
    // decrement after it ends at 0. Texts: "NumInCharacterSetup > 0" 0x142C96DF8/0x142C96F20/0x142C971C0/0x142C97278 ->
    // [0x14413C404]; "NumInCharacterSetupBeforeAppBeginPlay > 0" 0x142C97570/0x142C97720 -> [0x14413C40C].
    if (!(ret >= 0x145D78000ULL && ret < 0x145D86200ULL)) {
        uintptr_t ex = (uintptr_t)a;
        int nis = ex == 0x142C96DF8ULL || ex == 0x142C96F20ULL || ex == 0x142C971C0ULL || ex == 0x142C97278ULL;
        int nib = ex == 0x142C97570ULL || ex == 0x142C97720ULL;
        if (nis || nib) {
            volatile int *ctr = (volatile int *)(nis ? 0x14413C404ULL : 0x14413C40CULL);
            int before = *ctr;
            if (before <= 0) *ctr = 1;
            LONG n = InterlockedIncrement(&g_assert_skips);
            if (n <= 50) logf_("appear lock: engine check \"%s\" skipped by its text (from 0x%llX outside the lock code, counter %d -> %d, %ld so far)",
                               nis ? "NumInCharacterSetup > 0" : "NumInCharacterSetupBeforeAppBeginPlay > 0", (unsigned long long)ret, before, *ctr, n);
            return 0;
        }
    }
    if (ret >= 0x145D78000ULL && ret < 0x145D86200ULL) {
        // 2026-11-03 (both PCs crashed with "BitArrayIndex" right after a negative counter): the failing check is followed by a
        // plain DEC of the counter it tested. Set exactly that counter to 1 first, so the decrement ends at 0, never below:
        // return 0x145D8361B = "[0x14413C40C] > 0" (+0xB84 holders), return 0x145D78817 = "[0x14413C404] > 0" (start counter)
        if (ret == 0x145D8361BULL && *(volatile int *)0x14413C40CULL <= 0) *(volatile int *)0x14413C40CULL = 1;
        if (ret == 0x145D78817ULL && *(volatile int *)0x14413C404ULL <= 0) *(volatile int *)0x14413C404ULL = 1;
        // return 0x145D83247 = AppCharacter.cpp:823 "NumInCharacterSetup > 0" on [0x14413C404] (2026-11-04: went negative -> clamp)
        if (ret == 0x145D83247ULL && *(volatile int *)0x14413C404ULL <= 0) *(volatile int *)0x14413C404ULL = 1;
        LONG n = InterlockedIncrement(&g_assert_skips);
        if (n <= 50) logf_("appear lock: engine check in the lock code skipped (from 0x%llX, count %d, +0xB84 holders %d, %ld so far)",
                           (unsigned long long)ret, *(volatile int *)0x14413C404ULL, *(volatile int *)0x14413C40CULL, n);
        return 0;
    }
    {
        // (11-27) any check that reaches the original is logged first, with its text and caller, so a new source can be named
        uintptr_t ex = (uintptr_t)a;
        char t[100] = "?";
        if (ex && readable(ex, 1)) { size_t k = 0; while (k < sizeof t - 1 && readable(ex + k, 1) && ((const char *)ex)[k]) { t[k] = ((const char *)ex)[k]; k++; } t[k] = 0; }
        logf_("engine check failed, not skipped: \"%s\" (text at 0x%llX) from 0x%llX (setup count %d, +0xB84 holders %d)", t, (unsigned long long)ex,
              (unsigned long long)ret, *(volatile int *)0x14413C404ULL, *(volatile int *)0x14413C40CULL);
    }
    return g_orig_assert_fatal(a, b, c, d, e, f, g, h);
}

// Memory step (a) (session 10): with guest_outro the guest's game plays the host's outro and at its end starts its OWN memory
// (PlayMemoryResidue -> impl 0x14090B120(scenario actor, FString*)): a second story copy on its own timer, scenes in his own world
// state. On the guest that call is not run; instead his scenario actor's +0x430 bit 0x100 is set, which keeps his flow in
// WaitForMemoryResidueFinished (done when the bit is clear), and it is cleared when his own pawn is replaced after the memory (the
// host brings him back) or after 10 minutes. CoopProbe writes his pawn to CoopNative.mypawn.
// callers of the last solid fades with usage 104 (cutscene covers); the fade trace fills it (see note_cover)
static volatile uintptr_t g_cover_ctx[4];
static volatile LONG g_cover_n;
typedef uint8_t (*playmem_fn)(void *actor, void *symbol);
static playmem_fn g_orig_play_memory;
static volatile uintptr_t g_guest_mem_actor, g_guest_mem_pawn;
static volatile ULONGLONG g_guest_mem_at;
static uintptr_t read_my_pawn(void) {
    char b[64];
    if (!read_small_file("CoopNative.mypawn", b, sizeof b)) return 0;
    return (uintptr_t)strtoull(b, NULL, 16);
}
static char g_dir[MAX_PATH];   // tentative definition (also further down)
// tell CoopProbe on the guest that the host's memory runs (1) / ended (0): it puts his camera on the host and hides his pawn
static void write_guestmem(int on) {
    char path[MAX_PATH];
    snprintf(path, sizeof path, "%sCoopNative.guestmem", g_dir);
    FILE *f = _fsopen(path, "w", _SH_DENYNO);
    if (f) { fprintf(f, "%d", on); fclose(f); }
}
static uint8_t detour_play_memory(void *actor, void *symbol) {
    // every memory start is logged (symbol, whether our restoration screen ran in the last 2 minutes)
    char sym[128] = "";
    if (symbol && readable((uintptr_t)symbol, 16)) {
        uintptr_t data = *(uintptr_t *)symbol;
        int num = *(int *)((uintptr_t)symbol + 8);
        if (data && num > 0 && num < 120 && readable(data, (size_t)num * 2)) {
            int k = 0;
            for (; k < num && k < 127; k++) { uint16_t c = ((uint16_t *)data)[k]; if (!c) break; sym[k] = c < 128 ? (char)c : '?'; }
            sym[k] = 0;
        }
    }
    int from_restoration = g_restore_seen_at && GetTickCount64() - g_restore_seen_at < 120000;
    logf_("memory start: PlayMemoryResidue '%s' (actor 0x%llX)%s", sym, (unsigned long long)(uintptr_t)actor,
          from_restoration ? ", right after our restoration screen" : "");
    // A memory needs its ground on both PCs (post-boss: both games play it, the host's group teleport places the guest). A memory from
    // OUR restoration screen runs only here, so its symbol goes to CoopProbe, which has the other game(s) play it too (host -> guests,
    // guest -> host).
    // memory vote: CoopProbe replays the held memory with the same scenario actor once everyone agreed -> let it through
    if (g_mem_held_actor && (uintptr_t)actor == g_mem_held_actor) {
        if (readable(g_mem_held_actor + 0x430, 4)) *(volatile uint32_t *)(g_mem_held_actor + 0x430) &= ~0x100u;
        g_mem_held_actor = 0;
        logf_("memory vote: everyone agreed -> our held memory '%s' starts now", sym);
        return g_orig_play_memory(actor, symbol);
    }
    if (g_vest_relay && from_restoration && sym[0]) {
        g_restore_seen_at = 0;
        // Memory vote (memory_vote=1; owner 2026-11-24: "something similar to the teleport vote where before the game starts the memory
        // segment, it tells every other player that x player wants to watch a memory"): the memory is held - not run, the flow waits
        // in WaitForMemoryResidueFinished (actor +0x430 bit 0x100, as memory step (a)) and its cover fade is lifted - while CoopProbe
        // runs the vote. Agreed: CoopProbe calls PlayMemoryResidue again with this actor (let through above) and the other games play
        // it too. Declined / no answer: "memskip" clears the bit (the flow goes on without the memory). Released after 150 s at the latest.
        int hold = g_mem_vote && actor && readable((uintptr_t)actor + 0x430, 4);
        char mp[MAX_PATH + 32];
        snprintf(mp, sizeof mp, "%sCoopNative.memreq", g_dir);
        FILE *mf = fopen(mp, "w");
        if (mf) { fprintf(mf, "%s\n", sym); if (hold) fprintf(mf, "hold %llX\n", (unsigned long long)(uintptr_t)actor); fclose(mf); }
        if (hold) {
            *(volatile uint32_t *)((uintptr_t)actor + 0x430) |= 0x100;
            g_mem_held_actor = (uintptr_t)actor; g_mem_held_at = GetTickCount64();
            ((uiunfade_fn)ADDR_UI_REQUEST_UNFADE)(actor, actor, 104, 0, 0.3f);
            ((uiunfade_fn)ADDR_UI_REQUEST_UNFADE)(actor, actor, 104, 1, 0.3f);
            logf_("memory vote: our restoration starts memory '%s' -> held (actor 0x%llX), CoopProbe asks the others first", sym, (unsigned long long)(uintptr_t)actor);
            return 1;
        }
        logf_("memory (vestige): our restoration starts memory '%s' -> CoopProbe has the other game(s) play it too", sym);
    }
    if (g_guest_outro && g_guest_mem_block && actor && readable((uintptr_t)actor + 0x430, 4)) {
        *(volatile uint32_t *)((uintptr_t)actor + 0x430) |= 0x100;
        g_guest_mem_actor = (uintptr_t)actor; g_guest_mem_at = GetTickCount64(); g_guest_mem_pawn = read_my_pawn();
        write_guestmem(1);
        logf_("memory (a): the guest's own PlayMemoryResidue NOT run; his flow waits (actor 0x%llX, pawn 0x%llX)",
              (unsigned long long)(uintptr_t)actor, (unsigned long long)g_guest_mem_pawn);
        // his flow covers the screen right before this call (RequestSolidFade(actor, 104), seen in the solo fade trace from
        // 0x146FD0E6A); his own memory would have lifted it. Lift it here (UIHelper RequestUnfade impl, we are on the game thread).
        ((uiunfade_fn)ADDR_UI_REQUEST_UNFADE)(actor, actor, 104, 0, 0.3f);
        ((uiunfade_fn)ADDR_UI_REQUEST_UNFADE)(actor, actor, 104, 1, 0.3f);
        // (unfading the cutscene model actor's cover as well crashed the guest at 18:59:09: a null call right after it -> only the
        //  scenario actor's own cover is lifted)
        logf_("memory (a): unfade 104 requested for the guest's screen (scenario actor)");
        return 1;
    }
    return g_orig_play_memory(actor, symbol);
}
static void guest_memory_watch(void) {
    uintptr_t a = g_guest_mem_actor;
    if (!a) return;
    ULONGLONG now = GetTickCount64();
    uintptr_t pawn = read_my_pawn();
    int replaced = now - g_guest_mem_at > 15000 && pawn && g_guest_mem_pawn && pawn != g_guest_mem_pawn;
    if (!g_guest_mem_pawn && pawn) g_guest_mem_pawn = pawn;
    // the memory start's group teleport replaces his pawn once in the first seconds: take that one as the memory pawn
    if (now - g_guest_mem_at < 15000 && pawn) g_guest_mem_pawn = pawn;
    if (replaced || now - g_guest_mem_at > 600000) {
        g_guest_mem_actor = 0;
        if (readable(a + 0x430, 4)) *(volatile uint32_t *)(a + 0x430) &= ~0x100u;
        write_guestmem(0);
        logf_("memory (a): released the guest's flow (%s)", replaced ? "his pawn was replaced after the memory" : "timeout");
    }
}

// "Loading in progress?" (0x1407ACD30 -> body 0x146D16E10, session 10): a new character's appear sequence only finishes (and
// lifts the memory's loading fade) when this answers 0. It answers 1 for: world +0x4A0 pending, 0x1407ACE50(world, 0),
// 0x140456550(), 0x141EED8C0(), 0x140E38C30(), or any streaming level of the context's world (+0x88 array, +0x90 count) with
// 0x141EEDFA0(level) true and !(level+0xB0 & 4). Logged (on the game thread, after the original) once a second while it says 1,
// with the first reason found and the level object.
typedef uint8_t (*busy_fn)(void *ctx);
typedef void *(*world_fn)(void *ctx);
typedef void *(*world2_fn)(void *w, int z);
typedef uint8_t (*flag0_fn)(void);
typedef uint8_t (*flagw_fn)(void *w, int z);
typedef uint8_t (*flagl_fn)(void *l);
static busy_fn g_orig_busy;
static volatile ULONGLONG g_last_busy_log;
static uint8_t detour_busy(void *ctx) {
    uint8_t r = g_orig_busy(ctx);
    if (!r) { g_busy_since = 0; return r; }
    if (!g_busy_since) g_busy_since = GetTickCount64();
    if (g_keep_outro && g_outro_at_early && GetTickCount64() - g_outro_at_early < 600000 && GetTickCount64() - g_busy_since > 3000 &&
        ((flag0_fn)0x140456550ULL)()) {
        release_guest_appear_locks();
        // v3 (11:57 measurement): counters [404]=2 [408]=0 [40C]=1 and [410] = -1. "Forever" (-1) comes only from the +0xB85 kind,
        // which had no holder left; the release resets [410] only when the TOTAL count reaches 0, and +0xB83 holders (the host's own
        // memory character during its appear, plus one leftover) keep it above 0 -> deadlock (the appear waits for "not loading").
        // Do what the release would have done: no +0xB85 holder -> block until the current frame only.
        if (*(volatile uint64_t *)0x14413C410ULL == ~0ULL && *(volatile int *)0x14413C408ULL <= 0) {
            *(volatile uint64_t *)0x14413C410ULL = *(volatile uint64_t *)0x144194140ULL;
            logf_("appear lock: no +0xB85 holder but 'forever' set (count %d, +0xB84 holders %d) -> unblocked at the current frame (keep_outro)",
                  *(volatile int *)0x14413C404ULL, *(volatile int *)0x14413C40CULL);
        }
        release_stale_locks();
        r = g_orig_busy(ctx);
        if (!r) { g_busy_since = 0; return r; }
    }
    InterlockedIncrement(&g_busy_count);
    ULONGLONG now = GetTickCount64();
    if (now - g_last_busy_log < 1000) return r;
    g_last_busy_log = now;
    const char *why = "?"; uintptr_t lvl = 0; int li = -1;
    void *w = ((world_fn)0x1409D77C0ULL)(ctx);
    void *w2 = w ? ((world2_fn)0x1422BE540ULL)(w, 0) : NULL;
    if (w2 && readable((uintptr_t)w2 + 0x4A0, 8) && *(uintptr_t *)((uintptr_t)w2 + 0x4A0)) why = "pending at +0x4A0";
    else if (w2 && ((flagw_fn)0x1407ACE50ULL)(w2, 0)) why = "0x1407ACE50";
    else if (((flag0_fn)0x140456550ULL)()) why = "0x140456550 (global counter)";
    else if (((flag0_fn)0x141EED8C0ULL)()) why = "0x141EED8C0";
    else if (((flag0_fn)0x140E38C30ULL)()) why = "0x140E38C30";
    else if (w && readable((uintptr_t)w + 0x88, 16)) {
        uintptr_t arr = *(uintptr_t *)((uintptr_t)w + 0x88); int n = *(int *)((uintptr_t)w + 0x90);
        for (int i = 0; i < n && i < 512; i++) {
            uintptr_t l = readable(arr + i * 8, 8) ? *(uintptr_t *)(arr + i * 8) : 0;
            if (l && ((flagl_fn)0x141EEDFA0ULL)((void *)l) && readable(l + 0xB0, 1) && !(*(uint8_t *)(l + 0xB0) & 4)) {
                why = "streaming level"; lvl = l; li = i; break;
            }
        }
    }
    int name_idx = lvl && readable(lvl + 0x18, 4) ? *(int *)(lvl + 0x18) : -1;
    logf_("loading check says busy (%ld calls): %s%s level #%d 0x%llX (name index %d), ctx 0x%llX", g_busy_count, why,
          lvl ? ":" : "", li, (unsigned long long)lvl, name_idx, (unsigned long long)(uintptr_t)ctx);
    return r;
}

// Freeze watchdog (session 9: the guest froze after a boss kill, the host hung on a loading screen, no crash log). This detour runs
// on the game thread while Lua polls (several times a second in the game); the worker notes when it stops. After 8, 20 and 40 s
// of silence the game thread is suspended for a moment and its RIP plus the exe-range values on its stack are logged.
static volatile ULONGLONG g_heartbeat;
static volatile DWORD g_game_tid;
static void dump_game_thread(ULONGLONG silent_ms) {
    DWORD tid = g_game_tid;
    HANDLE h = tid ? OpenThread(THREAD_SUSPEND_RESUME | THREAD_GET_CONTEXT | THREAD_QUERY_INFORMATION, FALSE, tid) : NULL;
    if (!h) { logf_("watchdog: game thread silent %llu ms, cannot open it", (unsigned long long)silent_ms); return; }
    // while it is suspended: only raw reads (no CRT calls that could need a lock the game thread holds)
    uint64_t vals[48]; int n = 0; DWORD64 rip = 0; BOOL got = FALSE; DWORD err = 0;
    if (SuspendThread(h) != (DWORD)-1) {
        static CONTEXT c;
        c.ContextFlags = CONTEXT_CONTROL | CONTEXT_INTEGER;
        got = GetThreadContext(h, &c);
        if (got) {
            rip = c.Rip;
            for (uintptr_t q = c.Rsp; q < c.Rsp + 0x1000 && n < 48; q += 8) {
                if (!readable(q, 8)) break;
                uint64_t v = *(uint64_t *)q;
                if (v >= 0x140001000ULL && v < 0x152000000ULL) vals[n++] = v;
            }
        } else err = GetLastError();
        ResumeThread(h);
    }
    CloseHandle(h);
    char line[1400] = "";
    if (got) {
        snprintf(line, sizeof line, "RIP %llX stack:", (unsigned long long)rip);
        for (int i = 0; i < n; i++) { char one[20]; snprintf(one, sizeof one, " %llX", (unsigned long long)vals[i]); strcat_s(line, sizeof line, one); }
    } else snprintf(line, sizeof line, "no context (%lu)", err);
    logf_("watchdog: game thread silent %llu ms: %s", (unsigned long long)silent_ms, line);
}
// Work that must run on the game thread. Pumped every frame by the GameEngine::Tick hook below and, as before, by the
// GetRescueSignalState hook (fallback: that one only runs while Blueprints poll it, about once a second). Each item is taken with
// an InterlockedExchange, so whichever pump comes first runs it once.
// Cutscene sync trace (2026-11-05, log only): the scenario manager's ready flags, logged on every change. +0x20C own models ready,
// +0x20D partner's, +0x20E partner finished, +0x20F/+0x210 the cutscene's finished check, +0x211/+0x212 multiplay synced.
static volatile uintptr_t g_scen_mgr;
static void scene_flags_sample(void) {
    static uint8_t last[7]; static int have; static uintptr_t lastm;
    uintptr_t m = g_scen_mgr;
    if (!m || !readable(m + 0x20C, 7)) return;
    const uint8_t *f = (const uint8_t *)(m + 0x20C);
    if (have && lastm == m && memcmp(last, f, 7) == 0) return;
    memcpy(last, f, 7); have = 1; lastm = m;
    logf_("scene flags: ready own %u partner %u | partner finished %u | finished %u %u | synced %u %u",
          last[0], last[1], last[2], last[3], last[4], last[5], last[6]);
}
static void pn_game_thread(void);
static int guest_leave_save(const char *why);
static volatile LONG g_skipnotify_pending;
static uintptr_t g_skipnotify_obj;
static void run_skipnotify(void);
static int obj_alive(uintptr_t o);
static int obj_root(uintptr_t o, int on);
static void mz_name(uintptr_t p, char *out, size_t n);
static void pn_read(void);
static void pn_in_append(int data);
// Arrival gate (11-28, owner: "have the loading principles be the same so that it syncs up" and "use game internal/native 'wait'
// function to make it so that both the host and guest leave the loading screen at the same time"). The merged timeline of the 11-28
// 08:13 run (tools/timeline.py) showed each PC lifting its loading screen on its own: after the memory the host's cutscene played at
// 15.6 and his at 18.1 (his move next to the host comes after the host's arrival); at Home Base 42.1 against 45.2, and the host's
// move of his character then came in the middle of his cutscene (2 s of black). With arrival_sync=1 each PC stops at the game's own
// "ready" point and waits for the go:
// - the deferred-teleport wait (the latent action that ends the loading screen and lets the cutscene start): on the frame it would
//   finish, its finish is undone (FLatentResponse: +0x70 bRemoveAction, +0x68 link count, from FinishAndTriggerIf 0x146E6DB00), so the
//   game asks again next frame;
// - at the memory start (the guest's memory flow has no such wait): the game's unfades are kept back and made again at the go.
// CoopNative.arrive tells CoopProbe this PC's state (1 loading, 2 ready and held; no file = no level change). The guest's CoopProbe
// sends his to the host; the host's gives the go once both PCs are ready and his move is done (CoopNative.arrgo: "<delay ms>", read
// every frame while held). 15 s at most, then the screen lifts anyway.
#define ARR_CAP_MS 15000
// v3 (11-28 21:30, owner after v2: "the lift ... took place around the same time, but the cutscene itself started at different places.
// we shouldn't be working on smokescreens and fade principles. we really have to use the game's logic and recognize when things are
// being told to play and harness that function for the lift"). v2 lifted both screens together, but the host's cutscene had been
// playing behind its screen for 4.6 s (it plays when the game's own sync passes; his plays after his own move). No fade is touched any
// more. The gate sits on the game's last wait before "play", on both PCs:
// - a cutscene: ScenarioActor:WaitForPreparePolyFinished (latent, update 0x1408DC0A0 -> 0x146FEF370: done = 0x140903720(actor));
//   PlayLargePolySequence follows in the same frame (rec-1128-hb8: host 15.611, guest 18.101 right after his move's appear);
// - the memory start: ScenarioActor:WaitForMemoryResidueFinished (update 0x1408DBFE0 -> 0x146FEEF30: done = !(actor+0x430 bit 8));
//   OnMemoryResidueFinished -> JumpToSequence (the memory sequence) follows.
// On the frame the wait would finish, its finish is undone (FLatentResponse +0x70 bRemoveAction, +0x68 link count) and this PC is
// "ready to play"; the game asks again every frame. CoopNative.arrive "<state> <tick> <kind>" (1 preparing, 2 ready to play; kind 1
// cutscene, 2 memory) for CoopProbe; the host's CoopProbe gives the go (CoopNative.arrgo "<delay ms>"), 15 s at most.
static ULONGLONG g_arr_go_due, g_arr_ready_at, g_arr_last_upd, g_arr_start_at;
static uintptr_t g_arr_cur;
static LONG g_arr_state, g_arr_kind, g_arr_pub = -1, g_arr_pub_kind = -1;
// (11-29 09:18, owner: on the guest "they don't have that one second of loading and you can actually see them phase through stuff")
// the first unfade within 20 s after PlayMemoryResidue is this PC's memory loading screen lifting: CoopNative.memlift "<tick>" (the
// host's CoopProbe gives the memory go at its own lift); removed at the next memory start
static volatile LONG g_mem_lift_done = 1;
static void mem_lift_note(void) {
    if (g_mem_lift_done || !g_memory_start_at || GetTickCount64() - g_memory_start_at > 20000) return;
    if (InterlockedExchange(&g_mem_lift_done, 1)) return;
    char p[MAX_PATH + 32]; snprintf(p, sizeof p, "%sCoopNative.memlift", g_dir);
    FILE *f = fopen(p, "w"); if (f) { fprintf(f, "%llu\n", (unsigned long long)GetTickCount64()); fclose(f); }
    logf_("memory start: our loading screen lifts (%.1f s after the start)", (GetTickCount64() - g_memory_start_at) / 1000.0);
}
static void mem_lift_reset(void) {
    char p[MAX_PATH + 32]; snprintf(p, sizeof p, "%sCoopNative.memlift", g_dir);
    DeleteFileA(p);
    InterlockedExchange(&g_mem_lift_done, 0);
}
static void arr_go_clear(void) {
    char p[MAX_PATH + 32]; snprintf(p, sizeof p, "%sCoopNative.arrgo", g_dir);
    DeleteFileA(p);
}
static void arr_publish(void) {
    LONG s = g_arr_state;
    if (s == g_arr_pub && g_arr_kind == g_arr_pub_kind) return;
    g_arr_pub = s; g_arr_pub_kind = g_arr_kind;
    char p[MAX_PATH + 32]; snprintf(p, sizeof p, "%sCoopNative.arrive", g_dir);
    if (s == 0) DeleteFileA(p);
    else { FILE *f = fopen(p, "w"); if (f) { fprintf(f, "%ld %llu %ld\n", s, (unsigned long long)GetTickCount64(), g_arr_kind); fclose(f); } }
    logf_("arrival gate: this PC is %s", s == 2 ? "READY TO PLAY (held for the go)" : s == 1 ? "preparing" : "out of the scene start");
}
static void arr_tick(void) {
    ULONGLONG now = GetTickCount64();
    if (g_arr_state && now - g_arr_last_upd > 3000) {
        logf_("arrival gate: our %s wait is gone (no update for 3 s)", g_arr_kind == 2 ? "memory" : "cutscene");
        g_arr_state = 0; g_arr_cur = 0; g_arr_go_due = 0;
        arr_publish();
        return;
    }
    if (g_arr_state == 2 && !g_arr_go_due) {
        char p[MAX_PATH + 32]; snprintf(p, sizeof p, "%sCoopNative.arrgo", g_dir);
        if (GetFileAttributesA(p) != INVALID_FILE_ATTRIBUTES) {
            int d = 0;
            FILE *f = fopen(p, "r"); if (f) { if (fscanf(f, "%d", &d) != 1) d = 0; fclose(f); }
            DeleteFileA(p);
            if (d < 0 || d > 500) d = 0;
            g_arr_go_due = now + (ULONGLONG)d;
            if (!g_arr_go_due) g_arr_go_due = 1;
            logf_("arrival gate: GO%s", d ? " (in a moment: half his ping)" : "");
            if (d) logf_("arrival gate: go delay %d ms", d);
        }
    }
}
// (12-09 17:17 test, owner blueprint: "the host enters the loading screen, then the guest will enter the loading screen. only once the
// [host] has seen that the guest is in the loading screen is he supposed to give the 'ready', then the guest can do the ready ...
// only when everything is ready on both ends is it supposed to show and start so that the sync is in sync") restore_sync=1, both PCs.
// A restoration memory (the restoration screen's JumpToMemory) has no ScenarioActor:WaitForMemoryResidueFinished for the arrival gate:
// its level script asks MuseumUtilityActor:IsPlayerPlayable every tick and plays its intro (Memory_e02430_001) on the first yes - on
// his PC 1 s before the host's, under his loading screen (he missed the opening and its subtitles). "memgate <pc> <fade>" from
// CoopProbe (host: at the vote's yes, right before RestoreItem; guest: at the host's "CoopRestoreSync") arms the same arrival gate
// (kind 2, "preparing") at once, so each PC reports from the moment its loading screen comes; <fade> 1 (guest) makes the host's call
// on our controller: UIHelper RequestLoadingFade(pc, pc, usage 0) as JumpToMemory does (same loading screen). Every unfade on this
// PC is held back meanwhile (the game lifts its loading screen when the new character appears, before the intro). The museum's first
// yes = READY TO PLAY, held at "not yet" until the go (CoopProbe's host: both READY and his move done); at the go the intro starts
// and the held unfades (each with its own context and caller, or our controller if that object is gone) plus our own usage-0 lift
// are made: both screens lift and the memory starts together. 30 s held at most, 60 s overall, then everything lifts anyway.
#define MEMGATE_CAP_MS 60000
#define MEMGATE_READY_CAP_MS 30000
// (12-09 17:44 test: the memory started only after the 60 s cap) IsPlayerPlayable says yes only once the screen's fade is gone (after
// the gate's end: 0, then 1 when the 0.5 s unfade was over, on both PCs), so it cannot be the ready point while the unfades are held.
// READY now = the memory's level script runs here (it asked IsPlayerPlayable at least once: BeginPlay done, ticking) and our
// character has appeared (its AppearPC unfade, 101, is held) - only the lift is left. At the go the held unfades are made on both
// PCs at once; the memory's own check then passes on both after the same 0.5 s and its intro starts together.
// The sequences played on this PC during the gate are listed in plugins\CoopNative.memseq (the host sends its list to the guests:
// on his PC Memory_e02430_005, played by the level script's BeginPlay, did not play at 17:44).
// g_rsmem_at (guest): a restoration memory runs; its museum's own end (FinishMuseum: his own trip back) is not run (crashed 17:47:27).
static volatile ULONGLONG g_memgate_at, g_rsmem_at, g_memgate_appear_at;
static volatile uintptr_t g_memgate_pc, g_memgate_req_pc;
static volatile LONG g_memgate_own_fade, g_memgate_arm_pending, g_memgate_req_fade, g_memgate_asked, g_memgate_yes;
#define MEMSEQ_N 16
static char g_memseq[MEMSEQ_N][96];
static int g_memseq_n;
static void memseq_note(const char *nm) {   // game thread
    for (int i = 0; i < g_memseq_n; i++) if (strcmp(g_memseq[i], nm) == 0) return;
    if (g_memseq_n >= MEMSEQ_N) return;
    snprintf(g_memseq[g_memseq_n++], sizeof g_memseq[0], "%s", nm);
    char p[MAX_PATH + 32]; snprintf(p, sizeof p, "%sCoopNative.memseq", g_dir);
    FILE *f = fopen(p, "w");
    if (f) { for (int i = 0; i < g_memseq_n; i++) fprintf(f, "%s\n", g_memseq[i]); fclose(f); }
    logf_("restoration memory: our memory played %s (during the gate)", nm);
}
static void memgate_arm(void) {
    ULONGLONG now = GetTickCount64();
    uintptr_t pc = g_memgate_req_pc;
    g_memgate_pc = pc; g_memgate_own_fade = g_memgate_req_fade;
    g_fade_held_n = 0; g_fade_hold_at = now; InterlockedExchange(&g_fade_hold, 1);
    g_memgate_at = now; g_memgate_asked = 0; g_memgate_yes = 0; g_memgate_appear_at = 0;
    g_memseq_n = 0;
    { char p[MAX_PATH + 32]; snprintf(p, sizeof p, "%sCoopNative.memseq", g_dir); DeleteFileA(p); }
    if (!g_coop_host) g_rsmem_at = now;
    if (g_memgate_own_fade && obj_alive(pc)) ((uitpfade_fn)ADDR_UI_REQUEST_LOADING_FADE)((void *)pc, (void *)pc, 0, 0);
    g_arr_cur = 1; g_arr_start_at = now; g_arr_ready_at = 0; g_arr_kind = 2; g_arr_go_due = 0; g_arr_last_upd = now; g_arr_state = 1;
    arr_go_clear();
    logf_("restoration memory: gate armed%s; unfades held until both PCs are ready (controller 0x%llX)",
          g_memgate_own_fade ? (obj_alive(pc) ? ", our loading screen requested as the host's (RequestLoadingFade usage 0)" : ", NO loading screen (controller gone)") : "",
          (unsigned long long)pc);
    arr_publish();
}
static void memgate_end(const char *why) {
    uintptr_t pc = g_memgate_pc;
    InterlockedExchange(&g_fade_hold, 0);
    LONG n = g_fade_held_n, made = 0;
    g_fade_held_n = 0;
    for (LONG i = 0; i < n && i < 8; i++) {
        uintptr_t c = g_fade_held_ctx[i], b = g_fade_held_caller[i];
        if (!obj_alive(c)) c = obj_alive(pc) ? pc : 0;
        if (!c) continue;
        if (!obj_alive(b)) b = c;
        ((uiunfade_fn)ADDR_UI_REQUEST_UNFADE)((void *)c, (void *)b, g_fade_held[i], g_fade_held_flag[i], 0.5f);
        made++;
    }
    if (g_memgate_own_fade && obj_alive(pc)) { ((uiunfade_fn)ADDR_UI_REQUEST_UNFADE)((void *)pc, (void *)pc, 0, 0, 0.5f); made++; }
    g_memgate_at = 0; g_memgate_own_fade = 0;
    if (g_arr_cur == 1) { g_arr_cur = 0; g_arr_state = 0; g_arr_go_due = 0; arr_publish(); }
    logf_("restoration memory: gate over (%s) -> %ld unfade(s) made, the screen lifts", why, made);
}
static void memgate_tick(void) {
    ULONGLONG now = GetTickCount64();
    if (g_arr_cur != 1 || !g_arr_state) { memgate_end("another scene took the arrival gate"); return; }
    g_arr_last_upd = now;   // loading: no museum call yet, the gate stays
    // (12-10 11:06, Prometheus III: Memory_e02530 never asks IsPlayerPlayable - 48 of the 60 memory levels do not; they play their
    // opening at BeginPlay - so neither PC got ready and both waited for the 60 s cap) ready = our character has appeared (its
    // AppearPC unfade held) and the memory runs here: it asked, or it played a scene during the gate, or 1.5 s have passed since
    if (g_arr_state == 1) {
        int appeared = 0;
        for (LONG i = 0; i < g_fade_held_n && i < 8; i++) if (g_fade_held[i] == 101) appeared = 1;
        if (appeared && !g_memgate_appear_at) g_memgate_appear_at = now;
        int running = g_memgate_asked || g_memseq_n > 0 || (g_memgate_appear_at && now - g_memgate_appear_at >= 1500);
        if ((appeared && running) || (g_memgate_asked && g_memgate_yes)) {
            g_arr_state = 2; g_arr_ready_at = now;
            logf_("restoration memory: READY TO PLAY %.1f s after the gate (%s; %s) -> held for the go (%d s at most)",
                  (now - g_arr_start_at) / 1000.0, appeared ? "our character has appeared: only its screen lift is left" : "the memory says we may start",
                  g_memgate_asked ? "the memory asked" : g_memseq_n > 0 ? "the memory played its first scene" : "1.5 s after our character appeared",
                  MEMGATE_READY_CAP_MS / 1000);
            arr_publish();
        }
    }
    if (g_arr_state == 2) {
        if (g_arr_go_due && now >= g_arr_go_due) { memgate_end("the go"); return; }
        if (now - g_arr_ready_at > MEMGATE_READY_CAP_MS) { memgate_end("30 s without a go"); return; }
    }
    if (now - g_memgate_at > MEMGATE_CAP_MS) memgate_end("60 s without the memory start");
}
static void game_thread_work(void) {
    scene_flags_sample();
    if (g_memgate_arm_pending && InterlockedExchange(&g_memgate_arm_pending, 0)) memgate_arm();
    if (g_memgate_at) memgate_tick();
    if (g_arr_state) arr_tick();
    if (g_unfade_pending) {
        uintptr_t wp = g_unfade_wait;
        ULONGLONG waited = wp ? GetTickCount64() - g_unfade_wait_at : 0;
        if (!(wp && waited < 10000 && readable(wp + 0xC12, 1) && *(volatile uint8_t *)(wp + 0xC12) == 1) && InterlockedExchange(&g_unfade_pending, 0)) {
            if (wp) logf_("unfade: our new character has appeared (waited %llu ms)", (unsigned long long)waited);
            run_unfade();
        }
    }
    if (g_dfade_pending && InterlockedExchange(&g_dfade_pending, 0)) run_deathfade();
    if (g_scenready_pending && InterlockedExchange(&g_scenready_pending, 0)) {
        uintptr_t c = g_scenready_ctx;
        if (c && readable(c, 0x30)) {
            logf_("scenready: setting the scene %s ready flag here (context 0x%llX)", g_scenready_own ? "own" : "partner", (unsigned long long)c);
            ((void (*)(void *, uint8_t))0x140914130ULL)((void *)c, (uint8_t)(g_scenready_own ? 1 : 0));
        } else logf_("scenready: no context");
    }
    if (g_memunfade_pending && InterlockedExchange(&g_memunfade_pending, 0)) {
        uintptr_t actor = g_memory_actor;
        if (actor && readable(actor, 8)) {
            uint8_t usage = (uint8_t)g_memunfade_usage;
            logf_("memunfade: UIHelper RequestUnfade(context = caller = 0x%llX, usage %u, down, 0.3 s)", (unsigned long long)actor, usage);
            ((uiunfade_fn)ADDR_UI_REQUEST_UNFADE)((void *)actor, (void *)actor, usage, 1, 0.3f);
            logf_("memunfade: returned");
        } else logf_("memunfade: no memory actor");
    }
    {
        LONG tf = InterlockedExchange(&g_tpfade_pending, -1);
        uintptr_t c = g_tpfade_ctx;
        if (tf >= 0 && c && readable(c, 8)) {
            uint8_t u;
            if (tf) {
                LONG req = g_tpfade_req_usage;
                u = (uint8_t)(req ? req : (g_tp_loading ? 64 : 48));
                InterlockedExchange(&g_tpfade_usage_on, u);
                ((uitpfade_fn)ADDR_UI_REQUEST_TELEPORT_FADE)((void *)c, (void *)c, 48, 0);   // black first in both modes
                if (u == 64) { g_tpf_step_ctx = c; g_tpf_step_at = GetTickCount64() + 800; InterlockedExchange(&g_tpf_step, 1); }
            } else {
                u = (uint8_t)g_tpfade_usage_on;
                if (u == 64 && g_tpf_step == 1) {              // the loading screen was not shown yet: only the black to lift
                    InterlockedExchange(&g_tpf_step, 0);
                    ((uiunfade_fn)ADDR_UI_REQUEST_UNFADE)((void *)c, (void *)c, 48, 0, 1.0f);
                } else if (u == 64) {
                    ((uiunfade_fn)ADDR_UI_REQUEST_UNFADE)((void *)c, (void *)c, 64, 0, 0.3f);   // (a 0 s unfade does nothing: 11-13 07:28 stuck)
                    g_tpf_step_ctx = c; g_tpf_step_at = GetTickCount64() + 600; InterlockedExchange(&g_tpf_step, 2);
                } else ((uiunfade_fn)ADDR_UI_REQUEST_UNFADE)((void *)c, (void *)c, u, 0, 1.0f);
            }
            logf_("tpfade: %s, usage %u (context 0x%llX)", tf ? (u == 64 ? "loading screen requested" : "teleport fade requested") : "unfade requested", u,
                  (unsigned long long)c);
        } else if (tf >= 0) logf_("tpfade: no valid context");
    }
    if (g_punfade_pending && InterlockedExchange(&g_punfade_pending, 0)) {
        uintptr_t c = g_punfade_ctx, sc = g_punfade_caller;
        static const uint8_t us[4] = {0, 64, 32, 100};
        if (c && readable(c, 8)) {
            for (int i = 0; i < 4; i++) {
                if (sc && readable(sc, 8)) ((uiunfade_fn)ADDR_UI_REQUEST_UNFADE)((void *)c, (void *)sc, us[i], 0, 0.5f);
                ((uiunfade_fn)ADDR_UI_REQUEST_UNFADE)((void *)c, (void *)c, us[i], 0, 0.5f);
            }
            logf_("partner: loading screen lifted (usages 0/64/32/100, caller the scene 0x%llX and the character 0x%llX)", (unsigned long long)sc, (unsigned long long)c);
        } else logf_("partner: unfade dropped (no valid character)");
    }
    if (g_tpf_step && GetTickCount64() >= g_tpf_step_at) {
        LONG st = InterlockedExchange(&g_tpf_step, 0);
        uintptr_t c = g_tpf_step_ctx;
        if (st && c && readable(c, 8)) {
            if (st == 1) ((uitpfade_fn)ADDR_UI_REQUEST_LOADING_FADE)((void *)c, (void *)c, 64, 0);
            else ((uiunfade_fn)ADDR_UI_REQUEST_UNFADE)((void *)c, (void *)c, 48, 0, 1.0f);
            logf_("tpfade: %s (context 0x%llX)", st == 1 ? "black -> loading screen" : "loading screen gone -> fading in from black", (unsigned long long)c);
        } else if (st) logf_("tpfade: step %ld dropped (no valid context)", st);
    }
    if (g_fade_release_pending && InterlockedExchange(&g_fade_release_pending, 0)) {
        InterlockedExchange(&g_fade_hold, 0);
        uintptr_t c = g_fade_release_ctx ? g_fade_release_ctx : g_fade_ctx;
        LONG n = g_fade_held_n;
        if (c && readable(c, 8)) for (LONG i = 0; i < n && i < 8; i++) ((uiunfade_fn)ADDR_UI_REQUEST_UNFADE)((void *)c, (void *)c, g_fade_held[i], g_fade_held_flag[i], 0.5f);
        logf_("fade hold: over, %ld unfade(s) made (context 0x%llX)", n, (unsigned long long)c);
        g_fade_held_n = 0;
    }
    if (g_levelup_pending && InterlockedExchange(&g_levelup_pending, 0)) run_levelup();
    if (g_syncall_pending && InterlockedExchange(&g_syncall_pending, 0)) run_syncall();
    if (g_look_cap_pending || g_look_send_pending) look_pump();
    if (g_look_op_pending && InterlockedExchange(&g_look_op_pending, 0)) look_ops_run();
    if (g_nc_pending) {
        uintptr_t r = ((uintptr_t (*)(uintptr_t, uintptr_t, uintptr_t, uintptr_t))g_nc[0])(g_nc[1], g_nc[2], g_nc[3], g_nc[4]);
        logf_("ncall 0x%llX(%llX, %llX, %llX, %llX) -> 0x%llX", (unsigned long long)g_nc[0], (unsigned long long)g_nc[1], (unsigned long long)g_nc[2],
              (unsigned long long)g_nc[3], (unsigned long long)g_nc[4], (unsigned long long)r);
        InterlockedExchange(&g_nc_pending, 0);
    }
    if (g_seatcam_pending && InterlockedExchange(&g_seatcam_pending, 0)) {
        uintptr_t pc = g_seatcam_pc, pw = g_seatcam_pawn;
        if (pc && pw && readable(pc, 8) && readable(pw, 8) && readable(*(uintptr_t *)pc + 0x8B8, 8)) {
            void **vt = *(void ***)pc;
            ((void (*)(void *, void *))vt[0x8B8 / 8])((void *)pc, (void *)pw);   // ClientRestart_Implementation
            logf_("seats: local restart of 0x%llX with 0x%llX", (unsigned long long)pc, (unsigned long long)pw);
        } else logf_("seats: local restart refused (0x%llX, 0x%llX)", (unsigned long long)pc, (unsigned long long)pw);
    }
    if (g_vols_pending && InterlockedExchange(&g_vols_pending, 0)) run_volcheck();
    if (g_lsvon_n) run_lsvon();
    if (g_lvlinfo_pending && InterlockedExchange(&g_lvlinfo_pending, 0)) run_lvlinfo();
    if (g_skipnotify_pending && InterlockedExchange(&g_skipnotify_pending, 0)) run_skipnotify();
    pn_game_thread();
}
// Scene relay (2026-10-30, after the Lies of P study, which plays cutscenes on every PC and relays only start/skip by name).
// ScenarioFunctionLibrary:RequestEvent (thunk 0x140B4B6F0) -> impl 0x14090CA30(Actor, FString* Event); SkipEventUIComponent:
// RequestSkipEvent (thunk 0x140B5A240) -> impl 0x1409CC030(component). Both PCs log every call and append it to CoopNative.relay:
// "event <actor name index> <number> <class name index> <event>" / "skip". CoopProbe on the host turns them into ClientMessages
// for the guest; on the guest the lines are its own events (duplicate filter).
#define ADDR_REQUEST_EVENT_IMPL 0x14090CA30ULL
#define ADDR_SKIP_EVENT_IMPL 0x1409CC030ULL
typedef uint64_t (*reqevent_fn)(void *actor, void *event);
typedef uint64_t (*skipevent_fn)(void *comp);
static reqevent_fn g_orig_request_event;
static int in_session_as_guest(void) {
    char b[16];
    return read_small_file("CoopNative.role", b, sizeof b) && strncmp(b, "guest", 5) == 0;
}
static skipevent_fn g_orig_skip_event;
static volatile LONG g_relay_logs;
static void relay_append(const char *line) {
    char path[MAX_PATH];
    snprintf(path, sizeof path, "%sCoopNative.relay", g_dir);
    FILE *f = _fsopen(path, "a", _SH_DENYNO);
    if (f) { fputs(line, f); fputc('\n', f); fclose(f); }
}
static uint64_t detour_request_event(void *actor, void *event) {
    char name[160] = "";
    uintptr_t e = (uintptr_t)event;
    if (e && readable(e, 16)) {
        const uint16_t *w = *(const uint16_t **)e;
        int n = *(int *)(e + 8);
        if (w && n > 0 && n < 150 && readable((uintptr_t)w, (size_t)n * 2)) {
            int k = 0;
            for (int i = 0; i < n - 1 && k < 150; i++) name[k++] = (w[i] >= 32 && w[i] < 127 && w[i] != ' ') ? (char)w[i] : '_';
            name[k] = 0;
        }
    }
    uintptr_t a = (uintptr_t)actor;
    int ni = 0, nn = 0, ci = 0;
    if (a && readable(a + 0x10, 0x10)) {
        ni = *(int *)(a + 0x18); nn = *(int *)(a + 0x1C);
        uintptr_t cls = *(uintptr_t *)(a + 0x10);
        if (cls && readable(cls + 0x18, 4)) ci = *(int *)(cls + 0x18);
    }
    if ((name[0] && strcmp(name, "None") != 0 && InterlockedIncrement(&g_relay_logs) <= 400))
        logf_("scene: RequestEvent(actor 0x%llX name %d_%d class %d, \"%s\")", (unsigned long long)a, ni, nn, ci, name);
    // (2026-10-31 guest log: RequestEvent runs every second for doors/Mistles/chests with an empty or "None" event: not relayed)
    if (name[0] && strcmp(name, "None") != 0) { char line[256]; snprintf(line, sizeof line, "event %d %d %d %s", ni, nn, ci, name); relay_append(line); }
    return g_orig_request_event(actor, event);
}
static uint64_t detour_skip_event(void *comp) {
    // 2026-11-02 (owner): a guest skipping on his own caused problems afterwards. In a session as guest (no fresh tpinfo) his own
    // skip input is ignored; the host's skip arrives through CoopProbe, which touches CoopNative.allowskip right before pressing it
    if (!g_host_pc && g_keep_outro && in_session_as_guest()) {
        char path[MAX_PATH];
        snprintf(path, sizeof path, "%sCoopNative.allowskip", g_dir);
        WIN32_FILE_ATTRIBUTE_DATA fa;
        int fresh = 0;
        if (GetFileAttributesExA(path, GetFileExInfoStandard, &fa)) {
            FILETIME now; GetSystemTimeAsFileTime(&now);
            ULONGLONG t = ((ULONGLONG)fa.ftLastWriteTime.dwHighDateTime << 32) | fa.ftLastWriteTime.dwLowDateTime;
            ULONGLONG n = ((ULONGLONG)now.dwHighDateTime << 32) | now.dwLowDateTime;
            fresh = n >= t && n - t < 3ULL * 10000000ULL;
        }
        if (!fresh) { logf_("scene: our own skip (0x%llX) ignored: only the host skips in co-op", (unsigned long long)(uintptr_t)comp); return 0; }
        DeleteFileA(path);
    }
    // (12-09 round) the prompt hands the skip to its listener (impl 0x14736ED20: weak pointer +0x128, Execute_OnNotifySkipEvent): in a
    // memory that is the museum (its skip = SkipCurrentMuseum) while one walks, the cutscene while one plays. The relay line names
    // the listener ("skip <class name index> <name index> <number>") so the guest's game skips the same thing, not always the memory
    uintptr_t lis = 0, c = (uintptr_t)comp;
    char lline[96] = "skip", ln[96] = "?", lc[96] = "?";
    if (c && readable(c + 0x128, 8)) {
        int idx = *(int *)(c + 0x128), ser = *(int *)(c + 0x12C), num = *(volatile int *)0x14429EC5CULL;
        uintptr_t items = *(volatile uintptr_t *)0x14429EC50ULL;
        if (idx >= 0 && idx < num && items && ser != 0 && readable(items + (uintptr_t)idx * 0x18, 0x18)) {
            uintptr_t it = items + (uintptr_t)idx * 0x18;
            if (*(int *)(it + 0x10) == ser) lis = *(uintptr_t *)it;
        }
    }
    if (lis && obj_alive(lis) && readable(lis + 0x10, 0x10) && readable(*(uintptr_t *)(lis + 0x10) + 0x18, 4)) {
        snprintf(lline, sizeof lline, "skip %d %d %d", *(int *)(*(uintptr_t *)(lis + 0x10) + 0x18), *(int *)(lis + 0x18), *(int *)(lis + 0x1C));
        mz_name(lis, ln, sizeof ln); mz_name(*(uintptr_t *)(lis + 0x10), lc, sizeof lc);
    } else lis = 0;
    uint64_t r = g_orig_skip_event(comp);
    logf_("scene: RequestSkipEvent(0x%llX) -> %llu (listener %s of %s)", (unsigned long long)(uintptr_t)comp, (unsigned long long)(r & 0xFF),
          lis ? ln : "none", lis ? lc : "-");
    relay_append(lline);
    return r;
}

// Ending-branch trace (2026-11-02): the guest's game picks a different post-boss ending than the host's (vestige branch). For
// 10 minutes after a boss kill, both PCs log what these queries return (ScenarioManager:GetPlayPolySymbol = the chosen large-poly
// cutscene; the vestige / progress / flag checks the flow may use). Exec thunks: (context, FFrame*, result); the result is read
// after the original ran: its first 16 bytes, and the text if it is an FString. At most 80 lines per function.
#define BRANCH_N 9
static const char *g_branch_name[BRANCH_N] = {"ScenarioManager:GetPlayPolySymbol", "ScenarioActor:GetProgressFlag", "ScenarioActor:GetVolatileFlags", "ScenarioActor:IsVolatileFlagsSet", "CharacterHelper:IsAcquiredBloodCodePiece", "BCRestorationUIComponent:IsAcquiredBloodCodePiece", "CharacterHelper:GetScenarioAfterMemoryResidue", "AppSaveManager:GetGameProgress", "AppSaveManager:CheckGameProgress"};
static const uint64_t g_branch_addr[BRANCH_N] = {0x140B49E40ULL, 0x140B3C9B0ULL, 0x140B3CD30ULL, 0x140B3D150ULL, 0x140A6BA10ULL, 0x140A3E2B0ULL, 0x140A68E10ULL, 0x140A04BB0ULL, 0x140A034A0ULL};
static const char *g_branch_expect[BRANCH_N] = {
    "\xE9\xAB\x92\x28\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\xE9\xAB\x1A\x21\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\xE9\xDB\x28\x21\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\xE9\x2B\x43\x21\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\xE9\x7B\xC4\x30\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\xE9\x0B\xEC\x10\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\xE9\x5B\x18\x30\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\xE9\x3B\x4C\xCB\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\xE9\xFB\x20\xCB\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC"};
static exec_fn g_branch_orig[BRANCH_N];
static volatile LONG g_branch_count[BRANCH_N];
static volatile ULONGLONG g_branch_kill_at;   // mirror of the boss kill time, set where the boss kill is noted
static void branch_note(int i, void *c, void *r) {
    if (!g_branch_kill_at || GetTickCount64() - g_branch_kill_at > 600000) return;
    if (InterlockedIncrement(&g_branch_count[i]) > 80) return;
    uintptr_t a = (uintptr_t)r;
    if (!a || !readable(a, 16)) { logf_("BRANCH %s ctx=0x%llX -> (no result)", g_branch_name[i], (unsigned long long)(uintptr_t)c); return; }
    const uint8_t *b = (const uint8_t *)a;
    char txt[96] = "";
    const uint16_t *w = *(const uint16_t **)a;
    int len = *(int *)(a + 8);
    if (w && len > 1 && len < 80 && readable((uintptr_t)w, (size_t)len * 2)) {
        int k = 0; txt[k++] = ' '; txt[k++] = '"';
        for (int j = 0; j < len - 1 && k < 90; j++) txt[k++] = (w[j] >= 32 && w[j] < 127) ? (char)w[j] : '?';
        txt[k++] = '"'; txt[k] = 0;
    }
    logf_("BRANCH %s ctx=0x%llX -> %02X %02X %02X %02X %02X %02X %02X %02X | %02X %02X %02X %02X%s", g_branch_name[i],
          (unsigned long long)(uintptr_t)c, b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], txt);
}
#define BRANCH_DETOUR(i) static void branch_det_##i(void *c, void *st, void *r) { g_branch_orig[i](c, st, r); branch_note(i, c, r); }
BRANCH_DETOUR(0)
BRANCH_DETOUR(1)
BRANCH_DETOUR(2)
BRANCH_DETOUR(3)
BRANCH_DETOUR(4)
BRANCH_DETOUR(5)
BRANCH_DETOUR(6)
BRANCH_DETOUR(7)
BRANCH_DETOUR(8)
static void *g_branch_det[BRANCH_N] = {branch_det_0, branch_det_1, branch_det_2, branch_det_3, branch_det_4, branch_det_5, branch_det_6, branch_det_7, branch_det_8};

// CheckGameProgress trace (2026-11-03): on the guest it answered "yes" where his synced flags say no (all vestiges, extra Nicola
// statue in the memory, the Nicola knight figure in the field). Impl 0x140792570(FString* symbol, UObject* ctx) -> bool; inside,
// 0x141DF3070(ctx) fetches the data object that is checked (cast against 0x1409FA3B0's class). Both PCs log symbol, answer, the
// context's class and the data object (address + class/name FName indexes; "fname <idx>" in CoopProbe.cmd resolves them):
// the first 150 calls of a run, and all calls for 10 min after a boss kill (at most 1500 more).
#define ADDR_CHECK_PROGRESS_IMPL 0x140792570ULL
#define ADDR_CTX_DATA 0x141DF3070ULL
typedef uint8_t (*checkprog_fn)(void *symbol, void *ctx);
typedef void *(*ctxdata_fn)(void *ctx);
static checkprog_fn g_orig_check_progress;
static volatile LONG g_cgp_logs, g_cgp_boss_logs;
// 2026-11-04: the trace stopped after 1500 calls, inside the memory, before the vestige checks that decide the ending. After the
// kill every symbol is now logged only when its answer changes, so the whole 10 minutes fit (hash -> last answer + 1).
static struct { uint32_t h; uint8_t v; } g_cgp_seen[4096];
static int cgp_changed(const char *name, uint8_t r) {
    uint32_t h = 2166136261u;
    for (const char *p = name; *p; p++) h = (h ^ (uint8_t)*p) * 16777619u;
    if (!h) h = 1;
    for (uint32_t i = 0; i < 4096; i++) {
        uint32_t k = (h + i) & 4095;
        if (g_cgp_seen[k].h == 0) { g_cgp_seen[k].h = h; g_cgp_seen[k].v = (uint8_t)(r + 1); return 1; }
        if (g_cgp_seen[k].h == h) { if (g_cgp_seen[k].v == r + 1) return 0; g_cgp_seen[k].v = (uint8_t)(r + 1); return 1; }
    }
    return 0;
}
static uint8_t detour_check_progress(void *symbol, void *ctx) {
    // the symbol is read BEFORE the call (2026-11-03: read afterwards it came out garbled; the impl consumes the FString)
    int boss = g_branch_kill_at && GetTickCount64() - g_branch_kill_at < 600000;
    int first = InterlockedIncrement(&g_cgp_logs) <= 150;
    if (!first && !boss) return g_orig_check_progress(symbol, ctx);
    char name[120] = "";
    uintptr_t e = (uintptr_t)symbol;
    if (e && readable(e, 16)) {
        const uint16_t *w = *(const uint16_t **)e;
        int n = *(int *)(e + 8);
        if (w && n > 0 && n < 110 && readable((uintptr_t)w, (size_t)n * 2)) {
            int k = 0;
            for (int i = 0; i < n - 1 && k < 110; i++) name[k++] = (w[i] >= 32 && w[i] < 127) ? (char)w[i] : '?';
            name[k] = 0;
        }
    }
    uint8_t r = g_orig_check_progress(symbol, ctx);
    if (!first && (!cgp_changed(name, r) || InterlockedIncrement(&g_cgp_boss_logs) > 4000)) return r;
    uintptr_t c = (uintptr_t)ctx, d = 0;
    int cc = -1, dc = -1, dn = -1;
    if (c && readable(c + 0x10, 0x10)) { uintptr_t cl = *(uintptr_t *)(c + 0x10); if (cl && readable(cl + 0x18, 4)) cc = *(int *)(cl + 0x18); }
    if (c) d = (uintptr_t)((ctxdata_fn)ADDR_CTX_DATA)(ctx);
    if (d && readable(d + 0x10, 0x10)) {
        dn = *(int *)(d + 0x18);
        uintptr_t cl = *(uintptr_t *)(d + 0x10); if (cl && readable(cl + 0x18, 4)) dc = *(int *)(cl + 0x18);
    }
    logf_("CGP %s -> %u | ctx 0x%llX class %d | data 0x%llX class %d name %d", name, r, (unsigned long long)c, cc, (unsigned long long)d, dc, dn);
    return r;
}

// ---- Boss arena on a guest's PC (12-09, boss_arena_guest=1) ----
// Owner: "boss flash is still appearing on reload". Single player and the host never show it. The rest's enemy-level reload rebuilds
// the arena (BP_BossArea_*, in the area's _Enemy level) with its pre-fight boss model (PreStartSKActorList +0x4E8, a
// SkeletalMeshActor, Ridge: SK_RussianHatKnight_2). ABossAreaBase::BeginPlay (vtable 0x142D06FD0 slot 94, stub 0x14069FEF0, body
// 0x14694D400) runs the arena's setup, among it the defeat check 0x1469771E0 (BossDefeatSymbol +0x3C0 through CheckGameProgress
// 0x140792570; defeated -> the arena goes, its model with it), ONLY with authority (Role +0x118 == 3); on a guest it just sets
// bIsActiveBossArea. So on his PC the model stood there (0.96-4.3 s in the 12-09 logs) until the host's removal came over the network.
// Here, right after his arena's BeginPlay (the same step, before anything is drawn), his game asks the same question the host's
// arena asks (CheckGameProgress with the arena's own BossDefeatSymbol, string copied by 0x141A7A240 as the game does) and, when the
// boss is beaten, sets the pre-fight models hidden (AActor::SetActorHiddenInGame, vtable +0x2C0) as the host's game has them gone.
// The arena itself is left to the host's removal (a client may not destroy it).
#define ADDR_ARENA_BEGINPLAY 0x14069FEF0ULL
typedef void (*arena_bp_fn)(void *arena);
static arena_bp_fn g_orig_arena_bp;
// (12-10, Collins St02: his game hid the 5 pre-fight models at the arena's start, 0.6 s later they were shown again and stood until
// the host's removal came; owner: "these fixes need to account for other instances too") the solo study showed single player also
// rebuilds the arena at every rest - only the host's copy knows the boss is beaten. So his copy now takes that decision as a whole:
// it is marked beaten (bIsBossDefeated +0x3E6), its pre-fight models are hidden, and for 30 s any call that would show one of them
// again (AActor::SetActorHiddenInGame, the vtable +0x2C0 target, hooked once at the first such arena) is refused and logged with
// its caller - the host's game has them gone. ABossAreaBase is the one class of every boss area in the game.
// (12-10, owner: on the guest's PC "he could still hear the boss approaching" at rests) sound log, sound_log=1: while CoopProbe's
// boss watch runs ("soundlog <s>"), every Wwise event posted through UAkComponent::PostAkEvent (impl 0x154BD9CA0) or
// UAkGameplayStatics::PostEvent (impl 0x154BDB290) is logged with its event and owner. (The first try, UE4SS RegisterHook on the
// same functions from Lua, crashed the host inside UE4SS when the player's Mistle animation posted its sound.)
static volatile ULONGLONG g_soundlog_until, g_soundlog_from;
static volatile LONG g_soundlog_n;
typedef int64_t (*ak8_fn)(void *, void *, void *, void *, void *, void *, void *, void *);
static ak8_fn g_orig_ak_comp_post, g_orig_ak_static_post;
static void soundlog_line(const char *kind, void *ev, uintptr_t owner) {
    ULONGLONG now = GetTickCount64();
    if (!g_soundlog_until || now > g_soundlog_until || InterlockedIncrement(&g_soundlog_n) > 80) return;
    char en[96] = "?", on[96] = "-";
    if (ev && obj_alive((uintptr_t)ev)) mz_name((uintptr_t)ev, en, sizeof en);
    if (owner && obj_alive(owner)) mz_name(owner, on, sizeof on);
    logf_("sound: +%.2f s %s %s on %s", (now - g_soundlog_from) / 1000.0, kind, en, on);
}
static int64_t detour_ak_comp_post(void *self, void *ev, void *c, void *d, void *e, void *f, void *g, void *h) {
    if (g_soundlog_until) {
        uintptr_t comp = (uintptr_t)self, owner = 0;
        if (comp && readable(comp + 0x20, 8)) owner = *(uintptr_t *)(comp + 0x20);   // UObject outer = the component's actor
        soundlog_line("PostAkEvent", ev, owner);
    }
    return g_orig_ak_comp_post(self, ev, c, d, e, f, g, h);
}
static int64_t detour_ak_static_post(void *ev, void *actor, void *c, void *d, void *e, void *f, void *g, void *h) {
    if (g_soundlog_until) soundlog_line("PostEvent", ev, (uintptr_t)actor);
    return g_orig_ak_static_post(ev, actor, c, d, e, f, g, h);
}
#define ARENA_GUARD_N 16
static volatile uintptr_t g_arena_guard[ARENA_GUARD_N];
static volatile ULONGLONG g_arena_guard_at;
static uintptr_t g_sahig_at;
typedef void (*sahig_fn)(void *actor, uint8_t hidden);
static sahig_fn g_orig_sahig;
static void detour_sahig(void *actor, uint8_t hidden) {
    if (!hidden && g_arena_guard_at && GetTickCount64() - g_arena_guard_at < 30000) {
        for (int i = 0; i < ARENA_GUARD_N; i++) {
            if (g_arena_guard[i] && g_arena_guard[i] == (uintptr_t)actor) {
                char mn[96];
                mz_name((uintptr_t)actor, mn, sizeof mn);
                logf_("boss arena: %s was to be shown again on our PC (caller 0x%llX) -> kept hidden: the host's game has the boss beaten",
                      mn, (unsigned long long)(uintptr_t)__builtin_return_address(0));
                // (12-10 v0.403) who starts the pre-fight setup on his copy (the figures' intro animation with Oliver's sounds, the
                // walls' mist): the whole call chain, once per caller and arena start
                static ULONGLONG bt_at[4]; static uintptr_t bt_caller[4];
                uintptr_t rc = (uintptr_t)__builtin_return_address(0);
                int slot = -1, seen = 0;
                for (int k = 0; k < 4; k++) { if (bt_caller[k] == rc && bt_at[k] == g_arena_guard_at) seen = 1; if (slot < 0 && bt_at[k] != g_arena_guard_at) slot = k; }
                if (!seen && slot >= 0) {
                    bt_at[slot] = g_arena_guard_at; bt_caller[slot] = rc;
                    void *frames[28];
                    USHORT n = RtlCaptureStackBackTrace(1, 28, frames, NULL);
                    char bt[28 * 20] = "";
                    for (USHORT j = 0; j < n; j++) { char one[20]; snprintf(one, sizeof one, " %llX", (unsigned long long)(uintptr_t)frames[j]); strcat_s(bt, sizeof bt, one); }
                    logf_("boss arena: call chain of that show (caller 0x%llX):%s", (unsigned long long)rc, bt);
                }
                return;
            }
        }
    }
    g_orig_sahig(actor, hidden);
}
static void detour_arena_bp(void *arena) {
    g_orig_arena_bp(arena);
    uintptr_t a = (uintptr_t)arena;
    if (!a || !readable(a + 0x118, 1) || !readable(a + 0x3C0, 0x10) || !readable(a + 0x4E8, 0x10)) return;
    uint8_t role = *(uint8_t *)(a + 0x118);
    char an[96];
    mz_name(a, an, sizeof an);
    char sym[80] = "";
    const uint16_t *w = *(const uint16_t **)(a + 0x3C0);
    int len = *(int *)(a + 0x3C8);
    if (w && len > 1 && len < 70 && readable((uintptr_t)w, (size_t)len * 2)) {
        int k = 0;
        for (int i = 0; i < len - 1 && k < 70; i++) sym[k++] = (w[i] >= 32 && w[i] < 127) ? (char)w[i] : '?';
        sym[k] = 0;
    }
    if (role == 3) { logf_("boss arena: %s began play with authority (the game's own setup and defeat check ran, symbol \"%s\")", an, sym); return; }
    if (!sym[0]) { logf_("boss arena: %s began play on our PC (role %u), no defeat symbol -> left as it is", an, role); return; }
    struct { void *data; int num, max; } tmp = { 0, 0, 0 };
    ((void *(*)(void *, void *))0x141A7A240ULL)(&tmp, (void *)(a + 0x3C0));
    uint8_t def = ((uint8_t (*)(void *, void *))ADDR_CHECK_PROGRESS_IMPL)(&tmp, arena);
    if (!def) { logf_("boss arena: %s began play on our PC (role %u): \"%s\" not reached -> left as it is", an, role, sym); return; }
    uintptr_t data = *(uintptr_t *)(a + 0x4E8);
    int n = *(int *)(a + 0x4F0), hid = 0;
    if (readable(a + 0x3E6, 1)) *(uint8_t *)(a + 0x3E6) = 1;   // bIsBossDefeated: his copy knows what the host's knows
    if (n > 0 && n < 64 && data && readable(data, (size_t)n * 8)) {
        for (int i = 0; i < n; i++) {
            uintptr_t m = ((uintptr_t *)data)[i];
            if (!obj_alive(m) || !readable(*(uintptr_t *)m + 0x2C0, 8)) continue;
            if (!g_sahig_at) {
                uintptr_t fn = *(uintptr_t *)(*(uintptr_t *)m + 0x2C0);
                if (fn && readable(fn, 16)) {
                    MH_STATUS c = MH_CreateHook((void *)fn, (void *)detour_sahig, (void **)&g_orig_sahig);
                    MH_STATUS e = c == MH_OK ? MH_EnableHook((void *)fn) : c;
                    g_sahig_at = fn;
                    logf_("boss arena: SetActorHiddenInGame 0x%llX hooked (keeps a beaten boss's models hidden on our PC) -> %s / %s",
                          (unsigned long long)fn, MH_StatusToString(c), MH_StatusToString(e));
                }
            }
            for (int j = 0; j < ARENA_GUARD_N; j++) {   // newest arena first: older entries are overwritten in turn
                if (!g_arena_guard[j] || !obj_alive(g_arena_guard[j]) || j == ARENA_GUARD_N - 1) { g_arena_guard[j] = m; break; }
            }
            g_arena_guard_at = GetTickCount64();
            ((void (*)(void *, uint8_t))(*(void ***)m)[0x2C0 / 8])((void *)m, 1);
            char mn[96];
            mz_name(m, mn, sizeof mn);
            logf_("boss arena: pre-fight model %s hidden", mn);
            hid++;
        }
    }
    // (12-10 round 2: no figures any more, but the fog walls still showed - no collision) the arena's walls (Walls +0x5D8,
    // ABossWallBase: BlockWall +0x380, MistWall +0x388): the mist is hidden here in the same step and guarded like the models;
    // CoopProbe then switches them off with the game's own setters (its boss-door routine of 11-03, which so far only knew bosses
    // he saw die in this run) - told through CoopNative.arenabeaten
    int walls = 0;
    uintptr_t wd = readable(a + 0x5D8, 0x10) ? *(uintptr_t *)(a + 0x5D8) : 0;
    int wn = wd ? *(int *)(a + 0x5E0) : 0;
    if (wn > 0 && wn < 32 && readable(wd, (size_t)wn * 8)) {
        for (int i = 0; i < wn; i++) {
            uintptr_t wl = ((uintptr_t *)wd)[i];
            if (!obj_alive(wl) || !readable(wl + 0x388, 8)) continue;
            uintptr_t mist = *(uintptr_t *)(wl + 0x388);
            if (!obj_alive(mist) || !readable(*(uintptr_t *)mist + 0x2C0, 8)) continue;
            for (int j = 0; j < ARENA_GUARD_N; j++) {
                if (!g_arena_guard[j] || !obj_alive(g_arena_guard[j]) || j == ARENA_GUARD_N - 1) { g_arena_guard[j] = mist; break; }
            }
            ((void (*)(void *, uint8_t))(*(void ***)mist)[0x2C0 / 8])((void *)mist, 1);
            walls++;
        }
    }
    char bp[MAX_PATH + 32];
    snprintf(bp, sizeof bp, "%sCoopNative.arenabeaten", g_dir);
    FILE *bf = fopen(bp, "a");
    if (bf) { fprintf(bf, "%llX\n", (unsigned long long)a); fclose(bf); }
    logf_("boss arena: %s began play on our PC (role %u): \"%s\" already reached (the check the host's arena runs) -> marked beaten, %d pre-fight model(s) and %d wall mist(s) hidden at its start and kept hidden, as the host's game has them gone",
          an, role, sym, hid, walls);
}

// Game-thread pump (2026-10-30, after the Lies of P study, which drains its queue from a hooked engine tick): UGameEngine::Tick
// 0x14EBE3C20 (UE4SS finds the same address; it hooks it too, later, on top of ours). (this, float DeltaSeconds, bool bIdleMode).
#define ADDR_GAME_ENGINE_TICK 0x14EBE3C20ULL
typedef void (*enginetick_fn)(void *self, float delta, uint8_t idle);
static enginetick_fn g_orig_engine_tick;
static volatile LONG64 g_engine_ticks;
static void detour_engine_tick(void *self, float delta, uint8_t idle) {
    g_heartbeat = GetTickCount64(); g_game_tid = GetCurrentThreadId();
    if (InterlockedIncrement64(&g_engine_ticks) == 1) {
        logf_("game-thread pump: first GameEngine::Tick (thread %lu)", GetCurrentThreadId());
        // 2026-11-04: first tick 22 s with the Lua mods off, 80 s with them on: their polling slows the load. They wait for this file.
        char tp[MAX_PATH + 32];
        snprintf(tp, sizeof tp, "%sCoopNative.ticked", g_dir);
        FILE *tf = fopen(tp, "w");
        if (tf) { fputs("1", tf); fclose(tf); }
    }
    game_thread_work();
    g_orig_engine_tick(self, delta, idle);
}
static void detour_get_state(void *context, void *stack, void *result) {
    g_heartbeat = GetTickCount64(); g_game_tid = GetCurrentThreadId();
    if (g_replay_pending && context && context == g_vetoed_sm && InterlockedExchange(&g_replay_pending, 0)) {
        LONG kind = InterlockedExchange(&g_vetoed_kind, 0);
        g_vetoed_sm = NULL;
        logf_("replay: calling the vetoed %s for real", kind == 2 ? "EndCooperativeMode" : "SwitchToEndCoop");
        if (kind == 2) g_orig_end_coop(context); else g_orig_switch_end_coop(context);
    }
    game_thread_work();
    int menu = g_vestige_enabled && from_menu(stack);
    g_orig_get_state(context, stack, result);
    if (menu && result) { *(uint8_t *)result = 0; InterlockedIncrement(&g_vestige_overrides); }
    InterlockedIncrement(&g_calls);
    if (result) InterlockedExchange(&g_last_state, *(uint8_t *)result);
}

// UAppSessionManager state-machine handler (body moved by Denuvo; original-location stub 0x140839A30).
// It maps an internal session event code (0..0x22) to ERescueSignalState at this+0xE08; events 0x1F and 0x20
// set 4 = EndOfCooperativeMode (Ghidra, 2026-10-26). Called indirectly (no direct calls to the stub).
#define ADDR_SESSION_STATE_HANDLER 0x146EA3AC0ULL
#define OFF_RESCUE_SIGNAL_STATE 0xE08
typedef void (*state_fn)(uint8_t *self, uint32_t a2, uint32_t event);
static state_fn g_orig_state_handler;

// The handler above is only the "on enter state" notification (veto there did not hold, 2-PC test 2026-10-26): the state
// machine stores the new internal state at this+0xD90 before notifying. It only logs now.
static void note_rest_event(void *frame);
static void detour_state_handler(uint8_t *self, uint32_t a2, uint32_t event) {
    void *caller = __builtin_return_address(0);
    void *frames[12];
    USHORT n = RtlCaptureStackBackTrace(1, 12, frames, NULL);
    uint8_t before = self[OFF_RESCUE_SIGNAL_STATE];
    g_orig_state_handler(self, a2, event);
    char bt[12 * 20] = "";
    for (USHORT i = 0; i < n; i++) {
        char one[20];
        snprintf(one, sizeof one, " %llX", (unsigned long long)(uintptr_t)frames[i]);
        strcat_s(bt, sizeof bt, one);
    }
    logf_("SESSION EVENT 0x%02X (a2=%u) state %u -> %u, caller %llX, backtrace:%s",
          event, a2, before, self[OFF_RESCUE_SIGNAL_STATE], (unsigned long long)(uintptr_t)caller, bt);
    if (event == 0x16 && n > 1) note_rest_event(frames[1]);
}

// Veto experiment (off by default): AppSessionManager "EndCooperativeMode" (stub 0x140832D70, body 0x146E92EF0; only direct
// caller 0x146966279, a player-death handler). With no other players it switches the internal state (+0xD90) to 0x1F at once;
// otherwise it sets the request flag +0xDC0, which 0x14081C940 turns into 0x1F shortly after. Skipping the whole function while
// CoopNative.ini has veto_endcoop=1 AND CoopNative.flags reports a spectate window (boss fight, one player dead, one alive)
// keeps both the request and the state change from happening. Needed on host and guest (each ends co-op on its own side).
#define ADDR_END_COOP_BODY 0x146E92EF0ULL
static volatile LONG g_veto_enabled, g_spectate_window;

// Session 7: a boss kill calls EndCooperativeMode ~2 s after MulticastGainRewards; the polled flag was 0.3 s stale and the veto
// stalled the host's outro on a black screen. Re-read the flag file at the moment of the decision instead.
static int read_small_file(const char *name, char *buf, size_t size);
static int window_now(void) {
    char buf[8];
    LONG win = read_small_file("CoopNative.flags", buf, sizeof buf) && buf[0] == '1';
    InterlockedExchange(&g_spectate_window, win);
    return win;
}

static void detour_end_coop(void *sm) {
    uintptr_t caller = (uintptr_t)__builtin_return_address(0);
    // (11-27, coop_keep=1) EndCooperativeMode's only direct caller is the player-death handler: a death no longer ends co-op
    if (g_coop_keep) {
        g_keep_veto_at = GetTickCount64();
        logf_("EndCooperativeMode from 0x%llX  *** VETOED (coop_keep: a death does not end co-op) ***", (unsigned long long)caller);
        return;
    }
    if (g_veto_enabled && window_now()) {
        logf_("EndCooperativeMode from 0x%llX  *** VETOED (spectate window) ***", (unsigned long long)caller);
        g_vetoed_sm = sm; InterlockedExchange(&g_vetoed_kind, 2);
        return;
    }
    logf_("EndCooperativeMode from 0x%llX (allowed)", (unsigned long long)caller);
    guest_leave_save("the session ends (EndCooperativeMode)");
    g_orig_end_coop(sm);
}

// Session 7 (2026-10-27): with the EndCooperativeMode veto on, both sides still ended co-op through 0x14081BDA0 (in .xtls, not
// Denuvo-moved), the small "switch the internal state to 0x1F" function that EndCooperativeMode has inlined. The guest reached it
// from a Blueprint-called native (return 0x14633CFA0, after getting the session manager); the host from the session monitor
// (return 0x146E653C0) once no other player was left. Veto it in the spectate window, except from the monitor: when the other
// player is really gone, the host must end co-op.
#define ADDR_SWITCH_END_COOP 0x14081BDA0ULL
#define CALLER_NO_PLAYERS_LEFT 0x146E653C0ULL

// Group teleport (session 9 two-PC test): the host's Mistle teleport calls SwitchToEndCoop from 0x146678D02 in the same
// millisecond as RequestPlayerSpawnToCheckPoint and the session ended (guest disconnected). Never seen from anywhere else, so with
// group_teleport=1 that caller is vetoed and the guest stays in the session for the follow-up spawn.
#define CALLER_TELEPORT_END_COOP 0x146678D02ULL
// Far teleport (session 9, St09 -> another stage): ~1 s after the arrival a second end came from 0x146D627CF (area-entry handling,
// behind check 0x140829370; also seen once after a solo cross-area teleport) and ended the session. Vetoed for 60 s after a
// group teleport starts, logged at most once a second, to see whether the game keeps retrying.
#define CALLER_AREA_END_COOP 0x146D627CFULL
static volatile ULONGLONG g_tp_started_at, g_last_area_veto_log;
static volatile LONG g_area_vetoes;
static volatile LONG g_group_teleport;
// Home Base (session 9): a separate map. Vanilla ends co-op and then travels there; with the vetoes the host was spawned at the
// Home Base spot inside the field map, fell into a pit and died. The teleport's destination comes from the native implementation
// 0x1409A1800(component, FieldID, PointIndex) (called by the RequestPlayerSpawnToCheckPoint thunk); destinations listed in
// teleport_skip_fields=<id>,<id> (CoopNative.ini) keep the vanilla behaviour. Every teleport logs its FieldID/PointIndex.
#define ADDR_SPAWN_TO_CHECKPOINT_IMPL 0x1409A1800ULL
// (all three: 12 arguments passed through, so stack arguments 5+ reach the original unchanged; 4 broke a boss intro, session 9)
typedef uint64_t (*spawnimpl_fn)(void *self, int64_t field, int64_t point, void *d, void *e, void *f, void *g, void *h, void *i, void *j, void *k, void *l);
static spawnimpl_fn g_orig_spawn_impl;
static volatile LONG g_tp_skip;            // 1 while the current teleport goes to a skipped destination
static volatile ULONGLONG g_hb_at;         // Home Base teleport with the session kept: start
static volatile ULONGLONG g_tp_arrived_at; // Mistle group teleport: the host's characters re-spawned (v7 lock reset)
static int g_lock_reset_tp;                // lock_reset_tp=1
static void rec_window(int seconds, const char *why);
static int g_skip_fields[16], g_skip_n;
static volatile LONG g_in_ui_tp, g_vote_pass;   // teleport vote: inside the menu teleport call / the next one may go through
// (12-10, owner: "even though it is single player, teleporting from place to place has a delay") CoopProbe says "solo 1" while
// we are the host and nobody else is in the session: the teleport then is the game's own (no vote hold, no group-teleport marker)
static volatile LONG g_solo;
static int g_vote_on;                          // teleport_vote=1
static int g_vote_hb;                          // vote_home_base=1 (2026-11-21, owner: "can we have the teleport vote work for the home base too?")
static volatile LONG g_tp_pending;
static void write_teleport_marker(const char *what);
static uint64_t detour_spawn_impl(void *self, int64_t field, int64_t point, void *d, void *e, void *f, void *g, void *h, void *i, void *j, void *k, void *l) {
    int skip = 0;
    int fid = (int)field, pid = (int)point;   // 32-bit ints in edx/r8d; the upper halves are not defined
    for (int i = 0; i < g_skip_n; i++) if (g_skip_fields[i] == fid) skip = 1;
    InterlockedExchange(&g_tp_skip, skip);
    logf_("teleport destination: FieldID %d, PointIndex %d%s", fid, pid, skip ? "  (teleport_skip_fields: vanilla behaviour)" : "");
    if (g_vote_on && g_in_ui_tp && !g_solo) {
        LONG pass = InterlockedExchange(&g_vote_pass, 0);
        if (!pass && (fid != 0 || g_vote_hb)) {
            char vp[MAX_PATH + 32];
            snprintf(vp, sizeof vp, "%sCoopNative.votereq", g_dir);
            FILE *vf = fopen(vp, "w");
            if (vf) { fprintf(vf, "%d %d\n", fid, pid); fclose(vf); }
            logf_("teleport vote: FieldID %d, PointIndex %d held until everyone agrees", fid, pid);
            return 0;
        }
        write_teleport_marker("start");
        InterlockedExchange(&g_tp_pending, 1);
    }
    if (fid == 0 && !skip) {   // Home Base with the session kept (2026-11-06): CoopProbe watches the levels and holds the character
        g_hb_at = GetTickCount64();
        rec_window(85, "Home Base trip");
        char hp[MAX_PATH + 32];
        snprintf(hp, sizeof hp, "%sCoopNative.hbwatch", g_dir);
        FILE *hf = fopen(hp, "w");
        if (hf) { fputs("1", hf); fclose(hf); }
    }
    InterlockedIncrement(&g_in_spawn_impl);
    uint64_t rr = g_orig_spawn_impl(self, field, point, d, e, f, g, h, i, j, k, l);
    InterlockedDecrement(&g_in_spawn_impl);
    return rr;
}
// Second far-teleport test: with that veto the same area-entry code went on to 0x1409F1BA0 (called from 0x146D62972, result
// unused), which showed "multiplayer is not possible in this area" and ended co-op through a Blueprint path (state 0x1F from
// 0x146E85B35). That call is skipped in the same 60 s window.
// Fog (11-12 research): AAppLevelStreamingVolume state: +0x3C8 bit 1 = bDisabled, +0x3E0 = bAutoEnableFromFirstSpawnToQuitGame, +0x3F8 = native
// "enabled" byte, +0x3F9 = native force-disable byte; the game recomputes bDisabled = (+0x3E0 && !+0x3F8) || +0x3F9 || IsAllForceDisabled.
// SetForceDisableAll(WorldContext, bool) native impl 0x14068AE50 (relocated 0x146919E60): called with true from 0x146FD1333 (a method that acts in
// its state 4) and with false at world start / from MainGame's level script; every call is logged with its caller. IsAllForceDisabled 0x14067FE50.
#define ADDR_SET_FORCE_DISABLE_ALL 0x14068AE50ULL
#define ADDR_IS_ALL_FORCE_DISABLED 0x14067FE50ULL
typedef void (*sfda_fn)(void *ctx, uint8_t on);
static sfda_fn g_orig_sfda;
static volatile LONG g_sfda_logs, g_volraw_logs, g_vols_logs;
static void detour_sfda(void *ctx, uint8_t on) {
    uintptr_t ra = (uintptr_t)__builtin_return_address(0);
    g_orig_sfda(ctx, on);
    if (InterlockedIncrement(&g_sfda_logs) <= 100)
        logf_("SetForceDisableAll(ctx 0x%llX, %u) from 0x%llX", (unsigned long long)(uintptr_t)ctx, (unsigned)on, (unsigned long long)ra);
}
// "lsvon <volume>" (host, fog streaming): the game's own switches of that volume back on: enabled byte 1, force byte 0, bDisabled cleared
// (kept set if the game-wide "force disable all" is on, which is logged). Queued, run on the game thread.
static volatile uintptr_t g_lsvon_q[16];
static volatile LONG g_lsvon_n;
static uint8_t is_all_force_disabled(uintptr_t v) { return ((uint8_t (*)(void *))ADDR_IS_ALL_FORCE_DISABLED)((void *)v); }
static void run_lsvon_one(uintptr_t a) {
    if (!a || !readable(a, 0x410)) { logf_("lsvon: 0x%llX not readable", (unsigned long long)a); return; }
    uint8_t *v = (uint8_t *)a;
    uint8_t e0 = v[0x3E0], f8 = v[0x3F8], f9 = v[0x3F9];
    unsigned before = (unsigned)((*(volatile uint32_t *)(v + 0x3C8) >> 1) & 1);
    uint8_t all = is_all_force_disabled(a);
    v[0x3F8] = 1;
    v[0x3F9] = 0;
    if (all) *(volatile uint32_t *)(v + 0x3C8) |= 2u; else *(volatile uint32_t *)(v + 0x3C8) &= ~2u;
    logf_("lsvon: 0x%llX was auto %u enabled %u force %u disabled %u, all-off %u -> disabled %u", (unsigned long long)a, e0, f8, f9, before, all,
          (unsigned)((*(volatile uint32_t *)(v + 0x3C8) >> 1) & 1));
}
static void run_lsvon(void) {
    LONG n = InterlockedExchange(&g_lsvon_n, 0);
    for (LONG i = 0; i < n && i < 16; i++) run_lsvon_one(g_lsvon_q[i]);
}
#define ADDR_AREA_NOTIFY 0x1409F1BA0ULL
#define CALLER_AREA_NOTIFY 0x146D62977ULL
typedef uint64_t (*areanotify_fn)(void *a, void *b, void *c, void *d, void *e, void *f, void *g, void *h, void *i, void *j, void *k, void *l);
static areanotify_fn g_orig_area_notify;
static int in_teleport_window(void);
static uint64_t detour_area_notify(void *a, void *b, void *c, void *d, void *e, void *f, void *g, void *h, void *i, void *j, void *k, void *l) {
    if ((uintptr_t)__builtin_return_address(0) == CALLER_AREA_NOTIFY) {
        if (((g_group_teleport || g_keep_outro || g_fog_free) && in_teleport_window()) || g_coop_keep) {
            logf_("teleport: area-entry \"no multiplayer here\" step skipped (%s)", g_coop_keep ? "coop_keep" : "group_teleport");
            return 0;
        }
        logf_("area-entry \"no multiplayer here\" step (allowed)");
    }
    return g_orig_area_notify(a, b, c, d, e, f, g, h, i, j, k, l);
}
// Just before that call the teleport code shows "ending the co-op activity / distress signal" (IsOnlineMultiplay picks the text,
// then 0x14083A630(ctx, text); return value unused there). With group_teleport=1 the call from that spot is skipped.
#define ADDR_SHOW_SESSION_MESSAGE 0x14083A630ULL
#define CALLER_TELEPORT_MESSAGE 0x146678CFAULL
typedef uint64_t (*showmsg_fn)(void *a, void *b, void *c, void *d, void *e, void *f, void *g, void *h, void *i, void *j, void *k, void *l);
static showmsg_fn g_orig_show_msg;
static uint64_t detour_show_msg(void *a, void *b, void *c, void *d, void *e, void *f, void *g, void *h, void *i, void *j, void *k, void *l) {
    if (g_group_teleport && !g_tp_skip && (uintptr_t)__builtin_return_address(0) == CALLER_TELEPORT_MESSAGE) {
        logf_("teleport: \"ending co-op / distress signal\" message skipped (group_teleport)");
        return 0;
    }
    return g_orig_show_msg(a, b, c, d, e, f, g, h, i, j, k, l);
}
// session 10: also for 10 minutes after a boss kill with keep_outro=1 (entering the memory area ran the same area-entry check and
// ended co-op, 07:11:55)
static volatile ULONGLONG g_outro_at, g_bosskill_at;   // bosskill: any MulticastFinishBossBattle (also solo)
static int in_teleport_window(void) {
    ULONGLONG now = GetTickCount64();
    return (g_tp_started_at && now - g_tp_started_at < 60000) || (g_keep_outro && g_outro_at && now - g_outro_at < 600000) || g_fog_free;
}
static void detour_switch_end_coop(void *sm) {
    uintptr_t caller = (uintptr_t)__builtin_return_address(0);
    if (g_group_teleport && caller == CALLER_TELEPORT_END_COOP && !g_tp_skip) {
        logf_("SwitchToEndCoop from 0x%llX  *** VETOED (group_teleport: Mistle teleport) ***", (unsigned long long)caller);
        g_tp_started_at = GetTickCount64();
        return;
    }
    if ((g_group_teleport || g_keep_outro || g_fog_free) && caller == CALLER_AREA_END_COOP && in_teleport_window()) {
        LONG n = InterlockedIncrement(&g_area_vetoes);
        ULONGLONG now = GetTickCount64();
        if (now - g_last_area_veto_log > 1000) {
            g_last_area_veto_log = now;
            logf_("SwitchToEndCoop from 0x%llX  *** VETOED (group_teleport: area entry, %ld so far) ***", (unsigned long long)caller, n);
        }
        return;
    }
    // (11-27, owner: "the network connection should persist at all times, and the games functions to call them off are disabled unless
    // the guest specifically leaves the game or the host ceases cooperation") coop_keep=1: the game-logic ends are blocked: entering
    // another area (0x146D627CF), a Mistle teleport (0x146678D02), the death end (0x14633CFA0, within 60 s of our own death: 11-27
    // 09:50:32 his death sent him home) and any end within 10 s after a blocked one (its follow-up steps, e.g. 0x14082BEDC). Always
    // open: the session monitor's "no other player left" (0x146E653C0: the other player is really gone), and every other path (his
    // own leaving, the title, the join reset 0x14082BEDC about 35 s after every start).
    if (g_coop_keep && caller != CALLER_NO_PLAYERS_LEFT) {
        ULONGLONG now = GetTickCount64();
        const char *why = NULL;
        if (caller == CALLER_AREA_END_COOP) why = "entering another area";
        else if (caller == CALLER_TELEPORT_END_COOP) why = "Mistle teleport";
        else if (caller == 0x14633CFA0ULL && g_own_death_at && now - g_own_death_at < 60000) why = "death";
        else if (g_keep_veto_at && now - g_keep_veto_at < 10000) why = "follow-up of a blocked end";
        if (why) {
            g_keep_veto_at = now;
            logf_("SwitchToEndCoop from 0x%llX  *** VETOED (coop_keep: %s) ***", (unsigned long long)caller, why);
            return;
        }
    }
    if (g_veto_enabled && caller != CALLER_NO_PLAYERS_LEFT && window_now()) {
        logf_("SwitchToEndCoop from 0x%llX  *** VETOED (spectate window) ***", (unsigned long long)caller);
        g_vetoed_sm = sm; InterlockedExchange(&g_vetoed_kind, 1);
        return;
    }
    rec_window(20, "session end");
    logf_("SwitchToEndCoop from 0x%llX (allowed)", (unsigned long long)caller);
    guest_leave_save("the session ends (SwitchToEndCoop)");
    g_orig_switch_end_coop(sm);
}

// R1 (rest at a Mistle in co-op), off unless CoopNative.ini has rest_in_coop=1. The Mistle's IsActionButtonActive override
// (vtable 0x142D09658 +0x660 -> stub 0x1406AF330 -> body 0x1469781B0) greys the prompt out when IsOnlineMultiplay() is true
// (Ghidra 2026-10-26). We answer "false" to IsOnlineMultiplay only for calls coming from inside that function.
#define ADDR_IS_ONLINE_MULTIPLAY_BODY 0x146E7BC90ULL   // impl stub 0x140828C80
#define MISTLE_PROMPT_BEGIN 0x1469781B0ULL
#define MISTLE_PROMPT_END   0x1469782E0ULL               // past the last return seen in the decompile
typedef uint8_t (*multiplay_fn)(void *ctx);
static multiplay_fn g_orig_multiplay;
static volatile LONG g_field_stream, g_field_stream_n;
static volatile LONG g_rest_in_coop, g_rest_overrides;

// The rest action: the Mistle's ProcessInputButtonEvent (vtable +0x618 -> stub 0x1406BB510 -> body 0x146A1CB70) starts with
// "if ((state != Opened || !MultiPlayersCheck()) && pressed) { rest }" (Ghidra 2026-10-26); the call is near the start.
#define MISTLE_INPUT_BEGIN 0x146A1CB70ULL
#define MISTLE_INPUT_END   0x146A1CC00ULL
// Purple Mistles (warp portals, kit 255, warp_coop=1, host; owner 11-25: "i activated the purple mistle, but the teleport prompt is
// greyed out"). BP_WarpPortal_C (AWarpPortalBase) vtable 0x142D2E7D0: IsActionButtonActive +0x660 -> stub 0x140724420 -> body
// 0x146B56920 (co-op checks: 0x140828AC0 at +0x10, IsOnlineMultiplay at +0x3D, MultiPlayersCheck at +0xB5), ProcessInputButtonEvent
// +0x618 -> stub 0x140731460 -> body 0x146B71370. Like the Mistle prompt: the three checks answer "single player" for calls from
// inside these two functions while we host with guests. A check from the input function = the host pressed the portal: the group
// teleport starts ("start warp": guests held, brought next to the host once it arrived; dropped if the portal did not teleport).
#define WARP_PROMPT_BEGIN 0x146B56920ULL
#define WARP_PROMPT_END   0x146B56A80ULL
#define WARP_INPUT_BEGIN  0x146B71370ULL
#define WARP_INPUT_END    0x146B71B70ULL
// (kit 257) the "move to the corresponding point" dialog's Yes: MultiPlayersCheck from 0x146B72C2C refused it (11-25 17:37:56); the
// group teleport now starts there, not at the press (the press only opens the dialog)
#define WARP_DECIDE_BEGIN 0x146B72B00ULL
#define WARP_DECIDE_END   0x146B72D00ULL
#define WARP_STEP_BEGIN   0x146B7CC00ULL
#define WARP_STEP_END     0x146B7CD00ULL
static int g_warp_coop;   // warp_coop=1
static int g_guest_vestige;   // guest_vestige=1: a guest may restore vestiges (his memory does not play together yet)
static volatile LONG g_warp_overrides;
static int coop_fresh(void);
static volatile LONG g_coop_host;
static int from_warp(uintptr_t caller) {
    if (!g_warp_coop || !g_coop_host || !coop_fresh()) return 0;
    int prompt = caller >= WARP_PROMPT_BEGIN && caller < WARP_PROMPT_END, input = caller >= WARP_INPUT_BEGIN && caller < WARP_INPUT_END;
    // (kit 256) the teleport step after the press: MultiPlayersCheck from 0x146B7CC49 refused it (11-25 17:32:23)
    int step = caller >= WARP_STEP_BEGIN && caller < WARP_STEP_END;
    int decide = caller >= WARP_DECIDE_BEGIN && caller < WARP_DECIDE_END;
    if (!prompt && !input && !step && !decide) return 0;
    if (InterlockedIncrement(&g_warp_overrides) <= 12 || decide) logf_("warp portal: co-op check from 0x%llX (%s) answered \"single player\"", (unsigned long long)caller, prompt ? "prompt" : input ? "input" : decide ? "dialog Yes" : "teleport step");
    if (decide) {
        static ULONGLONG last;
        if (GetTickCount64() - last > 15000) {
            last = GetTickCount64();
            write_teleport_marker("start warp");
            InterlockedExchange(&g_tp_pending, 1);
            logf_("warp portal: the host uses a purple Mistle -> guests follow like a group teleport");
        }
    }
    return 1;
}
static int from_mistle_prompt(uintptr_t caller) {
    return (caller >= MISTLE_PROMPT_BEGIN && caller < MISTLE_PROMPT_END) ||
           (caller >= MISTLE_INPUT_BEGIN && caller < MISTLE_INPUT_END);
}

// While rest_in_coop is on, log every distinct caller (outside the prompt) that gets "true" from one of the three
// co-op checks, so the check behind the rest action itself shows up when the player presses E.
#define MAX_CALLERS 64
static volatile LONG64 g_seen[3][MAX_CALLERS];
// Item 6 research (2026-10-30): enemies do not respawn on a co-op rest; the reset callers above were not even called at the last
// rests. For 120 s after each rest start, log every distinct caller of IsOnlineMultiplay / MultiPlayersCheck with its answer (also
// solo, where they answer false), so a solo rest and a co-op rest can be compared.
static volatile LONG64 g_rest_seen[2][MAX_CALLERS];
static volatile ULONGLONG g_rest_log_from;
static void note_rest_caller(int which, uintptr_t caller, int answer) {
    static const char *names[2] = {"IsOnlineMultiplay", "MultiPlayersCheck"};
    if (!g_rest_log_from || GetTickCount64() - g_rest_log_from > 120000) return;
    LONG64 key = (LONG64)(caller | ((uintptr_t)(answer & 1) << 63));
    for (int i = 0; i < MAX_CALLERS; i++) {
        LONG64 v = g_rest_seen[which][i];
        if (v == key) return;
        if (v == 0 && InterlockedCompareExchange64(&g_rest_seen[which][i], key, 0) == 0) {
            logf_("rest window: %s from 0x%llX -> %d (+%llu ms)", names[which], (unsigned long long)caller, answer,
                  (unsigned long long)(GetTickCount64() - g_rest_log_from));
            return;
        }
    }
}
static void start_rest_log(const char *why) {
    for (int w = 0; w < 2; w++) for (int i = 0; i < MAX_CALLERS; i++) g_rest_seen[w][i] = 0;
    g_rest_log_from = GetTickCount64();
    logf_("rest window: logging co-op checks for 120 s (%s)", why);
    // (12-05) boss watch: CoopProbe starts its 12 s boss log at a Mistle rest, also in single player
    if (strstr(why, "CloseOnlineSession(8)")) {
        char rp[MAX_PATH + 40]; snprintf(rp, sizeof rp, "%sCoopNative.reststart", g_dir);
        FILE *rf = fopen(rp, "w"); if (rf) { fprintf(rf, "%llu\n", (unsigned long long)GetTickCount64()); fclose(rf); }
    }
}
static void note_caller(int which, uintptr_t caller) {
    static const char *names[3] = {"IsOnlineMultiplay", "MultiPlayersCheck", "PromptBlock1"};
    for (int i = 0; i < MAX_CALLERS; i++) {
        LONG64 v = g_seen[which][i];
        if (v == (LONG64)caller) return;
        if (v == 0 && InterlockedCompareExchange64(&g_seen[which][i], (LONG64)caller, 0) == 0) {
            logf_("new caller of %s returning true: 0x%llX", names[which], (unsigned long long)caller);
            return;
        }
    }
}

// R6, the guest's own rest (guest_rest=1, guest only; session 8). With rest_in_coop his E press starts the vanilla rest, which asks
// the session to close the enemy-reset channel: CloseOnlineSession (stub 0x1408176A0 -> body 0x146E5C3D0(world context, bits)),
// called with 8 from the Mistle's ProcessInputButtonEvent. On the host that runs session events 0x16 -> 0x17 -> 0x18 and the rest goes
// on; on a guest only 0x16 -> 0x19 came and he sat at the Mistle for good. On the guest, answer "done" for that call without touching
// the session: the host's world is not reset by his rest, and his rest no longer waits for the session.
#define ADDR_CLOSE_SESSION 0x1408176A0ULL
typedef uint64_t (*closesession_fn)(void *ctx, uint8_t bits);
static closesession_fn g_orig_close_session;
static volatile LONG g_guest_rest;
static uint64_t detour_close_session(void *ctx, uint8_t bits) {
    uintptr_t caller = (uintptr_t)__builtin_return_address(0);
    if (bits == 8 && caller >= 0x146A1CB70ULL && caller < 0x146A1CB70ULL + 0x800) start_rest_log("CloseOnlineSession(8) from the Mistle input");
    if (g_guest_rest && bits == 8 && caller >= 0x146A1CB70ULL && caller < 0x146A1CB70ULL + 0x800) {
        logf_("CloseOnlineSession(8) from the Mistle input 0x%llX  *** SKIPPED (guest_rest) ***", (unsigned long long)caller);
        return 1;
    }
    return g_orig_close_session(ctx, bits);
}

// R6 v2: skipping the session part was not enough: the rest also changes the Mistle actor itself and asserted on the guest
// (CheckPointBase.cpp:850). With guest_rest=1 the guest's E press at an opened Mistle no longer runs the Mistle's
// ProcessInputButtonEvent (vtable +0x618 -> stub 0x1406BB510 -> body 0x146A1CB70(mistle, pressed, character)) at all; CoopNative
// writes CoopNative.restreq and CoopProbe opens his Mistle menu directly (BP_CheckpointUIComponent:Open, validated on the host).
#define ADDR_MISTLE_INPUT 0x1406BB510ULL
static char g_dir[MAX_PATH];   // defined (tentatively) again further down
typedef void (*mistleinput_fn)(void *mistle, uint8_t pressed, void *character);
static mistleinput_fn g_orig_mistle_input;
// Guest activates a Mistle (2026-11-26; owner 11-25: "the guest should be able to activate mistles for the host's world just like it
// was his"). With guest_mistles=1 a guest's press at a Mistle that is not open yet (CheckPointState +0x660: Wait 0 / Opening 1) does
// not run the Mistle's own input (the activation has host-only parts like the rest, which asserted on a guest); CoopNative writes
// CoopNative.mistlereq "<mistle> <state>" and CoopProbe asks the host to open it in the host's world (his own save follows through
// the progress mirror). Its prompt is switched on by the trigger list ("trigbtn").
static volatile LONG g_guest_mistles;
static void detour_mistle_input(void *mistle, uint8_t pressed, void *character) {
    if (g_guest_mistles && pressed == 1 && mistle && readable((uintptr_t)mistle + 0x660, 1) && *((uint8_t *)mistle + 0x660) != 2) {
        char path[MAX_PATH];
        snprintf(path, sizeof path, "%sCoopNative.mistlereq", g_dir);
        FILE *f = _fsopen(path, "w", _SH_DENYNO);
        if (f) { fprintf(f, "%llX %u\n", (unsigned long long)(uintptr_t)mistle, (unsigned)*((uint8_t *)mistle + 0x660)); fclose(f); }
        logf_("Mistle input at 0x%llX (state %u, not open)  *** activation asked from the host (guest_mistles) ***", (unsigned long long)(uintptr_t)mistle,
              (unsigned)*((uint8_t *)mistle + 0x660));
        return;
    }
    if (g_guest_rest && pressed == 1 && mistle && readable((uintptr_t)mistle + 0x660, 1) && *((uint8_t *)mistle + 0x660) == 2) {
        // item 7 (2026-10-30 20:51): his game crashed (inside UE4SS, null read) opening the menu while the host sat at the Mistle.
        // ACheckPointBase.InputterHolder (+0x6C0) = the character using it; while that is someone else, open nothing
        uintptr_t holder = readable((uintptr_t)mistle + 0x6C0, 8) ? *(uintptr_t *)((uintptr_t)mistle + 0x6C0) : 0;
        if (holder && holder != (uintptr_t)character) {
            logf_("Mistle input at 0x%llX: in use by 0x%llX (the host rests) -> menu NOT opened", (unsigned long long)(uintptr_t)mistle,
                  (unsigned long long)holder);
            return;
        }
        char path[MAX_PATH];
        snprintf(path, sizeof path, "%sCoopNative.restreq", g_dir);
        FILE *f = _fsopen(path, "w", _SH_DENYNO);
        if (f) { fputs("1", f); fclose(f); }
        logf_("Mistle input at 0x%llX  *** vanilla rest SKIPPED (guest_rest), menu requested *** (holder 0x%llX)", (unsigned long long)(uintptr_t)mistle,
              (unsigned long long)holder);
        return;
    }
    g_orig_mistle_input(mistle, pressed, character);
}

// Enemy reset on a co-op rest (session 7: the host rested, enemies stayed). During those rests two more callers got "true" from
// IsOnlineMultiplay: 0x1465871A7 ("if multiplayer, an extra condition must hold, else skip") and 0x1462711CE (branches on
// multiplayer). Guess, to be tested: answer "false" to those two for 6 s after a rest starts (session event 0x16 raised from the
// Mistle's ProcessInputButtonEvent).
#define REST_RESET_CALLER1 0x1465871A7ULL
#define REST_RESET_CALLER2 0x1462711CEULL
#define REST_WINDOW_MS 120000   // the reset check comes when the player leaves the Mistle (session 8: 19 s after sitting down)
static volatile ULONGLONG g_rest_started;
static int g_rest_try;   // rest_try=1
static volatile LONG g_reset_overrides;
static int in_rest_window(void) { return g_rest_started && GetTickCount64() - g_rest_started < REST_WINDOW_MS; }
static int g_reset_always;   // enemy_reset_always=1
// 2026-11-21: the two overrides above turned out to sit in kill handling, not in the rest: 0x1462711C9 merges a multiplayer-only list into
// the drop candidates when online, 0x1465871A2 runs a step online only when an interface (+0x60, vfunc +0xE8) agrees. Answering "not
// multiplayer" there for 120 s after every rest made kills in that window use the single-player rules. Retired: only with
// rest_reset_overrides=1 (default off), so kills always use the game's co-op rules.
static int g_reset_overrides_on;   // rest_reset_overrides=1

// Single-player rest reset in co-op (rest_reload=1; owner 2026-11-21: "build the single-player-style rest reset"). Alone, every rest
// reloads the area's _Enemy levels from disk = the complete reset (positions, aggro, the killed ones back). Online the game skips it:
// the zone streaming asks IsOnlineMultiplay (caller 0x146D36F21) and stops (rest windows: solo -> 0 and the levels reload, co-op -> 1
// and nothing reloads). CoopProbe says whether a rest may do it now ("restreload_ok 1": host, every guest near); at the rest start
// (session event 0x16 from the Mistle input) zone streaming answers "not multiplayer" (the fieldstream switch) and CoopProbe switches it
// back ("fieldstream 0") once it has seen the enemy levels unload and come back, or the rest end without a reload.
static int g_rest_reload;              // rest_reload=1
static volatile LONG g_restreload_ok;  // from CoopProbe
static volatile LONG g_restreload_seq;
static void rest_reload_begin_ex(const char *why, int force) {
    if (!g_rest_reload) return;
    if (!g_restreload_ok && !force) { logf_("rest reload: %s, not now (CoopProbe: not the host with every guest near) -> the game's co-op rest", why); return; }
    InterlockedExchange(&g_field_stream_n, 0);
    InterlockedExchange(&g_field_stream, 1);
    LONG seq = InterlockedIncrement(&g_restreload_seq);
    char p[MAX_PATH + 32];
    snprintf(p, sizeof p, "%sCoopNative.restreload", g_dir);
    FILE *f = fopen(p, "w");
    if (f) { fprintf(f, "%ld\n", seq); fclose(f); }
    logf_("rest reload #%ld: %s -> zone streaming answers 'not multiplayer' (the single-player rest reset) until CoopProbe sees the enemy levels back", seq, why);
}
static void rest_reload_begin(const char *why) { rest_reload_begin_ex(why, 0); }
// Session event 0x16 raised from the Mistle's input function (frame 2 in session 7) = a rest just started.
static void note_rest_event(void *frame) {
    uintptr_t f = (uintptr_t)frame;
    if (!g_rest_in_coop || f < MISTLE_INPUT_BEGIN || f >= MISTLE_INPUT_BEGIN + 0x800) return;
    g_rest_started = GetTickCount64();
    logf_("rest_in_coop: rest started%s", g_reset_overrides_on ? ", enemy-reset overrides active for 120000 ms" : "");
    rest_reload_begin("the host rests at a Mistle");
}

// Talking to NPCs as a guest (2026-11-06): BP_ScenarioStarter:ProcessInputButtonEvent shows "Unable to start the conversation in online mode"
// when AppOnlineWrapper:IsOnlineMultiplay is true and GetHostActor != Inputter. Blueprint functions cannot be hooked on our UE4SS, so the
// exec thunk of IsOnlineMultiplay answers false when the calling script function has that name (FFrame+0x10 = Node, UObject+0x18 = FName
// index; the index comes from CoopProbe: "talkfn <hex>"). Every other caller gets the real answer.
#define ADDR_EXEC_ONLINE_MULTIPLAY 0x140A056C0ULL
static exec_fn g_orig_exec_multiplay;
static volatile LONG g_talk_name = -1, g_talk_answers;
// (11-29 21:40) the time of this PC's last press on a story character (BP_ScenarioStarter:ProcessInputButtonEvent asks IsOnlineMultiplay
// there): a story scene that starts right after it was started by our own conversation, not by the level (detour_flow_exec)
static volatile ULONGLONG g_talk_press_at;
static void detour_exec_multiplay(void *ctx, void *stack, void *result) {
    g_orig_exec_multiplay(ctx, stack, result);
    LONG want = g_talk_name;
    if (want >= 0 && stack && result) {
        uintptr_t node = *(uintptr_t *)((uintptr_t)stack + 0x10);
        if (node && *(int *)(node + 0x18) == want) g_talk_press_at = GetTickCount64();
        if (node && *(int *)(node + 0x18) == want && *(uint8_t *)result) {
            *(uint8_t *)result = 0;
            if (InterlockedIncrement(&g_talk_answers) <= 300) logf_("talk: IsOnlineMultiplay answered false for ProcessInputButtonEvent (Node 0x%llX, object 0x%llX)", (unsigned long long)node, (unsigned long long)*(uintptr_t *)((uintptr_t)stack + 0x18));
        }
    }
    if (g_vestige_keep && stack && result && *(uint8_t *)result && (g_vest_menu_n > 0 || g_vest_menu_names_n > 0) && readable((uintptr_t)stack + 0x18, 8)) {
        uintptr_t obj = *(uintptr_t *)((uintptr_t)stack + 0x18);
        uintptr_t cls = obj && readable(obj + 0x10, 8) ? *(uintptr_t *)(obj + 0x10) : 0;
        LONG n = g_vest_menu_n; if (n > VEST_MENU_N) n = VEST_MENU_N;
        LONG nn = g_vest_menu_names_n; if (nn > VEST_MENU_N) nn = VEST_MENU_N;
        int hit = 0;
        for (LONG i = 0; cls && i < n && !hit; i++) if (g_vest_menu_cls[i] == cls) hit = 1;
        for (LONG i = 0; cls && i < nn && !hit; i++) if (class_name_is(cls, g_vest_menu_names[i])) hit = 1;
        if (hit && coop_fresh() && !g_coop_host && !g_guest_vestige && !g_guest_mem) {
            // Prototype (2026-11-25): a guest's own restoration memory runs only on his PC (stuck on its loading screen), so in a
            // session his "Restore vestiges" keeps the game's own answer (its "unavailable in multiplayer" notice) unless guest_vestige=1
            static ULONGLONG lastlog;
            if (GetTickCount64() - lastlog > 10000) { lastlog = GetTickCount64(); logf_("vestige: Restore vestiges as a guest is not available yet (guest_vestige off)"); }
        } else if (hit) {
            g_vest_menu_at = GetTickCount64();
            // Memory vote (kit 254; owner 11-25: "it should call the function to start the memory only after a decision has been made"):
            // in co-op "Restore vestiges" first keeps the real answer (the menu shows its own notice and stays open) and CoopProbe asks
            // everyone (CoopNative.memvotereq); after everyone agreed (CoopNative.memvotepass, 2 minutes) the next choice opens it.
            // (12-09 owner spec) vestige_vote_confirm=1: no vote at the menu any more; the vote comes at the restoration's own confirm
            if (g_mem_vote && !g_vest_vote_confirm && coop_fresh() && !memvote_pass_fresh(1)) {
                static ULONGLONG lastreq;
                if (GetTickCount64() - lastreq > 3000) {
                    lastreq = GetTickCount64();
                    char rq[MAX_PATH + 32];
                    snprintf(rq, sizeof rq, "%sCoopNative.memvotereq", g_dir);
                    FILE *rf = fopen(rq, "w");
                    if (rf) { fputs("menu\n", rf); fclose(rf); }
                }
                logf_("memory vote: Restore vestiges chosen in co-op -> everyone is asked first (the menu keeps its own answer for now)");
            } else {
                *(uint8_t *)result = 0;
                if (InterlockedIncrement(&g_vest_menu_answers) <= 40)
                    logf_("vestige: a companion's talk menu asked IsOnlineMultiplay -> false (object 0x%llX, class 0x%llX): Restore vestiges allowed%s", (unsigned long long)obj, (unsigned long long)cls,
                          g_mem_vote && coop_fresh() ? " (everyone agreed)" : "");
            }
        }
    }
}

// Recording round (2026-11-06, rec=1 in the ini; none of this is hooked without it). Log only: what the game itself does with NPCs on each PC.
// Lines start with "rec ". Windows (rec_window) reset the per-kind caps, so every event of interest gets its own share of the log.
//   setvis/hide   SetProgressVisibility impl 0x140913E80, hide-all-components 0x140913E90
//   onrep         exec OnRepProgressVisibility: the replicated value really arrived here
//   npcstart      NPC start 0x1408E54F0 (+0xBD8 value, +0xBD9 a replicated value is waiting, +0xBDA started)
//   unique        duplicate pick 0x14090C6A0: did the Destroy work on this PC? (UE refuses it without authority)
//   exclude       ExcludeCharacters 0x1408F2DA0
//   release       +0xB84 drop 0x140448000 and 0x140447ED0 with a backtrace: who finishes a character's setup
//   flag          UScenarioManager::SetProgressFlag 0x140913590 (does nothing on a guest: shows what his game tried)
//   lock          [404]/[408]/[40C]/block sampled every 50 ms inside a window, on change
//   raw           census of the addresses in CoopNative.recset (command "reccensus")
static volatile LONG g_rec;
static volatile ULONGLONG g_rec_until;
static volatile LONG g_rec_win[8];
#define REC_CAP(kind, cap) (g_rec && InterlockedIncrement(&g_rec_win[kind]) <= (cap))
static void rec_window(int seconds, const char *why) {
    if (!g_rec) return;
    g_rec_until = GetTickCount64() + (ULONGLONG)seconds * 1000;
    for (int i = 0; i < 8; i++) InterlockedExchange(&g_rec_win[i], 0);
    logf_("rec window: %d s (%s)", seconds, why);
}
static int rec_killed(uintptr_t o) {   // bit 29 of the FUObjectItem flags, as the game checks it
    if (o < 0x10000 || !readable(o + 0xC, 4)) return -1;
    int idx = *(int *)(o + 0xC);
    uintptr_t base = *(volatile uintptr_t *)0x14429EC50ULL;
    if (idx < 0 || idx >= *(volatile int *)0x14429EC5CULL || !base || !readable(base + (uintptr_t)idx * 0x18 + 8, 4)) return -1;
    return (int)((*(uint32_t *)(base + (uintptr_t)idx * 0x18 + 8) >> 29) & 1);
}
static int rec_client_flag(void) {     // what 0x141EBAA10 (IsServer) reads: [0x144380950]+0xE39, 0 = server
    uintptr_t g = *(volatile uintptr_t *)0x144380950ULL;
    return g && readable(g + 0xE39, 1) ? *(uint8_t *)(g + 0xE39) : -1;
}
static void rec_bt(char *out, size_t size) {
    void *f[14];
    USHORT n = RtlCaptureStackBackTrace(2, 14, f, NULL);
    size_t at = 0;
    out[0] = 0;
    for (USHORT i = 0; i < n && at + 20 < size; i++) at += (size_t)snprintf(out + at, size - at, " %llX", (unsigned long long)(uintptr_t)f[i]);
}
typedef void (*rec_v1)(void *self);
typedef void (*rec_vb)(void *self, char v);
typedef uint64_t (*rec_r4)(uint64_t a, uint64_t b, uint64_t c, uint64_t d);
static rec_vb g_orig_setvis, g_orig_hide;
static void detour_setvis(void *self, char v) {
    uintptr_t a = (uintptr_t)self;
    if (REC_CAP(0, 250) && readable(a + 0xBD8, 4) && readable(a + 0x118, 2))
        logf_("rec setvis 0x%llX -> %d (value %u, waiting %u, started %u, role %u)", (unsigned long long)a, (int)v, *(uint8_t *)(a + 0xBD8),
              *(uint8_t *)(a + 0xBD9), *(uint8_t *)(a + 0xBDA), *(uint8_t *)(a + 0x118));
    g_orig_setvis(self, v);
}
static void detour_hide(void *self, char v) {
    uintptr_t a = (uintptr_t)self;
    if (REC_CAP(1, 250) && readable(a + 0xBD8, 4) && readable(a + 0x118, 2))
        logf_("rec hide 0x%llX hide=%d (value %u, waiting %u, started %u, role %u)", (unsigned long long)a, (int)v, *(uint8_t *)(a + 0xBD8),
              *(uint8_t *)(a + 0xBD9), *(uint8_t *)(a + 0xBDA), *(uint8_t *)(a + 0x118));
    g_orig_hide(self, v);
}
static exec_fn g_orig_onrep;
static void detour_onrep(void *ctx, void *stack, void *result) {
    uintptr_t a = (uintptr_t)ctx;
    if (REC_CAP(2, 300) && readable(a + 0xBD8, 4))
        logf_("rec onrep 0x%llX value %u, started %u", (unsigned long long)a, *(uint8_t *)(a + 0xBD8), *(uint8_t *)(a + 0xBDA));
    g_orig_onrep(ctx, stack, result);
}
static rec_v1 g_orig_npc_start;
static void detour_npc_start(void *self) {
    uintptr_t a = (uintptr_t)self;
    if (REC_CAP(4, 300) && readable(a + 0xBD8, 4) && readable(a + 0x118, 2))
        logf_("rec npcstart 0x%llX value %u, waiting %u, role %u, dormancy %u", (unsigned long long)a, *(uint8_t *)(a + 0xBD8), *(uint8_t *)(a + 0xBD9),
              *(uint8_t *)(a + 0x118), *(uint8_t *)(a + 0x119));
    g_orig_npc_start(self);
}
typedef struct { uintptr_t *data; int num; int max; } rec_ptrs;
typedef void (*rec_unique_fn)(void *self, rec_ptrs *a);
static rec_unique_fn g_orig_unique;
// (12-13, the friend's vanished character, third 3-player session) the game's DoUniqueCharacters (0x14090C6A0) gets every character of
// one personage and keeps one at random, Destroy on the others. At the Home Base load (04:44:23 host time) it got the two guests' held
// old characters (both player characters) and destroyed the friend's: his controller had no character, he was never brought. With one
// guest there is never a second player character. Player characters are left out of that list (unique_keep_players=0 turns it off).
static volatile LONG g_unique_keep_players = 1;
static int ac_is_obj(uintptr_t p);
static int is_player_char(uintptr_t o) {
    if (!o || !ac_is_obj(o) || !readable(o + 0x10, 8)) return 0;
    char cn[64]; mz_name(*(uintptr_t *)(o + 0x10), cn, sizeof cn);
    return strcmp(cn, "BP_Player_C") == 0;
}
static void detour_unique(void *self, rec_ptrs *a) {
    uintptr_t c[6]; int n = a && a->data ? a->num : 0;
    if (n > 6) n = 6;
    for (int i = 0; i < n; i++) c[i] = a->data[i];
    if (g_unique_keep_players && a && a->data && a->num > 1 && a->num < 4096) {
        int w = 0, np = 0;
        for (int i = 0; i < a->num; i++) {
            uintptr_t o = a->data[i];
            if (is_player_char(o)) np++; else a->data[w++] = o;
        }
        if (np) {
            a->num = w;
            static volatile LONG ul;
            if (InterlockedIncrement(&ul) <= 30)
                logf_("unique characters: %d player character(s) left out of the game's duplicate pass (it keeps one and destroys the rest), %d other(s) go on", np, w);
        }
    }
    g_orig_unique(self, a);
    if (!g_rec) return;
    char line[260]; size_t at = 0; line[0] = 0;
    for (int i = 0; i < n && at + 44 < sizeof line; i++)
        at += (size_t)snprintf(line + at, sizeof line - at, " 0x%llX role %d gone %d", (unsigned long long)c[i],
                               readable(c[i] + 0x118, 1) ? *(uint8_t *)(c[i] + 0x118) : -1, rec_killed(c[i]));
    logf_("rec unique: %d of one character:%s", n, line);
}
static rec_r4 g_orig_exclude, g_orig_relc, g_orig_relb;
static uint64_t detour_exclude(uint64_t self, uint64_t b, uint64_t c, uint64_t d) {
    uintptr_t a = (uintptr_t)self;
    int n0 = readable(a + 0x3B0, 4) ? *(int *)(a + 0x3A8) : -1;
    uint64_t r = g_orig_exclude(self, b, c, d);
    if (g_rec) logf_("rec exclude: loader 0x%llX, list %d before, %d after, tries %d", (unsigned long long)a, n0, readable(a + 0x3B0, 4) ? *(int *)(a + 0x3A8) : -1,
                     readable(a + 0x3B0, 4) ? *(int *)(a + 0x3B0) : -1);
    return r;
}
static void rec_release_log(const char *kind, uintptr_t a) {
    char bt[300];
    if (!g_rec || a < 0x10000 || !readable(a + 0xB80, 8) || *(uint8_t *)(a + 0xB84) != 1 || !REC_CAP(3, 120)) return;
    rec_bt(bt, sizeof bt);
    logf_("rec release %s 0x%llX (b83 %u b84 %u b85 %u, count %d, b84 holders %d) backtrace:%s", kind, (unsigned long long)a, *(uint8_t *)(a + 0xB83),
          *(uint8_t *)(a + 0xB84), *(uint8_t *)(a + 0xB85), *(volatile int *)0x14413C404ULL, *(volatile int *)0x14413C40CULL, bt);
}
static uint64_t detour_relc(uint64_t o, uint64_t b, uint64_t c, uint64_t d) {
    rec_release_log("C", (uintptr_t)o);
    return g_orig_relc(o, b, c, d);
}
static uint64_t detour_relb(uint64_t o, uint64_t b, uint64_t c, uint64_t d) {
    rec_release_log("B", (uintptr_t)o);
    return g_orig_relb(o, b, c, d);
}
typedef void (*rec_flag_fn)(void *world, uint64_t *fstr, char v);
static rec_flag_fn g_orig_setflag;
static volatile LONG g_sim_guests;   // test copies only ("simguest <n> [<his character>]"): simulated guests in this session
static volatile uintptr_t g_sim_char;
static void detour_setflag(void *world, uint64_t *fstr, char v) {
    if (REC_CAP(5, 600) && fstr && fstr[0] && readable(fstr[0], 2)) {
        char s[90]; int n = *(int *)(fstr + 1), i = 0;
        const uint16_t *w = (const uint16_t *)(uintptr_t)fstr[0];
        if (n > 88) n = 88;
        for (; i < n && w[i]; i++) s[i] = w[i] < 127 ? (char)w[i] : '?';
        s[i] = 0;
        logf_("rec flag %s -> %d (client flag %d)", s, (int)v, rec_client_flag());
    }
    g_orig_setflag(world, fstr, v);
}
static void rec_census(void) {
    static char rb[8192];
    logf_("rec raw census: client flag %d, count %d, b85 holders %d, b84 holders %d, block %s", rec_client_flag(), *(volatile int *)0x14413C404ULL,
          *(volatile int *)0x14413C408ULL, *(volatile int *)0x14413C40CULL, *(volatile uint64_t *)0x14413C410ULL == ~0ULL ? "forever" : "frame");
    if (!read_small_file("CoopNative.recset", rb, sizeof rb)) return;
    char *q = rb;
    while (*q) {
        char *end; unsigned long long v = strtoull(q, &end, 16);
        if (end == q) break;
        uintptr_t a = (uintptr_t)v;
        if (a > 0x10000 && readable(a + 0x8C, 4) && readable(a + 0x118, 2) && readable(a + 0xB80, 8) && readable(a + 0xBD8, 4) && readable(a + 0xC10, 4) && readable(a + 0x35, 3))
            logf_("rec raw 0x%llX vt %llX net %02X %02X %02X role %u/%u dormancy %u | kind %u reports %d ba0 %u | b81-85 %u%u%u%u%u | value %u waiting %u started %u | c10-12 %u%u%u | tick %u%u | gone %d", v, *(unsigned long long *)a,
                  *(uint8_t *)(a + 0x8C), *(uint8_t *)(a + 0x8D), *(uint8_t *)(a + 0x8E), *(uint8_t *)(a + 0x118), *(uint8_t *)(a + 0x8F), *(uint8_t *)(a + 0x119),
                  *(uint8_t *)(a + 0xB80), *(int *)(a + 0xB9C), *(uint8_t *)(a + 0xBA0),
                  *(uint8_t *)(a + 0xB81), *(uint8_t *)(a + 0xB82), *(uint8_t *)(a + 0xB83), *(uint8_t *)(a + 0xB84), *(uint8_t *)(a + 0xB85),
                  *(uint8_t *)(a + 0xBD8), *(uint8_t *)(a + 0xBD9), *(uint8_t *)(a + 0xBDA), *(uint8_t *)(a + 0xC10), *(uint8_t *)(a + 0xC11), *(uint8_t *)(a + 0xC12),
                  *(uint8_t *)(a + 0x35), *(uint8_t *)(a + 0x37), rec_killed(a));
        q = end; while (*q == ' ') q++;
    }
}
static DWORD WINAPI rec_thread(LPVOID unused) {
    (void)unused;
    int p4 = -99, p8 = -99, pc = -99, pb = -1;
    for (;;) {
        Sleep(50);
        if (!g_rec || GetTickCount64() > g_rec_until) continue;
        int c4 = *(volatile int *)0x14413C404ULL, c8 = *(volatile int *)0x14413C408ULL, cc = *(volatile int *)0x14413C40CULL;
        int fb = *(volatile uint64_t *)0x14413C410ULL == ~0ULL;
        if (c4 == p4 && c8 == p8 && cc == pc && fb == pb) continue;
        p4 = c4; p8 = c8; pc = cc; pb = fb;
        if (REC_CAP(6, 500)) logf_("rec lock: count %d, b85 holders %d, b84 holders %d, block %s", c4, c8, cc, fb ? "forever" : "frame");
    }
}

// NPC layouts (2026-11-06): each area's ScenarioProgressLoader (Base01: SelectMap) picks its NPC layout with RandomChoice, so the two PCs loaded
// different layouts, hence "the same NPCs in different places" and NPCs that are not on the host's screen. Hiding them afterwards was the wrong
// end: with the same story flags and the same pick both games load the same level by themselves. Inner function of the exec thunk (only caller
// 0x148FBF33F): (loader, FName *out, TArray<FChoiceContainer> *), element 0x10 bytes: FName, float Weight. The first entry with a weight wins.
// Off with layout_fixed=0.
#define ADDR_LAYOUT_CHOICE 0x14090C3C0ULL
typedef struct { uint8_t *data; int num; int max; } choice_array;
typedef uint64_t *(*layout_fn)(void *self, uint64_t *out, choice_array *a);
static layout_fn g_orig_layout_choice;
static volatile LONG g_layout_random, g_layout_logs;
static uint64_t *detour_layout_choice(void *self, uint64_t *out, choice_array *a) {
    // read everything BEFORE the call: the array is a by-value argument, the callee frees it (11-06 13:46: reading it afterwards gave a garbage
    // name, and ToString on that name in the "rec stream" hook crashed the host at Home Base)
    int pick = -1, num = 0;
    uint64_t want = 0;
    if (!g_layout_random && a && a->data && a->num > 0) {
        num = a->num;
        pick = 0;
        for (int i = 0; i < a->num; i++) if (*(float *)(a->data + i * 0x10 + 8) > 0.0f) { pick = i; break; }
        want = *(uint64_t *)(a->data + pick * 0x10);
    }
    uint64_t *r = g_orig_layout_choice(self, out, a);
    if (pick < 0 || !r) return r;
    uint64_t rolled = *r;
    *r = want;
    if (InterlockedIncrement(&g_layout_logs) <= 40)
        logf_("layout: %d choices, rolled name %u, fixed to entry %d name %u", num, (unsigned)rolled, pick, (unsigned)want);
    return r;
}

// Post-boss outro (session 10): the "large-poly prepared" check 0x14705DE20 (polled by ScenarioActor:WaitForPreparePolyFinished)
// needs the manager's +0x20C (own models ready) and, when IsOnlineMultiplay is true, also +0x20D, which the guest's game never
// sets; the host hung there until the guest left. With keep_outro=1 that one call is answered "not multiplayer".
#define OUTRO_POLY_CALLER 0x14705DE3FULL
// Second stage (same day): after the cutscene, WaitForLargePolyFinished's sync check (function around 0x147061370) returns true when
// not in multiplayer, else the manager's +0x20E (the partner finished the cutscene; also what skipping waits for). Same treatment.
#define OUTRO_POLY_END_CALLER 0x1470613D3ULL
// A scan of the exe (every CALL to IsOnlineMultiplay followed by a byte compare in +0x200..+0x23F) finds exactly four such
// checks in this manager: 0x14705DE3F (+0x20C/+0x20D prepared), 0x1470613D3 (+0x20E), 0x147050AB8 (+0x20F/+0x210, the cutscene's
// own finished check, where test 3 hung) and 0x14705DD11 (+0x211/+0x212). All four get the same answer.
#define OUTRO_POLY_FIN_CALLER 0x147050AB8ULL
#define OUTRO_POLY_X_CALLER 0x14705DD11ULL
static volatile ULONGLONG g_last_poly_log;
static uint8_t detour_multiplay(void *ctx) {
    uint8_t r = g_orig_multiplay(ctx);
    uintptr_t caller = (uintptr_t)__builtin_return_address(0);
    note_rest_caller(0, caller, r);
    if (r && caller == 0x146D36F21ULL && g_field_stream) {
        LONG fn = InterlockedIncrement(&g_field_stream_n);
        if (fn == 1 || fn % 600 == 0) logf_("fieldstream: zone streaming runs in co-op (IsOnlineMultiplay from 0x146D36F21 answered false, %ld times)", fn);
        return 0;
    }
    // Character setup 0x145DA0600 (recording 11-06): online, the host keeps a character in setup until every guest has reported it (+0xB9C >= players - 1,
    // retried every tick; solo it just finishes). The Home Base NPCs (22: layout + ForFastLoad) are not relevant to a guest who is still far away, so
    // no report came, the appear lock stayed shut and the host's own arrival hung with it, until the session ended: IsOnlineMultiplay false, all finished
    // within 2 ms. Story NPCs take the solo way during a Home Base trip, on each PC. Their visibility comes from the layout there, both PCs have the same one.
    // (11-27 22:34) the story's own trip to Home Base (after the blood code scene; with guest_restore the game's move) never set g_hb_at:
    // on his PC 21 Home Base characters stayed in setup (+0xB84 holders 21), his new character never started (movement None, no view),
    // and opening the window later freed none (they do not ask again). CoopProbe now says "hbnpc" when the host's game tells his to
    // load Home Base levels, before they are created.
    // (11-27 22:45 round 8) on his PC the 18 Home Base NPCs took that way and 20 characters still stayed in setup: the Home Base seat
    // cameras (BP_Sitting*_Camera, AppCharacters; kit 173 had them take the solo setup, undone with the seat camera handover in kit 174),
    // plus the sandbag and two side-quest characters. On a guest, within the "hbnpc" window, every character but a player character
    // takes it (player characters keep the game's reports: the host's copy of his character waits for his PC's).
    // (11-27 23:04 round 10) not for copies of the host's characters (Role 1 here): the 20 seat cameras took it on his PC, stayed counted
    // anyway (a copy finishes with the host's side) and sent no report, so the host's 20 waited too and both PCs hung before the
    // cutscene. Only characters that exist on his PC alone (Role 3 here) take it; the Home Base lock itself is reset by v6 (below).
    // (2027-01-01, test_commands=1 only) a simulated second guest has no PC to report a character: his report is added once the one real
    // guest's own is in (reports exactly 1), so the wait for the real one stays as it is.
    // His own character takes the solo setup: no PC of his sends its starting data, so the real guest's game never reports it.
    if (r && g_sim_guests && caller == 0x145DA0630ULL && ctx && (uintptr_t)ctx == g_sim_char) {
        static volatile LONG simc;
        if (InterlockedIncrement(&simc) <= 60) logf_("sim guest: his own character 0x%llX takes the solo setup", (unsigned long long)(uintptr_t)ctx);
        return 0;
    }
    if (r && g_sim_guests && caller == 0x145DA0630ULL && ctx && readable((uintptr_t)ctx + 0xB9C, 4) && readable((uintptr_t)ctx, 0x120) &&
        *(uint8_t *)((uintptr_t)ctx + 0x118) == 3 && *(int *)((uintptr_t)ctx + 0xB9C) == 1) {
        static volatile LONG simn;
        *(int *)((uintptr_t)ctx + 0xB9C) = 1 + (int)g_sim_guests;
        if (InterlockedIncrement(&simn) <= 200) logf_("sim guest: his report for character 0x%llX added (the real guest's is in)", (unsigned long long)(uintptr_t)ctx);
    }
    if (r && caller == 0x145DA0630ULL && !g_host_pc && g_hb_npc_at && GetTickCount64() - g_hb_npc_at < 300000 && ctx && readable((uintptr_t)ctx, 0x120) &&
        *(uint8_t *)((uintptr_t)ctx + 0x118) == 3 &&
        g_player_vt && *(uintptr_t *)ctx != g_player_vt && *(uintptr_t *)ctx != 0x142CE5940ULL) {
        static volatile LONG hb_any;
        if (InterlockedIncrement(&hb_any) <= 60)
            logf_("hb: character 0x%llX (vtable 0x%llX) takes the solo setup on the guest (reports %d)", (unsigned long long)(uintptr_t)ctx,
                  (unsigned long long)*(uintptr_t *)ctx, readable((uintptr_t)ctx + 0xB9C, 4) ? *(int *)((uintptr_t)ctx + 0xB9C) : -1);
        return 0;
    }
    // (12-12, third 3-player session: everyone on the loading screen after the memory skip) the window opens for 5 min whenever
    // Home Base levels come, also at a guest's join; on the friend's PC the host's post-memory cutscene characters (copies, Role 1,
    // this vtable) were set up inside it: they took the solo setup, a copy sends no report then, and the host's 11 characters waited
    // for that report for good (reports 1 of 2; the other guest's PC, outside its window, did report). As for every other character
    // above, on a guest's PC only characters that exist there alone (Role 3) take it; the host's own are unchanged.
    if (r && caller == 0x145DA0630ULL && ((g_hb_at && GetTickCount64() - g_hb_at < 300000) || (g_hb_npc_at && GetTickCount64() - g_hb_npc_at < 300000)) &&
        ctx && readable((uintptr_t)ctx, 0x120) && *(uint64_t *)ctx == 0x142D8C268ULL &&
        (g_host_pc || *(uint8_t *)((uintptr_t)ctx + 0x118) == 3)) {
        static volatile LONG npc_solo;
        if (InterlockedIncrement(&npc_solo) <= 60)
            logf_("hb: NPC 0x%llX takes the solo setup (reports %d)", (unsigned long long)(uintptr_t)ctx, readable((uintptr_t)ctx + 0xB9C, 4) ? *(int *)((uintptr_t)ctx + 0xB9C) : -1);
        return 0;
    }
    // (11-27) the arrival notice ("{guestname} has rushed over to assist you" / "You have come to the aid of {hostname}", 0x146354200):
    // its IsOnlineMultiplay check guards only the notice (false -> the function returns). With quiet_arrival=1 it is shown at the join
    // only: not after 90 s in the session, nor within a minute of a guest restore
    if (r && caller == 0x146354205ULL && g_quiet_arrival) {
        ULONGLONG nq = GetTickCount64();
        // (11-27 21:41 owner: at the Home Base cutscene he got "You have come to the aid of" again) the session age was measured from
        // g_coop_at, which every "coop" line refreshes: never 90 s old. On his PC nothing else kept it quiet. Now from g_coop_since.
        // (12-09, owner: "'You have to come to the aid of...' still appears for the guest during cutscenes") the first 90 s of a
        // session still let it through, and a tp straight to the boss puts the boss cutscenes (each re-creates his character) inside
        // them. Now: shown once per session (the join), every later one skipped; reset when we play alone again ("coop 0").
        if (nq < g_quiet_until || g_arrival_shown) {
            static volatile LONG qn;
            if (InterlockedIncrement(&qn) <= 30) logf_("arrival notice skipped (quiet_arrival: not the join)");
            return 0;
        }
        InterlockedExchange(&g_arrival_shown, 1);
        logf_("arrival notice shown (quiet_arrival: the join, once per session)");
    }
    // (11-27 15:09 both PCs crashed at the memory skip: "NumInCharacterSetup > 0") v5 had set the setup counter to 0 while 3
    // characters were still in setup (host 15:08:48.7, guest 15:08:55.1); when they finished at the memory end the counter went below 0.
    // Why they hang: online, each character stays in setup until every other PC has reported it (above), and in the memory those reports
    // do not come. With memory_solo_setup=1 every character in the memory window (15 min from PlayMemoryResidue, on each PC) takes the
    // solo setup, as the Home Base NPCs do: it finishes at once and the game counts the counter down itself. v5 is off then.
    // (11-27 21:26 guest round 2) the window ran on after the memory: on his PC the 60 field characters reloaded after it took the solo
    // setup too, 30 stayed counted "in setup" (+0xB84 holders 29) and his Home Base never finished loading. It ends at the memory end now.
    if (r && caller == 0x145DA0630ULL && g_mem_solo && !g_mem_solo_over && g_memory_start_at && GetTickCount64() - g_memory_start_at < 900000 && ctx) {
        static volatile LONG mem_solo_n;
        LONG k = InterlockedIncrement(&mem_solo_n);
        if (k <= 60)
            logf_("memory: character 0x%llX takes the solo setup (reports %d, setup count %d, %ld so far)", (unsigned long long)(uintptr_t)ctx,
                  readable((uintptr_t)ctx + 0xB9C, 4) ? *(int *)((uintptr_t)ctx + 0xB9C) : -1, *(volatile int *)0x14413C404ULL, k);
        return 0;
    }
    // option A (session 10): the outro keeps the game's own sync (outro_partner_override=0); from the memory start on (15 min:
    // memory, its scenes, the cutscene out of it) the checks are answered again, so neither game waits for the other's copy
    int memwin = g_memory_start_at && GetTickCount64() - g_memory_start_at < 900000;
    // 2026-11-05: the trace showed both games send their ready reports in the memory and the final cutscene too; the 5 s gap between
    // the PCs came from the answer below (the guest did not wait for the host's load). The scene start now gets the game's real answer,
    // so each game waits for the other, for at most 10 s; then the old answer takes over, so a missing report cannot hang a scene.
    if (r && g_keep_outro && g_scene_wait && memwin && caller == OUTRO_POLY_CALLER) {
        static ULONGLONG start, lastp; static int gaveup;
        ULONGLONG now = GetTickCount64();
        static int ext;
        if (now - lastp > 3000) { start = now; gaveup = 0; ext = 0; logf_("scene start: waiting for the other player (game's own sync, 10 s at most)"); }
        lastp = now;
        if (now - start < 10000) return r;
        ULONGLONG ob = g_other_busy_at;
        if (ob && now - ob < 4000 && now - start < 120000) {
            if (!ext) {
                ext = 1;
                logf_("scene start: the other player is still in the blood-code scene -> waiting on (up to 2 minutes, while his reports come)");
                char wp[MAX_PATH + 32]; snprintf(wp, sizeof wp, "%sCoopNative.waiting", g_dir);
                FILE *wf = fopen(wp, "w"); if (wf) { fprintf(wf, "1 %llu\n", (unsigned long long)now); fclose(wf); }
            }
            return r;
        }
        if (!gaveup) { gaveup = 1; logf_("scene start: %s -> not waiting any longer", ext ? "the other player's reports stopped (or 2 minutes passed)" : "no report after 10 s"); }
    }
    if (r && g_keep_outro && (g_partner_override || memwin) && (caller == OUTRO_POLY_CALLER || caller == OUTRO_POLY_END_CALLER || caller == OUTRO_POLY_FIN_CALLER ||
                              caller == OUTRO_POLY_X_CALLER)) {
        ULONGLONG now = GetTickCount64();
        if (now - g_last_poly_log > 2000) { g_last_poly_log = now; logf_("outro: large-poly check at 0x%llX answered \"not multiplayer\" (keep_outro)", (unsigned long long)caller); }
        return 0;
    }
    // item 10 (2026-10-30 21:13): pressing "Restore Vestige" with a guest showed "unavailable in multiplayer"; the only new
    // IsOnlineMultiplay caller at that moment was 0x14713D46D. With vestige_keep it is answered "not multiplayer"
    // 21:22: the next one (0x147143D7B, 0.9 s later) blocked the screen from opening; both sit in the restoration code, so the whole
    // stretch 0x14713D000..0x147145000 is answered (each new caller logged once)
    // 2026-11-25 playthrough: the same two callers ran when the guest talked to Louis ("Stranger"), and this answer let his talk take
    // the solo way: he said yes to Louis joining as a follower, the host's world made Louis a follower and the guest's screen stayed
    // black. The callers are shared talk/menu code, not restoration-only, so they are answered only while a restoration is on (the
    // companion menu's "Restore vestiges" was allowed in the last 15 s, or the restoration screen is open); every other talk gets the
    // game's own co-op answer.
    // (12-09, owner: "restore vestige is still greyed out and i cant press it", also at the companion before the Ridge boss) the
    // rule below needed "Restore vestiges" to have been chosen, but that option is greyed out exactly by these checks: the game's
    // option menu (setup 0x14713D390, choice 0x147143D60) asks IsOnlineMultiplay(<the menu's owner>) and greys every option the
    // menu data marks "not in multiplayer" - so it could never be chosen (deadlock since 11-25). The owner object is the menu scene
    // itself: for the companions' restoration menus (Io, Leda, Cyllene, Thebe, Themisto, relics: the class names CoopProbe registers)
    // the host gets "not multiplayer" here, so the option is offered and the memory vote starts on choosing it. Louis's follower offer
    // (his own talk scene, the 11-25 reason) and every other menu keep the game's answer; a guest only with guest_vestige=1.
    if (r && g_vestige_keep && caller >= 0x14713D000ULL && caller < 0x147145000ULL && ctx && readable((uintptr_t)ctx + 0x10, 8) &&
        (g_coop_host || g_guest_vestige || g_guest_mem)) {
        uintptr_t mcls = *(uintptr_t *)((uintptr_t)ctx + 0x10);
        LONG nn = g_vest_menu_names_n; if (nn > VEST_MENU_N) nn = VEST_MENU_N;
        int menu = 0;
        for (LONG i = 0; i < nn && !menu; i++) if (class_name_is(mcls, g_vest_menu_names[i])) menu = 1;
        if (menu) {
            static ULONGLONG lastm;
            if (GetTickCount64() - lastm > 5000) { lastm = GetTickCount64(); logf_("vestige: a companion's restoration menu asked at 0x%llX -> \"not multiplayer\" (its options are offered)", (unsigned long long)caller); }
            return 0;
        }
    }
    if (r && g_vestige_keep && caller >= 0x14713D000ULL && caller < 0x147145000ULL &&
        !((g_vest_menu_at && GetTickCount64() - g_vest_menu_at < 15000) || restui_fresh())) {
        static ULONGLONG lastskip;
        if (GetTickCount64() - lastskip > 5000) { lastskip = GetTickCount64(); logf_("vestige: check at 0x%llX outside a restoration -> the game's own answer (multiplayer)", (unsigned long long)caller); }
        return r;
    }
    if (r && g_vestige_keep && caller >= 0x14713D000ULL && caller < 0x147145000ULL) {
        static uintptr_t seen_v[16];
        int known = 0;
        for (int i = 0; i < 16 && seen_v[i]; i++) if (seen_v[i] == caller) known = 1;
        if (!known) { for (int i = 0; i < 16; i++) if (!seen_v[i]) { seen_v[i] = caller; break; }
            logf_("vestige: check at 0x%llX answered \"not multiplayer\" (vestige_keep)", (unsigned long long)caller); }
        return 0;
    }
    if (r && from_warp(caller)) return 0;
    if (r && g_rest_in_coop) {
        if (from_mistle_prompt(caller)) { InterlockedIncrement(&g_rest_overrides); return 0; }
        if (caller == 0x1466075B5ULL && in_rest_window()) {
            static ULONGLONG bt3;
            if (bt3 != g_rest_started) {
                bt3 = g_rest_started;
                void *frames[24];
                USHORT n = RtlCaptureStackBackTrace(1, 24, frames, NULL);
                char bt[24 * 20] = "";
                for (USHORT i = 0; i < n; i++) { char one[20]; snprintf(one, sizeof one, " %llX", (unsigned long long)(uintptr_t)frames[i]); strcat_s(bt, sizeof bt, one); }
                logf_("rest probe: multiplayer check 0x1466075B5 %llu ms after the rest start%s, backtrace:%s",
                      (unsigned long long)(GetTickCount64() - g_rest_started), g_rest_try ? " (rest_try: answered \"not multiplayer\" for 3 s)" : "", bt);
            }
            if (g_rest_try && GetTickCount64() - g_rest_started < 3000) { InterlockedIncrement(&g_reset_overrides); return 0; }
        }
        if (g_reset_overrides_on && (caller == REST_RESET_CALLER1 || caller == REST_RESET_CALLER2) && ((g_reset_always && caller == REST_RESET_CALLER2) || in_rest_window())) {
            // item 6b (2026-10-30): the guest's rest should reset the enemies too; log the call chain of the reset (once per caller
            // and rest) to find an entry point the host can run on the guest's request
            static ULONGLONG bt_logged[2];
            int k = caller == REST_RESET_CALLER2;
            if (bt_logged[k] != g_rest_started) {
                bt_logged[k] = g_rest_started;
                void *frames[24];
                USHORT n = RtlCaptureStackBackTrace(1, 24, frames, NULL);
                char bt[24 * 20] = "";
                for (USHORT i = 0; i < n; i++) { char one[20]; snprintf(one, sizeof one, " %llX", (unsigned long long)(uintptr_t)frames[i]); strcat_s(bt, sizeof bt, one); }
                logf_("enemy reset: caller 0x%llX (ctx 0x%llX) backtrace:%s", (unsigned long long)caller, (unsigned long long)(uintptr_t)ctx, bt);
            }
            InterlockedIncrement(&g_reset_overrides); return 0;
        }
        note_caller(0, caller);
    }
    return r;
}

// Two more co-op checks in the same prompt (2-PC test 2026-10-26: overriding IsOnlineMultiplay alone was not enough):
// 0x140828970 (body 0x146E7AEF0) returns true when a counter difference on some game object is > 1 or another count > 0
// (reads like "more than one player"); the prompt calls it at the end, and through 0x140828AC0 (body 0x146E7B3C0:
// "0x140828970() && !0x1408285D0(x)") at the start. Both answer false only for calls from the Mistle prompt.
#define ADDR_MULTI_PLAYERS_BODY 0x146E7AEF0ULL
#define ADDR_PROMPT_BLOCK1_BODY 0x146E7B3C0ULL
typedef uint8_t (*check_fn)(void *a);
static check_fn g_orig_multi_players, g_orig_prompt_block1;

// (12-12, second 3-player session: guests still could not pick up items; the button probe: our own item copy, visible and active,
// answered IsActionButtonActive false) the field triggers' button checks (base 0x146AD6150, items 0x146AD6990) refuse while
// "more than one player" (this function) && !host (session +0x1C1). Its first test is session +0x100 - +0x12C > 1, which a guest's
// PC meets only with two or more other players; with one (every two-player round) it falls to +0x1B8 > 0 and answers no, and the
// guest uses items, ladders and the rest. On a guest's PC with more players the answer is the one the same PC gives with one other
// player (party_guest_check=0 switches it off); the host (+0x1C1 set) is never changed. Values logged when they change.
#define ADDR_GET_SESSION_MGR 0x140823720ULL
static volatile LONG g_party_guest_check = 1;
// (12-12 04:28 crash, v0.414/0.415: the owner's copy as host crashed the moment the guest instance got in, AV in the getter
// 0x146E73760 reading -1) the getter takes the world-context object the check itself was called with (rcx, passed on untouched by
// the check's body) - called without it, it read a random register. Now with the check's own argument, and only on a guest's PC.
static int ac_is_obj(uintptr_t p);
static uint8_t party_guest_cap(uint8_t r, void *wctx) {
    if (!r || !g_party_guest_check || !wctx || g_host_pc) return r;
    if (!ac_is_obj((uintptr_t)wctx)) return r;
    uintptr_t sm = ((uintptr_t (*)(void *))ADDR_GET_SESSION_MGR)(wctx);
    if (!sm || !readable(sm + 0x100, 0xC8)) return r;
    int a = *(int *)(sm + 0x100), b = *(int *)(sm + 0x12C), c = *(int *)(sm + 0x1B8);
    uint8_t host = *(uint8_t *)(sm + 0x1C1);
    if (host) return r;
    uint8_t out = a - b < 2 ? r : (uint8_t)(c > 0);
    static int la = -99, lb = -99, lc = -99;
    static volatile LONG n;
    if ((a != la || b != lb || c != lc) && InterlockedIncrement(&n) <= 30) {
        la = a; lb = b; lc = c;
        logf_("party: \"more than one player?\" on a guest's PC: session counts %d - %d, other %d -> the game says yes, %s", a, b, c,
              a - b < 2 ? "left as it is (not the count of players)" : out ? "kept (as with one other player)" : "no (as with one other player)");
    }
    return out;
}
static uint8_t detour_multi_players(void *a) {
    uint8_t r = party_guest_cap(g_orig_multi_players(a), a);
    uintptr_t caller = (uintptr_t)__builtin_return_address(0);
    note_rest_caller(1, caller, r);
    if (r && from_warp(caller)) return 0;
    if (r && g_rest_in_coop) {
        if (from_mistle_prompt(caller)) { InterlockedIncrement(&g_rest_overrides); return 0; }
        note_caller(1, caller);
    }
    return r;
}

// (12-09 14:33, owner: "he still cant talk to npcs afterwards") an NPC's talk prompt (0x14705BF60, reached through the function table)
// first asks this check (0x140828AC0: "more than one player" && !session flag +0x1C1) and cancels the talk when it answers yes; in the
// 13:36 run it said no and his talks worked, in the 14:22 / 14:29 runs (both with the held Louis point) yes at every press. Which
// conversations he may have is the story gate's job, so with guest_talk_prompt=1 his NPC prompts get "no" here, as his Mistle does.
#define TALK_PROMPT_BEGIN 0x14705BF60ULL
#define TALK_PROMPT_END   0x14705BF92ULL
// (12-26, Levarh's report eight8pac/codevein-coop#6 on v0.405, two PCs: the guest's item orbs - his own copies and enemy drops - and the
// host's kicked-down sliding ladder had greyed prompts; his CoopNative logged this check returning yes from 0x146AD615E, 0x146AD66F5)
// the field triggers' own button checks begin with "a guest of a multiplayer session?" (this function: MultiPlayersCheck && !host)
// and refuse when it says yes; with one guest it says no most of the time (our earlier rounds), not always. For the item checks
// (FieldTriggerItemBase 0x146AD6990, the drop-aware one 0x146AD66E0) and the sliding ladder's (0x146B55E70), and the base check
// for ladders, a guest's PC gets "no": items and drops on his PC are his game's own (authority there), and the ladder is climbed by
// the game's own path. guest_buttons=0 switches it off.
static volatile LONG g_guest_buttons = 1;
static void ac_name(uintptr_t p, char *out, size_t n);
static int btn_check_caller(uintptr_t caller, void *a) {
    if (caller == 0x146AD69A5ULL || caller == 0x146AD69B1ULL || caller == 0x146AD66F5ULL || caller == 0x146AD6716ULL || caller == 0x146B55E85ULL) return 1;
    if (caller == 0x146AD615EULL && a && ac_is_obj((uintptr_t)a) && readable((uintptr_t)a + 0x10, 8)) {
        char cn[64]; mz_name(*(uintptr_t *)((uintptr_t)a + 0x10), cn, sizeof cn);
        return strstr(cn, "Ladder") != NULL;
    }
    return 0;
}
static uint8_t detour_prompt_block1(void *a) {
    uint8_t r = g_orig_prompt_block1(a);
    uintptr_t caller = (uintptr_t)__builtin_return_address(0);
    if (r && g_guest_buttons && btn_check_caller(caller, a)) {
        static volatile LONG bn;
        if (InterlockedIncrement(&bn) <= 20) {
            char nm[96] = "?"; if (a && ac_is_obj((uintptr_t)a)) ac_name((uintptr_t)a, nm, sizeof nm);
            logf_("guest buttons: %s's button check (0x%llX) asked \"a guest in multiplayer?\" -> \"no\" for us (items, drops, ladders)", nm, (unsigned long long)caller);
        }
        return 0;
    }
    if (r && from_warp(caller)) return 0;
    if (r && g_guest_talk_prompt && caller >= TALK_PROMPT_BEGIN && caller < TALK_PROMPT_END) {
        static volatile LONG tn;
        if (InterlockedIncrement(&tn) <= 20) logf_("talk prompt: an NPC's talk prompt asked \"more than one player?\" -> \"no\" for us (guest_talk_prompt)");
        return 0;
    }
    if (r && g_rest_in_coop) {
        if (from_mistle_prompt(caller)) { InterlockedIncrement(&g_rest_overrides); return 0; }
        note_caller(2, caller);
    }
    return r;
}

// Home Base seats and jukeboxes for guests (2026-11-06, guest_seats=1 in the ini; none of this is hooked without it). What stopped him (kit 159 and the game's code):
//  1. AFieldTriggerBase / AFieldTriggerItemBase IsActionButtonActive (vtable +0x660) end in "is this the server": his prompt never turns on. CoopProbe lists the
//     seat and jukebox triggers in CoopNative.seats ("btn"), only those answer yes. Mistles, NPCs, chests have their own versions and stay as they are.
//  2. A seat gives the view to its camera with PlayerController:Possess, which does nothing without authority. On a guest, for a seat camera and for the way back,
//     the Possess exec thunk calls ClientRestart_Implementation (vtable +0x8B8) instead: what his PC does when the host hands him a pawn, so input, the seat camera
//     and the head run as on the host. The host's controller keeps his real character.
//  3. ClientRestart acknowledges the pawn to the server, and a pawn that is not the server's would make the host hand him back at once: the host drops an
//     acknowledge of a seat camera (or of none) in Home Base.
//  4. The seat's Blueprints use GetAllActorsOfClass(BP_Player_C)[0] as "the player". With two players that may be the other one, on the host too, where standing up
//     would Possess the guest's character. GetAllActorsOfClass puts our own character first while CoopNative.seats names it ("me").
#define ADDR_BTN_BASE            0x1406E7670ULL
#define ADDR_BTN_ITEM            0x1406E7860ULL
#define ADDR_EXEC_POSSESS        0x142314E40ULL
#define ADDR_EXEC_ACK_POSSESSION 0x1423D27D0ULL
#define ADDR_GET_ALL_ACTORS      0x141DF1430ULL
#define ADDR_FRAME_STEP          0x140EA1500ULL   // FFrame::Step(frame, object, result)
#define VT_POSSESS        0x670
#define VT_CLIENT_RESTART 0x8B8
typedef char (*btn_fn)(void *self, void *inputter);
typedef void (*pawn_fn)(void *pc, void *pawn);
typedef void (*frame_step_fn)(void *frame, void *object, void *result);
typedef void (*get_all_fn)(void *ctx, void *cls, rec_ptrs *out);
static volatile LONG g_seats_on, g_seat_logs, g_seat_ncam, g_seat_nbtn;
static volatile uintptr_t g_seat_me, g_seat_cam;
static uintptr_t g_seat_cams[64], g_seat_btns[64];
static btn_fn g_orig_btn_base, g_orig_btn_item;
static exec_fn g_orig_exec_possess, g_orig_exec_ack;
static get_all_fn g_orig_get_all;
static int seat_in(const uintptr_t *list, LONG n, uintptr_t a) {
    for (LONG i = 0; i < n && i < 64; i++) if (list[i] == a) return 1;
    return 0;
}
static int seat_log(void) { return InterlockedIncrement(&g_seat_logs) <= 40; }
// (11-29 10:30) the 40 lines were used up by "button ... turned on" within seconds at Home Base, so the guest's sit attempt left no
// line: the steps that matter (possess for sitting down / standing up, acknowledges) have their own budget
static volatile LONG g_seat_logs2;
static int seat_log2(void) { return InterlockedIncrement(&g_seat_logs2) <= 200; }
static void btn_dyn_check(void);
static void seats_read(void) {
    static char sb[8192];
    if (!read_small_file("CoopNative.seats", sb, sizeof sb)) return;
    uintptr_t me = 0;
    LONG nc = 0, nb = 0;
    g_seat_ncam = 0; g_seat_nbtn = 0;
    char *line = sb;
    while (line && *line) {
        char *next = strchr(line, '\n');
        if (next) *next++ = 0;
        int kind = strncmp(line, "me ", 3) == 0 ? 0 : strncmp(line, "cam ", 4) == 0 ? 1 : strncmp(line, "btn ", 4) == 0 ? 2 : -1;
        char *q = strchr(line, ' ');
        while (kind >= 0 && q && *q) {
            char *end; unsigned long long v = strtoull(q, &end, 16);
            if (end == q) break;
            if (kind == 0) me = (uintptr_t)v;
            else if (kind == 1 && nc < 64) g_seat_cams[nc++] = (uintptr_t)v;
            else if (kind == 2 && nb < 64) g_seat_btns[nb++] = (uintptr_t)v;
            q = end;
        }
        line = next;
    }
    g_seat_me = me; g_seat_ncam = nc; g_seat_nbtn = nb;
    if (!me) g_seat_cam = 0;
    if (nb > 0) btn_dyn_check();
    logf_("seats: our character 0x%llX, %ld seat cameras, %ld triggers open for us", (unsigned long long)me, nc, nb);
}
// Taken seats (owner 11-07: "i'm able to sit on the same chair as him while he is already sitting on it"): CoopProbe names the seat trigger the other player
// sits on ("taken <trigger> ..."); its button check answers no on this PC (greyed out, as his seats were before kit 169) until he is up again.
static volatile uintptr_t g_seat_taken[4];
static volatile uintptr_t g_chest_btns[16];
static volatile LONG g_chest_nbtn;
static int chest_listed(uintptr_t self) {
    for (LONG i = 0; i < g_chest_nbtn && i < 16; i++) if (g_chest_btns[i] == self) return 1;
    return 0;
}
// Doors and Mistles for the guest (2026-11-26; owner 11-25: "guest should be able to open the doors. the prompt to open was greyed
// out for me"; "the guest should be able to activate mistles"). CoopProbe lists the closed doors and the Mistles that are not open
// near the guest ("trigbtn <hex> ...", up to 16); their button check (vtable +0x660, hooked at run time per class, up to 4 different
// checks) answers yes for them, as for chests. Only a "no" is turned into a yes: whatever else the game checks first (the side of a
// one-way door, a key item) still decides in the door's own input.
static volatile uintptr_t g_trig_btns[16];
static volatile LONG g_trig_nbtn;
static int trig_listed(uintptr_t self) {
    for (LONG i = 0; i < g_trig_nbtn && i < 16; i++) if (g_trig_btns[i] == self) return 1;
    return 0;
}
static char chest_answer(char r, void *self) {
    if (!r && chest_listed((uintptr_t)self)) {
        static uintptr_t last;
        if (last != (uintptr_t)self) { last = (uintptr_t)self; logf_("chest: button of 0x%llX turned on for the guest", (unsigned long long)(uintptr_t)self); }
        return 1;
    }
    if (!r && trig_listed((uintptr_t)self)) {
        static uintptr_t lastt;
        if (lastt != (uintptr_t)self) { lastt = (uintptr_t)self; logf_("trigger: button of 0x%llX (door / Mistle) turned on for the guest", (unsigned long long)(uintptr_t)self); }
        return 1;
    }
    return r;
}
// Field items for the guest (2026-11-24, owner: "he sees the prompt now, but can't use it"): the item's button check (ADDR_BTN_ITEM) ends
// in "is this the server" like the seats and chests. CoopProbe lists the items near him that his own save has not picked up ("itembtn
// <hex> ..."); for those the check answers yes.
static volatile uintptr_t g_item_btns[16];
static volatile LONG g_item_nbtn;
static char item_answer(char r, void *self) {
    if (r) return r;
    for (LONG i = 0; i < g_item_nbtn && i < 16; i++) if (g_item_btns[i] == (uintptr_t)self) {
        static uintptr_t last;
        if (last != (uintptr_t)self) { last = (uintptr_t)self; logf_("item: button of 0x%llX turned on for the guest", (unsigned long long)(uintptr_t)self); }
        return 1;
    }
    return r;
}
static void itembtn_cmd(const char *args) {
    uintptr_t v[16];
    int n = 0;
    const char *q = args;
    while (n < 16 && q && *q) {
        char *end; unsigned long long x = strtoull(q, &end, 16);
        if (end == q) break;
        if (x) v[n++] = (uintptr_t)x;
        q = end;
    }
    for (int i = 0; i < n; i++) g_item_btns[i] = v[i];
    g_item_nbtn = n;
    static int logged;
    if (logged < 30) { logged++; logf_("item: %d field item(s) near the guest open for him%s", n, n ? "" : " (none)"); }
}
static char btn_answer(char r, void *self) {
    r = chest_answer(r, self);
    r = item_answer(r, self);
    for (int i = 0; i < 4; i++) if (g_seat_taken[i] && g_seat_taken[i] == (uintptr_t)self) {
        static uintptr_t lastt;
        if (lastt != (uintptr_t)self) { lastt = (uintptr_t)self; logf_("seats: 0x%llX is taken by the other player: its button is off here", (unsigned long long)(uintptr_t)self); }
        return 0;
    }
    if (!r && g_seats_on && seat_in(g_seat_btns, g_seat_nbtn, (uintptr_t)self)) {
        static uintptr_t last;
        if (last != (uintptr_t)self) {
            last = (uintptr_t)self;
            static uintptr_t logged[16]; static int nlogged;
            int seen = 0;
            for (int k = 0; k < nlogged; k++) if (logged[k] == (uintptr_t)self) seen = 1;
            if (!seen && nlogged < 16) { logged[nlogged++] = (uintptr_t)self; logf_("seats: button of 0x%llX turned on for the guest", (unsigned long long)(uintptr_t)self); }
        }
        return 1;
    }
    return r;
}
static char detour_btn_base(void *self, void *inputter) { return btn_answer(g_orig_btn_base(self, inputter), self); }
static char detour_btn_item(void *self, void *inputter) { return btn_answer(g_orig_btn_item(self, inputter), self); }
// 11-07 12:17: his seat prompt finally came, greyed out: the menu asks Trigger:IsActionButtonActive (exec thunk 0x140AD3E40 -> vtable +0x660 of the object), and
// neither hook above ever ran for a seat, so the seats' class answers through another function. The seats list gives the real objects: their vtable slot +0x660
// is read at run time and that function is hooked too (once, if it is neither of the two above).
static btn_fn g_orig_btn_dyn;
static volatile uintptr_t g_btn_dyn_at;
static char detour_btn_dyn(void *self, void *inputter) { return btn_answer(g_orig_btn_dyn(self, inputter), self); }
static void btn_dyn_one(uintptr_t a) {
    if (!a || !readable(a, 8)) return;
    uintptr_t vt = *(uintptr_t *)a;
    if (!vt || !readable(vt + 0x660, 8)) return;
    uintptr_t fn = *(uintptr_t *)(vt + 0x660);
    static uintptr_t seen[8]; static int nseen;
    int known = 0;
    for (int k = 0; k < nseen; k++) if (seen[k] == vt) known = 1;
    if (!known && nseen < 8) { seen[nseen++] = vt; logf_("seats: trigger 0x%llX: vtable 0x%llX, button check 0x%llX", (unsigned long long)a, (unsigned long long)vt, (unsigned long long)fn); }
    if (fn == ADDR_BTN_BASE || fn == ADDR_BTN_ITEM || fn == g_btn_dyn_at || g_btn_dyn_at) return;
    if (!readable(fn, 16) || *(uint8_t *)fn != 0xE9) { logf_("seats: button check 0x%llX not a jump stub, left alone", (unsigned long long)fn); return; }
    MH_STATUS c = MH_CreateHook((void *)fn, (void *)detour_btn_dyn, (void **)&g_orig_btn_dyn);
    MH_STATUS e = c == MH_OK ? MH_EnableHook((void *)fn) : c;
    g_btn_dyn_at = fn;
    logf_("seats: button check 0x%llX hooked for the seats -> %s / %s", (unsigned long long)fn, MH_StatusToString(c), MH_StatusToString(e));
}
static btn_fn g_orig_btn_chest;
static volatile uintptr_t g_btn_chest_at;
static char detour_btn_chest(void *self, void *inputter) { return chest_answer(g_orig_btn_chest(self, inputter), self); }
static void chestbtn_cmd(const char *args) {
    uintptr_t v[16];
    int n = 0;
    const char *q = args;
    while (n < 16 && q && *q) {
        char *end; unsigned long long x = strtoull(q, &end, 16);
        if (end == q) break;
        if (x) v[n++] = (uintptr_t)x;
        q = end;
    }
    for (int i = 0; i < n; i++) g_chest_btns[i] = v[i];
    g_chest_nbtn = n;
    static int logged;
    if (n && logged < 20) { logged++; logf_("chest: %d closed chest(s) near the guest open for him (0x%llX ...)", n, (unsigned long long)v[0]); }
    if (!n || g_btn_chest_at || !readable(v[0], 8)) return;
    uintptr_t vt = *(uintptr_t *)v[0];
    if (!vt || !readable(vt + 0x660, 8)) return;
    uintptr_t fn = *(uintptr_t *)(vt + 0x660);
    logf_("chest: chest 0x%llX: vtable 0x%llX, button check 0x%llX", (unsigned long long)v[0], (unsigned long long)vt, (unsigned long long)fn);
    if (fn == ADDR_BTN_BASE || fn == ADDR_BTN_ITEM || fn == g_btn_dyn_at) { g_btn_chest_at = fn; logf_("chest: that check is already hooked (seats) -> answered there"); return; }
    if (!readable(fn, 16)) return;
    MH_STATUS c = MH_CreateHook((void *)fn, (void *)detour_btn_chest, (void **)&g_orig_btn_chest);
    MH_STATUS e = c == MH_OK ? MH_EnableHook((void *)fn) : c;
    g_btn_chest_at = fn;
    logf_("chest: button check 0x%llX hooked for the guest's chests -> %s / %s", (unsigned long long)fn, MH_StatusToString(c), MH_StatusToString(e));
}
#define TRIG_SLOTS 4
static btn_fn g_orig_trig[TRIG_SLOTS];
static volatile uintptr_t g_trig_fn[TRIG_SLOTS];
static char detour_trig0(void *s, void *i) { return btn_answer(g_orig_trig[0](s, i), s); }
static char detour_trig1(void *s, void *i) { return btn_answer(g_orig_trig[1](s, i), s); }
static char detour_trig2(void *s, void *i) { return btn_answer(g_orig_trig[2](s, i), s); }
static char detour_trig3(void *s, void *i) { return btn_answer(g_orig_trig[3](s, i), s); }
static btn_fn const g_trig_detours[TRIG_SLOTS] = { detour_trig0, detour_trig1, detour_trig2, detour_trig3 };
// The press: a door's own input (vtable +0x618, ProcessInputButtonEvent: this, input type, inputter) is hooked per class too; for a
// listed trigger every call is noted in CoopNative.triginput "<trigger> <type> <inputter>" and the original runs as always (his own
// animation and whatever his game does locally). CoopProbe relays it to the host, whose game runs the door's input for his character.
// The Mistles' input has its own hook (MistleInput) and is left out here.
typedef uint64_t (*trig_input_fn)(void *self, uint64_t type, void *inputter, uint64_t bound);
static trig_input_fn g_orig_tin[TRIG_SLOTS];
static volatile uintptr_t g_tin_fn[TRIG_SLOTS];
// 11-26 18:32 test: the guest's own door input crashed his game (pull door, exe+0x694AB5C reading 0x170 on his client), and the
// host's run of the door's input for his character opened nothing. With guest_doors=1 on a guest the door's input no longer runs on
// his PC for a listed door: the press is only noted (the host opens the door) and the interaction ends with Cancel (2).
static volatile LONG g_guest_doors, g_guest_releasers;   // guest_releasers=1: the same for rotten Mistles (RadarMapReleaser), 11-26
static int tin_note(void *self, uint64_t type, void *inputter) {
    if (!trig_listed((uintptr_t)self)) return 0;
    char path[MAX_PATH];
    snprintf(path, sizeof path, "%sCoopNative.triginput", g_dir);
    FILE *f = _fsopen(path, "a", _SH_DENYNO);
    if (f) { fprintf(f, "%llX %u %llX\n", (unsigned long long)(uintptr_t)self, (unsigned)(type & 0xFF), (unsigned long long)(uintptr_t)inputter); fclose(f); }
    static volatile LONG n;
    if (InterlockedIncrement(&n) <= 60) logf_("trigger: input %u on 0x%llX by 0x%llX (listed for the guest) -> noted for the host%s", (unsigned)(type & 0xFF),
                                             (unsigned long long)(uintptr_t)self, (unsigned long long)(uintptr_t)inputter,
                                             (g_guest_doors || g_guest_releasers) ? ", not run here" : "");
    return (g_guest_doors || g_guest_releasers) ? 1 : 0;
}
static uint64_t detour_tin0(void *s, uint64_t ty, void *i, uint64_t b) { if (tin_note(s, ty, i)) return 2; return g_orig_tin[0](s, ty, i, b); }
static uint64_t detour_tin1(void *s, uint64_t ty, void *i, uint64_t b) { if (tin_note(s, ty, i)) return 2; return g_orig_tin[1](s, ty, i, b); }
static uint64_t detour_tin2(void *s, uint64_t ty, void *i, uint64_t b) { if (tin_note(s, ty, i)) return 2; return g_orig_tin[2](s, ty, i, b); }
static uint64_t detour_tin3(void *s, uint64_t ty, void *i, uint64_t b) { if (tin_note(s, ty, i)) return 2; return g_orig_tin[3](s, ty, i, b); }
static trig_input_fn const g_tin_detours[TRIG_SLOTS] = { detour_tin0, detour_tin1, detour_tin2, detour_tin3 };
static void trig_input_hook_for(uintptr_t obj) {
    if (!obj || !readable(obj, 8)) return;
    uintptr_t vt = *(uintptr_t *)obj;
    if (!vt || !readable(vt + 0x618, 8)) return;
    uintptr_t fn = *(uintptr_t *)(vt + 0x618);
    if (!fn || fn == ADDR_MISTLE_INPUT) return;
    int freeslot = -1;
    for (int k = 0; k < TRIG_SLOTS; k++) {
        if (g_tin_fn[k] == fn) return;
        if (!g_tin_fn[k] && freeslot < 0) freeslot = k;
    }
    if (freeslot < 0 || !readable(fn, 16)) return;
    MH_STATUS c = MH_CreateHook((void *)fn, (void *)g_tin_detours[freeslot], (void **)&g_orig_tin[freeslot]);
    MH_STATUS e = c == MH_OK ? MH_EnableHook((void *)fn) : c;
    g_tin_fn[freeslot] = fn;
    logf_("trigger: input 0x%llX (vtable 0x%llX, trigger 0x%llX) hooked to note the guest's presses -> %s / %s", (unsigned long long)fn,
          (unsigned long long)vt, (unsigned long long)obj, MH_StatusToString(c), MH_StatusToString(e));
}
static void trig_hook_for(uintptr_t obj) {
    if (!obj || !readable(obj, 8)) return;
    trig_input_hook_for(obj);
    uintptr_t vt = *(uintptr_t *)obj;
    if (!vt || !readable(vt + 0x660, 8)) return;
    uintptr_t fn = *(uintptr_t *)(vt + 0x660);
    // already answered by a hook that asks chest_answer: the seats' checks (when guest_seats installed them) and the chests' one
    if ((fn == ADDR_BTN_BASE && g_orig_btn_base) || (fn == ADDR_BTN_ITEM && g_orig_btn_item) || (fn && fn == g_btn_dyn_at) || (fn && fn == g_btn_chest_at)) return;
    int freeslot = -1;
    for (int k = 0; k < TRIG_SLOTS; k++) {
        if (g_trig_fn[k] == fn) return;
        if (!g_trig_fn[k] && freeslot < 0) freeslot = k;
    }
    if (freeslot < 0) { static int full; if (!full) { full = 1; logf_("trigger: no hook slot left for button check 0x%llX (trigger 0x%llX)", (unsigned long long)fn, (unsigned long long)obj); } return; }
    if (!readable(fn, 16)) return;
    MH_STATUS c = MH_CreateHook((void *)fn, (void *)g_trig_detours[freeslot], (void **)&g_orig_trig[freeslot]);
    MH_STATUS e = c == MH_OK ? MH_EnableHook((void *)fn) : c;
    g_trig_fn[freeslot] = fn;
    logf_("trigger: button check 0x%llX (vtable 0x%llX, trigger 0x%llX) hooked for the guest's doors / Mistles -> %s / %s", (unsigned long long)fn,
          (unsigned long long)vt, (unsigned long long)obj, MH_StatusToString(c), MH_StatusToString(e));
}
static void trigbtn_cmd(const char *args) {
    uintptr_t v[16];
    int n = 0;
    const char *q = args;
    while (n < 16 && q && *q) {
        char *end; unsigned long long x = strtoull(q, &end, 16);
        if (end == q) break;
        if (x) v[n++] = (uintptr_t)x;
        q = end;
    }
    g_trig_nbtn = 0;
    for (int i = 0; i < n; i++) g_trig_btns[i] = v[i];
    g_trig_nbtn = n;
    static int logged;
    if (logged < 40) { logged++; logf_("trigger: %d door(s) / Mistle(s) near the guest open for him%s", n, n ? "" : " (none)"); }
    for (int i = 0; i < n; i++) trig_hook_for(v[i]);
}
static void btn_dyn_check(void) {
    for (LONG i = 0; i < g_seat_nbtn && i < 64; i++) btn_dyn_one(g_seat_btns[i]);
}
// "taken <hex> ..." (up to 4; "taken 0" opens them all again). On the host no seats list names the triggers, so the check is hooked from here too.
static void seats_taken(const char *args) {
    uintptr_t v[4] = {0, 0, 0, 0};
    int n = 0;
    const char *q = args;
    while (n < 4 && q && *q) {
        char *end; unsigned long long x = strtoull(q, &end, 16);
        if (end == q) break;
        if (x) v[n++] = (uintptr_t)x;
        q = end;
    }
    for (int i = 0; i < n; i++) if (g_seats_on) btn_dyn_one(v[i]);
    for (int i = 0; i < 4; i++) g_seat_taken[i] = v[i];
    logf_("seats: %d seat(s) taken by others (0x%llX)", n, (unsigned long long)v[0]);
}
static void detour_exec_possess(void *ctx, void *stack, void *result) {
    uintptr_t s = (uintptr_t)stack;
    // Blueprint calls only (Code set), on a guest only; the rest of this function is the game's thunk with the one choice added
    if (!g_seats_on || rec_client_flag() <= 0 || !s || *(uintptr_t *)(s + 0x20) == 0) { g_orig_exec_possess(ctx, stack, result); return; }
    uintptr_t pawn = 0;
    ((frame_step_fn)ADDR_FRAME_STEP)(stack, *(void **)(s + 0x18), &pawn);
    *(uintptr_t *)(s + 0x20) += 1;
    void **vt = *(void ***)ctx;
    int to_cam = pawn && seat_in(g_seat_cams, g_seat_ncam, pawn);
    if (to_cam || (pawn && g_seat_cam)) {
        uintptr_t target = to_cam ? pawn : (g_seat_me ? g_seat_me : pawn);
        if (seat_log2()) logf_("seats: Possess 0x%llX on the guest -> local restart with 0x%llX (%s)", (unsigned long long)pawn, (unsigned long long)target, to_cam ? "sitting down" : "standing up");
        g_seat_cam = to_cam ? pawn : 0;
        ((pawn_fn)vt[VT_CLIENT_RESTART / 8])(ctx, (void *)target);
        return;
    }
    ((pawn_fn)vt[VT_POSSESS / 8])(ctx, (void *)pawn);
}
static void detour_exec_ack(void *ctx, void *stack, void *result) {
    uintptr_t s = (uintptr_t)stack;
    if (g_seats_on && g_seat_ncam > 0 && s && *(uintptr_t *)(s + 0x20) == 0) {
        uintptr_t locals = *(uintptr_t *)(s + 0x28);
        if (locals && readable(locals, 8)) {
            uintptr_t p = *(uintptr_t *)locals;
            // Controller::Pawn +0x388: 11-06 22:30 this also dropped the host's own seat cameras, which are real on the server
            if (!p || (seat_in(g_seat_cams, g_seat_ncam, p) && *(uintptr_t *)((uintptr_t)ctx + 0x388) != p)) {
                if (seat_log2()) logf_("seats: the guest's acknowledge of 0x%llX dropped (his seat camera)", (unsigned long long)p);
                return;
            }
        }
    }
    g_orig_exec_ack(ctx, stack, result);
}
// Head on a seat (11-06 22:3x, owner: "it's using his mouse movement"): ABP_ScenarioChara_Sitting* turns the head from GetPlayerCameraManager(0):GetCameraRotation, the
// viewer's camera, for every character that sits. CoopProbe writes CoopNative.head ("<anim instance> <pitch> <yaw>", the other player's camera): the exec thunk answers
// with those numbers when that anim instance is the caller (FFrame+0x18). Everything else gets the real camera.
#define ADDR_EXEC_CAM_ROT 0x1423D0080ULL
static exec_fn g_orig_exec_camrot;
static volatile uintptr_t g_head_anim;
static volatile float g_head_pitch, g_head_yaw;
static void head_read(void) {
    char hb[96];
    if (!read_small_file("CoopNative.head", hb, sizeof hb)) return;
    unsigned long long a = 0; float p = 0, y = 0;
    if (sscanf(hb, "%llx %f %f", &a, &p, &y) != 3) return;
    static LONG logs;
    if ((uintptr_t)a != g_head_anim || logs < 6) { if (InterlockedIncrement(&logs) <= 12) logf_("seats: head for 0x%llX: pitch %.0f yaw %.0f", a, p, y); }
    g_head_pitch = p; g_head_yaw = y; g_head_anim = (uintptr_t)a;
}
static void detour_exec_camrot(void *ctx, void *stack, void *result) {
    uintptr_t s = (uintptr_t)stack, a = g_head_anim;
    if (a && s && result && *(uintptr_t *)(s + 0x18) == a) {
        static LONG hits;
        if (InterlockedIncrement(&hits) == 1) logf_("seats: head: the animation of 0x%llX reads our numbers", (unsigned long long)a);
        uintptr_t code = *(uintptr_t *)(s + 0x20);
        if (code) *(uintptr_t *)(s + 0x20) = code + 1;
        float *r = (float *)result;
        r[0] = g_head_pitch; r[1] = g_head_yaw; r[2] = 0;
        return;
    }
    g_orig_exec_camrot(ctx, stack, result);
}
// Leaving Home Base (11-06 22:34): "vols" takes CoopNative.vols ("x y z", then one volume address per line) and writes the volumes around that point to
// CoopNative.volsout. AVolume::EncompassesPoint, the check the teleport driver makes; on the game thread with the other pending calls.
#define ADDR_ENCOMPASSES 0x1422BB980ULL
typedef char (*encompass_fn)(void *self, float *pt, float radius, float *out);
static volatile LONG g_vols_pending;
static void run_volcheck(void) {
    static char vb[32768];
    if (!read_small_file("CoopNative.vols", vb, sizeof vb)) return;
    float pt[3];
    if (sscanf(vb, "%f %f %f", &pt[0], &pt[1], &pt[2]) != 3) return;
    char op[MAX_PATH];
    snprintf(op, sizeof op, "%sCoopNative.volsout", g_dir);
    FILE *f = fopen(op, "w");
    if (!f) return;
    int n = 0, hit = 0;
    char *line = strchr(vb, '\n');
    while (line && *++line) {
        unsigned long long a = strtoull(line, NULL, 16);
        if (a && readable((uintptr_t)a, 0x410)) {
            n++;
            if (((encompass_fn)ADDR_ENCOMPASSES)((void *)(uintptr_t)a, pt, 0.0f, NULL)) {
                fprintf(f, "%llX\n", a); hit++;
                if (InterlockedIncrement(&g_volraw_logs) <= 600) {
                    const uint8_t *vb2 = (const uint8_t *)(uintptr_t)a;
                    logf_("vols: 0x%llX auto %u enabled %u force %u disabled %u, all-off %u", a, vb2[0x3E0], vb2[0x3F8], vb2[0x3F9],
                          (unsigned)((*(const uint32_t *)(vb2 + 0x3C8) >> 1) & 1), is_all_force_disabled((uintptr_t)a));
                }
            }
        }
        line = strchr(line, '\n');
    }
    fprintf(f, "done\n");
    fclose(f);
    LONG vl = InterlockedIncrement(&g_vols_logs);
    if (vl <= 200 || vl % 50 == 0) logf_("vols: %d of %d volumes around %.0f %.0f %.0f (#%ld)", hit, n, pt[0], pt[1], pt[2], vl);
}
// Getting up (11-07: the other screen played it after the player was already walking): the seat's camera calls Mesh:SetAnimInstanceClass the moment the player leaves the seat
// (a no-op there, same class), then sets isSittingEnd for a few frames, then waits 3 s (bed 8 s). The exec thunk sees the caller (FFrame+0x18) is a seat camera: CoopNative.stand.
#define ADDR_EXEC_ANIM_CLASS 0x1423F37C0ULL
static exec_fn g_orig_exec_animclass;
static void detour_exec_animclass(void *ctx, void *stack, void *result) {
    uintptr_t s = (uintptr_t)stack;
    if (g_seat_ncam > 0 && s && seat_in(g_seat_cams, g_seat_ncam, *(uintptr_t *)(s + 0x18))) {
        char sp[MAX_PATH + 32];
        snprintf(sp, sizeof sp, "%sCoopNative.stand", g_dir);
        FILE *sf = fopen(sp, "w");
        if (sf) { fputs("1\n", sf); fclose(sf); }
        if (seat_log()) logf_("seats: the seat's camera 0x%llX sets the animation", (unsigned long long)*(uintptr_t *)(s + 0x18));
    }
    g_orig_exec_animclass(ctx, stack, result);
}
static void detour_get_all(void *ctx, void *cls, rec_ptrs *out) {
    g_orig_get_all(ctx, cls, out);
    uintptr_t me = g_seat_me;
    if (!me || !out || !out->data || out->num < 2 || out->data[0] == me) return;
    for (int i = 1; i < out->num; i++) {
        if (out->data[i] == me) {
            out->data[i] = out->data[0]; out->data[0] = me;
            if (seat_log()) logf_("seats: GetAllActorsOfClass had 0x%llX first, our character 0x%llX put there", (unsigned long long)out->data[i], (unsigned long long)me);
            return;
        }
    }
}

// ---- small file channel next to the DLL: CoopNative.cmd (one-shot commands), .ini (settings), .flags (from Lua) ----
static char g_dir[MAX_PATH];

static int read_small_file(const char *name, char *buf, size_t size) {
    char path[MAX_PATH];
    snprintf(path, sizeof path, "%s%s", g_dir, name);
    // 2026-10-31: the guest's PC had an old CoopNative.tpinfo from a session he hosted, so his CoopNative acted as host. tpinfo is
    // written by the host's CoopProbe (on change, and touched every 30 s, see sendTpInfo): older than 2 minutes = not ours
    if (strcmp(name, "CoopNative.tpinfo") == 0) {
        WIN32_FILE_ATTRIBUTE_DATA fa;
        if (!GetFileAttributesExA(path, GetFileExInfoStandard, &fa)) return 0;
        FILETIME now; GetSystemTimeAsFileTime(&now);
        ULONGLONG t = ((ULONGLONG)fa.ftLastWriteTime.dwHighDateTime << 32) | fa.ftLastWriteTime.dwLowDateTime;
        ULONGLONG n = ((ULONGLONG)now.dwHighDateTime << 32) | now.dwLowDateTime;
        if (n > t && n - t > 120ULL * 10000000ULL) return 0;
    }
    FILE *f = _fsopen(path, "r", _SH_DENYNO);
    if (!f) return 0;
    size_t n = fread(buf, 1, size - 1, f);
    fclose(f);
    buf[n] = 0;
    return 1;
}

static int readable(uintptr_t a, size_t len) {
    MEMORY_BASIC_INFORMATION mbi;
    if (!a || !VirtualQuery((void *)a, &mbi, sizeof mbi) || mbi.State != MEM_COMMIT) return 0;
    if (mbi.Protect & (PAGE_NOACCESS | PAGE_GUARD)) return 0;
    return a + len <= (uintptr_t)mbi.BaseAddress + mbi.RegionSize;
}

static void log_code_at(const char *what, uintptr_t fn) {
    if (!readable(fn, 8)) { logf_("%s 0x%llX: not readable", what, (unsigned long long)fn); return; }
    const uint8_t *p = (const uint8_t *)fn;
    uintptr_t target = p[0] == 0xE9 ? fn + 5 + *(const int32_t *)(p + 1) : 0;
    logf_("%s 0x%llX: bytes %02X %02X %02X %02X %02X %02X %02X %02X%s%llX", what, (unsigned long long)fn,
          p[0], p[1], p[2], p[3], p[4], p[5], p[6], p[7], target ? "  (jmp -> 0x" : "", (unsigned long long)target);
}

// "vfunc <object hex> <offset hex>": object's vtable and the entry at offset;  "peek <addr hex> <len>": hex dump (<=64)
// Post-boss outro with a guest (session 9): the host's cutscene waits until the guest leaves, then plays at once. Suspect: the
// cutscene's DeferredTeleportDriver waits for its pause tokens (TokenMap, +0x110: TMap<TWeakObjectPtr<UObject> issuer,
// UDeferredTeleportPausedToken*>), and the guest's objects on the host hold one his game never withdraws; his leaving makes the
// weak key stale. CoopProbe writes CoopNative.tpinfo ("driver <hex>" and "guest <hex>" lines: the driver objects and the guest's
// pawn/controller). "tpdump" logs the driver and its tokens (issuer = ObjectIndex/serial, marked when it is a guest object);
// "tpfree" makes the guest's keys stale (ObjectIndex -1), as his leaving does. Both run on the worker and only read/write raw memory.
#define TP_MAX 8
static int g_host_idx[TP_MAX], g_nhost;
static int tp_read_info(uintptr_t *drivers, int *nd, int *guest_idx, int *ng) {
    char buf[4096];   // (12-13) tpinfo grows with every guest
    *nd = *ng = 0; g_nhost = 0;
    // 2026-10-31: before joining, the guest hosts his own world and his CoopProbe writes a tpinfo; it is deleted after the join,
    // but g_host_pc stayed set, so his CoopNative kept acting as host (no guest v5). No (fresh) tpinfo = not the host now.
    if (!read_small_file("CoopNative.tpinfo", buf, sizeof buf)) { g_host_pc = 0; g_host_pawn = 0; return 0; }
    for (char *p = strtok(buf, "\r\n"); p; p = strtok(NULL, "\r\n")) {
        unsigned long long a;
        if (sscanf(p, "driver %llx", &a) == 1 && *nd < TP_MAX) drivers[(*nd)++] = (uintptr_t)a;
        else if (sscanf(p, "guest %llx", &a) == 1 && *ng < TP_MAX && readable((uintptr_t)a + 0xC, 4))
            guest_idx[(*ng)++] = *(int *)((uintptr_t)a + 0xC);   // UObject::InternalIndex
        else if (sscanf(p, "host %llx", &a) == 1 && g_nhost < TP_MAX && readable((uintptr_t)a + 0xC, 4)) {
            if (g_nhost == 0) g_host_pc = (uintptr_t)a; else if (g_nhost == 1) g_host_pawn = (uintptr_t)a;
            g_host_idx[g_nhost++] = *(int *)((uintptr_t)a + 0xC);
        }
    }
    return 1;
}
static const char *tp_state_name(int st) {
    static const char *n[] = {"ErrorFailedToGetManager", "ErrorNotGameWorld", "ErrorListenerUnsupported", "ErrorOtherDriverIsRunning",
        "ErrorFailedToGenerateDriver", "ErrorMax", "WaitingForCovering", "WaitingForEndStreamingLevel", "WaitingForEndStreamingOther",
        "WaitingForPermissionResume", "Done"};
    return st >= 0 && st <= 10 ? n[st] : "?";
}
// once per second from the worker: log every change of a driver's running flag, state or lock counter (no command needed)
static void tp_watch(void) {
    static uintptr_t last_drv[TP_MAX]; static int last_key[TP_MAX];
    uintptr_t drivers[TP_MAX]; int guest_idx[TP_MAX], nd, ng;
    if (!tp_read_info(drivers, &nd, guest_idx, &ng)) return;
    for (int d = 0; d < nd; d++) {
        uintptr_t drv = drivers[d];
        if (!readable(drv + 0x100, 0x48)) continue;
        int key = (*(uint8_t *)(drv + 0x100)) | (*(uint8_t *)(drv + 0x103) << 8) | ((*(int *)(drv + 0x104) & 0xFF) << 16) |
                  ((*(int *)(drv + 0x118) & 0x7F) << 24);
        if (last_drv[d] == drv && last_key[d] == key) continue;
        last_drv[d] = drv; last_key[d] = key;
        // session 10: who the driver moves (DriverListener, weak object at +0x108: index, serial)
        int lidx = *(int *)(drv + 0x108);
        const char *who = "";
        for (int k = 0; k < ng; k++) if (guest_idx[k] == lidx) who = " = GUEST";
        for (int k = 0; k < g_nhost; k++) if (g_host_idx[k] == lidx) who = " = HOST";
        logf_("tp watch: driver 0x%llX running %d state %d %s locks %d token slots %d listener index %d%s", (unsigned long long)drv,
              key & 0xFF, (key >> 8) & 0xFF, tp_state_name((key >> 8) & 0xFF), (key >> 16) & 0xFF, (key >> 24) & 0x7F, lidx, who);
    }
}
static void tp_tokens(int free_guest) {
    uintptr_t drivers[TP_MAX]; int guest_idx[TP_MAX], nd, ng;
    if (!tp_read_info(drivers, &nd, guest_idx, &ng)) { logf_("tp: no CoopNative.tpinfo yet"); return; }
    char g[120] = ""; for (int i = 0; i < ng; i++) { char one[16]; snprintf(one, sizeof one, " %d", guest_idx[i]); strcat_s(g, sizeof g, one); }
    logf_("tp: %d driver(s), guest object indices:%s", nd, g);
    for (int d = 0; d < nd; d++) {
        uintptr_t drv = drivers[d];
        if (!readable(drv + 0x100, 0x48)) { logf_("tp: driver 0x%llX unreadable", (unsigned long long)drv); continue; }
        uint8_t running = *(uint8_t *)(drv + 0x100), state = *(uint8_t *)(drv + 0x103);
        int locks = *(int *)(drv + 0x104);
        uintptr_t data = *(uintptr_t *)(drv + 0x110);
        int num = *(int *)(drv + 0x118);
        uint32_t *flags_inline = (uint32_t *)(drv + 0x120);
        uintptr_t flags_heap = *(uintptr_t *)(drv + 0x130);
        int nbits = *(int *)(drv + 0x138);
        logf_("tp: driver 0x%llX running %u state %u %s locks %d tokens slots %d (bits %d)", (unsigned long long)drv, running, state,
              tp_state_name(state), locks, num, nbits);
        if (free_guest == 2) { *(int *)(drv + 0x104) = 0; logf_("tp: driver 0x%llX lock counter %d -> 0", (unsigned long long)drv, locks); continue; }
        for (int i = 0; i < num && i < 64; i++) {
            uint32_t word;
            if (flags_heap && readable(flags_heap + (i / 32) * 4, 4)) word = *(uint32_t *)(flags_heap + (i / 32) * 4);
            else if (i < 128) word = flags_inline[i / 32]; else break;
            if (!(word & (1u << (i % 32)))) continue;
            uintptr_t e = data + (uintptr_t)i * 0x18;
            if (!readable(e, 0x18)) break;
            int idx = *(int *)e, serial = *(int *)(e + 4);
            uintptr_t token = *(uintptr_t *)(e + 8);
            int count = token && readable(token + 0x28, 4) ? *(int *)(token + 0x28) : -1;
            int is_guest = 0;
            for (int k = 0; k < ng; k++) if (guest_idx[k] == idx) is_guest = 1;
            logf_("tp:   token %d: issuer index %d serial %d, token 0x%llX count %d%s", i, idx, serial, (unsigned long long)token, count,
                  is_guest ? "  <- GUEST" : "");
            if (free_guest && is_guest) {
                *(int *)e = -1;
                logf_("tp:   token %d: guest key made stale", i);
            }
        }
    }
}

// Command queue (2026-10-30, after the Lies of P study): CoopNative.cmd used to hold ONE command, and two writers overwrote each
// other (menuclass / restclass). Now Lua appends one command per line; the file is renamed before reading (a writer appending
// at that moment starts a new file) and every line is run in order.
static void run_command(char *buf);
// (12-31) screen watch ring (filled by sw_thread further down, written out for a mark by "screendump <tag>")
#define SW_RING 300
typedef struct { ULONGLONG t; unsigned char l, hi; } sw_sample;
static sw_sample g_sw_ring[SW_RING];
static volatile LONG g_sw_n;
static void sw_dump(const char *tag);
// (12-31) frame recorder (frame_rec=1, test copies): small copies of the captured pictures, for looking at what happened
#define FR_W 480
#define FR_H 270
#define FR_RING 64
static unsigned char *g_fr_buf;              // FR_RING frames of FR_W x FR_H x 3 (BGR), allocated when the recorder is first on
static ULONGLONG g_fr_t[FR_RING];
static volatile LONG g_fr_n;
static char g_fr_req_tag[48]; static volatile LONG g_fr_req_secs, g_fr_req_kind;   // 1 = write the last seconds, 2 = record forward
static CRITICAL_SECTION g_fr_lock; static volatile LONG g_fr_lock_init;
static void fr_request(int kind, const char *args);
static void chestbtn_cmd(const char *args);
static void fcbcguard_cmd(uintptr_t a);
static int g_tg_ini;   // table_guard=1
static void trait_scan(void);
static void run_commands(void) {
    char path[MAX_PATH], work[MAX_PATH];
    snprintf(path, sizeof path, "%sCoopNative.cmd", g_dir);
    snprintf(work, sizeof work, "%sCoopNative.cmd.work", g_dir);
    if (GetFileAttributesA(path) == INVALID_FILE_ATTRIBUTES) return;
    if (!MoveFileExA(path, work, MOVEFILE_REPLACE_EXISTING)) return;
    char all[4096] = "";
    FILE *f = _fsopen(work, "rb", _SH_DENYNO);
    if (f) { size_t n = fread(all, 1, sizeof all - 1, f); all[n] = 0; fclose(f); }
    DeleteFileA(work);
    char *ctx = NULL;
    for (char *line = strtok_s(all, "\r\n", &ctx); line; line = strtok_s(NULL, "\r\n", &ctx))
        if (*line) run_command(line);
}
static void run_command(char *buf) {
    unsigned long long a = 0, b = 0;
    if (sscanf(buf, "vfunc %llx %llx", &a, &b) == 2) {
        if (!readable((uintptr_t)a, 8)) { logf_("vfunc: object 0x%llX not readable", a); return; }
        uintptr_t vt = *(uintptr_t *)(uintptr_t)a;
        if (!readable(vt + (uintptr_t)b, 8)) { logf_("vfunc: vtable 0x%llX + 0x%llX not readable", (unsigned long long)vt, b); return; }
        uintptr_t fn = *(uintptr_t *)(vt + (uintptr_t)b);
        logf_("vfunc: object 0x%llX vtable 0x%llX [+0x%llX] = 0x%llX", a, (unsigned long long)vt, b, (unsigned long long)fn);
        log_code_at("vfunc target", fn);
    } else if (sscanf(buf, "giftrecast %llx %llu", &a, &b) == 2) {
        // (01-01, I-37) a skill object (KetsugiFunctionBase) copies its article's RecastTime when it is made, to +0x550: CoopProbe's
        // share_health_cooldown sets the article for new ones and, through this, the copies already there (b = seconds x 100)
        float *f = (float *)((uintptr_t)a + 0x550);
        if (b < 100 || b > 60000 || !readable((uintptr_t)f, 4) || !obj_alive((uintptr_t)a) || !(*f >= 1.0f && *f <= 600.0f)) {
            logf_("share health: 0x%llX not changed (not a skill object as expected)", a); return; }
        float was = *f; *f = (float)b / 100.0f;
        logf_("share health: cooldown of skill object 0x%llX %.1f -> %.1f s", a, was, *f);
    } else if (sscanf(buf, "peek %llx %llu", &a, &b) == 2) {
        if (b > 64) b = 64;
        if (!readable((uintptr_t)a, (size_t)b)) { logf_("peek: 0x%llX not readable", a); return; }
        char hex[64 * 3 + 1] = "";
        for (unsigned i = 0; i < b; i++) snprintf(hex + i * 3, 4, "%02X ", ((uint8_t *)(uintptr_t)a)[i]);
        logf_("peek 0x%llX: %s", a, hex);
    } else if (strncmp(buf, "lvlinfo ", 8) == 0) {
        unsigned long long c[4] = {0, 0, 0, 0};
        int n = sscanf(buf + 8, "%llx %llx %llx %llx", &c[0], &c[1], &c[2], &c[3]);
        for (int k = 0; k < 4 && k < n; k++) g_lvlinfo_comp[k] = (uintptr_t)c[k];
        InterlockedExchange(&g_lvlinfo_pending, 1);
        logf_("lvlinfo requested for %d component(s)", n);
    } else if (sscanf(buf, "skipnotify %llx", &a) == 1) {
        g_skipnotify_obj = (uintptr_t)a; InterlockedExchange(&g_skipnotify_pending, 1);
        logf_("skipnotify requested for 0x%llX", a);
    } else if (sscanf(buf, "syncall %llx", &a) == 1) {
        g_syncall_pawn = (uintptr_t)a; InterlockedExchange(&g_syncall_pending, 1);
        logf_("syncall requested for 0x%llX", a);
    } else if (strncmp(buf, "levelup ", 8) == 0) {
        unsigned long long ctx = 0, pawn = 0; int n = 0;
        if (sscanf(buf + 8, "%llx %d %llx", &ctx, &n, &pawn) >= 2) {
            g_levelup_ctx = (uintptr_t)ctx; g_levelup_n = n; g_levelup_pawn = (uintptr_t)pawn;
            InterlockedExchange(&g_levelup_pending, 1);
            logf_("levelup requested: ctx 0x%llX, +%d, pawn 0x%llX", ctx, n, pawn);
        }
    } else if (sscanf(buf, "uiunfade %llu", &a) == 1) {
        // session 10: release any fade usage (e.g. 104 LargePoly, 64 LongLoading, 48 TeleportPC) with the memory actor as context
        g_memunfade_usage = (LONG)a; InterlockedExchange(&g_memunfade_pending, 1);
        logf_("uiunfade %llu requested (memory actor 0x%llX)", a, (unsigned long long)g_memory_actor);
    } else if (strncmp(buf, "memunfade", 9) == 0) {
        g_memunfade_usage = 106;
        // session 10: the memory's fade (usage 106 MemoryResidue, Caller = the scenario actor) stays on the host
        InterlockedExchange(&g_memunfade_pending, 1);
        logf_("memunfade requested (memory actor 0x%llX)", (unsigned long long)g_memory_actor);
    } else if (strncmp(buf, "charflags ", 10) == 0) {
        // (11-28, log only) a character's start state: tick registered (+0x35) / enabled (+0x37), setup flags +0xB80..+0xB85, reports
        // +0xB9C, reported +0xBA0, Role +0x118
        const char *q = buf + 10; int k = 0;
        while (*q && k < 40) {
            char *end; unsigned long long v = strtoull(q, &end, 16);
            if (end == q) break;
            uintptr_t c = (uintptr_t)v;
            if (c && readable(c + 0x118, 1) && readable(c + 0xB80, 0x24))
                logf_("charflags 0x%llX: role %u tick %u/%u b80 %u b83 %u b84 %u b85 %u reports %d ba0 %u", v, *(uint8_t *)(c + 0x118),
                      *(uint8_t *)(c + 0x35), *(uint8_t *)(c + 0x37), *(uint8_t *)(c + 0xB80), *(uint8_t *)(c + 0xB83), *(uint8_t *)(c + 0xB84),
                      *(uint8_t *)(c + 0xB85), *(int *)(c + 0xB9C), *(uint8_t *)(c + 0xBA0));
            q = end; while (*q == ' ') q++; k++;
        }
    } else if (strncmp(buf, "hbnpc", 5) == 0) {
        if (!g_hb_npc_at || GetTickCount64() - g_hb_npc_at > 60000) logf_("hb: Home Base levels are coming -> its NPCs take the solo setup for 5 min (setup count %d)", *(volatile int *)0x14413C404ULL);
        g_hb_npc_at = GetTickCount64();
    } else if (sscanf(buf, "hostchar %llx", &a) == 1) {
        if ((uintptr_t)a != g_gh_char) { g_gh_char = (uintptr_t)a; g_gh_char_at = GetTickCount64(); logf_("host character here: 0x%llX", a); }
    } else if (sscanf(buf, "unfade %llx", &a) == 1) {
        float ut = 0.3f;
        if (sscanf(buf, "unfade %llx %f", &a, &ut) < 2 || ut <= 0.0f || ut > 5.0f) ut = 0.3f;
        g_unfade_time = ut;
        unsigned long long uw = 0;
        if (sscanf(buf, "unfade %*x %*f %llx", &uw) != 1) uw = 0;
        g_unfade_wait_at = GetTickCount64(); g_unfade_wait = (uintptr_t)uw;
        if (uw) logf_("unfade: waits for our new character 0x%llX (appear pending %d)", uw, readable((uintptr_t)uw + 0xC12, 1) ? *(volatile uint8_t *)((uintptr_t)uw + 0xC12) : -1);
        g_unfade_obj = (uintptr_t)a; g_unfade_caller = 0; g_unfade_usage = 102; InterlockedExchange(&g_unfade_pending, 1);
        logf_("unfade requested for component 0x%llX (%.1f s)", a, ut);
    } else if (strncmp(buf, "deathfade ", 10) == 0) {
        unsigned long long dc = 0, df = 0;
        if (sscanf(buf, "deathfade %llx %llx", &dc, &df) == 2) { g_dfade_ctx = (uintptr_t)dc; g_dfade_comp = (uintptr_t)df; InterlockedExchange(&g_dfade_pending, 1); }
    } else if (strncmp(buf, "screendump ", 11) == 0) {
        sw_dump(buf + 11);
    } else if (strncmp(buf, "framedump ", 10) == 0) {
        fr_request(1, buf + 10);
    } else if (strncmp(buf, "framerec ", 9) == 0) {
        fr_request(2, buf + 9);
    } else if (strncmp(buf, "tpdump", 6) == 0) {
        tp_tokens(0);
    } else if (strncmp(buf, "tpfree", 6) == 0) {
        tp_tokens(1);
    } else if (strncmp(buf, "tpunlock", 8) == 0) {
        tp_tokens(2);
    } else if (strncmp(buf, "scenready ", 10) == 0) {
        unsigned long long ctx = 0; int own = 0;
        if (sscanf(buf + 10, "%llx %d", &ctx, &own) == 2) { g_scenready_ctx = (uintptr_t)ctx; g_scenready_own = own; InterlockedExchange(&g_scenready_pending, 1); }
    } else if (strncmp(buf, "tpfade ", 7) == 0) {
        unsigned long long ctx = 0; int on = 0, usage = 0;
        int n = sscanf(buf + 7, "%llx %d %d", &ctx, &on, &usage);
        if (n >= 2) {
            g_tpfade_ctx = (uintptr_t)ctx;
            InterlockedExchange(&g_tpfade_req_usage, (n >= 3 && (usage == 48 || usage == 64)) ? usage : 0);
            InterlockedExchange(&g_tpfade_pending, on ? 1 : 0);
        }
    } else if (strncmp(buf, "recwin ", 7) == 0) {
        rec_window(atoi(buf + 7), "event");
    } else if (strncmp(buf, "reccensus", 9) == 0) {
        if (g_rec) rec_census();
    } else if (strncmp(buf, "seats", 5) == 0) {
        seats_read();
    } else if (strncmp(buf, "piano", 5) == 0) {
        pn_read();
    } else if (strncmp(buf, "taken ", 6) == 0) {
        seats_taken(buf + 6);
    } else if (strncmp(buf, "guestmem 1", 10) == 0) {
        if (g_guest_mem && !g_coop_host) { g_guestmem_block_at = GetTickCount64(); logf_("guest memory: our restoration runs next; its own trip is held back (20 s)"); }
    } else if (sscanf(buf, "rootobj %llx", &a) == 1) {
        logf_("guest memory: component 0x%llX %s", a, obj_root((uintptr_t)a, 1) ? "kept (root) for the trip" : "not found");
    } else if (sscanf(buf, "unrootobj %llx", &a) == 1) {
        logf_("guest memory: component 0x%llX %s", a, obj_root((uintptr_t)a, 0) ? "released (root cleared)" : "already gone");
    } else if (strncmp(buf, "rsmem 0", 7) == 0) {
        if (g_rsmem_at) logf_("restoration memory: over for us (the host's memory ended) -> our museum's end runs normally again");
        g_rsmem_at = 0;
    } else if (strncmp(buf, "memgate ", 8) == 0) {
        unsigned long long pc = 0; int fade = 0;
        if (!g_rsync_on || !g_arr_on) logf_("restoration memory: gate asked, but restore_sync=1 and arrival_sync=1 are both needed -> not armed");
        else if (sscanf(buf + 8, "%llx %d", &pc, &fade) >= 1) {
            g_memgate_req_pc = (uintptr_t)pc; g_memgate_req_fade = fade ? 1 : 0;
            InterlockedExchange(&g_memgate_arm_pending, 1);   // armed on the game thread
        }
    } else if (strncmp(buf, "fadehold ", 9) == 0) {
        int on = 0; unsigned long long c = 0;
        if (sscanf(buf + 9, "%d %llx", &on, &c) == 2) {
            if (on) { g_fade_held_n = 0; g_fade_hold_at = GetTickCount64(); InterlockedExchange(&g_fade_hold, 1); logf_("fade hold: on"); }
            else { g_fade_release_ctx = (uintptr_t)c; InterlockedExchange(&g_fade_release_pending, 1); }
        }
    } else if (strncmp(buf, "seatcam ", 8) == 0) {
        unsigned long long p1 = 0, p2 = 0;
        if (sscanf(buf + 8, "%llx %llx", &p1, &p2) == 2) { g_seatcam_pc = (uintptr_t)p1; g_seatcam_pawn = (uintptr_t)p2; InterlockedExchange(&g_seatcam_pending, 1); }
    } else if (strncmp(buf, "fieldstream ", 12) == 0) {
        LONG fs = atoi(buf + 12) ? 1 : 0;
        InterlockedExchange(&g_field_stream, fs);
        InterlockedExchange(&g_field_stream_n, 0);
        logf_("fieldstream: %s", fs ? "ON (zone streaming answers 'not multiplayer')" : "off (the game's co-op behaviour)");
    } else if (strcmp(buf, "tracereset") == 0) {   // 2026-11-24: log the next 4 calls of every traced function again
        trace_reset();
    } else if (strncmp(buf, "restreload_ok ", 14) == 0) {
        LONG ok = atoi(buf + 14) ? 1 : 0;
        if (InterlockedExchange(&g_restreload_ok, ok) != ok) logf_("rest reload: %s", ok ? "allowed (host, every guest near)" : "not now");
    } else if (strncmp(buf, "mpwatch", 7) == 0) {
        start_rest_log("mpwatch command (fog: a player is near a co-op wall)");
    } else if (strncmp(buf, "lsvon ", 6) == 0) {
        unsigned long long la = strtoull(buf + 6, NULL, 16);
        if (la) { LONG li = InterlockedIncrement(&g_lsvon_n) - 1; if (li < 16) g_lsvon_q[li] = (uintptr_t)la; }
    } else if (strncmp(buf, "vols", 4) == 0) {
        InterlockedExchange(&g_vols_pending, 1);
    } else if (strcmp(buf, "killwin") == 0) {
        start_rest_log("an enemy died");
    } else if (strncmp(buf, "itembtn", 7) == 0) {
        itembtn_cmd(buf + 7);
    } else if (strncmp(buf, "chestbtn", 8) == 0) {
        chestbtn_cmd(buf + 8);
    } else if (strncmp(buf, "partnerunfade ", 14) == 0) {
        unsigned long long pw = 0, sc = 0;
        if (sscanf(buf + 14, "%llx %llx", &pw, &sc) >= 1) { g_punfade_ctx = (uintptr_t)pw; g_punfade_caller = (uintptr_t)sc; InterlockedExchange(&g_punfade_pending, 1); }
    } else if (strncmp(buf, "mydeath", 7) == 0) {
        g_own_death_at = GetTickCount64();
        logf_("coop keep: our character died -> the death end of co-op is blocked for 60 s");
    } else if (strncmp(buf, "vtdiff ", 7) == 0) {
        // (12-10, "Server full." research) two objects' vtables side by side: the slots where the first (the game's class) differs
        // from the second (the engine's base class) are the functions the game replaces
        unsigned long long oa = 0, ob = 0; int n = 0; char tag[48] = "";
        if (sscanf(buf + 7, "%llx %llx %d %47s", &oa, &ob, &n, tag) >= 3 && oa && ob && n > 0 && n <= 400 && readable(oa, 8) && readable(ob, 8)) {
            uintptr_t va = *(uintptr_t *)oa, vb = *(uintptr_t *)ob;
            int diffs = 0;
            logf_("vtdiff %s: vtable 0x%llX vs 0x%llX, %d slots", tag, (unsigned long long)va, (unsigned long long)vb, n);
            for (int k = 0; k < n; k++) {
                if (!readable(va + k * 8, 8) || !readable(vb + k * 8, 8)) break;
                uintptr_t fa = ((uintptr_t *)va)[k], fb = ((uintptr_t *)vb)[k];
                if (fa != fb && diffs++ < 80) logf_("vtdiff %s: slot %d (+0x%X): 0x%llX (ours) / 0x%llX (base)", tag, k, k * 8, (unsigned long long)fa, (unsigned long long)fb);
            }
            logf_("vtdiff %s: %d slot(s) differ", tag, diffs);
        } else logf_("vtdiff: bad arguments or unreadable objects");
    } else if (strncmp(buf, "notekeys ", 9) == 0) {
        LONG n = 0; const char *q = buf + 9; int f, t, used;
        while (n < 16 && sscanf(q, "%d:%d%n", &f, &t, &used) == 2) { g_note_from[n] = f; g_note_to[n] = t; n++; q += used; }
        if (InterlockedExchange(&g_note_n, n) != n) logf_("notice: %ld death notice rule(s) from CoopProbe", n);
    } else if (sscanf(buf, "lookcap %llx", &a) == 1) {
        g_look_cap_comp = (uintptr_t)a; InterlockedExchange(&g_look_cap_pending, 1);
    } else if (strncmp(buf, "simguest ", 9) == 0) {
        static char sini[32768];
        if (!read_small_file("CoopNative.ini", sini, sizeof sini) || !strstr(sini, "\ntest_commands=1")) { logf_("simguest: only with test_commands=1"); return; }
        LONG n = buf[9] >= '0' && buf[9] <= '2' ? buf[9] - '0' : 0;
        unsigned long long sc = 0; sscanf(buf + 9, "%*d %llx", &sc);
        g_sim_char = (uintptr_t)sc;
        if (InterlockedExchange(&g_sim_guests, n) != n) logf_("sim guest: %ld simulated guest(s)", n);
    } else if (strncmp(buf, "ncall ", 6) == 0) {
        static char nini[32768]; unsigned long long v[5] = {0};
        if (!read_small_file("CoopNative.ini", nini, sizeof nini) || !strstr(nini, "\ntest_commands=1")) { logf_("ncall: only with test_commands=1"); return; }
        if (sscanf(buf + 6, "%llx %llx %llx %llx %llx", &v[0], &v[1], &v[2], &v[3], &v[4]) < 1 || v[0] < 0x140000000ULL || v[0] > 0x160000000ULL) { logf_("ncall: no address in the game's code"); return; }
        for (int i = 0; i < 100 && g_nc_pending; i++) Sleep(10);
        for (int i = 0; i < 5; i++) g_nc[i] = (uintptr_t)v[i];
        InterlockedExchange(&g_nc_pending, 1);
    } else if (sscanf(buf, "lookkeep %llx", &a) == 1) {
        look_op_queue(1, (uintptr_t)a, 0);
    } else if (sscanf(buf, "lookown %llx %llx", &a, &b) == 2) {   // the character's component, our own character's component
        look_op_queue(2, (uintptr_t)a, (uintptr_t)b);
    } else if (sscanf(buf, "lookrestore %llx", &a) == 1) {
        look_op_queue(3, (uintptr_t)a, 0);
    } else if (sscanf(buf, "lookmine %llx", &a) == 1) {
        look_op_queue(4, (uintptr_t)a, 0);
    } else if (sscanf(buf, "looksend %llx", &a) == 1) {
        g_look_send_comp = (uintptr_t)a; InterlockedExchange(&g_look_send_pending, 1);
    } else if (strncmp(buf, "lookguest ", 10) == 0) {
        LONG on = buf[10] == '1';
        if (InterlockedExchange(&g_look_guest, on) != on) {
            if (!on) g_look_saved = NULL;   // the session is over: the next one keeps its own first look
            logf_("look: %s", on ? "we are a guest: later characters get our kept look" : "not a guest (any more): the game's own look sync, copy forgotten");
        }
    } else if (strncmp(buf, "lostfight", 9) == 0) {
        // (12-10, first 3-player session: everyone died in the boss fight, the host respawned at its Mistle and the fight stayed on - boss
        // damaged, never reset - until the host killed it alone) alone, a death respawn reloads the area's enemy levels, which rebuilds
        // the boss area fresh; in co-op the game skips that reload. CoopProbe sends "lostfight" when the host dies in a boss fight with
        // nobody else alive: the reload the rest gets, at the death respawn (the guests' gate is not asked: nobody is standing anywhere)
        // (12-31, I-23 = Levarh's softlock) the main level's script object holds the death respawn's reload state at +0x4C4: 0 = reload the
        // area, then spawn (0x146D41C30 -> 0x140790130), 3 = that reload is done, spawn at once (0x1407B6560). It can still be 3 from the
        // wipe before; then this respawn reloads nothing and the fight stays on for good (read as 3 in the stuck state, 12:48)
        uintptr_t lsa = buf[9] == ' ' ? (uintptr_t)strtoull(buf + 10, NULL, 16) : 0;
        if (lsa && readable(lsa + 0x4C4, 4)) {
            LONG was = InterlockedCompareExchange((volatile LONG *)(lsa + 0x4C4), 0, 3);
            logf_("lost boss fight: the main level's reload state is %ld%s", was, was == 3 ? " (left from the reload before) -> 0, so our respawn reloads the area" : "");
        } else logf_("lost boss fight: the main level's reload state is not known");
        rest_reload_begin_ex("a lost boss fight (the host died, nobody else alive): the death respawn resets the area as in single player", 1);
    } else if (strncmp(buf, "gameopen ", 9) == 0) {
        LONG v = atoi(buf + 9) ? 1 : 0;
        g_game_open_at = GetTickCount64();
        if (InterlockedExchange(&g_game_open, v) != v && g_max_players > 2)
            logf_("party: the game %s the session (CoopSeamless)", v ? "wants to keep open" : "closes");
    } else if (strncmp(buf, "partyhost ", 10) == 0) {
        // (12-12, second 3-player session) was "hostchar", which the older handler of the same name above took first: g_host_char
        // stayed 0, so on a guest's PC every other player's character counted as the host's (memory zones: the other guest reached
        // the memory's end zone first and ended the memory on this PC 6 s before the host)
        uintptr_t h = (uintptr_t)strtoull(buf + 10, NULL, 16);
        if (h != g_host_char) { g_host_char = h; logf_("party: the host's character on our PC is 0x%llX", (unsigned long long)h); }
    } else if (strncmp(buf, "otherbusy ", 10) == 0) {
        int b = atoi(buf + 10);
        ULONGLONG was = g_other_busy_at;
        // (11-28) 2 = his blood code screen is closed and his game waits for ours: not busy (else both would wait for each other)
        if (b == 2) { static ULONGLONG l2; if (GetTickCount64() - l2 > 10000) { l2 = GetTickCount64(); logf_("scene: the other player closed his blood code screen and waits for ours"); } b = 0; }
        g_other_busy_at = b ? GetTickCount64() : 0;
        if (!was != !b) logf_("scene start: the other player's blood-code scene %s", b ? "runs (his reports come)" : "has ended");
    } else if (strncmp(buf, "talkscenes", 10) == 0) {
        uintptr_t v[16]; int n = 0; const char *q = buf + 10;
        while (n < 16 && q && *q) { char *end; unsigned long long x = strtoull(q, &end, 16); if (end == q) break; if (x) v[n++] = (uintptr_t)x; q = end; }
        g_talk_scene_n = 0;
        for (int i = 0; i < n; i++) g_talk_scenes[i] = v[i];
        g_talk_scene_n = n;
    } else if (strncmp(buf, "buddymenu", 9) == 0) {
        if (!g_buddymenu_at || GetTickCount64() - g_buddymenu_at > 3000) logf_("partner: the partner menu is open (a change there is a choice)");
        g_buddymenu_at = GetTickCount64();
    } else if (strncmp(buf, "trigbtn", 7) == 0) {
        trigbtn_cmd(buf + 7);
    } else if (strncmp(buf, "fcbcguard ", 10) == 0) {
        unsigned long long a = strtoull(buf + 10, NULL, 16);
        if (g_tg_ini) fcbcguard_cmd((uintptr_t)a);
    } else if (strcmp(buf, "traitscan") == 0) {
        trait_scan();
    } else if (strncmp(buf, "soundlog ", 9) == 0) {
        int sec = atoi(buf + 9);
        g_soundlog_from = GetTickCount64(); g_soundlog_n = 0;
        g_soundlog_until = sec > 0 ? g_soundlog_from + (ULONGLONG)sec * 1000 : 0;
        if (sec > 0) logf_("sound: logging Wwise events for %d s", sec);
    } else if (strncmp(buf, "solo ", 5) == 0) {
        LONG v = atoi(buf + 5) ? 1 : 0;
        if (InterlockedExchange(&g_solo, v) != v)
            logf_("%s", v ? "alone in the session: teleports are the game's own (no vote hold, no group teleport)"
                          : "someone else is in the session: teleport vote and group teleport are on again");
    } else if (strncmp(buf, "votepass", 8) == 0) {
        InterlockedExchange(&g_vote_pass, 1);
        logf_("teleport vote: passed, the next Mistle teleport goes through");
    } else if (strncmp(buf, "hbstart", 7) == 0) {
        g_hb_at = GetTickCount64();   // the guest has no teleport of his own, and his lock stuck the same way
        rec_window(85, "Home Base trip");
        logf_("hb: Home Base trip started by the host");
    } else if (sscanf(buf, "talkfn %llx", &a) == 1) {
        if (a && readable((uintptr_t)a + 0x18, 4)) { g_talk_name = *(int *)((uintptr_t)a + 0x18); logf_("talk: ProcessInputButtonEvent 0x%llX, name index %ld", a, g_talk_name); }
    } else if (sscanf(buf, "scenmgr %llx", &a) == 1) {
        if (g_scen_mgr != (uintptr_t)a) logf_("scene flags: scenario manager 0x%llX", a);
        g_scen_mgr = (uintptr_t)a;
    } else if (sscanf(buf, "vestmenuname %llu", &a) == 1) {
        LONG n = g_vest_menu_names_n, have = 0;
        for (LONG i = 0; i < n && i < VEST_MENU_N; i++) if (g_vest_menu_names[i] == (LONG)a) have = 1;
        if (!have && a > 0 && n < VEST_MENU_N) { g_vest_menu_names[n] = (LONG)a; InterlockedIncrement(&g_vest_menu_names_n); logf_("vestige: companion talk menu class name index %llu registered", a); }
    } else if (sscanf(buf, "restdlgname %llu", &a) == 1) {
        if (a > 0 && g_restdlg_name != (LONG)a) { g_restdlg_name = (LONG)a; logf_("vestige: the restoration confirm's dialog name index %llu", a); }
    } else if (sscanf(buf, "restname %llu", &a) == 1) {
        if (a > 0 && g_restore_name != (LONG)a) { g_restore_name = (LONG)a; logf_("vestige_keep: restoration screen class name index %llu", a); }
    } else if (strncmp(buf, "coop ", 5) == 0) {
        LONG on = buf[5] == '1', host = strstr(buf, "host") != NULL;
        if (on != g_coop_on || host != g_coop_host) logf_("co-op flag: %s", on ? (host ? "we host, guests here" : "we are a guest") : "alone");
        if (!on) { g_coop_since = 0; InterlockedExchange(&g_arrival_shown, 0); g_rsmem_at = 0; } else if (!g_coop_on || !g_coop_since) g_coop_since = GetTickCount64();
        g_coop_on = on; g_coop_host = host; g_coop_at = GetTickCount64();
    } else if (strncmp(buf, "restui ", 7) == 0) {
        LONG on = buf[7] == '1', host = strstr(buf, "host") != NULL;
        if (on != g_restui_on || host != g_restui_host) logf_("restoration list %s%s", on ? "open" : "closed", on ? (host ? " (we host, guests here)" : " (we are a guest)") : "");
        g_restui_on = on; g_restui_host = host; g_restui_at = GetTickCount64();
    } else if (strncmp(buf, "vmem ", 5) == 0) {
        // Restoration memory (2026-11-24 test): the memory is a deferred teleport of the host into its own area (and one back), with new
        // host characters; the guest stayed, fell and died both times. CoopProbe sees the host's driver start and sends this: the same
        // memory state as after a boss (relay memstart/memend: memory follow, respawn in the memory, his memory window) and a quiet group
        // teleport (guests held in the air, brought next to the host's new character; no Mistle animation, no loading-screen gate).
        // "vmem start [nofade]": memory state on + group teleport; "vmem tp": group teleport only (a teleport inside the memory or out of
        // it, CoopProbe decides by the destination level); "vmem end": memory state off
        if (strncmp(buf + 5, "start", 5) == 0) {
            int nofade = strstr(buf, "nofade") != NULL;
            relay_append("memstart");
            if (!(g_rsync_on && g_guest_restore)) { write_teleport_marker(nofade ? "start quiet nofade" : "start quiet"); InterlockedExchange(&g_tp_pending, 1); }
            logf_("vestige memory: the host enters the memory -> memory state on, guests follow like a group teleport%s", nofade ? " (no fade: a vote runs)" : "");
        } else if (strncmp(buf + 5, "tp", 2) == 0) {
            // (12-09 23:02) with restore_sync + guest_restore the guest restore already moves him (it put him beside the host at 27.1 s,
            // then this group teleport held him again, brought him a second time at 30.3 s and showed its loading screen)
            if (g_rsync_on && g_guest_restore) logf_("vestige memory: the host is teleported again -> no group teleport (restore_sync: the guest restore moves him)");
            else {
                write_teleport_marker("start quiet");
                InterlockedExchange(&g_tp_pending, 1);
                logf_("vestige memory: the host is teleported again -> guests follow like a group teleport");
            }
        } else if (strncmp(buf + 5, "end", 3) == 0) {
            relay_append("memend");
            logf_("vestige memory: the host left the memory -> memory state off");
        }
    } else if (sscanf(buf, "tpfreeobj %llx", &a) == 1) {
        // last resort for a pause token CoopProbe could not withdraw: make that issuer's keys stale (as a leaving guest does)
        if (readable((uintptr_t)a + 0xC, 4)) {
            int want = *(int *)((uintptr_t)a + 0xC);
            uintptr_t drivers[TP_MAX]; int guest_idx[TP_MAX], nd = 0, ng = 0, freed = 0;
            if (tp_read_info(drivers, &nd, guest_idx, &ng)) {
                for (int d = 0; d < nd; d++) {
                    uintptr_t drv = drivers[d];
                    if (!readable(drv + 0x100, 0x48)) continue;
                    uintptr_t data = *(uintptr_t *)(drv + 0x110);
                    int num = *(int *)(drv + 0x118);
                    for (int i = 0; i < num && i < 64; i++) {
                        uintptr_t e = data + (uintptr_t)i * 0x18;
                        if (!readable(e, 0x18)) break;
                        if (*(int *)e == want) { *(int *)e = -1; freed++; }
                    }
                }
            }
            logf_("tp: pause keys of object 0x%llX (index %d) made stale: %d", a, want, freed);
        }
    } else if (strncmp(buf, "memskip", 7) == 0) {
        mem_held_release("the memory vote did not pass");
    } else if (sscanf(buf, "vestmenu %llx", &a) == 1) {
        int have = 0;
        LONG n = g_vest_menu_n; if (n > VEST_MENU_N) n = VEST_MENU_N;
        for (LONG i = 0; i < n; i++) if (g_vest_menu_cls[i] == (uintptr_t)a) have = 1;
        if (!have && a) {
            static LONG writes;
            g_vest_menu_cls[writes % VEST_MENU_N] = (uintptr_t)a;   // a ring: a class loaded again at a new address replaces the oldest
            writes++;
            if (g_vest_menu_n < VEST_MENU_N) InterlockedIncrement(&g_vest_menu_n);
            logf_("vestige: companion talk menu class 0x%llX registered", a);
        }
    } else if (sscanf(buf, "restclass %llx", &a) == 1) {
        g_restore_class = (uintptr_t)a;
        logf_("vestige_keep: BP_BCRestorationUIComponent_C class = 0x%llX", a);
    } else if (sscanf(buf, "menuclass %llx", &a) == 1) {
        g_menu_class = (uintptr_t)a;
        logf_("vestige_menu: WDT_CheckpointMenu_C class = 0x%llX", a);
    } else if (strncmp(buf, "replay", 6) == 0) {
        if (g_vetoed_kind) { InterlockedExchange(&g_replay_pending, 1); logf_("replay requested (sm 0x%p)", g_vetoed_sm); }
        else logf_("replay requested, but nothing was vetoed");
    } else {
        logf_("unknown command: %s", buf);
    }
}

static void read_settings(void) {
    // (12-10, first test with a friend) the kit's ini has grown to ~5.3 KB with its notes: a 4 KB read missed every switch after
    // byte 4095 (guest_save, crash_watch, save_identity_guard, net_rate_boost, unstuck_key ...). Read once at start: a static buffer.
    static char buf[32768];
    int have_ini = read_small_file("CoopNative.ini", buf, sizeof buf);
    // Prototype (2026-11-25): ONE ini for both players. The host-only switches act only while we are not a guest in a session, the
    // guest-only ones only while we are (CoopNative.role, written by CoopProbe) - the same as the two tested inis.
    int as_guest = in_session_as_guest();
    LONG veto = have_ini && strstr(buf, "veto_endcoop=1") != NULL;
    if (InterlockedExchange(&g_veto_enabled, veto) != veto) logf_("setting veto_endcoop = %ld", veto);
    LONG vest = have_ini && (strstr(buf, "vestige_menu=1") != NULL || strstr(buf, "teleport_vote=1") != NULL);   // the vote: the guest's Teleport entry too
    if (InterlockedExchange(&g_vestige_enabled, vest) != vest) logf_("setting vestige_menu = %ld", vest);
    LONG relay = have_ini && !as_guest && strstr(buf, "levelup_relay=1") != NULL;
    if (InterlockedExchange(&g_levelup_relay, relay) != relay) logf_("setting levelup_relay = %ld", relay);
    LONG gtp = have_ini && !as_guest && strstr(buf, "group_teleport=1") != NULL;
    {
        int n = 0;
        const char *p = have_ini ? strstr(buf, "teleport_skip_fields=") : NULL;
        if (p) {
            p += strlen("teleport_skip_fields=");
            while (n < 16) {
                char *end;
                long v = strtol(p, &end, 10);
                if (end == p) break;
                g_skip_fields[n++] = (int)v;
                p = end;
                if (*p != ',') break;
                p++;
            }
        }
        if (n != g_skip_n) logf_("setting teleport_skip_fields: %d destination(s)", n);
        g_skip_n = n;
    }
    if (InterlockedExchange(&g_group_teleport, gtp) != gtp) logf_("setting group_teleport = %ld", gtp);
    LONG vkeep = have_ini && strstr(buf, "vestige_keep=1") != NULL;
    if (InterlockedExchange(&g_vestige_keep, vkeep) != vkeep) logf_("setting vestige_keep = %ld", vkeep);
    LONG gmb = have_ini && strstr(buf, "guest_memory_block=1") != NULL;
    if (InterlockedExchange(&g_guest_mem_block, gmb) != gmb) logf_("setting guest_memory_block = %ld", gmb);
    LONG mst = !(have_ini && strstr(buf, "memory_start_teleport=0") != NULL);
    if (InterlockedExchange(&g_memstart_tp, mst) != mst) logf_("setting memory_start_teleport = %ld", mst);
    LONG pov = !(have_ini && strstr(buf, "outro_partner_override=0") != NULL);
    if (InterlockedExchange(&g_partner_override, pov) != pov) logf_("setting outro_partner_override = %ld", pov);
    LONG swt = !(have_ini && strstr(buf, "scene_start_wait=0") != NULL);
    if (InterlockedExchange(&g_scene_wait, swt) != swt) logf_("setting scene_start_wait = %ld", swt);
    LONG gout = have_ini && as_guest && strstr(buf, "guest_outro=1") != NULL;
    if (InterlockedExchange(&g_guest_outro, gout) != gout) logf_("setting guest_outro = %ld", gout);
    g_layout_random = have_ini && strstr(buf, "layout_fixed=0") != NULL;
    LONG kout = have_ini && strstr(buf, "keep_outro=1") != NULL;
    if (InterlockedExchange(&g_keep_outro, kout) != kout) logf_("setting keep_outro = %ld", kout);
    LONG tpl = have_ini && strstr(buf, "tp_loading=1") != NULL;
    if (InterlockedExchange(&g_tp_loading, tpl) != tpl) logf_("setting tp_loading = %ld", tpl);
    LONG ffree = have_ini && strstr(buf, "fog_free=1") != NULL;
    if (InterlockedExchange(&g_fog_free, ffree) != ffree) logf_("setting fog_free = %ld", ffree);
    LONG grest = have_ini && as_guest && strstr(buf, "guest_rest=1") != NULL;
    if (InterlockedExchange(&g_guest_rest, grest) != grest) logf_("setting guest_rest = %ld", grest);
    LONG gdoor = have_ini && as_guest && strstr(buf, "guest_doors=1") != NULL;
    if (InterlockedExchange(&g_guest_doors, gdoor) != gdoor) logf_("setting guest_doors = %ld", gdoor);
    LONG pvote = have_ini && strstr(buf, "partner_vote=1") != NULL;
    LONG gsps = have_ini && as_guest && strstr(buf, "guest_story_partner_skip=1") != NULL;
    LONG gfd = have_ini && as_guest && strstr(buf, "guest_flow_dedupe=1") != NULL;
    LONG ckp = have_ini && strstr(buf, "coop_keep=1") != NULL;
    LONG gsb = have_ini && as_guest && strstr(buf, "guest_skip_bc_scene=1") != NULL;
    LONG mss = have_ini && strstr(buf, "memory_solo_setup=1") != NULL;
    LONG grs = have_ini && !as_guest && strstr(buf, "guest_restore=1") != NULL;
    if (InterlockedExchange(&g_guest_restore, grs) != grs) logf_("setting guest_restore = %ld", grs);
    LONG grt = have_ini && !as_guest && strstr(buf, "guest_restore_together=1") != NULL;
    if (InterlockedExchange(&g_gr_together, grt) != grt) logf_("setting guest_restore_together = %ld", grt);
    LONG qar = have_ini && strstr(buf, "quiet_arrival=1") != NULL;
    if (InterlockedExchange(&g_quiet_arrival, qar) != qar) logf_("setting quiet_arrival = %ld", qar);
    LONG hag = !(have_ini && strstr(buf, "host_actor_guard=0") != NULL);
    if (InterlockedExchange(&g_host_guard, hag) != hag) logf_("setting host_actor_guard = %ld", hag);
    LONG arr = have_ini && strstr(buf, "arrival_sync=1") != NULL;
    if (InterlockedExchange(&g_arr_on, arr) != arr) {
        logf_("setting arrival_sync = %ld", arr);
        if (arr) {   // a crashed session's files must not read as "ready"
            char ap[MAX_PATH + 32]; snprintf(ap, sizeof ap, "%sCoopNative.arrive", g_dir); DeleteFileA(ap);
            arr_go_clear();
        }
    }
    LONG bco = !(have_ini && strstr(buf, "bc_order_wait=0") != NULL);
    if (InterlockedExchange(&g_bc_order, bco) != bco) logf_("setting bc_order_wait = %ld", bco);
    LONG gwh = !(have_ini && strstr(buf, "guest_wait_host_move=0") != NULL);
    if (InterlockedExchange(&g_gw_host, gwh) != gwh) logf_("setting guest_wait_host_move = %ld", gwh);
    LONG ifg = !(have_ini && strstr(buf, "iface_guard=0") != NULL);
    if (InterlockedExchange(&g_iface_guard, ifg) != ifg) logf_("setting iface_guard = %ld", ifg);
    if (InterlockedExchange(&g_mem_solo, mss) != mss) logf_("setting memory_solo_setup = %ld", mss);
    if (InterlockedExchange(&g_guest_skip_bc, gsb) != gsb) logf_("setting guest_skip_bc_scene = %ld", gsb);
    if (InterlockedExchange(&g_coop_keep, ckp) != ckp) logf_("setting coop_keep = %ld", ckp);
    if (InterlockedExchange(&g_guest_flow_dedupe, gfd) != gfd) logf_("setting guest_flow_dedupe = %ld", gfd);
    if (InterlockedExchange(&g_guest_story_partner_skip, gsps) != gsps) logf_("setting guest_story_partner_skip = %ld", gsps);
    if (InterlockedExchange(&g_partner_vote, pvote) != pvote) logf_("setting partner_vote = %ld", pvote);
    LONG grel = have_ini && as_guest && strstr(buf, "guest_releasers=1") != NULL;
    if (InterlockedExchange(&g_guest_releasers, grel) != grel) logf_("setting guest_releasers = %ld", grel);
    LONG gmis = have_ini && as_guest && strstr(buf, "guest_mistles=1") != NULL;
    if (InterlockedExchange(&g_guest_mistles, gmis) != gmis) logf_("setting guest_mistles = %ld", gmis);
    LONG gme = have_ini && strstr(buf, "guest_memory=1") != NULL;
    if (InterlockedExchange(&g_guest_mem, gme) != gme) logf_("setting guest_memory = %ld", gme);
    LONG rsy = have_ini && strstr(buf, "restore_sync=1") != NULL;
    if (InterlockedExchange(&g_rsync_on, rsy) != rsy) logf_("setting restore_sync = %ld", rsy);
    LONG vvc = have_ini && strstr(buf, "vestige_vote_confirm=1") != NULL;
    if (InterlockedExchange(&g_vest_vote_confirm, vvc) != vvc) logf_("setting vestige_vote_confirm = %ld", vvc);
    LONG gbt = !(have_ini && strstr(buf, "guest_buttons=0") != NULL);
    if (InterlockedExchange(&g_guest_buttons, gbt) != gbt) logf_("setting guest_buttons = %ld", gbt);
    LONG pgc = !(have_ini && strstr(buf, "party_guest_check=0") != NULL);
    if (InterlockedExchange(&g_party_guest_check, pgc) != pgc) logf_("setting party_guest_check = %ld", pgc);
    LONG gtalk = have_ini && as_guest && strstr(buf, "guest_talk_prompt=1") != NULL;
    if (InterlockedExchange(&g_guest_talk_prompt, gtalk) != gtalk) logf_("setting guest_talk_prompt = %ld", gtalk);
    LONG rest = have_ini && strstr(buf, "rest_in_coop=1") != NULL;
    if (InterlockedExchange(&g_rest_in_coop, rest) != rest) logf_("setting rest_in_coop = %ld", rest);
    LONG win = read_small_file("CoopNative.flags", buf, sizeof buf) && buf[0] == '1';
    if (InterlockedExchange(&g_spectate_window, win) != win) logf_("spectate window (from Lua) = %ld", win);
}

// Returns 1 hooked, 0 not executable yet (retry later), -1 refused for good. Every address is hard-coded for Code Vein
// 1.53.93354 (exe SHA-256 8fa550fe...); the first 16 bytes must match what was measured there, or the hook is skipped, so a
// different build (e.g. on another player's PC) cannot get a patch at the wrong place.
// Startup batching (session 10): MH_EnableHook pauses all game threads each time (~0.1 s per hook, ~7 s for the startup set);
// during the startup set the hooks are only created, then enabled together with MH_EnableHook(MH_ALL_HOOKS).
static int g_hook_batch;
static int g_diag_hooks;

// ---- Piano (2026-11-07) ----
// BP_SittingPianoChair_Camera: 13 keys, D4..B5 (actions Trigger_L2, Trigger_L1, Direction_Left, Direction_Up, Direction_Right, FaceButton_Left, FaceButton_Top,
// Decide, Trigger_R1, Trigger_R2, Direction_Down, Trigger_L3, Trigger_R3). A press sets Is<key>Down; the camera's tick runs PlayingPianoFunc, which for the key
// (or two keys) pressed sets PoseChise (1..91, the hand pose: a BlendListByInt in ABP_ScenarioChara_SittingPianoChair) on the pianist's animation and posts
// SE_PIANO_KEY_<note>_Play on the camera's AkComponent ("Ak"). All of it on one PC only.
// Relay: UAkComponent::PostAkEvent (impl stub 0x14298F1E0; the exec thunk 0x14299BA40 calls it with this, event, FString*) is hooked. While we sit at the
// piano ("rec 1") the notes of one engine frame are one press: CoopNative.pianoout ("id ms mask"), sent by CoopProbe. Incoming presses (CoopNative.pianoin,
// "p <ms/4 mod 2048> <mask>"; from the guest straight from Server_AddExp kind 12) are played with their spacing kept, 150 ms behind, on our own piano camera's
// AkComponent, and PoseChise is set on our copy of the pianist. The guest's camera never gets his input (no possession), so for him ("keys 1") the keys of the
// 13 actions are read here (keyboard, mouse, XInput pads; only while the game window has focus), played on our side the same way and sent.
#define ADDR_AK_POST_IMPL 0x14298F1E0ULL
#define PN_BUFFER_MS 350   // presses leave every 200 ms (CoopProbe probe loop) plus the network
typedef int32_t (*akpost_fn)(void *comp, void *event, void *name);
static akpost_fn g_orig_akpost;
static const uint8_t g_pn_pose[13][13] = {
    {1,14,15,16,17,18,19,20,21,22,23,24,25},
    {14,2,26,27,28,29,30,31,32,33,34,35,36},
    {15,26,3,37,38,39,40,41,42,43,44,45,46},
    {16,27,37,4,47,48,49,50,51,52,53,54,55},
    {17,28,38,47,5,56,57,58,59,60,61,62,63},
    {18,29,39,48,56,6,64,65,66,67,68,69,70},
    {19,30,40,49,57,64,7,71,72,73,74,75,76},
    {20,31,41,50,58,65,71,8,77,78,79,80,81},
    {21,32,42,51,59,66,72,77,9,82,83,84,85},
    {22,33,43,52,60,67,73,78,82,10,86,87,88},
    {23,34,44,53,61,68,74,79,83,86,11,89,90},
    {24,35,45,54,62,69,75,80,84,87,89,12,91},
    {25,36,46,55,63,70,76,81,85,88,90,91,13}
};
static const char *g_pn_note[13] = {"D4", "E4", "F4", "G4", "A4", "B4", "C5", "D5", "E5", "F5", "G5", "A5", "B5"};
static volatile uintptr_t g_pn_ak, g_pn_ak_vt, g_pn_ev[13], g_pn_cls, g_pn_ranim, g_pn_ranim_vt, g_pn_manim, g_pn_manim_vt;
static volatile LONG g_pn_off, g_pn_rec, g_pn_keys, g_pn_have, g_pn_cs_ok, g_pn_logs;
static CRITICAL_SECTION g_pn_cs;
// keys per action: type << 16 | value. 1 = virtual key, 2 = XInput button bits, 3 = left trigger, 4 = right trigger
static volatile uint32_t g_pn_key[13][6];
static volatile LONG g_pn_nkey[13];
typedef struct { LONG id; uint32_t ms; uint16_t mask; LONG64 tick; } pn_rec_t;
static pn_rec_t g_pn_out[64];
static LONG g_pn_out_n;
static volatile LONG g_pn_out_dirty;
typedef struct { ULONGLONG due; uint16_t mask; uint8_t local; ULONGLONG arrived; } pn_due_t;
static pn_due_t g_pn_q[64];
static volatile LONG g_pn_qn;
static ULONGLONG g_pn_in_last;
static LONG64 g_pn_in_T, g_pn_in_off;
static int g_pn_in_have;
static uint8_t g_pn_empty[16];
static int pn_log(void) { LONG n = InterlockedIncrement(&g_pn_logs); return n <= 80 || n % 50 == 0; }
// 11-07 20:52: our own notes (80 lines) used up the counter and the other player's never showed: each kind counts on its own
static volatile LONG g_pn_logs_play;
static int pn_log_play(void) { LONG n = InterlockedIncrement(&g_pn_logs_play); return n <= 80 || n % 50 == 0; }
static void pn_notes(uint16_t mask, char *out, size_t n) {
    size_t k = 0; out[0] = 0;
    for (int i = 0; i < 13 && k + 4 < n; i++) if (mask & (1 << i)) k += snprintf(out + k, n - k, "%s%s", k ? "+" : "", g_pn_note[i]);
}
static int pn_pose_of(uint16_t mask) {
    int a = -1, b = -1;
    for (int i = 0; i < 13; i++) if (mask & (1 << i)) { if (a < 0) a = i; else if (b < 0) b = i; }
    if (a < 0) return 0;
    return g_pn_pose[a][b < 0 ? a : b];
}
// a press of ours, to send. From the hook: the notes of one engine frame are one press (it is complete once the frame is over).
static void pn_record(uint16_t mask, int from_hook) {
    if (!g_pn_cs_ok) return;
    EnterCriticalSection(&g_pn_cs);
    LONG64 t = g_engine_ticks;
    pn_rec_t *last = g_pn_out_n > 0 ? &g_pn_out[(g_pn_out_n - 1) & 63] : NULL;
    if (from_hook && last && last->tick == t) last->mask |= mask;
    else {
        pn_rec_t *r = &g_pn_out[g_pn_out_n & 63];
        r->id = g_pn_out_n + 1; r->ms = (uint32_t)GetTickCount64(); r->mask = mask; r->tick = from_hook ? t : -1;
        g_pn_out_n++;
    }
    InterlockedExchange(&g_pn_out_dirty, 1);
    LeaveCriticalSection(&g_pn_cs);
}
static int32_t detour_akpost(void *comp, void *event, void *name) {
    if (g_pn_rec && !g_pn_keys && g_pn_have && event) {
        for (int i = 0; i < 13; i++) if (g_pn_ev[i] == (uintptr_t)event) {
            pn_record((uint16_t)(1 << i), 1);
            if (pn_log()) logf_("piano: our camera plays %s (component 0x%llX)", g_pn_note[i], (unsigned long long)(uintptr_t)comp);
            break;
        }
    }
    return g_orig_akpost(comp, event, name);
}
static void pn_schedule(ULONGLONG due, uint16_t mask, int local, ULONGLONG arrived) {
    if (!g_pn_cs_ok) return;
    EnterCriticalSection(&g_pn_cs);
    if (g_pn_qn < 64) { pn_due_t *q = &g_pn_q[g_pn_qn]; q->due = due; q->mask = mask; q->local = (uint8_t)local; q->arrived = arrived; g_pn_qn++; }
    LeaveCriticalSection(&g_pn_cs);
}
// game thread
static void pn_play(const pn_due_t *q) {
    uintptr_t ak = g_pn_ak;
    int ok = g_pn_have && ak && readable(ak, 8) && *(uintptr_t *)ak == g_pn_ak_vt, n = 0;
    akpost_fn post = g_orig_akpost ? g_orig_akpost : (akpost_fn)ADDR_AK_POST_IMPL;
    if (ok) for (int i = 0; i < 13; i++) if (q->mask & (1 << i)) {
        uintptr_t ev = g_pn_ev[i];
        if (ev && readable(ev, 0x28)) { post((void *)ak, (void *)ev, g_pn_empty); n++; }
    }
    uintptr_t a = q->local ? g_pn_manim : g_pn_ranim, vt = q->local ? g_pn_manim_vt : g_pn_ranim_vt;
    LONG off = g_pn_off;
    int pose = pn_pose_of(q->mask), posed = 0;
    if (a && off > 0x28 && off < 0x40000 && readable(a, (size_t)off + 4) && *(uintptr_t *)a == vt && *(uintptr_t *)(a + 0x10) == g_pn_cls) {
        *(int32_t *)(a + off) = pose; posed = 1;
    }
    if (pn_log_play()) {
        char nb[64]; pn_notes(q->mask, nb, sizeof nb);
        logf_("piano: %s %s (%d note%s), pose %d %s", q->local ? "our key" : "the other player:", nb, n, n == 1 ? "" : "s", pose,
              posed ? "set" : (a ? "NOT set (animation gone or no offset)" : "(no animation)"));
        if (!q->local && q->arrived) logf_("piano: ... %llu ms after it came in", (unsigned long long)(GetTickCount64() - q->arrived));
    }
    if (!ok) { static LONG warned; if (InterlockedIncrement(&warned) <= 5) logf_("piano: no piano component to play on (have %ld, 0x%llX)", g_pn_have, (unsigned long long)ak); }
    // 11-09: "his hands do not move" with the pose set: the camera also flips IsPianoPlay / IsPianoPlay2 (they are bit fields in the animation, so Lua sets them):
    // CoopNative.pianofx "r <mask>" = the other player's press, "l <mask>" = ours (guest)
    {
        char fp[MAX_PATH + 32];
        snprintf(fp, sizeof fp, "%sCoopNative.pianofx", g_dir);
        FILE *ff = fopen(fp, "a");
        if (ff) { fprintf(ff, "%c %u\n", q->local ? 'l' : 'r', (unsigned)q->mask); fclose(ff); }
    }
}
static void pn_game_thread(void) {
    if (!g_pn_cs_ok || !g_pn_qn) return;
    ULONGLONG now = GetTickCount64();
    pn_due_t run[16]; int nr = 0;
    EnterCriticalSection(&g_pn_cs);
    int k = 0;
    for (int i = 0; i < g_pn_qn; i++) {
        if (g_pn_q[i].due <= now && nr < 16) run[nr++] = g_pn_q[i];
        else g_pn_q[k++] = g_pn_q[i];
    }
    g_pn_qn = k;
    LeaveCriticalSection(&g_pn_cs);
    for (int i = 0; i < nr; i++) pn_play(&run[i]);
}
// incoming press (piano thread): keep the sender's spacing, PN_BUFFER_MS behind; a pause of 4 s starts over
static void pn_incoming(int t4, uint16_t mask) {
    ULONGLONG now = GetTickCount64();
    LONG64 T;
    if (!g_pn_in_have || now - g_pn_in_last > 4000) {
        T = t4; g_pn_in_off = (LONG64)now + PN_BUFFER_MS - T * 4; g_pn_in_have = 1;
    } else {
        int d = (t4 - (int)(g_pn_in_T & 2047) + 2048) & 2047;
        if (d > 1800) d = 0;
        T = g_pn_in_T + d;
    }
    g_pn_in_T = T; g_pn_in_last = now;
    LONG64 due = T * 4 + g_pn_in_off;
    if (due < (LONG64)now) { g_pn_in_off += (LONG64)now - due; due = (LONG64)now; }
    pn_schedule((ULONGLONG)due, mask, 0, now);
}
// host: from the guest's Server_AddExp (game thread)
static void pn_in_append(int data) {
    char p[MAX_PATH + 32];
    snprintf(p, sizeof p, "%sCoopNative.pianoin", g_dir);
    FILE *f = fopen(p, "a");
    if (f) { fprintf(f, "p %d %d\n", (data / 8192) & 2047, data & 8191); fclose(f); }
}
static void pn_take_in(void) {
    char p[MAX_PATH + 32], q[MAX_PATH + 40];
    snprintf(p, sizeof p, "%sCoopNative.pianoin", g_dir);
    if (GetFileAttributesA(p) == INVALID_FILE_ATTRIBUTES) return;
    snprintf(q, sizeof q, "%sCoopNative.pianoin.take", g_dir);
    DeleteFileA(q);
    if (!MoveFileA(p, q)) return;   // still open by its writer: next time
    FILE *f = fopen(q, "r");
    if (!f) return;
    char line[64]; int t4, m, n = 0;
    while (fgets(line, sizeof line, f)) if (sscanf(line, "p %d %d", &t4, &m) == 2) { pn_incoming(t4 & 2047, (uint16_t)(m & 0x1FFF)); n++; }
    fclose(f); DeleteFileA(q);
    static LONG logs;
    if (n && InterlockedIncrement(&logs) <= 10) logf_("piano: %d press(es) came in", n);
}
static void pn_write_out(void) {
    if (!g_pn_out_dirty || !g_pn_cs_ok) return;
    char buf[32 * 40]; size_t len = 0; int pending = 0;
    EnterCriticalSection(&g_pn_cs);
    LONG64 t = g_engine_ticks;
    LONG n = g_pn_out_n;
    for (LONG id = n > 32 ? n - 31 : 1; id <= n; id++) {
        pn_rec_t *r = &g_pn_out[(id - 1) & 63];
        if (r->tick >= 0 && r->tick == t) { pending = 1; break; }
        len += (size_t)snprintf(buf + len, sizeof buf - len, "%ld %lu %u\n", r->id, (unsigned long)r->ms, (unsigned)r->mask);
    }
    if (!pending) InterlockedExchange(&g_pn_out_dirty, 0);
    LeaveCriticalSection(&g_pn_cs);
    char p[MAX_PATH + 32], tmp[MAX_PATH + 40];
    snprintf(p, sizeof p, "%sCoopNative.pianoout", g_dir);
    snprintf(tmp, sizeof tmp, "%sCoopNative.pianoout.tmp", g_dir);
    FILE *f = fopen(tmp, "w");
    if (!f) { InterlockedExchange(&g_pn_out_dirty, 1); return; }
    fwrite(buf, 1, len, f); fclose(f);
    if (!MoveFileExA(tmp, p, MOVEFILE_REPLACE_EXISTING)) InterlockedExchange(&g_pn_out_dirty, 1);   // being read: next time
}
typedef struct { DWORD packet; WORD buttons; BYTE lt, rt; SHORT lx, ly, rx, ry; } pn_xstate;
typedef DWORD (WINAPI *pn_xget_fn)(DWORD, pn_xstate *);
static pn_xget_fn g_pn_xget;
static int g_pn_kactive;   // piano thread only: the key poll runs (its first round only takes what is already held)
static uint32_t pn_keycode(const char *k) {
    static const struct { const char *n; uint32_t c; } T[] = {
        {"Up", 0x10000 | VK_UP}, {"Down", 0x10000 | VK_DOWN}, {"Left", 0x10000 | VK_LEFT}, {"Right", 0x10000 | VK_RIGHT},
        {"Enter", 0x10000 | VK_RETURN}, {"SpaceBar", 0x10000 | VK_SPACE}, {"BackSpace", 0x10000 | VK_BACK}, {"Tab", 0x10000 | VK_TAB},
        {"Escape", 0x10000 | VK_ESCAPE}, {"LeftShift", 0x10000 | VK_LSHIFT}, {"RightShift", 0x10000 | VK_RSHIFT},
        {"LeftControl", 0x10000 | VK_LCONTROL}, {"RightControl", 0x10000 | VK_RCONTROL}, {"LeftAlt", 0x10000 | VK_LMENU}, {"RightAlt", 0x10000 | VK_RMENU},
        {"CapsLock", 0x10000 | VK_CAPITAL}, {"Insert", 0x10000 | VK_INSERT}, {"Delete", 0x10000 | VK_DELETE}, {"Home", 0x10000 | VK_HOME},
        {"End", 0x10000 | VK_END}, {"PageUp", 0x10000 | VK_PRIOR}, {"PageDown", 0x10000 | VK_NEXT},
        {"Zero", 0x10000 | '0'}, {"One", 0x10000 | '1'}, {"Two", 0x10000 | '2'}, {"Three", 0x10000 | '3'}, {"Four", 0x10000 | '4'},
        {"Five", 0x10000 | '5'}, {"Six", 0x10000 | '6'}, {"Seven", 0x10000 | '7'}, {"Eight", 0x10000 | '8'}, {"Nine", 0x10000 | '9'},
        {"NumPadZero", 0x10000 | VK_NUMPAD0}, {"NumPadOne", 0x10000 | VK_NUMPAD1}, {"NumPadTwo", 0x10000 | VK_NUMPAD2}, {"NumPadThree", 0x10000 | VK_NUMPAD3},
        {"NumPadFour", 0x10000 | VK_NUMPAD4}, {"NumPadFive", 0x10000 | VK_NUMPAD5}, {"NumPadSix", 0x10000 | VK_NUMPAD6}, {"NumPadSeven", 0x10000 | VK_NUMPAD7},
        {"NumPadEight", 0x10000 | VK_NUMPAD8}, {"NumPadNine", 0x10000 | VK_NUMPAD9}, {"Multiply", 0x10000 | VK_MULTIPLY}, {"Add", 0x10000 | VK_ADD},
        {"Subtract", 0x10000 | VK_SUBTRACT}, {"Decimal", 0x10000 | VK_DECIMAL}, {"Divide", 0x10000 | VK_DIVIDE},
        {"Semicolon", 0x10000 | VK_OEM_1}, {"Equals", 0x10000 | VK_OEM_PLUS}, {"Comma", 0x10000 | VK_OEM_COMMA}, {"Hyphen", 0x10000 | VK_OEM_MINUS},
        {"Underscore", 0x10000 | VK_OEM_MINUS}, {"Period", 0x10000 | VK_OEM_PERIOD}, {"Slash", 0x10000 | VK_OEM_2}, {"Tilde", 0x10000 | VK_OEM_3},
        {"LeftBracket", 0x10000 | VK_OEM_4}, {"Backslash", 0x10000 | VK_OEM_5}, {"RightBracket", 0x10000 | VK_OEM_6}, {"Apostrophe", 0x10000 | VK_OEM_7},
        {"LeftMouseButton", 0x10000 | VK_LBUTTON}, {"RightMouseButton", 0x10000 | VK_RBUTTON}, {"MiddleMouseButton", 0x10000 | VK_MBUTTON},
        {"ThumbMouseButton", 0x10000 | VK_XBUTTON1}, {"ThumbMouseButton2", 0x10000 | VK_XBUTTON2},
        {"Gamepad_DPad_Up", 0x20000 | 0x0001}, {"Gamepad_DPad_Down", 0x20000 | 0x0002}, {"Gamepad_DPad_Left", 0x20000 | 0x0004},
        {"Gamepad_DPad_Right", 0x20000 | 0x0008}, {"Gamepad_Special_Right", 0x20000 | 0x0010}, {"Gamepad_Special_Left", 0x20000 | 0x0020},
        {"Gamepad_LeftThumbstick", 0x20000 | 0x0040}, {"Gamepad_RightThumbstick", 0x20000 | 0x0080}, {"Gamepad_LeftShoulder", 0x20000 | 0x0100},
        {"Gamepad_RightShoulder", 0x20000 | 0x0200}, {"Gamepad_FaceButton_Bottom", 0x20000 | 0x1000}, {"Gamepad_FaceButton_Right", 0x20000 | 0x2000},
        {"Gamepad_FaceButton_Left", 0x20000 | 0x4000}, {"Gamepad_FaceButton_Top", 0x20000 | 0x8000},
        {"Gamepad_LeftTrigger", 0x30000}, {"Gamepad_RightTrigger", 0x40000},
    };
    if (k[0] >= 'A' && k[0] <= 'Z' && k[1] == 0) return 0x10000 | (uint32_t)k[0];
    if (k[0] == 'F' && k[1] >= '1' && k[1] <= '9' && (k[2] == 0 || (k[2] >= '0' && k[2] <= '2' && k[3] == 0))) {
        int n = atoi(k + 1);
        if (n >= 1 && n <= 12) return 0x10000 | (uint32_t)(VK_F1 + n - 1);
    }
    for (size_t i = 0; i < sizeof T / sizeof T[0]; i++) if (strcmp(T[i].n, k) == 0) return T[i].c;
    return 0;
}
static void pn_keys_poll(void) {
    static uint16_t was, pend; static ULONGLONG pend_at, scan_at; static int pads[4];
    ULONGLONG now = GetTickCount64();
    HWND fg = GetForegroundWindow(); DWORD pid = 0;
    if (fg) GetWindowThreadProcessId(fg, &pid);
    int focus = pid == GetCurrentProcessId();
    WORD btn = 0; BYTE lt = 0, rt = 0;
    if (focus && g_pn_xget) {
        if (!g_pn_kactive || now - scan_at > 3000) {
            scan_at = now;
            for (int i = 0; i < 4; i++) { pn_xstate s; pads[i] = g_pn_xget((DWORD)i, &s) == 0; }
        }
        for (int i = 0; i < 4; i++) if (pads[i]) {
            pn_xstate s;
            if (g_pn_xget((DWORD)i, &s) == 0) { btn |= s.buttons; if (s.lt > lt) lt = s.lt; if (s.rt > rt) rt = s.rt; } else pads[i] = 0;
        }
    }
    uint16_t down = 0;
    if (focus) for (int a = 0; a < 13; a++) {
        LONG nk = g_pn_nkey[a];
        for (LONG k = 0; k < nk && k < 6; k++) {
            uint32_t c = g_pn_key[a][k], v = c & 0xFFFF; int d = 0;
            switch (c >> 16) {
            case 1: d = (GetAsyncKeyState((int)v) & 0x8000) != 0; break;
            case 2: d = (btn & v) != 0; break;
            case 3: d = lt > 60; break;
            case 4: d = rt > 60; break;
            }
            if (d) { down |= (uint16_t)(1 << a); break; }
        }
    }
    if (!g_pn_kactive) { g_pn_kactive = 1; was = down; pend = 0; logf_("piano: reading our keys (%s, XInput %s)", focus ? "window has focus" : "window not in front", g_pn_xget ? "there" : "missing"); return; }
    uint16_t edge = down & (uint16_t)~was; was = down;
    if (edge) { if (!pend) pend_at = now; pend |= edge; }
    int bits = 0;
    for (int i = 0; i < 13; i++) if (pend & (1 << i)) bits++;
    // two keys within 25 ms are one chord, like two in one frame for the camera
    if (pend && (bits >= 2 || now - pend_at >= 25)) {
        while (pend) {
            uint16_t m = 0; int got = 0;
            for (int i = 0; i < 13 && got < 2; i++) if (pend & (1 << i)) { m |= (uint16_t)(1 << i); got++; }
            pend &= (uint16_t)~m;
            pn_schedule(now, m, 1, 0);
            pn_record(m, 0);
        }
    }
}
static DWORD WINAPI pn_thread(LPVOID unused) {
    (void)unused;
    // 11-09 20:33: pianoout from the last run kept ids up to 60; this run's presses 1..60 were taken for "already sent" (about 15 s of playing never left the PC)
    {
        static const char *stale[] = { "CoopNative.pianoout", "CoopNative.pianoin", "CoopNative.pianofx", "CoopNative.piano" };
        for (int i = 0; i < 4; i++) {
            char sp[MAX_PATH + 40];
            snprintf(sp, sizeof sp, "%s%s", g_dir, stale[i]);
            DeleteFileA(sp);
        }
    }
    HMODULE x = LoadLibraryA("xinput1_4.dll");
    if (!x) x = LoadLibraryA("xinput9_1_0.dll");
    if (x) g_pn_xget = (pn_xget_fn)GetProcAddress(x, "XInputGetState");
    logf_("piano: thread up (XInput %s)", g_pn_xget ? "found" : "missing");
    ULONGLONG last_in = 0, last_out = 0;
    for (;;) {
        ULONGLONG now = GetTickCount64();
        int busy = g_pn_keys || g_pn_rec || g_pn_qn || (g_pn_in_have && now - g_pn_in_last < 15000);
        Sleep(busy ? 4 : 50);
        now = GetTickCount64();
        if (g_pn_keys) pn_keys_poll();
        else g_pn_kactive = 0;
        if (now - last_in >= (ULONGLONG)(busy ? 8 : 50)) { last_in = now; pn_take_in(); }
        if (now - last_out >= 15) { last_out = now; pn_write_out(); }
    }
    return 0;
}
// (12-01, owner: "a debugging option/unstuck button for the guest/host to respawn the guest character beside the host by pressing one
// of the function buttons ... useful in the early stages of its release") unstuck_key in CoopNative.ini (written from
// seamless_coop_settings.ini; key names as for the piano: F1..F12, A..Z, Gamepad_* ..., several joined with + are pressed together):
// the key going down while OUR window is in front writes CoopNative.unstuck, and CoopProbe does the rest (the guest asks the host, the
// host moves him). Read here and not with UE4SS's key binds: those only look at the class of the window in front, so with two games on
// one PC both would react.
// (12-31, owner: "go ahead with the jank measuring and the mark key") mark_key: a second key read the same way. Its press writes
// CoopNative.mark, and CoopProbe logs a numbered mark with the last seconds of its jank watch on every PC of the session, so the
// moment a player saw something odd is easy to find in all the logs. Both keys: "off" or no line = not read.
typedef struct { const char *ini, *file, *label; uint32_t code[4]; int n, was, pad; char cur[96]; } uk_key;
// (12-31, owner: "different keys and tools to make debugging easier") debug_keys=F2:partner,F4:bosshp ... (test copies): a press appends
// "t_key <action>" to CoopProbe.cmd, which CoopProbe reads only with test_commands=1. Single keyboard keys.
static struct { uint32_t vk; int was; char act[24]; } g_dk[12]; static int g_dkn;
static void dk_parse(const char *ini) {
    static char cur[256] = "-"; char val[256] = ""; const char *q = strstr(ini, "\ndebug_keys=");
    if (q) { q += 12; int i = 0; while (*q && *q != '\r' && *q != '\n' && i < 255) val[i++] = *q++; val[i] = 0; }
    if (strcmp(val, cur) == 0) return;
    snprintf(cur, sizeof cur, "%s", val); g_dkn = 0;
    char *sv = NULL;
    for (char *t = strtok_s(val, ",", &sv); t && g_dkn < 12; t = strtok_s(NULL, ",", &sv)) {
        char *c = strchr(t, ':'); if (!c) continue;
        *c++ = 0; while (*t == ' ') t++;
        uint32_t k = pn_keycode(t);
        if ((k >> 16) != 1) { logf_("debug keys: '%s' is no keyboard key we know", t); continue; }
        g_dk[g_dkn].vk = k & 0xFFFF; g_dk[g_dkn].was = 1; snprintf(g_dk[g_dkn].act, sizeof g_dk[0].act, "%s", c); g_dkn++;
    }
    logf_("debug keys: %d read", g_dkn);
}
static DWORD WINAPI uk_thread(LPVOID unused) {
    (void)unused;
    uk_key keys[2] = { { "unstuck_key=", "CoopNative.unstuck", "unstuck key", {0}, 0, 1, 0, "-" },
                       { "mark_key=", "CoopNative.mark", "mark key", {0}, 0, 1, 0, "-" } };
    int pads[4] = {0};
    const char *have_ini = NULL;
    ULONGLONG read_at = 0, scan_at = 0;
    pn_xget_fn xget = NULL;
    for (int k = 0; k < 2; k++) {
        char sp[MAX_PATH + 40];
        snprintf(sp, sizeof sp, "%s%s", g_dir, keys[k].file);
        DeleteFileA(sp);
    }
    for (;;) {
        Sleep(keys[0].n || keys[1].n || g_dkn ? 30 : 500);
        ULONGLONG now = GetTickCount64();
        if (now - read_at >= 3000) {
            read_at = now;
            static char ini[32768];
            int have = read_small_file("CoopNative.ini", ini, sizeof ini);
            if (have) have_ini = ini;
            for (int k = 0; k < 2; k++) {
                uk_key *K = &keys[k];
                char val[96] = "";
                if (have) {
                    // the key at the start of a line (a commented line or another key's name ending the same way does not count)
                    size_t kl = strlen(K->ini);
                    for (char *q = strstr(ini, K->ini); q; q = strstr(q + 1, K->ini)) {
                        if (q != ini && q[-1] != '\n') continue;
                        q += kl; int i = 0;
                        while (*q && *q != '\r' && *q != '\n' && i < (int)sizeof val - 1) val[i++] = *q++;
                        val[i] = 0;
                        while (i > 0 && (val[i - 1] == ' ' || val[i - 1] == '\t')) val[--i] = 0;
                        break;
                    }
                }
                if (strcmp(val, K->cur) == 0) continue;
                snprintf(K->cur, sizeof K->cur, "%s", val);
                K->n = 0; K->pad = 0;
                char tmp[96]; snprintf(tmp, sizeof tmp, "%s", val);
                int bad = 0;
                if (*tmp && _stricmp(tmp, "off") != 0) {
                    char *sv = NULL;
                    for (char *t = strtok_s(tmp, "+", &sv); t && K->n < 4; t = strtok_s(NULL, "+", &sv)) {
                        while (*t == ' ') t++;
                        char *e = t + strlen(t);
                        while (e > t && e[-1] == ' ') *--e = 0;
                        char up[48]; snprintf(up, sizeof up, "%s", t);
                        if (strlen(up) <= 3) for (char *c = up; *c; c++) if (*c >= 'a' && *c <= 'z') *c = (char)(*c - 32);
                        uint32_t c = pn_keycode(up);
                        if (!c) { bad = 1; break; }
                        if ((c >> 16) != 1) K->pad = 1;
                        K->code[K->n++] = c;
                    }
                }
                if (bad) { K->n = 0; logf_("%s: '%s' holds a key name we do not know -> no %s", K->label, val, K->label); }
                else if (K->n) {
                    if (K->pad && !xget) {
                        HMODULE x = LoadLibraryA("xinput1_4.dll");
                        if (!x) x = LoadLibraryA("xinput9_1_0.dll");
                        if (x) xget = (pn_xget_fn)GetProcAddress(x, "XInputGetState");
                    }
                    logf_("%s: %s (%d key%s)%s", K->label, val, K->n, K->n > 1 ? "s pressed together" : "",
                          K->pad ? (xget ? ", gamepad read" : ", gamepad reader missing") : "");
                } else logf_("%s: off", K->label);
                K->was = 1; scan_at = 0;
            }
        }
        if (have_ini) { dk_parse(have_ini); have_ini = NULL; }
        if (!keys[0].n && !keys[1].n && !g_dkn) continue;
        HWND fg = GetForegroundWindow(); DWORD pid = 0;
        if (fg) GetWindowThreadProcessId(fg, &pid);
        if (pid != GetCurrentProcessId()) { keys[0].was = keys[1].was = 1; for (int i = 0; i < g_dkn; i++) g_dk[i].was = 1; continue; }
        for (int i = 0; i < g_dkn; i++) {
            int dn = (GetAsyncKeyState((int)g_dk[i].vk) & 0x8000) != 0;
            if (dn && !g_dk[i].was) {
                char cp[MAX_PATH + 40]; snprintf(cp, sizeof cp, "%sCoopProbe.cmd", g_dir);
                FILE *cf = fopen(cp, "a"); if (cf) { fprintf(cf, "t_key %s\n", g_dk[i].act); fclose(cf); }
                logf_("debug keys: %s pressed", g_dk[i].act);
            }
            g_dk[i].was = dn;
        }
        WORD btn = 0; BYTE lt = 0, rt = 0;
        if ((keys[0].pad || keys[1].pad) && xget) {
            // connected pads are looked up every 3 s (asking a missing pad is slow), as the piano does
            if (now - scan_at > 3000) { scan_at = now; for (int i = 0; i < 4; i++) { pn_xstate s; pads[i] = xget((DWORD)i, &s) == 0; } }
            for (int i = 0; i < 4; i++) if (pads[i]) {
                pn_xstate s;
                if (xget((DWORD)i, &s) == 0) { btn |= s.buttons; if (s.lt > lt) lt = s.lt; if (s.rt > rt) rt = s.rt; } else pads[i] = 0;
            }
        }
        for (int k = 0; k < 2; k++) {
            uk_key *K = &keys[k];
            if (!K->n) continue;
            int all = 1;
            for (int i = 0; i < K->n && all; i++) {
                uint32_t c = K->code[i], v = c & 0xFFFF; int d = 0;
                switch (c >> 16) {
                case 1: d = (GetAsyncKeyState((int)v) & 0x8000) != 0; break;
                case 2: d = (btn & v) != 0; break;
                case 3: d = lt > 60; break;
                case 4: d = rt > 60; break;
                }
                all = d;
            }
            if (all && !K->was) {
                char sp[MAX_PATH + 40];
                snprintf(sp, sizeof sp, "%s%s", g_dir, K->file);
                FILE *f = fopen(sp, "w");
                if (f) { fprintf(f, "%llu\n", (unsigned long long)now); fclose(f); }
                logf_("%s: pressed -> %s (%s)", K->label, K->file, f ? "written" : "COULD NOT WRITE");
            }
            K->was = all;
        }
    }
    return 0;
}
// ---- Lobby probe (12-01, research for a third player; owner: "the whole reason i started this project is so i can play with 2 of
// my friends ... start intense research on getting that to work") lobby_probe=1, log only. The engine accepts 16 players
// (AppGameSession MaxPlayers 16) and the game's own logic only asks GetOnlineOtherPlayerNum > 0 (all 5 callers test > 0), so the
// one-guest limit is most likely the Steam lobby the game creates. This logs, on both PCs, what the game asks Steam for:
// CreateLobby (type, member limit), the member limit / joinable / type changes, the lobby data keys (values only when numeric:
// a matchmaking password may be among them), the guest's search filters and JoinLobby; every 5 s the lobby's member count and limit.
// ISteamMatchmaking (SteamMatchMaking009, Steamworks 1.42) is reached through SteamClient()->GetISteamMatchmaking; the vtable slots
// are read from the SDK's own flat wrappers at run time (SteamAPI_ISteamMatchmaking_* = "mov rax,[rcx]; jmp/call [rax+N]"), and every
// detour passes its four registers through unchanged.
typedef unsigned long long (*lp_fn)(void *, unsigned long long, unsigned long long, unsigned long long);
#define LP_N 12
static const char *g_lp_name[LP_N] = { "RequestLobbyList", "AddRequestLobbyListStringFilter", "AddRequestLobbyListNumericalFilter",
    "AddRequestLobbyListFilterSlotsAvailable", "AddRequestLobbyListDistanceFilter", "AddRequestLobbyListResultCountFilter", "CreateLobby",
    "JoinLobby", "SetLobbyData", "SetLobbyMemberLimit", "SetLobbyType", "SetLobbyJoinable" };
static lp_fn g_lp_orig[LP_N];
static void *g_lp_mm;
static volatile unsigned long long g_lp_lobby;
static volatile LONG g_lp_data_lines;
static void lp_text(const char *s, char *out, size_t n) {
    // a short readable copy: the text when it is only digits / sign / dot, else its length (no free text in the log)
    if (!s || (uintptr_t)s < 0x10000) { snprintf(out, n, "(null)"); return; }
    size_t len = 0; int plain = 1;
    if (!readable((uintptr_t)s, 1)) { snprintf(out, n, "(unreadable)"); return; }
    while (len < 200 && readable((uintptr_t)s + len, 1) && s[len]) { char c = s[len]; if (!((c >= '0' && c <= '9') || c == '-' || c == '.')) plain = 0; len++; }
    if (plain && len && len < 40) snprintf(out, n, "%.*s", (int)len, s);
    else snprintf(out, n, "(text, %u chars)", (unsigned)len);
}
static void lp_key(const char *s, char *out, size_t n) {
    if (!s || (uintptr_t)s < 0x10000) { snprintf(out, n, "(null)"); return; }
    size_t len = 0;
    while (len < 48 && readable((uintptr_t)s + len, 1) && s[len] >= 32 && s[len] < 127) len++;
    snprintf(out, n, "%.*s", (int)len, s);
}
// ---- Party framework: room for more than one guest (12-10, owner: "start the framework around having 3 players in the session")
// The 12-01 lobby probe (two players) showed where the one-guest limit sits: the game's Steam lobby. CreateLobby(public, member
// limit 2), every session update sets the limit to 2 again, the lobby data say NUMPUBCONN 2 / NUMOPENPUBCONN 1 (0 with a guest
// in), and the moment the guest joined the lobby became unjoinable (SetLobbyJoinable 0, alone, 12:20:10) although the game itself
// still wanted it open (IsPublicSession 1, all four session channels open). The engine takes 16 players and the game's own code
// only asks "more than 0 other players". max_players (seamless_coop_settings.ini [Session], host; 2 = the game's own limit,
// 3 = host + two guests, 4 at most): the member limit becomes max_players; while fewer are in, a lobby the game made public stays
// joinable and reports its free places. Whatever the game closes itself (a private lobby type: teleports, rests, boss fights,
// scenes - CoopSeamless reports the game's own openness as "gameopen") stays closed.
static volatile LONG g_max_players = 2;
static volatile LONG g_lp_type = -1;              // the last lobby type the game set (2 public, 0 private)
static volatile LONG g_game_open = -1;            // CoopSeamless: the game wants the session open (public, every channel open)
static volatile ULONGLONG g_game_open_at;
static int (*g_lp_num_fn)(void *, unsigned long long);
static char g_pt_numpub[16], g_pt_numopen[16];
static volatile LONG g_pt_lines;
// (12-10 17:0x, first 3-player test: the third player got into the host's Steam lobby but his connection was refused with "Server
// full.") The engine's login check (AGameSession::ApproveLogin 0x14EC0B870) asks the session's AtCapacity (vtable +0x610). The game's
// AAppGameSession replaces it (stub 0x1407E3D50 -> 0x146D93050) with its own two-player rule; the engine's own AtCapacity (stub
// 0x141DE5D20 -> 0x14EC0C230) compares the players with MaxPlayers or, when above 0, net.MaxPlayersOverride (CoopProbe keeps that at
// max_players). With max_players above 2 the host answers with the engine's check: room up to max_players, no more.
#define ADDR_APP_AT_CAPACITY 0x1407E3D50ULL
#define ADDR_ENGINE_AT_CAPACITY 0x141DE5D20ULL
typedef uint8_t (*atcap_fn)(void *session, uint8_t spectator);
static atcap_fn g_orig_app_atcap;
static uint8_t detour_app_atcap(void *session, uint8_t spectator) {
    uint8_t game = g_orig_app_atcap(session, spectator);
    if (g_max_players <= 2 || spectator) return game;
    uint8_t eng = ((atcap_fn)ADDR_ENGINE_AT_CAPACITY)(session, spectator);
    static volatile LONG lines;
    if (InterlockedIncrement(&lines) <= 30)
        logf_("party: a player wants in: the game's session says %s, the engine's check (max_players %ld) says %s -> %s",
              game ? "full" : "room", (long)g_max_players, eng ? "full" : "room", eng ? "refused" : "let in");
    return eng;
}
static int lp_members(unsigned long long lobby) {
    if (!lobby || !g_lp_mm || !g_lp_num_fn) return -1;
    return g_lp_num_fn(g_lp_mm, lobby);
}
static int lp_numeric(const char *v) {
    if (!v || (uintptr_t)v < 0x10000 || !readable((uintptr_t)v, 1) || !v[0]) return 0;
    for (int k = 0; k < 12 && v[k]; k++) if (!(v[k] >= '0' && v[k] <= '9') && !(k == 0 && v[k] == '-')) return 0;
    return 1;
}
// the game's own wish for the session (CoopSeamless, every few seconds): unknown or stale (10 s) counts as "follow the lobby type"
static int pt_game_open(void) {
    if (g_game_open < 0 || GetTickCount64() - g_game_open_at > 10000) return -1;
    return g_game_open ? 1 : 0;
}
static void pt_adjust(int i, unsigned long long *a, unsigned long long *b, unsigned long long *c) {
    LONG maxp = g_max_players;
    if (maxp <= 2) return;
    int gopen = pt_game_open();
    if (i == 6) {                                   // CreateLobby(type, member limit)
        g_lp_type = (LONG)(int)*a;
        if ((int)*b == 2) { logf_("party: the game creates its lobby for 2 players -> %ld (max_players)", (long)maxp); *b = (unsigned long long)maxp; }
    } else if (i == 10) {                           // SetLobbyType(lobby, type)
        int want = (int)*b;
        // a session update with the private type while the game itself wants the session open and there is room: the type the
        // game would give a lobby with free places (the 2-player game turns it private once its one guest is in)
        if (want != 2 && gopen == 1) {
            int n = lp_members(*a);
            if (n >= 2 && n < maxp) {
                *b = 2; want = 2;
                if (InterlockedIncrement(&g_pt_lines) <= 40) logf_("party: lobby kept public (%d of %ld players in, the game wants the session open)", n, (long)maxp);
            }
        }
        g_lp_type = want;
    } else if (i == 9) {                            // SetLobbyMemberLimit(lobby, limit)
        if ((int)*b == 2) *b = (unsigned long long)maxp;
    } else if (i == 11) {                           // SetLobbyJoinable(lobby, joinable)
        if ((*b & 0xFF) == 0 && (g_lp_type == 2 || gopen == 1) && gopen != 0) {
            int n = lp_members(*a);
            if (n >= 2 && n < maxp) {
                *b = 1;
                if (InterlockedIncrement(&g_pt_lines) <= 40) logf_("party: lobby kept joinable (%d of %ld players in)", n, (long)maxp);
            }
        }
    } else if (i == 8) {                            // SetLobbyData(lobby, key, value)
        char k[64];
        lp_key((const char *)(uintptr_t)*b, k, sizeof k);
        const char *v = (const char *)(uintptr_t)*c;
        if (strcmp(k, "NUMPUBCONN") == 0 && lp_numeric(v)) {
            snprintf(g_pt_numpub, sizeof g_pt_numpub, "%ld", (long)maxp);
            *c = (unsigned long long)(uintptr_t)g_pt_numpub;
        } else if (strcmp(k, "NUMOPENPUBCONN") == 0 && lp_numeric(v) && g_lp_type == 2) {
            int n = lp_members(*a);
            if (n >= 1 && n < maxp) {
                snprintf(g_pt_numopen, sizeof g_pt_numopen, "%ld", (long)(maxp - n));
                *c = (unsigned long long)(uintptr_t)g_pt_numopen;
            }
        }
    }
}
// ---- Private lobby (12-09, owner: strangers joined although a password was set; "we run the game on different matchmaking ...
// so you don't interfere with others"). The game's distress signal is a public Steam lobby; a searching game filters on four lobby
// values, one of them CUSTOMSEARCHINT3_i = the game's matchmaking password as a number (99999999 = none, the default of the online
// object +0x54C set by its constructor 0x1462DB770). The password text CoopSeamless writes into ConfigurationManager never reaches
// that number (12-09 test: a numbers-only password set 12 s before CreateLobby, the lobby still said 99999999), so every lobby was
// open to everyone. private_lobby=1: the lobby value and the search filter for CUSTOMSEARCHINT3_i both become a number derived from
// cooperative_password (seamless_coop_settings.ini; FNV-1a, 10000000..99999998, never 99999999): ordinary players and other groups
// never match, the game's own menus, automatic join and connection stay as they are. No password = no change. The number is never
// logged.
static volatile LONG g_private_lobby, g_lp_log_on;
static char g_pl_num[16];
static volatile LONG g_pl_numv;
// a whole-number setting from seamless_coop_settings.ini ("key = 3"); def when missing or unreadable
static int settings_int(const char *key, int def) {
    char path[MAX_PATH + 64], buf[8192] = "";
    snprintf(path, sizeof path, "%s..\\seamless_coop_settings.ini", g_dir);
    FILE *f = _fsopen(path, "rb", _SH_DENYNO);
    if (!f) return def;
    size_t n = fread(buf, 1, sizeof buf - 1, f); buf[n] = 0; fclose(f);
    size_t kl = strlen(key);
    for (const char *p = buf; p && *p; ) {
        const char *e = strpbrk(p, "\r\n"); size_t len = e ? (size_t)(e - p) : strlen(p);
        const char *q = p; while (q < p + len && (*q == ' ' || *q == '\t')) q++;
        if ((size_t)(p + len - q) > kl && _strnicmp(q, key, kl) == 0) {
            const char *v = q + kl; while (v < p + len && (*v == ' ' || *v == '\t')) v++;
            if (v < p + len && *v == '=') { v++; while (v < p + len && (*v == ' ' || *v == '\t')) v++;
                if (v < p + len && *v >= '0' && *v <= '9') return atoi(v); }
        }
        p = e ? e + 1 : NULL;
    }
    return def;
}
static void pl_refresh(void) {
    char path[MAX_PATH + 64], buf[4096] = "";
    snprintf(path, sizeof path, "%s..\\seamless_coop_settings.ini", g_dir);
    FILE *f = _fsopen(path, "rb", _SH_DENYNO);
    if (f) { size_t n = fread(buf, 1, sizeof buf - 1, f); buf[n] = 0; fclose(f); }
    const char *p = buf, *pw = NULL; size_t pl = 0;
    while (p && *p) {
        const char *e = strpbrk(p, "\r\n"); size_t len = e ? (size_t)(e - p) : strlen(p);
        const char *q = p; while (q < p + len && (*q == ' ' || *q == '\t')) q++;
        if ((size_t)(p + len - q) > 21 && _strnicmp(q, "cooperative_password", 20) == 0) {
            const char *v = q + 20; while (v < p + len && (*v == ' ' || *v == '\t')) v++;
            if (v < p + len && *v == '=') { v++; while (v < p + len && (*v == ' ' || *v == '\t')) v++;
                const char *ve = p + len; while (ve > v && (ve[-1] == ' ' || ve[-1] == '\t')) ve--;
                pw = v; pl = (size_t)(ve - v); }
        }
        p = e ? e + 1 : NULL;
    }
    if (!pw || !pl) { if (g_pl_num[0]) logf_("private lobby: no cooperative_password any more -> lobbies as the game makes them"); g_pl_num[0] = 0; g_pl_numv = 0; return; }
    uint32_t h = 2166136261u;
    const char *salt = "codevein-coop|";
    for (const char *c = salt; *c; c++) h = (h ^ (uint8_t)*c) * 16777619u;
    for (size_t i = 0; i < pl; i++) h = (h ^ (uint8_t)pw[i]) * 16777619u;
    LONG v = (LONG)(10000000u + h % 89999999u);
    if (v != g_pl_numv) {
        snprintf(g_pl_num, sizeof g_pl_num, "%ld", (long)v);
        InterlockedExchange(&g_pl_numv, v);
        logf_("private lobby: group number derived from cooperative_password (%u characters); lobbies and searches use it", (unsigned)pl);
    }
}
static volatile unsigned long long g_pl_stamped;   // (12-26) the last lobby that got our group number
static void lp_adjust(int i, unsigned long long *a, unsigned long long *b, unsigned long long *c) {
    pt_adjust(i, a, b, c);
    if (!g_private_lobby || !g_pl_numv) return;
    // (12-10, the friend's log: his searches carried the group number, but the game never set a distance filter for them, so Steam used
    // its default - the searcher's region - and a host on another continent stayed invisible) right before each search of ours,
    // the worldwide distance filter is added (the group number keeps the results to our group)
    if (i == 0 && g_lp_mm && g_lp_orig[4]) {
        g_lp_orig[4](g_lp_mm, 3, 0, 0);
        static volatile LONG n0; if (InterlockedIncrement(&n0) <= 5) logf_("private lobby: our search looks worldwide (filter added before the search)");
    }
    char k[64];
    if (i == 8) {
        lp_key((const char *)(uintptr_t)*b, k, sizeof k);
        const char *val = (const char *)(uintptr_t)*c;
        // (12-26, Levarh's report eight8pac/codevein-coop#6 point 4: with auto_host = always the guest's search never found the host's
        // lobby until the host sent its distress signal again by hand) the group number went in only where the game itself set its
        // password key with a value; a lobby the game makes before its password is set (the automatic signal at the world load) never
        // got one, and a search that asks for the group number cannot see it. Now: the key with an empty value gets the number too, and a
        // lobby of ours whose data the game sets without that key gets it added once.
        volatile unsigned long long *stamped_p = &g_pl_stamped;
        #define stamped (*stamped_p)
        if (strcmp(k, "CUSTOMSEARCHINT3_i") == 0) {
            *c = (unsigned long long)(uintptr_t)g_pl_num;
            stamped = *a;
            static volatile LONG n1;
            if (InterlockedIncrement(&n1) <= 10)
                logf_("private lobby: our lobby advertises the group number instead of the game's password value%s",
                      (val && readable((uintptr_t)val, 1) && val[0]) ? "" : " (the game's value was empty)");
        } else if (*a && *a != stamped && g_lp_orig[8] && g_lp_mm) {
            stamped = *a;
            g_lp_orig[8](g_lp_mm, *a, (unsigned long long)(uintptr_t)"CUSTOMSEARCHINT3_i", (unsigned long long)(uintptr_t)g_pl_num);
            static volatile LONG n4;
            if (InterlockedIncrement(&n4) <= 10) logf_("private lobby: the game set our lobby's data without its password key -> the group number added (lobby %llu)", *a);
        }
        #undef stamped
    } else if (i == 2) {
        lp_key((const char *)(uintptr_t)*a, k, sizeof k);
        if (strcmp(k, "CUSTOMSEARCHINT3_i") == 0) {
            *b = (unsigned long long)(unsigned)g_pl_numv;
            static volatile LONG n2; if (InterlockedIncrement(&n2) <= 10) logf_("private lobby: our search looks for the group number only");
        }
    }
    // (12-10, first test with a friend on his own PC: "no distress signal found") the game's search asks Steam for lobbies at the
    // default distance (1 = the searcher's region); a friend in another region never sees the host's lobby. With the group number
    // the search is limited to our group anyway, so it looks worldwide (3)
    else if (i == 4 && *a < 3) {
        *a = 3;
        static volatile LONG n3; if (InterlockedIncrement(&n3) <= 5) logf_("private lobby: our search looks worldwide (the group number keeps it to our group)");
    }
}
static void lp_log(int i, unsigned long long a, unsigned long long b, unsigned long long c, unsigned long long r) {
    char k[64], v[64];
    if (i == 7 || i == 8 || i == 9 || i == 10 || i == 11) g_lp_lobby = (i == 7 || i >= 8) ? a : g_lp_lobby;
    if (!g_lp_log_on) return;
    switch (i) {
    case 0: logf_("lobby probe: RequestLobbyList -> call %llu", r); break;
    case 1: lp_key((const char *)a, k, sizeof k); lp_text((const char *)b, v, sizeof v); logf_("lobby probe: search filter string '%s' %s cmp %d", k, v, (int)c); break;
    case 2:
        // (12-01 20:08) on the host this code is shared with another, unrelated caller (empty key, 9239112, ~30 calls a second): only
        // calls with a key name are a search filter
        lp_key((const char *)a, k, sizeof k);
        if (!k[0]) { static int once; if (!once) { once = 1; logf_("lobby probe: calls without a key name on the numeric filter code are another caller of shared code -> not logged"); } break; }
        logf_("lobby probe: search filter number '%s' %d cmp %d", k, (int)b, (int)c); break;
    case 3: logf_("lobby probe: search filter slots available >= %d", (int)a); break;
    case 4: logf_("lobby probe: search filter distance %d", (int)a); break;
    case 5: logf_("lobby probe: search filter result count %d", (int)a); break;
    case 6: logf_("lobby probe: CreateLobby(type %d, member limit %d) -> call %llu", (int)a, (int)b, r); break;
    case 7: g_lp_lobby = a; logf_("lobby probe: JoinLobby(lobby %llu) -> call %llu", a, r); break;
    case 8:
        g_lp_lobby = a;
        if (InterlockedIncrement(&g_lp_data_lines) <= 120) {
            lp_key((const char *)b, k, sizeof k); lp_text((const char *)c, v, sizeof v);
            logf_("lobby probe: SetLobbyData(lobby %llu, '%s' = %s) -> %d", a, k, v, (int)(r & 0xFF));
        }
        break;
    case 9: g_lp_lobby = a; logf_("lobby probe: SetLobbyMemberLimit(lobby %llu, %d) -> %d", a, (int)b, (int)(r & 0xFF)); break;
    case 10: g_lp_lobby = a; logf_("lobby probe: SetLobbyType(lobby %llu, type %d) -> %d", a, (int)b, (int)(r & 0xFF)); break;
    case 11: g_lp_lobby = a; logf_("lobby probe: SetLobbyJoinable(lobby %llu, %d) -> %d", a, (int)(b & 0xFF), (int)(r & 0xFF)); break;
    }
}
#define LP_DET(i) static unsigned long long lp_det_##i(void *s, unsigned long long a, unsigned long long b, unsigned long long c) { \
        lp_adjust(i, &a, &b, &c); unsigned long long r = g_lp_orig[i](s, a, b, c); lp_log(i, a, b, c, r); return r; }
LP_DET(0) LP_DET(1) LP_DET(2) LP_DET(3) LP_DET(4) LP_DET(5) LP_DET(6) LP_DET(7) LP_DET(8) LP_DET(9) LP_DET(10) LP_DET(11)
static void *g_lp_det[LP_N] = { (void *)lp_det_0, (void *)lp_det_1, (void *)lp_det_2, (void *)lp_det_3, (void *)lp_det_4, (void *)lp_det_5,
    (void *)lp_det_6, (void *)lp_det_7, (void *)lp_det_8, (void *)lp_det_9, (void *)lp_det_10, (void *)lp_det_11 };
static int lp_slot(HMODULE api, const char *name) {
    // the vtable offset from the SDK's flat wrapper: FF 60 d8 / FF 50 d8 (jmp/call [rax+d8]) or FF A0 / FF 90 d32
    char full[96]; snprintf(full, sizeof full, "SteamAPI_ISteamMatchmaking_%s", name);
    const uint8_t *f = (const uint8_t *)GetProcAddress(api, full);
    if (!f) return -1;
    for (int k = 0; k < 20; k++) {
        if (f[k] == 0xFF && (f[k + 1] == 0x60 || f[k + 1] == 0x50)) return f[k + 2] / 8;
        if (f[k] == 0xFF && (f[k + 1] == 0xA0 || f[k + 1] == 0x90)) return (int)(*(const uint32_t *)(f + k + 2) / 8);
    }
    return -1;
}
static DWORD WINAPI lp_thread(LPVOID unused) {
    (void)unused;
    HMODULE api = NULL;
    void *mm = NULL;
    for (int t = 0; t < 90 && !mm; t++) {
        Sleep(2000);
        if (!api) api = GetModuleHandleA("steam_api64.dll");
        if (!api) continue;
        void *(*client)(void) = (void *(*)(void))GetProcAddress(api, "SteamClient");
        int (*huser)(void) = (int (*)(void))GetProcAddress(api, "SteamAPI_GetHSteamUser");
        int (*hpipe)(void) = (int (*)(void))GetProcAddress(api, "SteamAPI_GetHSteamPipe");
        if (!client || !huser || !hpipe) { logf_("lobby probe: steam_api64.dll lacks SteamClient / GetHSteamUser / GetHSteamPipe -> off"); return 0; }
        void *c = client();
        int u = huser(), pp = hpipe();
        if (!c || !u || !pp) continue;
        int gi = -1;
        const uint8_t *w = (const uint8_t *)GetProcAddress(api, "SteamAPI_ISteamClient_GetISteamMatchmaking");
        if (w) for (int k = 0; k < 20; k++) if (w[k] == 0xFF && (w[k + 1] == 0x60 || w[k + 1] == 0x50)) { gi = w[k + 2] / 8; break; }
        if (gi < 0) { logf_("lobby probe: GetISteamMatchmaking slot not found -> off"); return 0; }
        void *(*get)(void *, int, int, const char *) = (void *(*)(void *, int, int, const char *))(*(void ***)c)[gi];
        mm = get(c, u, pp, "SteamMatchMaking009");
        if (!mm) { logf_("lobby probe: no SteamMatchMaking009 interface -> off"); return 0; }
    }
    if (!mm) { logf_("lobby probe: Steam not ready within 180 s -> off"); return 0; }
    g_lp_mm = mm;
    if (g_private_lobby) pl_refresh();
    void **vt = *(void ***)mm;
    int ok = 0;
    for (int i = 0; i < LP_N; i++) {
        int s = lp_slot(api, g_lp_name[i]);
        if (s < 0 || s > 60) { logf_("lobby probe: %s: no vtable slot", g_lp_name[i]); continue; }
        MH_STATUS cst = MH_CreateHook(vt[s], g_lp_det[i], (void **)&g_lp_orig[i]);
        MH_STATUS est = cst == MH_OK ? MH_EnableHook(vt[s]) : cst;
        if (est == MH_OK) ok++;
        logf_("lobby probe: %s = slot %d at %p -> %s", g_lp_name[i], s, vt[s], est == MH_OK ? "hooked" : MH_StatusToString(est));
    }
    int s_num = lp_slot(api, "GetNumLobbyMembers"), s_lim = lp_slot(api, "GetLobbyMemberLimit");
    if (s_num >= 0 && s_num <= 60) g_lp_num_fn = (int (*)(void *, unsigned long long))vt[s_num];
    if (g_max_players > 2) logf_("party: room for %ld players (max_players): lobby limit, joinable and free places follow it while the game wants the session open", (long)g_max_players);
    logf_("lobby probe: %d of %d hooked; member count slot %d, limit slot %d", ok, LP_N, s_num, s_lim);
    int last_n = -2, last_l = -2; unsigned long long last_lobby = 0;
    for (;;) {
        Sleep(5000);
        if (g_private_lobby) pl_refresh();
        // (12-26) a lobby the game made before these hooks were in place never had its data set through them: every 5 s the current
        // lobby gets the group number once (Steam refuses it quietly where we are not the owner)
        if (g_private_lobby && g_pl_numv && g_lp_lobby && g_lp_lobby != g_pl_stamped && g_lp_orig[8]) {
            unsigned long long lb = g_lp_lobby;
            unsigned long long okd = g_lp_orig[8](g_lp_mm, lb, (unsigned long long)(uintptr_t)"CUSTOMSEARCHINT3_i", (unsigned long long)(uintptr_t)g_pl_num);
            g_pl_stamped = lb;
            if (okd & 0xFF) logf_("private lobby: lobby %llu checked: the group number set (it was missing or kept)", lb);
        }
        if (!g_lp_log_on) continue;
        unsigned long long lob = g_lp_lobby;
        if (!lob || s_num < 0 || s_lim < 0) continue;
        int n = ((int (*)(void *, unsigned long long))vt[s_num])(mm, lob);
        int l = ((int (*)(void *, unsigned long long))vt[s_lim])(mm, lob);
        if (n != last_n || l != last_l || lob != last_lobby) {
            logf_("lobby probe: lobby %llu has %d member(s), limit %d", lob, n, l);
            last_n = n; last_l = l; last_lobby = lob;
        }
    }
    return 0;
}
static void pn_read(void) {
    char b[6144];
    if (!read_small_file("CoopNative.piano", b, sizeof b)) return;
    unsigned long long ak = 0, ev[13] = {0}, cls = 0, ranim = 0, manim = 0, v = 0;
    int off = 0, rec = 0, keys = 0, i = 0, nev = 0;
    uint32_t key[13][6]; LONG nkey[13]; int unknown = 0, nk = 0;
    memset(key, 0, sizeof key); memset(nkey, 0, sizeof nkey);
    char kn[64];
    for (char *line = strtok(b, "\r\n"); line; line = strtok(NULL, "\r\n")) {
        if (sscanf(line, "ak %llx", &v) == 1) ak = v;
        else if (sscanf(line, "ev %d %llx", &i, &v) == 2) { if (i >= 0 && i < 13) { ev[i] = v; nev++; } }
        else if (sscanf(line, "cls %llx", &v) == 1) cls = v;
        else if (sscanf(line, "off %d", &i) == 1) off = i;
        else if (sscanf(line, "rec %d", &i) == 1) rec = i;
        else if (sscanf(line, "keys %d", &i) == 1) keys = i;
        else if (sscanf(line, "ranim %llx", &v) == 1) ranim = v;
        else if (sscanf(line, "manim %llx", &v) == 1) manim = v;
        else if (sscanf(line, "key %d %63s", &i, kn) == 2 && i >= 0 && i < 13) {
            uint32_t c = pn_keycode(kn);
            if (!c) unknown++;
            else if (nkey[i] < 6) { key[i][nkey[i]++] = c; nk++; }
        }
    }
    int have = ak && nev == 13 && readable((uintptr_t)ak, 8);
    for (int k = 0; k < 13; k++) if (!ev[k]) have = 0;
    InterlockedExchange(&g_pn_keys, 0);
    for (int a = 0; a < 13; a++) { for (int k = 0; k < 6; k++) g_pn_key[a][k] = key[a][k]; g_pn_nkey[a] = nkey[a]; }
    g_pn_ak_vt = have ? *(uintptr_t *)(uintptr_t)ak : 0;
    for (int k = 0; k < 13; k++) g_pn_ev[k] = (uintptr_t)ev[k];
    g_pn_ak = (uintptr_t)ak; g_pn_cls = (uintptr_t)cls; g_pn_off = off;
    g_pn_ranim_vt = ranim && readable((uintptr_t)ranim, 8) ? *(uintptr_t *)(uintptr_t)ranim : 0; g_pn_ranim = (uintptr_t)ranim;
    g_pn_manim_vt = manim && readable((uintptr_t)manim, 8) ? *(uintptr_t *)(uintptr_t)manim : 0; g_pn_manim = (uintptr_t)manim;
    InterlockedExchange(&g_pn_have, have);
    InterlockedExchange(&g_pn_rec, rec);
    InterlockedExchange(&g_pn_keys, keys && have);
    logf_("piano: %s, component 0x%llX, pose offset 0x%X, record %d, our keys %d (%d keys read, %d unknown names), other pianist 0x%llX, us 0x%llX",
          have ? "ready" : "not ready", ak, off, rec, keys, nk, unknown, ranim, manim);
}
// Guest restore (11-27, guest_restore=1, host). The game moves the host through one routine (decompiled, NOTES 11-27): the game mode's
// RequestPlayerSpawn 0x1407BFFC0 (body 0x146D3FC30) drops the request while its PlayerSpawner (+0x480) is still running, else spawns a
// PlayerSpawner at the spot and starts it (0x14060DB50): the controller's old body is destroyed at once, the controller possesses the
// placeholder (no body: nothing can fall), the placeholder is moved there by a deferred teleport (the loading wait) and the new body is
// created at its end. The guests kept their bodies through the level change (held in the air, brought later). Now, when the game
// starts such a move for the host and a guest is more than 40 m from the spot, the same move is started for his controller right after
// it, 1.2 m to the right of the host's spot, without the appear effect (as the host's): the slot is cleared for that call and the host's
// placeholder put back into it, so both run side by side (the watcher keeps it there). Mistle / menu teleports (group teleport) and the
// respawn after our own death are left alone. CoopProbe then holds his new body until his PC reports the levels around it loaded.
#define ADDR_GM_PLAYER_SPAWN 0x1407BFFC0ULL
typedef void (*gmspawn_fn)(void *gm, void *ctrl, const float *loc, const float *rot, const float *ctlrot, uint8_t skip);
static gmspawn_fn g_orig_gm_spawn;
static volatile LONG g_gr_nested;
static volatile uintptr_t g_gr_gm, g_gr_host_spawner, g_gr_guest_spawner;
static volatile ULONGLONG g_gr_at;
// alive = in the object array under that index and not pending kill (the check the game mode makes on its slot)
static int obj_alive(uintptr_t o) {
    if (!o || !readable(o, 0x10)) return 0;
    int idx = *(int *)(o + 0xC), num = *(volatile int *)0x14429EC5CULL;
    uintptr_t items = *(volatile uintptr_t *)0x14429EC50ULL;
    if (idx < 0 || idx >= num || !items || !readable(items + (uintptr_t)idx * 0x18, 0x10)) return 0;
    uintptr_t it = items + (uintptr_t)idx * 0x18;
    return *(uintptr_t *)it == o && ((*(uint32_t *)(it + 8) >> 29) & 1) == 0;
}
static void detour_gm_spawn(void *gm, void *ctrl, const float *loc, const float *rot, const float *ctlrot, uint8_t skip) {
    uintptr_t g = (uintptr_t)gm;
    uintptr_t before = readable(g + 0x480, 8) ? *(volatile uintptr_t *)(g + 0x480) : 0;
    int busy = before && obj_alive(before);
    g_orig_gm_spawn(gm, ctrl, loc, rot, ctlrot, skip);
    if (g_gr_nested) return;
    uintptr_t after = readable(g + 0x480, 8) ? *(volatile uintptr_t *)(g + 0x480) : 0;
    int accepted = !busy && after && after != before;
    int ours = !ctrl || (uintptr_t)ctrl == g_host_pc;
    static volatile LONG logs;
    if (InterlockedIncrement(&logs) <= 300)
        logf_("player move: game mode spawn for %s at %.0f,%.0f,%.0f yaw %.0f, skipAppear %u -> %s (slot 0x%llX)",
              !ctrl ? "player 0" : ours ? "our controller" : "another controller", loc ? loc[0] : 0, loc ? loc[1] : 0, loc ? loc[2] : 0,
              rot ? rot[1] : 0, skip, accepted ? "placeholder started" : busy ? "DROPPED (a move is still running)" : "nothing started",
              (unsigned long long)after);
    if (!accepted || !ours || !g_guest_restore || !g_coop_host || !g_coop_on || !loc) return;
    ULONGLONG now = GetTickCount64();
    if (g_in_spawn_impl || (g_tp_started_at && now - g_tp_started_at < 30000) || (g_hb_at && now - g_hb_at < 30000)) {
        logf_("guest restore: a Mistle / menu teleport -> the group teleport handles the guests"); return;
    }
    if (g_own_death_at && now - g_own_death_at < 60000) { logf_("guest restore: our respawn after a death -> guests left alone"); return; }
    char buf[1500];
    if (!read_small_file("CoopNative.tpinfo", buf, sizeof buf)) { logf_("guest restore: no CoopNative.tpinfo -> no guests known"); return; }
    int moved = 0;
    for (char *q = strstr(buf, "gpc "); q; q = strstr(q + 4, "gpc ")) {
        uintptr_t pc = (uintptr_t)strtoull(q + 4, NULL, 16);
        if (!obj_alive(pc) || !readable(pc + 0x388, 8)) continue;
        uintptr_t pawn = *(uintptr_t *)(pc + 0x388);
        if (!pawn || !obj_alive(pawn)) { logf_("guest restore: guest controller 0x%llX has no character -> left alone", (unsigned long long)pc); continue; }
        float d = -1;
        if (readable(pawn + 0x170, 8)) {
            uintptr_t rc = *(uintptr_t *)(pawn + 0x170);
            if (rc && readable(rc + 0x164, 12)) {
                const float *p = (const float *)(rc + 0x164);
                d = sqrtf((p[0] - loc[0]) * (p[0] - loc[0]) + (p[1] - loc[1]) * (p[1] - loc[1]) + (p[2] - loc[2]) * (p[2] - loc[2])) / 100.0f;
            }
        }
        if (d >= 0 && d <= 40.0f) {
            if (!g_gr_together) {
                // (11-27 21:42) near here is not near on his PC: the Home Base cutscene had moved his own character to 0,0,0 on his PC (the
                // character creation scene) with movement None, and left it there. His PC is asked where its own character is (CoopProbe);
                // not with ours -> the same staged move as a far one.
                logf_("guest restore: guest %.0f m from the spot here -> stays; his PC is asked where its own character is", d);
                char np[MAX_PATH + 32];
                snprintf(np, sizeof np, "%sCoopNative.grestore", g_dir);
                FILE *nf = fopen(np, "a");
                if (nf) { fprintf(nf, "%llX %llX %llu N %.0f %.0f %.0f %.1f\n", (unsigned long long)pc, (unsigned long long)pawn, (unsigned long long)now,
                                  loc[0], loc[1], loc[2], rot ? rot[1] : 0.0f); fclose(nf); }
            } else logf_("guest restore: guest %.0f m from the spot -> stays (his levels do not change)", d);
            continue;
        }
        float yaw = rot ? rot[1] : 0, yr = yaw * 3.14159265f / 180.0f;
        float spot[3] = { loc[0] - sinf(yr) * 120.0f, loc[1] + cosf(yr) * 120.0f, loc[2] };
        if (!g_gr_together) {
            // (11-27 21:08 guest crash, AV in his new character's BeginPlay through an interface lookup on our OLD character, already
            // gone on his PC) both old characters were destroyed in the same frame and both new ones arrived together. Staged now: his
            // move is only queued here; CoopProbe holds his old character where it is, waits until our new character is here and his
            // PC reports it has loaded, then starts the same move for him (RequestPlayerSpawn, no appear effect) next to us. That is
            // the order of the last round (group respawn 4 s after our arrival), which did not crash there.
            g_quiet_until = now + 120000;
            logf_("guest restore: guest controller 0x%llX (%.0f m from the spot, old character 0x%llX) -> his move is queued until ours is done and his PC has loaded",
                  (unsigned long long)pc, d, (unsigned long long)pawn);
            char sp[MAX_PATH + 32];
            snprintf(sp, sizeof sp, "%sCoopNative.grestore", g_dir);
            FILE *sf = fopen(sp, "a");
            // the game's own target for our move (not our character's live place: in a cutscene it stands on the cutscene stage)
            if (sf) { fprintf(sf, "%llX %llX %llu S %.0f %.0f %.0f %.1f\n", (unsigned long long)pc, (unsigned long long)pawn, (unsigned long long)now,
                              loc[0], loc[1], loc[2], yaw); fclose(sf); }
            continue;
        }
        float zr[3] = { 0, yaw, 0 };
        *(volatile uintptr_t *)(g + 0x480) = 0;
        InterlockedExchange(&g_gr_nested, 1);
        g_orig_gm_spawn(gm, (void *)pc, spot, zr, ctlrot ? ctlrot : zr, 1);
        InterlockedExchange(&g_gr_nested, 0);
        uintptr_t gs = *(volatile uintptr_t *)(g + 0x480);
        *(volatile uintptr_t *)(g + 0x480) = after;
        g_quiet_until = now + 60000;
        logf_("guest restore: guest controller 0x%llX (%.0f m from the spot, old character 0x%llX) gets the same move: placeholder 0x%llX at %.0f,%.0f,%.0f%s",
              (unsigned long long)pc, d, (unsigned long long)pawn, (unsigned long long)gs, spot[0], spot[1], spot[2],
              gs && gs != after ? "; ours keeps the slot" : "  *** no placeholder started ***");
        char mp[MAX_PATH + 32];
        snprintf(mp, sizeof mp, "%sCoopNative.grestore", g_dir);
        FILE *mf = fopen(mp, "a");
        if (mf) { fprintf(mf, "%llX %llX %llu\n", (unsigned long long)pc, (unsigned long long)pawn, (unsigned long long)now); fclose(mf); }
        if (gs && gs != after) { g_gr_guest_spawner = gs; moved++; }
    }
    if (moved) { g_gr_gm = g; g_gr_host_spawner = after; g_gr_at = now; }
}
static void guest_restore_watch(void) {
    uintptr_t g = g_gr_gm, h = g_gr_host_spawner, s = g_gr_guest_spawner;
    if (!g) return;
    ULONGLONG now = GetTickCount64();
    if (s && !obj_alive(s)) { g_gr_guest_spawner = 0; logf_("guest restore: the guest's placeholder finished (%.1f s)", (now - g_gr_at) / 1000.0); }
    if (h) {
        if (!obj_alive(h) || now - g_gr_at > 180000) {
            g_gr_host_spawner = 0;
            logf_("guest restore: our placeholder finished (%.1f s, slot now 0x%llX)", (now - g_gr_at) / 1000.0,
                  readable(g + 0x480, 8) ? (unsigned long long)*(volatile uintptr_t *)(g + 0x480) : 0ULL);
        } else if (readable(g + 0x480, 8) && *(volatile uintptr_t *)(g + 0x480) != h) {
            logf_("guest restore: slot changed to 0x%llX while our placeholder runs -> put back", (unsigned long long)*(volatile uintptr_t *)(g + 0x480));
            *(volatile uintptr_t *)(g + 0x480) = h;
        }
    }
    if (!g_gr_host_spawner && !g_gr_guest_spawner) g_gr_gm = 0;
}
// Interface lookup guard (11-27, both PCs; iface_guard=0 turns it off). Both guest crashes of the guest-restore rounds (21:08:15
// his new character's BeginPlay; 21:59:48 the blood code scene's player check right after the skip) were the same read: 0x1474639B0
// (call an interface on an object) -> 0x141AE4980 (thunk -> 0x14DF41EA0: the object's interface table at +0x2B0 / +0x2B8) on our
// character that the host had just replaced, whose table pointed into freed memory (data 0x100000020). Here the object must still be
// the one in the object list under its index, and its table's arrays readable (checked once per table, remembered): otherwise
// "no such interface" (0), which every caller already handles.
#define ADDR_IFACE_LOOKUP 0x141AE4980ULL
typedef uintptr_t (*ifl_fn)(uintptr_t obj, uintptr_t iface, uint32_t idx);
static ifl_fn g_orig_ifl;
static volatile LONG g_iface_guard = 1;
static struct { uintptr_t obj, tab, data, bits, map; } g_ifl_memo[128];
static const char *ifl_bad(uintptr_t obj, uintptr_t *tab_out) {
    const char *why = NULL;
    int i = *(volatile int *)(obj + 0xC);   // read by the caller just before this call too
    int num = *(volatile int *)0x14429EC5CULL;
    uintptr_t items = *(volatile uintptr_t *)0x14429EC50ULL;
    uintptr_t tab = 0, map = 0;
    if (i < 0 || i >= num || !items || *(volatile uintptr_t *)(items + (uintptr_t)i * 0x18) != obj) why = "not the object under its index any more (freed)";
    else {
        tab = *(volatile uintptr_t *)(obj + 0x2B0);
        map = *(volatile uintptr_t *)(obj + 0x2B8);
        if (tab) {
            unsigned s = (unsigned)((obj >> 4) & 127);
            if (!(g_ifl_memo[s].obj == obj && g_ifl_memo[s].tab == tab && g_ifl_memo[s].map == map &&
                  *(volatile uintptr_t *)tab == g_ifl_memo[s].data && *(volatile uintptr_t *)(tab + 0x10) == g_ifl_memo[s].bits)) {
                if (!readable(tab, 0x20)) why = "its interface table is not readable";
                else {
                    uintptr_t d = *(uintptr_t *)tab, b = *(uintptr_t *)(tab + 0x10);
                    int n = *(int *)(tab + 8), nb = *(int *)(tab + 0x18);
                    if (n < 0 || n > 4096 || (n > 0 && !readable(d, (size_t)n))) why = "its interface table points into freed memory";
                    else if (nb < 0 || nb > 4096 || (nb > 0 && !readable(b, (size_t)nb * 0x18))) why = "its interface table's bit array points into freed memory";
                    else if (map && !readable(map, 0x10)) why = "its interface map points into freed memory";
                    else { g_ifl_memo[s].obj = obj; g_ifl_memo[s].tab = tab; g_ifl_memo[s].map = map; g_ifl_memo[s].data = d; g_ifl_memo[s].bits = b; }
                }
            }
        }
    }
    *tab_out = tab;
    return why;
}
static uintptr_t detour_ifl(uintptr_t obj, uintptr_t iface, uint32_t idx) {
    if (!obj || !g_iface_guard) return g_orig_ifl(obj, iface, idx);
    uintptr_t tab = 0;
    const char *why = ifl_bad(obj, &tab);
    if (!why) return g_orig_ifl(obj, iface, idx);
    static volatile LONG n_logs;
    if (InterlockedIncrement(&n_logs) <= 40)
        logf_("crash guard: interface lookup on 0x%llX (%s; table 0x%llX, interface class 0x%llX, from 0x%llX) -> none",
              (unsigned long long)obj, why, (unsigned long long)tab, (unsigned long long)iface, (unsigned long long)(uintptr_t)__builtin_return_address(0));
    return 0;
}
// (11-27 22:09 round 5) the same freed character reached the sibling lookup 0x141AE4AB0 (-> 0x14DF42280, the "next implementer"
// walk with an iterator) from the blood code scene's ServerEnableAllCharacterStopAndInvisible: same check, "none" = iterator -1, 0.
#define ADDR_IFACE_LOOKUP2 0x141AE4AB0ULL
typedef uintptr_t (*ifl2_fn)(uintptr_t obj, uintptr_t iface, uint32_t idx, int *iter);
static ifl2_fn g_orig_ifl2;
static uintptr_t detour_ifl2(uintptr_t obj, uintptr_t iface, uint32_t idx, int *iter) {
    if (!obj || !g_iface_guard) return g_orig_ifl2(obj, iface, idx, iter);
    uintptr_t tab = 0;
    const char *why = ifl_bad(obj, &tab);
    if (!why) return g_orig_ifl2(obj, iface, idx, iter);
    static volatile LONG n_logs2;
    if (InterlockedIncrement(&n_logs2) <= 40)
        logf_("crash guard: interface walk on 0x%llX (%s; table 0x%llX, interface class 0x%llX, from 0x%llX) -> none",
              (unsigned long long)obj, why, (unsigned long long)tab, (unsigned long long)iface, (unsigned long long)(uintptr_t)__builtin_return_address(0));
    if (iter) *iter = -1;
    return 0;
}
// Guest scene wait (11-27, guest_wait_host_move, guest): the blood code scene after the memory skip crashed his game twice (21:59:48,
// 22:09:22) and not in rounds 2-3. Order: on the host its scene's deferred teleport IS the host's move (old character destroyed,
// placeholder, new character), then PrepareSpecialPoly / StartSpecialPolySequence use the new character. On his PC the same wait
// (ScenarioActor:WaitForDeferredTeleportFinished; its latent action's update 0x1408DBBC0 -> 0x146FEDE60) ends at once (his game moves
// nobody), so his Prepare ran before or with the host's move (rounds 4/5: -13 ms / +16 ms; round 3: +0.8 s), kept the host's OLD
// character (the scene's "host player actor", TearOffHostPlayerActor) and used it a second later, freed. His wait now also lasts until
// the host's character here has been replaced (CoopProbe reports it: "hostchar"; the new one present for 0.5 s), 10 s at most.
// Blood code screen order (11-28 07:11, owner pressed OK first; round 7 / 10 he was first and both Home Base cutscenes started together):
// the host's game moved to Home Base the moment its screen closed, his game started its Home Base cutscene only when the host's was
// already playing, missed the game's own both-ready sync and never played it (stuck loading screen). The deferred-teleport hold came
// too late (the move is issued before it). Now each PC holds the closing fade of its OWN blood code screen (ScenarioActor:
// WaitForFadeFinished after LocalFadeInEx on the TakeArticle actor; latent update 0x1408DBC50 -> vtable 0x142D84698) while the other
// player's is still open (his reports, "otherbusy"), with the game's "Waiting for the other player" message; while held, CoopNative.bcend
// makes our reports say 2 (closed, waiting), so two players closing at once do not wait for each other. 3 minutes at most.
// Host actor guard (11-28 07:28, his crash at the memory start; also the source of the blood code scene crashes, 11-27 21:59 / 22:09):
// the scenario code on his PC asks "the host's character" and gets a pointer the game keeps: CharacterHelper:GetHostActor (thunk
// 0x1404E2B80 -> 0x1460D0960) returns a raw field (+0x538), ScenarioActor:GetHostPlayerActor (0x146FAC7E0) caches it at +0x4D0 and only
// checks the pending-kill flag through the object's own index (after the garbage collection freed it, that index is garbage too).
// The host replaces its character at every move, so both handed out the replaced, freed one (Memory_e01900 CheckPlayer -> IsPrepared;
// the blood code scene's TearOffHostPlayerActor / player checks). Here: an answer that is not the object under its index any more (or
// pending kill / unreachable) becomes "none", and the scene's cache is cleared so its next call looks the host up again.
#define ADDR_GET_HOST_ACTOR 0x1404E2B80ULL
#define ADDR_GET_HOST_PLAYER_ACTOR 0x146FAC7E0ULL
typedef uintptr_t (*gha_fn)(void *wco);
typedef uintptr_t (*ghpa_fn)(uintptr_t sa);
static gha_fn g_orig_gha;
static ghpa_fn g_orig_ghpa;
static int actor_gone(uintptr_t o) {
    if (!o) return 0;
    if (!readable(o + 0xC, 4)) return 1;
    int idx = *(volatile int *)(o + 0xC), num = *(volatile int *)0x14429EC5CULL;
    uintptr_t items = *(volatile uintptr_t *)0x14429EC50ULL;
    if (idx < 0 || idx >= num || !items) return 1;
    uintptr_t it = items + (uintptr_t)idx * 0x18;
    if (*(volatile uintptr_t *)it != o) return 1;
    return ((*(volatile uint32_t *)(it + 8)) & 0x30000000u) != 0;
}
static uintptr_t detour_gha(void *wco) {
    uintptr_t r = g_orig_gha(wco);
    if (r && g_host_guard && actor_gone(r)) {
        static volatile LONG n; if (InterlockedIncrement(&n) <= 30) logf_("crash guard: the host-character lookup gave 0x%llX, which is gone -> none (from 0x%llX)",
            (unsigned long long)r, (unsigned long long)(uintptr_t)__builtin_return_address(0));
        return 0;
    }
    return r;
}
static uintptr_t detour_ghpa(uintptr_t sa) {
    if (g_host_guard && sa && readable(sa + 0x4D0, 8)) {
        uintptr_t c = *(volatile uintptr_t *)(sa + 0x4D0);
        if (c && actor_gone(c)) {
            *(volatile uintptr_t *)(sa + 0x4D0) = 0;
            static volatile LONG n; if (InterlockedIncrement(&n) <= 30) logf_("crash guard: scene 0x%llX had saved host character 0x%llX, which is gone -> looked up again", (unsigned long long)sa, (unsigned long long)c);
        }
    }
    uintptr_t r = g_orig_ghpa(sa);
    if (r && g_host_guard && actor_gone(r)) {
        if (sa && readable(sa + 0x4D0, 8)) *(volatile uintptr_t *)(sa + 0x4D0) = 0;
        static volatile LONG n2; if (InterlockedIncrement(&n2) <= 30) logf_("crash guard: scene 0x%llX's host-character lookup gave 0x%llX, which is gone -> none", (unsigned long long)sa, (unsigned long long)r);
        return 0;
    }
    return r;
}
#define ADDR_FADE_WAIT_UPDATE 0x1408DBC50ULL
typedef void (*fwupd_fn)(void *self, void *resp);
static fwupd_fn g_orig_fw_update;
static void detour_fw_update(void *self, void *resp) {
    uintptr_t s = (uintptr_t)self;
    uintptr_t actor = s && readable(s + 0x20, 8) ? *(uintptr_t *)(s + 0x20) : 0;
    ULONGLONG now = GetTickCount64();
    // (11-28 07:23 v2) only the HOST waits, and until his blood code scene has ENDED: his game starts its Home Base cutscene when it sees
    // the host's start, so his scene must be over first (rounds 7 / 10, he first: worked). v1 held both ways: he closed first, waited
    // 2.3 s for the host, the host's scene ended 1.4 s before his and his cutscene missed the start again.
    if (g_bc_order && g_coop_on && g_host_pc && actor && actor == g_bc_actor && g_bc_fadein_at && now - g_bc_fadein_at < 200000) {
        static uintptr_t fcur; static ULONGLONG fsince; static int fstate;
        if (s != fcur) { fcur = s; fsince = now; fstate = 0; }
        ULONGLONG ob = g_other_busy_at;
        int other_open = ob && now - ob < 2500;
        char bp[MAX_PATH + 32]; snprintf(bp, sizeof bp, "%sCoopNative.bcend", g_dir);
        if (fstate != 2) {
            if (other_open && now - fsince < 180000) {
                if (fstate == 0) {
                    fstate = 1;
                    logf_("scene: our blood code screen closed while his scene still runs -> its closing fade waits until his has ended (\"Waiting for the other player\")");
                    FILE *bf = fopen(bp, "w"); if (bf) { fputs("1", bf); fclose(bf); }
                    char wp[MAX_PATH + 32]; snprintf(wp, sizeof wp, "%sCoopNative.waiting", g_dir);
                    FILE *wf = fopen(wp, "w"); if (wf) { fprintf(wf, "2 %llu\n", (unsigned long long)now); fclose(wf); }
                }
                return;
            }
            if (fstate == 1) logf_("scene: the other player's blood code scene has ended -> our closing fade goes on (%.1f s)", (now - fsince) / 1000.0);
            fstate = 2;
            DeleteFileA(bp);
        }
    }
    g_orig_fw_update(self, resp);
}
#define ADDR_DT_WAIT_UPDATE 0x1408DBBC0ULL
typedef void (*dtupd_fn)(void *self, void *resp);
static dtupd_fn g_orig_dt_update;
// v4 (11-28 21:45 round 3: in sync, but most cutscenes waited 15 s): the guest's cutscene wait itself waits for the host's start.
// Its done check (0x147061180) needs the ready flags (+0x20C, online also +0x20D), our own move over (0x1409039B0(actor) == 0, the
// deferred-teleport check), the host's character (0x1404E2B80) and that character in its playing state (0x140901280): on the guest it
// finished 0.2 s after the host's cutscene started (21:43:54.56 -> 54.77). So for a cutscene only the HOST holds; the guest never holds
// and reports "ready" once everything but the host's start is there (the same check without its last step). The memory start is held
// on both PCs (his memory wait does not depend on the host).
typedef char (*arr_q_fn)(void *actor);
typedef uintptr_t (*arr_host_fn)(uintptr_t actor);
// (12-09 22:49 round, the scene after a restoration memory, PlaySpecialPoly "Louis_M1") the guest's wait also needs the host's
// character in its playing state (0x140901280, stub of 0x14705C280); that came 3.5 s after the host's scene started (after its turn
// and fade), so his copy ran ~4.6 s behind, one sync step behind the whole scene (WaitForOnlineMultiplaySynced), and at the end it
// waited for the host's next step after the host's copy was gone. When the host's go reaches a guest for such a scene (CoopProbe
// sends it only for the scene after a restoration memory), his wait is asked once more with that one check answering yes, on this
// thread only: both scenes start together.
#define ADDR_HOST_PLAYING 0x140901280ULL
typedef char (*hostplay_fn)(void *ch);
static hostplay_fn g_orig_hostplay;
static volatile DWORD g_force_hostplay_tid;
// (12-09 23:01 round: with only the prepare wait answered, his scene itself still started 4.2 s later - OnSpecialPolyMovieScenePlay
// came right after the host's fade-in, so the check is asked at more points) after the host's go for that scene the host's
// character counts as playing for 8 s wherever his game asks; each asking code address is logged once
static volatile ULONGLONG g_hostplay_until;
static uintptr_t g_hostplay_seen[16];
static volatile LONG g_hostplay_seen_n;
static char detour_hostplay(void *ch) {
    uintptr_t ret = (uintptr_t)__builtin_return_address(0);
    if (g_force_hostplay_tid && g_force_hostplay_tid == GetCurrentThreadId()) return 1;
    char r = g_orig_hostplay(ch);
    ULONGLONG until = g_hostplay_until;
    if (until && GetTickCount64() < until) {
        LONG n = g_hostplay_seen_n, i;
        for (i = 0; i < n && i < 16; i++) if (g_hostplay_seen[i] == ret) break;
        if (i == n && n < 16) { g_hostplay_seen[n] = ret; g_hostplay_seen_n = n + 1;
            logf_("follow-up scene: our game asks whether the host's character plays, from 0x%llX: the game says %d -> answered yes (the host's go)", (unsigned long long)ret, r); }
        return 1;
    }
    return r;
}
static int arr_guest_ready(uintptr_t actor) {
    uintptr_t m = g_scen_mgr;
    if (!m || !readable(m + 0x20C, 2)) return 0;
    if (!*(volatile uint8_t *)(m + 0x20C) || !*(volatile uint8_t *)(m + 0x20D)) return 0;
    if (!actor || !readable(actor + 0x430, 4)) return 0;
    if (((arr_q_fn)0x1409039B0ULL)((void *)actor)) return 0;          // our own move is still on
    if (!((arr_host_fn)0x1404E2B80ULL)(actor)) return 0;              // no host character (guarded lookup)
    return 1;
}
// (11-29 11:30, owner: "the phasing is seriously annoying and I still don't get why it's happening ... why does it look off on the
// host end?") study, phase_trace=1: every dither hide/show of a player character (CharacterHelper:SetActorHiddenByDither's body,
// target + bNewHidden) with the calling code address, on both PCs
#define ADDR_DITHER_IMPL 0x140509610ULL
static int ac_is_obj(uintptr_t p);
static void ac_name(uintptr_t p, char *out, size_t n);
typedef void (*dither_fn)(void *target, uint8_t hidden);
static dither_fn g_orig_dither;
static volatile LONG g_dither_logs;
static void detour_dither(void *target, uint8_t hidden) {
    uintptr_t ret = (uintptr_t)__builtin_return_address(0);
    g_orig_dither(target, hidden);
    uintptr_t a = (uintptr_t)target;
    if (!a || !ac_is_obj(a)) return;
    char nm[96] = "-", cl[96] = "-";
    ac_name(a, nm, sizeof nm);
    ac_name(*(uintptr_t *)(a + 0x10), cl, sizeof cl);
    if (!strstr(nm, "Player") && !strstr(cl, "Player")) return;
    if (InterlockedIncrement(&g_dither_logs) <= 600)
        logf_("PHASE SetActorHiddenByDither %s %s 0x%llX (%s) role %u from 0x%llX", hidden ? "HIDE" : "show", nm, (unsigned long long)a, cl,
              *(uint8_t *)(a + 0x118), (unsigned long long)ret);
}
// (11-29 14:10) the game's own character dither, found: AppCharacter +0xA10 = the value of the mesh material parameter "CharaInvisible"
// (0x142C9CA48): 0 normal, 1.0 hidden by dither (+0xA0C, CharacterHelper:SetActorHiddenByDither -> 0x140467E60(c, hidden, 1)), 2.0 too
// close to THIS PC's camera (bEnableAvoidCameraByDither +0xA14 / +0xA20, XY +0xA18 / +0xA24, Z +0xA1C / +0xA28 against the mesh socket
// named at +0xA30; camera = GameplayStatics:GetPlayerCameraManager(world, 0) = 0x141DF4230). Writers: the apply 0x140467EA0(c, on,
// force) and the per-frame check 0x145D79510(c) (decide 0x1404477A0, apply, reset to 0). phase_trace=1: every change on a player
// character, both PCs, with the caller (the game passes live characters, so no VirtualQuery per frame here).
#define ADDR_DITHER_APPLY 0x140467EA0ULL
#define ADDR_DITHER_CHECK 0x145D79510ULL
typedef void (*dapply_fn)(void *c, uint8_t on, uint8_t force);
typedef void (*dcheck_fn)(void *c);
static dapply_fn g_orig_dapply;
static dcheck_fn g_orig_dcheck;
static void phase_note(const char *via, uintptr_t a, float before, uintptr_t ret, int on, int force) {
    float after = *(float *)(a + 0xA10);
    if (after == before) return;
    char nm[96] = "-", cl[96] = "-";
    ac_name(a, nm, sizeof nm);
    ac_name(*(uintptr_t *)(a + 0x10), cl, sizeof cl);
    if (!strstr(nm, "Player") && !strstr(cl, "Player")) return;
    if (InterlockedIncrement(&g_dither_logs) <= 1500)
        logf_("PHASE CharaInvisible %s 0x%llX %.0f -> %.0f via %s (on %d force %d) | hidden-by-dither %u forced %u avoid-camera %u/%u role %u | from 0x%llX",
              nm, (unsigned long long)a, before, after, via, on, force, *(uint8_t *)(a + 0xA0C), *(uint8_t *)(a + 0xA0D),
              *(uint8_t *)(a + 0xA14), *(uint8_t *)(a + 0xA20), *(uint8_t *)(a + 0x118), (unsigned long long)ret);
}
static void detour_dapply(void *c, uint8_t on, uint8_t force) {
    uintptr_t a = (uintptr_t)c, ret = (uintptr_t)__builtin_return_address(0);
    float before = a ? *(float *)(a + 0xA10) : 0.0f;
    g_orig_dapply(c, on, force);
    if (a) phase_note("apply", a, before, ret, on, force);
}
static void detour_dcheck(void *c) {
    uintptr_t a = (uintptr_t)c, ret = (uintptr_t)__builtin_return_address(0);
    float before = a ? *(float *)(a + 0xA10) : 0.0f;
    g_orig_dcheck(c);
    if (a) phase_note("frame check", a, before, ret, -1, -1);
}
// (11-29 14:50, owner agreed: "cutscenes shared, conversations personal") story scenes started by a conversation run only on the PC that
// started them (hb6: the host's Louis press -> ScenarioManager:ExecuteFlowDiagram(e02175) 14:12:30.552, never on the guest). Every start
// through ExecuteFlowDiagram (impl 0x1408F2EF0(WorldContextObject, FlowDiagram class) -> bool; jmp thunk) is written to
// CoopNative.flowexec as "<tick> <result> <package>.<class>" (the class's outer is its package, whose name is the long path), both PCs;
// CoopProbe shares the host's story scenes with the guests (story_scene_share=1).
#define ADDR_FLOW_EXEC 0x1408F2EF0ULL
typedef uint8_t (*flowexec_fn)(void *ctx, void *cls);
static flowexec_fn g_orig_flow_exec;
// (11-30 00:15, owner: "when the guest is about to reach a point where he would start a cutscene, it tells him that the host has to
// initiate it" + "the host should also get a message saying that the guests haven't caught up to that point yet if he tries to enter a
// conversation that would cause a cutscene" + "Block until he's caught up but this should be an option in the .ini file")
// story_scene_gate=block|warn|off (with story_mode=host): a story scene that this PC's own press on a story character starts (<= 4 s):
// guest (block or warn): never started here; host (block): not started while plugins\CoopNative.scenegate says "1" (the guest still has
// held conversations; CoopProbe keeps it from his reports). A blocked start returns false to the game's caller and writes
// plugins\CoopNative.sceneblocked "<guest|host> <path>" for CoopProbe's message.
static int g_scene_gate = -1;   // 0 off, 1 warn, 2 block
static int scene_gate_mode(void) {
    if (g_scene_gate < 0) {
        char ini[8192];
        g_scene_gate = 0;
        if (read_small_file("CoopNative.ini", ini, sizeof ini) && strstr(ini, "story_mode=host")) {
            if (strstr(ini, "story_scene_gate=block")) g_scene_gate = 2;
            else if (strstr(ini, "story_scene_gate=warn")) g_scene_gate = 1;
        }
    }
    return g_scene_gate;
}
// (11-30 22:30, v0.355) which conversation a story NPC offers is decided by its Blueprint from the story points: Io's greeting
// (SelectCommonGreetingScenario) offers io_talk_e02150 while EvaluateExpression("e02150") is false. On the guest that answer followed the
// host (true right after the host's talk, while CoopProgress still held the point), so his Io offered io_normal03 and e02150 could never
// be heard (11-30 22:25, deadlock at the scene gate). story_mode=host + story_talk_override=1: ScenarioActor::EvaluateExpression
// (stub 0x1408A29A0 -> impl 0x146F9F970: (context, FString expression) -> bool; every story check in the Blueprints is one symbol)
// answers false for the symbols listed in plugins\CoopNative.heldsyms, which CoopProbe writes on the guest for the host's conversation
// points he has not heard yet. His NPCs then offer what they would offer him in single player.
// (v0.354 hooked SelectTalkScenario 0x140B44580 instead; Io's story talk never goes through it: removed.)
typedef uint8_t (*evalexpr_fn)(void *ctx, void *expr);
static evalexpr_fn g_orig_evalexpr;
static char g_held_buf[4096];
static ULONGLONG g_held_at;
static char g_held_logged[120];
static ULONGLONG g_held_logged_at;
static uint8_t detour_evalexpr(void *ctx, void *expr) {
    ULONGLONG now = GetTickCount64();
    if (now - g_held_at > 300) {
        g_held_at = now;
        if (!read_small_file("CoopNative.heldsyms", g_held_buf, sizeof g_held_buf)) g_held_buf[0] = 0;
    }
    if (!g_held_buf[0]) return g_orig_evalexpr(ctx, expr);
    // the expression is read BEFORE the call: the impl consumes (frees) the FString
    char name[120] = "";
    uintptr_t e = (uintptr_t)expr;
    if (e && readable(e, 16)) {
        const uint16_t *w = *(const uint16_t **)e;
        int n = *(int *)(e + 8);
        if (w && n > 0 && n < 110 && readable((uintptr_t)w, (size_t)n * 2)) {
            int k = 0;
            for (int i = 0; i < n - 1 && k < 110; i++) {
                if (w[i] == ' ' || w[i] == '\t') continue;
                name[k++] = (w[i] > 32 && w[i] < 127) ? (char)w[i] : '?';
            }
            name[k] = 0;
        }
    }
    uint8_t r = g_orig_evalexpr(ctx, expr);
    if (!r || !name[0]) return r;
    size_t ln = strlen(name);
    for (const char *p = g_held_buf; (p = strstr(p, name)) != NULL; p += ln) {
        char after = p[ln];
        if ((p == g_held_buf || p[-1] == '\n') && (after == 0 || after == '\n' || after == '\r')) {
            if (strcmp(g_held_logged, name) != 0 || now - g_held_logged_at > 10000) {
                snprintf(g_held_logged, sizeof g_held_logged, "%s", name);
                g_held_logged_at = now;
                logf_("held story point: EvaluateExpression(\"%s\") -> false here (a host conversation we have not heard yet)", name);
            }
            return 0;
        }
    }
    return r;
}
// (12-01, Rikka's 11-29 session, issue #1 point 6) after the session ended his game built his own world with the host's look and code name
// in memory, and the game's autosave wrote it into his save. The cause is open. save_identity_guard=1: CoopProbe compares our character's
// code name / name / body type after every session with the ones seen while alone, and on a difference writes plugins\CoopNative.saveblock;
// while it exists the game's saves are refused here (AppSaveManager::Save stub 0x1407C2D10 -> 0x146D46ED0, SaveASync stub 0x1407C3DA0 ->
// 0x146D48210; with no task started SaveASyncIsDone answers done), so the save on disk keeps his own character until the game is restarted.
typedef void (*save_fn)(void *ctx, int slot);
static save_fn g_orig_save, g_orig_save_async;
static int save_blocked(const char *what) {
    char p[MAX_PATH + 32]; snprintf(p, sizeof p, "%sCoopNative.saveblock", g_dir);
    if (GetFileAttributesA(p) == INVALID_FILE_ATTRIBUTES) return 0;
    static volatile LONG n;
    if (InterlockedIncrement(&n) <= 50) logf_("save guard: %s refused (CoopNative.saveblock: our character's identity changed after a co-op session)", what);
    return 1;
}
// (12-09, priority 3 "guest saving": his box save had no write in a whole session) every save the game asks for is logged on both
// PCs with the code that asked (the first 300), to see which saves run on the host and which never run on a guest
static volatile LONG g_save_logs;
static void save_note(const char *what, int slot) {
    if (InterlockedIncrement(&g_save_logs) > 300) return;
    char bt[300];
    rec_bt(bt, sizeof bt);
    logf_("save: the game asks %s(slot %d) (we are %s), backtrace:%s", what, slot, in_session_as_guest() ? "a guest" : "host or alone", bt);
}
// (12-09, guest_save) on the host every save also goes into the relay: CoopProbe tells the guests ("CoopSave"), whose game then saves too
// (12-09 owner: "him leaving the game should also force a save somehow so that his progress doesnt get lost") guest_save=1: when his
// game ends the session (SwitchToEndCoop / EndCooperativeMode, game thread, before the original) or its window gets WM_CLOSE (window
// procedure, game thread), the game's synchronous save runs at once (Save stub 0x1407C2D10 through its hook, so the save guard and the
// save log apply) with our controller from plugins\CoopNative.savectx (CoopProbe, every second while a guest: "<controller> <safe>
// <why>"). Only with a fresh file (< 5 s), safe 1 and a living controller; once per 5 s.
static int g_guest_save_on;
static ULONGLONG g_leave_save_at;
// (12-09 13:55 test: the synchronous Save at SwitchToEndCoop logged "done (0 ms)" and wrote nothing; the background save the
// game's menus use (SaveASync, stub 0x1407C3DA0) wrote within 0.5 s every time) -> the leave save is SaveASync too; a window close
// is held until the save file has been written (or 4 s), then the close goes on.
static int guest_leave_save(const char *why) {
    if (!g_guest_save_on) return 0;
    ULONGLONG now = GetTickCount64();
    if (g_leave_save_at && now - g_leave_save_at < 5000) return 0;
    char p[MAX_PATH + 32], buf[200] = "";
    snprintf(p, sizeof p, "%sCoopNative.savectx", g_dir);
    WIN32_FILE_ATTRIBUTE_DATA fa;
    if (!GetFileAttributesExA(p, GetFileExInfoStandard, &fa)) return 0;   // never a guest in this run
    FILETIME ft; GetSystemTimeAsFileTime(&ft);
    ULONGLONG t = ((ULONGLONG)fa.ftLastWriteTime.dwHighDateTime << 32) | fa.ftLastWriteTime.dwLowDateTime;
    ULONGLONG n = ((ULONGLONG)ft.dwHighDateTime << 32) | ft.dwLowDateTime;
    if (n < t || n - t > 5ULL * 10000000ULL) { logf_("guest save: %s, but we are not a guest in a session now -> no save here", why); return 0; }
    if (!read_small_file("CoopNative.savectx", buf, sizeof buf)) return 0;
    unsigned long long ctx = 0; int safe = 0; char reason[120] = "";
    if (sscanf(buf, "%llx %d %119[^\r\n]", &ctx, &safe, reason) < 2) return 0;
    g_leave_save_at = now;
    if (!safe) { logf_("guest save: %s, not saved now (%s) -> our last save stands", why, reason); return 0; }
    if (!obj_alive((uintptr_t)ctx)) { logf_("guest save: %s, our controller 0x%llX is gone -> our last save stands", why, ctx); return 0; }
    logf_("guest save: %s -> our game saves now (SaveASync, as the game's menus do)", why);
    ((save_fn)0x1407C3DA0ULL)((void *)(uintptr_t)ctx, -1);
    return 1;
}
// newest write time of any save file (the game's own folder; inside the guest's sandbox the box copy, as the game sees it)
static ULONGLONG gs_newest_save(void) {
    char base[MAX_PATH], pat[MAX_PATH + 32];
    if (SHGetFolderPathA(NULL, 0x001C, NULL, 0, base) != S_OK) return 0;   // the per-user local folder, as the backup code below uses
    ULONGLONG best = 0;
    snprintf(pat, sizeof pat, "%s\\CodeVein\\Saved\\SaveGames\\*", base);
    WIN32_FIND_DATAA d;
    HANDLE h = FindFirstFileA(pat, &d);
    if (h == INVALID_HANDLE_VALUE) return 0;
    do {
        if (!(d.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) || d.cFileName[0] == '.') continue;
        char sub[MAX_PATH + 64];
        snprintf(sub, sizeof sub, "%s\\CodeVein\\Saved\\SaveGames\\%s\\*.sav", base, d.cFileName);
        WIN32_FIND_DATAA e;
        HANDLE g = FindFirstFileA(sub, &e);
        if (g == INVALID_HANDLE_VALUE) continue;
        do {
            ULONGLONG t = ((ULONGLONG)e.ftLastWriteTime.dwHighDateTime << 32) | e.ftLastWriteTime.dwLowDateTime;
            if (t > best) best = t;
        } while (FindNextFileA(g, &e));
        FindClose(g);
    } while (FindNextFileA(h, &d));
    FindClose(h);
    return best;
}
static volatile LONG g_close_pass;
static ULONGLONG g_close_before;
static WNDPROC g_orig_wndproc;
static HWND g_gs_hwnd;
static DWORD WINAPI gs_close_later(LPVOID unused) {
    (void)unused;
    ULONGLONG t0 = GetTickCount64(), done = 0;
    while (GetTickCount64() - t0 < 4000) {
        Sleep(100);
        if (gs_newest_save() > g_close_before) { Sleep(300); done = GetTickCount64() - t0; break; }
    }
    logf_("guest save: %s -> the window closes now", done ? "our save is written" : "no save file change within 4 s");
    InterlockedExchange(&g_close_pass, 1);
    PostMessageW(g_gs_hwnd, WM_CLOSE, 0, 0);
    return 0;
}
static LRESULT CALLBACK gs_wndproc(HWND h, UINT m, WPARAM w, LPARAM l) {
    if (m == WM_CLOSE && !g_close_pass) {
        ULONGLONG before = gs_newest_save();
        if (guest_leave_save("our game window is being closed")) {
            g_close_before = before;
            CreateThread(NULL, 0, gs_close_later, NULL, 0, NULL);
            return 0;   // the close comes again once the save is on disk
        }
    }
    return CallWindowProcW(g_orig_wndproc, h, m, w, l);
}
// (01-01, I-24) the window by its size, not its class: the class is a GUID here, not "UnrealWindow", so this never ran before.
// Checked every second: a window that is gone (the start picture) is replaced by the next one
static BOOL CALLBACK sw_find_window(HWND h, LPARAM lp);
static DWORD WINAPI gs_window_thread(LPVOID unused) {
    (void)unused;
    for (;; Sleep(1000)) {
        if (g_close_pass) return 0;
        if (g_gs_hwnd && IsWindow(g_gs_hwnd)) continue;
        HWND h = NULL; EnumWindows(sw_find_window, (LPARAM)&h);
        if (!h) continue;
        WNDPROC was = (WNDPROC)GetWindowLongPtrW(h, GWLP_WNDPROC);
        if (!was || was == gs_wndproc) continue;
        g_orig_wndproc = was;   // before ours is in: a message can come at once
        g_gs_hwnd = h;
        SetWindowLongPtrW(h, GWLP_WNDPROC, (LONG_PTR)gs_wndproc);
        logf_("guest save: our game window 0x%llX watched (closing it saves first while we are a guest)", (unsigned long long)(uintptr_t)h);
    }
}
// ---- Screen watch (12-31, owner: "go ahead with the jank measuring and the mark key") screen_watch=1 (test copies): the brightness of
// our own game window 10 times a second, from a copy of what the window shows (PrintWindow with PW_CLIENTONLY | PW_RENDERFULLCONTENT:
// the picture as the player sees it, fades and loading screens included; a 48 x 27 grid of points, mean of 0..255). Logged when the
// picture changes between black (mean below 12) and a picture (above 24): how long it stayed, and how long the change took, from the
// last sample of the old state until the new one reached 80% of its level 0.6 s later (a cut = one sample step; a fade = longer).
// Bright moments (mean above 190: the flash of light at a memory start) are logged with their length. Nothing on the screen is touched;
// the last 30 s are kept for a mark ("screendump <tag>" -> plugins\mark-<tag>-screen.txt). Read live: the switch is checked every 3 s.
static int sw_mean(HWND h, HDC mdc, HBITMAP *bmp, void **bits, int *bw, int *bh, int *hi) {
    RECT rc;
    if (!GetClientRect(h, &rc)) return -1;
    int w = rc.right - rc.left, ht = rc.bottom - rc.top;
    if (w < 16 || ht < 16) return -1;
    if (!*bmp || w != *bw || ht != *bh) {
        BITMAPINFO bi; memset(&bi, 0, sizeof bi);
        bi.bmiHeader.biSize = sizeof bi.bmiHeader; bi.bmiHeader.biWidth = w; bi.bmiHeader.biHeight = -ht;
        bi.bmiHeader.biPlanes = 1; bi.bmiHeader.biBitCount = 32; bi.bmiHeader.biCompression = BI_RGB;
        void *nb = NULL;
        HBITMAP b = CreateDIBSection(mdc, &bi, DIB_RGB_COLORS, &nb, NULL, 0);
        if (!b || !nb) { if (b) DeleteObject(b); return -1; }
        HGDIOBJ old = SelectObject(mdc, b);
        if (*bmp && old == (HGDIOBJ)*bmp) DeleteObject(*bmp);
        *bmp = b; *bits = nb; *bw = w; *bh = ht;
    }
    if (!PrintWindow(h, mdc, 3)) return -2;
    GdiFlush();
    const unsigned char *px = (const unsigned char *)*bits;
    unsigned long long sum = 0; int n = 0, bright = 0;
    for (int gy = 0; gy < 27; gy++) {
        int y = (2 * gy + 1) * ht / 54;
        for (int gx = 0; gx < 48; gx++) {
            int x = (2 * gx + 1) * w / 96;
            const unsigned char *q = px + ((size_t)y * (size_t)w + (size_t)x) * 4;   // B G R A
            int l = (q[2] * 299 + q[1] * 587 + q[0] * 114) / 1000;
            sum += (unsigned long long)l; n++;
            if (l > 200) bright++;
        }
    }
    *hi = bright * 100 / n;
    return (int)(sum / (unsigned long long)n);
}
static int sw_at(LONG i) { return g_sw_ring[i % SW_RING].l; }
static void fr_lock(void) {
    if (InterlockedCompareExchange(&g_fr_lock_init, 1, 0) == 0) { InitializeCriticalSection(&g_fr_lock); InterlockedExchange(&g_fr_lock_init, 2); }
    while (g_fr_lock_init != 2) Sleep(0);
    EnterCriticalSection(&g_fr_lock);
}
static void fr_request(int kind, const char *args) {
    char tag[48] = ""; int secs = kind == 1 ? 15 : 20, j = 0;
    for (const char *q = args; *q && *q != ' ' && j < 40; q++) if ((*q >= '0' && *q <= '9') || (*q >= 'A' && *q <= 'Z') || (*q >= 'a' && *q <= 'z') || *q == '-' || *q == '_') tag[j++] = *q;
    tag[j] = 0;
    const char *sp = strchr(args, ' ');
    if (sp) { int v = atoi(sp + 1); if (v > 0 && v <= 120) secs = v; }
    if (!j) snprintf(tag, sizeof tag, "x");
    fr_lock();
    snprintf(g_fr_req_tag, sizeof g_fr_req_tag, "%s", tag);
    g_fr_req_secs = secs; g_fr_req_kind = kind;
    LeaveCriticalSection(&g_fr_lock);
    logf_("frame recorder: %s %s (%d s) asked for", kind == 1 ? "the last seconds as" : "recording forward into", tag, secs);
}
static void fr_write_bmp(const char *dir, ULONGLONG t, const unsigned char *px) {
    SYSTEMTIME st; GetLocalTime(&st);
    long long nowms = ((st.wHour * 60LL + st.wMinute) * 60LL + st.wSecond) * 1000LL + st.wMilliseconds;
    long long ms = nowms - (long long)(GetTickCount64() - t);
    if (ms < 0) ms += 86400000LL;
    char path[MAX_PATH + 96];
    snprintf(path, sizeof path, "%s\\%02lld%02lld%02lld-%03lld.bmp", dir, ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000);
    FILE *f = fopen(path, "wb");
    if (!f) return;
    unsigned int row = FR_W * 3, img = row * FR_H;
    unsigned char h[54] = {'B', 'M'};
    unsigned int fsz = 54 + img;
    memcpy(h + 2, &fsz, 4); h[10] = 54; h[14] = 40;
    int w = FR_W, hh = FR_H; memcpy(h + 18, &w, 4); memcpy(h + 22, &hh, 4);
    h[26] = 1; h[28] = 24; memcpy(h + 34, &img, 4);
    fwrite(h, 1, 54, f);
    for (int y = FR_H - 1; y >= 0; y--) fwrite(px + (size_t)y * row, 1, row, f);   // BMP rows go bottom-up
    fclose(f);
}
static char g_fr_dir[MAX_PATH + 64]; static ULONGLONG g_fr_until;   // recording forward (sw_thread only)
static void fr_take(const unsigned char *bits, int bw, int bh, ULONGLONG now) {
    if (!g_fr_buf) { g_fr_buf = (unsigned char *)malloc((size_t)FR_RING * FR_W * FR_H * 3); if (!g_fr_buf) return; }
    LONG i = g_fr_n % FR_RING;
    unsigned char *dst = g_fr_buf + (size_t)i * FR_W * FR_H * 3;
    for (int y = 0; y < FR_H; y++) {
        // (2027-01-02) the average of the whole block, not one pixel of it: thin HUD lines came out white or black by chance
        int y0 = y * bh / FR_H, y1 = (y + 1) * bh / FR_H; if (y1 <= y0) y1 = y0 + 1; if (y1 > bh) y1 = bh;
        unsigned char *d = dst + (size_t)y * FR_W * 3;
        for (int x = 0; x < FR_W; x++) {
            int x0 = x * bw / FR_W, x1 = (x + 1) * bw / FR_W; if (x1 <= x0) x1 = x0 + 1; if (x1 > bw) x1 = bw;
            unsigned int c0 = 0, c1 = 0, c2 = 0, n = 0;
            for (int yy = y0; yy < y1; yy++) {
                const unsigned char *q = bits + ((size_t)yy * (size_t)bw + (size_t)x0) * 4;
                for (int xx = x0; xx < x1; xx++) { c0 += q[0]; c1 += q[1]; c2 += q[2]; n++; q += 4; }
            }
            if (!n) n = 1;
            d[0] = (unsigned char)(c0 / n); d[1] = (unsigned char)(c1 / n); d[2] = (unsigned char)(c2 / n); d += 3;
        }
    }
    g_fr_t[i] = now;
    InterlockedIncrement(&g_fr_n);
    // a request from the command file: done here, on this thread (writing frames must not stall the game thread)
    int kind = 0, secs = 0; char tag[48] = "";
    if (g_fr_req_kind) {
        fr_lock();
        kind = (int)g_fr_req_kind; secs = (int)g_fr_req_secs; snprintf(tag, sizeof tag, "%s", g_fr_req_tag); g_fr_req_kind = 0;
        LeaveCriticalSection(&g_fr_lock);
    }
    if (kind) {
        char dir[MAX_PATH + 64];
        snprintf(dir, sizeof dir, "%sframes", g_dir); CreateDirectoryA(dir, NULL);
        snprintf(dir, sizeof dir, "%sframes\\%s", g_dir, tag); CreateDirectoryA(dir, NULL);
        if (kind == 1) {
            int n = 0; LONG have = g_fr_n < FR_RING ? g_fr_n : FR_RING;
            for (LONG k = g_fr_n - have; k < g_fr_n; k++) {
                LONG r = k % FR_RING;
                if (now - g_fr_t[r] <= (ULONGLONG)secs * 1000ULL) { fr_write_bmp(dir, g_fr_t[r], g_fr_buf + (size_t)r * FR_W * FR_H * 3); n++; }
            }
            logf_("frame recorder: %d frame(s) of the last %d s -> %s", n, secs, dir);
        } else {
            snprintf(g_fr_dir, sizeof g_fr_dir, "%s", dir); g_fr_until = now + (ULONGLONG)secs * 1000ULL;
            logf_("frame recorder: recording into %s for %d s", dir, secs);
        }
    }
    if (g_fr_until) {
        if (now <= g_fr_until) fr_write_bmp(g_fr_dir, now, dst);
        else { g_fr_until = 0; logf_("frame recorder: recording into %s done", g_fr_dir); }
    }
}
// our game window: the largest visible top-level window of our process without an owner (12-31: not by its class: the window class
// is not "UnrealWindow" here, and inside the Sandboxie box it carries the box's prefix; the IME helper windows are left out by size)
static BOOL CALLBACK sw_find_window(HWND h, LPARAM lp) {
    DWORD pid = 0; GetWindowThreadProcessId(h, &pid);
    if (pid != GetCurrentProcessId() || !IsWindowVisible(h) || GetWindow(h, GW_OWNER)) return TRUE;
    RECT rc;
    if (!GetClientRect(h, &rc)) return TRUE;
    LONG area = (rc.right - rc.left) * (rc.bottom - rc.top);
    HWND *best = (HWND *)lp;
    RECT br;
    if (rc.right - rc.left >= 320 && rc.bottom - rc.top >= 200 && (!*best || (GetClientRect(*best, &br) && area > (br.right - br.left) * (br.bottom - br.top)))) *best = h;
    return TRUE;
}
static DWORD WINAPI sw_thread(LPVOID unused) {
    (void)unused;
    HWND h = NULL; HDC mdc = NULL; HBITMAP bmp = NULL; void *bits = NULL;
    int bw = 0, bh = 0, on = 0, state = -1, fails = 0, cost_n = 0, bright = 0, peak = 0, rec_on = 0, watch_on = 0;
    ULONGLONG read_at = 0, state_at = 0, bright_at = 0, cost_sum = 0;
    LONG last_old = -1;        // ring index of the last sample still in the old state
    LONG pend_from = -1;       // a change to a picture, judged 0.6 s later
    ULONGLONG pend_at = 0; double pend_held = 0;
    for (;;) {
        Sleep(on ? 100 : 2000);
        ULONGLONG now = GetTickCount64();
        if (now - read_at >= 3000) {
            read_at = now;
            static char ini[32768];
            int have = read_small_file("CoopNative.ini", ini, sizeof ini);
            int rec = have && strstr(ini, "\nframe_rec=1") != NULL;
            if (rec != rec_on) { rec_on = rec; logf_("frame recorder: %s", rec ? "on (the last 15 s of small frames kept; framedump / framerec write them)" : "off"); }
            watch_on = have && strstr(ini, "\nscreen_watch=1") != NULL;
            int want = watch_on || rec_on;
            if (want != on) {
                on = want; state = -1; state_at = 0; pend_from = -1; bright = 0;
                char sp[MAX_PATH + 40];
                snprintf(sp, sizeof sp, "%sCoopNative.screen", g_dir);
                DeleteFileA(sp);
                logf_("screen watch: %s", on ? (watch_on ? "on (our window's brightness, 10 times a second, log only)" : "copies of our window for the frame recorder only") : "off");
            }
        }
        if (!on) continue;
        if (!h || !IsWindow(h)) {
            h = NULL; EnumWindows(sw_find_window, (LPARAM)&h);
            if (!h) continue;
            char cls[128] = ""; GetClassNameA(h, cls, sizeof cls);
            logf_("screen watch: our game window 0x%llX (class '%s')", (unsigned long long)(uintptr_t)h, cls);
        }
        if (!mdc) { HDC sdc = GetDC(NULL); mdc = CreateCompatibleDC(sdc); ReleaseDC(NULL, sdc); if (!mdc) continue; }
        int hi = 0;
        ULONGLONG c0 = GetTickCount64();
        int l = sw_mean(h, mdc, &bmp, &bits, &bw, &bh, &hi);
        ULONGLONG c1 = GetTickCount64();
        if (l < 0) {
            if (++fails == 1 || fails % 600 == 0) logf_("screen watch: no copy of our window (%s)", l == -2 ? "PrintWindow failed" : "no picture size");
            continue;
        }
        if (rec_on && bits) fr_take((const unsigned char *)bits, bw, bh, now);
        if (!watch_on) continue;
        LONG i = InterlockedIncrement(&g_sw_n) - 1;
        g_sw_ring[i % SW_RING].t = now; g_sw_ring[i % SW_RING].l = (unsigned char)l; g_sw_ring[i % SW_RING].hi = (unsigned char)hi;
        cost_sum += c1 - c0; cost_n++;
        if (i == 0) logf_("screen watch: our window %dx%d, first mean brightness %d of 255", bw, bh, l);
        if (cost_n == 100) { logf_("screen watch: a copy of our window takes %.1f ms on average", (double)cost_sum / cost_n); }
        // a change to a picture is judged once the picture has settled (0.6 s): the rise time to 80% of its level
        if (pend_from >= 0 && now - pend_at >= 600) {
            int target = 0;
            for (LONG k = pend_from + 1; k <= i; k++) if (sw_at(k) > target) target = sw_at(k);
            LONG hit = i;
            for (LONG k = pend_from + 1; k <= i; k++) if (sw_at(k) * 10 >= target * 8) { hit = k; break; }
            double rise = (double)(g_sw_ring[hit % SW_RING].t - g_sw_ring[pend_from % SW_RING].t) / 1000.0;
            int steps = (int)(hit - pend_from);
            logf_("screen: black %.1f s -> picture in %.2f s (%s, %d step%s, mean %d -> %d)", pend_held, rise, steps <= 1 ? "a cut" : "a fade",
                  steps, steps == 1 ? "" : "s", sw_at(pend_from), target);
            pend_from = -1;
        }
        int ns = l < 12 ? 0 : (l > 24 ? 1 : -1);
        if (ns >= 0 && ns != state) {
            if (state == 0 && ns == 1 && last_old >= 0) {
                pend_from = last_old; pend_at = now; pend_held = (double)(g_sw_ring[last_old % SW_RING].t - state_at) / 1000.0;
            } else if (state == 1 && ns == 0 && last_old >= 0) {
                // the fall: from the last sample at 80% of the picture's level (the 0.6 s before) to this first black one
                int level = 0;
                for (LONG k = last_old; k >= 0 && k > i - SW_RING && now - g_sw_ring[k % SW_RING].t <= 1200; k--) if (sw_at(k) > level) level = sw_at(k);
                LONG from = last_old;
                for (LONG k = last_old; k >= 0 && k > i - SW_RING && now - g_sw_ring[k % SW_RING].t <= 1200; k--) if (sw_at(k) * 10 >= level * 8) { from = k; break; }
                double fall = (double)(now - g_sw_ring[from % SW_RING].t) / 1000.0;
                int steps = (int)(i - from);
                logf_("screen: picture %.1f s -> black in %.2f s (%s, %d step%s, mean %d -> %d)", (double)(g_sw_ring[last_old % SW_RING].t - state_at) / 1000.0,
                      fall, steps <= 1 ? "a cut" : "a fade", steps, steps == 1 ? "" : "s", level, l);
                pend_from = -1;
            } else if (state < 0 && state_at == 0) logf_("screen: starts %s (mean %d)", ns ? "with a picture" : "black", l);
            state = ns; state_at = now;
            {   // the state for CoopProbe's jank watch (a character's jump while the screen is black is not seen)
                char sp[MAX_PATH + 40];
                snprintf(sp, sizeof sp, "%sCoopNative.screen", g_dir);
                FILE *sf = fopen(sp, "w");
                if (sf) { fprintf(sf, "%d\n", ns); fclose(sf); }
            }
        }
        if (ns >= 0 && ns == state) last_old = i;
        if (l > 190) { if (!bright) { bright = 1; bright_at = now; peak = l; } else if (l > peak) peak = l; }
        else if (bright && l < 170) {
            bright = 0;
            logf_("screen: bright for %.2f s (peak mean %d)", (double)(now - bright_at) / 1000.0, peak);
        }
    }
    return 0;
}
static void sw_dump(const char *tag) {
    char t[48]; int j = 0;
    for (const char *q = tag; *q && j < 40; q++) if ((*q >= '0' && *q <= '9') || (*q >= 'A' && *q <= 'Z') || (*q >= 'a' && *q <= 'z') || *q == '-' || *q == '_') t[j++] = *q;
    t[j] = 0;
    if (!j) snprintf(t, sizeof t, "x");
    char path[MAX_PATH + 64];
    snprintf(path, sizeof path, "%smark-%s-screen.txt", g_dir, t);
    FILE *f = fopen(path, "w");
    if (!f) { logf_("screendump: could not write %s", path); return; }
    LONG n = g_sw_n;
    ULONGLONG now = GetTickCount64();
    SYSTEMTIME st; GetLocalTime(&st);
    long long nowms = ((st.wHour * 60LL + st.wMinute) * 60LL + st.wSecond) * 1000LL + st.wMilliseconds;
    fprintf(f, "# our window's mean brightness (0..255) and the share of bright points (%%), last %d samples, newest last\n", n < SW_RING ? (int)n : SW_RING);
    for (LONG k = n > SW_RING ? n - SW_RING : 0; k < n; k++) {
        sw_sample s = g_sw_ring[k % SW_RING];
        long long ms = nowms - (long long)(now - s.t);
        if (ms < 0) ms += 86400000LL;
        fprintf(f, "%02lld:%02lld:%02lld.%03lld %3d %3d\n", ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000, s.l, s.hi);
    }
    fclose(f);
    logf_("screendump: %ld sample(s) -> %s", n < SW_RING ? n : (LONG)SW_RING, path);
}
static void detour_save(void *ctx, int slot) {
    save_note("Save", slot); if (save_blocked("Save")) return; g_orig_save(ctx, slot);
    if (!in_session_as_guest()) relay_append("save");
}
static void detour_save_async(void *ctx, int slot) {
    save_note("SaveASync", slot); if (save_blocked("SaveASync")) return; g_orig_save_async(ctx, slot);
    if (!in_session_as_guest()) relay_append("save");
}
static uint8_t detour_flow_exec(void *ctx, void *cls) {
    uintptr_t ret = (uintptr_t)__builtin_return_address(0);
    uintptr_t c = (uintptr_t)cls;
    char cn[160] = "?", pn[256] = "?";
    if (c && ac_is_obj(c)) {
        ac_name(c, cn, sizeof cn);
        uintptr_t pk = *(uintptr_t *)(c + 0x20);
        if (pk && ac_is_obj(pk)) ac_name(pk, pn, sizeof pn);
    }
    ULONGLONG now = GetTickCount64(), tp = g_talk_press_at;
    long long talk_ms = tp ? (long long)(now - tp) : -1;
    if (talk_ms >= 0 && talk_ms <= 4000 && strncmp(cn, "BP_ScenarioFlowDiagram_e", 24) == 0) {
        int mode = scene_gate_mode();
        const char *who = NULL;
        if (mode >= 1 && !g_host_pc) who = "guest";
        else if (mode == 2 && g_host_pc) {
            char g[16];
            if (read_small_file("CoopNative.scenegate", g, sizeof g) && g[0] == '1') who = "host";
        }
        // (11-30 22:50, owner: "his screen was just stuck and then after my loading screen was gone, the cutscene started without him")
        // the host's shared e02175 reached him 2.3 s after his last press on Louis, so this gate took it for his own start and refused it
        // (ExecuteFlowDiagram false at 22:50:08); the host's preparation gave up waiting and played it alone. A scene the partner shares
        // is started by CoopProbe, which names it in plugins\CoopNative.sceneallow for the moment of the call: never blocked.
        if (who) {
            char al[512];
            if (read_small_file("CoopNative.sceneallow", al, sizeof al) && al[0] && strstr(al, cn)) {
                logf_("FLOW ExecuteFlowDiagram %s.%s: the partner's shared scene -> not held by story_scene_gate (%s; our press %lld ms before)", pn, cn, who, talk_ms);
                who = NULL;
            }
        }
        if (who) {
            logf_("FLOW ExecuteFlowDiagram %s.%s NOT started (story_scene_gate, %s; our press %lld ms before)", pn, cn, who, talk_ms);
            char bp[MAX_PATH + 32]; snprintf(bp, sizeof bp, "%sCoopNative.sceneblocked", g_dir);
            FILE *bf = fopen(bp, "a"); if (bf) { fprintf(bf, "%s %s.%s\n", who, pn, cn); fclose(bf); }
            return 0;
        }
    }
    uint8_t r = g_orig_flow_exec(ctx, cls);
    logf_("FLOW ExecuteFlowDiagram %s.%s -> %u (from 0x%llX; our last press on a story character %lld ms before)", pn, cn, r, (unsigned long long)ret, talk_ms);
    char fp[MAX_PATH + 32];
    snprintf(fp, sizeof fp, "%sCoopNative.flowexec", g_dir);
    FILE *f = fopen(fp, "a");
    if (f) { fprintf(f, "%llu %u t%lld %s.%s\n", (unsigned long long)now, r, talk_ms, pn, cn); fclose(f); }
    return r;
}
// (11-29 15:10, hb7: the shared e02175 left the guest on its loading screen) the game's own scene-start handshake: a PC whose models are
// ready reports it (models-ready callback 0x14706C6A0 -> ScenarioPlayerComponent 0x140B50130 = ServerSetReadyToPlay; without the
// component the flag is set locally, 0x140914130 -> 0x147087C80: scenario manager +0x20C own / +0x20D partner). The Home Base scene that
// worked had the guest preparing 2.6 s BEFORE the host, and his "own ready" came 15 ms after the host's preparation finished; with
// e02175 he started preparing after the host had finished, and his "own ready" never came. So for a shared story scene the host's
// preparation does not finish until the guest's copy prepares too: while CoopNative.flowhold exists (CoopProbe writes it when it
// shares a scene and removes it on the guest's "preparing" report, 12 s at most) the host's cutscene wait is not updated; 15 s at
// most here as well.
static int arr_flow_hold(ULONGLONG now, uintptr_t self) {
    static ULONGLONG checked, since; static int on; static uintptr_t cur;
    if (now - checked >= 100) {
        checked = now;
        char fp[MAX_PATH + 32];
        snprintf(fp, sizeof fp, "%sCoopNative.flowhold", g_dir);
        on = GetFileAttributesA(fp) != INVALID_FILE_ATTRIBUTES;
    }
    if (!on) { cur = 0; return 0; }
    if (self != cur) { cur = self; since = now; logf_("arrival gate: shared story scene -> our cutscene preparation waits until the guest's copy prepares too"); }
    if (now - since > 15000) {
        static uintptr_t capped;
        if (capped != self) { capped = self; logf_("arrival gate: shared story scene: 15 s without the guest's copy -> our preparation goes on"); }
        return 0;
    }
    return 1;
}
// study (story_scene_share=1, both PCs): the handshake's steps
#define ADDR_MODELS_READY 0x14706C6A0ULL
#define ADDR_SET_READY 0x140914130ULL
#define ADDR_READY_NOTIFY 0x140B50130ULL
typedef void (*mready_fn)(void *iface);
typedef void (*setready_fn)(void *ctx, uint8_t own);
typedef void (*rnotify_fn)(void *comp, uint8_t own);
static mready_fn g_orig_mready;
static setready_fn g_orig_setready;
static rnotify_fn g_orig_rnotify;
static volatile LONG g_ready_logs;
static void detour_mready(void *iface) {
    uintptr_t a = iface ? (uintptr_t)iface - 0x428 : 0;
    char nm[96] = "?";
    if (a && ac_is_obj(a)) ac_name(a, nm, sizeof nm);
    if (InterlockedIncrement(&g_ready_logs) <= 400) logf_("HANDSHAKE models ready on %s 0x%llX", nm, (unsigned long long)a);
    g_orig_mready(iface);
}
static volatile ULONGLONG g_seen_ready_at[2];   // [1] the host's ready (+0x20C), [0] the guest's ready (+0x20D)
static volatile LONG g_ready_restoring;
static uintptr_t g_ready_done_for;   // the wait the restore was done for (once per wait; forgotten with the timestamps)
static void ready_seen_forget(void) { g_seen_ready_at[0] = g_seen_ready_at[1] = 0; g_ready_done_for = 0; }
static void detour_setready(void *ctx, uint8_t own) {
    if (InterlockedIncrement(&g_ready_logs) <= 400) logf_("HANDSHAKE ready flag set here: %s", own ? "the host is ready (+0x20C)" : "the guest is ready (+0x20D)");
    if (!g_ready_restoring) g_seen_ready_at[own ? 1 : 0] = GetTickCount64();
    g_orig_setready(ctx, own);
}
// (11-29 16:10, self-run test 1: the host's ready reached the guest 0.2 s before his copy of the scene started; his preparation's
// start cleared both flags (25.622 "own 0 partner 0"), only his own ready came back, so his wait never finished and he sat on the
// loading screen) the other side's ready that arrived before our preparation cleared it is set again, through the game's own setter,
// once per wait and within 30 s: the state the two PCs would have with the messages in order. Forgotten once a scene of ours plays.
static void arr_ready_restore(uintptr_t self, ULONGLONG now, int host) {
    uintptr_t m = g_scen_mgr;
    if (!m || !readable(m + 0x20C, 2) || !readable(self + 0x20, 8)) return;
    uintptr_t actor = *(uintptr_t *)(self + 0x20);
    if (!actor) return;
    int k = host ? 0 : 1;   // the OTHER side's ready: on the host the guest's (+0x20D), on the guest the host's (+0x20C)
    ULONGLONG at = g_seen_ready_at[k];
    if (*(volatile uint8_t *)(m + (k ? 0x20C : 0x20D)) || !at || now - at > 30000 || g_ready_done_for == self) return;
    g_ready_done_for = self;
    logf_("arrival gate: the %s's ready came %.1f s ago, before our preparation cleared it -> set again", k ? "host" : "guest", (now - at) / 1000.0);
    InterlockedExchange(&g_ready_restoring, 1);
    ((void (*)(void *, uint8_t))0x140914130ULL)((void *)actor, (uint8_t)k);
    InterlockedExchange(&g_ready_restoring, 0);
}
static void detour_rnotify(void *comp, uint8_t own) {
    if (InterlockedIncrement(&g_ready_logs) <= 400) logf_("HANDSHAKE ready sent through the scenario player component 0x%llX: %s", (unsigned long long)(uintptr_t)comp, own ? "own" : "partner");
    g_orig_rnotify(comp, own);
}
// (11-29 20:10, float rec, asi 375c1d77: on the guest's PC the host's character's base mesh offset Z (ACharacter::BaseTranslationOffset,
// +0x464, Z +0x46C) went from -78 to about 0 whenever the host walked, so the network smoothing drew its mesh 78 too high; set back
// by the intro restore, up again within 0.4 s) study, float_rec=1: the game's two writers of that Z (exe scan of float stores to +0x46C):
// 0x14046E8F0 (body 0x145DD9670): Z = Mesh (+0x3E8) RelativeLocation.Z (+0x16C) when they differ, if the mesh is valid; one caller
// 0x1467C4E41 (after an IsA check on the character); 0x1404693A0 (body 0x145DCEED0): Z = this->vfunc[0x2B0](), virtual (4 vtables).
// Logged only when the value changes: the character, before -> after, the mesh's relative Z, exe addresses on the stack.
typedef void (*btoz_fn)(void *ch);
static btoz_fn g_orig_bto_mesh, g_orig_bto_virt;
static volatile LONG g_bto_logs;
static void bto_note(const char *which, uintptr_t c, float before, void **retp) {
    if (!readable(c + 0x3E8, 0x90)) return;
    float after = *(volatile float *)(c + 0x46C);
    // (20:33 second run: the game's copy runs every frame while a character walks, +-2 jitter: 400 lines in 9 s) jumps of 5+ only
    if (fabsf(after - before) < 5.0f) return;
    char nm[96]; ac_name(c, nm, sizeof nm);
    // (20:30 first run: the virtual also runs on enemy anim instances, where +0x46C is another field: 200 lines in 15 s) players only
    if (strncmp(nm, "BP_Player", 9) != 0) return;
    if (InterlockedIncrement(&g_bto_logs) > 400) return;
    uintptr_t m = *(uintptr_t *)(c + 0x3E8);
    float mz = (m && readable(m + 0x16C, 4)) ? *(volatile float *)(m + 0x16C) : -99999.0f;
    char st[160]; int sl = 0, k = 0;
    st[0] = 0;
    for (int i = 0; i < 64 && k < 6; i++) {
        uintptr_t v = (uintptr_t)retp[i];
        if (v >= 0x140001000ULL && v < 0x156179000ULL) { sl += snprintf(st + sl, sizeof st - sl, " %llX", (unsigned long long)v); k++; if (sl >= (int)sizeof st - 20) break; }
    }
    logf_("FLOAT base Z of %s 0x%llX: %.1f -> %.1f (mesh relative Z %.1f) by %s; stack%s", nm, (unsigned long long)c, before, after, mz, which, st);
}
static void detour_bto_mesh(void *ch) {
    uintptr_t c = (uintptr_t)ch;
    float before = readable(c + 0x46C, 4) ? *(volatile float *)(c + 0x46C) : 0.0f;
    void *here = 0;
    g_orig_bto_mesh(ch);
    bto_note("the mesh copy 0x14046E8F0", c, before, (void **)&here);
}
static void detour_bto_virt(void *ch) {
    uintptr_t c = (uintptr_t)ch;
    float before = readable(c + 0x46C, 4) ? *(volatile float *)(c + 0x46C) : 0.0f;
    void *here = 0;
    g_orig_bto_virt(ch);
    bto_note("the virtual 0x1404693A0", c, before, (void **)&here);
}
static void arr_wait_update(int kind, void *self, void *resp, dtupd_fn orig) {
    uintptr_t r = (uintptr_t)resp;
    if (!g_arr_on || !g_coop_on || !r || !readable(r + 0x68, 0x10)) { orig(self, resp); return; }
    if (kind == 1 && !g_host_pc) {   // guest, cutscene: watched, never held
        ULONGLONG now = GetTickCount64();
        if ((uintptr_t)self != g_arr_cur || now - g_arr_last_upd > 3000) {
            if ((uintptr_t)self != g_arr_cur && g_arr_cur && now - g_arr_last_upd < 500) { orig(self, resp); return; }
            g_arr_cur = (uintptr_t)self; g_arr_start_at = now; g_arr_state = 1; g_arr_kind = 1; g_arr_go_due = 0;
            arr_go_clear();   // (12-09) a go left from an earlier scene must not start this one
            logf_("arrival gate: our cutscene wait 0x%llX starts (the host's start decides ours)", (unsigned long long)(uintptr_t)self);
            arr_publish();
        }
        g_arr_last_upd = now;
        if (g_orig_setready) arr_ready_restore((uintptr_t)self, now, 0);
        uint8_t rm0 = *(volatile uint8_t *)(r + 0x70);
        int forced = 0;
        if (g_orig_hostplay && g_arr_state == 2 && g_arr_go_due && now >= g_arr_go_due) {
            g_force_hostplay_tid = GetCurrentThreadId(); forced = 1;
            if (!g_hostplay_until || now > g_hostplay_until) { g_hostplay_seen_n = 0; g_hostplay_until = now + 8000; }
        }
        orig(self, resp);
        if (forced) g_force_hostplay_tid = 0;
        if (!rm0 && *(volatile uint8_t *)(r + 0x70)) {
            ready_seen_forget();
            g_arr_go_due = 0;
            logf_("arrival gate: our cutscene plays (%.1f s after its wait started%s)", (now - g_arr_start_at) / 1000.0,
                  forced ? ", at the host's go: together with the host's" : "");
            g_arr_cur = 0; g_arr_state = 0;
            arr_publish();
            return;
        }
        LONG s = arr_guest_ready(readable((uintptr_t)self + 0x20, 8) ? *(uintptr_t *)((uintptr_t)self + 0x20) : 0) ? 2 : 1;
        if (s != g_arr_state) {
            g_arr_state = s;
            if (s == 2) logf_("arrival gate: our cutscene is ready apart from the host's start (%.1f s)", (now - g_arr_start_at) / 1000.0);
            arr_publish();
        }
        return;
    }
    ULONGLONG now = GetTickCount64();
    if ((uintptr_t)self != g_arr_cur || now - g_arr_last_upd > 3000) {
        // a second wait while the first is still asked: only the first is gated
        if ((uintptr_t)self != g_arr_cur && g_arr_cur && now - g_arr_last_upd < 500) { orig(self, resp); return; }
        g_arr_cur = (uintptr_t)self; g_arr_start_at = now; g_arr_ready_at = 0; g_arr_state = 1; g_arr_kind = kind; g_arr_go_due = 0;
        arr_go_clear();
        logf_("arrival gate: our %s wait 0x%llX starts", kind == 2 ? "memory" : "cutscene", (unsigned long long)(uintptr_t)self);
        g_arr_last_upd = now;
        arr_publish();
    }
    g_arr_last_upd = now;
    if (kind == 1 && arr_flow_hold(now, (uintptr_t)self)) return;   // shared story scene: not finished before the guest's copy prepares
    if (kind == 1 && g_orig_setready) arr_ready_restore((uintptr_t)self, now, 1);
    int n0 = *(volatile int *)(r + 0x68);
    uint8_t rm0 = *(volatile uint8_t *)(r + 0x70);
    orig(self, resp);
    if (rm0 || !*(volatile uint8_t *)(r + 0x70)) return;   // not finishing this frame
    if (g_arr_state != 2) {
        g_arr_state = 2; g_arr_ready_at = now;
        logf_("arrival gate: our %s wait is done after %.1f s -> READY TO PLAY, held until the go (%d s at most)", kind == 2 ? "memory" : "cutscene",
              (now - g_arr_start_at) / 1000.0, ARR_CAP_MS / 1000);
        arr_publish();
    }
    int go = g_arr_go_due && now >= g_arr_go_due;
    if (!go && now - g_arr_ready_at < ARR_CAP_MS) {
        *(volatile int *)(r + 0x68) = n0;          // the link FinishAndTriggerIf added
        *(volatile uint8_t *)(r + 0x70) = 0;       // bRemoveAction: the wait stays and asks again next frame
        return;
    }
    logf_("arrival gate: PLAY after %.1f s held (%s)", (now - g_arr_ready_at) / 1000.0, go ? "go" : "15 s without a go");
    ready_seen_forget();
    g_arr_cur = 0; g_arr_state = 0; g_arr_go_due = 0;
    arr_publish();
}
#define ADDR_POLY_WAIT_UPDATE 0x1408DC0A0ULL
#define ADDR_MEM_WAIT_UPDATE 0x1408DBFE0ULL
static dtupd_fn g_orig_pw_update, g_orig_mw_update;
static void detour_pw_update(void *self, void *resp) { arr_wait_update(1, self, resp, g_orig_pw_update); }
static void detour_mw_update(void *self, void *resp) { arr_wait_update(2, self, resp, g_orig_mw_update); }
static void detour_dt_update(void *self, void *resp) {
    // (11-27 22:45 round 8, owner: "i decided to do it as the host") the host closed its blood code screen first: its game went on to
    // Home Base while his was still on that screen, and after his OK his Home Base cutscene never started; the host's waited for it.
    // Round 7 (he closed first) worked. Now on both PCs: a deferred-teleport wait that is not the blood code scene's own waits while the
    // other player's blood code scene still runs (his / the host's reports, "otherbusy"), 3 minutes at most: both go on together.
    if (g_bc_order && g_coop_on) {
        static uintptr_t ocur;
        static ULONGLONG osince, olast;
        static int ostate;   // 0 deciding, 1 holding, 2 passed
        ULONGLONG now = GetTickCount64();
        if ((uintptr_t)self != ocur || now - olast > 10000) { ocur = (uintptr_t)self; osince = now; ostate = 0; }
        olast = now;
        ULONGLONG ob = g_other_busy_at;
        int other_busy = ob && now - ob < 2500;
        int ours_bc = g_special_poly_at && now - g_special_poly_at < 3000;   // the blood code scene's own wait: never held here
        if (ostate != 2) {
            if (other_busy && !ours_bc && now - osince < 180000) {
                if (ostate == 0) logf_("scene: the other player's blood code scene still runs -> our next step waits for it");
                ostate = 1;
                return;
            }
            if (ostate == 1) logf_("scene: the other player's blood code scene has ended -> our next step goes on (%.1f s)", (now - osince) / 1000.0);
            ostate = 2;
        }
    }
    if (g_gw_host && !g_host_pc && g_coop_on) {
        static uintptr_t cur, start_char;
        static ULONGLONG since, last_call;
        static int released;
        ULONGLONG now = GetTickCount64();
        // (11-27 22:21) a 1 s gap counted as a new wait: his game hitched 1.1 s while our new character arrived, the wait restarted
        // with the NEW character as its start and so waited for the next replacement (our skip, 15 s of black screen). A new wait is
        // a new action object, or the same address after 10 s without a call.
        if ((uintptr_t)self != cur || now - last_call > 10000) {
            cur = (uintptr_t)self; since = now; start_char = g_gh_char; released = 0;
            // (11-27 22:24) only the blood code scene: at Home Base the host had moved before its cutscene (no move came with it), his
            // e02100 waited the 10 s, missed the game's own scene-start sync and never played. PlaySpecialPoly just before = the scene.
            if (!g_special_poly_at || now - g_special_poly_at > 3000) {
                released = 1;
                logf_("scene: our deferred-teleport wait starts outside the blood code scene -> not held");
            }
            // the host's character changed in the 3 s before the wait began (his move came first, round 3's order): already done
            if (start_char && g_gh_char_at && now - g_gh_char_at < 3000) start_char = (uintptr_t)-1;
            if (!released)
                logf_("scene: our deferred-teleport wait starts (host character here 0x%llX%s) -> held until the host's character has been replaced (10 s at most)",
                      (unsigned long long)g_gh_char, start_char == (uintptr_t)-1 ? ", replaced just before" : "");
        }
        last_call = now;
        uintptr_t hc = g_gh_char;
        int replaced = hc && hc != start_char && now - g_gh_char_at >= 500;
        if (!released) {
            if (!replaced && now - since < 10000) return;   // not finished: the latent action stays and asks again next frame
            released = 1;
            logf_("scene: deferred-teleport wait released after %.1f s (%s)", (now - since) / 1000.0,
                  replaced ? "the host's new character is here" : "10 s, no new host character");
        }
    }
    g_orig_dt_update(self, resp);
}
static int install(const char *name, uint64_t addr, const char *expect16, void *detour, void **orig) {
    const uint8_t *p = (const uint8_t *)(uintptr_t)addr;
    MEMORY_BASIC_INFORMATION mbi;
    const DWORD exec = PAGE_EXECUTE | PAGE_EXECUTE_READ | PAGE_EXECUTE_READWRITE | PAGE_EXECUTE_WRITECOPY;
    if (!VirtualQuery(p, &mbi, sizeof mbi) || mbi.State != MEM_COMMIT || !(mbi.Protect & exec)) {
        logf_("%s: 0x%llX not executable yet (state 0x%lX, protect 0x%lX)", name, (unsigned long long)addr,
              (unsigned long)mbi.State, (unsigned long)mbi.Protect);
        return 0;
    }
    logf_("%s: first bytes %02X %02X %02X %02X %02X %02X %02X %02X", name, p[0], p[1], p[2], p[3], p[4], p[5], p[6], p[7]);
    if (!readable(addr, 16) || memcmp(p, expect16, 16) != 0) {
        logf_("%s: bytes at 0x%llX do not match this build's code, NOT hooking (different game version?)", name,
              (unsigned long long)addr);
        return -1;
    }
    MH_STATUS s = MH_CreateHook((LPVOID)p, detour, orig);
    if (s == MH_OK && !g_hook_batch) s = MH_EnableHook((LPVOID)p);
    logf_("%s: hook at 0x%llX -> %s%s", name, (unsigned long long)addr, MH_StatusToString(s), g_hook_batch ? " (queued)" : "");
    return s == MH_OK ? 1 : -1;
}


// Death trace (trace_death=1 in CoopNative.ini, read once at startup; log only). Session 8: a Lua trace of these UFunctions crashed
// the game at the title screen, so the exec thunks (UE4SS object dump [f:], fixed without ASLR) are detoured natively instead. Each
// detour logs the call with the calling object (FFrame + 0x18) and its class (UObject + 0x10), then passes through. Calls from
// Blueprints and Lua go through these thunks; native C++ callers do not.
#define TRACE_N 17
static const char *g_trace_name[TRACE_N] = {"CharacterHelper:TryExecuteDeath", "CharacterHelper:RequestTryExecuteDeath", "DeathComponent:Multicast_MigrationToDeath", "AIDataManager:OnPlayerDeath", "UIHelper:RequestDeathFade", "FadeUIComponentIF:RequestDeathFade", "FadeUIComponentIF:RequestUnfade", "FadeUIComponentIF:RequestLoadingFade", "FadeUIComponentIF:FinishCurrentFadeKind", "CharacterHelper:RequestPlayerRespawn", "CharacterHelper:RequestPlayerSpawn", "BaseInputController:ServerRequestGuestPlayerSpawn", "HumanCommonBase:RPCServer_RequestRespawn", "CheckPointUIComponent:RequestPlayerSpawnToLastCheckPoint", "BaseInputController:SetTemporaryInputMask", "BaseInputController:ClearTemporaryInputMask", "BaseInputController:ClearAllTemporaryInputMask"};
static exec_fn g_trace_orig[TRACE_N];
static void trace_note(int i, void *ctx, void *stack) {
    uintptr_t obj = 0, cls = 0;
    if (stack && readable((uintptr_t)stack + 0x18, 8)) obj = *(uintptr_t *)((uintptr_t)stack + 0x18);
    if (obj && readable(obj + 0x10, 8)) cls = *(uintptr_t *)(obj + 0x10);
    logf_("TRACE %s ctx=0x%llX caller=0x%llX class=0x%llX", g_trace_name[i], (unsigned long long)(uintptr_t)ctx,
          (unsigned long long)obj, (unsigned long long)cls);
    // Session 8: an enemy kill on the guest reached RequestDeathFade without TryExecuteDeath or MigrationToDeath on either PC:
    // log the native call chain for the death-fade requests to find the common death point.
    if (strstr(g_trace_name[i], "DeathFade") || strstr(g_trace_name[i], "TryExecuteDeath")) {
        void *frames[24];
        USHORT n = RtlCaptureStackBackTrace(1, 24, frames, NULL);
        char bt[24 * 20] = "";
        for (USHORT k = 0; k < n; k++) {
            char one[20];
            snprintf(one, sizeof one, " %llX", (unsigned long long)(uintptr_t)frames[k]);
            strcat_s(bt, sizeof bt, one);
        }
        logf_("TRACE   backtrace:%s", bt);
    }
}
#define TRACE_DETOUR(i) static void trace_det_##i(void *c, void *s, void *r) { trace_note(i, c, s); g_trace_orig[i](c, s, r); }

TRACE_DETOUR(0)
TRACE_DETOUR(1)
TRACE_DETOUR(2)
TRACE_DETOUR(3)
TRACE_DETOUR(4)
TRACE_DETOUR(5)
TRACE_DETOUR(6)
TRACE_DETOUR(7)
TRACE_DETOUR(8)
TRACE_DETOUR(9)
TRACE_DETOUR(10)
TRACE_DETOUR(11)
TRACE_DETOUR(12)
TRACE_DETOUR(13)
TRACE_DETOUR(14)
TRACE_DETOUR(15)
TRACE_DETOUR(16)
static void *g_trace_det[TRACE_N] = {(void *)trace_det_0, (void *)trace_det_1, (void *)trace_det_2, (void *)trace_det_3, (void *)trace_det_4, (void *)trace_det_5, (void *)trace_det_6, (void *)trace_det_7, (void *)trace_det_8, (void *)trace_det_9, (void *)trace_det_10, (void *)trace_det_11, (void *)trace_det_12, (void *)trace_det_13, (void *)trace_det_14, (void *)trace_det_15, (void *)trace_det_16};
static const uint64_t g_trace_addr[TRACE_N] = {0x140A7CA70ULL, 0x140A76D10ULL, 0x140AA3D40ULL, 0x1409E4700ULL, 0x140B6ECF0ULL, 0x140AC7230ULL, 0x140AC76F0ULL, 0x140AC7330ULL, 0x140B62460ULL, 0x140A76620ULL, 0x140A767A0ULL, 0x140A3EF80ULL, 0x140ADA3B0ULL, 0x140A84770ULL, 0x140A3F380ULL, 0x140A3BE80ULL, 0x140A3BDE0ULL};
static const char *g_trace_expect[TRACE_N] = {
    "\xE9\x7B\x55\x34\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\xE9\xDB\x2B\x33\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\xE9\xBB\x63\x64\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\xE9\x4B\xEB\xAF\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\xE9\xCB\x7F\x52\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\xE9\x8B\x83\x91\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\xE9\xAB\x8B\x91\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\xE9\x2B\x84\x91\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\x48\x8B\x42\x20\x45\x33\xC0\x48\x85\xC0\x41\x0F\x95\xC0\x4C\x03",
    "\xE9\xCB\x1C\x33\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\xE9\x6B\x25\x33\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\x40\x53\x48\x83\xEC\x20\x48\x8B\x42\x20\x45\x33\xC0\x48\x85\xC0",
    "\x40\x53\x48\x83\xEC\x20\x48\x8B\x42\x20\x45\x33\xC0\x48\x85\xC0",
    "\xE9\xEB\xAA\x3A\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\xE9\xCB\x18\x11\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\xE9\x3B\xEC\x01\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
    "\xE9\x5B\xE9\x01\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC"};

// Keep a guest "dying" instead of dead (keep_dying=1, host only; session 8). A final death on the host goes CharacterHelper::
// RequestTryExecuteDeath (thunk 0x140A76D10) -> 0x140508540(world context, dying character, ...), which sends "execute death" to that
// character's death component and returns whether it did; Multicast_MigrationToDeath follows and the dead player's own death sequence
// starts (death fade, input lock, leave). Patching that sequence after the fact failed, so answer "no" here for any character that is
// not the host's own while the host lives: the guest stays in the revivable dying state. CoopProbe writes the host's living pawn
// address to CoopNative.host ("0" = do not veto); it is read at the moment of the decision.
// Second test (same session): an enemy kill of the guest never reached this function: his own game ran the death through a
// component's death-processing function (stub 0x14056AC60, body 0x14628F790; arg 1 = the component, its +0xE8 = the dying
// character) when his dying countdown ran out. Enemies die through it too, so "everyone but the host" became an explicit list:
// CoopProbe writes the characters to protect to CoopNative.protect (hex addresses separated by spaces; host: the guests' pawns in its
// world, guest: his own pawn), and both functions veto only for those.
#define ADDR_TRY_EXECUTE_DEATH 0x140508540ULL
#define ADDR_DEATH_PROCESS 0x14056AC60ULL
typedef uint8_t (*trydeath_fn)(void *world, void *target, uint8_t a3, uint8_t a4, uint8_t a5);
typedef void (*deathproc_fn)(void *component, void *arg);
static trydeath_fn g_orig_try_death;
static deathproc_fn g_orig_death_process;
static int is_protected(uintptr_t who) {
    char buf[128];
    if (!who || !read_small_file("CoopNative.protect", buf, sizeof buf)) return 0;
    for (char *p = buf; *p; ) {
        char *end;
        uintptr_t a = (uintptr_t)strtoull(p, &end, 16);
        if (end == p) break;
        if (a && a == who) return 1;
        p = end;
    }
    return 0;
}
// The moment a veto fires is the "true death" (the revive window ran out): note the character in CoopNative.truedead so
// CoopProbe starts spectating only then, and teleports the guest next to the host when he is revived on the host's rest.
// The marker is "<hex address> <source>": T = TryExecuteDeath (a death request while standing: an enemy hit, after which he goes
// down, or a fall, after which he stays standing), P = DeathProcess (his revive window ran out). CoopProbe tells them apart (session 9).
// (2027-01-01, two guests) the file holds ONE character and CoopProbe needs up to ~1 s to deal with it. Two guests down in the same
// second: the second one's mark was dropped (the log limit of 1 per second also covered it) and he lay there until the fight was lost.
// Now every character has his own limit, and a mark that comes less than 3 s after another character's waits for its turn
// (true_death_pump, worker thread: as soon as the file is free again, or after those 3 s). td_queue=0 in CoopNative.ini = off.
static struct { uintptr_t who; char src; } g_td_q[8];
static int g_td_n; static uintptr_t g_td_last; static ULONGLONG g_td_last_at;
static struct { uintptr_t who; ULONGLONG at; } g_td_seen[8];
static CRITICAL_SECTION g_td_lock; static volatile LONG g_td_lock_init;
static void td_lock(void) {
    if (InterlockedCompareExchange(&g_td_lock_init, 1, 0) == 0) { InitializeCriticalSection(&g_td_lock); InterlockedExchange(&g_td_lock_init, 2); }
    while (g_td_lock_init != 2) Sleep(0);
    EnterCriticalSection(&g_td_lock);
}
static int td_first_in_second(uintptr_t who) {   // 1 = not seen for this character in the last second
    ULONGLONG now = GetTickCount64(); int old = 0, r = 1;
    td_lock();
    for (int i = 0; i < 8; i++) {
        if (g_td_seen[i].who == who) { r = now - g_td_seen[i].at > 1000; old = i; break; }
        if (g_td_seen[i].at < g_td_seen[old].at) old = i;
    }
    if (r) { g_td_seen[old].who = who; g_td_seen[old].at = now; }
    LeaveCriticalSection(&g_td_lock);
    return r;
}
static void write_true_death(uintptr_t who, char src);
static void note_true_death(uintptr_t who, char src) {
    static int on = -1;
    if (on < 0) { static char b[32768]; on = !(read_small_file("CoopNative.ini", b, sizeof b) && strstr(b, "\ntd_queue=0")); }
    ULONGLONG now = GetTickCount64();
    // a guest's PC: his own death counts first (the first protected character is his own), the other guest's never takes its place
    uintptr_t own = on && !g_host_pc ? first_protected() : 0;
    if (own && own != who) { char b[48]; if (read_small_file("CoopNative.truedead", b, sizeof b) && strtoull(b, NULL, 16) == own) return; }
    td_lock();
    if (own && own == who) { g_td_n = 0; g_td_last = who; g_td_last_at = now; write_true_death(who, src); }
    else if (on && g_td_last && g_td_last != who && now - g_td_last_at < 3000) {
        int k = 0; while (k < g_td_n && g_td_q[k].who != who) k++;
        if (k == g_td_n && g_td_n < 8) { g_td_q[g_td_n].who = who; g_td_q[g_td_n].src = src; g_td_n++;
            logf_("true death of 0x%llX: another one (0x%llX) was noted %llu ms ago -> its turn comes next", (unsigned long long)who, (unsigned long long)g_td_last, now - g_td_last_at); }
    } else { g_td_last = who; g_td_last_at = now; write_true_death(who, src); }
    LeaveCriticalSection(&g_td_lock);
}
static void true_death_pump(void) {
    char b[48];
    if (!g_td_n) return;
    td_lock();
    int freed = read_small_file("CoopNative.truedead", b, sizeof b) && strtoull(b, NULL, 16) == 0;
    if (g_td_n && (freed || GetTickCount64() - g_td_last_at >= 3000)) {
        uintptr_t who = g_td_q[0].who; char src = g_td_q[0].src;
        g_td_n--; memmove(&g_td_q[0], &g_td_q[1], g_td_n * sizeof g_td_q[0]);
        if (is_protected(who)) { g_td_last = who; g_td_last_at = GetTickCount64(); write_true_death(who, src); logf_("true death of 0x%llX: noted now (%s)", (unsigned long long)who, freed ? "the one before is done" : "3 s later"); }
        else logf_("true death of 0x%llX: not in the session any more -> dropped", (unsigned long long)who);
    }
    LeaveCriticalSection(&g_td_lock);
}
static void write_true_death(uintptr_t who, char src) {
    char path[MAX_PATH];
    snprintf(path, sizeof path, "%sCoopNative.truedead", g_dir);
    FILE *f = _fsopen(path, "w", _SH_DENYNO);
    if (f) { fprintf(f, "%llX %c", (unsigned long long)who, src); fclose(f); }
}
static uint8_t detour_try_death(void *world, void *target, uint8_t a3, uint8_t a4, uint8_t a5) {
    if (is_protected((uintptr_t)target)) {
        if (td_first_in_second((uintptr_t)target)) {
            logf_("TryExecuteDeath on 0x%llX (args %u %u %u)  *** VETOED (keep_dying) ***",
                  (unsigned long long)(uintptr_t)target, a3, a4, a5);
            note_true_death((uintptr_t)target, 'T');
        }
        return 0;
    }
    logf_("TryExecuteDeath on 0x%llX (args %u %u %u) (allowed)", (unsigned long long)(uintptr_t)target, a3, a4, a5);
    return g_orig_try_death(world, target, a3, a4, a5);
}
// The revive window running out also plays the character's dissolve (AppCharacter:ExecuteDisappearExpression, a Blueprint-callable
// UFunction, exec thunk 0x1409EE3F0); it runs apart from the death processing, so a guest revived after a true death stayed invisible
// on both PCs (session 8). Skip it for protected characters. The function has no parameters; when called from a Blueprint the thunk
// still does P_FINISH (Stack.Code += 1 if Code is set, FFrame + 0x20), which the skip must do too or the Blueprint VM desyncs.
#define ADDR_EXEC_DISAPPEAR 0x1409EE3F0ULL
static exec_fn g_orig_disappear;
static void detour_disappear(void *ctx, void *stack, void *result) {
    if (is_protected((uintptr_t)ctx)) {
        logf_("ExecuteDisappearExpression on 0x%llX  *** SKIPPED (keep_dying) ***", (unsigned long long)(uintptr_t)ctx);
        if (stack && readable((uintptr_t)stack + 0x20, 8)) {
            uintptr_t *code = (uintptr_t *)((uintptr_t)stack + 0x20);
            if (*code) *code += 1;
        }
        return;
    }
    g_orig_disappear(ctx, stack, result);
}

// After a true death the guest is only kept "dying" by our veto, so the partner (Io) could still revive him (session 8). The
// game's own "can this character never be revived" check is CharacterHelper::IsNeverRevive (thunk 0x140A6E6C0 -> impl stub
// 0x1404F8170(target) -> bool); answer true for the character in CoopNative.truedead until the host's rest respawns him.
#define ADDR_NEVER_REVIVE 0x1404F8170ULL
typedef uint8_t (*neverrevive_fn)(void *target);
static neverrevive_fn g_orig_never_revive;
static volatile ULONGLONG g_last_nr_log;
static uintptr_t true_dead_now(void) {
    char buf[32];
    if (!read_small_file("CoopNative.truedead", buf, sizeof buf)) return 0;
    return (uintptr_t)strtoull(buf, NULL, 16);
}
static uint8_t detour_never_revive(void *target) {
    uint8_t r = g_orig_never_revive(target);
    uintptr_t td = true_dead_now();
    if (!r && td && (uintptr_t)target == td) {
        ULONGLONG now = GetTickCount64();
        if (now - g_last_nr_log > 1000) { g_last_nr_log = now; logf_("IsNeverRevive(0x%llX) -> true (true death, keep_dying)", (unsigned long long)td); }
        return 1;
    }
    return r;
}

// Vestige restoration with a session (vestige_keep=1; R4 stage 2, session 9). The restoration screen BP_BCRestorationUIComponent
// asks IsCreateSession and GetOnlineOtherPlayerNum before a memory and then shows "ending the distress signal / co-op" and destroys
// the session. Calls from that screen (FFrame + 0x18 object of the class CoopProbe sends) are always logged; with vestige_keep=1
// they get "no session" / 0 other players, so the memory plays with the session kept. Every other caller sees the real answer.
static int from_restore(void *stack) {
    uintptr_t cls = g_restore_class;
    if ((!cls && g_restore_name <= 0) || !stack || !readable((uintptr_t)stack + 0x18, 8)) return 0;
    uintptr_t obj = *(uintptr_t *)((uintptr_t)stack + 0x18);
    if (!obj || !readable(obj + 0x10, 8)) return 0;
    uintptr_t oc = *(uintptr_t *)(obj + 0x10);
    return (cls && oc == cls) || class_name_is(oc, g_restore_name);
}
static void vmem_arm(void) {
    static ULONGLONG last;
    ULONGLONG now = GetTickCount64();
    if (!g_vest_relay || !coop_fresh() || !g_coop_host || now - last < 30000) return;
    last = now;
    relay_append("memstart");
    // (12-09 17:17 test) with guest_restore the guest restore moved him (as after a boss) AND this group teleport held him in the air
    // and brought him again: two new characters in 4 s, the last one flying the whole memory. With restore_sync=1 only the guest
    // restore moves him, as in the boss memories.
    if (g_rsync_on && g_guest_restore) logf_("vestige memory: no group teleport (restore_sync: the guest restore moves him, as after a boss)");
    else { write_teleport_marker("start quiet"); InterlockedExchange(&g_tp_pending, 1); }
    char p[MAX_PATH + 32];
    snprintf(p, sizeof p, "%sCoopNative.restseen", g_dir);
    FILE *f = fopen(p, "w");
    if (f) { fputs("armed\n", f); fclose(f); }
    logf_("vestige memory: our restoration starts its memory -> memory state on, guests follow like a group teleport (armed before the teleport)");
}
static exec_fn g_orig_other_player_num, g_orig_is_create_session;
static void detour_other_player_num(void *ctx, void *stack, void *result) {
    g_orig_other_player_num(ctx, stack, result);
    if (!result || !from_restore(stack)) return;
    note_restore_seen();
    int real = *(int *)result;
    if (g_vestige_keep) *(int *)result = 0;
    logf_("restoration screen: GetOnlineOtherPlayerNum = %d%s", real, g_vestige_keep ? " -> 0 (vestige_keep)" : "");
}
static void detour_is_create_session(void *ctx, void *stack, void *result) {
    g_orig_is_create_session(ctx, stack, result);
    if (!result || !from_restore(stack)) return;
    note_restore_seen();
    vmem_arm();
    int real = *(unsigned char *)result;
    if (g_vestige_keep) *(unsigned char *)result = 0;
    logf_("restoration screen: IsCreateSession = %d%s", real, g_vestige_keep ? " -> 0 (vestige_keep)" : "");
}

// Group teleport v1 (session 9): a Mistle teleport is not a move but RequestPlayerSpawnToCheckPoint(FieldID, PointIndex), a fresh
// spawn at the target Mistle (solo trace 2026-10-29: no deferred-teleport calls, the characters re-spawned). Note it in
// CoopNative.teleport so CoopProbe (group_teleport=1, host) spawns the guests next to the host once the host has arrived.
// Arrival (second solo run, cross-area): the new characters appear ~8 s later with AppCharacter:MulticastInitialDataSync; the
// first one after the teleport writes "arrived" to the same file (the pawn address alone changed too early, during the loading).
// (kit 253) who starts a deferred teleport (the restoration memory's start is not known yet): the calling object, its class and the
// calling script function go to CoopNative.names as FName indices; CoopProbe logs them as text. At most 200 calls.
#define ADDR_EXEC_BEGIN_DEFERRED_TP 0x140AA28F0ULL   // LIBDeferredTeleportManager::BeginDeferredTeleport exec thunk
static exec_fn g_orig_begin_dtp;
static volatile LONG g_begin_dtp_n;
static void detour_begin_dtp(void *ctx, void *stack, void *result) {
    uintptr_t s = (uintptr_t)stack, obj = 0, node = 0;
    if (s && readable(s + 0x10, 0x10)) { node = *(uintptr_t *)(s + 0x10); obj = *(uintptr_t *)(s + 0x18); }
    int oi = 0, on = 0, ci = 0, fi = 0;
    if (obj && readable(obj + 0x10, 0x10)) { oi = *(int *)(obj + 0x18); on = *(int *)(obj + 0x1C); uintptr_t c = *(uintptr_t *)(obj + 0x10); if (c && readable(c + 0x18, 4)) ci = *(int *)(c + 0x18); }
    if (node && readable(node + 0x18, 4)) fi = *(int *)(node + 0x18);
    if (InterlockedIncrement(&g_begin_dtp_n) <= 200) {
        logf_("deferred teleport: BeginDeferredTeleport called by object 0x%llX (names %d_%d, class %d, function %d)", (unsigned long long)obj, oi, on, ci, fi);
        char p[MAX_PATH + 32];
        snprintf(p, sizeof p, "%sCoopNative.names", g_dir);
        FILE *f = fopen(p, "a");
        if (f) { fprintf(f, "BeginDeferredTeleport %d %d %d %d\n", oi, on, ci, fi); fclose(f); }
    }
    g_orig_begin_dtp(ctx, stack, result);
}
static exec_fn g_orig_spawn_to_checkpoint;
#define ADDR_EXEC_DECIDE_SIMPLE 0x140AA9D40ULL   // DialogBase::DecideSimpleOption exec thunk
static exec_fn g_orig_decide_simple;
// (12-09 18:13, guest restoration test) his confirm went through untouched: the catch below needed CoopProbe's "restoration list
// open" signal, which never came on his PC (his own trip ran; he sat on its loading screen). The list opens its confirm with
// UIHelper:OpenGeneralYesNoDialog(self, 'VestigeRestoreConfirmDialog', ...); CoopProbe sends that name's index ("restdlgname"), and
// the dialog being answered is the restoration's confirm when it holds that name (FName: index, number 0) - our own vote dialogs
// are 'GeneralYesNoDialog'.
static int dlg_is_restore_confirm(uintptr_t d) {
    LONG want = g_restdlg_name;
    if (want <= 0 || !d || !readable(d + 0x30, 0x800 - 0x30)) return 0;
    for (uintptr_t off = 0x30; off + 8 <= 0x800; off += 4)
        if (*(int *)(d + off) == want && *(int *)(d + off + 4) == 0) {
            static volatile LONG logged;
            if (!InterlockedExchange(&logged, 1)) logf_("dialog: the restoration's confirm recognised by its name (at +0x%zX)", (size_t)off);
            return 1;
        }
    return 0;
}
static void detour_decide_simple(void *ctx, void *stack, void *result) {
    int opt = -1;
    uintptr_t s = (uintptr_t)stack;
    if (s && readable(s + 0x20, 16)) {
        uintptr_t code = *(uintptr_t *)(s + 0x20), locals = *(uintptr_t *)(s + 0x28);
        if (code) { if (readable(code, 2) && *(uint8_t *)code == 0x24) opt = *(uint8_t *)(code + 1); }
        else if (locals && readable(locals, 1)) opt = *(uint8_t *)locals;
    }
    char p[MAX_PATH + 32];
    snprintf(p, sizeof p, "%sCoopNative.dialogdecide", g_dir);
    FILE *f = fopen(p, "a");
    if (f) { fprintf(f, "%llX %d\n", (unsigned long long)(uintptr_t)ctx, opt); fclose(f); }
    logf_("dialog: DecideSimpleOption(%d) on 0x%llX", opt, (unsigned long long)(uintptr_t)ctx);
    // (kit 253 held the restoration's Yes here: the game thread then spun in Blueprint code for good, 11-25 16:56:42 -> removed)
    // (12-09 owner spec: "only when the memory is supposed to start THEN there should be a prompt for others ... If someone says no,
    // then the memory doesn't start") vestige_vote_confirm=1: in co-op, while the restoration list is open, the Yes of its confirm
    // ("Restore this vestige?", Yes = 2) is turned into No (3) for this one call, so the game restores nothing yet and the list stays
    // open (no hold, the dialog closes as with No); CoopNative.memvotereq "confirm" makes CoopProbe ask everyone, and after everyone
    // agreed CoopProbe calls the list's own RestoreItem() (the game's restoration: parts, vestige, flags, memory). A no = nothing.
    if (g_vest_vote_confirm && opt == 2 && coop_fresh() && (restui_fresh() || dlg_is_restore_confirm((uintptr_t)ctx)) && s && readable(s + 0x20, 16)) {
        uintptr_t code = *(uintptr_t *)(s + 0x20), locals = *(uintptr_t *)(s + 0x28);
        uint8_t *at = NULL;
        if (code && readable(code, 2) && *(uint8_t *)code == 0x24) at = (uint8_t *)code + 1;
        else if (!code && locals && readable(locals, 1)) at = (uint8_t *)locals;
        if (at) {
            char rq[MAX_PATH + 32];
            snprintf(rq, sizeof rq, "%sCoopNative.memvotereq", g_dir);
            FILE *rf = fopen(rq, "w");
            if (rf) { fputs("confirm\n", rf); fclose(rf); }
            logf_("vestige vote: the restoration's Yes is answered No for now (nothing restored yet), everyone is asked first");
            uint8_t was = *at;
            *at = 3;
            g_orig_decide_simple(ctx, stack, result);
            if (code) *at = was;   // the Blueprint's own byte back (locals are this call's copy)
            return;
        }
        logf_("vestige vote: the restoration's Yes could not be read as a constant -> the game restores as usual");
    }
    g_orig_decide_simple(ctx, stack, result);
}
static volatile LONG g_tp_pending;
static volatile ULONGLONG g_tp_request_at;   // RequestPlayerSpawnToCheckPoint (Mistle teleport) time
static void write_teleport_marker(const char *what) {
    char path[MAX_PATH];
    snprintf(path, sizeof path, "%sCoopNative.teleport", g_dir);
    FILE *f = _fsopen(path, "w", _SH_DENYNO);
    if (f) { fprintf(f, "%s %llu", what, (unsigned long long)GetTickCount64()); fclose(f); }
}
static void detour_spawn_to_checkpoint(void *ctx, void *stack, void *result) {
    logf_("RequestPlayerSpawnToCheckPoint on 0x%llX (Mistle teleport)", (unsigned long long)(uintptr_t)ctx);
    g_tp_request_at = GetTickCount64();
    if (!g_vote_on) { write_teleport_marker("start"); InterlockedExchange(&g_tp_pending, 1); }   // with the vote: once it goes ahead
    InterlockedExchange(&g_in_ui_tp, 1);
    g_orig_spawn_to_checkpoint(ctx, stack, result);
    InterlockedExchange(&g_in_ui_tp, 0);
}

// Boss-end kick (keep_outro=1; session 8): a boss kill multicasts MulticastFinishBossBattle(true) and the guest reacts by leaving.
// Session 3 flipped it in Lua: the guest stayed, but the host hung on a loading screen at the outro start (and session 7: the
// outro waits for a held guest). With the TRACE of the outro waits this shows which wait it is. Off by default.
static exec_fn g_orig_finish_boss;
static void detour_finish_boss(void *ctx, void *stack, void *result) {
    int flag = -1;
    if (stack && readable((uintptr_t)stack + 0x20, 16) && *(uintptr_t *)((uintptr_t)stack + 0x20) == 0) {
        uintptr_t locals = *(uintptr_t *)((uintptr_t)stack + 0x28);
        if (locals && readable(locals, 1)) {
            flag = *(unsigned char *)locals;
            if (g_keep_outro && flag) { *(unsigned char *)locals = 0; g_outro_at = GetTickCount64(); g_outro_at_early = g_outro_at; }
        }
    }
    g_bosskill_at = GetTickCount64(); g_branch_kill_at = g_bosskill_at;
    logf_("MulticastFinishBossBattle(bWithDisconnect=%d) on 0x%llX%s", flag, (unsigned long long)(uintptr_t)ctx,
          g_keep_outro && flag > 0 ? "  *** FLIPPED to 0 (keep_outro) ***" : "");
    g_orig_finish_boss(ctx, stack, result);
    // session 10: tell CoopProbe which boss area finished (guest_outro starts the area's FinishEvent on the guest)
    char path[MAX_PATH];
    snprintf(path, sizeof path, "%sCoopNative.outro", g_dir);
    FILE *f = _fsopen(path, "w", _SH_DENYNO);
    if (f) { fprintf(f, "%llX", (unsigned long long)(uintptr_t)ctx); fclose(f); }
}

// Boss-area cutscenes (session 10): MulticastExecuteFlowDiagramWithCallback(type) runs a flow diagram on every PC (type 0
// PrePhase1Event = the intro, 1/2 EndPhase1Event1/2, 3 FinishEvent = the post-boss cutscene). Logged with its type when it arrives
// as an RPC (no bytecode: parameters at FFrame+0x28); a call from Blueprint bytecode is logged without the type.
static exec_fn g_orig_flow_diagram;
static void detour_flow_diagram(void *ctx, void *stack, void *result) {
    int type = -1;
    if (stack && readable((uintptr_t)stack + 0x20, 16) && *(uintptr_t *)((uintptr_t)stack + 0x20) == 0) {
        uintptr_t locals = *(uintptr_t *)((uintptr_t)stack + 0x28);
        if (locals && readable(locals, 1)) type = *(unsigned char *)locals;
    }
    logf_("MulticastExecuteFlowDiagramWithCallback(type %d%s) on 0x%llX", type, type < 0 ? " = from bytecode" : "",
          (unsigned long long)(uintptr_t)ctx);
    g_orig_flow_diagram(ctx, stack, result);
}

static exec_fn g_orig_server_addexp;
#define GUEST_REST_MAGIC (-2601)
static volatile ULONGLONG g_guest_rest_req_at;
static void detour_server_addexp(void *ctx, void *stack, void *result) {
    // RPCs run through ProcessEvent: no bytecode (FFrame+0x20 == 0), the parameters are at FFrame+0x28 (Locals), Value first
    int value = 1;
    if (stack && readable((uintptr_t)stack + 0x20, 16) && *(uintptr_t *)((uintptr_t)stack + 0x20) == 0) {
        uintptr_t locals = *(uintptr_t *)((uintptr_t)stack + 0x28);
        if (locals && readable(locals, 4)) value = *(int *)locals;
    }
    // Home Base flavor sync (2026-11-06): the guest's only way to the host is a number. Values from -3000000 down are not exp: handed to CoopProbe, swallowed.
    if (value <= -3000000) {
        if ((-value - 3000000) / 16777216 == 12) { pn_in_append((-value - 3000000) % 16777216); return; }
        char fp_[MAX_PATH + 32];
        snprintf(fp_, sizeof fp_, "%sCoopNative.flavorin", g_dir);
        FILE *ff = fopen(fp_, "a");
        // (12-10, party framework) with two guests the host must know whose message it is: the component the RPC ran on (his
        // character's HumanContext) goes with every number; CoopProbe maps it to that guest's controller
        if (ff) { fprintf(ff, "%d %llX\n", -value - 3000000, (unsigned long long)(uintptr_t)ctx); fclose(ff); }
        return;
    }
    // item 6b: the guest's rest asks the host for an enemy reset with Server_AddExp(-2601) (a value no real exp gain has); swallowed
    if (value == GUEST_REST_MAGIC) {
        g_guest_rest_req_at = GetTickCount64();
        logf_("guest rest request (Server_AddExp(%d) from component 0x%llX): enemy reset wanted", value, (unsigned long long)(uintptr_t)ctx);
        {   // 2026-11-06: tells CoopProbe where the last Mistle use was (a guest who dies in the field respawns there)
            char rp_[MAX_PATH + 32];
            snprintf(rp_, sizeof rp_, "%sCoopNative.guestrest", g_dir);
            FILE *rf = fopen(rp_, "w");
            if (rf) { fputs("1", rf); fclose(rf); }
        }
        return;
    }
    if (g_levelup_relay && value != 0) logf_("Server_AddExp(%d) from component 0x%llX", value, (unsigned long long)(uintptr_t)ctx);
    if (g_levelup_relay && value == 0) {
        uintptr_t pawn = first_protected();
        if (pawn) {
            g_levelup_ctx = (uintptr_t)ctx; g_levelup_pawn = pawn;
            InterlockedIncrement(&g_levelup_n);
            InterlockedExchange(&g_levelup_pending, 1);
            logf_("Server_AddExp(0) from component 0x%llX = guest level-up -> +1 for pawn 0x%llX", (unsigned long long)(uintptr_t)ctx,
                  (unsigned long long)pawn);
            g_orig_server_addexp(ctx, stack, result);
            return;
        }
    }
    g_orig_server_addexp(ctx, stack, result);
}
static uint8_t detour_level_up(void *ctx, int uplevel) {
    // Session 8: the guest owns his level and haze (the host copy mirrors him; host-side level-ups do not stick, and his haze went up
    // when the host sent Server_AddExp). His own level-up "succeeded" but his level never moved: on his PC 0x141DF4530(ctx, 0) seems
    // to return the host's character, so the level-up went to the host's copy there. Redirect it to his own pawn (the protect list
    // holds his pawn on his PC); CoopProbe's resync after the menu then carries the new level to the host.
    // update 44: even redirected, the message path reported 1 while neither level nor haze moved on his component. Call the
    // HumanContextIF level-up 0x1405A2E20(iface, N) directly on his own HumanContextComponent (address from CoopProbe in
    // CoopNative.mycomp; interface via 0x140EBF6A0(component, HumanContextIF class)).
    // update 45: called directly on his component the level-up spent his haze but his level stayed: the host owns the level, the
    // guest owns the haze. So the guest does nothing locally and only asks the host (relay file -> Server_AddExp(0)); the host
    // runs the real level-up on his copy (run_levelup below).
    // update 46: the host-side direct level-up did not move his level either (the host's getter derives it too). Now: the direct
    // call on his own component again, with 0x140456A00 forced true for his pawn during the call (see detour_in_charge).
    if (g_guest_rest && !g_override_player) {
        char buf[32];
        uintptr_t comp = read_small_file("CoopNative.mycomp", buf, sizeof buf) ? (uintptr_t)strtoull(buf, NULL, 16) : 0;
        if (comp && readable(comp, 8)) {
            void *ifcls = ((void *(*)(void))0x140AD6680ULL)();
            uintptr_t iface = (uintptr_t)((getiface_fn)0x140EBF6A0ULL)((void *)comp, ifcls);
            if (iface && readable(iface, 8)) {
                uintptr_t me = first_protected();
                g_force_tid = GetCurrentThreadId(); g_force_in_charge = me;
                uint8_t r = ((uint8_t (*)(void *, int))0x1405A2E20ULL)((void *)iface, uplevel);
                g_force_in_charge = 0;
                logf_("LevelUpPlayer(+%d) on the guest: HumanContextIF level-up called directly on 0x%llX (in charge forced for 0x%llX) -> %u",
                      uplevel, (unsigned long long)comp, (unsigned long long)me, r);
                if (r) {   // tell the host so its copy of him gets the level too (max HP is computed there)
                    char rp[MAX_PATH];
                    snprintf(rp, sizeof rp, "%sCoopNative.levelup", g_dir);
                    FILE *rf = _fsopen(rp, "w", _SH_DENYNO);
                    if (rf) { fprintf(rf, "%d", uplevel); fclose(rf); }
                }
                char path[MAX_PATH];
                snprintf(path, sizeof path, "%sCoopNative.lvlwatch", g_dir);
                FILE *f = _fsopen(path, "w", _SH_DENYNO);
                if (f) { fputs("1", f); fclose(f); }
                return r;
            }
        }
    }
    if (g_guest_rest && !g_override_player) {
        uintptr_t me = first_protected();
        if (me) {
            g_override_tid = GetCurrentThreadId(); g_override_player = me;
            uint8_t r = g_orig_level_up(ctx, uplevel);
            g_override_player = 0;
            logf_("LevelUpPlayer(+%d) on the guest, redirected to his own pawn 0x%llX -> %u", uplevel, (unsigned long long)me, r);
            char path[MAX_PATH];   // let CoopProbe measure his component level over the next seconds
            snprintf(path, sizeof path, "%sCoopNative.lvlwatch", g_dir);
            FILE *f = _fsopen(path, "w", _SH_DENYNO);
            if (f) { fputs("1", f); fclose(f); }
            return r;
        }
    }
    return g_orig_level_up(ctx, uplevel);
}

static void detour_death_process(void *component, void *arg) {
    uintptr_t c = (uintptr_t)component, who = 0;
    if (c && readable(c + 0xE8, 8)) who = *(uintptr_t *)(c + 0xE8);
    if (is_protected(who)) {
        if (td_first_in_second(who)) {
            logf_("DeathProcess for 0x%llX  *** VETOED (keep_dying) ***", (unsigned long long)who);
            note_true_death(who, 'P');
        }
        return;
    }
    g_orig_death_process(component, arg);
}

// Initial-data sync trace (always on, log only; session 8 R6): the join-time sync runs per component (AppCharacter /
// AppActorComponent ServerInitialDataSync, Jinkaku/Weapon ServerCustomInitialDataSync, and the Multicast answers) and each marks
// itself bIsInitialSynced. A guest's menu changes (level, gifts) are never synced after joining; CoopProbe clears the flags after his
// Mistle menu closes to see whether the game sends the sync again. These detours only log the calls.
#define SYNC_N 6
static const char *g_sync_name[SYNC_N] = {"AppCharacter:ServerInitialDataSync", "AppCharacter:MulticastInitialDataSync", "AppActorComponent:ServerInitialDataSync", "AppActorComponent:MulticastInitialDataSync", "JinkakuComponent:ServerCustomInitialDataSync", "WeaponComponent:ServerCustomInitialDataSync"};
static const uint64_t g_sync_addr[SYNC_N] = {0x1409EFA20ULL, 0x1409EE880ULL, 0x1409EFAD0ULL, 0x1409EE900ULL, 0x140AE9390ULL, 0x140B83930ULL};
static const char *g_sync_expect[SYNC_N] = {"\xE9\x5B\x7D\xB6\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x4B\x36\xB6\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x4B\x80\xB6\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xAB\x37\xB6\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xAB\xE6\xB0\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xEB\x31\x5E\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC"};
static exec_fn g_sync_orig[SYNC_N];
static volatile LONG g_sync_count[SYNC_N];
// the first calls of each: native call chain, to find the function that builds and sends the sync at a join
static void sync_backtrace(int i) {
    if (g_sync_count[i] > 3) return;
    void *frames[20];
    USHORT n = RtlCaptureStackBackTrace(2, 20, frames, NULL);
    char bt[20 * 20] = "";
    for (USHORT k = 0; k < n; k++) { char one[20]; snprintf(one, sizeof one, " %llX", (unsigned long long)(uintptr_t)frames[k]); strcat_s(bt, sizeof bt, one); }
    logf_("SYNC   backtrace:%s", bt);
}
// (2027-01-01, test copies only, "simguest") the simulated guest's level and blood code: every such message of a real character
// (FSyncData = 8 lists) is kept as a copy per component class, and the simulated character's own, sent empty by tools/simguest.lua, is
// answered with that copy. Call frame: +0x28 = the parameters. No copy yet = his call is left out (empty lists crash the game's reader).
static struct { uintptr_t cls; uint8_t *d; } g_sim_sync[8];
static int sim_sync(void *c, void *st, uintptr_t *was) {
    static const int es[8] = {4, 4, 1, 0x18, 0x10, 8, 8, 1};   // int, float, bool, text, string, name, object, enum
    uintptr_t comp = (uintptr_t)c; *was = 0;
    if (!g_sim_guests || !comp || !readable(comp, 0x28) || !readable((uintptr_t)st + 0x28, 8)) return 1;
    uintptr_t cls = *(uintptr_t *)(comp + 0x10), loc = *(uintptr_t *)((uintptr_t)st + 0x28);
    int slot = -1;
    for (int k = 0; k < 8 && slot < 0; k++) if (g_sim_sync[k].cls == cls || !g_sim_sync[k].cls) slot = k;
    if (slot < 0) return 1;
    int all = 0; if (loc && readable(loc, 0x88)) for (int k = 0; k < 8; k++) all += *(int *)(loc + k * 0x10 + 8);
    if (!all || *(uintptr_t *)(comp + 0x20) == g_sim_char) {   // a real message is never empty
        if (!g_sim_sync[slot].cls) { logf_("sim guest: no recorded data for component 0x%llX -> call left out", (unsigned long long)comp); return 0; }
        *was = loc; *(uintptr_t *)((uintptr_t)st + 0x28) = (uintptr_t)g_sim_sync[slot].d;
        logf_("sim guest: component 0x%llX gets the recorded data", (unsigned long long)comp);
        return 1;
    }
    if (!loc || !readable(loc, 0x88)) return 1;
    // only a guest's (RemoteRole 2 = played on another PC): the host's blood code data on a guest's character crashed the look handler
    { uintptr_t own = *(uintptr_t *)(comp + 0x20); if (!own || !readable(own + 0x8F, 1) || *(uint8_t *)(own + 0x8F) != 2) return 1; }
    uint8_t *d = calloc(1, 0x88);   // kept for good: a few hundred bytes per respawn, test copies only
    if (!d) return 1;
    for (int k = 0; k < 8; k++) {
        uint8_t *src = *(uint8_t **)(loc + k * 0x10); int n = *(int *)(loc + k * 0x10 + 8);
        if (!src || n <= 0 || n > 4096 || !readable((uintptr_t)src, (size_t)n * es[k])) continue;
        uint8_t *q = malloc((size_t)n * es[k]); if (!q) continue;
        memcpy(q, src, (size_t)n * es[k]);
        for (int e = 0; e < n; e++) {
            if (es[k] == 0x18) { uintptr_t rc = *(uintptr_t *)(q + e * 0x18 + 8); if (rc && readable(rc + 8, 4)) InterlockedIncrement((volatile LONG *)(rc + 8)); }
            if (es[k] == 0x10) { uint8_t *w = *(uint8_t **)(q + e * 0x10); int wn = *(int *)(q + e * 0x10 + 8);
                uint8_t *wc = (w && wn > 0 && wn < 4096 && readable((uintptr_t)w, (size_t)wn * 2)) ? malloc((size_t)wn * 2) : NULL;
                if (wc) memcpy(wc, w, (size_t)wn * 2);
                *(uint8_t **)(q + e * 0x10) = wc; *(int *)(q + e * 0x10 + 8) = *(int *)(q + e * 0x10 + 12) = wc ? wn : 0; }
        }
        *(uint8_t **)(d + k * 0x10) = q; *(int *)(d + k * 0x10 + 8) = n; *(int *)(d + k * 0x10 + 12) = n;
    }
    g_sim_sync[slot].d = d; g_sim_sync[slot].cls = cls;
    return 1;
}
#define SYNC_DETOUR(i) static void sync_det_##i(void *c, void *st, void *r) { \
    uintptr_t sim_was = 0; if (i == 2 && !sim_sync(c, st, &sim_was)) return; \
    if (i == 1 && g_tp_pending && InterlockedExchange(&g_tp_pending, 0)) { logf_("teleport: characters re-spawned (arrived)"); write_teleport_marker("arrived"); g_tp_arrived_at = GetTickCount64(); } \
    if (InterlockedIncrement(&g_sync_count[i]) <= 400) { logf_("SYNC %s on 0x%llX", g_sync_name[i], (unsigned long long)(uintptr_t)c); sync_backtrace(i); } \
    g_sync_orig[i](c, st, r); \
    if (sim_was) *(uintptr_t *)((uintptr_t)st + 0x28) = sim_was; }
SYNC_DETOUR(0)
SYNC_DETOUR(1)
SYNC_DETOUR(2)
SYNC_DETOUR(3)
SYNC_DETOUR(4)
SYNC_DETOUR(5)
static void *g_sync_det[SYNC_N] = {(void *)sync_det_0, (void *)sync_det_1, (void *)sync_det_2, (void *)sync_det_3, (void *)sync_det_4, (void *)sync_det_5};

// Call trace (always on, log only; session 8). Gifts (R6): the menu-side calls (CharacterHelper Equip*/AcquireKetsugi) and the
// replicated equip RPCs (KetsugiComponent Server_/Multicast_Equip*Directly), so one equip attempt shows where it stops. Outro and
// memory sequence: the ScenarioActor WaitFor* steps, LargePoly/MemoryResidue and deferred teleport calls, so a boss kill with the
// guest kept shows which wait the host hangs on (session 3: loading screen at the outro start).
#define GIFT_N 36   // 11-26: + the partner (buddy) functions and UIHelper:RequestLoadingFade, log only (Louis / partner change on a guest -> black screen)
static const char *g_gift_name[GIFT_N] = {"CharacterHelper:EquipActiveKetsugi", "CharacterHelper:EquipPassiveKetsugi", "CharacterHelper:AcquireKetsugi", "KetsugiComponent:Server_EquipKetsugiDirectly", "KetsugiComponent:Server_EquipPassiveKetsugiDirectly", "KetsugiComponent:Multicast_EquipKetsugiDirectly", "KetsugiComponent:Multicast_EquipPassiveKetsugiDirectly", "ScenarioActor:WaitForDeferredTeleportFinished", "ScenarioActor:WaitForLargePolyFinished", "ScenarioActor:WaitForMemoryResidueFinished", "ScenarioActor:WaitForPreparePolyFinished", "ScenarioActor:WaitForOnlineMultiplaySynced", "ScenarioActor:WaitForFadeFinished", "ScenarioManager:PlayMemoryResidue", "ScenarioManager:PlayLargePolySequence", "ScenarioManager:PrepareLargePolySequence", "ScenarioManager:StartLargePolyLoad", "LIBDeferredTeleportManager:BeginDeferredTeleport", "DeferredTeleportDriver:NotifyReadyToBeginTeleport", "DeferredTeleportDriver:NotifyReadyToEndTeleport", "CharacterHelper:RequestPlayerTeleportToHost", "ArticleAccessUIComponentBase:EquipActiveKetsugi", "ArticleAccessUIComponentBase:EquipPassiveKetsugi", "ArticleAccessUIComponentBase:EquipBloodCode", "CharacterHelper:EquipBloodCode", "BloodCodeComponent:Server_EquipBloodCode", "CheckPointUIComponent:MasterKetsugi", "CharacterHelper:SetBuddy", "CharacterHelper:BuddySpawn", "CharacterHelper:ResetBuddy", "CharacterHelper:BuddyInstanceDestroy", "CharacterHelper:RemoveBuddyVolatileSave", "ScenarioActor:RegisterBuddyByte", "ScenarioActor:RegisterBuddyName", "ScenarioActor:ReleaseBuddy", "UIHelper:RequestLoadingFade"};
static const uint64_t g_gift_addr[GIFT_N] = {0x140A5E650ULL, 0x140A5E800ULL, 0x140A5B330ULL, 0x140AF0CD0ULL, 0x140AF0DD0ULL, 0x140AEFD90ULL, 0x140AEFE90ULL, 0x140B41190ULL, 0x140B41470ULL, 0x140B41550ULL, 0x140B41710ULL, 0x140B41630ULL, 0x140B41270ULL, 0x140B4B1D0ULL, 0x140B4B150ULL, 0x140B4B500ULL, 0x140B4CD80ULL, 0x140AA28F0ULL, 0x140AA3E00ULL, 0x140AA3E20ULL, 0x140A76B90ULL, 0x140A121C0ULL, 0x140A12310ULL, 0x140A12280ULL, 0x140A5E740ULL, 0x140A45360ULL, 0x140A84350ULL, 0x140A77D40ULL, 0x140A5B9B0ULL, 0x140A77010ULL, 0x140A5B940ULL, 0x140A75BF0ULL, 0x140B3E8F0ULL, 0x140B3E9A0ULL, 0x140B3EA50ULL, 0x140B6EE30ULL};
static const char *g_gift_expect[GIFT_N] = {"\xE9\x4B\xFD\x2D\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xDB\x04\x2E\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x3B\x58\x2D\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xCB\x35\xBB\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x5B\x38\xBB\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x3B\x14\xBB\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x3B\x15\xBB\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x3B\x3C\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x5B\x41\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x0B\x43\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xCB\x44\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x0B\x44\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xEB\x3D\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x5B\xEC\x28\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x9B\xE8\x28\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x4B\xEE\x28\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x5B\x43\x29\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x5B\x2D\x64\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xDB\x63\x64\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x6B\x66\x64\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x1B\x27\x33\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x2B\xE6\xD0\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x5B\xE9\xD0\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xBB\xE7\xD0\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x2B\xFE\x2D\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xDB\x74\x14\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xAB\xA3\x3A\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xCB\x58\x33\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xDB\x67\x2D\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x5B\x33\x33\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xDB\x66\x2D\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xAB\xFB\x32\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x4B\xD2\x22\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xDB\xD2\x22\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xFB\xD4\x22\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xDB\x81\x52\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC"};
static exec_fn g_gift_orig[GIFT_N];
static volatile LONG g_gift_count[GIFT_N];
static volatile uintptr_t g_museum_actor;   // (declared here so the memory start can clear it; set by the late scenario hooks)
static void gift_note(int i, void *c, void *st) {
    if (strstr(g_gift_name[i], "WaitForMemoryResidueFinished")) g_memory_actor = (uintptr_t)c;
    // session 10: the memory moves the host into its own area and waits for the guest, who never arrives (his game has no memory
    // ground, he falls). Treat the memory start like a host teleport: group teleport spawns the guest next to the host's memory
    // character once it is up (same "start"/"arrived" markers as a Mistle teleport).
    if (strstr(g_gift_name[i], "PlayMemoryResidue")) {
        g_memory_at = GetTickCount64(); g_memory_start_at = g_memory_at;
        InterlockedExchange(&g_mem_solo_over, 0);
        mem_lift_reset();
        // 2026-11-02: a second memory in the same game session (save reloaded) still had the first memory's museum actor here;
        // it was gone, so "memory end" fired 70 ms after the start (no guest memory window, a group teleport back, v5 off)
        g_museum_actor = 0;
        if (!g_host_pc && g_keep_outro) { write_guestmem(1); logf_("memory: guest memory window open (CoopProbe unlocks his input)"); }
        if (g_host_pc) relay_append("memstart");
    }
    if (g_keep_outro && g_group_teleport && g_memstart_tp && !g_guest_restore && strstr(g_gift_name[i], "PlayMemoryResidue")) {
        // (11-26 20:53) with the loading-screen gate (added for Mistle teleports, after the Ridge memory tests) the host waited 60 s
        // on its loading screen for a "level ready" that a guest never reports for a memory, and the guest hung in the air
        logf_("memory start: guest follows like a group teleport (quiet: no loading-screen gate)");
        write_teleport_marker("start quiet");
        InterlockedExchange(&g_tp_pending, 1);
    }
    if (InterlockedIncrement(&g_gift_count[i]) > 200) return;
    uintptr_t obj = 0;
    if (st && readable((uintptr_t)st + 0x18, 8)) obj = *(uintptr_t *)((uintptr_t)st + 0x18);
    logf_("TRACE %s ctx=0x%llX caller=0x%llX", g_gift_name[i], (unsigned long long)(uintptr_t)c, (unsigned long long)obj);
}

// Partner vote (partner_vote=1; owner 11-26: one shared partner; "x player wants to switch to x partner" and the others accept like the
// teleport vote, asked whenever a dialog choice makes someone the partner and the player said yes, or the partner is changed at the
// Mistle; forced story changes need no vote). The 11-26 recording: a guest's yes to Louis made HIS game call CharacterHelper:SetBuddy
// (his screen stayed black, nothing followed); the host's own yes ran SetBuddy -> BuddyInstanceDestroy -> RemoveBuddyVolatileSave ->
// BuddySpawn from its ScenarioActor. So, in co-op, for Blueprint calls (FFrame Code set):
//   guest: SetBuddy and the three that follow do not run on his PC (the partner lives in the host's world); when it was a choice (a
//          choice window was processed in the last 15 s, or the partner menu is open) the type goes to CoopNative.partnerreq.
//   host:  a choice is held the same way and goes to the vote; a forced story change (no choice just before) runs as always.
// The call's parameters are consumed with FFrame::Step + P_FINISH, as the game's own thunk would, so the script continues normally.
// Calls through ProcessEvent (Code empty: our own replay after a passed vote) always run.
static volatile LONG g_partner_vote;
static volatile ULONGLONG g_window_processed_at, g_buddymenu_at, g_partner_hold_at;
// (11-26 20:49) the guest's yes to Louis was not seen as a choice: the window hook was installed during his first talk, after the
// window. A choice is now a SetBuddy from a talk or menu scene: CoopProbe lists the open ScenarioActors whose class is a talk
// ("_talk") or a companion menu ("_Menu") ("talkscenes <hex> ...", up to 16), and the caller (FFrame Object) must be one of them.
static volatile uintptr_t g_talk_scenes[16];
static volatile LONG g_talk_scene_n;
static int talk_scene_listed(uintptr_t o) {
    for (LONG i = 0; i < g_talk_scene_n && i < 16; i++) if (g_talk_scenes[i] == o) return 1;
    return 0;
}
static int partner_hold(int i, void *ctx, void *st) {
    (void)ctx;
    const char *n = g_gift_name[i];
    int is_set = strcmp(n, "CharacterHelper:SetBuddy") == 0;
    int is_follow = strcmp(n, "CharacterHelper:BuddyInstanceDestroy") == 0 || strcmp(n, "CharacterHelper:RemoveBuddyVolatileSave") == 0 ||
                    strcmp(n, "CharacterHelper:BuddySpawn") == 0;
    int is_reset = strcmp(n, "CharacterHelper:ResetBuddy") == 0;
    // Story audit (11-27): field story flows run on every PC and change the LOCAL player's partner (e01803 ResetBuddy, e01806 SetBuddy
    // Louis after Oliver Collins; prologue e01203/e01206 ResetBuddy, e01300 ResetBuddy + SetBuddy Oliver). On a guest nothing can spawn
    // that partner (the spawn needs the GameMode, host only), so his game holds "partner = Louis" with no partner: the 11-26 20:56 crash
    // in the blood-code scene had the partner interface on the stack. With guest_story_partner_skip=1 the guest skips them (the host
    // owns the one shared partner). Round 5 (20:37, skipped) vs round 6 (20:53, run): his memory ended 2 s after its start in both, so
    // the skip did not end it early; the round-5 crash was the memory's own check of the host's character (Memory_e01900 CheckPlayer).
    if (is_reset) {
        if (g_coop_host || !g_guest_story_partner_skip || !coop_fresh()) return 0;
        uintptr_t s0 = (uintptr_t)st;
        if (!s0 || !readable(s0 + 0x18, 0x18) || *(uintptr_t *)(s0 + 0x20) == 0) return 0;
        void *o0 = *(void **)(s0 + 0x18);
        if (talk_scene_listed((uintptr_t)o0)) return 0;   // a menu's dismiss: runs as before
        uintptr_t target = 0;
        ((frame_step_fn)ADDR_FRAME_STEP)(st, o0, &target);
        *(uintptr_t *)(s0 + 0x20) += 1;   // P_FINISH
        logf_("partner: ResetBuddy(0x%llX) on the guest from a story scene (0x%llX) -> skipped (guest_story_partner_skip; the host owns the partner)",
              (unsigned long long)target, (unsigned long long)(uintptr_t)o0);
        return 1;
    }
    // a guest's change never runs on his PC in co-op (it hangs there); partner_vote only decides whether the host asks everyone first
    if ((!is_set && !is_follow) || !coop_fresh() || (g_coop_host && !g_partner_vote)) return 0;
    uintptr_t s = (uintptr_t)st;
    if (!s || !readable(s + 0x18, 0x18) || *(uintptr_t *)(s + 0x20) == 0) return 0;   // not a Blueprint call: runs
    ULONGLONG now = GetTickCount64();
    int guest = !g_coop_host;
    void *obj = *(void **)(s + 0x18);
    int choice = talk_scene_listed((uintptr_t)obj) || (g_buddymenu_at && now - g_buddymenu_at < 3000);
    if (is_set) {
        // forced story changes: on the host they run as always; on a guest they run unless guest_story_partner_skip=1 (see above)
        if (!choice && !(guest && g_guest_story_partner_skip)) { logf_("partner: SetBuddy on the %s without a choice just before (story) -> runs as always", guest ? "guest" : "host"); return 0; }
        if (!choice) {
            uintptr_t target = 0; uint64_t type = 0;
            ((frame_step_fn)ADDR_FRAME_STEP)(st, obj, &target);
            ((frame_step_fn)ADDR_FRAME_STEP)(st, obj, &type);
            *(uintptr_t *)(s + 0x20) += 1;   // P_FINISH
            logf_("partner: SetBuddy(0x%llX, type %u) on the guest from a story scene (0x%llX) -> skipped (guest_story_partner_skip; the host owns the partner)",
                  (unsigned long long)target, (unsigned)(type & 0xFF), (unsigned long long)(uintptr_t)obj);
            return 1;
        }
        uintptr_t target = 0; uint64_t type = 0;
        ((frame_step_fn)ADDR_FRAME_STEP)(st, obj, &target);
        ((frame_step_fn)ADDR_FRAME_STEP)(st, obj, &type);
        *(uintptr_t *)(s + 0x20) += 1;   // P_FINISH
        g_partner_hold_at = now;
        unsigned ty = (unsigned)(type & 0xFF);
        if (choice) {
            char path[MAX_PATH + 32];
            snprintf(path, sizeof path, "%sCoopNative.partnerreq", g_dir);
            FILE *f = fopen(path, "w");
            // (11-26 19:44) + the calling object (the scene's ScenarioActor, or a menu widget): CoopProbe ends that scene cleanly
            if (f) { fprintf(f, "%u %d %llX\n", ty, guest, (unsigned long long)(uintptr_t)obj); fclose(f); }
        }
        logf_("partner: SetBuddy(0x%llX, type %u) on the %s, %s -> not run here%s", (unsigned long long)target, ty, guest ? "guest" : "host",
              choice ? "a choice" : "no choice just before (story)", choice ? ", everyone is asked (CoopNative.partnerreq)" : " (the host's world changes it)");
        return 1;
    }
    if (g_partner_hold_at && now - g_partner_hold_at < 10000) {
        uintptr_t target = 0;
        ((frame_step_fn)ADDR_FRAME_STEP)(st, obj, &target);
        *(uintptr_t *)(s + 0x20) += 1;
        logf_("partner: %s(0x%llX) after a held SetBuddy -> not run here", n, (unsigned long long)target);
        return 1;
    }
    return 0;
}
#define GIFT_DETOUR(i) static void gift_det_##i(void *c, void *st, void *r) { gift_note(i, c, st); if (partner_hold(i, c, st)) return; g_gift_orig[i](c, st, r); }
GIFT_DETOUR(0)
GIFT_DETOUR(1)
GIFT_DETOUR(2)
GIFT_DETOUR(3)
GIFT_DETOUR(4)
GIFT_DETOUR(5)
GIFT_DETOUR(6)
GIFT_DETOUR(7)
GIFT_DETOUR(8)
GIFT_DETOUR(9)
GIFT_DETOUR(10)
GIFT_DETOUR(11)
GIFT_DETOUR(12)
GIFT_DETOUR(13)
GIFT_DETOUR(14)
GIFT_DETOUR(15)
GIFT_DETOUR(16)
GIFT_DETOUR(17)
GIFT_DETOUR(18)
GIFT_DETOUR(19)
GIFT_DETOUR(20)
GIFT_DETOUR(21)
GIFT_DETOUR(22)
GIFT_DETOUR(23)
GIFT_DETOUR(24)
GIFT_DETOUR(25)
GIFT_DETOUR(26)
GIFT_DETOUR(27)
GIFT_DETOUR(28)
GIFT_DETOUR(29)
GIFT_DETOUR(30)
GIFT_DETOUR(31)
GIFT_DETOUR(32)
GIFT_DETOUR(33)
GIFT_DETOUR(34)
GIFT_DETOUR(35)
static void *g_gift_det[GIFT_N] = {(void *)gift_det_0, (void *)gift_det_1, (void *)gift_det_2, (void *)gift_det_3, (void *)gift_det_4, (void *)gift_det_5, (void *)gift_det_6, (void *)gift_det_7, (void *)gift_det_8, (void *)gift_det_9, (void *)gift_det_10, (void *)gift_det_11, (void *)gift_det_12, (void *)gift_det_13, (void *)gift_det_14, (void *)gift_det_15, (void *)gift_det_16, (void *)gift_det_17, (void *)gift_det_18, (void *)gift_det_19, (void *)gift_det_20, (void *)gift_det_21, (void *)gift_det_22, (void *)gift_det_23, (void *)gift_det_24, (void *)gift_det_25, (void *)gift_det_26, (void *)gift_det_27, (void *)gift_det_28, (void *)gift_det_29, (void *)gift_det_30, (void *)gift_det_31, (void *)gift_det_32, (void *)gift_det_33, (void *)gift_det_34, (void *)gift_det_35};

// Trigger trace (trigger_trace=1, log only; 2026-11-26, owner: "i'd prefer that it really does copy the whole sequence of activating a
// mistle - from the animation, effects and text. if you need me to record it as the host, we can do that"). The exec functions of the
// interaction chain (the character's FieldTriggerActionComponent, FieldTriggerBase, Mistle, door, rotten Mistle, messages, montages):
// every call (300 per function) is logged and its object, the object's class, its owner and the calling script function go to
// CoopNative.names as FName indices, so CoopProbe logs them as text ("trace: <function> on <object> (<class>) of <owner> from <fn>").
// Only entry stubs (E9 jump + CC) are hooked: 11-26 19:05 the host crashed 23 s after start with hooks in shared compiled exec
// bodies (other code jumps into their middle); those (ClearBindTrigger, OnAnimNotifyGetItem, ProcessFinish, CheckPointBase
// OpenImmediate, DoorBase OnRep_DoorState / DoorAnimationTimelineFinished / OpenImmediate, RadarMapReleaser MulticastReleaseMap /
// OnRepMapReleased) are left out.
#define TT_N 23
static const char *g_tt_name[TT_N] = {"FieldTriggerActionComponent:SetBindCharacter", "FieldTriggerActionComponent:Server_SetBindTrigger", "FieldTriggerActionComponent:RPCServer_SetBindCharacter", "FieldTriggerActionComponent:RequestPlayAnimation", "FieldTriggerActionComponent:ProcessFieldTriggerEvent", "FieldTriggerActionComponent:OnInputActionButton", "FieldTriggerActionComponent:Multicast_SetBindTrigger", "FieldTriggerBase:ProcessInputButtonEvent", "FieldTriggerBase:OnNotifyFieldTriggerExecution", "FieldTriggerBase:SetInputEventParam", "FieldTriggerBase:SetState", "FieldTriggerBase:OnInputEventTriggered", "FieldTriggerBase:PlayFieldTriggerSound", "FieldTriggerBase:SetGimmickVisibility", "CheckPointBase:Multicast_InitState", "CheckPointBase:OnStartedAnimation", "CheckPointBase:OnEndedAnimation", "CheckPointBase:OnPreStartAnimation", "DoorBase:Multicast_InitState", "UIHelper:ShowPopupMessage", "UIHelper:ShowNetworkMessage", "UIHelper:ShowTutorialMessage", "Character:PlayAnimMontage"};
static const uint64_t g_tt_addr[TT_N] = {0x140ACEB10ULL, 0x140ACEA50ULL, 0x140ACE600ULL, 0x140ACE700ULL, 0x140ACE3A0ULL, 0x140ACE190ULL, 0x140ACDBF0ULL, 0x140AD48B0ULL, 0x140AD4740ULL, 0x140AD4F40ULL, 0x140AD50F0ULL, 0x140AD46C0ULL, 0x140AD4830ULL, 0x140AD4D80ULL, 0x140A8BEC0ULL, 0x140B83680ULL, 0x140A843E0ULL, 0x140A84470ULL, 0x140B68370ULL, 0x140B703F0ULL, 0x140B702B0ULL, 0x140B70590ULL, 0x14230E2B0ULL};
static const char *g_tt_expect[TT_N] = {"\xE9\xEB\xDA\x93\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x6B\xDA\x93\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x9B\xD3\x93\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x4B\xD5\x93\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x0B\xCF\x93\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x5B\xC9\x93\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x2B\xC4\x93\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x4B\x90\x9C\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x2B\x87\x9C\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x2B\xC2\x9C\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xEB\xC6\x9C\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x8B\x7B\x9C\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x1B\x8C\x9C\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x0B\xA4\x9C\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x3B\x92\x3E\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x3B\x28\x5E\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x4B\xA5\x3A\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x3B\xA6\x3A\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x4B\xB5\x4F\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x9B\xAE\x52\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xAB\xAD\x52\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xAB\xAF\x52\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x6B\xAF\x18\x0E\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC"};
static exec_fn g_tt_orig[TT_N];
static volatile LONG g_tt_count[TT_N];
static void tt_note(int i, void *c, void *st) {
    if (InterlockedIncrement(&g_tt_count[i]) > 300) return;
    uintptr_t o = (uintptr_t)c, s = (uintptr_t)st;
    int oi = 0, on = 0, ci = 0, fi = 0, ui = 0, un = 0;
    if (o && readable(o + 0x10, 0x18)) {
        oi = *(int *)(o + 0x18); on = *(int *)(o + 0x1C);
        uintptr_t cl = *(uintptr_t *)(o + 0x10), ou = *(uintptr_t *)(o + 0x20);
        if (cl && readable(cl + 0x18, 4)) ci = *(int *)(cl + 0x18);
        if (ou && readable(ou + 0x18, 8)) { ui = *(int *)(ou + 0x18); un = *(int *)(ou + 0x1C); }
    }
    // (11-27 15:03 host start crash: the same IsValidIndex assert) no calling-function name here either: our own Lua call of
    // UIHelper:ShowPopupMessage reached this hook with a frame whose Node +0x18 is no name index, and CoopProbe's FName(index) asserts
    (void)s;
    logf_("TT %s ctx=0x%llX", g_tt_name[i], (unsigned long long)o);
    char p[MAX_PATH + 32];
    snprintf(p, sizeof p, "%sCoopNative.names", g_dir);
    FILE *f = fopen(p, "a");
    if (f) { fprintf(f, "%s %d %d %d %d %d %d\n", g_tt_name[i], oi, on, ci, fi, ui, un); fclose(f); }
}
#define TT_DETOUR(i) static void tt_det_##i(void *c, void *st, void *r) { tt_note(i, c, st); g_tt_orig[i](c, st, r); }
TT_DETOUR(0)
TT_DETOUR(1)
TT_DETOUR(2)
TT_DETOUR(3)
TT_DETOUR(4)
TT_DETOUR(5)
TT_DETOUR(6)
TT_DETOUR(7)
TT_DETOUR(8)
TT_DETOUR(9)
TT_DETOUR(10)
TT_DETOUR(11)
TT_DETOUR(12)
TT_DETOUR(13)
TT_DETOUR(14)
TT_DETOUR(15)
TT_DETOUR(16)
TT_DETOUR(17)
TT_DETOUR(18)
TT_DETOUR(19)
TT_DETOUR(20)
TT_DETOUR(21)
TT_DETOUR(22)
static void *g_tt_det[TT_N] = {(void *)tt_det_0, (void *)tt_det_1, (void *)tt_det_2, (void *)tt_det_3, (void *)tt_det_4, (void *)tt_det_5, (void *)tt_det_6, (void *)tt_det_7, (void *)tt_det_8, (void *)tt_det_9, (void *)tt_det_10, (void *)tt_det_11, (void *)tt_det_12, (void *)tt_det_13, (void *)tt_det_14, (void *)tt_det_15, (void *)tt_det_16, (void *)tt_det_17, (void *)tt_det_18, (void *)tt_det_19, (void *)tt_det_20, (void *)tt_det_21, (void *)tt_det_22};
// ST BEGIN (generated by st_gen.py; story_trace=1: log-only hooks on the story chain, entry stubs only)
#define ST_N 53
static const char *g_st_name[ST_N] = {"ScenarioManager:ExecuteFlowDiagram", "ScenarioManager:ExecuteFlowDiagramInScenario", "ScenarioManager:DeleteFlowDiagram", "ScenarioManager:FinishScenario", "ScenarioManager:ForceQuitScenario", "ScenarioManager:MoveToRestorePosition", "ScenarioManager:PlayLargePoly", "ScenarioManager:PlaySpecialPoly", "ScenarioManager:PlayUpInternalScenario", "ScenarioManager:PrepareSpecialPoly", "ScenarioManager:SaveRespawnPositionByTag", "ScenarioManager:SaveRestorePositionByTag", "ScenarioManager:SetCheckPointVisibility", "ScenarioManager:SetProgressFlag", "ScenarioManager:StartSpecialPolySequence", "ScenarioManager:DirectPlayLevelSequence", "ScenarioActor:BootUpScenario", "ScenarioActor:GoBackHideout", "ScenarioActor:InitAsFlowDiagram", "ScenarioActor:IsNeedPlayerSpawnOnExist", "ScenarioActor:JumpToSequence", "ScenarioActor:LocalFadeInEx", "ScenarioActor:LocalFadeOutEx", "ScenarioActor:OpenCheckPoint", "ScenarioActor:OpenUI", "ScenarioActor:SetAbortOnce", "ScenarioActor:SetProgressFlag", "ScenarioActor:TakeArticle", "ScenarioActor:OnMovieScenePlay", "ScenarioSequencePolyActor:HideAllScenarioCharacters", "ScenarioSequencePolyActor:OpenCheckPoint", "CharacterHelper:AcquireBloodCode", "CharacterHelper:UpdateAllBloodCodeStatus", "CharacterHelper:SetRestrictedActionInBaseInfo", "CharacterHelper:ClearRestrictedActionInBaseInfo", "AppFlowManager:RequestFlowTransition", "AppFlowManager:FinishWorldTraversal", "AppSaveManager:SaveASync", "AppSaveManager:SetGameProgress", "AppFieldManager:SuspendFieldTracking", "AppFieldManager:ResumeFieldTracking", "AppFieldManager:SetFieldTracker", "AppFieldManager:ResetFieldHistory", "UIHelper:RequestSolidFade", "UIHelper:ShowEffectFade", "UIHelper:HideEffectFade", "UIHelper:RequestUnfade", "GameModeBase:RestartPlayer", "GameModeBase:RestartPlayerAtTransform", "GameModeBase:RestartPlayerAtPlayerStart", "GameplayStatics:LoadStreamLevel", "GameplayStatics:UnloadStreamLevel", "GameplayStatics:OpenLevel"};
static const uint64_t g_st_addr[ST_N] = {0x140B491F0ULL, 0x140B492B0ULL, 0x140B49000ULL, 0x140B49370ULL, 0x140B493F0ULL, 0x140B4ABB0ULL, 0x140B4AFF0ULL, 0x140B4B2F0ULL, 0x140B4B450ULL, 0x140B4B580ULL, 0x140B4BC80ULL, 0x140B4BEA0ULL, 0x140B4C440ULL, 0x140B4C920ULL, 0x140B4CED0ULL, 0x140B49140ULL, 0x140B3BCB0ULL, 0x140B3CD50ULL, 0x140B3CD70ULL, 0x140B3D0C0ULL, 0x140B3D2A0ULL, 0x140B3D3F0ULL, 0x140B3D540ULL, 0x140B3E1E0ULL, 0x140B3E2A0ULL, 0x140B3F150ULL, 0x140B3F8D0ULL, 0x140B406D0ULL, 0x140B3E180ULL, 0x140B528F0ULL, 0x140B535C0ULL, 0x140A5B050ULL, 0x140A7CD40ULL, 0x140A7A8B0ULL, 0x140A5CF30ULL, 0x1409F7CE0ULL, 0x1409F55E0ULL, 0x140A06490ULL, 0x140A06BE0ULL, 0x1409F8220ULL, 0x1409F7EC0ULL, 0x1409F7F30ULL, 0x1409F7E10ULL, 0x140B6EF90ULL, 0x140B70110ULL, 0x140B6CF10ULL, 0x140B6F290ULL, 0x142337520ULL, 0x142337680ULL, 0x1423375B0ULL, 0x142335960ULL, 0x14233B3B0ULL, 0x142336070ULL};
static const char *g_st_expect[ST_N] = {"\xE9\x0B\x55\x28\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x2B\x57\x28\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x1B\x4D\x28\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x0B\x58\x28\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x2B\x5A\x28\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x4B\xDB\x28\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x5B\xE8\x28\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xCB\xEC\x28\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x1B\xED\x28\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x6B\xEF\x28\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xDB\xFF\x28\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x8B\x02\x29\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x0B\x18\x29\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xCB\x34\x29\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x9B\x45\x29\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xFB\x51\x28\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x0B\xE2\x20\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x8B\x2B\x21\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x2B\x2D\x21\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x5B\x40\x21\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xDB\x49\x21\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xFB\x4E\x21\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xCB\xA1\x22\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xDB\xC3\x22\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xAB\xC4\x22\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x8B\xF0\x22\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x8B\x17\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xEB\x26\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xFB\xB9\x22\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xFB\x8F\x46\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x1B\xB4\x46\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x0B\x53\x2D\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x9B\x58\x34\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x7B\xC9\x33\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x7B\x9C\x2D\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xAB\xC0\xB9\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xDB\x49\xB9\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x1B\xDB\xCB\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xAB\xE7\xCB\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xDB\xCB\xB9\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x4B\xC4\xB9\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x6B\xC7\xB9\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xDB\xC2\xB9\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xDB\x84\x52\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x4B\xAD\x52\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x8B\x2B\x52\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x2B\x87\x52\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x9B\x29\x38\x0E\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xDB\x2C\x38\x0E\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xFB\x2B\x38\x0E\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x4B\x05\x38\x0E\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xBB\xB0\x38\x0E\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x5B\x0F\x38\x0E\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC"};
static exec_fn g_st_orig[ST_N];
static volatile LONG g_st_count[ST_N];
// the call's first literal argument, read from the calling script's bytes (Code = FFrame +0x20): an EX_StringConst (0x1F, ASCII
// up to a 0) or an EX_NameConst (0x21 + FScriptName: comparison index first). Heuristic: only for the log.
static void st_arg(uintptr_t s, char *str, size_t n, int *nidx) {
    str[0] = 0; *nidx = 0;
    if (!s || !readable(s + 0x20, 8)) return;
    uintptr_t code = *(uintptr_t *)(s + 0x20);
    if (!code || !readable(code, 96)) return;
    const uint8_t *p = (const uint8_t *)code;
    for (int k = 0; k < 64; k++) {
        if (p[k] == 0x1F) {
            int L = 0;
            while (k + 1 + L < 96 && p[k + 1 + L] >= 0x20 && p[k + 1 + L] < 0x7F && L < 80) L++;
            if (L >= 2 && k + 1 + L < 96 && p[k + 1 + L] == 0) { size_t m = (size_t)L < n - 1 ? (size_t)L : n - 1; memcpy(str, p + k + 1, m); str[m] = 0; return; }
        }
        // (11-27 09:24: both games died at the title on "Assertion failed: IsValidIndex(Index)" in NameTypes.h, called from UE4SS)
        // the EX_NameConst guess could pick random bytes as a name index, and CoopProbe's FName(index) asserts on an invalid one:
        // only string arguments are read now (plain bytes, nothing is looked up)
    }
}
static void st_note(int i, void *c, void *st) {
    uintptr_t o = (uintptr_t)c, s = (uintptr_t)st;
    // (11-29 22:00, story_mode=host) every story point a game script sets goes to CoopProbe, before the log cap (400 calls per hook
    // would silence it in a long session), with the setting object's name: "<symbol>\t<object>". Our own Lua calls (CoopProgress's
    // SetGameProgress) carry no script argument here and are not written.
    if (strstr(g_st_name[i], ":SetProgressFlag") || strstr(g_st_name[i], ":SetGameProgress")) {
        char a0[88]; int n0 = 0; st_arg(s, a0, sizeof a0, &n0);
        if (a0[0]) {
            char who[128] = "-";
            if (o && ac_is_obj(o)) ac_name(o, who, sizeof who);
            char fp[MAX_PATH + 32]; snprintf(fp, sizeof fp, "%sCoopNative.flagset", g_dir);
            FILE *ff = fopen(fp, "a"); if (ff) { fprintf(ff, "%s\t%s\n", a0, who); fclose(ff); }
        }
    }
    if (InterlockedIncrement(&g_st_count[i]) > 400) return;
    int oi = 0, on = 0, ci = 0, fi = 0, ui = 0, un = 0, ni = 0;
    if (o && readable(o + 0x10, 0x18)) {
        oi = *(int *)(o + 0x18); on = *(int *)(o + 0x1C);
        uintptr_t cl = *(uintptr_t *)(o + 0x10), ou = *(uintptr_t *)(o + 0x20);
        if (cl && readable(cl + 0x18, 4)) ci = *(int *)(cl + 0x18);
        if (ou && readable(ou + 0x18, 8)) { ui = *(int *)(ou + 0x18); un = *(int *)(ou + 0x1C); }
    }
    // (11-27 09:36 host start crash, the same IsValidIndex assert as 09:24) no calling-function name here: for calls from native
    // code the frame's Node is not a function, its +0x18 is not a name index, and CoopProbe's FName(index) asserts on it
    (void)fi;
    char a[88]; st_arg(s, a, sizeof a, &ni);
    logf_("ST %s ctx=0x%llX%s%s%s", g_st_name[i], (unsigned long long)o, a[0] ? " arg \"" : "", a, a[0] ? "\"" : "");
    char p[MAX_PATH + 32];
    snprintf(p, sizeof p, "%sCoopNative.names", g_dir);
    FILE *f = fopen(p, "a");
    if (f) { fprintf(f, "STORY:%s %d %d %d %d %d %d %d %s\n", g_st_name[i], oi, on, ci, fi, ui, un, ni, a[0] ? a : "-"); fclose(f); }
    // (11-29 11:05) every story flag this game sets goes to CoopProbe (the guest's story notice: the game's own call, not a read-back;
    // ScenarioActor:GetProgressFlag on the guest gave false before and after the conversation had set it): written above, before the cap
}
// (11-27 09:12, co-op chain trace) a flow the host starts at run time (ScenarioManager:ExecuteFlowDiagram, e.g. e02000_e02100 at the
// memory end) is replicated: its copy reached the guest 19 ms later (Role SimulatedProxy, it never starts there: BP_Scenario starts
// only with authority) and registered itself in his ScenarioManager (InitAsFlowDiagram); 0.4 s later his own memory end started his
// own copy -> two registered flows of one class; 2.5 s later his game thread overflowed its stack (the same overflow at the same
// stack spot as 08:25; round 6's crash had ..._e02000_e02100_C_1 on its stack). guest_flow_dedupe=1: on the guest, InitAsFlowDiagram
// on a flow whose Role (AActor +0x118) is not Authority (3) is not run, so only his own copy (which plays the chain) is registered.
static int st_hold(int i, void *c, void *st, void *r) {
    if (strcmp(g_st_name[i], "ScenarioManager:PlaySpecialPoly") == 0) g_special_poly_at = GetTickCount64();
    if (strcmp(g_st_name[i], "ScenarioActor:TakeArticle") == 0) { g_bc_actor = (uintptr_t)c; g_bc_fadein_at = 0; }
    if (strcmp(g_st_name[i], "ScenarioActor:LocalFadeInEx") == 0 && c && (uintptr_t)c == g_bc_actor) g_bc_fadein_at = GetTickCount64();
    // fallback B (guest_skip_bc_scene=1): on the guest his own blood-code special poly is not played (it crashed twice on his
    // parked body). Only when the script bytes are exactly PlaySpecialPoly(self, "GetBC_...", false): EX_Self 0x17, EX_StringConst
    // 0x1F <text> 0, EX_False 0x28, EX_EndFunctionParms 0x16; Code is moved past them and the call answers false (his flow then
    // ends there: no Home Base cutscene on his PC; the host's game brings him there).
    if (g_guest_skip_bc && !g_coop_host && coop_fresh() && strcmp(g_st_name[i], "ScenarioManager:PlaySpecialPoly") == 0) {
        uintptr_t s = (uintptr_t)st;
        if (s && readable(s + 0x20, 8)) {
            uint8_t *code = *(uint8_t **)(s + 0x20);
            if (code && readable((uintptr_t)code, 96) && code[0] == 0x17 && code[1] == 0x1F && memcmp(code + 2, "GetBC_", 6) == 0) {
                size_t L = strnlen((const char *)code + 2, 80);
                if (L < 80 && code[2 + L] == 0 && code[3 + L] == 0x28 && code[4 + L] == 0x16) {
                    *(uintptr_t *)(s + 0x20) += 5 + L;
                    if (r) *(uint8_t *)r = 0;
                    logf_("blood-code scene: PlaySpecialPoly(\"%.*s\") not played on the guest (guest_skip_bc_scene) -> answered false", (int)L, (const char *)code + 2);
                    return 1;
                }
            }
        }
    }
    if (!g_guest_flow_dedupe || g_coop_host || !coop_fresh()) return 0;
    if (strcmp(g_st_name[i], "ScenarioActor:InitAsFlowDiagram") != 0) return 0;
    uintptr_t o = (uintptr_t)c, s = (uintptr_t)st;
    if (!o || !readable(o + 0x118, 1) || !s || !readable(s + 0x20, 8) || *(uintptr_t *)(s + 0x20) == 0) return 0;
    uint8_t role = *(uint8_t *)(o + 0x118);
    if (role == 3) return 0;
    *(uintptr_t *)(s + 0x20) += 1;   // no parameters: P_FINISH
    logf_("flow dedupe: InitAsFlowDiagram on 0x%llX (role %u = the host's copy) -> not registered on the guest (guest_flow_dedupe)", (unsigned long long)o, role);
    return 1;
}
#define ST_DETOUR(i) static void st_det_##i(void *c, void *st, void *r) { st_note(i, c, st); if (st_hold(i, c, st, r)) return; g_st_orig[i](c, st, r); }
ST_DETOUR(0)
ST_DETOUR(1)
ST_DETOUR(2)
ST_DETOUR(3)
ST_DETOUR(4)
ST_DETOUR(5)
ST_DETOUR(6)
ST_DETOUR(7)
ST_DETOUR(8)
ST_DETOUR(9)
ST_DETOUR(10)
ST_DETOUR(11)
ST_DETOUR(12)
ST_DETOUR(13)
ST_DETOUR(14)
ST_DETOUR(15)
ST_DETOUR(16)
ST_DETOUR(17)
ST_DETOUR(18)
ST_DETOUR(19)
ST_DETOUR(20)
ST_DETOUR(21)
ST_DETOUR(22)
ST_DETOUR(23)
ST_DETOUR(24)
ST_DETOUR(25)
ST_DETOUR(26)
ST_DETOUR(27)
ST_DETOUR(28)
ST_DETOUR(29)
ST_DETOUR(30)
ST_DETOUR(31)
ST_DETOUR(32)
ST_DETOUR(33)
ST_DETOUR(34)
ST_DETOUR(35)
ST_DETOUR(36)
ST_DETOUR(37)
ST_DETOUR(38)
ST_DETOUR(39)
ST_DETOUR(40)
ST_DETOUR(41)
ST_DETOUR(42)
ST_DETOUR(43)
ST_DETOUR(44)
ST_DETOUR(45)
ST_DETOUR(46)
ST_DETOUR(47)
ST_DETOUR(48)
ST_DETOUR(49)
ST_DETOUR(50)
ST_DETOUR(51)
ST_DETOUR(52)
static void *g_st_det[ST_N] = {(void *)st_det_0, (void *)st_det_1, (void *)st_det_2, (void *)st_det_3, (void *)st_det_4, (void *)st_det_5, (void *)st_det_6, (void *)st_det_7, (void *)st_det_8, (void *)st_det_9, (void *)st_det_10, (void *)st_det_11, (void *)st_det_12, (void *)st_det_13, (void *)st_det_14, (void *)st_det_15, (void *)st_det_16, (void *)st_det_17, (void *)st_det_18, (void *)st_det_19, (void *)st_det_20, (void *)st_det_21, (void *)st_det_22, (void *)st_det_23, (void *)st_det_24, (void *)st_det_25, (void *)st_det_26, (void *)st_det_27, (void *)st_det_28, (void *)st_det_29, (void *)st_det_30, (void *)st_det_31, (void *)st_det_32, (void *)st_det_33, (void *)st_det_34, (void *)st_det_35, (void *)st_det_36, (void *)st_det_37, (void *)st_det_38, (void *)st_det_39, (void *)st_det_40, (void *)st_det_41, (void *)st_det_42, (void *)st_det_43, (void *)st_det_44, (void *)st_det_45, (void *)st_det_46, (void *)st_det_47, (void *)st_det_48, (void *)st_det_49, (void *)st_det_50, (void *)st_det_51, (void *)st_det_52};
// ST END

// Late scenario trace (session 10): the memory waits for the guest and the wait is unknown. Tracing every ScenarioActor wait
// from the start hung the boss intro (10-29), so these are installed only after a boss kill with keep_outro (worker thread,
// MinHook), and log each call with its scenario actor.
#define LATE_N 42
#define LATE_SEQ_FIRST 34   // (11-28) the level sequence calls below: memory intro study
static const char *g_late_name[LATE_N] = {"ScenarioActor:WaitForWindowTime", "ScenarioActor:WaitForWindowProcessedOrTime", "ScenarioActor:WaitForWindowProcessed", "ScenarioActor:WaitForUIClosedEx", "ScenarioActor:WaitForUIClosed", "ScenarioActor:WaitForTurnTo", "ScenarioActor:WaitForSpecialPolyFinished", "ScenarioActor:WaitForSenarioActivated", "ScenarioActor:WaitForScenarioFinished", "ScenarioActor:WaitForOnlineMultiplaySynced", "ScenarioActor:WaitForFlowDiagramFinished", "ScenarioActor:WaitForFadeFinished", "ScenarioActor:WaitForDeferredTeleportFinished", "ScenarioActor:WaitForCharaPoseFinishedWithName", "ScenarioActor:WaitForCharaPoseFinishedWithByte", "ScenarioActor:WaitForCameraMoveFinished", "ScenarioActor:WaitForBurnOffFinishedWithName", "ScenarioActor:WaitForBurnOffFinishedWithByte", "ScenarioActor:WaitForAnimationFinished", "ScenarioActor:WaitForActorInvalid", "ScenarioActor:OnMemoryResidueFinished", "ScenarioActor:JumpToMemoryResidue", "MuseumUtilityActor:OnEventPlayed", "MuseumUtilityActor:OnEventFinished", "MuseumUtilityActor:FinishMuseum", "MuseumUtilityActor:SetIsAcceptSkip", "MuseumUtilityActor:SetScenarioFlowDiagram", "MuseumUtilityActor:SetEventSkipIndicator", "MuseumUtilityManager:SkipCurrentMuseum", "MuseumUtilityManager:FinishCurrentMuseum", "MuseumUtilityManager:KillMuseum", "MuseumUtilityManager:RetryCurrentMuseum", "MuseumUtilityManager:SetRelatedFlowDiagram", "MuseumUtilityManager:SetPlaceToGoBack", "MovieSceneSequencePlayer:Play", "LevelSequenceActor:SetBinding", "LevelSequenceActor:AddBinding", "LevelSequenceActor:SetSequence", "MovieSceneSequencePlayer:JumpToPosition", "MovieSceneSequencePlayer:SetPlaybackPosition", "AppCharacter:ExecuteAppearExpression", "AppCharacter:Multicast_SetEnableAppearExpression"};
static const uint64_t g_late_addr[LATE_N] = {0x140B42180ULL, 0x140B41FA0ULL, 0x140B41E80ULL, 0x140B41D60ULL, 0x140B41C40ULL, 0x140B41AD0ULL, 0x140B419F0ULL, 0x140B41910ULL, 0x140B417F0ULL, 0x140B41630ULL, 0x140B41350ULL, 0x140B41270ULL, 0x140B41190ULL, 0x140B41070ULL, 0x140B40F50ULL, 0x140B40E30ULL, 0x140B40D10ULL, 0x140B40BF0ULL, 0x140B40A80ULL, 0x140B40960ULL, 0x140B3E100ULL, 0x140B3D200ULL, 0x140B0A000ULL, 0x140B09F10ULL, 0x140B53920ULL, 0x140B0A790ULL, 0x140B0AAC0ULL, 0x140B0A770ULL, 0x140B0AB40ULL, 0x140B09100ULL, 0x140B09E90ULL, 0x140B0A540ULL, 0x140B0AA10ULL, 0x140B0A8A0ULL, 0x1417959D0ULL, 0x141A96F20ULL, 0x141A968D0ULL, 0x141A97150ULL, 0x141795930ULL, 0x141795B30ULL, 0x1409EE3D0ULL, 0x1409EEF90ULL};
static const char *g_late_expect[LATE_N] = {"\xE9\xDB\x5C\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x9B\x5B\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x3B\x5A\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x2B\x57\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x7B\x56\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x7B\x53\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x6B\x4F\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xEB\x4B\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xFB\x46\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x0B\x44\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xCB\x3F\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xEB\x3D\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x3B\x3C\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xFB\x3B\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x1B\x38\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x7B\x34\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x4B\x32\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x4B\x31\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x6B\x2D\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xEB\x2B\x23\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xAB\xB8\x22\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x7B\x47\x21\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x0B\xA8\xCF\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xCB\xA6\xCF\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\x48\x8B\x42\x20\x45\x33\xC0\x48\x85\xC0\x41\x0F\x95\xC0\x4C\x03", "\xE9\x4B\xC3\xCF\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xBB\xDB\xCF\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x4B\xC2\xCF\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x4B\xDE\xCF\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x1B\x6D\xCF\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xDB\xA5\xCF\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x5B\xB8\xCF\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xAB\xD2\xCF\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xCB\xCF\xCF\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x5B\x6C\x02\x0B\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xEB\xC6\x29\x0C\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xDB\xB8\x29\x0C\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x7B\xCF\x29\x0C\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xDB\x64\x02\x0B\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x6B\x76\x02\x0B\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x7B\x1D\xB6\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xCB\x51\xB6\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC"};
static exec_fn g_late_orig[LATE_N];
static volatile LONG g_late_count[LATE_N], g_late_installed;
// Museum state (session 10): OnMemoryResidueFinished is called through the museum manager's OnPostBeginPlayMuseum with the
// MuseumUtilityActor as its parameter (RPC-style call: FFrame+0x20 == 0, Locals at +0x28). Keep it for the worker's field dump.
static volatile ULONGLONG g_museum_at;
static int ac_is_obj(uintptr_t p);
static void ac_name(uintptr_t p, char *out, size_t n);
static void late_note(int i, void *c, void *st) {
    if (i >= LATE_SEQ_FIRST) {
        // (11-28, memory intro for the guest) who plays a level sequence or binds its characters: the player / actor it runs on (with its
        // outer, the sequence actor) and the object whose script made the call (FFrame + 0x18) with its class
        static volatile LONG seqn;
        uintptr_t caller = (st && readable((uintptr_t)st + 0x18, 8)) ? *(uintptr_t *)((uintptr_t)st + 0x18) : 0;
        char cn[96] = "-", own[96] = "-", on[96] = "-", ccl[96] = "-";
        if (ac_is_obj((uintptr_t)c)) {
            ac_name((uintptr_t)c, cn, sizeof cn);
            uintptr_t ou = *(uintptr_t *)((uintptr_t)c + 0x20);
            if (ac_is_obj(ou)) ac_name(ou, own, sizeof own);
        }
        if (caller && ac_is_obj(caller)) { ac_name(caller, on, sizeof on); ac_name(*(uintptr_t *)(caller + 0x10), ccl, sizeof ccl); }
        if (InterlockedIncrement(&seqn) <= 600) logf_("SEQ %s on %s (in %s) from %s (%s)", g_late_name[i], cn, own, on, ccl);
        if (g_memgate_at && i == LATE_SEQ_FIRST && own[0] != '-') memseq_note(own);
        return;
    }
    uintptr_t p0 = 0;
    if (st && readable((uintptr_t)st + 0x20, 16) && *(uintptr_t *)((uintptr_t)st + 0x20) == 0) {
        uintptr_t locals = *(uintptr_t *)((uintptr_t)st + 0x28);
        if (locals && readable(locals, 8)) p0 = *(uintptr_t *)locals;
    }
    if (strstr(g_late_name[i], "OnMemoryResidueFinished") && p0) { g_museum_actor = p0; g_museum_at = GetTickCount64(); }
    if (strcmp(g_late_name[i], "ScenarioActor:WaitForWindowProcessed") == 0) g_window_processed_at = GetTickCount64();   // partner vote: a choice
    // memory polish (1)+(2): the memory ends with FinishMuseum: stop v5/v4 there (back in the field many characters are in setup and
    // must not be reset), and treat the return to the field like a group teleport so the guest is spawned next to the host instead
    // of being left out of bounds (same "start"/"arrived" markers as a Mistle teleport).
    // (0x140B53920 is shared code called for many objects: only the museum actor itself counts)
    if (strstr(g_late_name[i], "FinishMuseum") && g_memory_at && g_museum_actor && (uintptr_t)c == g_museum_actor) {
        g_memory_at = 0;
        mem_solo_end("FinishMuseum");
        if (g_keep_outro && g_group_teleport) {
            logf_("memory end: v5 off; guest follows the host back %s", g_guest_restore ? "(guest restore: with the game's move)" : "like a group teleport");
            relay_append("memend");
            if (!g_guest_restore) { write_teleport_marker("start memend"); InterlockedExchange(&g_tp_pending, 1); }
        }
    }
    if (InterlockedIncrement(&g_late_count[i]) <= 100)
        logf_("LATE %s ctx=0x%llX param0=0x%llX", g_late_name[i], (unsigned long long)(uintptr_t)c, (unsigned long long)p0);
    // (11-30 23:55, Ridge memory e06800, owner: "when you skip the first time in this particular memory, you get a cutscene of Mia
    // seeing Nicola, then ... skip again to leave the memory") on both PCs the memory armed its leaving flow 0.4 s after the go (host
    // 23:29:27.293, guest 27.310: SetScenarioFlowDiagram + SetEventSkipIndicator + the NoRet Nicola spawn), so the first skip left at
    // once; in the 10-30 co-op runs it was armed only after the event (OnEventFinished -> 0.7 s -> arm). The level script reaches that
    // from TriggerBox5's overlap or its ArchiveForceSuc event: the script frames behind this call (the caller's frame and every earlier
    // frame found next to it) are logged with their function, object and first two locals (a BndEvt overlap: OverlappedActor, OtherActor)
    if (strcmp(g_late_name[i], "MuseumUtilityActor:SetScenarioFlowDiagram") == 0 && st) {
        static volatile LONG armn;
        if (InterlockedIncrement(&armn) <= 8) {
            uintptr_t f = (uintptr_t)st;
            for (int depth = 0; depth < 4 && f && readable(f, 0x90); depth++) {
                char fn[128] = "-", on[128] = "-", l0[128] = "-", l1[128] = "-";
                uintptr_t node = *(uintptr_t *)(f + 0x10), obj = *(uintptr_t *)(f + 0x18), loc = *(uintptr_t *)(f + 0x28);
                if (ac_is_obj(node)) ac_name(node, fn, sizeof fn);
                if (ac_is_obj(obj)) ac_name(obj, on, sizeof on);
                if (loc && readable(loc, 16)) {
                    uintptr_t a0 = *(uintptr_t *)loc, a1 = *(uintptr_t *)(loc + 8);
                    if (ac_is_obj(a0)) ac_name(a0, l0, sizeof l0);
                    if (ac_is_obj(a1)) ac_name(a1, l1, sizeof l1);
                }
                logf_("memory arm frame %d: %s on %s (locals: %s, %s) code 0x%llX", depth, fn, on, l0, l1, (unsigned long long)*(uintptr_t *)(f + 0x20));
                // the previous frame's place in FFrame differs between engine builds: take the first pointer after the flow stack that
                // is itself a frame (readable, its node an object)
                uintptr_t next = 0;
                for (int off = 0x48; off <= 0x88 && !next; off += 8) {
                    uintptr_t q = *(uintptr_t *)(f + off);
                    if (q && q != f && readable(q, 0x30) && ac_is_obj(*(uintptr_t *)(q + 0x10)) && ac_is_obj(*(uintptr_t *)(q + 0x18))) {
                        next = q;
                        if (depth == 0) logf_("memory arm: previous frame found at +0x%X", off);
                    }
                }
                f = next;
            }
        }
    }
}
// (12-09 17:47:27, the guest crashed) a guest's restoration memory: its museum's own end (MuseumUtilityActor:FinishMuseum, from the
// host's relayed skip or from its last zone's End event) is his own trip back to where the restoration was (loading screen,
// RequestPlayerSpawn, the Home Base levels loaded on his PC) -> engine check "WorldSettings". The host's memory end brings him back
// (its guest restore move). Not run on a guest while g_rsmem_at; the thunk's P_FINISH (Code += Code != 0) is done here.
static int late_block(int i, void *st) {
    if (strcmp(g_late_name[i], "MuseumUtilityActor:FinishMuseum") != 0) return 0;
    if (!g_rsync_on || g_coop_host || !g_coop_on || GetTickCount64() - g_rsmem_at > 1800000) return 0;
    if (st && readable((uintptr_t)st + 0x20, 8)) { uintptr_t *code = (uintptr_t *)((uintptr_t)st + 0x20); if (*code) *code += 1; }
    logf_("restoration memory: our museum's own end NOT run (a guest's restoration memory ends with the host's: its move brings us back)");
    return 1;
}
#define LATE_DETOUR(i) static void late_det_##i(void *c, void *st, void *r) { late_note(i, c, st); if (g_rsmem_at && late_block(i, st)) return; g_late_orig[i](c, st, r); }
// MuseumUtilityActor::IsPlayerPlayable (thunk 0x140B09BD0): GetPlayerController(ctx, 0) -> its +0x388 -> a component interface
// check. Both museums (host and guest) sat ready but never started a scene; log each answer change and once every 10 s.
#define ADDR_EXEC_PLAYER_PLAYABLE 0x140B09BD0ULL
static exec_fn g_orig_playable;
static volatile LONG g_last_playable = -1;
static volatile ULONGLONG g_last_playable_log;
static volatile LONG g_playable_held_log;
static void detour_playable(void *c, void *st, void *r) {
    g_orig_playable(c, st, r);
    // (12-09) restoration memory gate (see memgate_arm): the memory asking = its script runs here; "not yet" while the gate lasts
    if (g_memgate_at && g_arr_cur == 1 && g_arr_kind == 2 && g_arr_state && r) {
        uint8_t yes = *(uint8_t *)r;
        if (!g_memgate_asked) {
            g_memgate_asked = 1;
            logf_("restoration memory: the memory runs here (its first 'may we start?': %s)", yes ? "yes, held at not yet" : "not yet");
        }
        if (yes) { g_memgate_yes = 1; *(uint8_t *)r = 0; }
        return;
    }
    // (12-01, owner: "the start of the memory is still a bit off sync") the memory level script plays its intro sequence (Memory_e06800_001,
    // with the camera move) on the first tick this answers yes: the guest's at 23:59:24.600, 1.3 s before the go, behind his loading
    // screen; the host's 0.2 s before. While the arrival gate holds the memory start for the go, the script is told "not yet"; it asks
    // every tick, so its intro starts with the go on both PCs. (Only the script's call comes through here; the game's own code is not.)
    if (g_arr_on && g_arr_state && g_arr_kind == 2 && (!g_arr_go_due || GetTickCount64() < g_arr_go_due) && r && *(uint8_t *)r) {
        *(uint8_t *)r = 0;
        if (InterlockedIncrement(&g_playable_held_log) == 1) logf_("museum: IsPlayerPlayable held at 0 until the go (the memory's intro starts with it)");
        return;
    }
    g_playable_held_log = 0;
    int v = r ? *(uint8_t *)r : -1;
    // session 10: on the host this stayed 0 for the whole memory while the guest was connected (his answered 1 at once); with
    // keep_outro the host's museum is told the player is playable so it starts its scenes and lifts the loading screen
    // (the override that answered 1 here was removed: the solo baseline showed 0 is normal until the appear finishes, and forcing 1
    //  early made the museum stop polling before the host's character was ready)
    ULONGLONG now = GetTickCount64();
    if (v != g_last_playable || now - g_last_playable_log > 10000) {
        g_last_playable = v; g_last_playable_log = now;
        logf_("museum: IsPlayerPlayable on 0x%llX -> %s", (unsigned long long)(uintptr_t)c, v == 100 ? "0, answered 1 (keep_outro)" : v ? "1" : "0");
    }
}
LATE_DETOUR(0)
LATE_DETOUR(1)
LATE_DETOUR(2)
LATE_DETOUR(3)
LATE_DETOUR(4)
LATE_DETOUR(5)
LATE_DETOUR(6)
LATE_DETOUR(7)
LATE_DETOUR(8)
LATE_DETOUR(9)
LATE_DETOUR(10)
LATE_DETOUR(11)
LATE_DETOUR(12)
LATE_DETOUR(13)
LATE_DETOUR(14)
LATE_DETOUR(15)
LATE_DETOUR(16)
LATE_DETOUR(17)
LATE_DETOUR(18)
LATE_DETOUR(19)
LATE_DETOUR(20)
LATE_DETOUR(21)
LATE_DETOUR(22)
// (12-01 00:14:51, Ridge memory e06800; owner: "skipping within the memory at the start causes it to go straight to the end") the trace:
// TriggerBox5's overlap came from BP_ScenarioStarter_Sphere_Memory (the talk sphere of the memory's Nicola) on both PCs, as the level
// script hid that Nicola for its intro; the script does not check who overlapped, so it armed the leaving flow (FlowDiagramForSuc) before
// the memory's own event (e06900, Mia sees Nicola) had played, and the first skip ran the leaving flow. In the 10-30 runs and round 2 it
// was armed by the player's character after the event (OnEventFinished -> 0.7 s). memory_arm_guard=1: an arming from a level trigger
// whose other actor is not a player character, while the museum still holds a flow (its event), is put back; the requested flow is set
// when the museum's event finishes. The museum's next flow is +0x408 (SkipCurrentMuseum's decide 0x146DD30B0 runs it).
static int g_arm_guard = -1;
static volatile uintptr_t g_arm_museum, g_arm_deferred;
static int arm_guard_on(void) {
    if (g_arm_guard < 0) { char ini[8192]; g_arm_guard = read_small_file("CoopNative.ini", ini, sizeof ini) && strstr(ini, "memory_arm_guard=1") ? 1 : 0; }
    return g_arm_guard;
}
// the caller's caller is a BndEvt__TriggerBox... overlap event whose other actor (second local) is not a BP_Player_C: 1, its name in out
static int arm_from_non_player(void *st, char *out, size_t n) {
    uintptr_t f = (uintptr_t)st;
    if (!f || !readable(f + 0x70, 8)) return 0;
    uintptr_t prev = *(uintptr_t *)(f + 0x70);
    if (!prev || !readable(prev, 0x30)) return 0;
    uintptr_t node = *(uintptr_t *)(prev + 0x10), loc = *(uintptr_t *)(prev + 0x28);
    char fn[128] = "";
    if (!ac_is_obj(node)) return 0;
    ac_name(node, fn, sizeof fn);
    if (strncmp(fn, "BndEvt__TriggerBox", 18) != 0 || !loc || !readable(loc, 16)) return 0;
    uintptr_t other = *(uintptr_t *)(loc + 8);
    snprintf(out, n, "?");
    if (other && ac_is_obj(other)) ac_name(other, out, n);
    return strncmp(out, "BP_Player_C", 11) != 0;
}
static void late_det_23(void *c, void *st, void *r) {
    late_note(23, c, st);
    g_late_orig[23](c, st, r);
    uintptr_t m = g_arm_museum, d = g_arm_deferred;
    if (d && m && (uintptr_t)c == m && readable(m + 0x408, 8)) {
        g_arm_deferred = 0;
        *(uintptr_t *)(m + 0x408) = d;
        char cn[128] = "?"; if (ac_is_obj(d)) ac_name(d, cn, sizeof cn);
        logf_("memory arm guard: the museum's event finished -> its leaving flow %s is set now", cn);
        // (12-01 20:20 round, owner: "i cant skip after the first skip anymore. i have to literally move to the actual end") the arming
        // step also shows the skip prompt (SetEventSkipIndicator 0x146E30AE0: the UI is told the museum's accept-skip state, +0x3D0);
        // that call came with the early arming, and the end of the event hid the prompt again, so the skip button had nothing to act on.
        // The prompt is shown again here, after the event, as the game does when the player arms it himself.
        if (readable(m + 0x3D0, 1)) {
            ((void (*)(void *))0x146E30AE0ULL)((void *)m);
            logf_("memory arm guard: skip prompt shown again (accept skip %u)", (unsigned)*(volatile uint8_t *)(m + 0x3D0));
        }
    }
}
static void late_det_26(void *c, void *st, void *r) {
    late_note(26, c, st);
    uintptr_t m = (uintptr_t)c;
    uintptr_t before = (m && readable(m + 0x408, 8)) ? *(uintptr_t *)(m + 0x408) : 0;
    char other[128] = "";
    int spurious = arm_guard_on() && arm_from_non_player(st, other, sizeof other);
    g_late_orig[26](c, st, r);
    if (!spurious || !before || !readable(m + 0x408, 8)) return;
    uintptr_t after = *(uintptr_t *)(m + 0x408);
    if (!after || after == before) return;
    *(uintptr_t *)(m + 0x408) = before;
    g_arm_museum = m; g_arm_deferred = after;
    char bn[128] = "?", an[128] = "?";
    if (ac_is_obj(before)) ac_name(before, bn, sizeof bn);
    if (ac_is_obj(after)) ac_name(after, an, sizeof an);
    logf_("memory arm guard: armed by %s (not a player) while the museum's event %s is pending -> the event stays the next skip; %s follows when it finishes",
          other, bn, an);
}
LATE_DETOUR(24)
LATE_DETOUR(25)
LATE_DETOUR(27)
LATE_DETOUR(28)
LATE_DETOUR(29)
LATE_DETOUR(30)
LATE_DETOUR(31)
LATE_DETOUR(32)
LATE_DETOUR(33)
LATE_DETOUR(34)
LATE_DETOUR(35)
LATE_DETOUR(36)
LATE_DETOUR(37)
LATE_DETOUR(38)
LATE_DETOUR(39)
LATE_DETOUR(40)
LATE_DETOUR(41)
static void *g_late_det[LATE_N] = {(void *)late_det_0, (void *)late_det_1, (void *)late_det_2, (void *)late_det_3, (void *)late_det_4, (void *)late_det_5, (void *)late_det_6, (void *)late_det_7, (void *)late_det_8, (void *)late_det_9, (void *)late_det_10, (void *)late_det_11, (void *)late_det_12, (void *)late_det_13, (void *)late_det_14, (void *)late_det_15, (void *)late_det_16, (void *)late_det_17, (void *)late_det_18, (void *)late_det_19, (void *)late_det_20, (void *)late_det_21, (void *)late_det_22, (void *)late_det_23, (void *)late_det_24, (void *)late_det_25, (void *)late_det_26, (void *)late_det_27, (void *)late_det_28, (void *)late_det_29, (void *)late_det_30, (void *)late_det_31, (void *)late_det_32, (void *)late_det_33, (void *)late_det_34, (void *)late_det_35, (void *)late_det_36, (void *)late_det_37, (void *)late_det_38, (void *)late_det_39, (void *)late_det_40, (void *)late_det_41};

// Fade trace (session 10): the memory start covers the host with UIHelper RequestLoadingFade(actor, actor, 106) and in co-op it
// never lifts. These are the native implementations behind UIHelper's fade functions: (context, caller, usage, flag, ...). The
// original runs first (its float arguments are on the stack, nothing is clobbered), then the call is logged with its return
// address, so a solo memory shows who lifts the loading fade. Always on, at most 300 lines per function.
#define FADE_N 5
static const char *g_fade_name[FADE_N] = {"RequestLoadingFade", "RequestUnfade", "RequestSolidFade", "RequestTeleportFade", "SetSolidFadeAsLoadingScreen"};
static const uint64_t g_fade_addr[FADE_N] = {0x1409CBDB0ULL, 0x1409CC650ULL, 0x1409CC160ULL, 0x1409CC360ULL, 0x1409CEC80ULL};
static const char *g_fade_expect[FADE_N] = {"\xE9\x4B\xCC\x99\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xEB\x30\x9A\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x9B\x2E\x9A\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\x6B\x2F\x9A\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", "\xE9\xBB\x4F\xA5\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC"};
typedef uint64_t (*fade_fn)(void *a, void *b, void *c, void *d, void *e, void *f, void *g, void *h);
static fade_fn g_fade_orig[FADE_N];
static volatile LONG g_fade_count[FADE_N];
static void note_cover(int i, void *ctx, void *usage) {
    if (strcmp(g_fade_name[i], "RequestSolidFade") == 0 && ((uintptr_t)usage & 0xFF) == 104)
        g_cover_ctx[InterlockedIncrement(&g_cover_n) & 3] = (uintptr_t)ctx;
}
// (12-09, guest_memory=1) a guest's restoration: his list's RestoreItem runs on his PC (parts, vestige, his story flags), then its
// JumpToMemory: RequestLoadingFade(self, self, 0) and, at that fade's end (OnNotifyEndLoadingFade), the trip (SetPlaceToGoBack,
// LoadStreamLevel, RequestPlayerSpawn) - a guest's own trip ran only on his PC (11-25: stuck on its loading screen). CoopProbe sends
// "guestmem 1" right before RestoreItem; that component's loading screen is then not made, so its trip never starts; the host's
// game makes the trip with his memory and his screen follows the host's (restore_sync).
// (12-09 23:01 round: in every guest restoration since 22:00 his own trip ran next to the host's - the "guestmem 1" command reached
// the plugin 40-550 ms after his RestoreItem had already made this loading screen, then SetPlaceToGoBack etc. on his PC.) A guest's
// own trip is never wanted in co-op with guest_memory=1: blocked always, no command needed.
static int guestmem_block(void *ctx) {
    if (!g_guest_mem || g_coop_host || !coop_fresh() || !ctx || !readable((uintptr_t)ctx + 0x10, 8)) return 0;
    uintptr_t cls = *(uintptr_t *)((uintptr_t)ctx + 0x10);
    if (!((g_restore_class && cls == g_restore_class) || class_name_is(cls, g_restore_name))) return 0;
    g_guestmem_block_at = 0;
    logf_("guest memory: our restoration's own trip into its memory is not made (its loading screen held back); the host's game makes it");
    return 1;
}
// (12-09) a component CoopProbe made for the host's trip (StaticConstructObject has no owner keeping it): RootSet (1 << 30 of the
// object's FUObjectItem flags, as UObject::AddToRoot) while its latent trip runs, cleared afterwards
static int obj_root(uintptr_t o, int on) {
    if (!obj_alive(o)) return 0;
    int idx = *(int *)(o + 0xC);
    uintptr_t it = *(volatile uintptr_t *)0x14429EC50ULL + (uintptr_t)idx * 0x18;
    if (!readable(it + 8, 4)) return 0;
    if (on) InterlockedOr((volatile LONG *)(it + 8), 0x40000000); else InterlockedAnd((volatile LONG *)(it + 8), ~0x40000000);
    return 1;
}
static int fade_hold_take(void *ctx, void *caller, uintptr_t usage, uintptr_t flag) {
    if (!g_fade_hold) return 0;
    uint8_t u = (uint8_t)usage;   // 11-07 09:13: the teleport from Home Base lifts with usage 101, not 48
    LONG n = g_fade_held_n, i;
    for (i = 0; i < n && i < 8; i++) if (g_fade_held[i] == u) break;
    if (i == n && n < 8) { g_fade_held[n] = u; g_fade_held_flag[n] = (uint8_t)flag; g_fade_held_n = n + 1; }
    if (i < 8) { g_fade_held_ctx[i] = (uintptr_t)ctx; g_fade_held_caller[i] = (uintptr_t)caller; }
    g_fade_ctx = (uintptr_t)ctx;
    logf_("fade hold: unfade with usage %u kept back", u);
    return 1;
}
#define FADE_DETOUR(i) static uint64_t fade_det_##i(void *a, void *b, void *c, void *d, void *e, void *f, void *g, void *h) { \
    uintptr_t ret = (uintptr_t)__builtin_return_address(0); \
    if (i == 1 && fade_hold_take(a, b, (uintptr_t)c, (uintptr_t)d)) return 0; \
    if (i == 0 && g_guest_mem && guestmem_block(a)) return 0; \
    if (i == 1) mem_lift_note(); \
    note_cover(i, a, c); \
    uint64_t r = g_fade_orig[i](a, b, c, d, e, f, g, h); \
    if (InterlockedIncrement(&g_fade_count[i]) <= 300) \
        logf_("FADE %s(ctx 0x%llX, caller 0x%llX, usage %u, flag %u) from 0x%llX", g_fade_name[i], (unsigned long long)(uintptr_t)a, \
              (unsigned long long)(uintptr_t)b, (unsigned)((uintptr_t)c & 0xFF), (unsigned)((uintptr_t)d & 0xFF), (unsigned long long)ret); \
    return r; }
FADE_DETOUR(0)
FADE_DETOUR(1)
FADE_DETOUR(2)
FADE_DETOUR(3)
FADE_DETOUR(4)
static void *g_fade_det[FADE_N] = {(void *)fade_det_0, (void *)fade_det_1, (void *)fade_det_2, (void *)fade_det_3, (void *)fade_det_4};

static char g_cl_result[300];
static void cl_start_zip(void);
static void cl_snapshot(void);
// Exit log package (2026-11-03, owner: no second start to get the zip). At every start CoopNative writes CoopLogs\\collect.ps1
// and starts it hidden with this process id; it waits until the game has ended (quit or crash), then zips CoopNative.log,
// UE4SS.log, the game's CodeVein.log, CoopProgress's journal and a crash report of this run into
// CoopLogs\\CoopLogs-<date>-<time>.zip (newest 5 kept) and, with log_share=<folder> in CoopNative.ini (a LAN share on the host's
// PC), copies the zip there. Nothing goes to the internet.
static const char *g_exit_ps =
    "param([int]$GamePid, [string]$Plugins, [string]$Share, [string]$Log = 'CoopNative.log')\n"
    "Start-Transcript -Path (Join-Path $env:TEMP 'codevein-coop-logs.log') -Force | Out-Null\n"
    "$start = Get-Date\n"
    "try { Wait-Process -Id $GamePid -ErrorAction Stop } catch {}\n"
    "Start-Sleep -Seconds 1\n"
    "$root = Join-Path $Plugins 'CoopLogs'\n"
    "$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'\n"
    "$tmp = Join-Path $root ('exit-' + $stamp)\n"
    "New-Item -ItemType Directory -Force -Path $tmp | Out-Null\n"
    "# (2027-01-02) both logs at once: 8 s later a quick restart had already overwritten them, and the package held the next session\n"
    "Copy-Item (Join-Path $Plugins $Log) (Join-Path $tmp 'CoopNative.log') -ErrorAction SilentlyContinue\n"
    "Copy-Item (Join-Path (Split-Path $Plugins -Parent) 'ue4ss\\UE4SS.log') $tmp -ErrorAction SilentlyContinue\n"
    "Start-Sleep -Seconds 7\n"
    "$saved = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'CodeVein\\Saved'\n"
    "Copy-Item (Join-Path $saved 'Logs\\CodeVein.log') $tmp -ErrorAction SilentlyContinue\n"
    "$crash = Get-ChildItem (Join-Path $saved 'Crashes') -Directory -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -gt $start } | Sort-Object LastWriteTime -Descending | Select-Object -First 1\n"
    "if ($crash) { Copy-Item $crash.FullName (Join-Path $tmp 'crash') -Recurse -ErrorAction SilentlyContinue }\n"
    "$journal = Join-Path (Split-Path $Plugins -Parent) 'ue4ss\\Mods\\CoopProgress\\journal.txt'\n"
    "Copy-Item $journal $tmp -ErrorAction SilentlyContinue\n"
    "$zip = Join-Path $root ('CoopLogs-' + $stamp + '.zip')\n"
    "Compress-Archive -Path (Join-Path $tmp '*') -DestinationPath $zip -Force\n"
    "Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue\n"
    "Get-ChildItem (Join-Path $root 'CoopLogs-*.zip') | Sort-Object Name -Descending | Select-Object -Skip 5 | Remove-Item -Force -ErrorAction SilentlyContinue\n"
    "if ($Share -and (Test-Path $zip)) { Copy-Item $zip $Share -ErrorAction SilentlyContinue }\n"
    "# auto update (2026-11-03): a newer guest kit on the host's share (kits\\latest.txt) is unpacked into this game folder now that the game is closed\n"
    "if ($Share) {\n"
    "  try {\n"
    "    $kits = Join-Path $Share 'kits'\n"
    "    $latest = (Get-Content (Join-Path $kits 'latest.txt') -ErrorAction Stop | Select-Object -First 1).Trim()\n"
    "    $cur = ''\n"
    "    $vf = Join-Path $Plugins 'CoopKitVersion.txt'\n"
    "    if (Test-Path $vf) { $cur = (Get-Content $vf | Select-Object -First 1).Trim() }\n"
    "    if ($latest -and $latest -ne $cur -and (Test-Path (Join-Path $kits $latest))) {\n"
    "      Expand-Archive -Path (Join-Path $kits $latest) -DestinationPath (Split-Path $Plugins -Parent) -Force\n"
    "      Write-Output ('auto update: ' + $cur + ' -> ' + $latest)\n"
    "    } else { Write-Output ('auto update: up to date (' + $cur + ')') }\n"
    "  } catch { Write-Output ('auto update failed: ' + $_) }\n"
    "}\n"
    "Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue\n";
static void start_exit_package(void) {
    char root[MAX_PATH], ps1[MAX_PATH], share[600] = "", sysdir[MAX_PATH] = "C:\\Windows\\System32", cmd[2048], plugins[MAX_PATH];
    static char ini[32768];
    snprintf(root, sizeof root, "%sCoopLogs", g_dir); CreateDirectoryA(root, NULL);
    // (12-10, owner: "get rid of the collect script from the cooplogs folder. people will misunderstand") the script and its own log
    // live in Windows' temp folder and the script deletes itself when done; CoopLogs holds only the log zips. Old copies are removed.
    { char old[MAX_PATH + 32]; snprintf(old, sizeof old, "%s\\collect.ps1", root); DeleteFileA(old);
      snprintf(old, sizeof old, "%s\\collect.log", root); DeleteFileA(old); }
    { char tmpd[MAX_PATH] = ""; DWORD tl = GetTempPathA(sizeof tmpd, tmpd);
      if (!tl || tl >= sizeof tmpd) snprintf(tmpd, sizeof tmpd, "%s\\", root);
      snprintf(ps1, sizeof ps1, "%scodevein-coop-logs-%lu.ps1", tmpd, (unsigned long)GetCurrentProcessId()); }
    FILE *f = _fsopen(ps1, "w", _SH_DENYNO);
    if (!f) { logf_("log package: could not write collect.ps1"); return; }
    fputs(g_exit_ps, f); fclose(f);
    if (read_small_file("CoopNative.ini", ini, sizeof ini)) {
        const char *q = strstr(ini, "log_share=");
        if (q) {
            q += 10;
            size_t k = 0;
            while (q[k] && q[k] != '\r' && q[k] != '\n' && k < sizeof share - 1) { share[k] = q[k]; k++; }
            share[k] = 0;
        }
    }
    snprintf(plugins, sizeof plugins, "%s", g_dir);
    size_t pl = strlen(plugins);
    if (pl && plugins[pl - 1] == '\\') plugins[pl - 1] = 0;
    GetSystemDirectoryA(sysdir, sizeof sysdir);
    snprintf(cmd, sizeof cmd, "\"%s\\WindowsPowerShell\\v1.0\\powershell.exe\" -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File \"%s\" -GamePid %lu -Plugins \"%s\" -Share \"%s\" -Log \"%s\"",
             sysdir, ps1, GetCurrentProcessId(), plugins, share, g_log_name);
    STARTUPINFOA si; PROCESS_INFORMATION pi;
    memset(&si, 0, sizeof si); si.cb = sizeof si; si.dwFlags = STARTF_USESHOWWINDOW; si.wShowWindow = SW_HIDE;
    if (CreateProcessA(NULL, cmd, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi)) {
        CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
        logf_("log package: waiting for the game to end (zip to CoopLogs%s%s)", share[0] ? ", copy to " : "", share[0] ? share : "");
    } else logf_("log package: could not start the watcher (%lu)", GetLastError());
}
// Live log mirror (11-13, live_logs=1 in the guest kit): every 5 s the new part of ue4ss\UE4SS.log and CoopNative.log is appended to
// <log_share>\live\guest-UE4SS.log / guest-CoopNative.log, on this thread only, so a stuck share can never stall the game. The first copy
// of a run (or a log that got shorter) starts the remote file over; at most 512 KB per round.
// Assert watch (11-13, assert_watch=1, log only). The recurring "0 <= BitArrayIndex && BitArrayIndex < NumBitArrayIndex" (Actor.cpp:88) is
// an actor's component index table running out of room: ComponentIndexTable[TraitIndex] holds 0 (none), 1..0xC0 (one component) or
// 0xC1+ (one of at most 63 bit arrays of 192 bits), so an actor may have at most 63 component traits shared by two or more components.
// Both guest crashes on 11-13 (kit 216 at St05, kit 217 at St06) had the same stack: site 0x14DF772C7 <- 0x14DF412A2 <- 0x14DF7D563, while the
// new field's GameBP level streamed in. FDebug::LogAssertFailedMessage (stub 0x140C48CF0) is hooked through a stub that keeps the caller's
// callee-saved registers (the table is in RSI at that site), and the objects around it are named before the game goes down as before.
uint64_t g_ac_regs[10];   // rbx rsi rdi rbp r12 r13 r14 r15, rsp at entry, return address
void *g_orig_logassert;
void coop_assert_stub(void);
void detour_logassert(uintptr_t a1, uintptr_t a2, uintptr_t a3, uintptr_t a4, uintptr_t a5, uintptr_t a6, uintptr_t a7, uintptr_t a8);
__asm__(
    ".text\n"
    ".globl coop_assert_stub\n"
    "coop_assert_stub:\n"
    "    movq %rbx, g_ac_regs+0(%rip)\n"
    "    movq %rsi, g_ac_regs+8(%rip)\n"
    "    movq %rdi, g_ac_regs+16(%rip)\n"
    "    movq %rbp, g_ac_regs+24(%rip)\n"
    "    movq %r12, g_ac_regs+32(%rip)\n"
    "    movq %r13, g_ac_regs+40(%rip)\n"
    "    movq %r14, g_ac_regs+48(%rip)\n"
    "    movq %r15, g_ac_regs+56(%rip)\n"
    "    movq %rsp, g_ac_regs+64(%rip)\n"
    "    movq (%rsp), %rax\n"
    "    movq %rax, g_ac_regs+72(%rip)\n"
    "    jmp detour_logassert\n");
void *g_orig_logf;
void coop_logf_stub(void);
void logf_dropped(uintptr_t actor, uintptr_t func);
__asm__(
    ".text\n"
    ".globl coop_logf_stub\n"
    "coop_logf_stub:\n"
    "    movabsq $0x143A2E550, %rax\n"
    "    cmpq %rax, 0x28(%rsp)\n"
    "    jne 1f\n"
    "    pushq %rcx\n"
    "    pushq %rdx\n"
    "    pushq %r8\n"
    "    pushq %r9\n"
    "    subq $0x28, %rsp\n"
    "    movq 0x78(%rsp), %rcx\n"
    "    movq 0x80(%rsp), %rdx\n"
    "    call logf_dropped\n"
    "    addq $0x28, %rsp\n"
    "    popq %r9\n"
    "    popq %r8\n"
    "    popq %rdx\n"
    "    popq %rcx\n"
    "1:\n"
    "    jmpq *g_orig_logf(%rip)\n");
static void wide_copy(uintptr_t w, char *out, size_t n) {
    size_t k = 0;
    out[0] = '?'; out[1] = 0;
    if (!w || !readable(w, 2)) return;
    for (; k + 1 < n && readable(w + k * 2, 2); k++) {
        uint16_t c = ((const uint16_t *)w)[k];
        if (!c) break;
        out[k] = (char)(c < 128 && c > 32 ? c : '_');
    }
    out[k] = 0;
}
void logf_dropped(uintptr_t actor, uintptr_t func) {
    char a[160], f[96];
    wide_copy(actor, a, sizeof a);
    wide_copy(func, f, sizeof f);
    char p[MAX_PATH + 32];
    snprintf(p, sizeof p, "%sCoopNative.droppedrpc", g_dir);
    FILE *fp = fopen(p, "a");
    if (fp) { fprintf(fp, "%s %s\n", a, f); fclose(fp); }
    static int n;
    if (++n <= 200) logf_("dropped RPC: %s on %s (no owning connection)", f, a);
}
typedef void (*ac_fname_tostring_t)(const void *fname, void *out);
struct ac_fstr { uint16_t *data; int32_t num; int32_t max; };
static int ac_in_image(uintptr_t a) { return a >= 0x140000000ULL && a < 0x170000000ULL; }
static int ac_is_obj(uintptr_t p) {
    if (!p || (p & 7) || !readable(p, 0x30)) return 0;
    uintptr_t vt = *(uintptr_t *)p, cls = *(uintptr_t *)(p + 0x10);
    if (!ac_in_image(vt) || !readable(vt, 8) || !ac_in_image(*(uintptr_t *)vt)) return 0;
    int idx = *(int32_t *)(p + 0xC), ni = *(int32_t *)(p + 0x18);
    if (idx < 0 || idx > 4000000 || ni < 0 || ni > 4000000) return 0;
    if (!cls || (cls & 7) || !readable(cls, 0x30) || !ac_in_image(*(uintptr_t *)cls)) return 0;
    int cni = *(int32_t *)(cls + 0x18);
    return cni >= 0 && cni <= 4000000;
}
static void ac_name(uintptr_t p, char *out, size_t n) {
    struct ac_fstr s = { 0, 0, 0 };
    out[0] = '?'; out[1] = 0;
    ((ac_fname_tostring_t)0x140CC92D0ULL)((const void *)(p + 0x18), &s);
    if (s.data && s.num > 0 && readable((uintptr_t)s.data, (size_t)s.num * 2)) {
        size_t k = 0;
        for (; k + 1 < n && k < (size_t)s.num && s.data[k]; k++) out[k] = (char)(s.data[k] < 128 ? s.data[k] : '?');
        out[k] = 0;
    }
}

// ---- Memory zones: the host decides (12-01, memory_zone_host=1; owner: "the host should decide. same applies to boss fights") ----
// A memory's level script reacts to its trigger zones (273 overlap events in the 49 memories; only one of them looks at who walked in,
// and it only checks for a player) on the assumption that only the player moves in a memory. In co-op more moves there: the guest's
// character, our helpers, and on the Ridge the memory's own talk sphere, which armed the memory's exit at the start (the first skip then
// left the whole memory). Now a zone event runs only when the host's character set it off, on every PC (on the guest's PC his copy of the
// level script then follows the host's character, keeping both levels in step with the game's own logic). Everything else is dropped
// before the script sees it, so the game's own step (arming the exit, the skip prompt, the NPC swap, the end) runs complete and at the
// moment it was made for.
// How: each overlap event is a script UFunction whose native pointer (Func) is UObject::ProcessInternal; its Func is pointed at mz_exec,
// which reads the event's parameters (FFrame Locals +0x28: OverlappedActor, OtherActor) and calls ProcessInternal only for the host's
// character. The host's character: a BP_Player_C that on the host (Role 3 at +0x118) is not a remote player's (RemoteRole at +0x8F is
// not 2), and on a guest's PC is not his own (Role 1, simulated). Respawns need nothing: the roles come with every new character.
#define MZ_PROCESS_INTERNAL 0x149F365F0ULL
// (12-09) a script function's Func holds the original address of ProcessInternal, a 5-byte jmp stub (E9 -> 0x149F365F0); the gate
// looked for the body only and so never attached in any run (Func at +0xB0 = 0x140E9EAF0 in the 12-09 17:17 dump)
#define MZ_PROCESS_INTERNAL_STUB 0x140E9EAF0ULL
#define MZ_IS_PI(v) ((v) == MZ_PROCESS_INTERNAL || (v) == MZ_PROCESS_INTERNAL_STUB)
static volatile LONG g_mz_lines;
static size_t g_mz_func_off;
static int g_mz_on;
static void mz_name(uintptr_t p, char *out, size_t n) {
    // as ac_name, but the engine's string is freed (FMemory::Free 0x140BDF9B0): the scan names thousands of objects
    struct ac_fstr s = { 0, 0, 0 };
    out[0] = '?'; out[1] = 0;
    ((ac_fname_tostring_t)0x140CC92D0ULL)((const void *)(p + 0x18), &s);
    if (s.data && s.num > 0 && readable((uintptr_t)s.data, (size_t)s.num * 2)) {
        size_t k = 0;
        for (; k + 1 < n && k < (size_t)s.num && s.data[k]; k++) out[k] = (char)(s.data[k] < 128 ? s.data[k] : '?');
        out[k] = 0;
    }
    if (s.data) ((void (*)(void *))0x140BDF9B0ULL)(s.data);
}
// (12-09 round) the guest follows the host's skip on HIS copy of what the host's prompt skipped: on his PC the in-memory cutscene
// registered no listener with his prompt (RequestSkipEvent -> 0 on 12-05), and the memory skip he got instead (SkipCurrentMuseum)
// ended his whole memory early. CoopProbe names his object of the host listener's class ("skipnotify <address>"); here (game
// thread) it gets what the prompt gives its listener: the interface check of the prompt (0x140D60BA0 with the interface class from
// 0x140B56620) and ISkipEventNotifyIF::Execute_OnNotifySkipEvent 0x140B55B80
static void run_skipnotify(void) {
    uintptr_t o = g_skipnotify_obj;
    char cn[96] = "?", on[96] = "?";
    if (!obj_alive(o) || !readable(o + 0x10, 8)) { logf_("skipnotify: object 0x%llX is gone, nothing told", (unsigned long long)o); return; }
    uintptr_t cls = *(uintptr_t *)(o + 0x10);
    mz_name(o, on, sizeof on); mz_name(cls, cn, sizeof cn);
    void *ifc = ((void *(*)(void))0x140B56620ULL)();
    char impl = ((char (*)(void *, void *))0x140D60BA0ULL)((void *)cls, ifc);
    if (!impl) { logf_("skipnotify: %s (%s) does not take skips (no skip interface), nothing told", on, cn); return; }
    ((void (*)(void *))0x140B55B80ULL)((void *)o);
    logf_("skipnotify: %s (%s) told to skip, as the host's skip prompt told its own", on, cn);
}
// (12-09 17:57:59 and 17:47:27, the guest crashed both times) when the host came back from its restoration memory, the 11 Home Base
// levels streamed in again on his PC and the engine stopped at check(WorldSettings) (Level.cpp:442) in ULevel::SortActorList
// 0x14EEEDE70 (this = the level: +0xA0/+0xA8 Actors, +0x310 WorldSettings), called while a streamed level is added to the world.
// ws_repair=1 (both): every SortActorList is logged (level, its world, WorldSettings, first actor; 300 lines at most); a level
// without WorldSettings whose actor list still holds a live WorldSettings actor gets it back (as the level had it when loaded).
#define ADDR_SORT_ACTOR_LIST 0x14EEEDE70ULL
typedef void (*sortal_fn)(void *level);
static sortal_fn g_orig_sortal;
static void detour_sortal(void *lv) {
    uintptr_t l = (uintptr_t)lv;
    static volatile LONG n;
    if (l && readable(l + 0x310, 8) && readable(l + 0xA0, 0x10) && readable(l + 0x20, 8)) {
        uintptr_t ws = *(uintptr_t *)(l + 0x310), arr = *(uintptr_t *)(l + 0xA0), outer = *(uintptr_t *)(l + 0x20);
        int num = *(int *)(l + 0xA8);
        char wn[128] = "?", a0[96] = "-", a0c[96] = "-";
        if (ac_is_obj(outer)) mz_name(outer, wn, sizeof wn);
        uintptr_t first = (num > 0 && arr && readable(arr, 8)) ? *(uintptr_t *)arr : 0;
        if (first && obj_alive(first)) { mz_name(first, a0, sizeof a0); mz_name(*(uintptr_t *)(first + 0x10), a0c, sizeof a0c); }
        else if (first) snprintf(a0, sizeof a0, "0x%llX (gone)", (unsigned long long)first);
        LONG k = InterlockedIncrement(&n);
        {
            if (!ws || k <= 300) logf_("level add: SortActorList on %s: %d actors, WorldSettings 0x%llX%s, first actor %s (%s)", wn, num,
                                       (unsigned long long)ws, ws ? (obj_alive(ws) ? "" : " (GONE)") : " (NONE: the engine stops here)", a0, a0c);
        }
        if (!ws && arr && num > 0) {
            uintptr_t found = 0;
            char cn[96];
            for (int i = 0; i < num && i < 200000; i++) {
                if (!readable(arr + (uintptr_t)i * 8, 8)) break;
                uintptr_t a = *(uintptr_t *)(arr + (uintptr_t)i * 8);
                if (!obj_alive(a)) continue;
                mz_name(*(uintptr_t *)(a + 0x10), cn, sizeof cn);
                if (strstr(cn, "WorldSettings")) { found = a; logf_("level add: %s: a live %s at actor index %d", wn, cn, i); break; }
            }
            if (found) { *(uintptr_t *)(l + 0x310) = found; logf_("level add: %s: WorldSettings set back to it -> the level is added as usual", wn); }
            else logf_("level add: %s: no live WorldSettings actor in its list -> nothing to set back", wn);
        }
    }
    g_orig_sortal(lv);
}
static int mz_host_char(uintptr_t o, void *wctx) {
    if (!ac_is_obj(o) || !readable(o + 0x118, 1) || !readable(o + 0x8F, 1)) return 0;
    char cn[64]; mz_name(*(uintptr_t *)(o + 0x10), cn, sizeof cn);
    if (strcmp(cn, "BP_Player_C") != 0) return 0;
    uint8_t role = *(uint8_t *)(o + 0x118), remote = *(uint8_t *)(o + 0x8F);
    // (12-10, party framework) on a guest's PC the host's character and another guest's are both simulated proxies (role 1): only
    // the host's counts. The game's own lookup at this very moment (CharacterHelper:GetHostActor through our guard, which answers
    // "none" for a replaced character - memory starts re-create it), else CoopProbe's last report ("hostchar"), else any role 1
    // Only with two or more guests (CoopProbe sends a "hostchar" then, "0" with one guest): two players keep the old rule exactly.
    if (role == 1 && g_host_char) {
        uintptr_t h = wctx ? ((uintptr_t (*)(void *))ADDR_GET_HOST_ACTOR)(wctx) : 0;
        if (h && ac_is_obj(h)) return o == h;
        if (!actor_gone(g_host_char)) return o == g_host_char;
        return 1;
    }
    return role == 3 ? remote != 2 : role == 1;
}
static void mz_exec(void *ctx, void *stack, void *result) {
    uintptr_t st = (uintptr_t)stack, loc = 0, other = 0, node = 0;
    if (st && readable(st + 0x28, 8)) { loc = *(uintptr_t *)(st + 0x28); node = *(uintptr_t *)(st + 0x10); }
    if (loc && readable(loc + 8, 8)) other = *(uintptr_t *)(loc + 8);
    int host = other ? mz_host_char(other, ctx) : 1;
    if (InterlockedIncrement(&g_mz_lines) <= 300) {
        char fn[160] = "?", on[96] = "?";
        if (ac_is_obj(node)) mz_name(node, fn, sizeof fn);
        if (other && ac_is_obj(other)) mz_name(other, on, sizeof on);
        logf_("memory zone: %s set off by %s -> %s", fn, on, host ? "runs (the host's character)" : "IGNORED (not the host's character)");
    }
    if (!host) return;
    ((exec_fn)MZ_PROCESS_INTERNAL)(ctx, stack, result);
}
// open addressing: object pointer -> 1 yes / 2 no (class is "Function"; outer is a memory level script class)
#define MZ_SLOTS 65536
// two tables: [0] class -> is it "Function", [1] outer -> is it a memory level script class (a class can be asked both ways)
static uintptr_t g_mz_key[2][MZ_SLOTS];
static uint8_t g_mz_val[2][MZ_SLOTS];
static int mz_memo(int tab, uintptr_t k, int set) {
    size_t h = (size_t)((k >> 4) * 0x9E3779B97F4A7C15ULL) & (MZ_SLOTS - 1);
    for (int i = 0; i < 64; i++, h = (h + 1) & (MZ_SLOTS - 1)) {
        if (g_mz_key[tab][h] == k) { if (set) g_mz_val[tab][h] = (uint8_t)set; return g_mz_val[tab][h]; }
        if (!g_mz_key[tab][h]) { if (set) { g_mz_key[tab][h] = k; g_mz_val[tab][h] = (uint8_t)set; } return set; }
    }
    return set;
}
// gate one zone event: 1 patched, 0 already, -1 not a script zone event
static int mz_patch(uintptr_t o, const char *nm) {
    if (!g_mz_func_off) {
        // the native pointer of a script function is ProcessInternal: its slot in this UFunction is Func
        for (size_t off = 0x80; off <= 0x180; off += 8)
            if (readable(o + off, 8) && MZ_IS_PI(*(uintptr_t *)(o + off))) { g_mz_func_off = off; break; }
        if (g_mz_func_off) logf_("memory zones: UFunction::Func found at +0x%zX (%s)", g_mz_func_off, nm);
        else {
            logf_("memory zones: no ProcessInternal pointer in %s -> left alone", nm);
            // (12-09: never found in any run, so the gate never attached) what the function holds there instead: its code pointers, once
            static volatile LONG dumped;
            if (!InterlockedExchange(&dumped, 1)) {
                char line[700] = ""; size_t at = 0;
                for (size_t off = 0x40; off <= 0x1F8 && at + 40 < sizeof line; off += 8) {
                    if (!readable(o + off, 8)) continue;
                    uintptr_t v = *(uintptr_t *)(o + off);
                    if (v >= 0x140000000ULL && v < 0x160000000ULL) at += (size_t)snprintf(line + at, sizeof line - at, " +0x%zX=0x%llX", off, (unsigned long long)v);
                }
                logf_("memory zones: code pointers in that function object:%s", at ? line : " none");
            }
            return -1;
        }
    }
    uintptr_t slot = o + g_mz_func_off;
    if (!readable(slot, 8)) return -1;
    uintptr_t cur = *(volatile uintptr_t *)slot;
    if (cur == (uintptr_t)mz_exec) return 0;
    if (!MZ_IS_PI(cur)) return -1;
    InterlockedExchange64((volatile LONG64 *)slot, (LONG64)(uintptr_t)mz_exec);
    return 1;
}
// (12-05) the list from CoopProbe (UE4SS ForEachFunction on the memory's level script class): plugins\CoopNative.mzfuncs
static void mz_take_list(void) {
    char b[8192];
    if (!read_small_file("CoopNative.mzfuncs", b, sizeof b)) return;
    char path[MAX_PATH + 40]; snprintf(path, sizeof path, "%sCoopNative.mzfuncs", g_dir); DeleteFileA(path);
    int n = 0, patched = 0, already = 0, odd = 0;
    char nm[192], first[192] = "";
    for (char *line = strtok(b, "\r\n"); line; line = strtok(NULL, "\r\n")) {
        uintptr_t o = (uintptr_t)strtoull(line, NULL, 16);
        if (!o) continue;
        n++;
        if (!ac_is_obj(o)) { odd++; continue; }
        mz_name(o, nm, sizeof nm);
        if (strncmp(nm, "BndEvt__", 8) != 0) { odd++; continue; }
        if (!first[0]) snprintf(first, sizeof first, "%s", nm);
        int r = mz_patch(o, nm);
        if (r > 0) patched++; else if (r == 0) already++; else odd++;
    }
    logf_("memory zones (list from CoopProbe): %d zone event(s), %d now answer to the host's character only, %d already, %d left alone (e.g. %s)",
          n, patched, already, odd, first[0] ? first : "-");
}
static int mz_scan(const char *why) {
    int num = *(volatile int *)0x14429EC5CULL;
    uintptr_t items = *(volatile uintptr_t *)0x14429EC50ULL;
    if (!items || num <= 0 || num > 4000000) return 0;
    memset(g_mz_key, 0, sizeof g_mz_key);
    int funcs = 0, patched = 0, already = 0, odd = 0, nfunc = 0, nmem = 0, seen = 0;
    char nm[192];
    for (int i = 0; i < num; i++) {
        uintptr_t it = items + (uintptr_t)i * 0x18;
        if (!readable(it, 8)) continue;
        uintptr_t o = *(volatile uintptr_t *)it;
        if (!o || !readable(o + 0x20, 8)) continue;
        uintptr_t cls = *(uintptr_t *)(o + 0x10), outer = *(uintptr_t *)(o + 0x20);
        if (!cls || !outer) continue;
        int c = mz_memo(0, cls, 0);
        if (!c) { if (!ac_is_obj(cls)) continue; mz_name(cls, nm, sizeof nm); c = mz_memo(0, cls, strcmp(nm, "Function") == 0 ? 1 : 2); }
        if (c != 1) continue;
        nfunc++;
        int m = mz_memo(1, outer, 0);
        if (!m) { if (!ac_is_obj(outer)) continue; mz_name(outer, nm, sizeof nm); m = mz_memo(1, outer, strncmp(nm, "Memory_e", 8) == 0 ? 1 : 2); }
        if (m != 1) continue;
        nmem++;
        mz_name(o, nm, sizeof nm);
        if (strncmp(nm, "BndEvt__", 8) != 0 || !strstr(nm, "ActorBeginOverlap")) continue;
        funcs++;
        int r = mz_patch(o, nm);
        if (r > 0) patched++; else if (r == 0) already++; else odd++;
    }
    seen = num;
    logf_("memory zones (%s, object search): %d objects, %d functions, %d in memory scripts, %d zone event(s): %d now gated, %d already, %d left alone",
          why, seen, nfunc, nmem, funcs, patched, already, odd);
    return patched;
}
static DWORD WINAPI mz_thread(LPVOID unused) {
    (void)unused;
    logf_("memory zones: on (memory_zone_host): zone events in memories run only for the host's character");
    ULONGLONG seen = 0;
    for (;;) {
        Sleep(500);
        mz_take_list();
        // (12-09) the full object search (three passes after each memory start) never found a zone event in any run and each pass
        // took 1-2 minutes reading names off the game thread: dropped; the list CoopProbe hands over (mz_take_list) is the way in
        (void)seen;
    }
    return 0;
}

// Boot trace (boot_trace=1; owner 2026-11-22: "put on a few hooks to see what exactly happens on boot up and when i press on
// "continue". then we can work on calling only the "continue" function from the getgo"). plugins\CoopNative.tracelist (made by the
// tools from local/mp-research/implmap.txt) names one native exec function per line: "<hex address> <Class:Function>". Each gets a
// generic hook (64 slots): its first 4 calls are logged with the object, the calling script function and its object (FFrame Node
// +0x10 / Object +0x18) and the first 16 bytes of the frame's locals (FFrame +0x28: the parameters when the call came through
// ProcessEvent, i.e. when the script function is the traced function itself); after that the call counts every 2 s. Prefix "trace:".
#define TRACE_SLOTS 64
static exec_fn g_tr_orig[TRACE_SLOTS];
static char g_tr_name[TRACE_SLOTS][80];
static volatile LONG g_tr_count[TRACE_SLOTS];
static LONG g_tr_last[TRACE_SLOTS];
static int g_tr_n;
static ULONGLONG g_tr_t0;
static void tr_log_call(int i, void *ctx, void *stack) {
    LONG c = InterlockedIncrement(&g_tr_count[i]);
    if (c > 4) return;
    char on[96] = "-", nn[96] = "-", sn[96] = "-", hex[48] = "-";
    uintptr_t o = (uintptr_t)ctx, st = (uintptr_t)stack;
    if (ac_is_obj(o)) ac_name(o, on, sizeof on);
    if (st && readable(st, 0x30)) {
        uintptr_t node = *(uintptr_t *)(st + 0x10), sobj = *(uintptr_t *)(st + 0x18), locals = *(uintptr_t *)(st + 0x28);
        if (ac_is_obj(node)) ac_name(node, nn, sizeof nn);
        if (ac_is_obj(sobj)) ac_name(sobj, sn, sizeof sn);
        if (locals && readable(locals, 16)) {
            int k = 0;
            for (int b = 0; b < 16; b++) k += snprintf(hex + k, sizeof hex - k, "%02X%s", *(uint8_t *)(locals + b), (b % 4 == 3 && b < 15) ? " " : "");
        }
    }
    logf_("trace: %s #%ld on %s (script %s in %s) locals %s (+%llu ms)", g_tr_name[i], c, on, nn, sn, hex,
          (unsigned long long)(GetTickCount64() - g_tr_t0));
}
#define TR_SLOT(N) static void tr_detour_##N(void *ctx, void *stack, void *result) { tr_log_call(N, ctx, stack); g_tr_orig[N](ctx, stack, result); }
TR_SLOT(0)
TR_SLOT(1)
TR_SLOT(2)
TR_SLOT(3)
TR_SLOT(4)
TR_SLOT(5)
TR_SLOT(6)
TR_SLOT(7)
TR_SLOT(8)
TR_SLOT(9)
TR_SLOT(10)
TR_SLOT(11)
TR_SLOT(12)
TR_SLOT(13)
TR_SLOT(14)
TR_SLOT(15)
TR_SLOT(16)
TR_SLOT(17)
TR_SLOT(18)
TR_SLOT(19)
TR_SLOT(20)
TR_SLOT(21)
TR_SLOT(22)
TR_SLOT(23)
TR_SLOT(24)
TR_SLOT(25)
TR_SLOT(26)
TR_SLOT(27)
TR_SLOT(28)
TR_SLOT(29)
TR_SLOT(30)
TR_SLOT(31)
TR_SLOT(32)
TR_SLOT(33)
TR_SLOT(34)
TR_SLOT(35)
TR_SLOT(36)
TR_SLOT(37)
TR_SLOT(38)
TR_SLOT(39)
TR_SLOT(40)
TR_SLOT(41)
TR_SLOT(42)
TR_SLOT(43)
TR_SLOT(44)
TR_SLOT(45)
TR_SLOT(46)
TR_SLOT(47)
TR_SLOT(48)
TR_SLOT(49)
TR_SLOT(50)
TR_SLOT(51)
TR_SLOT(52)
TR_SLOT(53)
TR_SLOT(54)
TR_SLOT(55)
TR_SLOT(56)
TR_SLOT(57)
TR_SLOT(58)
TR_SLOT(59)
TR_SLOT(60)
TR_SLOT(61)
TR_SLOT(62)
TR_SLOT(63)
static void *const g_tr_detours[TRACE_SLOTS] = { tr_detour_0, tr_detour_1, tr_detour_2, tr_detour_3, tr_detour_4, tr_detour_5, tr_detour_6, tr_detour_7, tr_detour_8, tr_detour_9, tr_detour_10, tr_detour_11, tr_detour_12, tr_detour_13, tr_detour_14, tr_detour_15, tr_detour_16, tr_detour_17, tr_detour_18, tr_detour_19, tr_detour_20, tr_detour_21, tr_detour_22, tr_detour_23, tr_detour_24, tr_detour_25, tr_detour_26, tr_detour_27, tr_detour_28, tr_detour_29, tr_detour_30, tr_detour_31, tr_detour_32, tr_detour_33, tr_detour_34, tr_detour_35, tr_detour_36, tr_detour_37, tr_detour_38, tr_detour_39, tr_detour_40, tr_detour_41, tr_detour_42, tr_detour_43, tr_detour_44, tr_detour_45, tr_detour_46, tr_detour_47, tr_detour_48, tr_detour_49, tr_detour_50, tr_detour_51, tr_detour_52, tr_detour_53, tr_detour_54, tr_detour_55, tr_detour_56, tr_detour_57, tr_detour_58, tr_detour_59, tr_detour_60, tr_detour_61, tr_detour_62, tr_detour_63 };
static void trace_install(void) {
    static char buf[8192];
    g_tr_t0 = GetTickCount64();
    if (!read_small_file("CoopNative.tracelist", buf, sizeof buf)) { logf_("trace: no CoopNative.tracelist"); return; }
    char *save = NULL;
    for (char *line = strtok_s(buf, "\r\n", &save); line && g_tr_n < TRACE_SLOTS; line = strtok_s(NULL, "\r\n", &save)) {
        unsigned long long a = 0;
        char nm[80] = "";
        if (sscanf(line, "%llx %79s", &a, nm) != 2 || !a) continue;
        int i = g_tr_n;
        snprintf(g_tr_name[i], sizeof g_tr_name[i], "%s", nm);
        MH_STATUS c = MH_CreateHook((void *)(uintptr_t)a, g_tr_detours[i], (void **)&g_tr_orig[i]);
        MH_STATUS e = c == MH_OK ? MH_EnableHook((void *)(uintptr_t)a) : c;
        if (e == MH_OK) g_tr_n++;
        else logf_("trace: %s at 0x%llX not hooked: %s", nm, a, MH_StatusToString(e));
    }
    logf_("trace: %d function(s) hooked from CoopNative.tracelist", g_tr_n);
}
static void trace_reset(void) {
    for (int i = 0; i < g_tr_n; i++) { InterlockedExchange(&g_tr_count[i], 0); g_tr_last[i] = 0; }
    logf_("trace: counters reset (%s)", g_tr_n ? "the next calls are logged" : "nothing traced");
}
static void trace_summary(void) {
    char line[1600] = "";
    int k = 0, any = 0;
    for (int i = 0; i < g_tr_n && k < (int)sizeof line - 120; i++) {
        LONG c = g_tr_count[i];
        if (c != g_tr_last[i]) {
            k += snprintf(line + k, sizeof line - k, "%s%s=%ld(+%ld)", any ? ", " : "", g_tr_name[i], c, c - g_tr_last[i]);
            g_tr_last[i] = c; any = 1;
        }
    }
    if (any) logf_("trace: calls (+%llu ms): %s", (unsigned long long)(GetTickCount64() - g_tr_t0), line);
}
static void ac_describe(const char *tag, uintptr_t p) {
    char nm[96], cl[96], o1[96] = "-", o2[96] = "-";
    ac_name(p, nm, sizeof nm);
    ac_name(*(uintptr_t *)(p + 0x10), cl, sizeof cl);
    uintptr_t ou = *(uintptr_t *)(p + 0x20);
    if (ac_is_obj(ou)) {
        ac_name(ou, o1, sizeof o1);
        uintptr_t ou2 = *(uintptr_t *)(ou + 0x20);
        if (ac_is_obj(ou2)) ac_name(ou2, o2, sizeof o2);
    }
    logf_("ASSERT ctx %s: 0x%llX %s (%s) in %s / %s", tag, (unsigned long long)p, nm, cl, o1, o2);
}
static void ac_copy(uintptr_t s, char *out, size_t n) {
    size_t k = 0;
    while (k + 1 < n && readable(s + k, 1) && ((const char *)s)[k]) { out[k] = ((const char *)s)[k]; k++; }
    out[k] = 0;
}
static void dump_actor_table(uintptr_t actor, uintptr_t tb, const char *tag) {
    char an[160], cn[160];
    ac_name(actor, an, sizeof an);
    uintptr_t oc = actor + 0x2B8;
    if (!readable(oc, 0x38)) return;
    uintptr_t data = *(uintptr_t *)oc;
    int num = *(int32_t *)(oc + 8), nfree = *(int32_t *)(oc + 0x34);
    uintptr_t bits = *(uintptr_t *)(oc + 0x20) ? *(uintptr_t *)(oc + 0x20) : oc + 0x10;
    if (num < 0 || num > 512 || !readable(data, (size_t)num * 16) || !readable(bits, (size_t)(num + 31) / 32 * 4)) {
        logf_("%s table: %s components unreadable (num %d)", tag, an, num);
        return;
    }
    logf_("%s table: %s: %d component slots, %d free", tag, an, num, nfree);
    char line[1600] = "";
    int n = 0;
    for (int i = 0; i < num; i++) {
        if (!((((uint32_t *)bits)[i / 32] >> (i % 32)) & 1)) continue;
        uintptr_t c = *(uintptr_t *)(data + (size_t)i * 16);
        char one[200];
        if (c && ac_is_obj(c)) {
            uintptr_t cls = readable(c + 0x10, 8) ? *(uintptr_t *)(c + 0x10) : 0;
            ac_name(c, an, sizeof an);
            if (cls && ac_is_obj(cls)) ac_name(cls, cn, sizeof cn); else snprintf(cn, sizeof cn, "?");
            snprintf(one, sizeof one, " %d:%s(%s)", i, an, cn);
        } else snprintf(one, sizeof one, " %d:0x%llX", i, (unsigned long long)c);
        if (strlen(line) + strlen(one) >= sizeof line - 1) { logf_("%s comps:%s", tag, line); line[0] = 0; }
        strcat_s(line, sizeof line, one);
        n++;
    }
    if (line[0]) logf_("%s comps:%s", tag, line);
    if (!tb || !readable(tb, 0x20)) return;
    int keys = *(int32_t *)(tb + 8), cnt = *(int32_t *)(tb + 0x18);
    uintptr_t map = *(uintptr_t *)tb, ba = *(uintptr_t *)(tb + 0x10);
    if (keys <= 0 || keys > 4096 || cnt < 0 || cnt > 97 || !readable(map, (size_t)keys) || !readable(ba, (size_t)(cnt ? cnt : 1) * 0x18)) return;
    int singles = 0;
    line[0] = 0;
    for (int k = 0; k < keys; k++) {
        uint8_t b = ((uint8_t *)map)[k];
        if (b == 0) continue;
        if (b <= 0xC0) { singles++; continue; }
        int s = b - 0xC1;
        if (s >= cnt) continue;
        char one[120], ids[100] = "";
        int m = 0;
        for (int j = 0; j < 192; j++) {
            if (((uint8_t *)ba)[s * 0x18 + j / 8] >> (j % 8) & 1) {
                if (m < 12) { char x[8]; snprintf(x, sizeof x, "%s%d", m ? "," : "", j); strcat_s(ids, sizeof ids, x); }
                m++;
            }
        }
        snprintf(one, sizeof one, " t%d=%d[%s%s]", k, m, ids, m > 12 ? ",.." : "");
        if (strlen(line) + strlen(one) >= sizeof line - 1) { logf_("%s sets:%s", tag, line); line[0] = 0; }
        strcat_s(line, sizeof line, one);
    }
    if (line[0]) logf_("%s sets:%s", tag, line);
    logf_("%s table: %d components listed, %d shared sets, %d traits with one component", tag, n, cnt, singles);
}
static void trait_scan(void) {
    char path[MAX_PATH + 32];
    snprintf(path, sizeof path, "%sCoopNative.traitscan", g_dir);
    static char all[32768];
    FILE *f = _fsopen(path, "rb", _SH_DENYNO);
    if (!f) return;
    size_t n = fread(all, 1, sizeof all - 1, f); all[n] = 0; fclose(f);
    DeleteFileA(path);
    int total = 0, with = 0, hist[8] = {0};
    struct { uintptr_t a; int cnt, comps; } top[6];
    memset(top, 0, sizeof top);
    char *ctx = NULL;
    for (char *line = strtok_s(all, "\r\n ", &ctx); line; line = strtok_s(NULL, "\r\n ", &ctx)) {
        unsigned long long a = 0;
        if (sscanf(line, "%llx", &a) != 1 || !a) continue;
        total++;
        if (!readable((uintptr_t)a + 0x2B0, 0x40)) continue;
        uintptr_t tb = *(uintptr_t *)((uintptr_t)a + 0x2B0);
        if (!tb || !readable(tb, 0x20)) continue;
        int keys = *(int32_t *)(tb + 8), cnt = *(int32_t *)(tb + 0x18);
        if (keys <= 0 || keys > 4096 || cnt < 0 || cnt > 64) continue;
        int comps = *(int32_t *)((uintptr_t)a + 0x2C0) - *(int32_t *)((uintptr_t)a + 0x2EC);
        {
            static uintptr_t done_cls[256];
            static int ndc;
            uintptr_t cls = *(uintptr_t *)((uintptr_t)a + 0x10);
            int seen = 0;
            for (int k = 0; k < ndc; k++) if (done_cls[k] == cls) seen = 1;
            if (!seen && ndc < 256) { done_cls[ndc++] = cls; dump_actor_table((uintptr_t)a, tb, "census"); }
        }
        with++;
        hist[cnt / 8 < 8 ? cnt / 8 : 7]++;
        for (int i = 0; i < 6; i++) {
            if (!top[i].a || cnt > top[i].cnt) {
                memmove(&top[i + 1], &top[i], (size_t)(5 - i) * sizeof top[0]);
                top[i].a = (uintptr_t)a; top[i].cnt = cnt; top[i].comps = comps;
                break;
            }
        }
    }
    logf_("traits: %d characters, %d with a component table; shared trait sets (limit 63): 0-7:%d 8-15:%d 16-23:%d 24-31:%d 32-39:%d 40-47:%d 48-55:%d 56+:%d",
          total, with, hist[0], hist[1], hist[2], hist[3], hist[4], hist[5], hist[6], hist[7]);
    char line[1400] = "", nm[160];
    for (int i = 0; i < 6 && top[i].a; i++) {
        ac_name(top[i].a, nm, sizeof nm);
        char one[220];
        snprintf(one, sizeof one, " %s=%d (%d components)", nm, top[i].cnt, top[i].comps);
        strcat_s(line, sizeof line, one);
    }
    if (with) logf_("traits: fullest:%s", line);
    static uintptr_t detailed[64];
    static int nd;
    for (int i = 0; i < 6 && top[i].a && top[i].cnt >= 40; i++) {
        int dup = 0;
        for (int k = 0; k < nd; k++) if (detailed[k] == top[i].a) dup = 1;
        if (dup || nd >= 64) continue;
        detailed[nd++] = top[i].a;
        uintptr_t tb = *(uintptr_t *)(top[i].a + 0x2B0);
        int keys = *(int32_t *)(tb + 8);
        uintptr_t map = *(uintptr_t *)tb, ba = *(uintptr_t *)(tb + 0x10);
        if (!readable(map, (size_t)keys) || !readable(ba, 64 * 0x18)) continue;
        char s[2600] = "";
        int singles = 0;
        for (int k = 0; k < keys; k++) {
            uint8_t b = ((uint8_t *)map)[k];
            if (b == 0) continue;
            if (b <= 0xC0) { singles++; continue; }
            int idx = b - 0xC1, pc = 0;
            if (idx >= 64) continue;
            for (int j = 0; j < 0x18; j++) pc += __builtin_popcount(((uint8_t *)ba)[idx * 0x18 + j]);
            char one[24];
            snprintf(one, sizeof one, " %d:%d", k, pc);
            strcat_s(s, sizeof s, one);
        }
        ac_name(top[i].a, nm, sizeof nm);
        logf_("traits: %s shared traits (trait:components):%s; %d traits with one component", nm, s, singles);
    }
}
static volatile LONG g_tg_on, g_tg_n;
typedef void *(*fcbc_fn)(void *actor, void *cls);
#define FCBC_MAX 4
static fcbc_fn g_orig_fcbcs[FCBC_MAX];
static volatile uintptr_t g_fcbc_ats[FCBC_MAX];
static volatile LONG g_fcbc_n;
static void *fcbc_scan(uintptr_t a, uintptr_t cls) {
    uintptr_t oc = a + 0x2B8;
    if (!readable(oc, 0x38)) return NULL;
    uintptr_t data = *(uintptr_t *)oc;
    int num = *(int32_t *)(oc + 8);
    uintptr_t bits = *(uintptr_t *)(oc + 0x20) ? *(uintptr_t *)(oc + 0x20) : oc + 0x10;
    if (num <= 0 || num > 512 || !readable(data, (size_t)num * 16) || !readable(bits, (size_t)(num + 31) / 32 * 4)) return NULL;
    for (int i = 0; i < num; i++) {
        if (!((((uint32_t *)bits)[i / 32] >> (i % 32)) & 1)) continue;
        uintptr_t c = *(uintptr_t *)(data + (size_t)i * 16);
        if (!c || !readable(c + 0x10, 8)) continue;
        uintptr_t k = *(uintptr_t *)(c + 0x10);
        for (int d = 0; k && d < 40 && readable(k + 0x30, 8); d++) {
            if (k == cls) return (void *)c;
            k = *(uintptr_t *)(k + 0x30);
        }
    }
    return NULL;
}
static void *fcbc_guarded(int slot, void *actor, void *cls) {
    uintptr_t a = (uintptr_t)actor;
    if (g_tg_on && a) {   /* hot path: the engine calls this on live actors only, no VirtualQuery here */
        uint32_t fl = *(volatile uint32_t *)(a + 8);
        if ((fl & (0x400 | 0x1000)) && *(volatile uintptr_t *)(a + 0x2B0) == 0) {
            void *r = fcbc_scan(a, (uintptr_t)cls);
            LONG n = InterlockedIncrement(&g_tg_n);
            if (n <= 40) {
                char an[160], cn[160];
                ac_name(a, an, sizeof an);
                if (cls && ac_is_obj((uintptr_t)cls)) ac_name((uintptr_t)cls, cn, sizeof cn); else snprintf(cn, sizeof cn, "?");
                logf_("table guard: FindComponentByClass(%s) on %s while it still loads (flags 0x%X, %s, caller 0x%llX) -> answered without building its table (%s)",
                      cn, an, fl, GetCurrentThreadId() == g_game_tid ? "game thread" : "loading/other thread",
                      (unsigned long long)(uintptr_t)__builtin_return_address(0), r ? "found" : "none");
            }
            return r;
        }
    }
    return g_orig_fcbcs[slot](actor, cls);
}
static void *detour_fcbc0(void *actor, void *cls) { return fcbc_guarded(0, actor, cls); }
static void *detour_fcbc1(void *actor, void *cls) { return fcbc_guarded(1, actor, cls); }
static void *detour_fcbc2(void *actor, void *cls) { return fcbc_guarded(2, actor, cls); }
static void *detour_fcbc3(void *actor, void *cls) { return fcbc_guarded(3, actor, cls); }
static void *const g_fcbc_detours[FCBC_MAX] = { (void *)detour_fcbc0, (void *)detour_fcbc1, (void *)detour_fcbc2, (void *)detour_fcbc3 };
static void fcbcguard_cmd(uintptr_t a) {
    if (!a || !readable(a, 8)) return;
    uintptr_t vt = *(uintptr_t *)a;
    if (!vt || !readable(vt + 0x5C8, 8)) return;
    uintptr_t fn = *(uintptr_t *)(vt + 0x5C8);
    char an[160];
    ac_name(a, an, sizeof an);
    for (LONG i = 0; i < g_fcbc_n; i++) if (g_fcbc_ats[i] == fn) { logf_("table guard: %s uses hooked FindComponentByClass #%ld (0x%llX)", an, i, (unsigned long long)fn); return; }
    if (g_fcbc_n >= FCBC_MAX) { logf_("table guard: %s has a fifth FindComponentByClass 0x%llX - not covered", an, (unsigned long long)fn); return; }
    if (!readable(fn, 16)) return;
    const uint8_t *p = (const uint8_t *)fn;
    LONG slot = g_fcbc_n;
    MH_STATUS c = MH_CreateHook((void *)fn, g_fcbc_detours[slot], (void **)&g_orig_fcbcs[slot]);
    MH_STATUS e = c == MH_OK ? MH_EnableHook((void *)fn) : c;
    if (c == MH_OK && e == MH_OK) { g_fcbc_ats[slot] = fn; InterlockedExchange(&g_fcbc_n, slot + 1); InterlockedExchange(&g_tg_on, 1); }
    logf_("table guard: FindComponentByClass #%ld of %s (vtable 0x%llX +0x5C8) = 0x%llX (bytes %02X %02X %02X %02X %02X) hooked -> %s / %s",
          slot, an, (unsigned long long)vt, (unsigned long long)fn, p[0], p[1], p[2], p[3], p[4], MH_StatusToString(c), MH_StatusToString(e));
}
static void ac_objects(int table);
static void ac_context(uintptr_t expr, uintptr_t file, int line) {
    char e[200], f[220];
    ac_copy(expr, e, sizeof e); ac_copy(file, f, sizeof f);
    logf_("ASSERT seen: %s [%s:%d], caller 0x%llX", e, f, line, (unsigned long long)g_ac_regs[9]);
    logf_("ASSERT regs: rbx %llX rsi %llX rdi %llX rbp %llX r12 %llX r13 %llX r14 %llX r15 %llX rsp %llX",
          (unsigned long long)g_ac_regs[0], (unsigned long long)g_ac_regs[1], (unsigned long long)g_ac_regs[2], (unsigned long long)g_ac_regs[3],
          (unsigned long long)g_ac_regs[4], (unsigned long long)g_ac_regs[5], (unsigned long long)g_ac_regs[6], (unsigned long long)g_ac_regs[7],
          (unsigned long long)g_ac_regs[8]);
    ac_objects(1);
    if (strstr(e, "BitArrayIndex")) {
        uintptr_t actor = g_ac_regs[4] - 0x2B8;
        if (ac_is_obj(actor)) dump_actor_table(actor, g_ac_regs[1], "ASSERT");
        else logf_("ASSERT table: r12 - 0x2B8 = 0x%llX is not an object", (unsigned long long)actor);
    }
}
static void ac_objects(int table) {
    static const char *rn[8] = { "rbx", "rsi", "rdi", "rbp", "r12", "r13", "r14", "r15" };
    uintptr_t tb = g_ac_regs[1];
    if (table && readable(tb, 0x20))
        logf_("ASSERT table at rsi: map 0x%llX (%d keys), bit arrays 0x%llX (%d of %d)", (unsigned long long)*(uintptr_t *)tb, *(int32_t *)(tb + 8),
              (unsigned long long)*(uintptr_t *)(tb + 0x10), *(int32_t *)(tb + 0x18), *(int32_t *)(tb + 0x1C));
    for (int r = 0; r < 8; r++) {
        uintptr_t v = g_ac_regs[r];
        if (ac_is_obj(v)) { ac_describe(rn[r], v); continue; }
        if (r <= 2 && readable(v, 8)) {   // a pointer into an object (the table inside its actor): the first object at or below it
            for (uintptr_t off = 8; off <= 0x2000 && off < v; off += 8) {
                if (ac_is_obj(v - off)) {
                    char tag[40]; snprintf(tag, sizeof tag, "%s-0x%llX", rn[r], (unsigned long long)off);
                    ac_describe(tag, v - off);
                    break;
                }
            }
        }
    }
    uintptr_t sp = g_ac_regs[8], seen[48];
    int ns = 0;
    for (size_t i = 0; i < 0x8000 && ns < 40; i += 8) {
        if (!readable(sp + i, 8)) break;
        uintptr_t v = *(uintptr_t *)(sp + i);
        if (!ac_is_obj(v)) continue;
        int dup = 0;
        for (int k = 0; k < ns; k++) if (seen[k] == v) dup = 1;
        if (dup) continue;
        seen[ns++] = v;
        char tag[32]; snprintf(tag, sizeof tag, "stack+0x%llX", (unsigned long long)i);
        ac_describe(tag, v);
    }
    logf_("ASSERT ctx: done (%d objects on the stack)", ns);
}
void detour_logassert(uintptr_t a1, uintptr_t a2, uintptr_t a3, uintptr_t a4, uintptr_t a5, uintptr_t a6, uintptr_t a7, uintptr_t a8) {
    static uintptr_t seen[6];
    static volatile LONG nseen;
    int fresh = 1;
    for (LONG i = 0; i < nseen && i < 6; i++) if (seen[i] == a1) fresh = 0;
    if (fresh && nseen < 6) { seen[nseen] = a1; InterlockedIncrement(&nseen); ac_context(a1, a2, (int)a3); }
    ((void (*)(uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t))g_orig_logassert)(a1, a2, a3, a4, a5, a6, a7, a8);
}
static volatile LONG g_cw_count;
static void cw_where(uintptr_t a, char *out, size_t n) {
    HMODULE h = NULL;
    out[0] = 0;
    if (a >= 0x140000000ULL && a < 0x170000000ULL) { snprintf(out, n, "exe+0x%llX", (unsigned long long)(a - 0x140000000ULL)); return; }
    if (GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, (LPCSTR)a, &h) && h) {
        char p[MAX_PATH];
        if (GetModuleFileNameA(h, p, sizeof p)) {
            const char *b = strrchr(p, '\\');
            snprintf(out, n, "%s+0x%llX", b ? b + 1 : p, (unsigned long long)(a - (uintptr_t)h));
            return;
        }
    }
    snprintf(out, n, "?");
}
// (11-29 22:10, lua_crash_lines=1, test copies) the crashes inside UE4SS are in its Lua (UE4SS v3.0.1-1181, zDEV UE4SS.pdb: lua_getiuservalue,
// getgeneric, an IsValid's get_userdata): the Lua lines running at that moment name the code of ours that made the call. With UE4SS's own
// lua_getstack / lua_getinfo (offsets from its pdb, first bytes checked, so another UE4SS build gets nothing): lua_State candidates from
// the registers and the stack (Lua 5.4: tt +8 == LUA_VTHREAD 8, top +0x10, l_G +0x18, ci +0x20, stack_last +0x28, stack +0x30), up to 3,
// up to 10 levels each: "LUA state <addr>: | <what> <short_src>:<line> <name> | ...". Once per session, the game thread only.
#define UE4SS_LUA_GETSTACK 0xC6EC30ULL
#define UE4SS_LUA_GETINFO 0xC6E760ULL
typedef int (*lua_getstack_fn)(void *L, int level, void *ar);
typedef int (*lua_getinfo_fn)(void *L, const char *what, void *ar);
static volatile LONG g_lua_dump_done;
static int g_lua_crash_lines = -1;
static void cw_lua_dump(CONTEXT *c) {
    if (InterlockedExchange(&g_lua_dump_done, 1)) return;
    HMODULE ue = GetModuleHandleA("UE4SS.dll");
    if (!ue) return;
    uintptr_t b = (uintptr_t)ue;
    static const uint8_t gs_exp[8] = {0x48, 0x89, 0x5C, 0x24, 0x08, 0x48, 0x89, 0x74};
    static const uint8_t gi_exp[8] = {0x48, 0x89, 0x54, 0x24, 0x10, 0x53, 0x55, 0x56};
    if (!readable(b + UE4SS_LUA_GETSTACK, 8) || memcmp((void *)(b + UE4SS_LUA_GETSTACK), gs_exp, 8) != 0 ||
        !readable(b + UE4SS_LUA_GETINFO, 8) || memcmp((void *)(b + UE4SS_LUA_GETINFO), gi_exp, 8) != 0) {
        logf_("LUA: this UE4SS build differs (lua_getstack / lua_getinfo bytes) -> no Lua lines");
        return;
    }
    lua_getstack_fn gs = (lua_getstack_fn)(b + UE4SS_LUA_GETSTACK);
    lua_getinfo_fn gi = (lua_getinfo_fn)(b + UE4SS_LUA_GETINFO);
    uintptr_t cand[80]; int nc = 0;
    uintptr_t regs[15] = {c->Rax, c->Rbx, c->Rcx, c->Rdx, c->Rsi, c->Rdi, c->Rbp, c->R8, c->R9, c->R10, c->R11, c->R12, c->R13, c->R14, c->R15};
    for (int i = 0; i < 15; i++) cand[nc++] = regs[i];
    for (size_t i = 0; i < 0x800 && nc < 80; i += 8) { if (!readable(c->Rsp + i, 8)) break; cand[nc++] = *(uintptr_t *)(c->Rsp + i); }
    uintptr_t seen[3]; int ns = 0;
    for (int i = 0; i < nc && ns < 3; i++) {
        uintptr_t L = cand[i];
        if (L < 0x10000 || (L & 7) || !readable(L, 0x60) || *(volatile uint8_t *)(L + 8) != 8) continue;
        uintptr_t top = *(uintptr_t *)(L + 0x10), G = *(uintptr_t *)(L + 0x18), ci = *(uintptr_t *)(L + 0x20);
        uintptr_t last = *(uintptr_t *)(L + 0x28), stk = *(uintptr_t *)(L + 0x30);
        if (!G || !readable(G, 0x10) || !ci || !readable(ci, 0x40) || !stk || stk > top || top > last + 0x200) continue;
        int dup = 0;
        for (int j = 0; j < ns; j++) if (seen[j] == L) dup = 1;
        if (dup) continue;
        seen[ns++] = L;
        char out[1100] = "";
        uint8_t ar[256];
        for (int lv = 0; lv < 10; lv++) {
            memset(ar, 0, sizeof ar);
            if (!gs((void *)L, lv, ar)) break;
            if (!gi((void *)L, "Sln", ar)) break;
            const char *what = *(const char **)(ar + 24), *nm = *(const char **)(ar + 8);
            int line = *(int *)(ar + 48);
            char ss[64]; memcpy(ss, ar + 68, 60); ss[60] = 0;
            char one[180];
            snprintf(one, sizeof one, " | %s %s:%d %s", (what && readable((uintptr_t)what, 2)) ? what : "?", ss, line, (nm && readable((uintptr_t)nm, 2)) ? nm : "");
            strcat_s(out, sizeof out, one);
        }
        logf_("LUA state 0x%llX:%s", (unsigned long long)L, out[0] ? out : " (no levels)");
    }
    if (!ns) logf_("LUA: no Lua state in the registers or on the stack");
}
static LONG CALLBACK cw_handler(PEXCEPTION_POINTERS ep) {
    DWORD code = ep->ExceptionRecord->ExceptionCode;
    if (code != EXCEPTION_ACCESS_VIOLATION && code != EXCEPTION_ILLEGAL_INSTRUCTION && code != EXCEPTION_STACK_OVERFLOW &&
        code != EXCEPTION_PRIV_INSTRUCTION && code != EXCEPTION_INT_DIVIDE_BY_ZERO && code != 0xC0000409) return EXCEPTION_CONTINUE_SEARCH;
    uintptr_t at = (uintptr_t)ep->ExceptionRecord->ExceptionAddress;
    // only the game's own code or no module at all (the 11-17 crash executed 0x601F5); other modules (UE4SS, drivers, ntdll) handle theirs
    HMODULE hm = NULL;
    int inexe = at >= 0x140000000ULL && at < 0x170000000ULL;
    if (!inexe && GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, (LPCSTR)at, &hm) && hm) {
        if (!g_game_tid || GetCurrentThreadId() != g_game_tid) return EXCEPTION_CONTINUE_SEARCH;
        static volatile LONG modn;
        if (InterlockedIncrement(&modn) > 4) return EXCEPTION_CONTINUE_SEARCH;
    }
    // separate budgets: before the engine ticks (copy protection start-up) 3 lines, afterwards 6
    static volatile LONG early;
    LONG n;
    if (!g_game_tid) { if (InterlockedIncrement(&early) > 3) return EXCEPTION_CONTINUE_SEARCH; n = 0; }
    else { n = InterlockedIncrement(&g_cw_count); if (n > 6) return EXCEPTION_CONTINUE_SEARCH; }
    CONTEXT *c = ep->ContextRecord;
    int rw = ep->ExceptionRecord->NumberParameters >= 1 ? (int)ep->ExceptionRecord->ExceptionInformation[0] : -1;
    uintptr_t acc = ep->ExceptionRecord->NumberParameters >= 2 ? (uintptr_t)ep->ExceptionRecord->ExceptionInformation[1] : 0;
    char w[96], wr[96];
    cw_where(at, w, sizeof w);
    uintptr_t ret = readable(c->Rsp, 8) ? *(uintptr_t *)c->Rsp : 0;
    cw_where(ret, wr, sizeof wr);
    logf_("CRASH? exception 0x%08lX at 0x%llX (%s), %s 0x%llX, thread %lu%s, [rsp] 0x%llX (%s), #%ld (first-chance, logged only)", code,
          (unsigned long long)at, w, rw == 0 ? "reading" : rw == 1 ? "writing" : rw == 8 ? "executing" : "access", (unsigned long long)acc,
          GetCurrentThreadId(), GetCurrentThreadId() == g_game_tid ? " = game thread" : "", (unsigned long long)ret, wr, n);
    logf_("CRASH regs: rax %llX rbx %llX rcx %llX rdx %llX rsi %llX rdi %llX rbp %llX rsp %llX r8 %llX r9 %llX r12 %llX r13 %llX r14 %llX r15 %llX",
          (unsigned long long)c->Rax, (unsigned long long)c->Rbx, (unsigned long long)c->Rcx, (unsigned long long)c->Rdx, (unsigned long long)c->Rsi,
          (unsigned long long)c->Rdi, (unsigned long long)c->Rbp, (unsigned long long)c->Rsp, (unsigned long long)c->R8, (unsigned long long)c->R9,
          (unsigned long long)c->R12, (unsigned long long)c->R13, (unsigned long long)c->R14, (unsigned long long)c->R15);
    char st[1400] = "";
    int k = 0;
    for (size_t i = 0; i < 0x6000 && k < 40; i += 8) {
        if (!readable(c->Rsp + i, 8)) break;
        uintptr_t v = *(uintptr_t *)(c->Rsp + i);
        if (v >= 0x140001000ULL && v < 0x160000000ULL) {
            char one[24]; snprintf(one, sizeof one, " %llX", (unsigned long long)v);
            strcat_s(st, sizeof st, one); k++;
        }
    }
    logf_("CRASH stack (exe values from rsp):%s", st);
    // (11-27 08:25) a stack overflow showed only exe data pointers; for one, also every value that points into another module
    // (ntdll, UE4SS, CoopNative, ...) as module+offset, so the function that recursed can be named next time
    if (code == 0xC00000FD || code == 0xC0000005) {
        st[0] = 0; k = 0;
        for (size_t i = 0; i < 0x6000 && k < 24; i += 8) {
            if (!readable(c->Rsp + i, 8)) break;
            uintptr_t v = *(uintptr_t *)(c->Rsp + i);
            if (v >= 0x140000000ULL && v < 0x160000000ULL) continue;
            HMODULE hm = NULL;
            if (v < 0x10000 || !GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, (LPCSTR)v, &hm) || !hm) continue;
            char mp[MAX_PATH]; if (!GetModuleFileNameA(hm, mp, sizeof mp)) continue;
            const char *b = strrchr(mp, '\\'); b = b ? b + 1 : mp;
            char one[64]; snprintf(one, sizeof one, " %s+0x%llX", b, (unsigned long long)(v - (uintptr_t)hm));
            strcat_s(st, sizeof st, one); k++;
        }
        logf_("CRASH stack (other modules from rsp):%s", st);
    }
    if (g_lua_crash_lines < 0) { char li[8192]; g_lua_crash_lines = read_small_file("CoopNative.ini", li, sizeof li) && strstr(li, "lua_crash_lines=1") ? 1 : 0; }
    if (g_lua_crash_lines == 1 && g_game_tid && GetCurrentThreadId() == g_game_tid && code == EXCEPTION_ACCESS_VIOLATION && hm && hm == GetModuleHandleA("UE4SS.dll"))
        cw_lua_dump(c);
    if (n == 1 && g_game_tid) {   // names only once the engine runs
        g_ac_regs[0] = c->Rbx; g_ac_regs[1] = c->Rsi; g_ac_regs[2] = c->Rdi; g_ac_regs[3] = c->Rbp;
        g_ac_regs[4] = c->R12; g_ac_regs[5] = c->R13; g_ac_regs[6] = c->R14; g_ac_regs[7] = c->R15;
        g_ac_regs[8] = c->Rsp; g_ac_regs[9] = ret;
        ac_objects(0);
    }
    return EXCEPTION_CONTINUE_SEARCH;
}
static volatile LONG g_tp_notice_skip;
static uint64_t detour_showmsg(void *ctx, const uint16_t *key, void *params) {
    static const char want[] = "MultiplayText_0580";
    if (g_tp_notice_skip && key && readable((uintptr_t)key, sizeof want * 2)) {
        int same = 1;
        for (int i = 0; i < (int)sizeof want; i++) if (key[i] != (uint16_t)(unsigned char)want[i]) { same = 0; break; }
        if (same) {
            ULONGLONG now = GetTickCount64();
            if (g_group_teleport && g_tp_request_at && now - g_tp_request_at < 60000) {
                logf_("teleport: notice MultiplayText_0580 (\"distress signal canceled ... disperse\") skipped, %llu ms after the Mistle teleport", (unsigned long long)(now - g_tp_request_at));
                return 0;
            }
            logf_("notice MultiplayText_0580 shown (outside a group teleport)");
        }
    }
    return death_message(ctx, (const wchar_t *)key, params);
}
static exec_fn g_orig_spawnrpc;
static volatile ULONGLONG g_spawnrpc_last;
static volatile LONG g_spawnrpc_burst;
static void detour_spawnrpc(void *ctx, void *stack, void *result) {
    ULONGLONG now = GetTickCount64();
    if (now - g_spawnrpc_last > 2000) {
        if (g_spawnrpc_burst) logf_("enemy reset: previous spawn burst had %ld Multicast_SpawnRPC calls", g_spawnrpc_burst);
        g_spawnrpc_burst = 0;
        void *frames[32];
        USHORT n = RtlCaptureStackBackTrace(1, 32, frames, NULL);
        char bt[32 * 20] = "";
        for (USHORT i = 0; i < n; i++) { char one[20]; snprintf(one, sizeof one, " %llX", (unsigned long long)(uintptr_t)frames[i]); strcat_s(bt, sizeof bt, one); }
        char an[160];
        ac_name((uintptr_t)ctx, an, sizeof an);
        logf_("enemy reset: spawn burst starts with Multicast_SpawnRPC on %s (%s thread), call chain:%s", an,
              GetCurrentThreadId() == g_game_tid ? "game" : "other", bt);
    }
    g_spawnrpc_last = now;
    InterlockedIncrement(&g_spawnrpc_burst);
    g_orig_spawnrpc(ctx, stack, result);
}
typedef void (*notice_fn)(void *ctx);
static notice_fn g_orig_notice;
static void detour_notice(void *ctx) {
    ULONGLONG now = GetTickCount64();
    if (g_group_teleport && g_tp_request_at && now - g_tp_request_at < 60000) {
        logf_("teleport: \"distress signal canceled\" notice skipped (group_teleport, %llu ms after the Mistle teleport)", (unsigned long long)(now - g_tp_request_at));
        return;
    }
    logf_("distress-signal notice shown (outside a group teleport)");
    g_orig_notice(ctx);
}
static void live_copy(const char *local, const char *remote, long long *off, int *started) {
    FILE *in = _fsopen(local, "rb", _SH_DENYNO);
    if (!in) return;
    _fseeki64(in, 0, SEEK_END);
    long long size = _ftelli64(in);
    int restart = !*started || size < *off;
    if (size < *off) *off = 0;
    if (!restart && size == *off) { fclose(in); return; }
    long long n = size - *off;
    if (n > 512 * 1024) { *off = size - 512 * 1024; n = 512 * 1024; }
    char *buf = (char *)malloc((size_t)(n > 0 ? n : 1));
    if (!buf) { fclose(in); return; }
    _fseeki64(in, *off, SEEK_SET);
    size_t got = n > 0 ? fread(buf, 1, (size_t)n, in) : 0;
    fclose(in);
    FILE *out = _fsopen(remote, restart ? "wb" : "ab", _SH_DENYNO);
    if (out) {
        if (got) fwrite(buf, 1, got, out);
        fclose(out);
        *off += (long long)got;
        *started = 1;
    }
    free(buf);
}
static DWORD WINAPI live_thread(LPVOID unused) {
    (void)unused;
    static char ini[32768];   // (12-10) the kit ini is larger than 4 KB
    char share[600], dir[700], a[MAX_PATH], b[800], c[MAX_PATH], d[800];
    long long o1 = 0, o2 = 0;
    int s1 = 0, s2 = 0, said = 0;
    for (;;) {
        Sleep(5000);
        if (!read_small_file("CoopNative.ini", ini, sizeof ini) || !strstr(ini, "live_logs=1")) continue;
        const char *q = strstr(ini, "log_share=");
        if (!q) continue;
        q += 10;
        size_t k = 0;
        while (q[k] && q[k] != '\r' && q[k] != '\n' && k < sizeof share - 1) { share[k] = q[k]; k++; }
        share[k] = 0;
        if (!share[0]) continue;
        snprintf(dir, sizeof dir, "%s\\live", share);
        CreateDirectoryA(dir, NULL);
        snprintf(a, sizeof a, "%s..\\ue4ss\\UE4SS.log", g_dir); snprintf(b, sizeof b, "%s\\guest-UE4SS.log", dir);
        snprintf(c, sizeof c, "%s%s", g_dir, g_log_name); snprintf(d, sizeof d, "%s\\guest-CoopNative.log", dir);
        live_copy(a, b, &o1, &s1);
        live_copy(c, d, &o2, &s2);
        if (!said && s1) { said = 1; logf_("live logs: mirrored to %s every 5 s", dir); }
    }
    return 0;
}
// Save backup for CoopProgress (owner 11-27: "why do 3 terminal boxes open ... whenever he joins?"): CoopProgress backed the saves up
// before its first write with io.popen("dir ...") and os.execute("mkdir ...") = one console window each (one dir + one mkdir per save
// folder). Now CoopNative copies every .sav under the game's SaveGames folder (CodeVein\Saved\SaveGames in the user's local
// application data folder, two folder levels) to
// <Win64>\ue4ss\Mods\CoopProgress\backups\<date-time>\ at game start with plain file calls (no window), checks the sizes, and writes
// plugins\CoopNative.savebackup = "ok <files> <unix time> <dest>" (or "failed ..."); CoopProgress uses it when it is from this run.
static int sb_copy_dir(const char *src, const char *dst, int depth, int *n) {
    char pat[MAX_PATH * 2]; WIN32_FIND_DATAA fd;
    snprintf(pat, sizeof pat, "%s\\*", src);
    HANDLE h = FindFirstFileA(pat, &fd);
    if (h == INVALID_HANDLE_VALUE) return 1;
    int ok = 1;
    do {
        if (fd.cFileName[0] == '.') continue;
        char s[MAX_PATH * 2], d[MAX_PATH * 2];
        snprintf(s, sizeof s, "%s\\%s", src, fd.cFileName); snprintf(d, sizeof d, "%s\\%s", dst, fd.cFileName);
        if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
            if (depth < 2) ok &= sb_copy_dir(s, d, depth + 1, n);
            continue;
        }
        size_t L = strlen(fd.cFileName);
        if (L < 4 || _stricmp(fd.cFileName + L - 4, ".sav") != 0) continue;
        CreateDirectoryA(dst, NULL);
        WIN32_FILE_ATTRIBUTE_DATA a1, a2;
        if (!CopyFileA(s, d, FALSE) || !GetFileAttributesExA(s, GetFileExInfoStandard, &a1) || !GetFileAttributesExA(d, GetFileExInfoStandard, &a2) ||
            a1.nFileSizeLow != a2.nFileSizeLow || a1.nFileSizeHigh != a2.nFileSizeHigh) { ok = 0; continue; }
        (*n)++;
    } while (FindNextFileA(h, &fd));
    FindClose(h);
    return ok;
}
static void clear_stale_files(void) {
    // (11-27 15:03) CoopNative.waiting from the last run made CoopProbe show "Waiting for the other player" at the title
    char p[MAX_PATH + 32];
    snprintf(p, sizeof p, "%sCoopNative.waiting", g_dir);
    DeleteFileA(p);
}
static void save_backup_for_progress(void) {
    char marker[MAX_PATH + 32], mods[MAX_PATH * 2], src[MAX_PATH * 2], dst[MAX_PATH * 2], la[MAX_PATH];
    snprintf(marker, sizeof marker, "%sCoopNative.savebackup", g_dir);
    DeleteFileA(marker);
    snprintf(mods, sizeof mods, "%s..\\ue4ss\\Mods\\CoopProgress\\Scripts", g_dir);
    if (GetFileAttributesA(mods) == INVALID_FILE_ATTRIBUTES) return;   // CoopProgress not installed
    FILE *f;
    // 0x001C = the local application data folder (Windows folder id), where the game keeps CodeVein\Saved
    if (SHGetFolderPathA(NULL, 0x001C, NULL, 0, la) != S_OK) { if ((f = fopen(marker, "w"))) { fputs("failed: no local application data folder\n", f); fclose(f); } return; }
    snprintf(src, sizeof src, "%s\\CodeVein\\Saved\\SaveGames", la);
    SYSTEMTIME t; GetLocalTime(&t);
    snprintf(dst, sizeof dst, "%s..\\ue4ss\\Mods\\CoopProgress\\backups", g_dir);
    CreateDirectoryA(dst, NULL);
    size_t dl = strlen(dst);
    snprintf(dst + dl, sizeof dst - dl, "\\%04u%02u%02u-%02u%02u%02u", t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond);
    CreateDirectoryA(dst, NULL);
    int n = 0, ok = sb_copy_dir(src, dst, 0, &n);
    if ((f = fopen(marker, "w"))) {
        if (ok && n > 0) fprintf(f, "ok %d %lld %s\n", n, (long long)time(NULL), dst);
        else fprintf(f, "failed %d file(s) copied, %s\n", n, ok ? "none found" : "a copy failed");
        fclose(f);
    }
    logf_("save backup for CoopProgress: %d save file(s) %s (no console window)", n, ok && n > 0 ? "copied" : "NOT complete");
}
static DWORD WINAPI worker(LPVOID unused) {
    (void)unused;
    clear_stale_files();
    save_backup_for_progress();
    Sleep(2000);   // let the engine finish its own startup first
    MH_STATUS s = MH_Initialize();
    logf_("MH_Initialize -> %s", MH_StatusToString(s));
    if (s != MH_OK) return 0;
    g_hook_batch = 1;
    install("GetRescueSignalState", ADDR_EXEC_GET_RESCUE_SIGNAL_STATE,
            "\xE9\x1B\x56\xCB\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_get_state, (void **)&g_orig_get_state);
    {
        static char ini[32768];   // (12-10) the kit's ini is larger than 4 KB
        if (read_small_file("CoopNative.ini", ini, sizeof ini) && strstr(ini, "guest_seats=1")) {
            g_seats_on = 1;
            install("SeatButtonBase", ADDR_BTN_BASE, "\xE9\xDB\xEA\x3E\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_btn_base, (void **)&g_orig_btn_base);
            install("SeatButtonItem", ADDR_BTN_ITEM, "\xE9\x2B\xF1\x3E\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_btn_item, (void **)&g_orig_btn_item);
            install("SeatPossess", ADDR_EXEC_POSSESS, "\xE9\x4B\x49\x1C\x0E\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_exec_possess, (void **)&g_orig_exec_possess);
            install("SeatAcknowledge", ADDR_EXEC_ACK_POSSESSION, "\xE9\xDB\xA7\xED\x0E\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_exec_ack, (void **)&g_orig_exec_ack);
            install("SeatStand", ADDR_EXEC_ANIM_CLASS, "\xE9\x9B\xED\x08\x0F\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_exec_animclass, (void **)&g_orig_exec_animclass);
            install("SeatHead", ADDR_EXEC_CAM_ROT, "\xE9\x9B\x19\xED\x0E\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_exec_camrot, (void **)&g_orig_exec_camrot);
            install("SeatGetAllActors", ADDR_GET_ALL_ACTORS, "\xE9\xAB\x44\xE3\x0C\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_get_all, (void **)&g_orig_get_all);
            install("PianoNotes", ADDR_AK_POST_IMPL, "\xE9\xBB\xAA\x24\x12\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_akpost, (void **)&g_orig_akpost);
            InitializeCriticalSection(&g_pn_cs); InterlockedExchange(&g_pn_cs_ok, 1);
            CreateThread(NULL, 0, pn_thread, NULL, 0, NULL);
        }
        // (12-13) the duplicate pass hook is always on (player characters are never "duplicates"); its "rec unique" line only with rec=1
        if (read_small_file("CoopNative.ini", ini, sizeof ini) && strstr(ini, "unique_keep_players=0")) g_unique_keep_players = 0;
        install("UniqueCharacters", 0x14090C6A0ULL, "\xE9\x4B\x9B\x76\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_unique, (void **)&g_orig_unique);
        if (read_small_file("CoopNative.ini", ini, sizeof ini) && strstr(ini, "rec=1")) {
            g_rec = 1;
            install("RecSetVis", 0x140913E80ULL, "\xE9\x4B\x34\x77\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_setvis, (void **)&g_orig_setvis);
            install("RecHide", 0x140913E90ULL, "\xE9\xFB\x36\x77\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_hide, (void **)&g_orig_hide);
            install("RecOnRep", 0x140B4AE00ULL, "\xE9\x4B\xE5\x28\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_onrep, (void **)&g_orig_onrep);
            install("RecNpcStart", 0x1408E54F0ULL, "\x48\x89\x5C\x24\x08\x57\x48\x83\xEC\x20\x48\x8B\xD9\xE8\xBE\xDD", (void *)detour_npc_start, (void **)&g_orig_npc_start);
            install("RecExclude", 0x1408F2DA0ULL, "\xE9\x3B\x20\x74\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_exclude, (void **)&g_orig_exclude);
            install("RecRelC", 0x140448000ULL, "\xE9\xBB\xB5\x93\x05\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_relc, (void **)&g_orig_relc);
            install("RecRelB", 0x140447ED0ULL, "\xE9\x0B\xB3\x93\x05\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_relb, (void **)&g_orig_relb);
            install("RecSetFlag", 0x140913590ULL, "\xE9\xFB\x2A\x77\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_setflag, (void **)&g_orig_setflag);
            CreateThread(NULL, 0, rec_thread, NULL, 0, NULL);
            rec_window(60, "game start");
        }
    }
    {
        static char lini[32768];
        if (read_small_file("CoopNative.ini", lini, sizeof lini) && strstr(lini, "live_logs=1")) CreateThread(NULL, 0, live_thread, NULL, 0, NULL);
        CreateThread(NULL, 0, uk_thread, NULL, 0, NULL);   // (12-01) the unstuck key, (12-31) the mark key; idle while both are off
        CreateThread(NULL, 0, sw_thread, NULL, 0, NULL);   // (12-31) screen watch; idle while screen_watch is off
        g_lp_log_on = strstr(lini, "lobby_probe=1") != NULL;
        g_private_lobby = strstr(lini, "private_lobby=1") != NULL;   // (12-09) our group's lobbies only
        {   // (12-10) party framework: max_players from the player settings (host); 2 = the game's own limit
            int mp = settings_int("max_players", 2);
            if (mp < 2) mp = 2;
            if (mp > 4) mp = 4;
            g_max_players = mp;
            if (mp > 2) logf_("party: max_players %d (seamless_coop_settings.ini)", mp);
        }
        if (g_lp_log_on || g_private_lobby || g_max_players > 2) CreateThread(NULL, 0, lp_thread, NULL, 0, NULL);   // (12-01) research for a third player
        if (g_max_players > 2)   // (12-10) the game's own two-player capacity rule -> the engine's check with max_players
            install("AppGameSession:AtCapacity", ADDR_APP_AT_CAPACITY, "\xE9\xFB\xF2\x5A\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
                    (void *)detour_app_atcap, (void **)&g_orig_app_atcap);
        if (strstr(lini, "memory_zone_host=1")) { g_mz_on = 1; CreateThread(NULL, 0, mz_thread, NULL, 0, NULL); }   // (12-01) the host decides
        if (strstr(lini, "guest_save=1")) { g_guest_save_on = 1; CreateThread(NULL, 0, gs_window_thread, NULL, 0, NULL); }   // (12-09) the guest's leave save
        if (strstr(lini, "sound_log=1")) {   // (12-10) sound log during the boss watch
            install("AkComponent:PostAkEvent", 0x154BD9CA0ULL, "\x49\x89\xE3\x53\x48\x83\xEC\x70\x49\x89\x6B\x08\x31\xDB\x49\x89",
                    (void *)detour_ak_comp_post, (void **)&g_orig_ak_comp_post);
            install("AkGameplayStatics:PostEvent", 0x154BDB290ULL, "\x40\x53\x57\x41\x54\x41\x55\x41\x56\x48\x83\xEC\x70\x45\x31\xED",
                    (void *)detour_ak_static_post, (void **)&g_orig_ak_static_post);
        }
        if (strstr(lini, "boss_arena_guest=1"))   // (12-09) a beaten boss's arena on a guest's PC: his game runs the host's defeat check
            install("BossAreaBase:BeginPlay", ADDR_ARENA_BEGINPLAY,
                    "\xE9\x0B\xD5\x2A\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_arena_bp, (void **)&g_orig_arena_bp);
        if (strstr(lini, "lock_reset_tp=1")) { g_lock_reset_tp = 1; logf_("lock_reset_tp: stuck appear lock after a Mistle teleport is reset (v7)"); }
        if (strstr(lini, "rest_census=1"))
            install("EnemyCommonBase:Multicast_SpawnRPC thunk", 0x140ABD540ULL,
                    "\x48\x8B\x42\x20\x45\x33\xC0\x48\x85\xC0\x41\x0F\x95\xC0\x4C\x03", (void *)detour_spawnrpc, (void **)&g_orig_spawnrpc);
        if (strstr(lini, "table_guard=1")) { g_tg_ini = 1; logf_("table guard: on (component tables are not built while an actor still loads)"); }
        if (strstr(lini, "enemy_reset_always=1")) { g_reset_always = 1; logf_("enemy reset: the kill bookkeeping check 0x1462711CE always answers \"not multiplayer\""); }
        if (strstr(lini, "guest_chest=1"))
            install("EngineLogf (dropped RPCs)", 0x140C29570ULL,
                    "\xE9\x4B\x52\x8A\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)coop_logf_stub, (void **)&g_orig_logf);
        if (strstr(lini, "teleport_vote=1")) {
            g_vote_on = 1;
            if (strstr(lini, "vote_home_base=1")) { g_vote_hb = 1; logf_("teleport vote: the Home Base too (vote_home_base)"); }
            logf_("teleport vote: Mistle teleports wait until everyone agrees");
            if (strstr(lini, "diag_trace=1"))   // (research trace, off in the prototype)
                install("LIBDeferredTeleportManager:BeginDeferredTeleport", ADDR_EXEC_BEGIN_DEFERRED_TP,
                        "\xE9\x5B\x2D\x64\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_begin_dtp, (void **)&g_orig_begin_dtp);
            install("DialogBase:DecideSimpleOption", ADDR_EXEC_DECIDE_SIMPLE,
                    "\xE9\x7B\x77\x68\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_decide_simple, (void **)&g_orig_decide_simple);
        }
        if (strstr(lini, "boot_trace=1")) trace_install();
        if (strstr(lini, "guest_vestige=1")) { g_guest_vestige = 1; logf_("vestige: guests may restore vestiges (guest_vestige; their memory is not shared yet)"); }
        if (strstr(lini, "warp_coop=1")) { g_warp_coop = 1; logf_("warp portal: purple Mistles usable by the host in co-op, guests follow (warp_coop)"); }
        if (strstr(lini, "memory_vote=1")) { g_mem_vote = 1; logf_("memory vote: a memory from our restoration waits until everyone agreed"); }
        if (strstr(lini, "vestige_relay=1")) { g_vest_relay = 1; logf_("vestige relay: a memory from our restoration screen is played by the host for everyone"); }
        if (strstr(lini, "rest_reload=1")) { g_rest_reload = 1; logf_("rest reload: on (a co-op rest reloads the enemy levels like a single-player rest)"); }
        if (strstr(lini, "rest_reset_overrides=1")) { g_reset_overrides_on = 1; logf_("rest_reset_overrides: kills within 120 s of a rest use the single-player drop/kill rules (old experiment)"); }
        if (strstr(lini, "rest_try=1")) { g_rest_try = 1; logf_("rest_try: the check 0x1466075B5 answers \"not multiplayer\" for 3 s after a rest starts (experiment)"); }
        if (strstr(lini, "tp_notice_skip=1")) {
            g_tp_notice_skip = 1;   // detour_showmsg (installed below for the death messages too)
            install("DisperseNotice", 0x1406C3160ULL, "\xE9\xAB\x97\x36\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_notice, (void **)&g_orig_notice);
        }
        if (strstr(lini, "crash_watch=1")) {
            PVOID hv = AddVectoredExceptionHandler(0, cw_handler);
            logf_("crash watch: vectored handler %s (logs crash-type exceptions, never handles them)", hv ? "registered" : "FAILED");
        }
        if (strstr(lini, "assert_watch=1"))
            install("AssertWatch", 0x140C48CF0ULL, "\xE9\x3B\x77\x8C\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)coop_assert_stub, &g_orig_logassert);
    }
    install("LayoutChoice", ADDR_LAYOUT_CHOICE,
            "\xE9\xAB\x98\x76\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_layout_choice, (void **)&g_orig_layout_choice);
    install("IsOnlineMultiplayExec", ADDR_EXEC_ONLINE_MULTIPLAY,
            "\xE9\x9B\xB1\xCB\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_exec_multiplay, (void **)&g_orig_exec_multiplay);
    install("IsOnlineMultiplay", ADDR_IS_ONLINE_MULTIPLAY_BODY,
            "\x40\x53\x48\x83\xEC\x20\x48\x89\xCB\xE8\x12\x79\x9A\xF9\x85\xC0", (void *)detour_multiplay, (void **)&g_orig_multiplay);
    install("MultiplayIconShow", ADDR_MPICON_SHOW, "\xE9\x6B\x6A\x99\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_mpicon, (void **)&g_orig_mpicon);
    install("ShowMessage (death messages, teleport notice)", ADDR_DEATH_MSG, "\xE9\x9B\x87\xA5\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_showmsg, (void **)&g_orig_deathmsg);
    install("LookSender", ADDR_LOOK_SENDER, "\xE9\x8B\xAA\x98\x05\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_look_sender, (void **)&g_orig_look_sender);
    install("MultiPlayersCheck", ADDR_MULTI_PLAYERS_BODY,
            "\x40\x53\x48\x83\xEC\x20\xE8\x25\x88\x9A\xF9\x48\x89\xC3\x48\x85", (void *)detour_multi_players, (void **)&g_orig_multi_players);
    install("PromptBlock1", ADDR_PROMPT_BLOCK1_BODY,
            "\x40\x53\x48\x83\xEC\x20\x48\x89\xCB\xE8\xA2\xD5\x9A\xF9\x84\xC0", (void *)detour_prompt_block1, (void **)&g_orig_prompt_block1);
    install("EndCooperativeMode", ADDR_END_COOP_BODY,
            "\x40\x53\x48\x83\xEC\x20\x48\x89\xCB\xE8\x82\x03\x99\xF9\x48\x85", (void *)detour_end_coop, (void **)&g_orig_end_coop);
    {
        static char ini[32768];   // (12-10) the kit's ini is larger than 4 KB
        if (read_small_file("CoopNative.ini", ini, sizeof ini) && strstr(ini, "trace_death=1"))
            for (int i = 0; i < TRACE_N; i++)
                install(g_trace_name[i], g_trace_addr[i], g_trace_expect[i], g_trace_det[i], (void **)&g_trace_orig[i]);
    }
    {
        // Session 9: with these traced, entering a boss area hung both PCs in the intro (WaitForPreparePolyFinished); the cutscene
        // and deferred-teleport ones are installed only with scenario_trace=1 now
        static char ini[32768];   // (12-10) the kit's ini is larger than 4 KB
        int scen = read_small_file("CoopNative.ini", ini, sizeof ini) && strstr(ini, "scenario_trace=1");
        for (int i = 0; i < GIFT_N; i++) {
            const char *n = g_gift_name[i];
            // the two memory-residue calls stay traced (not used by the boss intro; the post-boss memory is what hangs)
            int memory = strstr(n, "MemoryResidue") != NULL || strstr(n, "Buddy") != NULL;
            // session 10: single cutscene waits can be traced by name (scenario_trace_names=A,B in the ini) to find the outro wait
            const char *fn = strchr(n, ':');
            if (fn && strstr(ini, "scenario_trace_names=") && strstr(strstr(ini, "scenario_trace_names="), fn + 1)) memory = 1;
            if (!scen && !memory && (strncmp(n, "Scenario", 8) == 0 || strstr(n, "DeferredTeleport"))) { logf_("%s: not traced (scenario_trace=0)", n); continue; }
            install(n, g_gift_addr[i], g_gift_expect[i], g_gift_det[i], (void **)&g_gift_orig[i]);
        }
        if (strstr(ini, "story_trace=1")) {
            // (11-27, owner: "put a bunch of hooks to see what happens when someone finishes the boss, gets cutscenes and memories, and
            // finally ends up on the home base") log-only, entry stubs only (st_gen.py), each call with its object and first literal argument
            logf_("story trace: installing %d hooks (log only)", ST_N);
            for (int i = 0; i < ST_N; i++) install(g_st_name[i], g_st_addr[i], g_st_expect[i], g_st_det[i], (void **)&g_st_orig[i]);
        } else if (strstr(ini, "guest_flow_dedupe=1") || strstr(ini, "guest_skip_bc_scene=1") || !strstr(ini, "guest_wait_host_move=0")) {
            for (int i = 0; i < ST_N; i++)
                if (strcmp(g_st_name[i], "ScenarioActor:InitAsFlowDiagram") == 0 || strcmp(g_st_name[i], "ScenarioManager:PlaySpecialPoly") == 0 ||
                    strcmp(g_st_name[i], "ScenarioActor:TakeArticle") == 0 || strcmp(g_st_name[i], "ScenarioActor:LocalFadeInEx") == 0 ||
                    // (11-29 11:05) the guest's story notice: which story flags his game sets (CoopNative.flagset)
                    ((strstr(ini, "guest_story_talk_host=1") || strstr(ini, "story_mode=host")) && (strcmp(g_st_name[i], "ScenarioActor:SetProgressFlag") == 0 ||
                                                                 strcmp(g_st_name[i], "ScenarioManager:SetProgressFlag") == 0)) ||
                    (strstr(ini, "story_mode=host") && strcmp(g_st_name[i], "AppSaveManager:SetGameProgress") == 0))
                    install(g_st_name[i], g_st_addr[i], g_st_expect[i], g_st_det[i], (void **)&g_st_orig[i]);
        }
        if (strstr(ini, "trigger_trace=1")) {
            logf_("trigger trace: installing %d hooks (log only)", TT_N);
            for (int i = 0; i < TT_N; i++) install(g_tt_name[i], g_tt_addr[i], g_tt_expect[i], g_tt_det[i], (void **)&g_tt_orig[i]);
        }
    }
    // Cleanup (2026-10-30, item 4): the pure log hooks (fade trace, GetPlayerController and the
    // IsPlayerPlayable logger) are installed only with diag_hooks=1; hooks that also fix something stay on (the late scenario hooks
    // find the museum actor and the memory end, the loading check holds v3)
    // (12-09, owner: "is there a way we can check which loading screen type (black vs with tooltip etc) the host is using and
    // mirror that for the guest?") fade_trace=1: the fade trace alone (all five UIHelper fade functions with usage and caller), log only
    int fade_trace = 0;
    {
        static char ini[32768];   // (12-10) the kit's ini is larger than 4 KB
        int have = read_small_file("CoopNative.ini", ini, sizeof ini);
        g_diag_hooks = have && strstr(ini, "diag_hooks=1");
        fade_trace = have && strstr(ini, "fade_trace=1") != NULL;
        logf_("diag_hooks = %d, fade_trace = %d", g_diag_hooks, fade_trace);
    }
    if (g_diag_hooks || g_seats_on || fade_trace) for (int i = 0; i < FADE_N; i++) if (g_diag_hooks || fade_trace || i == 1) install(g_fade_name[i], g_fade_addr[i], g_fade_expect[i], g_fade_det[i], (void **)&g_fade_orig[i]);
    for (int i = 0; i < SYNC_N; i++) install(g_sync_name[i], g_sync_addr[i], g_sync_expect[i], g_sync_det[i], (void **)&g_sync_orig[i]);
    install("InCharge", ADDR_IN_CHARGE,
            "\xE9\xDB\xEE\x94\x05\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_in_charge, (void **)&g_orig_in_charge);
    install("LevelCheck", ADDR_LEVEL_CHECK,
            "\xE9\x0B\x6B\xD6\x05\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_level_check, (void **)&g_orig_level_check);
    install("RequestEventImpl", ADDR_REQUEST_EVENT_IMPL,
            "\xE9\x1B\xA6\x76\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_request_event, (void **)&g_orig_request_event);
    install("RequestSkipEventImpl", ADDR_SKIP_EVENT_IMPL,
            "\xE9\xEB\x2C\x9A\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_skip_event, (void **)&g_orig_skip_event);
    for (int i = 0; i < BRANCH_N; i++) install(g_branch_name[i], g_branch_addr[i], g_branch_expect[i], g_branch_det[i], (void **)&g_branch_orig[i]);
    install("CheckGameProgressImpl", ADDR_CHECK_PROGRESS_IMPL,
            "\xE9\x0B\x1F\x55\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_check_progress, (void **)&g_orig_check_progress);
    install("GameEngineTick", ADDR_GAME_ENGINE_TICK,
            "\x48\x89\xE0\x44\x88\x40\x18\x55\x53\x57\x41\x54\x41\x56\x48\x8D", (void *)detour_engine_tick, (void **)&g_orig_engine_tick);
    install("AppearLockAcquire", 0x1404448B0ULL,
            "\xE9\x3B\x5C\x93\x05\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_lock_acquire, (void **)&g_orig_lock_acquire);
    install("AppearLockRelease", 0x140448D40ULL,
            "\xE9\x1B\xCF\x93\x05\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_lock_release, (void **)&g_orig_lock_release);
    install("PlayMemoryResidueImpl", 0x14090B120ULL,
            "\xE9\xAB\x7B\x76\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_play_memory, (void **)&g_orig_play_memory);
    // (11-27 09:40) 0x140C3EEC0 is only a jump to the real FDebug::AssertFailed at 0x1494F9D20 (it builds "Assertion failed: %s
    // [File:%s] [Line: %i]", 0x143025E00); the obfuscated inlined checks call the real function directly, past a hook on the jump,
    // so the guard hooks the real function now (first instruction mov [rsp+20h],r9 = 5 bytes): every caller, the same detour
    // the game's player move (11-27): logged always (what moves whom, when); the guest restore acts only with guest_restore=1
    install("InterfaceLookup2", ADDR_IFACE_LOOKUP2, "\xE9\xCB\xD7\x45\x0C\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", detour_ifl2, (void **)&g_orig_ifl2);
    install("GetHostActor", ADDR_GET_HOST_ACTOR, "\xE9\xDB\xDD\xBE\x05\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", detour_gha, (void **)&g_orig_gha);
    install("GetHostPlayerActor", ADDR_GET_HOST_PLAYER_ACTOR, "\x48\x89\x5C\x24\x08\x57\x48\x83\xEC\x20\x48\x8B\x81\xD0\x04\x00", detour_ghpa, (void **)&g_orig_ghpa);
    install("FadeWait", ADDR_FADE_WAIT_UPDATE, "\xE9\x0B\x28\x71\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", detour_fw_update, (void **)&g_orig_fw_update);
    install("DeferredTeleportWait", ADDR_DT_WAIT_UPDATE, "\xE9\x9B\x22\x71\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", detour_dt_update, (void **)&g_orig_dt_update);
    { char pini[8192]; if (read_small_file("CoopNative.ini", pini, sizeof pini) && strstr(pini, "phase_trace=1"))
    { install("DitherHide", ADDR_DITHER_IMPL, "\x48\x85\xC9\x0F\x84\x61\x01\x00\x00\x48\x89\x74\x24\x10\x57\x48", detour_dither, (void **)&g_orig_dither);
      install("DitherApply", ADDR_DITHER_APPLY, "\xE9\xCB\x32\x96\x05\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", detour_dapply, (void **)&g_orig_dapply);
      install("DitherFrameCheck", ADDR_DITHER_CHECK, "\x40\x57\x48\x83\xEC\x20\x80\xB9\x14\x0A\x00\x00\x00\x48\x89\xCF", detour_dcheck, (void **)&g_orig_dcheck); } }
    { char sini[8192]; if (read_small_file("CoopNative.ini", sini, sizeof sini) && (strstr(sini, "save_identity_guard=1") || strstr(sini, "guest_save=1"))) {
        install("AppSaveManager:Save", 0x1407C2D10ULL, "\xE9\xBB\x41\x58\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_save, (void **)&g_orig_save);
        install("AppSaveManager:SaveASync", 0x1407C3DA0ULL, "\xE9\x6B\x44\x58\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_save_async, (void **)&g_orig_save_async); } }
    { char tini[8192]; if (read_small_file("CoopNative.ini", tini, sizeof tini) && strstr(tini, "story_mode=host") && strstr(tini, "story_talk_override=1"))
        install("EvaluateExpression", 0x1408A29A0ULL, "\xE9\xCB\xCF\x6F\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_evalexpr, (void **)&g_orig_evalexpr); }
    { char fini[8192]; if (read_small_file("CoopNative.ini", fini, sizeof fini) && strstr(fini, "story_scene_share=1"))
    { install("FlowExecute", ADDR_FLOW_EXEC, "\xE9\x3B\x27\x74\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", detour_flow_exec, (void **)&g_orig_flow_exec);
      install("ModelsReady", ADDR_MODELS_READY, "\x48\x89\x5C\x24\x08\x48\x89\x6C\x24\x10\x48\x89\x74\x24\x18\x57", detour_mready, (void **)&g_orig_mready);
      install("ReadyFlagSet", ADDR_SET_READY, "\xE9\x4B\x3B\x77\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", detour_setready, (void **)&g_orig_setready);
      install("ReadyNotify", ADDR_READY_NOTIFY, "\xE9\x3B\x04\x3B\x08\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", detour_rnotify, (void **)&g_orig_rnotify); } }
    { char rini[8192]; if (read_small_file("CoopNative.ini", rini, sizeof rini) && strstr(rini, "float_rec=1"))
    { install("BaseZFromMesh", 0x14046E8F0ULL, "\xE9\x7B\xAD\x96\x05\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_bto_mesh, (void **)&g_orig_bto_mesh);
      install("BaseZVirtual", 0x1404693A0ULL, "\xE9\x2B\x5B\x96\x05\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_bto_virt, (void **)&g_orig_bto_virt); } }
    install("PolyPrepareWait", ADDR_POLY_WAIT_UPDATE, "\xE9\xCB\x32\x71\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", detour_pw_update, (void **)&g_orig_pw_update);
    install("MemoryResidueWait", ADDR_MEM_WAIT_UPDATE, "\xE9\x4B\x2F\x71\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", detour_mw_update, (void **)&g_orig_mw_update);
    install("InterfaceLookup", ADDR_IFACE_LOOKUP, "\xE9\x1B\xD5\x45\x0C\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", detour_ifl, (void **)&g_orig_ifl);
    install("GameModePlayerSpawn", ADDR_GM_PLAYER_SPAWN,
            "\xE9\x6B\xFC\x57\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_gm_spawn, (void **)&g_orig_gm_spawn);
    { char wini[8192]; if (read_small_file("CoopNative.ini", wini, sizeof wini) && strstr(wini, "ws_repair=1"))
        install("SortActorList", ADDR_SORT_ACTOR_LIST, "\x48\x89\xE0\x55\x41\x55\x48\x8D\x68\xA1\x48\x81\xEC\xB8\x00\x00",
                (void *)detour_sortal, (void **)&g_orig_sortal); }
    { char hini[8192]; if (read_small_file("CoopNative.ini", hini, sizeof hini) && strstr(hini, "restore_sync=1"))
        install("HostPlayingCheck", ADDR_HOST_PLAYING, "\xE9\xFB\xAF\x75\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC",
                (void *)detour_hostplay, (void **)&g_orig_hostplay); }
    // (12-10 10:53 round: installed with the 42 late hooks at the restoration gate, this one was in only 5 s later, after the guest's
    // memory had already asked and started its intro -> his gate never reported ready) with arrival_sync=1 it goes in at start; it
    // only passes the game's answer through while no gate holds it
    { char pini[8192]; if (read_small_file("CoopNative.ini", pini, sizeof pini) && strstr(pini, "arrival_sync=1"))
        install("MuseumUtilityActor:IsPlayerPlayable", ADDR_EXEC_PLAYER_PLAYABLE,
                "\xE9\x1B\xA1\xCF\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_playable, (void **)&g_orig_playable); }
    install("AssertFatal", 0x1494F9D20ULL,
            "\x4C\x89\x4C\x24\x20\x53\x55\x56\x41\x56\xB8\x68\x29\x00\x00\xE8", (void *)detour_assert_fatal, (void **)&g_orig_assert_fatal);
    install("AppearFinish", 0x1405B07B0ULL,
            "\xE9\x1B\x39\xD9\x05\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_appear_finish, (void **)&g_orig_appear_finish);
    install("LoadingInProgressCheck", 0x1407ACD30ULL,
            "\xE9\xDB\xA0\x56\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_busy, (void **)&g_orig_busy);
    if (g_diag_hooks) install("GetPlayerController", ADDR_GET_PLAYER_CONTROLLER,
            "\xE9\x2B\xCE\xE3\x0C\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_get_player_controller, (void **)&g_orig_get_player_controller);
    install("GetPlayerCharacter", ADDR_GET_PLAYER_CHAR,
            "\xE9\x8B\xD1\xE3\x0C\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_get_player_char, (void **)&g_orig_get_player_char);
    install("LevelUp", ADDR_LEVEL_UP,
            "\xE9\xBB\xF0\x90\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_level_up, (void **)&g_orig_level_up);
    install("GetOnlineOtherPlayerNum", ADDR_EXEC_OTHER_PLAYER_NUM,
            "\xE9\xCB\x52\xCB\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_other_player_num, (void **)&g_orig_other_player_num);
    install("IsCreateSession", ADDR_EXEC_IS_CREATE_SESSION,
            "\xE9\xFB\x70\xCB\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_is_create_session, (void **)&g_orig_is_create_session);
    install("SpawnToCheckPointImpl", ADDR_SPAWN_TO_CHECKPOINT_IMPL,
            "\xE9\xAB\x73\x91\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_spawn_impl, (void **)&g_orig_spawn_impl);
    install("SetForceDisableAll", ADDR_SET_FORCE_DISABLE_ALL,
            "\xE9\x0B\xF0\x28\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_sfda, (void **)&g_orig_sfda);
    install("AreaNotify", ADDR_AREA_NOTIFY,
            "\xE9\x0B\xF3\xB6\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_area_notify, (void **)&g_orig_area_notify);
    install("ShowSessionMessage", ADDR_SHOW_SESSION_MESSAGE,
            "\xE9\xAB\xA9\x66\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_show_msg, (void **)&g_orig_show_msg);
    install("RequestPlayerSpawnToCheckPoint", ADDR_EXEC_SPAWN_TO_CHECKPOINT,
            "\xE9\x1B\xAA\x3A\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_spawn_to_checkpoint, (void **)&g_orig_spawn_to_checkpoint);
    install("MulticastExecuteFlowDiagramWithCallback", ADDR_EXEC_FLOW_DIAGRAM,
            "\xE9\x9B\x61\x14\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_flow_diagram, (void **)&g_orig_flow_diagram);
    install("MulticastFinishBossBattle", ADDR_EXEC_FINISH_BOSS,
            "\xE9\xDB\x63\x14\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_finish_boss, (void **)&g_orig_finish_boss);
    install("Server_AddExp", ADDR_EXEC_SERVER_ADDEXP,
            "\xE9\x1B\xE1\xA0\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_server_addexp, (void **)&g_orig_server_addexp);
    install("MistleInput", ADDR_MISTLE_INPUT,
            "\xE9\x5B\x16\x36\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_mistle_input, (void **)&g_orig_mistle_input);
    install("CloseOnlineSession", ADDR_CLOSE_SESSION,
            "\xE9\x2B\x4D\x64\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_close_session, (void **)&g_orig_close_session);
    install("IsNeverRevive", ADDR_NEVER_REVIVE,
            "\xE9\x9B\x40\xC4\x05\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_never_revive, (void **)&g_orig_never_revive);
    install("ExecuteDisappearExpression", ADDR_EXEC_DISAPPEAR,
            "\xE9\xBB\x1E\xB6\x06\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_disappear, (void **)&g_orig_disappear);
    install("DeathProcess", ADDR_DEATH_PROCESS,
            "\xE9\x2B\x4B\xD2\x05\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_death_process, (void **)&g_orig_death_process);
    install("TryExecuteDeath", ADDR_TRY_EXECUTE_DEATH,
            "\xE9\x9B\x59\xC7\x05\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_try_death, (void **)&g_orig_try_death);
    install("SwitchToEndCoop", ADDR_SWITCH_END_COOP,
            "\xC6\x81\xB8\x0A\x00\x00\x01\x48\x63\x81\x90\x0D\x00\x00\x83\xF8", (void *)detour_switch_end_coop, (void **)&g_orig_switch_end_coop);
    // the Denuvo-moved .code region may become executable only after startup: retry every 2 s for 2 minutes
    int handler_ok = 0, tries = 0;
    LONG shown = -2;
    int dumps = 0;
    ULONGLONG last_hb = 0;
    {
        MH_STATUS es = MH_EnableHook(MH_ALL_HOOKS);
        g_hook_batch = 0;
        logf_("startup hooks enabled together -> %s", MH_StatusToString(es));
    }
    if (g_cl_result[0]) logf_("log collection: %s", g_cl_result);
    start_exit_package();
    for (unsigned tick = 0;; tick++) {
        clamp_lock_counters();
        Sleep(200);
        read_settings();
        true_death_pump();
        run_commands();
        if (g_seats_on) head_read();
        if (g_fade_hold && GetTickCount64() - g_fade_hold_at > 120000)   /* last resort (teleport gate caps itself at 110 s) */ { g_fade_release_ctx = 0; InterlockedExchange(&g_fade_release_pending, 1); g_fade_hold_at = GetTickCount64(); }
        guest_memory_watch();
        if (g_mem_held_actor && GetTickCount64() - g_mem_held_at > 150000) mem_held_release("no result of the memory vote within 150 s");
        {
            static int gm_open;
            if (!g_host_pc && g_memory_start_at && GetTickCount64() - g_memory_start_at < 900000) gm_open = 1;
            else if (gm_open) { gm_open = 0; write_guestmem(0); logf_("memory: guest memory window closed"); }
        }
        // memory end on the host (polish 2b): the museum actor is freed at the end; its vtable changes -> group teleport back
        {
            static uintptr_t mus_seen, mus_vt;
            uintptr_t m = g_museum_actor;
            if (m && m != mus_seen && readable(m, 8)) { mus_seen = m; mus_vt = *(uintptr_t *)m; }
            if (m && m == mus_seen && g_memory_at && (!readable(m, 8) || *(uintptr_t *)m != mus_vt)) {
                g_memory_at = 0; g_museum_actor = 0;
                if (g_host_pc) mem_solo_end("museum actor gone");
                if (g_keep_outro && g_group_teleport) {
                    logf_("memory end (museum actor gone): v5 off; guest follows the host back %s", g_guest_restore ? "(guest restore: with the game's move)" : "like a group teleport");
                    relay_append("memend");
                    if (!g_guest_restore) { write_teleport_marker("start memend"); InterlockedExchange(&g_tp_pending, 1); }
                }
            }
        }
        // v5 (session 10, proven live 12:45:13 with tools/memwrite): during the memory the host's memory character sits unstarted
        // (PrimaryActorTick +0x28: registered +0x35 = 0) holding its +0xB83 appear lock, and the lock counter never reaches 0 (one more
        // +0xB83/+0xB84 holder left over). Clearing that character's +0xB83, the counters [0x14413C404] / [0x14413C40C] and setting
        // [0x14413C410] to the current frame made it start at once (tick registered, appear finished, Unfade 101, IsPlayerPlayable 1).
        // Automatic: 3 min after PlayMemoryResidue (keep_outro), if the host controller's pawn (+0x388) is still unstarted after 2 s
        // and no +0xB85 holder exists, do the same (at most every 2 s, logged).
        {
            static ULONGLONG v5_last;
            ULONGLONG now5 = GetTickCount64();
            uintptr_t hpc = g_host_pc, hp = 0;
            if (!g_mem_solo && g_keep_outro && g_memory_at && now5 - g_memory_at > 2000 && now5 - g_memory_at < 180000 && now5 - v5_last > 2000 && hpc &&
                readable(hpc + 0x388, 8) && (hp = *(uintptr_t *)(hpc + 0x388)) && readable(hp + 0x28, 0x10) && readable(hp + 0xB80, 8) &&
                *(volatile uint8_t *)(hp + 0x35) == 0 && *(volatile int *)0x14413C408ULL <= 0 && *(volatile int *)0x14413C404ULL <= 3) {
                v5_last = now5;
                logf_("appear lock v5: host memory character 0x%llX unstarted (b83 %u, count %d, +0xB84 holders %d) -> lock reset",
                      (unsigned long long)hp, *(volatile uint8_t *)(hp + 0xB83), *(volatile int *)0x14413C404ULL, *(volatile int *)0x14413C40CULL);
                *(volatile uint8_t *)(hp + 0xB83) = 0;
                *(volatile int *)0x14413C404ULL = 0; clear_player_lock_flags();
                *(volatile int *)0x14413C40CULL = 0;
                *(volatile uint64_t *)0x14413C410ULL = *(volatile uint64_t *)0x144194140ULL;
            }
        }
        guest_restore_watch();
        {
            // the player character's vtable (our own pawn when it is a character, not the placeholder 0x142CE5940)
            uintptr_t mp = g_host_pc ? (readable(g_host_pc + 0x388, 8) ? *(uintptr_t *)(g_host_pc + 0x388) : 0) : read_my_pawn();
            if (mp && readable(mp, 8)) {
                uintptr_t vt = *(uintptr_t *)mp;
                if (vt && vt != 0x142CE5940ULL && vt != g_player_vt) { g_player_vt = vt; logf_("player character vtable 0x%llX", (unsigned long long)vt); }
            }
        }
        // with memory_solo_setup: v5 is off; log (once per memory) if the host's memory character is still unstarted 3 s in
        {
            static ULONGLONG v5d_for;
            uintptr_t hpc = g_host_pc, hp = 0;
            ULONGLONG nowd = GetTickCount64();
            if (g_mem_solo && g_memory_at && v5d_for != g_memory_at && nowd - g_memory_at > 3000 && hpc && readable(hpc + 0x388, 8) &&
                (hp = *(uintptr_t *)(hpc + 0x388)) && readable(hp + 0x28, 0x10) && readable(hp + 0xB80, 8)) {
                v5d_for = g_memory_at;
                logf_("memory (solo setup): host memory character 0x%llX 3 s in: tick +0x35 %u b83 %u (count %d, +0xB84 holders %d) %s",
                      (unsigned long long)hp, *(volatile uint8_t *)(hp + 0x35), *(volatile uint8_t *)(hp + 0xB83), *(volatile int *)0x14413C404ULL,
                      *(volatile int *)0x14413C40CULL, *(volatile uint8_t *)(hp + 0x35) ? "started" : "STILL UNSTARTED (no v5 reset)");
            }
        }
        // v7 (11-13): the same stuck lock after a Mistle group teleport, from 10 s after the host's arrival (lock_reset_tp=1)
        {
            static ULONGLONG v7_last, v7_for, v7_same_since; static int v7_n, v7_count = -1;
            ULONGLONG now7 = GetTickCount64(), ta = g_tp_arrived_at;
            if (v7_for != ta) { v7_for = ta; v7_n = 0; v7_count = -1; }
            int c7 = *(volatile int *)0x14413C404ULL;
            if (c7 != v7_count) { v7_count = c7; v7_same_since = now7; }
            if (g_lock_reset_tp && ta && now7 - ta > 10000 && now7 - ta < 90000 && now7 - v7_last > 2000 && v7_n < 8 &&
                now7 - v7_same_since >= 15000 &&
                *(volatile uint64_t *)0x14413C410ULL == ~0ULL && c7 > 0) {
                v7_last = now7; v7_n++;
                logf_("appear lock v7: stuck after the Mistle teleport (count %d, +0xB85 holders %d, +0xB84 holders %d, %d so far) -> lock reset",
                      *(volatile int *)0x14413C404ULL, *(volatile int *)0x14413C408ULL, *(volatile int *)0x14413C40CULL, v7_n);
                int held = clear_holder_flags();
                logf_("appear lock v7: %d characters freed", held);
                *(volatile int *)0x14413C404ULL = 0; clear_player_lock_flags();
                *(volatile int *)0x14413C408ULL = 0;
                *(volatile int *)0x14413C40CULL = 0;
                *(volatile uint64_t *)0x14413C410ULL = *(volatile uint64_t *)0x144194140ULL;
            }
        }
        // v6 (2026-11-06): the same stuck lock on arriving at Home Base with a guest: [404]=23, [40C]=22, [410]=-1 (for good), no appear finish
        // on the host's new character, a loading screen for ever (it worked once, by luck). Same reset, from 12 s after the teleport
        // (arrival takes about 11 s; the levels load under the lock) while the block stays "for good"; inside the 60 s teleport window.
        {
            static ULONGLONG v6_last; static int v6_n; static ULONGLONG v6_for;
            ULONGLONG now6 = GetTickCount64();
            // (11-27) also after the story's own trip there ("hbnpc", CoopProbe writes the character list then): 20 seat cameras stayed
            // in setup on his PC (they finish only with the host's side), the lock stayed "for good" and his new character never started
            // (11-28 07:37 host crash in the loading thread 10 ms after a v6 reset at its Home Base cutscene end: its new character was in
            // its normal setup, count 1, not stuck) the "hbnpc" window arms v6 on the guest only (the host keeps g_hb_at, the menu trip),
            // and the stuck state must hold 5 s in a row before a reset
            ULONGLONG hbn = g_host_pc ? 0 : g_hb_npc_at;
            ULONGLONG hb = g_hb_at > hbn ? g_hb_at : hbn;
            if (v6_for != hb) { v6_for = hb; v6_n = 0; }
            static ULONGLONG v6_stuck_since;
            // (11-28 07:42) the frame block itself flickers (the keep_outro rule sets it to the current frame now and then), which kept
            // restarting the 5 s; the count of characters in setup with +0xB84 holders does not
            int v6_stuck = *(volatile int *)0x14413C404ULL > 0 && *(volatile int *)0x14413C40CULL > 0;
            if (!v6_stuck) v6_stuck_since = 0; else if (!v6_stuck_since) v6_stuck_since = now6;
            // (11-28 07:51 guest UE4SS crash 0.8 s after his new character came, with CoopProbe searching every character every 2 s for
            // this list) the list is asked for once, when a reset is due: CoopNative.wantholders, CoopProbe writes it at its next tick
            static ULONGLONG v6_asked;
            int v6_due = hb && now6 - hb > 12000 && now6 - hb < 75000 && now6 - v6_last > 2000 && v6_n < 8 && v6_stuck && now6 - v6_stuck_since >= 5000;
            if (v6_due && (!v6_asked || now6 - v6_asked > 10000)) {
                v6_asked = now6;
                char wq[MAX_PATH + 32]; snprintf(wq, sizeof wq, "%sCoopNative.wantholders", g_dir);
                FILE *wqf = fopen(wq, "w"); if (wqf) { fputs("1", wqf); fclose(wqf); }
                v6_due = 0;
            } else if (v6_due && now6 - v6_asked < 1000) v6_due = 0;
            if (v6_due) {
                v6_asked = 0;
                v6_last = now6; v6_n++;
                logf_("appear lock v6: stuck after the Home Base teleport (count %d, +0xB85 holders %d, +0xB84 holders %d, %d so far) -> lock reset",
                      *(volatile int *)0x14413C404ULL, *(volatile int *)0x14413C408ULL, *(volatile int *)0x14413C40CULL, v6_n);
                int held = clear_holder_flags();
                logf_("appear lock v6: %d characters freed", held);
                *(volatile int *)0x14413C404ULL = 0; clear_player_lock_flags();
                *(volatile int *)0x14413C408ULL = 0;
                *(volatile int *)0x14413C40CULL = 0;
                *(volatile uint64_t *)0x14413C410ULL = *(volatile uint64_t *)0x144194140ULL;
            } else if (hb && v6_n > 0 && now6 - hb < 75000 && now6 - v6_last > 2000 && v6_stuck && now6 - v6_stuck_since >= 5000) {
                // characters that came in after the reset would hang the same way
                v6_last = now6;
                int held = clear_holder_flags();
                if (held) {
                    logf_("appear lock v6: %d more characters freed", held);
                    *(volatile int *)0x14413C404ULL = 0;
                    *(volatile int *)0x14413C408ULL = 0;
                    *(volatile int *)0x14413C40CULL = 0;
                    *(volatile uint64_t *)0x14413C410ULL = *(volatile uint64_t *)0x144194140ULL;
                }
            }
        }
        // v5g (2026-10-31): the guest floated without control in the host's memory. Most likely his memory character hit the same
        // counter as ours (v5 above only resets the host's): tick not registered (+0x35 = 0), appear unfinished. During the memory
        // window, log his character's flags (gpawn from tpinfo) every 3 s and, if it stays unstarted 2 s after it appeared, do the
        // same reset on it (at most 3 times per memory).
        {
            static ULONGLONG g5_log, g5_seen_at, g5_mem;
            static uintptr_t g5_pawn;
            static int g5_count;
            ULONGLONG nowg = GetTickCount64();
            if (g5_mem != g_memory_at) { g5_mem = g_memory_at; g5_count = 0; g5_pawn = 0; }
            if (g_keep_outro && g_memory_at && nowg - g_memory_at < 900000) {
                char tb[4096]; uintptr_t gp = 0;
                if (read_small_file("CoopNative.tpinfo", tb, sizeof tb)) {
                    char *q = strstr(tb, "gpawn ");
                    if (q) gp = (uintptr_t)strtoull(q + 6, NULL, 16);
                }
                if (gp != g5_pawn) { g5_pawn = gp; g5_seen_at = nowg; }
                if (gp && readable(gp + 0x28, 0x10) && readable(gp + 0xB80, 8)) {
                    uint8_t t35 = *(volatile uint8_t *)(gp + 0x35), t37 = *(volatile uint8_t *)(gp + 0x37), b83 = *(volatile uint8_t *)(gp + 0xB83);
                    if (nowg - g5_log > 3000) {
                        g5_log = nowg;
                        logf_("memory: guest character 0x%llX tick +0x35 %u +0x37 %u b83 %u (count %d, frame-block %s)", (unsigned long long)gp,
                              t35, t37, b83, *(volatile int *)0x14413C404ULL, *(volatile uint64_t *)0x14413C410ULL == ~0ULL ? "forever" : "no");
                    }
                    // (2026-10-31 08:20 test: his character on the host was started (+0x35 = 1) throughout; the reset fired once on a
                    //  momentary read during his character swap and pushed the counter to -1 -> logging only now)
                    if (0 && t35 == 0 && nowg - g5_seen_at > 2000 && g5_count < 3 && *(volatile int *)0x14413C408ULL <= 0) {
                        g5_count++; g5_seen_at = nowg;
                        logf_("appear lock v5g: guest memory character 0x%llX unstarted (b83 %u, count %d) -> lock reset (%d)", (unsigned long long)gp,
                              b83, *(volatile int *)0x14413C404ULL, g5_count);
                        *(volatile uint8_t *)(gp + 0xB83) = 0;
                        *(volatile int *)0x14413C404ULL = 0; clear_player_lock_flags();
                        *(volatile int *)0x14413C40CULL = 0;
                        *(volatile uint64_t *)0x14413C410ULL = *(volatile uint64_t *)0x144194140ULL;
                    }
                }
            }
        }
        // v5 on the guest (2026-10-31 08:5x guest log: his memory character had tick=false, moveMode=0 on HIS PC the whole memory,
        // input not ignored; on the host it ran): his game holds his own memory character before AppBeginPlay, the same counter as
        // the host's. While the memory window is open (CoopNative.guestmem = 1, written by CoopProbe on the host's CoopMemoryStart),
        // check his own pawn (CoopNative.mypawn) every 200 ms: unstarted (+0x35 = 0) for 2 s -> the v5 reset (at most 3 per window).
        if (!g_host_pc) {
            static ULONGLONG gv5_log, gv5_since;
            static uintptr_t gv5_pawn;
            static int gv5_count, gv5_open;
            char gm[8] = "";
            int open = read_small_file("CoopNative.guestmem", gm, sizeof gm) && gm[0] == '1';
            if (open && !gv5_open) { gv5_count = 0; logf_("memory (guest): window open, watching our own memory character"); }
            if (!open && gv5_open) mem_solo_end("the host's memory ended (CoopMemoryEnd)");
            gv5_open = open;
            uintptr_t mp = open ? read_my_pawn() : 0;
            ULONGLONG nowv = GetTickCount64();
            if (mp != gv5_pawn) { gv5_pawn = mp; gv5_since = nowv; }
            // the other player characters on this PC (the host's memory character floated here until the first skip, 2026-11-02):
            // same check, from CoopNative.pawns (all BP_Player_C, written by CoopProbe every 2 s); one reset per character
            if (open) {
                static uintptr_t other_reset[16];
                static ULONGLONG other_since[16];
                static uintptr_t other_addr[16];
                char pb[400];
                if (read_small_file("CoopNative.pawns", pb, sizeof pb)) {
                    char *q = pb;
                    while (*q) {
                        char *end; unsigned long long v = strtoull(q, &end, 16);
                        if (end == q) break;
                        q = end; while (*q == ' ') q++;
                        uintptr_t op = (uintptr_t)v;
                        if (!op || op == mp || !readable(op + 0x28, 0x10) || !readable(op + 0xB80, 8)) continue;
                        int slot = -1, free_slot = -1;
                        for (int k = 0; k < 16; k++) { if (other_addr[k] == op) slot = k; if (!other_addr[k] && free_slot < 0) free_slot = k; }
                        if (slot < 0) { if (free_slot < 0) continue; slot = free_slot; other_addr[slot] = op; other_since[slot] = nowv; other_reset[slot] = 0; }
                        // 2026-11-02: the host's character floated on this PC at the memory start; log every other character too
                        if (nowv - gv5_log < 250)
                            logf_("memory (guest): other character 0x%llX tick +0x35 %u +0x37 %u b83 %u appear-pending %u pc-bits 0x%02X",
                                  (unsigned long long)op, *(volatile uint8_t *)(op + 0x35), *(volatile uint8_t *)(op + 0x37),
                                  *(volatile uint8_t *)(op + 0xB83), readable(op + 0xC12, 1) ? *(volatile uint8_t *)(op + 0xC12) : 255,
                                  readable(op + 0x3C8, 1) ? *(volatile uint8_t *)(op + 0x3C8) : 255);
                        if (*(volatile uint8_t *)(op + 0x35) != 0) { other_since[slot] = nowv; continue; }
                        if (!g_mem_solo && !other_reset[slot] && nowv - other_since[slot] > 2000 && *(volatile int *)0x14413C408ULL <= 0) {
                            other_reset[slot] = 1;
                            logf_("appear lock v5 (guest): other player character 0x%llX unstarted (b83 %u, count %d) -> lock reset",
                                  (unsigned long long)op, *(volatile uint8_t *)(op + 0xB83), *(volatile int *)0x14413C404ULL);
                            *(volatile uint8_t *)(op + 0xB83) = 0;
                            *(volatile int *)0x14413C404ULL = 0; clear_player_lock_flags();
                            *(volatile int *)0x14413C40CULL = 0;
                            *(volatile uint64_t *)0x14413C410ULL = *(volatile uint64_t *)0x144194140ULL;
                        }
                    }
                }
                if (!open) for (int k = 0; k < 16; k++) other_addr[k] = 0;
            }
            if (mp && readable(mp + 0x28, 0x10) && readable(mp + 0xB80, 8)) {
                uint8_t t35 = *(volatile uint8_t *)(mp + 0x35), b83 = *(volatile uint8_t *)(mp + 0xB83);
                if (nowv - gv5_log > 3000) {
                    gv5_log = nowv;
                    logf_("memory (guest): our character 0x%llX tick +0x35 %u b83 %u (count %d, +0xB85 holders %d, frame-block %s)", (unsigned long long)mp,
                          t35, b83, *(volatile int *)0x14413C404ULL, *(volatile int *)0x14413C408ULL,
                          *(volatile uint64_t *)0x14413C410ULL == ~0ULL ? "forever" : "no");
                }
                if (t35 != 0) gv5_since = nowv;
                else if (!g_mem_solo && nowv - gv5_since > 2000 && gv5_count < 3 && *(volatile int *)0x14413C408ULL <= 0) {
                    gv5_count++; gv5_since = nowv;
                    logf_("appear lock v5 (guest): our memory character 0x%llX unstarted (b83 %u, count %d) -> lock reset (%d)", (unsigned long long)mp,
                          b83, *(volatile int *)0x14413C404ULL, gv5_count);
                    *(volatile uint8_t *)(mp + 0xB83) = 0;
                    *(volatile int *)0x14413C404ULL = 0; clear_player_lock_flags();
                    *(volatile int *)0x14413C40CULL = 0;
                    *(volatile uint64_t *)0x14413C410ULL = *(volatile uint64_t *)0x144194140ULL;
                }
            }
        }
        // v4 (session 10): from the memory start on (3 min, keep_outro), keep the appear lock from being "forever" while no +0xB85
        // holder exists: characters spawned for the host during the memory (the museum's, ours) missed their BeginPlay while it was
        // shut, and nothing retries it. Checked every 200 ms; a qword store is atomic.
        if (g_keep_outro && g_memory_at && GetTickCount64() - g_memory_at < 180000 &&
            *(volatile uint64_t *)0x14413C410ULL == ~0ULL && *(volatile int *)0x14413C408ULL <= 0) {
            *(volatile uint64_t *)0x14413C410ULL = *(volatile uint64_t *)0x144194140ULL;
            static LONG v4_logs;
            if (++v4_logs <= 50) logf_("appear lock v4: 'forever' without a +0xB85 holder during the memory -> current frame (count %d)",
                                       *(volatile int *)0x14413C404ULL);
        }
        if (tick % 5) continue;   // the rest once per second
        tp_watch();
        // session 10: after any boss kill (solo too), for a solo baseline of the memory
        // (the late hooks also find the museum actor and the memory end: always installed; only the IsPlayerPlayable logger is diag)
        // item 10 (2026-10-30): a vestige restoration plays a memory without a boss kill: also install them at a memory start
        // 11-26: also at a guest's first talk with an NPC (the talk override answered): the Louis follower offer left his screen black,
        // and these show what his scenario waits for
        // (12-10 10:42 round: a guest who had just joined and talked to nobody had none of these when the host's restoration memory
        // started -> no IsPlayerPlayable hook, his gate never reported ready, both screens waited for the 30 s cap) the restoration
        // memory gate counts too; its memory level needs seconds to load, the hooks go in within a second
        if ((g_bosskill_at || g_memory_at || g_restore_seen_at || restui_fresh() || g_vest_menu_at || g_talk_answers > 0 || g_memgate_at) && !g_late_installed && InterlockedExchange(&g_late_installed, 1) == 0) {
            logf_("late scenario trace: installing %d hooks (%s)", LATE_N, g_memgate_at ? "restoration memory gate" : g_bosskill_at ? "after the boss kill" : g_memory_at ? "memory start" :
                  (g_talk_answers > 0 && !g_vest_menu_at && !g_restore_seen_at) ? "a talk with an NPC" : "restoration chosen in a talk menu");
            for (int i = 0; i < LATE_N; i++) install(g_late_name[i], g_late_addr[i], g_late_expect[i], g_late_det[i], (void **)&g_late_orig[i]);
            if ((g_diag_hooks || g_arr_on) && !g_orig_playable) install("MuseumUtilityActor:IsPlayerPlayable", ADDR_EXEC_PLAYER_PLAYABLE,
                    "\xE9\x1B\xA1\xCF\x07\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC\xCC", (void *)detour_playable, (void **)&g_orig_playable);
        }
        // museum field dump every 3 s for 3 minutes after it began (raw reads on the worker)
        if (g_museum_actor && GetTickCount64() - g_museum_at < 180000 && (tick / 5) % 3 == 0) {
            uintptr_t m = g_museum_actor;
            if (readable(m + 0x380, 0x90))
                logf_("museum 0x%llX: acceptSkip %u finished %u forced %u useEventSkip %u playerStart 0x%llX playerStartWeak %d flowDiagram 0x%llX",
                      (unsigned long long)m, *(uint8_t *)(m + 0x3D0), *(uint8_t *)(m + 0x3E8), *(uint8_t *)(m + 0x3EA), *(uint8_t *)(m + 0x400),
                      (unsigned long long)*(uintptr_t *)(m + 0x3D8), *(int *)(m + 0x3C0), (unsigned long long)*(uintptr_t *)(m + 0x408));
            else logf_("museum 0x%llX: unreadable", (unsigned long long)m);
        }

        {
            ULONGLONG hb = g_heartbeat, now = GetTickCount64();
            if (hb != last_hb) { last_hb = hb; dumps = 0; }
            ULONGLONG quiet = hb ? now - hb : 0;
            static const ULONGLONG at[3] = {8000, 20000, 40000};
            if (hb && dumps < 3 && quiet >= at[dumps]) { dumps++; dump_game_thread(quiet); }
        }
        if (!handler_ok && tries < 60 && (++tries % 2) == 1)
            handler_ok = install("SessionStateHandler", ADDR_SESSION_STATE_HANDLER,
                                 "\x40\x55\x53\x57\x41\x54\x41\x55\x41\x56\x48\x8D\x6C\x24\xD1\x48",
                                 (void *)detour_state_handler, (void **)&g_orig_state_handler) != 0;
        LONG n = InterlockedExchange(&g_calls, 0), st = g_last_state;
        if (st != shown) { logf_("GetRescueSignalState now %ld (%ld calls in the last second)", st, n); shown = st; }
        LONG ro = InterlockedExchange(&g_rest_overrides, 0);
        if (ro) logf_("rest_in_coop: answered IsOnlineMultiplay=false to the Mistle prompt %ld times in the last second", ro);
        LONG vo = InterlockedExchange(&g_vestige_overrides, 0);
        if (vo) logf_("vestige_menu: answered Idle to the Mistle menu %ld times in the last second", vo);
        {   // boot trace: call counts every 2 s
            static int tr_tick;
            if (g_tr_n && (++tr_tick % 2) == 0) trace_summary();
        }
        if (g_rest_reload) {   // 2026-11-22: the game's count of characters still in setup ([0x14413C404]) for CoopProbe's rest reload
            static int last_sc = -999;
            int sc = *(volatile int *)0x14413C404ULL;
            if (sc != last_sc) {
                last_sc = sc;
                char sp[MAX_PATH + 32];
                snprintf(sp, sizeof sp, "%sCoopNative.setupcount", g_dir);
                FILE *sf = fopen(sp, "w");
                if (sf) { fprintf(sf, "%d\n", sc); fclose(sf); }
            }
        }
        LONG rr = InterlockedExchange(&g_reset_overrides, 0);
        if (rr) logf_("rest_in_coop: answered IsOnlineMultiplay=false to the enemy-reset callers %ld times in the last second", rr);
    }
}

// Automatic log collection (2026-10-31, owner; the Lies of P mod ships crash reporting). Everything stays on this PC:
// plugins\CoopLogs\current\ holds copies of UE4SS.log and the game's CodeVein.log, refreshed every 30 s while the game runs (the
// game and UE4SS overwrite their logs at the next start). At the next start, before CoopNative.log is reopened, the previous run
// is moved to CoopLogs\previous\ together with that CoopNative.log and any new crash report folder (Saved\Crashes), and zipped to
// CoopLogs\CoopLogs-<date>-<time>.zip (the newest 5 are kept). After a problem: start the game once, send the newest zip.
static void cl_path(char *out, size_t n, const char *rel) { snprintf(out, n, "%sCoopLogs\\%s", g_dir, rel); }
static void cl_copy_dir_files(const char *from, const char *to) {
    char pat[MAX_PATH]; snprintf(pat, sizeof pat, "%s\\*", from);
    WIN32_FIND_DATAA fd; HANDLE h = FindFirstFileA(pat, &fd);
    if (h == INVALID_HANDLE_VALUE) return;
    do {
        if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
        char a[MAX_PATH], b[MAX_PATH];
        snprintf(a, sizeof a, "%s\\%s", from, fd.cFileName); snprintf(b, sizeof b, "%s\\%s", to, fd.cFileName);
        CopyFileA(a, b, FALSE);
    } while (FindNextFileA(h, &fd));
    FindClose(h);
}
static void cl_clear_dir(const char *dir) {
    char pat[MAX_PATH]; snprintf(pat, sizeof pat, "%s\\*", dir);
    WIN32_FIND_DATAA fd; HANDLE h = FindFirstFileA(pat, &fd);
    if (h == INVALID_HANDLE_VALUE) return;
    do {
        if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
        char a[MAX_PATH]; snprintf(a, sizeof a, "%s\\%s", dir, fd.cFileName); DeleteFileA(a);
    } while (FindNextFileA(h, &fd));
    FindClose(h);
}
// the per-user local application data folder (known folder F1B32785-6FBA-4FCF-9D55-7B8E7F157091), where the game keeps Saved
static int cl_game_saved(char *out, size_t n, const char *rel) {
    static const GUID local_folder = {0xF1B32785, 0x6FBA, 0x4FCF, {0x9D, 0x55, 0x7B, 0x8E, 0x7F, 0x15, 0x70, 0x91}};
    PWSTR w = NULL;
    if (SHGetKnownFolderPath(&local_folder, 0, NULL, &w) != S_OK || !w) { if (w) CoTaskMemFree(w); return 0; }
    char la[MAX_PATH];
    int k = WideCharToMultiByte(CP_ACP, 0, w, -1, la, sizeof la, NULL, NULL);
    CoTaskMemFree(w);
    if (k <= 0) return 0;
    snprintf(out, n, "%s\\CodeVein\\Saved\\%s", la, rel);
    return 1;
}
// worker, every 30 s
static void cl_snapshot(void) {
    char cur[MAX_PATH], a[MAX_PATH], b[MAX_PATH];
    cl_path(cur, sizeof cur, "current");
    CreateDirectoryA(cur, NULL);
    snprintf(a, sizeof a, "%s..\\ue4ss\\UE4SS.log", g_dir); snprintf(b, sizeof b, "%s\\UE4SS.log", cur); CopyFileA(a, b, FALSE);
    if (cl_game_saved(a, sizeof a, "Logs\\CodeVein.log")) { snprintf(b, sizeof b, "%s\\CodeVein.log", cur); CopyFileA(a, b, FALSE); }
}
// DllMain, before CoopNative.log is reopened (no logging possible yet; the result is logged by the worker)
static char g_cl_cmd[2048];   // the zip command, started by the worker (not under the loader lock in DllMain)
static void cl_start_zip(void) {
    if (!g_cl_cmd[0]) return;
    STARTUPINFOA si; PROCESS_INFORMATION pi;
    memset(&si, 0, sizeof si); si.cb = sizeof si; si.dwFlags = STARTF_USESHOWWINDOW; si.wShowWindow = SW_HIDE;
    if (CreateProcessA(NULL, g_cl_cmd, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi)) { CloseHandle(pi.hThread); CloseHandle(pi.hProcess); }
    else logf_("log collection: zip could not be started (%lu)", GetLastError());
    g_cl_cmd[0] = 0;
}
static void cl_collect_previous(void) {
    char root[MAX_PATH], cur[MAX_PATH], prev[MAX_PATH], a[MAX_PATH], b[MAX_PATH];
    snprintf(root, sizeof root, "%sCoopLogs", g_dir); CreateDirectoryA(root, NULL);
    cl_path(cur, sizeof cur, "current"); cl_path(prev, sizeof prev, "previous");
    snprintf(a, sizeof a, "%sCoopNative.log", g_dir);
    if (GetFileAttributesA(a) == INVALID_FILE_ATTRIBUTES) { snprintf(g_cl_result, sizeof g_cl_result, "no previous run"); return; }
    CreateDirectoryA(prev, NULL); cl_clear_dir(prev);
    { char pc[MAX_PATH]; snprintf(pc, sizeof pc, "%s\\crash", prev); cl_clear_dir(pc); RemoveDirectoryA(pc); }
    snprintf(b, sizeof b, "%s\\CoopNative.log", prev); CopyFileA(a, b, FALSE);
    cl_copy_dir_files(cur, prev);
    // newest crash report folder, if it is newer than the one collected last time
    char crashes[MAX_PATH], pat[MAX_PATH], last[MAX_PATH] = "", newest[MAX_PATH] = "";
    FILETIME best = {0, 0};
    if (cl_game_saved(crashes, sizeof crashes, "Crashes")) {
        snprintf(pat, sizeof pat, "%s\\*", crashes);
        WIN32_FIND_DATAA fd; HANDLE h = FindFirstFileA(pat, &fd);
        if (h != INVALID_HANDLE_VALUE) {
            do {
                if (!(fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) || fd.cFileName[0] == '.') continue;
                if (CompareFileTime(&fd.ftLastWriteTime, &best) > 0) { best = fd.ftLastWriteTime; snprintf(newest, sizeof newest, "%s", fd.cFileName); }
            } while (FindNextFileA(h, &fd));
            FindClose(h);
        }
        char lf[MAX_PATH]; cl_path(lf, sizeof lf, "last-crash.txt");
        FILE *f = _fsopen(lf, "r", _SH_DENYNO);
        if (f) { if (!fgets(last, sizeof last, f)) last[0] = 0; fclose(f); }
        if (newest[0] && strcmp(newest, last) != 0) {
            char from[MAX_PATH], to[MAX_PATH];
            snprintf(from, sizeof from, "%s\\%s", crashes, newest);
            snprintf(to, sizeof to, "%s\\crash", prev); CreateDirectoryA(to, NULL);
            cl_copy_dir_files(from, to);
            f = _fsopen(lf, "w", _SH_DENYNO); if (f) { fputs(newest, f); fclose(f); }
        } else newest[0] = 0;
    }
    SYSTEMTIME st; GetLocalTime(&st);
    char zip[MAX_PATH], *cmd = g_cl_cmd;
    snprintf(zip, sizeof zip, "%s\\CoopLogs-%04u%02u%02u-%02u%02u%02u.zip", root, st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond);
    // zip (and keep the newest 5) in a hidden PowerShell, so the game start does not wait for it
    // full path (2026-11-03: on the guest's PC "powershell.exe" alone gave error 2, file not found, from inside the game)
    char sysdir[MAX_PATH] = "C:\\Windows\\System32";
    GetSystemDirectoryA(sysdir, sizeof sysdir);
    snprintf(cmd, sizeof g_cl_cmd,
             "\"%s\\WindowsPowerShell\\v1.0\\powershell.exe\" -NoProfile -NonInteractive -WindowStyle Hidden -Command \"Compress-Archive -Path '%s\\*' -DestinationPath '%s' -Force; "
             "Get-ChildItem '%s\\CoopLogs-*.zip' | Sort-Object Name -Descending | Select-Object -Skip 5 | Remove-Item -Force\"",
             sysdir, prev, zip, root);
    snprintf(g_cl_result, sizeof g_cl_result, "previous run collected -> CoopLogs\\%s%s%s", strrchr(zip, '\\') + 1,
             newest[0] ? ", with crash report " : "", newest);
}

// Player settings (2026-11-25; owner: "can you start working on the framework for coop via the .ini file?", chose "a player settings
// file"). <Win64>\seamless_coop_settings.ini is the one file players edit. At every start, from DllMain, before anything reads its
// switches, its on/off choices are written into the files the parts of the mod read: plugins\CoopNative.ini (this DLL and CoopProbe),
// ue4ss\Mods\CoopSeamless\config.txt and ue4ss\Mods\CoopProgress\config.txt. Only the lines a setting owns are changed (each one is
// logged); every other line stays as it is. cooperative_password and the [Difficulty] values are read by the Lua mods from the
// settings file itself. Without the settings file nothing is changed.
static char *st_trim(char *s) {
    while (*s == ' ' || *s == '\t') s++;
    char *e = s + strlen(s);
    while (e > s && (e[-1] == ' ' || e[-1] == '\t' || e[-1] == '\r' || e[-1] == '\n')) *--e = 0;
    return s;
}
static int st_onoff(const char *v) {   // 1 on, 0 off, -1 not understood
    if (!_stricmp(v, "on") || !_stricmp(v, "1") || !_stricmp(v, "yes") || !_stricmp(v, "true")) return 1;
    if (!_stricmp(v, "off") || !_stricmp(v, "0") || !_stricmp(v, "no") || !_stricmp(v, "false")) return 0;
    return -1;
}
static char g_st_buf[65536], g_st_out[65536 + 512];
// sets "key=value" in a key=value file (replaces the line that starts with "key=", or appends it); 1 = changed
static int st_set(const char *path, const char *shortname, const char *key, const char *value, const char *setting) {
    FILE *f = _fsopen(path, "rb", _SH_DENYNO);
    if (!f) { logf_("settings: %s not found, %s for %s not written", shortname, key, setting); return 0; }
    size_t n = fread(g_st_buf, 1, sizeof g_st_buf - 1, f);
    fclose(f);
    g_st_buf[n] = 0;
    const char *nl = strstr(g_st_buf, "\r\n") ? "\r\n" : "\n";
    size_t klen = strlen(key);
    char *hit = NULL;
    for (char *p = g_st_buf; p && *p; ) {
        if (strncmp(p, key, klen) == 0 && p[klen] == '=') { hit = p; break; }
        char *e = strchr(p, '\n');
        p = e ? e + 1 : NULL;
    }
    if (hit) {
        char *v = hit + klen + 1, *le = v;
        while (*le && *le != '\r' && *le != '\n') le++;
        if ((size_t)(le - v) == strlen(value) && strncmp(v, value, (size_t)(le - v)) == 0) return 0;   // already so
        snprintf(g_st_out, sizeof g_st_out, "%.*s%s=%s%s", (int)(hit - g_st_buf), g_st_buf, key, value, le);
    } else {
        snprintf(g_st_out, sizeof g_st_out, "%s%s%s=%s%s", g_st_buf, (n > 0 && g_st_buf[n - 1] != '\n') ? nl : "", key, value, nl);
    }
    char tmp[MAX_PATH + 8];
    snprintf(tmp, sizeof tmp, "%s.new", path);
    FILE *w = fopen(tmp, "wb");
    if (!w) { logf_("settings: could not write %s", shortname); return 0; }
    fwrite(g_st_out, 1, strlen(g_st_out), w);
    fclose(w);
    if (!MoveFileExA(tmp, path, MOVEFILE_REPLACE_EXISTING)) { DeleteFileA(tmp); logf_("settings: could not replace %s (error %lu)", shortname, GetLastError()); return 0; }
    logf_("settings: %s -> %s %s=%s", setting, shortname, key, value);
    return 1;
}
static void settings_apply(void) {
    char win64[MAX_PATH];
    snprintf(win64, sizeof win64, "%s", g_dir);   // ...\Win64\plugins\ -> ...\Win64\ .
    size_t len = strlen(win64);
    if (len && win64[len - 1] == '\\') win64[--len] = 0;
    char *bs = strrchr(win64, '\\');
    if (!bs) return;
    bs[1] = 0;
    char sp[MAX_PATH], ini[MAX_PATH], sl[MAX_PATH], pr[MAX_PATH];
    snprintf(sp, sizeof sp, "%sseamless_coop_settings.ini", win64);
    snprintf(ini, sizeof ini, "%sCoopNative.ini", g_dir);
    snprintf(sl, sizeof sl, "%sue4ss\\Mods\\CoopSeamless\\config.txt", win64);
    snprintf(pr, sizeof pr, "%sue4ss\\Mods\\CoopProgress\\config.txt", win64);
    FILE *f = _fsopen(sp, "r", _SH_DENYNO);
    if (!f) { logf_("settings: no seamless_coop_settings.ini in the Win64 folder -> the internal switches are used as they are"); return; }
    char line[600], section[64] = "";
    int changed = 0, read = 0;
    while (fgets(line, sizeof line, f)) {
        char *s = st_trim(line);
        if (!*s || *s == ';' || *s == '#') continue;
        if (*s == '[') { char *e = strchr(s, ']'); if (e) *e = 0; snprintf(section, sizeof section, "%s", s + 1); continue; }
        char *eq = strchr(s, '=');
        if (!eq) { logf_("settings: line not understood (no '='): [%s] %.60s", section, s); continue; }
        *eq = 0;
        char *key = st_trim(s), *val = st_trim(eq + 1);
        int b = st_onoff(val);
        read++;
        #define ST_NEED_ONOFF() if (b < 0) { logf_("settings: %s = '%s' is not on/off -> left as it is", key, val); continue; }
        if (!_stricmp(key, "teleport_vote")) {
            ST_NEED_ONOFF();
            changed += st_set(ini, "CoopNative.ini", "teleport_vote", b ? "1" : "0", key);
            changed += st_set(ini, "CoopNative.ini", "vote_home_base", b ? "1" : "0", key);
        } else if (!_stricmp(key, "memory_vote")) {
            ST_NEED_ONOFF();
            changed += st_set(ini, "CoopNative.ini", "memory_vote", b ? "1" : "0", key);
        } else if (!_stricmp(key, "partner_vote")) {
            ST_NEED_ONOFF();
            changed += st_set(ini, "CoopNative.ini", "partner_vote", b ? "1" : "0", key);
        } else if (!_stricmp(key, "shared_boss_rewards")) {
            ST_NEED_ONOFF();
            changed += st_set(pr, "CoopProgress config.txt", "guest_rewards", b ? "1" : "0", key);
        } else if (!_stricmp(key, "guest_story_progress")) {
            ST_NEED_ONOFF();
            changed += st_set(pr, "CoopProgress config.txt", "guest_progress", b ? "1" : "0", key);
            changed += st_set(pr, "CoopProgress config.txt", "host_publish", b ? "1" : "0", key);
        } else if (!_stricmp(key, "remember_session")) {
            ST_NEED_ONOFF();
            changed += st_set(sl, "CoopSeamless config.txt", "remember", b ? "1" : "0", key);
        } else if (!_stricmp(key, "auto_host") || !_stricmp(key, "auto_join")) {
            const char *v = !_stricmp(val, "auto") ? "auto" : !_stricmp(val, "always") ? "always" : !_stricmp(val, "off") ? "off" : NULL;
            if (!v) { logf_("settings: %s = '%s' is not auto/always/off -> left as it is", key, val); continue; }
            changed += st_set(sl, "CoopSeamless config.txt", !_stricmp(key, "auto_host") ? "host" : "guest", v, key);
        } else if (!_stricmp(key, "story_mode")) {
            // (12-01 release prep) host = the story is the host's: its conversations wait for the guest to hear them himself, cutscenes
            // started from either side are watched together, dialogue blood codes are each player's own; off = no conversation gate
            const char *v = !_stricmp(val, "host") ? "host" : !_stricmp(val, "off") ? "off" : NULL;
            if (!v) { logf_("settings: story_mode = '%s' is not host/off -> left as it is", val); continue; }
            changed += st_set(ini, "CoopNative.ini", "story_mode", v, key);
            if (!_stricmp(v, "host")) {
                changed += st_set(ini, "CoopNative.ini", "story_talk_override", "1", key);
                changed += st_set(ini, "CoopNative.ini", "story_scene_share", "1", key);
                changed += st_set(ini, "CoopNative.ini", "story_scene_share_guest", "1", key);
            } else {
                changed += st_set(ini, "CoopNative.ini", "story_talk_override", "0", key);
            }
        } else if (!_stricmp(key, "story_scene_gate")) {
            // (11-30, owner: "Block until he's caught up but this should be an option in the .ini file")
            const char *v = !_stricmp(val, "block") ? "block" : !_stricmp(val, "warn") ? "warn" : !_stricmp(val, "off") ? "off" : NULL;
            if (!v) { logf_("settings: story_scene_gate = '%s' is not block/warn/off -> left as it is", val); continue; }
            changed += st_set(ini, "CoopNative.ini", "story_scene_gate", v, key);
        } else if (!_stricmp(key, "rest_resets_enemies")) {
            ST_NEED_ONOFF();
            changed += st_set(ini, "CoopNative.ini", "rest_reload", b ? "1" : "0", key);
            // (12-05, owner: no fades to hide the boss flashing up at a rest) the setting no longer turns rest_reload_fade on
            changed += st_set(ini, "CoopNative.ini", "rest_reload_fade", "0", key);
        } else if (!_stricmp(key, "unstuck_key")) {
            // (12-01) off, or a key name / names joined with + (checked when the key thread reads it)
            if (!*val || strlen(val) > 90 || strchr(val, '=')) { logf_("settings: unstuck_key = '%s' is not a key name -> left as it is", val); continue; }
            changed += st_set(ini, "CoopNative.ini", "unstuck_key", val, key);
        } else if (!_stricmp(key, "cooperative_password")) {
            logf_("settings: cooperative_password %s (CoopSeamless sets it as the game's matchmaking password)", *val ? "given" : "empty: the game's own setting stays");
        } else if (!_stricmp(key, "enemy_health_per_player") || !_stricmp(key, "enemy_damage_per_player") ||
                   !_stricmp(key, "boss_health_per_player") || !_stricmp(key, "boss_damage_per_player")) {
            char *end; long pct = strtol(val, &end, 10);
            if (end == val || *st_trim(end) || pct < 0 || pct > 1000) logf_("settings: %s = '%s' is not a percentage from 0 to 1000 -> 0 is used", key, val);
            else logf_("settings: %s = %ld %% (the host's CoopProbe applies it)", key, pct);
        } else if (!_stricmp(key, "share_health_cooldown")) {
            logf_("settings: share_health_cooldown = %s s (the host's CoopProbe applies it)", val);
        } else {
            logf_("settings: unknown setting '%s' in [%s] -> ignored", key, section);
        }
        #undef ST_NEED_ONOFF
    }
    fclose(f);
    logf_("settings: seamless_coop_settings.ini read (%d settings, %d internal line(s) changed)", read, changed);
}

BOOL WINAPI DllMain(HINSTANCE inst, DWORD reason, LPVOID reserved) {
    (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) {
        DisableThreadLibraryCalls(inst);
        InitializeCriticalSection(&g_log_lock);
        DWORD n = GetModuleFileNameA(inst, g_dir, MAX_PATH);
        while (n > 0 && g_dir[n - 1] != '\\') n--;
        g_dir[n] = 0;
        char path[MAX_PATH];
        snprintf(path, sizeof path, "%sCoopNative.log", g_dir);
        g_log = _fsopen(path, "w", _SH_DENYWR);
        if (!g_log) {
            // (11-28 07:53) a crashed copy still held the file when the guest restarted: the whole session ran without a log.
            // The alternate name keeps the session's lines.
            snprintf(path, sizeof path, "%sCoopNative.log.1", g_dir);
            g_log = _fsopen(path, "w", _SH_DENYWR);
            if (g_log) { strcpy(g_log_name, "CoopNative.log.1"); logf_("CoopNative.log was held by another process -> this session logs to CoopNative.log.1"); }
        } else {
            // the other name's file is from an older session now
            snprintf(path, sizeof path, "%sCoopNative.log.1", g_dir); DeleteFileA(path);
        }
        // (2027-01-02, I-48) the game starts its crash reporter with inherited handles: a reporter left open kept this file locked, and
        // every later session went to CoopNative.log.1. Not inheritable -> only this process holds it
        if (g_log) SetHandleInformation((HANDLE)_get_osfhandle(_fileno(g_log)), HANDLE_FLAG_INHERIT, 0);
        logf_("CoopNative loaded (probes: GetRescueSignalState, SessionStateHandler; EndCooperativeMode veto and Mistle rest are off unless enabled)");
        {   // the kit number in every log (2026-11-04: nothing showed which kit the guest really ran)
            char kp[MAX_PATH + 32], kv[80] = "none";
            snprintf(kp, sizeof kp, "%sCoopKitVersion.txt", g_dir);
            FILE *kf = fopen(kp, "r");
            if (kf) { if (!fgets(kv, sizeof kv, kf)) strcpy(kv, "empty"); fclose(kf); }
            kv[strcspn(kv, "\r\n")] = 0;
            logf_("kit: %s", kv);
            snprintf(kp, sizeof kp, "%sCoopNative.ticked", g_dir);
            DeleteFileA(kp);   // a leftover from the last run must not release the mods early
        }
        settings_apply();   // the player settings file, before the worker or any mod reads a switch
        HANDLE h = CreateThread(NULL, 0, worker, NULL, 0, NULL);
        if (h) CloseHandle(h);
    }
    return TRUE;
}
