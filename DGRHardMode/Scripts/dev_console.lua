-- DGR-HardMode developer console backend & IPC bridge for DGRConsole (ImGui overlay)
-- Rule: All technical/console/debug output is strictly EN.
-- Note: Zero game input locking! DGRConsole.exe is a standalone Win32/ImGui overlay
-- that handles its own keyboard focus cleanly without conflicting with UConsole or UINav.
local Config = require("config")
local I18N = require("i18n")
local Helpers = require("helpers")
local Diag = require("diag")
local FamHand = require("fam_hand")
local FamAI = require("fam_ai")
local PlayerRules = require("player_rules")
local TurnManager = require("turn_manager")
local CustomCards = require("custom_cards")
local HudUI = require("hud_ui")
local HudFamHand = require("hud_fam_hand")

local DevConsole = {}
local active_ar = nil
local is_registered = false
local ipc_lines = nil
local ipc_cmd_path = Config.DUMP_DIR .. "/dgr_ipc_cmd.txt"
local ipc_log_path = Config.DUMP_DIR .. "/dgr_ipc_log.txt"

local HELP_LINES = {
    "=== DGR-HardMode Developer Console (EN) ===",
    "  help                         - Show this help",
    "  state                        - Print current match state",
    "  dump [filename]              - Dump state machine, levels, skills, drinks",
    "  alc <player|fam> <val>       - Set current alcohol",
    "  alcmax <player|fam> <v>      - Set max alcohol",
    "  coin <val>                   - Set player coins",
    "  level <1-5>                  - Set current game level index",
    "  glass                        - Reveal all glasses on board (debug)",
    "  board                        - Print detailed board state (owner, REAL drink, FamKnows)",
    "  hooks                        - Show FamAI hook status & retry pending BP hooks",
    "  fam_hand                     - Show Fam hand, cooldowns & honest known_glasses",
    "  fam_give <id> [rank]         - Add card to Fam hand (1=Check,2=DoubleFist,4=Bless,5=Bell,6=Break,7=Doping,8=HoH)",
    "  fam_clear                    - Clear Fam hand, cooldowns & known_glasses",
    "  fam_force_lv <0|1-4>         - Override Fam progression level (0=real GameLevel)",
    "  fam_ai <0|1>                 - Enable/disable Stage 1 Fam AI",
    "  fam_ai_run                   - Manually trigger Fam AI turn right now",
    "  player_rules                 - Show player cooldowns, per-turn counts & mod seals",
    "  player_give <id> [rank]      - Add card to player hand (alias: pr_give, p_give; rank 1-4)",
    "  pr_toggle <0|1>              - Enable/disable Step 2A player restrictions",
    "  pr_reset                     - Reset player cooldowns, counters & clear mod seals",
    "  pr_refresh                   - Re-evaluate and apply player card seals now",
    "  turn_state                   - Show alternating turn order, leader & locked glasses",
    "  tm_toggle <0|1>              - Enable/disable Step 2B TurnManager",
    "  tm_force_leader <player|fam> - Force next turn leader for testing",
    "  play_badbuzz [rank 1-4]      - Play Liver Shot / Bad Buzz (alias: play_livershot; break 1 random Fam card + Heavy Drunk)",
    "  play_adrenaline [slot]       - Play Adrenaline (steal chosen Fam card; wasted if empty)",
    "  fam_inspect                  - Trigger Fam hand inspect panel & UIHooks event",
    "  hud_status                   - Show native UMG HUD status, font & loaded textures",
    "  hud_toggle <0|1>             - Enable/disable Stage 3 UMG HUD overlay",
    "  hud_refresh                  - Rebuild/refresh UMG HUD & Fam hand UI right now",
    "  fam_ui [open|close]          - Open/close Fam's Cards modal frame",
    "  test_bell [rank]             - Give Fam Bell of Confusion, force leader next turn & guaranteed HIT",
    "  skill_effects                - Inspect actual SkillDataMap effect values",
    "  clear                        - Clear IPC log window",
    "  ui_lang <ru|en>              - Switch player-facing mod UI language",
    "  Hotkeys: Ctrl+R in game reloads Lua mod.",
}

local function append_ipc_log(line)
    local f = io.open(ipc_log_path, "a")
    if f then
        f:write(line .. "\n")
        f:close()
    end
end

local function out(msg)
    local s = tostring(msg)
    print("[DGR] " .. s .. "\n")
    if ipc_lines then
        ipc_lines[#ipc_lines + 1] = s
    else
        append_ipc_log(s)
    end
    if type(active_ar) == "userdata" then
        pcall(function()
            if active_ar:type() == "FOutputDevice" then
                active_ar:Log(s)
            end
        end)
    end
end

local function clear_ipc_log()
    local f = io.open(ipc_log_path, "w")
    if f then
        f:close()
    end
end

local function split_args(str)
    local args = {}
    local i = 1
    local len = #str
    while i <= len do
        while i <= len and str:sub(i, i):match("%s") do
            i = i + 1
        end
        if i > len then break end
        if str:sub(i, i) == '"' then
            i = i + 1
            local start_i = i
            while i <= len and str:sub(i, i) ~= '"' do
                i = i + 1
            end
            args[#args + 1] = str:sub(start_i, i - 1)
            i = i + 1
        else
            local start_i = i
            while i <= len and not str:sub(i, i):match("%s") do
                i = i + 1
            end
            args[#args + 1] = str:sub(start_i, i - 1)
        end
    end
    return args
end

local function cmd_help()
    for _, line in ipairs(HELP_LINES) do
        out(line)
    end
end

local function cmd_state()
    local prog = Helpers.get_progress_subsystem()
    local sub = Helpers.get_main_game_subsystem()

    out("--- DGR Match State ---")

    if prog then
        local diff, is_hard = Helpers.get_difficulty()
        out(string.format("Difficulty: %s (Hard=%s) | UI Lang: %s",
            tostring(diff), tostring(is_hard), I18N.get_language()))
        local lvl = Helpers.safe_get(prog, function(o) return o:GetCurrentGameLevel() end)
        local rnd = Helpers.safe_get(prog, function(o) return o:GetCurrentRoundIndex() end)
        local turn = sub and Helpers.safe_get(sub, "CurrentTurn") or "N/A"
        local phase = sub and Helpers.safe_get(sub, "CurrentPhase") or "N/A"
        out(string.format("GameLevel: %s | Round: %s | Turn: %s | Phase: %s",
            tostring(lvl), tostring(rnd), tostring(turn), tostring(phase)))
        local coins = Helpers.safe_get(prog, function(o) return o:GetCoin() end)
        local gauge = sub and Helpers.safe_get(sub, "FamRuleGauge") or "N/A"
        out(string.format("Coins: %s | FamRuleGauge: %s", tostring(coins), tostring(gauge)))
    else
        out("ERR: PlayerProgressSubsystem not available.")
    end

    if not sub then
        out("ERR: MainGameSubsystem not available (are you in a match?).")
        return
    end

    local function print_drinker(label, drinker)
        if not Helpers.is_valid(drinker) then return end
        local st = Helpers.safe_get(drinker, "DrinkerStatus")
        if not Helpers.is_valid(st) then return end
        local cur = Helpers.safe_get(st, "AlcoholCurrent")
        local maxv = Helpers.safe_get(st, "AlcoholMax")
        local pct = tonumber(Helpers.safe_get(st, "AlcoholCurrentPercent")) or 0
        local busted = Helpers.safe_get(st, "bBusted")
        out(string.format("%s: Alcohol %s / %s (%.1f%%) | Bust=%s",
            label, tostring(cur), tostring(maxv), pct * 100.0, tostring(busted)))
    end

    print_drinker("Player", Helpers.safe_get(sub, "Player"))
    print_drinker("Fam", Helpers.safe_get(sub, "Bartender"))

    local fam_skills = Helpers.array_to_table(Helpers.safe_get(sub, "CurrentFamSkills"))
    local fs_names = {}
    for _, fs in ipairs(fam_skills) do
        fs_names[#fs_names + 1] = Helpers.safe_name(fs)
    end
    out(string.format("Active Fam Skills (%d): %s", #fam_skills, table.concat(fs_names, ", ")))

    local gph = Helpers.safe_get(sub, "GlassPlacementHandler")
    if Helpers.is_valid(gph) then
        local glasses = Helpers.array_to_table(Helpers.safe_get(gph, "GlassesOnBoard"))
        out(string.format("Glasses on Board (%d):", #glasses))
        for i, g in ipairs(glasses) do
            if Helpers.is_valid(g) then
                local dd = Helpers.safe_get(g, "DrinkData")
                local did = Helpers.safe_get(dd, "DrinkID")
                local dalc = Helpers.safe_get(dd, "Alcohol")
                local dfa = Helpers.safe_get(dd, "FinalAlcohol")
                out(string.format(
                    "  [%d] DrinkID=%s Alc=%s (Final=%s) | openP=%s knowP=%s knowF=%s",
                    i,
                    tostring(did),
                    tostring(dalc),
                    tostring(dfa),
                    tostring(Helpers.safe_get(g, "bIsOpenedToPlayer")),
                    tostring(Helpers.safe_get(g, "bIsKnownToPlayer")),
                    tostring(Helpers.safe_get(g, "bIsKnownToBartender"))
                ))
            end
        end
    end

    if prog then
        local hand = Helpers.array_to_table(Helpers.safe_get(prog, "CurrentSkillItems"))
        out(string.format("Player Skill Hand (%d):", #hand))
        for i, card in ipairs(hand) do
            if Helpers.is_valid(card) then
                out(string.format(
                    "  [%d] ID=%s | %s | sealed=%s facedown=%s",
                    i,
                    tostring(Helpers.safe_get(card, "SkillItemID")),
                    Helpers.safe_name(card),
                    tostring(Helpers.safe_get(card, "bIsSealed")),
                    tostring(Helpers.safe_get(card, "bIsFaceDown"))
                ))
            else
                out(string.format("  [%d] <invalid type=%s val=%s>", i, type(card), Helpers.safe_str(card)))
            end
        end
    end
end

local function cmd_dump(params)
    local fname = params[2]
    local ok, path, count_or_err = Diag.run_live_dump(fname)
    if ok then
        out(string.format("Live dump written to: %s (%d lines)", path, count_or_err))
    else
        out(string.format("ERR: Failed to write dump to %s: %s", path, tostring(count_or_err)))
    end
end

local function cmd_alc(params, is_max)
    local target = params[2]
    local val = tonumber(params[3])
    if not target or not val then
        out("ERR: Usage: dgr alc[max] <player|fam> <value>")
        return
    end
    local drinker = Helpers.get_drinker(target)
    if not drinker then
        out(string.format("ERR: Target drinker '%s' not found.", target))
        return
    end
    local st = Helpers.safe_get(drinker, "DrinkerStatus")
    if not Helpers.is_valid(st) then
        out(string.format("ERR: DrinkerStatus not found on '%s'.", target))
        return
    end
    local ival = math.floor(val)
    if is_max then
        st:SetAlcoholMax(ival)
        out(string.format("Set %s AlcoholMax = %d", target, ival))
    else
        st:SetCurrentAlcohol(ival, true)
        out(string.format("Set %s AlcoholCurrent = %d", target, ival))
    end
end

local function cmd_coin(params)
    local val = tonumber(params[2])
    if not val then
        out("ERR: Usage: dgr coin <value>")
        return
    end
    local prog = Helpers.get_progress_subsystem()
    if not prog then
        out("ERR: PlayerProgressSubsystem not available.")
        return
    end
    local ival = math.floor(val)
    local old_coin = tonumber(Helpers.safe_get(prog, function(o) return o:GetCoin() end)) or 0
    local delta = ival - old_coin
    local ok_add = pcall(function() prog:AddCoin(delta) end)
    local after_coin = tonumber(Helpers.safe_get(prog, function(o) return o:GetCoin() end))
    if not ok_add or after_coin ~= ival then
        pcall(function() prog:SetCoin(ival) end)
        after_coin = tonumber(Helpers.safe_get(prog, function(o) return o:GetCoin() end)) or ival
    end
    local sub = Helpers.get_main_game_subsystem()
    local notified = false
    if sub then
        notified = pcall(function()
            sub:OnCoinChangedForTrickCondition(old_coin, after_coin)
        end)
    end
    pcall(function()
        local actors = FindAllOf("BCS_SkillItemActor") or {}
        for _, a in ipairs(actors) do
            if Helpers.is_valid(a) then
                pcall(function() a:HandleTrickUseConditionChanged() end)
            end
        end
    end)
    out(string.format("Set coins: %d -> %d (method=%s, notified=%s)",
        old_coin, after_coin, ok_add and "AddCoin" or "SetCoin", tostring(notified)))
end

local function cmd_level(params)
    local val = tonumber(params[2])
    if not val then
        out("ERR: Usage: dgr level <1-5>")
        return
    end
    local prog = Helpers.get_progress_subsystem()
    if not prog then
        out("ERR: PlayerProgressSubsystem not available.")
        return
    end
    local ival = math.floor(val)
    prog:SetCurrentGameLevel(ival)
    out(string.format("Set game level = %d", ival))
end

local function cmd_glass()
    local sub = Helpers.get_main_game_subsystem()
    if not sub then
        out("ERR: MainGameSubsystem not available.")
        return
    end
    local gph = Helpers.safe_get(sub, "GlassPlacementHandler")
    if not Helpers.is_valid(gph) then
        out("ERR: GlassPlacementHandler not found.")
        return
    end
    local glasses = Helpers.array_to_table(Helpers.safe_get(gph, "GlassesOnBoard"))
    local count = 0
    for _, g in ipairs(glasses) do
        if Helpers.is_valid(g) then
            pcall(function() g:OpenToPlayer(false, nil) end)
            count = count + 1
        end
    end
    out(string.format("Revealed %d glass(es) on board.", count))
end

local function cmd_ui_lang(params)
    local lang = params[2]
    if not lang then
        out("ERR: Usage: dgr ui_lang <ru|en>")
        return
    end
    if I18N.set_language(lang) then
        HudUI.refresh()
        HudFamHand.refresh()
        out(string.format("Player-facing UI language set to: %s", I18N.get_language()))
    else
        out(string.format("ERR: Unsupported UI language '%s'. Available: ru, en.", lang))
    end
end

function DevConsole.execute_params(parameters, ar, echo_cmd)
    active_ar = ar
    ipc_lines = {}

    if echo_cmd and echo_cmd ~= "" then
        ipc_lines[#ipc_lines + 1] = "> " .. echo_cmd
    end

    -- Allow optional leading "dgr" token
    local idx = 1
    if parameters[1] and string.lower(parameters[1]) == "dgr" then
        idx = 2
    end
    local sliced = {}
    for i = idx, #parameters do
        sliced[#sliced + 1] = parameters[i]
    end
    local subcmd = sliced[1] and string.lower(sliced[1]) or "help"

    local ok, err = pcall(function()
        if subcmd == "help" then
            cmd_help()
        elseif subcmd == "state" then
            cmd_state()
        elseif subcmd == "dump" then
            cmd_dump(sliced)
        elseif subcmd == "alc" then
            cmd_alc(sliced, false)
        elseif subcmd == "alcmax" then
            cmd_alc(sliced, true)
        elseif subcmd == "coin" then
            cmd_coin(sliced)
        elseif subcmd == "level" then
            cmd_level(sliced)
        elseif subcmd == "glass" then
            cmd_glass()
        elseif subcmd == "board" then
            for _, line in ipairs(FamAI.get_board_snapshot_lines("MANUAL")) do out(line) end
        elseif subcmd == "hooks" then
            FamAI.try_attach_bp_hooks()
            PlayerRules.try_attach_bp_hooks()
            TurnManager.try_attach_bp_hooks()
            for _, line in ipairs(FamAI.get_hook_status()) do out(line) end
            for _, line in ipairs(PlayerRules.get_hook_status()) do out(line) end
            for _, line in ipairs(TurnManager.get_hook_status()) do out(line) end
            for _, line in ipairs(CustomCards.get_hook_status()) do out(line) end
        elseif subcmd == "fam_hand" then
            for _, line in ipairs(FamHand.format_summary()) do out(line) end
        elseif subcmd == "fam_give" then
            local sid = tonumber(sliced[2])
            local rk = tonumber(sliced[3]) or 1
            if not sid then
                out("ERR: Usage: fam_give <skill_id> [rank 1-4]")
            else
                local ok_add, why = FamHand.add_card(math.floor(sid), math.floor(rk), true)
                if ok_add then
                    FamHand.pin_current_level()
                    out(string.format("Gave Fam %s (%s). Hand=%d/%d (level=%d pinned)",
                        FamHand.skill_name(math.floor(sid)), FamHand.rank_label(math.floor(rk)),
                        #FamHand.cards, Config.FAM_MAX_HAND, FamHand.last_level))
                else
                    out("ERR: " .. tostring(why))
                end
            end
        elseif subcmd == "fam_clear" then
            FamHand.reset_match()
            out("Cleared Fam hand, cooldowns and known_glasses.")
        elseif subcmd == "fam_force_lv" then
            local flv = tonumber(sliced[2])
            if not flv or flv < 0 or flv > 4 then
                out("ERR: Usage: fam_force_lv <0|1-4> (0 = use real GameLevel)")
            else
                FamHand.forced_level = math.floor(flv)
                FamHand.last_level = 0
                FamHand.ensure_initialized_for_level()
                out(string.format("Fam forced_level=%d (eff=%d, hand=%d)",
                    FamHand.forced_level, FamHand.get_effective_level(), #FamHand.cards))
            end
        elseif subcmd == "fam_ai" then
            local flag = sliced[2]
            if flag == "1" or flag == "true" or flag == "on" then
                Config.STAGE1_ENABLED = true
                out("Stage 1 Fam AI ENABLED.")
            elseif flag == "0" or flag == "false" or flag == "off" then
                Config.STAGE1_ENABLED = false
                out("Stage 1 Fam AI DISABLED.")
            else
                out(string.format("STAGE1_ENABLED=%s. Usage: fam_ai <0|1>", tostring(Config.STAGE1_ENABLED)))
            end
        elseif subcmd == "fam_ai_run" then
            local ok_run, res = FamAI.run_turn("manual", true)
            out(string.format("fam_ai_run -> ok=%s (%s)", tostring(ok_run), tostring(res)))
        elseif subcmd == "player_rules" then
            for _, line in ipairs(PlayerRules.format_summary()) do out(line) end
        elseif subcmd == "player_give" or subcmd == "pr_give" or subcmd == "p_give" then
            local sid = tonumber(sliced[2])
            local rk_arg = tonumber(sliced[3])
            if not sid then
                out("ERR: Usage: player_give <skill_id> [rank 1-4]")
            else
                sid = math.floor(sid)
                local prog = Helpers.get_progress_subsystem()
                if not prog then
                    out("ERR: PlayerProgressSubsystem not available.")
                else
                    local asset = FamHand.get_skill_asset(sid)
                    if not Helpers.is_valid(asset) then
                        local asset_path = string.format("/Game/Bacchus/Gameplay/MainGame/SkillItem/DA_SkillItemV2_%04d.DA_SkillItemV2_%04d", sid, sid)
                        pcall(function() asset = StaticFindObject(asset_path) end)
                        if not Helpers.is_valid(asset) then
                            pcall(function() asset = LoadAsset(asset_path) end)
                        end
                    end
                    if not Helpers.is_valid(asset) then
                        out(string.format("ERR: SkillItemDataAsset for ID=%d not found.", sid))
                    else
                        local before_cnt = #Helpers.array_to_table(Helpers.safe_get(prog, "CurrentSkillItems"))
                        local lib = nil
                        pcall(function() lib = StaticFindObject("/Script/Bacchus.Default__BCS_SkillDataFunctionLibrary") end)
                        local rank_note = ""
                        if rk_arg then
                            local clamped = math.max(1, math.min(4, math.floor(rk_arg)))
                            local cur_r = Helpers.safe_get(prog, function(o) return o:GetSkillRank(sid) end)
                            local max_r = lib and tonumber(Helpers.safe_get(lib, function(o) return o:GetMaxSkillRank() end))
                            -- RankDataMap and SetSkillRank are 0-based (0=Lv.1, 1=Lv.2, 2=Lv.3, 3=MAX)
                            local target_r = (max_r == 4) and clamped or (clamped - 1)
                            local ok_r = pcall(function() prog:SetSkillRank(sid, target_r) end)
                            local after_r = Helpers.safe_get(prog, function(o) return o:GetSkillRank(sid) end)
                            local sub = Helpers.get_main_game_subsystem()
                            local eff_r = lib and Helpers.safe_get(lib, function(o) return o:GetEffectiveTrickRank(sub or prog, asset) end)
                            local eff_req = lib and Helpers.safe_get(lib, function(o) return o:GetEffectiveTrickRequiredAlcohol(sub or prog, asset) end)
                            rank_note = string.format(" | rank %s->%s (saved=%s, eff=%s, reqAlc=%s, max=%s, ok=%s)",
                                tostring(cur_r), tostring(target_r), tostring(after_r),
                                tostring(eff_r), tostring(eff_req), tostring(max_r), tostring(ok_r))
                        end
                        local ok_add, add_err = pcall(function()
                            prog:AddCurrentSkillItemAllowOverLimit(asset)
                        end)
                        if ok_add then
                            local after_cnt = #Helpers.array_to_table(Helpers.safe_get(prog, "CurrentSkillItems"))
                            local notified, synced = Helpers.refresh_player_hand_ui(prog)
                            PlayerRules.refresh_seals("player_give")
                            out(string.format("Gave Player %s (ID=%d) | hand=%d->%d | ui(notified=%s, synced=%d)%s",
                                FamHand.skill_name(sid), sid, before_cnt, after_cnt,
                                tostring(notified), synced, rank_note))
                        else
                            out(string.format("ERR: AddCurrentSkillItemAllowOverLimit failed: %s", tostring(add_err)))
                        end
                    end
                end
            end
        elseif subcmd == "pr_toggle" then
            local flag = sliced[2]
            if flag == "1" or flag == "true" or flag == "on" then
                Config.PLAYER_RULES_ENABLED = true
                PlayerRules.refresh_seals("pr_toggle_on")
                out("Step 2A PlayerRules ENABLED.")
            elseif flag == "0" or flag == "false" or flag == "off" then
                Config.PLAYER_RULES_ENABLED = false
                PlayerRules.clear_mod_seals("pr_toggle_off")
                out("Step 2A PlayerRules DISABLED (mod seals cleared).")
            else
                out(string.format("PLAYER_RULES_ENABLED=%s. Usage: pr_toggle <0|1>", tostring(Config.PLAYER_RULES_ENABLED)))
            end
        elseif subcmd == "pr_reset" then
            PlayerRules.reset_match("console")
            out("Reset player rules state and cleared mod seals.")
        elseif subcmd == "pr_refresh" then
            local ok_ref, res = PlayerRules.refresh_seals("console")
            out(string.format("pr_refresh -> ok=%s (%s)", tostring(ok_ref), tostring(res)))
        elseif subcmd == "turn_state" then
            for _, line in ipairs(TurnManager.format_summary()) do out(line) end
        elseif subcmd == "tm_toggle" then
            local flag = sliced[2]
            if flag == "1" or flag == "true" or flag == "on" then
                Config.TURN_MANAGER_ENABLED = true
                out("Step 2B TurnManager ENABLED.")
            elseif flag == "0" or flag == "false" or flag == "off" then
                Config.TURN_MANAGER_ENABLED = false
                out("Step 2B TurnManager DISABLED.")
            else
                out(string.format("TURN_MANAGER_ENABLED=%s. Usage: tm_toggle <0|1>", tostring(Config.TURN_MANAGER_ENABLED)))
            end
        elseif subcmd == "tm_force_leader" then
            local who = string.lower(tostring(sliced[2] or ""))
            if who == "player" or who == "p" then
                TurnManager.forced_next_leader = "player"
                out("Next turn leader forced to PLAYER.")
            elseif who == "fam" or who == "f" or who == "bartender" then
                TurnManager.forced_next_leader = "fam"
                out("Next turn leader forced to FAM.")
            else
                out("ERR: Usage: tm_force_leader <player|fam>")
            end
        elseif subcmd == "test_bell" then
            local rank = math.max(1, math.min(4, math.floor(tonumber(sliced[2]) or 1)))
            local bell_id = Config.SKILL_IDS.BELL_OF_CONFUSION
            FamHand.cooldowns[bell_id] = nil
            local ok_add, add_err = FamHand.add_card(bell_id, rank, true)
            if ok_add then
                TurnManager.forced_next_leader = "fam"
                FamAI.force_bell_next = true
                out(string.format("test_bell ARMED: gave Fam Bell of Confusion (%s), forced_next_leader=FAM, guaranteed play & HIT next turn!",
                    FamHand.rank_label(rank)))
            else
                out("ERR: test_bell failed to add Bell card: " .. tostring(add_err))
            end
        elseif subcmd == "play_badbuzz" or subcmd == "badbuzz" or subcmd == "play_livershot" or subcmd == "livershot" then
            local ok_bb, res = CustomCards.play_badbuzz(sliced[2])
            out((ok_bb and "OK: " or "ERR: ") .. tostring(res))
        elseif subcmd == "play_adrenaline" or subcmd == "adrenaline" then
            local ok_ad, res = CustomCards.play_adrenaline(sliced[2])
            out((ok_ad and "OK: " or "ERR: ") .. tostring(res))
        elseif subcmd == "fam_inspect" then
            CustomCards.open_fam_hand("console_inspect", true)
        elseif subcmd == "hud_status" then
            for _, line in ipairs(HudUI.get_status_lines()) do out(line) end
            for _, line in ipairs(HudFamHand.get_status_lines()) do out(line) end
        elseif subcmd == "hud_toggle" then
            local flag = sliced[2]
            if flag == "1" or flag == "true" or flag == "on" then
                Config.HUD_ENABLED = true
                local ok_r, res = HudUI.refresh()
                local ok_f, fres = HudFamHand.refresh()
                out(string.format("HUD ENABLED (hud ok=%s: %s | fam_ui ok=%s: %s)", tostring(ok_r), tostring(res), tostring(ok_f), tostring(fres)))
            elseif flag == "0" or flag == "false" or flag == "off" then
                Config.HUD_ENABLED = false
                HudUI.destroy()
                HudFamHand.destroy()
                out("HUD DISABLED and removed from viewport.")
            else
                out(string.format("HUD_ENABLED=%s. Usage: hud_toggle <0|1>", tostring(Config.HUD_ENABLED)))
            end
        elseif subcmd == "hud_refresh" then
            HudUI.destroy()
            HudFamHand.destroy()
            local ok_r, res = HudUI.refresh()
            local ok_f, fres = HudFamHand.refresh()
            out(string.format("hud_refresh (rebuilt) -> hud ok=%s (%s) | fam_ui ok=%s (%s)",
                tostring(ok_r), tostring(res), tostring(ok_f), tostring(fres)))
        elseif subcmd == "fam_ui" then
            local mode = sliced[2] and string.lower(sliced[2]) or "toggle"
            if mode == "open" then
                local ok_o, err_o = HudFamHand.open_modal("console")
                out(string.format("fam_ui open -> ok=%s (%s)", tostring(ok_o), tostring(err_o or "ok")))
            elseif mode == "close" then
                HudFamHand.close_modal("console")
                out("fam_ui closed.")
            else
                local ok_o, err_o = HudFamHand.open_modal("console")
                if not ok_o then
                    HudFamHand.close_modal("console")
                    out(string.format("fam_ui toggle -> %s", tostring(err_o or "closed")))
                else
                    out("fam_ui opened.")
                end
            end
        elseif subcmd == "skill_effects" then
            for _, line in ipairs(FamAI.dump_skill_effects(true)) do out(line) end
        elseif subcmd == "clear" then
            clear_ipc_log()
            ipc_lines = {}
            out("Log cleared.")
        elseif subcmd == "ui_lang" or subcmd == "lang" then
            cmd_ui_lang(sliced)
        else
            out(string.format("ERR: Unknown subcommand '%s'. Type 'help'.", subcmd))
        end
    end)

    if not ok then
        out("ERROR: " .. tostring(err))
    end

    if #ipc_lines > 0 then
        local f = io.open(ipc_log_path, "a")
        if f then
            f:write(table.concat(ipc_lines, "\n") .. "\n")
            f:close()
        end
    end

    ipc_lines = nil
    active_ar = nil
    return true
end

local function handle_dgr_command(full_command, parameters, ar)
    return DevConsole.execute_params(parameters, ar, full_command)
end

local function poll_ipc_file()
    local f = io.open(ipc_cmd_path, "r")
    if not f then return end
    local content = f:read("*a")
    f:close()
    os.remove(ipc_cmd_path)

    if not content or content == "" then return end

    local cmds = {}
    for line in (content .. "\n"):gmatch("([^\r\n]*)\r?\n") do
        local trimmed = line:match("^%s*(.-)%s*$")
        if trimmed and trimmed ~= "" then
            cmds[#cmds + 1] = trimmed
        end
    end

    if #cmds == 0 then return end

    for _, cmd_line in ipairs(cmds) do
        local params = split_args(cmd_line)
        DevConsole.execute_params(params, nil, cmd_line)
    end
end

-- Expose global helper for UE4SS Lua Debugger REPL as well: dgr("state")
_G.dgr = function(cmdline)
    local s = tostring(cmdline or "help")
    ExecuteInGameThreadWithDelay(1, function()
        DevConsole.execute_params(split_args(s), nil, "dgr " .. s)
    end)
end

function DevConsole.log_external(msg)
    local s = tostring(msg)
    if ipc_lines then
        ipc_lines[#ipc_lines + 1] = s
    else
        append_ipc_log(s)
    end
end

function DevConsole.init()
    if is_registered then return end
    is_registered = true

    -- Clear stale command file on load and log ready banner to IPC log
    pcall(os.remove, ipc_cmd_path)
    append_ipc_log(string.format("[DGR-HardMode v%s] Lua IPC bridge ready. Type 'help' or press buttons.", Config.MOD_VERSION))

    -- Route FamAI / FamHand / PlayerRules / TurnManager / CustomCards / HudUI logs into DGRConsole live log
    FamAI.set_logger(DevConsole.log_external)
    PlayerRules.set_logger(DevConsole.log_external)
    TurnManager.set_logger(DevConsole.log_external)
    CustomCards.set_logger(DevConsole.log_external)
    HudUI.set_logger(DevConsole.log_external)
    HudFamHand.set_logger(DevConsole.log_external)

    -- Pure GameThread IPC poll every 120ms (NO LoopAsync / NO m_async_lua cross-thread Lua stack race!)
    LoopInGameThreadWithDelay(120, function()
        pcall(poll_ipc_file)
        return false
    end)

    -- Keep native console command handler for convenience if used via UE4SS
    RegisterConsoleCommandHandler("dgr", handle_dgr_command)
    Helpers.log("[DGR-HardMode] Lua IPC bridge initialized (DGRConsole.exe compatible, zero game input lock).")
end

return DevConsole
