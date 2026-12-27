-- DGR-HardMode Step 2B: Symmetric alternating turns, glass locking, Bell mirror & empty-board Cheer skip
-- Rule: Hard mode only (TURN_MANAGER_ENABLED). Strictly EN technical logs.
-- Initiative (TZ v1.0 §1):
--   - Turn 1 of a match: Player always leads.
--   - Subsequent turns: whoever picked their glass LAST in the previous turn leads next.
-- Locking:
--   - Once a glass is picked (by Player or Fam), it is locked for the rest of the turn
--     (bSelectableByScript=false, unregistered from BCS_ActorSelectionSubsystem, snapshot-guarded).
-- Empty board / both Breakthrough skip:
--   - If saw_glasses_this_turn and (#GlassesOnBoard == 0 or both skipped) -> skip Cheer cleanly
--     to GA_MainGameState_DrawCard_C (NEVER RestartRoundForDraw, which resets the whole round!).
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
TurnManager.fam_forced_extra_pick = false
TurnManager.fam_bell_hit_turn = -1
TurnManager.fam_leader_ran_this_turn = false
TurnManager.in_select_glass_player = false
TurnManager.player_picks_this_turn = 0
TurnManager.player_twice_active = false
TurnManager.skip_select_glass_activated = false
TurnManager.saw_glasses_this_turn = false
TurnManager.took_glass_this_turn = false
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
            local key = Helpers.safe_name(g)
            local sel = Helpers.safe_get(g, "SelectedBy")
            local locked = TurnManager.locked_glasses[key] ~= nil
            local breaking = FamHand.breaking_glass_keys and FamHand.breaking_glass_keys[key] ~= nil
            if not Helpers.is_valid(sel) and not locked and not breaking then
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
    local all_glasses, sub = get_board_glasses()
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
            -- Ensure locked glass never silently loses SelectedBy before TakeSelectedGlass
            if not TurnManager.took_glass_this_turn and sub then
                local cur_sel = Helpers.safe_get(g, "SelectedBy")
                if not Helpers.is_valid(cur_sel) then
                    local owner_actor = Helpers.safe_get(sub, owner == "player" and "Player" or "Bartender")
                    if Helpers.is_valid(owner_actor) then
                        in_select_guard = true
                        pcall(function() g.SelectedBy = owner_actor end)
                        in_select_guard = false
                        log(string.format("RESTORED SelectedBy on locked glass %s -> %s [%s]",
                            short_name(g), owner, tostring(reason)))
                    end
                end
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
    TurnManager.fam_forced_extra_pick = false
    TurnManager.fam_bell_hit_turn = -1
    TurnManager.fam_leader_ran_this_turn = false
    TurnManager.in_select_glass_player = false
    TurnManager.player_picks_this_turn = 0
    TurnManager.player_twice_active = false
    TurnManager.skip_select_glass_activated = false
    TurnManager.saw_glasses_this_turn = false
    TurnManager.took_glass_this_turn = false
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

function TurnManager.preview_next_leader()
    if TurnManager.forced_next_leader then
        return TurnManager.forced_next_leader
    end
    local sub = Helpers.get_main_game_subsystem()
    local cur_turn = sub and tonumber(Helpers.safe_get(sub, "CurrentTurn")) or nil
    if cur_turn ~= nil and cur_turn <= 1 and TurnManager.last_picker == nil then
        return "player"
    end
    if TurnManager.last_picker == "fam" then
        return "fam"
    elseif TurnManager.last_picker == "player" then
        return "player"
    end
    if TurnManager.turn_seq == 0 then
        return "player"
    end
    return TurnManager.leader or "player"
end

function TurnManager.on_new_turn()
    local sub = Helpers.get_main_game_subsystem()
    if not sub then return end
    local rnd = sync_round_state(sub)

    local prev_last = TurnManager.last_picker
    local cur_turn = tonumber(Helpers.safe_get(sub, "CurrentTurn"))
    TurnManager.turn_seq = TurnManager.turn_seq + 1

    if TurnManager.forced_next_leader then
        TurnManager.leader = TurnManager.forced_next_leader
        TurnManager.forced_next_leader = nil
    elseif TurnManager.turn_seq == 1 or (cur_turn ~= nil and cur_turn <= 1 and prev_last == nil) then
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
    TurnManager.fam_forced_extra_pick = false
    TurnManager.fam_leader_ran_this_turn = false
    TurnManager.in_select_glass_player = false
    TurnManager.player_picks_this_turn = 0
    TurnManager.player_twice_active = false
    TurnManager.skip_select_glass_activated = false
    TurnManager.saw_glasses_this_turn = false
    TurnManager.took_glass_this_turn = false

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

local DRAW_CARD_STATE_PATH = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_DrawCard.GA_MainGameState_DrawCard_C"

function TurnManager.check_empty_board(reason, active_ability)
    if not is_allowed_now() then return false end
    if reason == "Cheer" or TurnManager.took_glass_this_turn then return false end
    if not TurnManager.saw_glasses_this_turn then return false end
    if TurnManager.turn_seq <= 0 then return false end
    if TurnManager.empty_board_skipped_turn == TurnManager.turn_seq then return false end

    local all_glasses, sub = get_board_glasses()
    if not sub then return false end
    -- Also skip Cheer if neither Player nor Fam selected any glass (e.g. both used Breakthrough)
    local any_selected = false
    for _, g in ipairs(all_glasses) do
        if Helpers.is_valid(Helpers.safe_get(g, "SelectedBy")) then
            any_selected = true
            break
        end
    end
    local both_skipped = (reason == "SelectedGlassBoth" or reason == "Cheer")
        and FamHand.skip_fam_drink_this_turn
        and (not any_selected)
    if #all_glasses > 0 and not both_skipped then return false end

    TurnManager.empty_board_skipped_turn = TurnManager.turn_seq
    log(string.format("%s detected [%s] (Turn#%d Round %d) -> skipping Cheer cleanly to DrawCard (keeping current round & alcohol)!",
        both_skipped and "BOTH SKIPPED (0 selected glasses)" or "EMPTY BOARD",
        tostring(reason), TurnManager.turn_seq, TurnManager.round_number))
    UIHooks.emit("cheer_skipped_draw", {
        round = TurnManager.round_number,
        turn_seq = TurnManager.turn_seq,
        reason = tostring(reason),
    })

    local ab = unwrap_val(active_ability)
    -- Advance to GA_MainGameState_DrawCard_C on next frame (preserving round, alcohol & hands).
    -- Never call sub:RestartRoundForDraw(), which reloads the entire round from 0 alcohol!
    ExecuteInGameThreadAfterFrames(1, function()
        local cur_sub = Helpers.get_main_game_subsystem() or sub
        if cur_sub and Helpers.is_valid(cur_sub) then
            pcall(function() cur_sub:ReturnPlayerDrinksToDeck() end)
        end
        local transitioned = false
        if ab and Helpers.is_valid(ab) and reason == "SelectedGlassBoth" then
            local ok_t, err_t = pcall(function() ab:TransitionToNextState() end)
            if ok_t then
                transitioned = true
                log("Transitioned SelectedGlassBoth -> NextState (DrawCard) cleanly.")
            else
                log("WARN: SelectedGlassBoth:TransitionToNextState failed: " .. tostring(err_t))
            end
        end
        if not transitioned and cur_sub and Helpers.is_valid(cur_sub) then
            local dc_cls = nil
            pcall(function() dc_cls = StaticFindObject(DRAW_CARD_STATE_PATH) end)
            if not Helpers.is_valid(dc_cls) then
                pcall(function() dc_cls = LoadAsset(DRAW_CARD_STATE_PATH) end)
            end
            local lib = nil
            pcall(function() lib = StaticFindObject("/Script/Bacchus.Default__BCS_AbilitySystemFunctionLibrary") end)
            if Helpers.is_valid(dc_cls) and Helpers.is_valid(lib) then
                local ok_dc, err_dc = pcall(function()
                    lib:GiveAbilityAndActivateOnceOnDirector(cur_sub, dc_cls, {})
                end)
                if ok_dc then
                    transitioned = true
                    log("Activated GA_MainGameState_DrawCard_C directly via AbilitySystemFunctionLibrary.")
                else
                    log("ERR: GiveAbilityAndActivateOnceOnDirector(DrawCard) failed: " .. tostring(err_dc))
                end
            else
                log(string.format("ERR: Cannot advance to DrawCard (dc_cls=%s, lib=%s)",
                    tostring(Helpers.is_valid(dc_cls)), tostring(Helpers.is_valid(lib))))
            end
        end
    end)
    return true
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
        ExecuteInGameThreadWithDelay(150, function()
            TurnManager.reapply_locks("FamLocked+150ms")
            PlayerRules.refresh_seals("TurnManager:FamLocked+150ms")
        end)
    end
end

local function is_fam_actor(actor, sub)
    if not Helpers.is_valid(actor) then return false end
    local sub_obj = sub or Helpers.get_main_game_subsystem()
    local fam = sub_obj and Helpers.safe_get(sub_obj, "Bartender")
    local aname = Helpers.safe_name(actor)
    if Helpers.is_valid(fam) and aname == Helpers.safe_name(fam) then
        return true
    end
    return aname:find("BP_BT", 1, true) ~= nil or aname:find("Bartender", 1, true) ~= nil
end

local function is_player_actor(actor, sub)
    if not Helpers.is_valid(actor) then return false end
    local sub_obj = sub or Helpers.get_main_game_subsystem()
    local pl = sub_obj and Helpers.safe_get(sub_obj, "Player")
    local aname = Helpers.safe_name(actor)
    if Helpers.is_valid(pl) and aname == Helpers.safe_name(pl) then
        return true
    end
    return aname:find("Player", 1, true) ~= nil
end

local function force_deselect_glass(glass)
    in_select_guard = true
    pcall(function() glass:Deselect() end)
    if Helpers.is_valid(Helpers.safe_get(glass, "SelectedBy")) then
        pcall(function() glass.SelectedBy = nil end)
    end
    in_select_guard = false
end

local function count_fam_locked_glasses()
    local n = 0
    for _, _ in pairs(TurnManager.fam_locked_glass_keys) do
        n = n + 1
    end
    return n
end

function TurnManager.player_max_picks_this_turn()
    if TurnManager.player_twice_active
        or FamHand.bell_applied_this_turn
        or ((PlayerRules.used_this_turn[Config.SKILL_IDS.DOUBLE_FIST] or 0) > 0) then
        return 2
    end
    return 1
end

local function should_suppress_vanilla_fam_select()
    if FamHand.skip_fam_drink_this_turn then
        return true, "FamBreakthroughSkip"
    end
    if TurnManager.fam_already_picked then
        if TurnManager.fam_forced_extra_pick and count_fam_locked_glasses() < 2 then
            return false, nil
        end
        return true, "FamAlreadyLockedLeaderGlass"
    end
    return false, nil
end

local function freeze_remaining_unselected_glasses(reason)
    local all_glasses = get_board_glasses()
    local sel_sub = get_selection_subsystem()
    for _, g in ipairs(all_glasses) do
        if Helpers.is_valid(g) then
            local key = Helpers.safe_name(g)
            if not TurnManager.locked_glasses[key] and not Helpers.is_valid(Helpers.safe_get(g, "SelectedBy")) then
                pcall(function() g.bSelectableByScript = false end)
                if sel_sub then
                    pcall(function() sel_sub:UnregisterSelectableActor(g) end)
                end
            end
        end
    end
end

local function ensure_skip_select_glass(sub, reason)
    if TurnManager.skip_select_glass_activated or FamHand.skip_select_glass_activated then
        TurnManager.skip_select_glass_activated = true
        return
    end
    local ok_skip, why = Helpers.activate_skip_select_glass_on_director(sub)
    if ok_skip then
        TurnManager.skip_select_glass_activated = true
        FamHand.skip_select_glass_activated = true
        log(string.format("Activated GA_SkillEffect_SkipSelectGlass_C [%s] (prevents <2 selected bounce-back to SelectGlassPlayer).", tostring(reason)))
    else
        log(string.format("WARN: activate_skip_select_glass_on_director [%s] failed: %s", tostring(reason), tostring(why)))
    end
end

local function on_glass_selected(glass_param, selector_param)
    if in_select_guard then return end
    if not is_allowed_now() then return end

    local glass = unwrap_val(glass_param)
    local selector = unwrap_val(selector_param)
    if not Helpers.is_valid(glass) or not Helpers.is_valid(selector) then return end

    local sub = Helpers.get_main_game_subsystem()
    local who = nil
    if is_player_actor(selector, sub) then
        who = "player"
    elseif is_fam_actor(selector, sub) then
        who = "fam"
    end
    if not who then return end

    local key = Helpers.safe_name(glass)
    local existing_owner = TurnManager.locked_glasses[key]

    -- Guard 0: Reject picking a glass currently playing Breakthrough shatter animation
    if FamHand.breaking_glass_keys and FamHand.breaking_glass_keys[key] then
        force_deselect_glass(glass)
        log(string.format("REJECT %s select on BREAKING glass %s.", who, short_name(glass)))
        return
    end

    -- Guard 0b: Fam used Breakthrough -> she skips drinking entirely (deselect so 2nd glass stays untouched & Cheer shows no Fam bottle!)
    if who == "fam" and FamHand.skip_fam_drink_this_turn then
        force_deselect_glass(glass)
        log(string.format("DESELECT Fam select on %s (Breakthrough skip -> glass stays untouched, 0 drinks for Fam).", short_name(glass)))
        return
    end

    -- Guard 0c: Ignore duplicate re-select of an already-locked glass by the same owner (prevents overwriting last_picker!)
    if existing_owner == who then
        return
    end

    -- Guard 3 (MUST run BEFORE Guard 1b!): Reject picking opponent's locked glass
    -- without EVER wiping the opponent's SelectedBy (which would drop IsSelectedByPlayerAndBartender below 2!).
    if existing_owner and existing_owner ~= who then
        local orig = sub and Helpers.safe_get(sub, existing_owner == "player" and "Player" or "Bartender")
        in_select_guard = true
        pcall(function() glass:Deselect() end)
        if Helpers.is_valid(orig) then
            pcall(function() glass:Select(orig) end)
            if not Helpers.is_valid(Helpers.safe_get(glass, "SelectedBy")) then
                pcall(function() glass.SelectedBy = orig end)
            end
        end
        in_select_guard = false
        log(string.format("REJECT %s select on LOCKED glass %s (owned by %s, preserved owner).", who, short_name(glass), existing_owner))
        return
    end

    -- Guard 1: Ignore trick-card targeting calls to ABCS_Glass:Select(Player) before SelectGlassPlayer starts
    if who == "player" and not TurnManager.in_select_glass_player and not existing_owner then
        log(string.format("Ignored trick-target Select (not in SelectGlassPlayer): player -> %s", short_name(glass)))
        return
    end

    -- Guard 1b: Enforce Player's max glass picks this turn (1 normally, 2 with Double-Fist or Fam's Bell HIT)
    if who == "player" then
        local max_p = TurnManager.player_max_picks_this_turn()
        if TurnManager.player_picks_this_turn >= max_p then
            force_deselect_glass(glass)
            log(string.format("REJECT extra Player select on %s (Player already picked %d/%d glass(es) this turn).",
                short_name(glass), TurnManager.player_picks_this_turn, max_p))
            return
        end
    end

    -- Guard 2: Fam already picked & locked her glass(es) as leader; allow 1 extra ONLY if Player's Bell of Confusion hit!
    if who == "fam" and TurnManager.fam_already_picked and not TurnManager.fam_locked_glass_keys[key] then
        if TurnManager.fam_forced_extra_pick and count_fam_locked_glasses() < 2 then
            TurnManager.fam_locked_glass_keys[key] = true
            TurnManager.lock_glass(glass, "fam")
            TurnManager.pick_order[#TurnManager.pick_order + 1] = "fam"
            log(string.format("FAM EXTRA PICK allowed [Bell of Confusion]: %s (%d/2).",
                short_name(glass), count_fam_locked_glasses()))
            return
        end
        force_deselect_glass(glass)
        log(string.format("REJECT extra Fam select on %s (Fam already locked leader glass(es)).", short_name(glass)))
        return
    end

    TurnManager.lock_glass(glass, who)
    TurnManager.last_picker = who
    TurnManager.pick_order[#TurnManager.pick_order + 1] = who
    if who == "player" then
        TurnManager.player_picks_this_turn = TurnManager.player_picks_this_turn + 1
        local max_p = TurnManager.player_max_picks_this_turn()
        log(string.format("PICK recorded: player -> %s (%d/%d, last_picker=player)",
            short_name(glass), TurnManager.player_picks_this_turn, max_p))
        if FamHand.bell_applied_this_turn and TurnManager.player_picks_this_turn == 1 and max_p >= 2 then
            UIHooks.emit("player_bell_one_more", { picks = 1, max_picks = max_p })
        elseif TurnManager.player_picks_this_turn >= max_p then
            UIHooks.emit("player_bell_dismiss", { reason = "quota_done" })
        end
        if TurnManager.player_picks_this_turn >= max_p then
            TurnManager.in_select_glass_player = false
            -- If Fam already played Breakthrough as Leader (0 Fam glasses), prevent SelectGlassBartender
            -- from bouncing back to SelectGlassPlayer due to IsSelectedByPlayerAndBartender() seeing <2!
            if FamHand.skip_fam_drink_this_turn then
                freeze_remaining_unselected_glasses("PlayerQuotaDone+FamBreakthrough")
                ensure_skip_select_glass(sub, "PlayerQuotaDone+FamBreakthrough")
            end
        end
    else
        log(string.format("PICK recorded: %s -> %s (last_picker=%s)", who, short_name(glass), who))
    end
end

-- Fallback & anti-extra-pick scanner: GA_Fam_SelectGlass does not always call ABCS_Glass:Select!
-- Also uses object identity vs sub.Bartender because Fam's class is BP_BT0000_C (no "Bartender" in GetFullName!).
function TurnManager.sync_fam_glasses(reason)
    if not is_allowed_now() then return end
    local all_glasses, sub = get_board_glasses()
    for _, g in ipairs(all_glasses) do
        local sel = Helpers.safe_get(g, "SelectedBy")
        if Helpers.is_valid(sel) then
            local key = Helpers.safe_name(g)
            if is_fam_actor(sel, sub) then
                if FamHand.skip_fam_drink_this_turn then
                    force_deselect_glass(g)
                    log(string.format("DESELECT Fam glass [%s]: %s (Breakthrough skip -> glass stays untouched, 0 drinks for Fam).",
                        tostring(reason), short_name(g)))
                elseif TurnManager.fam_already_picked and not TurnManager.fam_locked_glass_keys[key] then
                    if TurnManager.fam_forced_extra_pick and count_fam_locked_glasses() < 2 then
                        TurnManager.fam_locked_glass_keys[key] = true
                        TurnManager.lock_glass(g, "fam")
                        TurnManager.pick_order[#TurnManager.pick_order + 1] = "fam"
                        log(string.format("FAM EXTRA PICK synced [%s, Bell of Confusion]: %s (%d/2).",
                            tostring(reason), short_name(g), count_fam_locked_glasses()))
                    else
                        force_deselect_glass(g)
                        log(string.format("REJECT extra Fam glass [%s]: %s (Fam already locked leader glass(es)).",
                            tostring(reason), short_name(g)))
                    end
                elseif not TurnManager.locked_glasses[key] then
                    TurnManager.lock_glass(g, "fam")
                    TurnManager.last_picker = "fam"
                    TurnManager.pick_order[#TurnManager.pick_order + 1] = "fam"
                    log(string.format("FAM PICK synced [%s]: %s (last_picker=fam)", tostring(reason), short_name(g)))
                end
            elseif is_player_actor(sel, sub) and not TurnManager.locked_glasses[key] then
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
            "TM_TakeSelectedGlass",
            "/Script/Bacchus.BCS_GlassPlacementHandler:TakeSelectedGlass",
            function()
                if not is_allowed_now() then return end
                FamAI.flush_breaking_glasses("PreTakeSelectedGlass")
                TurnManager.sync_fam_glasses("PreTakeSelectedGlass")
                TurnManager.took_glass_this_turn = true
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
                ExecuteInGameThreadWithDelay(600, function()
                    TurnManager.run_fam_leader_phase("SelectTrickCard:Activate+600ms")
                end)
            end,
        },
        {
            key = "TM_SelectTrickCard_EndMovie",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectTrickCard.GA_MainGameState_SelectTrickCard_C:On End Skill Item Movie",
            pre = function() end,
            post = function()
                if not is_allowed_now() then return end
                ExecuteInGameThreadWithDelay(120, function()
                    TurnManager.reapply_locks("EndSkillMovie+120ms")
                    TurnManager.check_empty_board("player_end_skill_movie")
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
                if TurnManager.check_empty_board("SelectGlassPlayer") then return end
                local all_g, sub = get_board_glasses()
                local free_g = TurnManager.get_unlocked_glasses(all_g)
                local max_p = TurnManager.player_max_picks_this_turn()
                if TurnManager.player_picks_this_turn >= max_p or #free_g == 0 then
                    TurnManager.in_select_glass_player = false
                    TurnManager.reapply_locks("SelectGlassPlayerReentry")
                    freeze_remaining_unselected_glasses("SelectGlassPlayerReentryBlocked")
                    if FamHand.skip_fam_drink_this_turn or TurnManager.fam_already_picked or (#free_g == 0 and TurnManager.player_picks_this_turn >= 1) then
                        ensure_skip_select_glass(sub, "SelectGlassPlayerReentry")
                    end
                    local sel_cnt = 0
                    for _, g in ipairs(all_g) do
                        if Helpers.is_valid(Helpers.safe_get(g, "SelectedBy")) then sel_cnt = sel_cnt + 1 end
                    end
                    log(string.format("Blocked SelectGlassPlayer re-entry (picked=%d/%d, free=%d/%d, selCount=%d) -> forcing advance to Cheer.",
                        TurnManager.player_picks_this_turn, max_p, #free_g, #all_g, sel_cnt))
                    return
                end
                TurnManager.in_select_glass_player = true
                TurnManager.reapply_locks("SelectGlassPlayer")
                ExecuteInGameThreadWithDelay(100, function()
                    TurnManager.reapply_locks("SelectGlassPlayer+100ms")
                end)
            end,
        },
        {
            key = "TM_Fam_SelectGlass_Fn",
            path = "/Game/Bacchus/Gameplay/Character/Fam/Ability/GA_Fam_SelectGlass.GA_Fam_SelectGlass_C:Select",
            pre = function(self)
                if not is_allowed_now() then return end
                TurnManager.in_select_glass_player = false
                TurnManager._saved_fam_algo = nil
                TurnManager._suppressed_fam_select = false
                local suppress, why = should_suppress_vanilla_fam_select()
                if suppress then
                    TurnManager._suppressed_fam_select = true
                    local ga = unwrap_val(self)
                    if Helpers.is_valid(ga) then
                        TurnManager._saved_fam_algo = Helpers.safe_get(ga, "Select Algorithm")
                        pcall(function() ga["Select Algorithm"] = nil end)
                    end
                    -- Also block bSelectableByScript on remaining free glasses so BP_Glass_C:CanSelect()
                    -- returns false (zero Flipbook Selected / SelectGlass SE / HideAfterPick on untouched glass!)
                    freeze_remaining_unselected_glasses("SuppressVanillaFamSelect:" .. tostring(why))
                    log(string.format("Suppressed vanilla GA_Fam_SelectGlass:Select (%s) -> untouched glass stays idle on table.", tostring(why)))
                end
            end,
            post = function(self)
                if not is_allowed_now() then return end
                if TurnManager._suppressed_fam_select then
                    local ga = unwrap_val(self)
                    if Helpers.is_valid(ga) and Helpers.is_valid(TurnManager._saved_fam_algo) then
                        pcall(function() ga["Select Algorithm"] = TurnManager._saved_fam_algo end)
                    end
                    TurnManager._saved_fam_algo = nil
                    TurnManager._suppressed_fam_select = false
                end
                TurnManager.sync_fam_glasses("GA_Fam_SelectGlass:Select")
            end,
        },
        {
            key = "TM_Fam_SelectGlass_Finish",
            path = "/Game/Bacchus/Gameplay/Character/Fam/Ability/GA_Fam_SelectGlass.GA_Fam_SelectGlass_C:OnFinish_7256BA67498F20B43B33E483222479BB",
            pre = function() end,
            post = function()
                if not is_allowed_now() then return end
                TurnManager.sync_fam_glasses("GA_Fam_SelectGlass:OnFinish")
            end,
        },
        {
            key = "TM_SelectGlassBartender",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectGlassBartender.GA_MainGameState_SelectGlassBartender_C:K2_ActivateAbility",
            pre = function()
                if not is_allowed_now() then return end
                TurnManager.in_select_glass_player = false
                TurnManager.check_empty_board("SelectGlassBartender")
            end,
        },
        {
            key = "TM_SelectedGlassBoth",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectedGlassBoth.GA_MainGameState_SelectedGlassBoth_C:K2_ActivateAbility",
            pre = function(self_param)
                if not is_allowed_now() then return end
                TurnManager.in_select_glass_player = false
                FamAI.flush_breaking_glasses("SelectedGlassBoth")
                TurnManager.sync_fam_glasses("SelectedGlassBoth")
                TurnManager.check_empty_board("SelectedGlassBoth", self_param)
            end,
        },
        {
            key = "TM_SelectGlassTwice_Player",
            path = "/Game/Bacchus/Gameplay/MainGame/SkillItem/Skill/Ability/GA_SkillEffect_SelectGlassTwice.GA_SkillEffect_SelectGlassTwice_C:K2_ActivateAbility",
            pre = function()
                if not is_allowed_now() then return end
                TurnManager.player_twice_active = true
                log("GA_SkillEffect_SelectGlassTwice_C activated -> Player max glass picks this turn = 2.")
            end,
        },
        {
            key = "TM_SelectGlassTwice_Fam",
            path = "/Game/Bacchus/Gameplay/MainGame/SkillItem/Skill/Ability/GA_SkillEffect_SelectGlassTwice_Fam.GA_SkillEffect_SelectGlassTwice_Fam_C:K2_ActivateAbility",
            pre = function()
                if not is_allowed_now() then return end
                if not FamHand.double_fist_active_this_turn
                    and (PlayerRules.used_this_turn[Config.SKILL_IDS.BELL_OF_CONFUSION] or 0) > 0 then
                    TurnManager.fam_forced_extra_pick = true
                    TurnManager.fam_bell_hit_turn = TurnManager.turn_seq
                    log("[PLAYER-RNG] Bell of Confusion (ID=5) -> HIT! (triggered GA_SkillEffect_SelectGlassTwice_Fam_C -> Fam must pick 2 glasses)")
                end
            end,
        },
        {
            key = "TM_Cheer",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_Cheer.GA_MainGameState_Cheer_C:K2_ActivateAbilityFromEvent",
            pre = function()
                if not is_allowed_now() then return end
                TurnManager.in_select_glass_player = false
                FamAI.flush_breaking_glasses("Cheer")
                -- Log Player Bell of Confusion miss if it was used this turn without firing SelectGlassTwice_Fam
                if (PlayerRules.used_this_turn[Config.SKILL_IDS.BELL_OF_CONFUSION] or 0) > 0
                    and TurnManager.fam_bell_hit_turn ~= TurnManager.turn_seq then
                    log("[PLAYER-RNG] Bell of Confusion (ID=5) -> MISSED (did not trigger SelectGlassTwice_Fam)")
                end
                -- Never call check_empty_board("Cheer"): TakeSelectedGlass already removed
                -- the picked glasses from GlassesOnBoard before Cheer activates!
                if FamHand.skip_fam_drink_this_turn then
                    log("Cheer activated with Fam Breakthrough skip active -> 0 Fam glasses selected (no Fam bottle/drink).")
                end
            end,
        },
        {
            key = "TM_OnEndMainGame_ClearPreview",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_BustBartender.GA_MainGameState_BustBartender_C:K2_ActivateAbility",
            pre = function()
                TurnManager.last_picker = nil
                TurnManager.leader = "player"
            end,
        },
        {
            key = "TM_BustPlayer_Reset",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_BustPlayer.GA_MainGameState_BustPlayer_C:K2_ActivateAbility",
            pre = function()
                TurnManager.last_picker = nil
                TurnManager.leader = "player"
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
            ExecuteInGameThreadWithDelay(500, function()
                TurnManager.try_attach_bp_hooks()
            end)
        end)
    end)

    local retry_handle = nil
    retry_handle = LoopInGameThreadWithDelay(1500, function()
        if all_bp_hooked then
            if retry_handle then pcall(CancelDelayedAction, retry_handle) end
            return true
        end
        TurnManager.try_attach_bp_hooks()
        return false
    end)

    log("Step 2B TurnManager initialized (Hard mode only, alternating turns, glass locking, Bell mirror, empty-board Cheer skip).")
end

return TurnManager
