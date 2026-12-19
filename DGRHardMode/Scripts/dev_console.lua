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
    prog:SetCoin(ival)
    out(string.format("Set coins = %d", ival))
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
            for _, line in ipairs(FamAI.get_hook_status()) do out(line) end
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
                    out(string.format("Gave Fam %s (%s). Hand=%d/%d",
                        FamHand.skill_name(math.floor(sid)), FamHand.rank_label(math.floor(rk)), #FamHand.cards, Config.FAM_MAX_HAND))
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

    ExecuteInGameThread(function()
        for _, cmd_line in ipairs(cmds) do
            local params = split_args(cmd_line)
            DevConsole.execute_params(params, nil, cmd_line)
        end
    end)
end

-- Expose global helper for UE4SS Lua Debugger REPL as well: dgr("state")
_G.dgr = function(cmdline)
    local s = tostring(cmdline or "help")
    ExecuteInGameThread(function()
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

    -- Route FamAI / FamHand logs directly into DGRConsole live log
    FamAI.set_logger(DevConsole.log_external)

    -- Poll IPC command queue every 80ms (non-blocking, game-thread safe)
    LoopAsync(80, function()
        pcall(poll_ipc_file)
        return false
    end)

    -- Keep native console command handler for convenience if used via UE4SS
    RegisterConsoleCommandHandler("dgr", handle_dgr_command)
    Helpers.log("[DGR-HardMode] Lua IPC bridge initialized (DGRConsole.exe compatible, zero game input lock).")
end

return DevConsole
