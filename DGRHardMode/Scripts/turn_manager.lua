-- DGR-HardMode Step 2B: Symmetric alternating turns, glass locking, Bell mirror & empty-board Cheer skip
-- Rule: Hard mode only (TURN_MANAGER_ENABLED). Strictly EN technical logs.
-- Initiative (TZ v1.0 §1):
--   - Turn 1 of a match: Player always leads.
--   - Subsequent turns: whoever picked their glass LAST in the previous turn leads next.
-- Locking:
--   - Once a glass is picked (by Player or Fam), it is locked for the rest of the turn
--     (bSelectableByScript=false, unregistered from BCS_ActorSelectionSubsystem, snapshot-guarded).
-- Empty board after Breakthrough:
--   - If saw_glasses_this_turn and #GlassesOnBoard == 0 -> skip Cheer! via RestartRoundForDraw().
local Config = require("config")
local Helpers = require("helpers")
local UIHooks = require("ui_hooks")
local FamHand = require("fam_hand")
local FamAI = require("fam_ai")
local PlayerRules = require("player_rules")

local TurnManager = {}

TurnManager.round_number = 0
TurnManager.turn_seq = 0
TurnManager.leader = "player"              -- "player" | "fam"
TurnManager.forced_next_leader = nil       -- nil | "player" | "fam" (testing override)
TurnManager.last_picker = nil              -- "player" | "fam"
TurnManager.pick_order = {}                -- array of "player" | "fam"
TurnManager.locked_glasses = {}            -- [glass_fullname] = "player" | "fam"
TurnManager.locked_snapshots = {}          -- [glass_fullname] = { drink_data, mult }
TurnManager.fam_locked_glass_keys = {}     -- [glass_fullname] = true
TurnManager.fam_already_picked = false
TurnManager.fam_leader_ran_this_turn = false
TurnManager.in_select_glass_player = false
TurnManager.saw_glasses_this_turn = false
TurnManager.empty_board_skipped_turn = -1

local logger_fn = nil
local hooked = {}
local bp_hook_targets = {}
local initialized = false
local native_hooks_registered = false
local all_bp_hooked = false
local in_select_guard = false

function TurnManager.set_logger(fn)
    logger_fn = fn
end

local function log(msg)
    local s = "[TURN-MGR] " .. tostring(msg)
    Helpers.log(s)
    if logger_fn then
        pcall(logger_fn, s)
    end
end

local function short_name(obj_or_str)
    local s = type(obj_or_str) == "string" and obj_or_str or Helpers.safe_name(obj_or_str)
    return s:match("([^.]+)$") or s
end

local function unwrap_val(v)
    if type(v) == "userdata" then
        local ok, inner = pcall(function() return v:get() end)
        if ok then return inner end
    end
    return v
end

local function is_allowed_now()
    if not Config.TURN_MANAGER_ENABLED then return false, "TURN_MANAGER_ENABLED=false" end
    if Config.HARD_MODE_ONLY and not Helpers.is_hard_mode_active() then
        return false, "not Hard difficulty"
    end
    return true, "ok"
end

local function get_selection_subsystem()
    return Helpers.find_first_live("BCS_ActorSelectionSubsystem")
end

local function get_board_glasses()
    local sub = Helpers.get_main_game_subsystem()
    if not sub then return {}, nil, nil end
    local gph = Helpers.safe_get(sub, "GlassPlacementHandler")
    if not Helpers.is_valid(gph) then return {}, sub, nil end
    local all = Helpers.array_to_table(Helpers.safe_get(gph, "GlassesOnBoard"))
    local valid = {}
    for _, g in ipairs(all) do
        if Helpers.is_valid(g) then
            valid[#valid + 1] = g
        end
    end
    return valid, sub, gph
end

function TurnManager.is_glass_locked(glass)
    if not Helpers.is_valid(glass) then return false, nil end
    local owner = TurnManager.locked_glasses[Helpers.safe_name(glass)]
    return (owner ~= nil), owner
end

function TurnManager.get_unlocked_glasses(all_glasses)
    local out = {}
    for _, g in ipairs(all_glasses or {}) do
        if Helpers.is_valid(g) then
            local sel = Helpers.safe_get(g, "SelectedBy")
            local locked = TurnManager.locked_glasses[Helpers.safe_name(g)] ~= nil
            if not Helpers.is_valid(sel) and not locked then
                out[#out + 1] = g
            end
        end
    end
    return out
end

local function get_glass_mult(glass)
    local eff = Helpers.safe_get(glass, "EffectToDrink")
    local mult = 1.0
    if eff ~= nil then
        pcall(function()
            local m = tonumber(eff.Multiplier)
            if m and m > 0 then mult = m end
        end)
    end
    return mult
end

function TurnManager.lock_glass(glass, owner)
    if not Helpers.is_valid(glass) then return false end
    local key = Helpers.safe_name(glass)
    local is_new = (TurnManager.locked_glasses[key] == nil)
    TurnManager.locked_glasses[key] = owner
    if not TurnManager.locked_snapshots[key] then
        local dd = Helpers.safe_get(glass, "DrinkData")
        TurnManager.locked_snapshots[key] = {
            drink_data = dd,
            drink_data_name = Helpers.is_valid(dd) and Helpers.safe_name(dd) or nil,
            mult = get_glass_mult(glass),
        }
    end
    pcall(function() glass.bSelectableByScript = false end)
    local sel_sub = get_selection_subsystem()
    if sel_sub then
        pcall(function() sel_sub:UnregisterSelectableActor(glass) end)
    end
    if is_new then
        local gshort = short_name(glass)
        log(string.format("LOCK %s -> owner=%s (bSelectableByScript=false, unregistered)", gshort, tostring(owner)))
        UIHooks.emit("glass_locked", { glass_key = gshort, owner = owner })
    end
    return true
end

function TurnManager.reapply_locks(reason)
    if not is_allowed_now() then return end
    local all_glasses = get_board_glasses()
    if #all_glasses > 0 then
        TurnManager.saw_glasses_this_turn = true
    end
    local sel_sub = get_selection_subsystem()
    for _, g in ipairs(all_glasses) do
        local key = Helpers.safe_name(g)
        local owner = TurnManager.locked_glasses[key]
        if owner then
            pcall(function() g.bSelectableByScript = false end)
            if sel_sub then
                pcall(function() sel_sub:UnregisterSelectableActor(g) end)
            end
            local snap = TurnManager.locked_snapshots[key]
            if snap then
                local cur_dd = Helpers.safe_get(g, "DrinkData")
                local cur_dd_name = Helpers.is_valid(cur_dd) and Helpers.safe_name(cur_dd) or nil
                local cur_m = get_glass_mult(g)
                if snap.drink_data_name and cur_dd_name ~= snap.drink_data_name and Helpers.is_valid(snap.drink_data) then
                    pcall(function() g.DrinkData = snap.drink_data end)
                    log(string.format("RESTORED locked glass %s (%s) DrinkData [%s] (%s -> %s)",
                        short_name(g), owner, tostring(reason), tostring(cur_dd_name), tostring(snap.drink_data_name)))
                end
                if math.abs(cur_m - snap.mult) > 0.001 then
                    pcall(function() g.EffectToDrink = { Multiplier = snap.mult } end)
                    log(string.format("RESTORED locked glass %s (%s) Multiplier -> x%.1f [%s]", short_name(g), owner, snap.mult, tostring(reason)))
                end
            end
        end
    end
end

function TurnManager.reset_match(reason)
    TurnManager.round_number = 0
    TurnManager.turn_seq = 0
    TurnManager.leader = "player"
    TurnManager.forced_next_leader = nil
    TurnManager.last_picker = nil
    TurnManager.pick_order = {}
    TurnManager.locked_glasses = {}
    TurnManager.locked_snapshots = {}
    TurnManager.fam_locked_glass_keys = {}
    TurnManager.fam_already_picked = false
    TurnManager.fam_leader_ran_this_turn = false
    TurnManager.in_select_glass_player = false
    TurnManager.saw_glasses_this_turn = false
    TurnManager.empty_board_skipped_turn = -1
    log("Match state reset (" .. tostring(reason or "manual") .. ").")
end

local function sync_round_state(sub)
    if not sub then sub = Helpers.get_main_game_subsystem() end
    if not sub then return TurnManager.round_number end
    local rnd = tonumber(Helpers.safe_get(sub, function(o) return o:GetCurrentRoundNumber() end))
    if not rnd or rnd <= 0 then
        local prog = Helpers.get_progress_subsystem()
        rnd = tonumber(Helpers.safe_get(prog, function(o) return o:GetCurrentRoundIndex() end)) or 1
    end
    if rnd < TurnManager.round_number then
        TurnManager.reset_match("new_match_round_dropped")
    end
    TurnManager.round_number = rnd
    return rnd
end

function TurnManager.on_new_turn()
    local sub = Helpers.get_main_game_subsystem()
    if not sub then return end
    local rnd = sync_round_state(sub)

    local prev_last = TurnManager.last_picker
    TurnManager.turn_seq = TurnManager.turn_seq + 1

    if TurnManager.forced_next_leader then
        TurnManager.leader = TurnManager.forced_next_leader
        TurnManager.forced_next_leader = nil
    elseif TurnManager.turn_seq == 1 then
        TurnManager.leader = "player"
    elseif prev_last == "fam" then
        TurnManager.leader = "fam"
    elseif prev_last == "player" then
        TurnManager.leader = "player"
    end

    TurnManager.last_picker = nil
    TurnManager.pick_order = {}
    TurnManager.locked_glasses = {}
    TurnManager.locked_snapshots = {}
    TurnManager.fam_locked_glass_keys = {}
    TurnManager.fam_already_picked = false
    TurnManager.fam_leader_ran_this_turn = false
    TurnManager.in_select_glass_player = false
    TurnManager.saw_glasses_this_turn = false

    local all_glasses = get_board_glasses()
    if #all_glasses > 0 then
        TurnManager.saw_glasses_this_turn = true
    end

    log(string.format("Turn #%d (Round %d) | LEADER=%s (prev_last_picker=%s)",
        TurnManager.turn_seq, rnd, string.upper(TurnManager.leader), tostring(prev_last or "none")))
    UIHooks.emit("turn_order_changed", {
        leader = TurnManager.leader,
        round = rnd,
        turn_seq = TurnManager.turn_seq,
    })
end

function TurnManager.check_empty_board(reason)
    if not is_allowed_now() then return false end
    if not TurnManager.saw_glasses_this_turn then return false end
    if TurnManager.turn_seq <= 0 then return false end
    if TurnManager.empty_board_skipped_turn == TurnManager.turn_seq then return false end

    local all_glasses, sub = get_board_glasses()
    if not sub then return false end
    if #all_glasses > 0 then return false end

    TurnManager.empty_board_skipped_turn = TurnManager.turn_seq
    log(string.format("EMPTY BOARD detected [%s] (Turn#%d Round %d) -> skipping Cheer! Calling RestartRoundForDraw().",
        tostring(reason), TurnManager.turn_seq, TurnManager.round_number))
    UIHooks.emit("cheer_skipped_draw", {
        round = TurnManager.round_number,
        turn_seq = TurnManager.turn_seq,
        reason = tostring(reason),
    })
    local ok, err = pcall(function()
        sub:RestartRoundForDraw()
    end)
    if not ok then
        log("ERR: RestartRoundForDraw failed: " .. tostring(err))
    end
    return ok
end

-- Honest glass pick for Fam when she leads (never peeks at unknown DrinkData!)
local function pick_fam_glass(free_glasses, defensive)
    if #free_glasses == 0 then return nil end
    local waters, safe_known, unknowns, known_sorted = {}, {}, {}, {}
    for _, g in ipairs(free_glasses) do
        local info = FamHand.get_known_glass(g)
        if not info then
            unknowns[#unknowns + 1] = g
        else
            local eff_alc = info.effective_alcohol or info.alcohol or 0
            known_sorted[#known_sorted + 1] = { glass = g, alc = eff_alc }
            if info.is_water then
                waters[#waters + 1] = g
            elseif eff_alc <= 1 then
                safe_known[#safe_known + 1] = g
            end
        end
    end
    table.sort(known_sorted, function(a, b) return a.alc < b.alc end)

    if #waters > 0 then return waters[1] end
    if #safe_known > 0 then return safe_known[1] end
    if defensive then
        if #unknowns > 0 then return unknowns[math.random(1, #unknowns)] end
        if #known_sorted > 0 then return known_sorted[1].glass end
    else
        if #unknowns > 0 then return unknowns[math.random(1, #unknowns)] end
        if #known_sorted > 0 then return known_sorted[1].glass end
    end
    return free_glasses[math.random(1, #free_glasses)]
end

function TurnManager.run_fam_leader_phase(reason)
    if not is_allowed_now() then return end
    if TurnManager.leader ~= "fam" then return end
    if TurnManager.fam_leader_ran_this_turn then return end

    local all_glasses, sub = get_board_glasses()
    if not sub or #all_glasses == 0 then return end
    TurnManager.saw_glasses_this_turn = true
    TurnManager.fam_leader_ran_this_turn = true

    log(string.format("FAM LEADS Turn#%d (Round %d) [%s] -> Fam acts BEFORE player!",
        TurnManager.turn_seq, TurnManager.round_number, tostring(reason)))

    FamAI.run_turn("TurnManager:FamLeads", false, {
        is_leader = true,
        filter_free_fn = TurnManager.get_unlocked_glasses,
    })

    if TurnManager.check_empty_board("fam_leader_breakthrough") then
        return
    end

    if FamHand.skip_fam_drink_this_turn then
        log("Fam played Breakthrough as leader -> skipping her glass lock (GA_Fam_SelectGlass finishes with 0 delta).")
        PlayerRules.refresh_seals("TurnManager:FamBreakthrough")
        return
    end

    local fam = Helpers.safe_get(sub, "Bartender")
    if not Helpers.is_valid(fam) then
        log("ERR: Bartender invalid in run_fam_leader_phase.")
        return
    end

    local st = Helpers.safe_get(fam, "DrinkerStatus")
    local alc_cur = tonumber(Helpers.safe_get(st, "AlcoholCurrent")) or 0
    local alc_max = math.max(1, tonumber(Helpers.safe_get(st, "AlcoholMax")) or 1)
    local defensive = ((alc_cur / alc_max) >= Config.FAM_DEFENSIVE_PCT)

    local free = TurnManager.get_unlocked_glasses(get_board_glasses())
    local picks_needed = FamHand.double_fist_active_this_turn and 2 or 1
    if #free >= 2 and picks_needed >= #free then
        picks_needed = #free - 1
    end
    if picks_needed > #free then
        picks_needed = #free
    end

    local picked_count = 0
    for _ = 1, picks_needed do
        free = TurnManager.get_unlocked_glasses(get_board_glasses())
        local chosen = pick_fam_glass(free, defensive)
        if not chosen then break end
        local key = Helpers.safe_name(chosen)
        TurnManager.fam_locked_glass_keys[key] = true
        in_select_guard = true
        local ok_sel, sel_err = pcall(function() chosen:Select(fam) end)
        in_select_guard = false
        if ok_sel then
            TurnManager.lock_glass(chosen, "fam")
            TurnManager.last_picker = "fam"
            TurnManager.pick_order[#TurnManager.pick_order + 1] = "fam"
            picked_count = picked_count + 1
            log(string.format("FAM LEADER picked & locked %s (%d/%d).", short_name(chosen), picked_count, picks_needed))
        else
            TurnManager.fam_locked_glass_keys[key] = nil
            log("ERR: Fam leader glass:Select failed: " .. tostring(sel_err))
            break
        end
    end

    if picked_count > 0 then
        TurnManager.fam_already_picked = true
        PlayerRules.refresh_seals("TurnManager:FamLocked")
        ExecuteWithDelay(150, function()
            ExecuteInGameThread(function()
                TurnManager.reapply_locks("FamLocked+150ms")
                PlayerRules.refresh_seals("TurnManager:FamLocked+150ms")
            end)
        end)
    end
end

local function on_glass_selected(glass_param, selector_param)
    if in_select_guard then return end
    if not is_allowed_now() then return end

    local glass = unwrap_val(glass_param)
    local selector = unwrap_val(selector_param)
    if not Helpers.is_valid(glass) or not Helpers.is_valid(selector) then return end

    local sname = Helpers.safe_name(selector)
    local who = nil
    if sname:find("Player", 1, true) then
        who = "player"
    elseif sname:find("Bartender", 1, true) then
        who = "fam"
    end
    if not who then return end

    local key = Helpers.safe_name(glass)
    local existing_owner = TurnManager.locked_glasses[key]

    -- Guard 1: Ignore trick-card targeting calls to ABCS_Glass:Select(Player) before SelectGlassPlayer starts
    if who == "player" and not TurnManager.in_select_glass_player and not existing_owner then
        log(string.format("Ignored trick-target Select (not in SelectGlassPlayer): player -> %s", short_name(glass)))
        return
    end

    -- Guard 2: Fam already picked & locked her glass(es) as leader; reject extra pick from vanilla GA_Fam_SelectGlass
    if who == "fam" and TurnManager.fam_already_picked and not TurnManager.fam_locked_glass_keys[key] then
        in_select_guard = true
        pcall(function() glass:Deselect() end)
        in_select_guard = false
        log(string.format("REJECT extra Fam select on %s (Fam already locked leader glass(es)).", short_name(glass)))
        return
    end

    -- Guard 3: Reject picking opponent's locked glass
    if existing_owner and existing_owner ~= who then
        local sub = Helpers.get_main_game_subsystem()
        local orig = sub and Helpers.safe_get(sub, existing_owner == "player" and "Player" or "Bartender")
        in_select_guard = true
        pcall(function() glass:Deselect() end)
        if Helpers.is_valid(orig) then
            pcall(function() glass:Select(orig) end)
        end
        in_select_guard = false
        log(string.format("REJECT %s select on LOCKED glass %s (owned by %s).", who, short_name(glass), existing_owner))
        return
    end

    TurnManager.lock_glass(glass, who)
    if who == "fam" and FamHand.skip_fam_drink_this_turn then
        log(string.format("FAM dummy pick recorded (%s) -> skipped for last_picker (Breakthrough).", short_name(glass)))
        return
    end
    TurnManager.last_picker = who
    TurnManager.pick_order[#TurnManager.pick_order + 1] = who
    log(string.format("PICK recorded: %s -> %s (last_picker=%s)", who, short_name(glass), who))
end

-- Fallback & anti-extra-pick scanner: GA_Fam_SelectGlass does not always call ABCS_Glass:Select!
function TurnManager.sync_fam_glasses(reason)
    if not is_allowed_now() then return end
    local all_glasses = get_board_glasses()
    for _, g in ipairs(all_glasses) do
        local sel = Helpers.safe_get(g, "SelectedBy")
        if Helpers.is_valid(sel) then
            local sn = Helpers.safe_name(sel)
            local key = Helpers.safe_name(g)
            if sn:find("Bartender", 1, true) then
                if TurnManager.fam_already_picked and not TurnManager.fam_locked_glass_keys[key] then
                    in_select_guard = true
                    pcall(function() g:Deselect() end)
                    in_select_guard = false
                    log(string.format("REJECT extra Fam glass [%s]: %s (Fam already locked leader glass(es)).",
                        tostring(reason), short_name(g)))
                elseif not TurnManager.locked_glasses[key] then
                    TurnManager.lock_glass(g, "fam")
                    if not FamHand.skip_fam_drink_this_turn then
                        TurnManager.last_picker = "fam"
                        TurnManager.pick_order[#TurnManager.pick_order + 1] = "fam"
                        log(string.format("FAM PICK synced [%s]: %s (last_picker=fam)", tostring(reason), short_name(g)))
                    else
                        log(string.format("FAM dummy pick synced [%s]: %s (Breakthrough skip, last_picker unchanged=%s)",
                            tostring(reason), short_name(g), tostring(TurnManager.last_picker)))
                    end
                end
            elseif sn:find("Player", 1, true) and not TurnManager.locked_glasses[key] then
                TurnManager.lock_glass(g, "player")
                if TurnManager.leader == "fam" then
                    TurnManager.last_picker = "player"
                    TurnManager.pick_order[#TurnManager.pick_order + 1] = "player"
                    log(string.format("PLAYER PICK synced [%s]: %s (last_picker=player)", tostring(reason), short_name(g)))
                end
            end
        end
    end
end

local function try_hook(key, fn_path, pre_cb, post_cb)
    if hooked[key] then return true end
    local fn_obj = nil
    pcall(function()
        fn_obj = StaticFindObject(fn_path)
    end)
    if not Helpers.is_valid(fn_obj) then
        return false
    end
    local ok, err = pcall(function()
        if post_cb then
            RegisterHook(fn_path, pre_cb or function() end, post_cb)
        else
            RegisterHook(fn_path, pre_cb)
        end
    end)
    if ok then
        hooked[key] = true
        log("HOOK attached: " .. key)
        return true
    else
        log("HOOK failed (" .. key .. "): " .. tostring(err))
        return false
    end
end

function TurnManager.try_attach_bp_hooks()
    local all_done = true
    for _, t in ipairs(bp_hook_targets) do
        if not hooked[t.key] then
            if not try_hook(t.key, t.path, t.pre, t.post) then
                all_done = false
            end
        end
    end
    all_bp_hooked = all_done
    return all_done
end

function TurnManager.get_hook_status()
    local lines = { "--- TurnManager Hook Status ---" }
    for k, v in pairs(hooked) do
        lines[#lines + 1] = string.format("  %s = %s", k, tostring(v))
    end
    for _, t in ipairs(bp_hook_targets) do
        if not hooked[t.key] then
            lines[#lines + 1] = string.format("  %s = PENDING (not loaded yet)", t.key)
        end
    end
    return lines
end

function TurnManager.format_summary()
    local all_glasses = get_board_glasses()
    local free = TurnManager.get_unlocked_glasses(all_glasses)
    local _, is_hard = Helpers.get_difficulty()
    local lines = {
        string.format("--- Turn Manager (Enabled=%s, Hard=%s, Round=%d, TurnSeq=%d) ---",
            tostring(Config.TURN_MANAGER_ENABLED), tostring(is_hard), TurnManager.round_number, TurnManager.turn_seq),
        string.format("  Leader=%s | ForcedNext=%s | LastPicker=%s | FamAlreadyPicked=%s",
            string.upper(TurnManager.leader), tostring(TurnManager.forced_next_leader or "none"),
            tostring(TurnManager.last_picker or "none"), tostring(TurnManager.fam_already_picked)),
        string.format("  PickOrder=[%s] | FreeGlasses=%d/%d | SawGlasses=%s",
            table.concat(TurnManager.pick_order, "->"), #free, #all_glasses, tostring(TurnManager.saw_glasses_this_turn)),
    }
    local lock_parts = {}
    for k, owner in pairs(TurnManager.locked_glasses) do
        lock_parts[#lock_parts + 1] = short_name(k) .. "=" .. owner
    end
    lines[#lines + 1] = "  LockedGlasses: " .. ((#lock_parts > 0) and table.concat(lock_parts, ", ") or "none")
    return lines
end

function TurnManager.init()
    if initialized then return end
    initialized = true

    PlayerRules.set_glass_locked_fn(function(g)
        local locked = TurnManager.is_glass_locked(g)
        return locked
    end)

    if not native_hooks_registered then
        native_hooks_registered = true
        try_hook(
            "Glass_Select",
            "/Script/Bacchus.BCS_Glass:Select",
            function() end,
            function(self, selector_param)
                on_glass_selected(self, selector_param)
            end
        )
        try_hook(
            "TM_OnBartenderDrinked",
            "/Script/Bacchus.BCS_MainGameSubsystem:OnBartenderDrinkedForFamRuleGauge",
            function() end,
            function()
                if not is_allowed_now() then return end
                if TurnManager.fam_already_picked then
                    -- Fam led and picked first; keep player (or fam if player skipped) as last_picker
                    return
                end
                if FamHand.skip_fam_drink_this_turn or FamHand.skipped_drink_turn_seq == FamHand.turn_seq then
                    log("FAM drank hook fired during Breakthrough skip -> last_picker unchanged (" .. tostring(TurnManager.last_picker) .. ").")
                    return
                end
                if TurnManager.last_picker ~= "fam" then
                    TurnManager.last_picker = "fam"
                    TurnManager.pick_order[#TurnManager.pick_order + 1] = "fam"
                    log("FAM PICK finalized [OnBartenderDrinked] -> last_picker=fam (next turn LEADER=FAM)")
                end
            end
        )
    end

    bp_hook_targets = {
        {
            key = "TM_ShuffleDrinksOnBoard",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_ShuffleDrinksOnBoard.GA_MainGameState_ShuffleDrinksOnBoard_C:K2_ActivateAbility",
            pre = function()
                if not is_allowed_now() then return end
                TurnManager.on_new_turn()
            end,
        },
        {
            key = "TM_SelectTrickCard_Activate",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectTrickCard.GA_MainGameState_SelectTrickCard_C:K2_ActivateAbility",
            pre = function()
                if not is_allowed_now() then return end
                TurnManager.in_select_glass_player = false
                ExecuteWithDelay(600, function()
                    ExecuteInGameThread(function()
                        TurnManager.run_fam_leader_phase("SelectTrickCard:Activate+600ms")
                    end)
                end)
            end,
        },
        {
            key = "TM_SelectTrickCard_EndMovie",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectTrickCard.GA_MainGameState_SelectTrickCard_C:On End Skill Item Movie",
            pre = function() end,
            post = function()
                if not is_allowed_now() then return end
                ExecuteWithDelay(120, function()
                    ExecuteInGameThread(function()
                        TurnManager.reapply_locks("EndSkillMovie+120ms")
                        TurnManager.check_empty_board("player_end_skill_movie")
                    end)
                end)
            end,
        },
        {
            key = "TM_SelectTrickCard_RestartV2",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectTrickCard.GA_MainGameState_SelectTrickCard_C:Restart V2",
            pre = function()
                if not is_allowed_now() then return end
                TurnManager.reapply_locks("RestartV2")
                TurnManager.check_empty_board("player_restart_v2")
            end,
        },
        {
            key = "TM_SelectGlassPlayer",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectGlassPlayer.GA_MainGameState_SelectGlassPlayer_C:K2_ActivateAbility",
            pre = function()
                if not is_allowed_now() then return end
                TurnManager.in_select_glass_player = true
                if TurnManager.check_empty_board("SelectGlassPlayer") then return end
                TurnManager.reapply_locks("SelectGlassPlayer")
                ExecuteWithDelay(100, function()
                    ExecuteInGameThread(function()
                        TurnManager.reapply_locks("SelectGlassPlayer+100ms")
                    end)
                end)
            end,
        },
        {
            key = "TM_Fam_SelectGlass_Fn",
            path = "/Game/Bacchus/Gameplay/Character/Fam/Ability/GA_Fam_SelectGlass.GA_Fam_SelectGlass_C:Select",
            pre = function() end,
            post = function()
                if not is_allowed_now() then return end
                TurnManager.sync_fam_glasses("GA_Fam_SelectGlass:Select")
            end,
        },
        {
            key = "TM_SelectGlassBartender",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectGlassBartender.GA_MainGameState_SelectGlassBartender_C:K2_ActivateAbility",
            pre = function()
                if not is_allowed_now() then return end
                TurnManager.check_empty_board("SelectGlassBartender")
            end,
        },
        {
            key = "TM_SelectedGlassBoth",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectedGlassBoth.GA_MainGameState_SelectedGlassBoth_C:K2_ActivateAbility",
            pre = function()
                if not is_allowed_now() then return end
                if TurnManager.check_empty_board("SelectedGlassBoth") then return end
                TurnManager.sync_fam_glasses("SelectedGlassBoth")
            end,
        },
        {
            key = "TM_Cheer",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_Cheer.GA_MainGameState_Cheer_C:K2_ActivateAbility",
            pre = function()
                if not is_allowed_now() then return end
                if TurnManager.check_empty_board("Cheer") then return end
                TurnManager.sync_fam_glasses("Cheer")
            end,
        },
        {
            key = "TM_Director_OnEndMainGame",
            path = "/Game/Bacchus/Gameplay/MainGame/BP_MainGameDirector.BP_MainGameDirector_C:OnEndMainGame",
            pre = function()
                TurnManager.reset_match("OnEndMainGame")
            end,
        },
    }

    TurnManager.try_attach_bp_hooks()
    pcall(function()
        RegisterHook("/Script/Engine.PlayerController:ClientRestart", function()
            ExecuteWithDelay(500, function()
                ExecuteInGameThread(function()
                    TurnManager.try_attach_bp_hooks()
                end)
            end)
        end)
    end)

    LoopAsync(1500, function()
        if all_bp_hooked then return true end
        ExecuteInGameThread(function()
            TurnManager.try_attach_bp_hooks()
        end)
        return false
    end)

    log("Step 2B TurnManager initialized (Hard mode only, alternating turns, glass locking, Bell mirror, empty-board Cheer skip).")
end

return TurnManager
