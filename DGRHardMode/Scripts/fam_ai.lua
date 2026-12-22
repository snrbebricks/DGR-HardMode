-- DGR-HardMode Stage 1 MVP: Honest Utility AI for Fam
-- Plays 1-2 cards before Fam selects her glass (vanilla turn order, Hard mode only).
-- Rule: Strictly EN technical logs. Never peeks at hidden glass data (uses FamHand.known_glasses only).
-- Visual polish is deferred; all events emit through UIHooks stubs.
local Config = require("config")
local Helpers = require("helpers")
local FamHand = require("fam_hand")
local UIHooks = require("ui_hooks")

local FamAI = {}

local logger_fn = nil
local hooked = {}
local bp_hook_targets = {}
local initialized = false
local native_hooks_registered = false

-- Demon's Blessing multiplier per rank (Rank[0..3] in asset = Lv.1..MAX -> x2, x3, x4, x5)
FamAI.bless_mult_by_rank = { 2.0, 3.0, 4.0, 5.0 }
-- Double-Fist ReduceAlcoholResultRandom chance & multiplier per rank (synced via skill_effects)
FamAI.double_fist_reduce_pct = { 0, 10, 25, 50 }
FamAI.double_fist_reduce_mult = { 1.0, 0.5, 0.5, 0.5 }
-- Breakthrough AddDrawCard chance & count of Check(ID=1) per rank (synced via skill_effects)
FamAI.breakthrough_draw_pct = { 0, 50, 100, 100 }
FamAI.breakthrough_draw_count = { 0, 1, 1, 2 }
-- Bell of Confusion SelectGlassTwice_Fam chance per rank (synced via skill_effects)
FamAI.bell_twice_pct = { 50, 70, 90, 100 }
FamAI.params_synced = false
FamAI.force_bell_next = false -- set by console 'test_bell' to guarantee Bell play & HIT on Fam's next leader turn

-- Track last known alcohol for clear delta logging in console
local prev_player_alc = nil
local prev_fam_alc = nil

function FamAI.set_logger(fn)
    logger_fn = fn
    FamHand.set_logger(fn)
    UIHooks.set_console_sink(fn)
end

local function log(msg)
    local s = "[FAM-AI] " .. tostring(msg)
    Helpers.log(s)
    if logger_fn then
        pcall(logger_fn, s)
    end
end

local function log_trick(msg)
    local s = "[FAM-AI-TRICK] " .. tostring(msg)
    Helpers.log(s)
    if logger_fn then
        pcall(logger_fn, s)
    end
end

local function is_allowed_now()
    if not Config.STAGE1_ENABLED then return false, "STAGE1_ENABLED=false" end
    if Config.HARD_MODE_ONLY and not Helpers.is_hard_mode_active() then
        return false, "not Hard difficulty"
    end
    return true, "ok"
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

local function split_glasses(all_glasses)
    local unselected = {}
    local player_selected = {}
    for _, g in ipairs(all_glasses) do
        local key = Helpers.safe_name(g)
        if not FamHand.breaking_glass_keys[key] then
            local sel = Helpers.safe_get(g, "SelectedBy")
            if Helpers.is_valid(sel) then
                player_selected[#player_selected + 1] = g
            else
                unselected[#unselected + 1] = g
            end
        end
    end
    return unselected, player_selected
end

local fx_asset_cache = {}
local HAMMER_FLIPBOOK_PATH = "/Game/Bacchus/Art/Effect/TrickEffect/Animation/PF_TRICKEFFECT_HAMMER_A.PF_TRICKEFFECT_HAMMER_A"
local SHATTER_SE_PATH = "/Game/Bacchus/Audio/SE/Trick_Breakthrough_Shatter.Trick_Breakthrough_Shatter"

local function load_fx_asset(path)
    local cached = fx_asset_cache[path]
    if cached and Helpers.is_valid(cached) then
        return cached
    end
    local obj = nil
    pcall(function() obj = StaticFindObject(path) end)
    if not Helpers.is_valid(obj) then
        pcall(function() obj = LoadAsset(path) end)
    end
    if Helpers.is_valid(obj) then
        fx_asset_cache[path] = obj
        return obj
    end
    return nil
end

function FamAI.flush_breaking_glasses(reason)
    local any_pending = false
    for _, _ in pairs(FamHand.breaking_glass_keys) do
        any_pending = true
        break
    end
    if not any_pending then return 0 end

    local _, _, gph = get_board_glasses()
    local removed = 0
    for key, glass in pairs(FamHand.breaking_glass_keys) do
        FamHand.breaking_glass_keys[key] = nil
        if Helpers.is_valid(gph) and Helpers.is_valid(glass) then
            local ok_rm = pcall(function()
                gph:RemoveGlassFromBoard(glass)
            end)
            if ok_rm then
                removed = removed + 1
            end
        end
    end
    if removed > 0 and Helpers.is_valid(gph) then
        pcall(function()
            gph:ArrangeGlassesSymmetric(1.0)
            gph:RefreshGlassSelectionNeighbors()
        end)
        log(string.format("Flushed %d breaking glass(es) [%s].", removed, tostring(reason)))
    end
    return removed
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

local function is_primitive(val)
    local t = type(val)
    return t == "number" or t == "boolean" or t == "string"
end

local function format_board_snapshot(tag, all_glasses, sub)
    local lines = {}
    local fam_skills = sub and Helpers.array_to_table(Helpers.safe_get(sub, "CurrentFamSkills")) or {}
    local fs_short = {}
    for _, fs in ipairs(fam_skills) do
        if Helpers.is_valid(fs) then
            fs_short[#fs_short + 1] = short_name(fs)
        end
    end
    local rule_str = (#fs_short > 0) and table.concat(fs_short, ",") or "none"

    local free_cnt, p_sel_cnt, f_sel_cnt = 0, 0, 0
    local g_parts = {}
    for i, g in ipairs(all_glasses) do
        if Helpers.is_valid(g) then
            local sel = Helpers.safe_get(g, "SelectedBy")
            local owner = "FREE"
            if Helpers.is_valid(sel) then
                local sn = Helpers.safe_name(sel)
                local pl_obj = sub and Helpers.safe_get(sub, "Player")
                local fam_obj = sub and Helpers.safe_get(sub, "Bartender")
                if (Helpers.is_valid(pl_obj) and sn == Helpers.safe_name(pl_obj)) or sn:find("Player", 1, true) then
                    owner = "PLAYER"
                    p_sel_cnt = p_sel_cnt + 1
                elseif (Helpers.is_valid(fam_obj) and sn == Helpers.safe_name(fam_obj)) or sn:find("BP_BT", 1, true) or sn:find("Bartender", 1, true) then
                    owner = "FAM"
                    f_sel_cnt = f_sel_cnt + 1
                else
                    owner = short_name(sel)
                end
            else
                free_cnt = free_cnt + 1
            end

            local dd = Helpers.safe_get(g, "DrinkData")
            local did = Helpers.safe_get(dd, "DrinkID")
            local dalc = Helpers.safe_get(dd, "Alcohol")
            local dsp = Helpers.safe_get(dd, "bIsSpecial")
            local eff = Helpers.safe_get(g, "EffectToDrink")
            local mult = 1.0
            if eff ~= nil then
                pcall(function()
                    local m = tonumber(eff.Multiplier)
                    if m and m > 0 then mult = m end
                end)
            end
            local known = FamHand.get_known_glass(g) ~= nil
            g_parts[#g_parts + 1] = string.format(
                "  G%d [%s] %s | REAL: ID=%s Alc=%s Sp=%s Mult=x%.1f | FamKnows=%s",
                i, owner, short_name(g),
                tostring(did), tostring(dalc), tostring(dsp), mult,
                tostring(known)
            )
        end
    end

    lines[#lines + 1] = string.format(
        "[BOARD %s] total=%d (free=%d, playerSel=%d, famSel=%d) | FamRules=%s",
        tostring(tag), #g_parts, free_cnt, p_sel_cnt, f_sel_cnt, rule_str
    )
    for _, p in ipairs(g_parts) do
        lines[#lines + 1] = p
    end
    return lines
end

function FamAI.get_board_snapshot_lines(tag)
    local all_glasses, sub = get_board_glasses()
    if not sub then
        return { "[BOARD] MainGameSubsystem not available." }
    end
    return format_board_snapshot(tag or "NOW", all_glasses, sub)
end

local function log_board(tag, all_glasses, sub)
    for _, line in ipairs(format_board_snapshot(tag, all_glasses, sub)) do
        log(line)
    end
end

local function inspect_effect_obj(lines, indent, eff)
    if not Helpers.is_valid(eff) then return nil end
    local ename = short_name(Helpers.safe_get(eff, function(o) return o:GetClass() end))
    local parts = {}
    local fields = {
        "Value",
        "Multiply",
        "RandomPercent",
        "AlcoholMultiplier",
        "RotateSpeedPercent",
        "IsAll",
        "EventMagnitude",
        "Intermediate",
        "bActivateAfterSkillMovie",
    }
    local captured = { class_name = ename }
    for _, fn in ipairs(fields) do
        local val = Helpers.safe_get(eff, fn)
        if is_primitive(val) then
            parts[#parts + 1] = fn .. "=" .. tostring(val)
            captured[fn] = val
        end
    end
    local ab_cls = Helpers.safe_get(eff, "AbilityClass")
    if Helpers.is_valid(ab_cls) then
        local an = short_name(ab_cls)
        parts[#parts + 1] = "Ability=" .. an
        captured.AbilityClass = an
    end
    local fab_cls = Helpers.safe_get(eff, "FamAbilityClass")
    if Helpers.is_valid(fab_cls) then
        local an = short_name(fab_cls)
        parts[#parts + 1] = "FamAbility=" .. an
        captured.FamAbilityClass = an
    end
    local single_add = Helpers.safe_get(eff, "Additional Skill Item Data Asset")
    if Helpers.is_valid(single_add) then
        local sid = Helpers.safe_get(single_add, "SkillItemID")
        parts[#parts + 1] = "AddSkill=" .. short_name(single_add) .. "(ID=" .. tostring(sid) .. ")"
    end
    local add_arr = Helpers.array_to_table(Helpers.safe_get(eff, "Additional Skill Item Data Assets"))
    if #add_arr > 0 then
        local names = {}
        for _, a in ipairs(add_arr) do
            if Helpers.is_valid(a) then
                names[#names + 1] = short_name(a) .. "(ID=" .. tostring(Helpers.safe_get(a, "SkillItemID")) .. ")"
            end
        end
        if #names > 0 then
            parts[#parts + 1] = "AddSkills=[" .. table.concat(names, ",") .. "]"
            captured.AddSkillsCount = #names
        end
    end

    lines[#lines + 1] = indent .. ename .. (#parts > 0 and (" (" .. table.concat(parts, ", ") .. ")") or "")

    -- Recursively inspect UBCS_SkillEffectSelector_Random / WeightedRandom Options
    local options = Helpers.array_to_table(Helpers.safe_get(eff, "Options"))
    if #options > 0 then
        for oi, opt in ipairs(options) do
            local w = nil
            local uw = nil
            pcall(function()
                w = opt.Weight
                uw = opt.bUseWeight
            end)
            lines[#lines + 1] = string.format("%s  Option[%d] useWeight=%s weight=%s:", indent, oi, tostring(uw), tostring(w))
            local sub_effs = Helpers.array_to_table(Helpers.safe_get(opt, "SkillEffects"))
            for _, se in ipairs(sub_effs) do
                inspect_effect_obj(lines, indent .. "    ", se)
            end
        end
    end
    return captured
end

-- Reads real SkillDataMap -> RankDataMap -> SkillEffects from loaded DA_SkillItemV2_* assets
-- Note: RankDataMap keys are 0-based (Rank[0]=Lv.1, Rank[1]=Lv.2, Rank[2]=Lv.3, Rank[3]=MAX).
function FamAI.dump_skill_effects(also_sync)
    local lines = { "--- Loaded SkillItem Effect Parameters (0-based Rank[0]=Lv.1 .. Rank[3]=MAX) ---" }
    local seen = {}
    local synced_notes = {}

    pcall(function()
        local items = FindAllOf("BCS_SkillItemDataAsset") or {}
        table.sort(items, function(a, b)
            local ia = tonumber(Helpers.safe_get(a, "SkillItemID")) or 9999
            local ib = tonumber(Helpers.safe_get(b, "SkillItemID")) or 9999
            return ia < ib
        end)

        for _, item in ipairs(items) do
            if Helpers.is_valid(item) then
                local n = Helpers.safe_name(item)
                if not n:find("Default__", 1, true)
                    and not n:find("Transient", 1, true)
                    and not n:find("FamSkill", 1, true)
                    and not seen[n]
                then
                    seen[n] = true
                    local id = tonumber(Helpers.safe_get(item, "SkillItemID")) or -1
                    local reqs = Helpers.array_to_table(Helpers.safe_get(item, "RankRequiredAlcohol"))
                    local rstr = {}
                    for _, v in ipairs(reqs) do rstr[#rstr + 1] = tostring(v) end
                    lines[#lines + 1] = string.format("[ID=%d] %s | ranks=[%s]",
                        id, FamHand.skill_name(id), table.concat(rstr, ","))

                    pcall(function()
                        local smap = item.SkillDataMap
                        if smap then
                            smap:ForEach(function(sk, sv)
                                local skill_type = unwrap_val(sk)
                                local sdata = unwrap_val(sv)
                                local bforce = Helpers.safe_get(sdata, "bForceMoveToSelectGlass")
                                lines[#lines + 1] = string.format("  SkillType=%s (ForceSelectGlass=%s)",
                                    tostring(skill_type), tostring(bforce))

                                local rmap = Helpers.safe_get(sdata, "RankDataMap")
                                if rmap then
                                    local rank_entries = {}
                                    pcall(function()
                                        rmap:ForEach(function(rk, rv)
                                            rank_entries[#rank_entries + 1] = {
                                                rank = tonumber(unwrap_val(rk)) or -1,
                                                data = unwrap_val(rv),
                                            }
                                        end)
                                    end)
                                    table.sort(rank_entries, function(a, b) return a.rank < b.rank end)
                                    for _, re in ipairs(rank_entries) do
                                        local lv = re.rank + 1 -- 0-based -> 1-based (Lv.1..MAX)
                                        lines[#lines + 1] = string.format("    Rank[%s] (%s):", tostring(re.rank), FamHand.rank_label(lv))
                                        local effs = Helpers.array_to_table(Helpers.safe_get(re.data, "SkillEffects"))
                                        for _, e in ipairs(effs) do
                                            local cap = inspect_effect_obj(lines, "      ", e)
                                            if also_sync and cap and lv >= 1 and lv <= 4 then
                                                if id == Config.SKILL_IDS.DEMONS_BLESSING and tonumber(cap.Multiply) then
                                                    FamAI.bless_mult_by_rank[lv] = tonumber(cap.Multiply)
                                                    synced_notes[#synced_notes + 1] = string.format("Bless[Lv.%d]=x%s", lv, tostring(cap.Multiply))
                                                elseif id == Config.SKILL_IDS.DOUBLE_FIST and cap.class_name:find("ReduceAlcoholResultRandom", 1, true) then
                                                    if tonumber(cap.RandomPercent) then
                                                        FamAI.double_fist_reduce_pct[lv] = tonumber(cap.RandomPercent)
                                                    end
                                                    if tonumber(cap.AlcoholMultiplier) then
                                                        FamAI.double_fist_reduce_mult[lv] = tonumber(cap.AlcoholMultiplier)
                                                    end
                                                    synced_notes[#synced_notes + 1] = string.format("DoubleFist[Lv.%d]=%s%%x%s",
                                                        lv, tostring(cap.RandomPercent), tostring(cap.AlcoholMultiplier))
                                                elseif id == Config.SKILL_IDS.BREAKTHROUGH and cap.class_name:find("AddDrawCard", 1, true) then
                                                    if tonumber(cap.RandomPercent) then
                                                        FamAI.breakthrough_draw_pct[lv] = tonumber(cap.RandomPercent)
                                                    end
                                                    if tonumber(cap.AddSkillsCount) then
                                                        FamAI.breakthrough_draw_count[lv] = tonumber(cap.AddSkillsCount)
                                                    end
                                                    synced_notes[#synced_notes + 1] = string.format("BreakDraw[Lv.%d]=%s%%x%s",
                                                        lv, tostring(cap.RandomPercent), tostring(cap.AddSkillsCount or 1))
                                                elseif id == Config.SKILL_IDS.BELL_OF_CONFUSION and cap.class_name:find("SelectGlassTwice_Fam", 1, true) then
                                                    if tonumber(cap.RandomPercent) then
                                                        FamAI.bell_twice_pct[lv] = tonumber(cap.RandomPercent)
                                                    end
                                                    synced_notes[#synced_notes + 1] = string.format("Bell[Lv.%d]=%s%%",
                                                        lv, tostring(cap.RandomPercent))
                                                end
                                            end
                                        end
                                    end
                                end
                            end)
                        end
                    end)
                end
            end
        end
    end)

    if also_sync and #synced_notes > 0 then
        FamAI.params_synced = true
        lines[#lines + 1] = "SYNCED: " .. table.concat(synced_notes, ", ")
    end
    return lines
end

local function ensure_params_synced()
    if FamAI.params_synced then return end
    FamAI.dump_skill_effects(true)
end

local function sync_round_state(sub)
    local rnd = tonumber(Helpers.safe_get(sub, function(o) return o:GetCurrentRoundNumber() end))
    if not rnd or rnd <= 0 then
        local prog = Helpers.get_progress_subsystem()
        rnd = tonumber(Helpers.safe_get(prog, function(o) return o:GetCurrentRoundIndex() end)) or 1
    end
    if rnd < FamHand.round_number then
        FamHand.reset_match()
    end
    FamHand.on_new_round(rnd)
    FamHand.ensure_initialized_for_level()
    return rnd
end

local function pick_unknown_glass(glasses)
    local candidates = {}
    for _, g in ipairs(glasses) do
        if not FamHand.get_known_glass(g) then
            candidates[#candidates + 1] = g
        end
    end
    if #candidates == 0 then return nil end
    return candidates[math.random(1, #candidates)]
end

local function find_known_extreme(glasses, want_highest)
    local best, best_val = nil, nil
    for _, g in ipairs(glasses) do
        local info = FamHand.get_known_glass(g)
        if info then
            local val = info.effective_alcohol or info.alcohol or 0
            if best == nil or (want_highest and val > best_val) or (not want_highest and val < best_val) then
                best = g
                best_val = val
            end
        end
    end
    return best, best_val
end

-- Execute card effect on the live game state
local function execute_card(card, sub, gph, fam, unselected, opts)
    opts = opts or {}
    ensure_params_synced()
    local S = Config.SKILL_IDS
    local id = card.id
    local sname = FamHand.skill_name(id)
    local rlbl = FamHand.rank_label(card.rank)
    local st = Helpers.safe_get(fam, "DrinkerStatus")
    local alc_cur = tonumber(Helpers.safe_get(st, "AlcoholCurrent")) or 0
    local alc_max = math.max(1, tonumber(Helpers.safe_get(st, "AlcoholMax")) or 1)
    local pct = alc_cur / alc_max
    local defensive = (pct >= Config.FAM_DEFENSIVE_PCT)

    if #unselected == 0 and id ~= S.DOPING then
        return false, "no unselected glasses"
    end

    -- 1. Check: reveal 1 unknown glass into local known_glasses
    if id == S.CHECK then
        local target = pick_unknown_glass(unselected)
        if not target then return false, "all unselected glasses already known" end
        local info = FamHand.remember_glass(target)
        if info then
            local tshort = short_name(target)
            log_trick(string.format("PLAY %s (%s) on %s -> learned DrinkID=%d Alc=%d (x%.1f)",
                sname, rlbl, tshort, info.drink_id, info.alcohol, info.mult))
            UIHooks.emit("fam_card_played", {
                skill_id = id, skill_name = sname, rank = card.rank, rank_label = rlbl,
                target = tshort, detail = string.format("learned DrinkID=%d Alc=%d", info.drink_id, info.alcohol),
            })
            return true
        end
        return false, "failed to read glass DrinkData"
    end

    -- 2. Heaven or Hell: fair 50/50 RNG at play time (water -3 vs spiritus +9)
    if id == S.HEAVEN_OR_HELL then
        local target = nil
        if defensive then
            local non_water = {}
            for _, g in ipairs(unselected) do
                local info = FamHand.get_known_glass(g)
                if not info or not info.is_water then
                    non_water[#non_water + 1] = g
                end
            end
            if #non_water == 0 then
                return false, "all unselected glasses are already known water"
            end
            target = find_known_extreme(non_water, true) or pick_unknown_glass(non_water) or non_water[1]
        else
            local candidates = {}
            for _, g in ipairs(unselected) do
                local info = FamHand.get_known_glass(g)
                if not info or not info.is_spiritus then
                    candidates[#candidates + 1] = g
                end
            end
            target = (#candidates > 0) and candidates[math.random(1, #candidates)] or unselected[1]
        end

        local rolled_water = (math.random() < 0.5)
        local tpl_path = rolled_water and Config.DRINK_WATER_PATH or Config.DRINK_SPIRITUS_PATH
        local tpl = FamHand.get_drink_template(tpl_path)
        if not tpl then
            return false, "drink template missing: " .. tpl_path
        end

        local new_drink = Helpers.safe_get(sub, function(o) return o:MakeDuplicatedDrinkDataAsset(tpl) end)
        if not Helpers.is_valid(new_drink) then
            return false, "MakeDuplicatedDrinkDataAsset failed"
        end

        local ok_set = pcall(function()
            target.DrinkData = new_drink
        end)
        if not ok_set then
            return false, "failed to assign target.DrinkData"
        end

        local info = FamHand.remember_glass(target)
        local tshort = short_name(target)
        local res_str = rolled_water and "WATER" or "SPIRITUS"
        local mode_str = defensive and "DEF" or "OFF"
        log_trick(string.format(
            "PLAY %s (%s) on %s [mode=%s, alc=%.0f%%] -> rolled %s (DrinkID=%s, Alc=%s)",
            sname, rlbl, tshort, mode_str, pct * 100.0, res_str,
            tostring(info and info.drink_id or "?"), tostring(info and info.alcohol or "?")
        ))
        UIHooks.emit("fam_glass_transformed", {
            glass_key = tshort, result = res_str,
            drink_id = info and info.drink_id or 0, alcohol = info and info.alcohol or 0,
            mode = mode_str, pct = pct,
        })
        UIHooks.emit("fam_card_played", {
            skill_id = id, skill_name = sname, rank = card.rank, rank_label = rlbl,
            target = tshort, detail = res_str,
        })
        return true
    end

    -- 3. Demon's Blessing: multiply alcohol on an unselected glass (never bless known water!)
    if id == S.DEMONS_BLESSING then
        local candidates = {}
        for _, g in ipairs(unselected) do
            local info = FamHand.get_known_glass(g)
            if not info or not info.is_water then
                candidates[#candidates + 1] = g
            end
        end
        if #candidates == 0 then return false, "no non-water glass to bless" end

        local target = find_known_extreme(candidates, true) or candidates[math.random(1, #candidates)]
        local mult = FamAI.bless_mult_by_rank[card.rank] or 2.0
        local old_m, new_m = 1.0, mult
        local ok_eff = pcall(function()
            local eff = target.EffectToDrink
            local cur_m = tonumber(eff.Multiplier)
            if not cur_m or cur_m <= 0 then cur_m = 1.0 end
            old_m = cur_m
            new_m = cur_m * mult
            target.EffectToDrink = { Multiplier = new_m }
        end)
        if not ok_eff then
            return false, "failed to update EffectToDrink.Multiplier"
        end
        if FamHand.get_known_glass(target) then
            FamHand.remember_glass(target)
        end
        local tshort = short_name(target)
        log_trick(string.format("PLAY %s (%s) on %s -> Multiplier x%.1f -> x%.1f",
            sname, rlbl, tshort, old_m, new_m))
        UIHooks.emit("fam_glass_blessed", { glass_key = tshort, old_mult = old_m, new_mult = new_m })
        UIHooks.emit("fam_card_played", {
            skill_id = id, skill_name = sname, rank = card.rank, rank_label = rlbl,
            target = tshort, detail = string.format("x%.1f", new_m),
        })
        return true
    end

    -- 4. Doping (vanilla = BP_SkillEffect_AddDrawCardByAlcoh_C -> adds Demon's Liver ID=101..104)
    if id == S.DOPING then
        local liver_id = 100 + math.max(1, math.min(4, card.rank))
        local turns_left = FamHand.get_card_auto_remove_turns(liver_id)
        -- Use force_allow=true because Doping itself is removed right after execute_card returns true
        local ok_add = FamHand.add_card(liver_id, 1, true, { turns_left = turns_left })
        if not ok_add then
            return false, "failed to add Demon's Liver"
        end
        log_trick(string.format("PLAY %s (%s) -> added %s (offset %d, AutoRemoveRemainTurn=%d)",
            sname, rlbl, FamHand.skill_name(liver_id), Config.PASSIVE_ALCOHOL_OFFSETS[liver_id] or 0, turns_left))
        UIHooks.emit("fam_card_played", {
            skill_id = id, skill_name = sname, rank = card.rank, rank_label = rlbl,
            target = "Fam", detail = FamHand.skill_name(liver_id),
        })
        return true
    end

    -- 5. Breakthrough: remove 1 unselected glass + SKIP Fam's drink this turn + vanilla bonus Check(ID=1) draw
    if id == S.BREAKTHROUGH then
        if #unselected <= 1 and not Config.TURN_MANAGER_ENABLED then
            return false, "MVP guard: last remaining glass"
        end
        local target = nil
        if defensive then
            target = find_known_extreme(unselected, true)
        else
            local low_g, low_v = find_known_extreme(unselected, false)
            if low_g and low_v and low_v <= 1 then
                target = low_g
            end
        end
        if not target then
            target = unselected[math.random(1, #unselected)]
        end

        local tname = short_name(target)
        local tfull = Helpers.safe_name(target)

        -- Mark glass as breaking & immediately unselectable while shatter FX plays
        FamHand.breaking_glass_keys[tfull] = target
        pcall(function() target.bSelectableByScript = false end)
        pcall(function() target:Deselect() end)
        local sel_sub = Helpers.find_first_live("BCS_ActorSelectionSubsystem")
        if sel_sub then
            pcall(function() sel_sub:UnregisterSelectableActor(target) end)
        end

        -- Play native hammer break flipbook + shatter sound on the target glass
        local hammer_fb = load_fx_asset(HAMMER_FLIPBOOK_PATH)
        local shatter_se = load_fx_asset(SHATTER_SE_PATH)
        local fx_played = false
        local se_played = false
        local anim_dur = 0.65

        if hammer_fb then
            local fb_dur = tonumber(Helpers.safe_get(hammer_fb, function(o) return o:GetTotalDuration() end))
            if fb_dur and fb_dur >= 0.35 and fb_dur <= 1.25 then
                anim_dur = fb_dur
            end
            local ok_fx = pcall(function()
                target["Active Effect"](target, true, hammer_fb)
            end)
            if ok_fx then
                fx_played = true
                pcall(function()
                    local pf = Helpers.safe_get(target, "PaperFlipbook_OpenToPlayer")
                    if Helpers.is_valid(pf) then
                        pf:SetLooping(false)
                        pf:PlayFromStart()
                    end
                end)
            end
        end

        if shatter_se then
            local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
            local wctx = Helpers.get_player_controller() or target
            if Helpers.is_valid(gs) and Helpers.is_valid(wctx) then
                local ok_se = pcall(function()
                    gs:PlaySound2D(wctx, shatter_se, 1.0, 1.0, 0.0, nil, nil, false)
                end)
                if ok_se then se_played = true end
            end
        end

        if fx_played then
            local delay_ms = math.max(450, math.min(1000, math.floor(anim_dur * 1000)))
            ExecuteInGameThreadWithDelay(delay_ms, function()
                if FamHand.breaking_glass_keys[tfull] then
                    FamHand.breaking_glass_keys[tfull] = nil
                    if Helpers.is_valid(gph) and Helpers.is_valid(target) then
                        pcall(function()
                            gph:RemoveGlassFromBoard(target)
                            gph:ArrangeGlassesSymmetric(1.0)
                            gph:RefreshGlassSelectionNeighbors()
                        end)
                    end
                end
            end)
        else
            FamHand.breaking_glass_keys[tfull] = nil
            local ok_rm = pcall(function()
                gph:RemoveGlassFromBoard(target)
                gph:ArrangeGlassesSymmetric(1.0)
                gph:RefreshGlassSelectionNeighbors()
            end)
            if not ok_rm then
                return false, "RemoveGlassFromBoard failed"
            end
        end

        FamHand.known_glasses[tfull] = nil
        FamHand.skip_fam_drink_this_turn = true
        FamHand.skipped_drink_turn_seq = FamHand.turn_seq

        -- When Fam plays Breakthrough as follower (after player already picked), make any
        -- leftover unpicked glass unselectable AND activate GA_SkillEffect_SkipSelectGlass_C
        -- on Director so SelectGlassBartender does not bounce back to SelectGlassPlayer when
        -- IsSelectedByPlayerAndBartender() sees count(SelectedBy != nullptr) == 1 < 2!
        local skip_ga_note = ""
        if not opts.is_leader then
            for _, g in ipairs(unselected) do
                if Helpers.is_valid(g) and Helpers.safe_name(g) ~= tfull then
                    pcall(function() g.bSelectableByScript = false end)
                    if sel_sub then
                        pcall(function() sel_sub:UnregisterSelectableActor(g) end)
                    end
                end
            end
            if not FamHand.skip_select_glass_activated then
                local ok_skip, skip_why = Helpers.activate_skip_select_glass_on_director(sub)
                if ok_skip then
                    FamHand.skip_select_glass_activated = true
                end
                skip_ga_note = string.format(" | SkipSelectGlass=%s", ok_skip and "ON" or tostring(skip_why))
            else
                skip_ga_note = " | SkipSelectGlass=ALREADY_ON"
            end
        end

        log_trick(string.format("PLAY %s (%s) -> shattering glass %s (fx=%s, se=%s, dur=%.2fs) | Fam SKIPS drink this turn (0 glasses taken, 0 bottle in Cheer)%s",
            sname, rlbl, tname, tostring(fx_played), tostring(se_played), anim_dur, skip_ga_note))

        local draw_pct = FamAI.breakthrough_draw_pct[card.rank] or 0
        local draw_cnt = FamAI.breakthrough_draw_count[card.rank] or 0
        if draw_pct > 0 and draw_cnt > 0 then
            local roll = math.random(1, 100)
            if roll <= draw_pct then
                local added_cnt = 0
                for _ = 1, draw_cnt do
                    -- Allow first bonus Check into Doping/Breakthrough's vacated slot safely
                    if (#FamHand.cards - 1) < Config.FAM_MAX_HAND then
                        FamHand.add_card(Config.SKILL_IDS.CHECK, 1, true)
                        added_cnt = added_cnt + 1
                    end
                end
                log(string.format("  Breakthrough bonus draw rolled %d <= %d%% -> added %d x Check (Lv.1)",
                    roll, draw_pct, added_cnt))
            else
                log(string.format("  Breakthrough bonus draw rolled %d > %d%% -> missed", roll, draw_pct))
            end
        end

        UIHooks.emit("fam_glass_removed", { glass_key = tname })
        UIHooks.emit("fam_card_played", {
            skill_id = id, skill_name = sname, rank = card.rank, rank_label = rlbl,
            target = tname, detail = "removed + skip drink",
        })
        return true
    end

    -- 6. Double-Fist: activate native GA_SkillEffect_SelectGlassTwice_Fam_C on Director + Lv.2+ ReduceAlcoholResultRandom
    if id == S.DOUBLE_FIST then
        if #unselected <= 1 then return false, "blocked at 1 remaining glass" end
        local ga_cls = nil
        pcall(function()
            ga_cls = StaticFindObject("/Game/Bacchus/Gameplay/MainGame/SkillItem/Skill/Ability/GA_SkillEffect_SelectGlassTwice_Fam.GA_SkillEffect_SelectGlassTwice_Fam_C")
        end)
        local lib = nil
        pcall(function()
            lib = StaticFindObject("/Script/Bacchus.Default__BCS_AbilitySystemFunctionLibrary")
        end)
        if Helpers.is_valid(ga_cls) and Helpers.is_valid(lib) then
            -- Set flag BEFORE GiveAbilityAndActivateOnceOnDirector because K2_ActivateAbility
            -- fires synchronously inside it (otherwise TM_SelectGlassTwice_Fam mistakes it for Player Bell!).
            FamHand.double_fist_active_this_turn = true
            local ok_act, act_err = pcall(function()
                lib:GiveAbilityAndActivateOnceOnDirector(sub, ga_cls, {})
            end)
            if ok_act then
                local red_pct = FamAI.double_fist_reduce_pct[card.rank] or 0
                local red_mult = FamAI.double_fist_reduce_mult[card.rank] or 0.5
                local red_note = "no reduction"
                if red_pct > 0 then
                    local roll = math.random(1, 100)
                    if roll <= red_pct then
                        FamHand.double_fist_reduce_mult_pending = red_mult
                        red_note = string.format("REDUCE HIT (%d <= %d%% -> x%.2f)", roll, red_pct, red_mult)
                    else
                        red_note = string.format("reduce missed (%d > %d%%)", roll, red_pct)
                    end
                end
                log_trick(string.format("PLAY %s (%s) -> triggered GA_SkillEffect_SelectGlassTwice_Fam_C | %s",
                    sname, rlbl, red_note))
                UIHooks.emit("fam_card_played", {
                    skill_id = id, skill_name = sname, rank = card.rank, rank_label = rlbl,
                    target = "Fam", detail = "SelectGlassTwice_Fam | " .. red_note,
                })
                return true
            end
            FamHand.double_fist_active_this_turn = false
            return false, "GiveAbilityAndActivateOnceOnDirector failed: " .. tostring(act_err)
        end
        log(string.format("PLAY %s (%s) -> skipped (native ability class not loaded yet)", sname, rlbl))
        return false, "native ability class unavailable"
    end

    -- 7. Bell of Confusion: mirror onto Player when Fam leads (Step 2B)
    if id == S.BELL_OF_CONFUSION then
        if not opts.is_leader then
            return false, "Step 2B: only usable when Fam leads (before player selects)"
        end
        if #unselected <= 1 then
            return false, "blocked at 1 remaining glass"
        end
        if FamHand.bell_applied_this_turn then
            return false, "Bell already used this turn"
        end
        local forced_hit = (FamAI.force_bell_next == true)
        if forced_hit then
            FamAI.force_bell_next = false
        end
        local chance = FamAI.bell_twice_pct[card.rank] or 50
        local roll = forced_hit and 1 or math.random(1, 100)
        if roll > chance then
            log_trick(string.format("PLAY %s (%s) -> MISSED (rolled %d > %d%%)", sname, rlbl, roll, chance))
            UIHooks.emit("fam_card_played", {
                skill_id = id, skill_name = sname, rank = card.rank, rank_label = rlbl,
                target = "Player", detail = string.format("MISSED (%d > %d%%)", roll, chance),
            })
            return true
        end

        local ga_cls = nil
        pcall(function()
            ga_cls = StaticFindObject("/Game/Bacchus/Gameplay/MainGame/SkillItem/Skill/Ability/GA_SkillEffect_SelectGlassTwice.GA_SkillEffect_SelectGlassTwice_C")
        end)
        local lib = nil
        pcall(function()
            lib = StaticFindObject("/Script/Bacchus.Default__BCS_AbilitySystemFunctionLibrary")
        end)
        if Helpers.is_valid(ga_cls) and Helpers.is_valid(lib) then
            local ok_act, act_err = pcall(function()
                lib:GiveAbilityAndActivateOnceOnDirector(sub, ga_cls, {})
            end)
            if ok_act then
                FamHand.bell_applied_this_turn = true
                local tag = forced_hit and " [FORCED by test_bell]" or ""
                log_trick(string.format("PLAY %s (%s) -> HIT! (%d <= %d%%) Triggered GA_SkillEffect_SelectGlassTwice_C on Player!%s",
                    sname, rlbl, roll, chance, tag))
                UIHooks.emit("fam_card_played", {
                    skill_id = id, skill_name = sname, rank = card.rank, rank_label = rlbl,
                    target = "Player", detail = string.format("SelectGlassTwice (%d <= %d%%)", roll, chance),
                })
                -- Silent chime only (no visual spoiler!) — player gets surprised by "ЕЩЁ ОДНУ" on 1st glass pick
                UIHooks.emit("fam_bell_hit", {
                    skill_id = id, rank = card.rank, forced = forced_hit,
                })
                return true
            end
            return false, "GiveAbilityAndActivateOnceOnDirector(Player) failed: " .. tostring(act_err)
        end
        log(string.format("PLAY %s (%s) -> skipped (GA_SkillEffect_SelectGlassTwice_C not loaded)", sname, rlbl))
        return false, "native player ability class unavailable"
    end

    return false, "unhandled skill id " .. tostring(id)
end

-- Simple honest Utility score for each playable card
local function score_card(card, unselected, fam_pct, opts)
    opts = opts or {}
    local S = Config.SKILL_IDS
    local id = card.id
    local unknown_count = 0
    local known_strong = false
    local known_water = false
    local known_safe = false

    for _, g in ipairs(unselected) do
        local info = FamHand.get_known_glass(g)
        if not info then
            unknown_count = unknown_count + 1
        else
            if info.is_water then
                known_water = true
                known_safe = true
            elseif (info.effective_alcohol or info.alcohol or 0) <= 1 then
                known_safe = true
            end
            if info.is_spiritus or info.effective_alcohol >= 5 then known_strong = true end
        end
    end

    if id == S.CHECK then
        return (unknown_count > 0) and (80 + unknown_count * 5) or -1
    elseif id == S.DOPING then
        local passive_off = FamHand.get_passive_alcohol_offset()
        if passive_off < 0 then return 20 end -- already protected by Demon's Liver
        return (fam_pct >= 0.25) and 66 or 48
    elseif id == S.HEAVEN_OR_HELL then
        if fam_pct >= Config.FAM_DEFENSIVE_PCT then
            local non_water_count = 0
            for _, g in ipairs(unselected) do
                local info = FamHand.get_known_glass(g)
                if not info or not info.is_water then
                    non_water_count = non_water_count + 1
                end
            end
            if non_water_count == 0 then return -1 end
            return 72
        end
        return 55
    elseif id == S.DEMONS_BLESSING then
        if fam_pct >= Config.FAM_DEFENSIVE_PCT then
            if not known_water then
                return -1 -- refuse blind self-bust near limit without a known water glass
            end
            local non_water_count = 0
            for _, g in ipairs(unselected) do
                local info = FamHand.get_known_glass(g)
                if not info or not info.is_water then
                    non_water_count = non_water_count + 1
                end
            end
            if non_water_count == 0 then return -1 end
        end
        return known_strong and 68 or 48
    elseif id == S.BREAKTHROUGH then
        local sub_chk = Helpers.get_main_game_subsystem()
        if sub_chk and Helpers.safe_get(sub_chk, "bIsReverseGlassSelect") == true then
            return -1 -- under ReverseGlassSelect, skipping own glass forces drinking opponent's glass!
        end
        if #unselected <= 1 then
            if Config.TURN_MANAGER_ENABLED and fam_pct >= 0.80 then
                return 74 -- emergency empty-board skip!
            end
            return -1
        end
        if fam_pct >= Config.FAM_DEFENSIVE_PCT and known_strong then return 78 end
        if fam_pct >= 0.80 then return 74 end -- emergency drink skip!
        if known_water and fam_pct < 0.40 then return 52 end
        return 25
    elseif id == S.DOUBLE_FIST then
        if #unselected <= 1 then return -1 end
        if opts.is_leader and (FamHand.bell_applied_this_turn or #unselected <= 2) then
            return -1 -- keep enough free glasses for the second player
        end
        if fam_pct >= 0.70 and not known_safe then
            return -1 -- don't blind-suicide with 2 glasses near limit
        end
        return 58
    elseif id == S.BELL_OF_CONFUSION then
        if not opts.is_leader then return -1 end
        if #unselected <= 1 or FamHand.bell_applied_this_turn or FamHand.double_fist_active_this_turn then
            return -1
        end
        if FamAI.force_bell_next then
            return 9999
        end
        return 64
    end
    return -1
end

-- Core turn entry point (called right before Fam selects her glass)
function FamAI.run_turn(reason, ignore_difficulty, opts)
    opts = opts or {}
    if not ignore_difficulty then
        local ok, why = is_allowed_now()
        if not ok then
            return false, why
        end
    end

    local all_glasses, sub, gph = get_board_glasses()
    if not sub or not gph then
        return false, "match objects not available"
    end

    local rnd = sync_round_state(sub)

    -- Guard: only run once per drinking turn automatically (manual calls pass ignore_difficulty=true)
    if not ignore_difficulty and FamHand.last_played_turn == FamHand.turn_seq then
        return false, "already played this turn"
    end
    FamHand.last_played_turn = FamHand.turn_seq

    if #FamHand.cards == 0 then
        log(string.format("Round %d Turn#%d [%s]: Fam hand empty (EffLv=%d), skipping.",
            rnd, FamHand.turn_seq, tostring(reason), FamHand.get_effective_level()))
        return true, "empty hand"
    end

    local fam = Helpers.safe_get(sub, "Bartender")
    local st = Helpers.safe_get(fam, "DrinkerStatus")
    if not Helpers.is_valid(fam) or not Helpers.is_valid(st) then
        return false, "Fam DrinkerStatus invalid"
    end

    local alc_cur = tonumber(Helpers.safe_get(st, "AlcoholCurrent")) or 0
    local alc_max = math.max(1, tonumber(Helpers.safe_get(st, "AlcoholMax")) or 1)
    local fam_pct = alc_cur / alc_max

    log(string.format("Round %d Turn#%d [%s]: Start Fam turn | Alc=%d/%d (%.0f%%) | Hand=%d",
        rnd, FamHand.turn_seq, tostring(reason), alc_cur, alc_max, fam_pct * 100.0, #FamHand.cards))
    log_board("BEFORE", all_glasses, sub)
    -- Snapshot pre-drink alcohol for clean delta log on Cheer result
    local p_st = Helpers.safe_get(Helpers.safe_get(sub, "Player"), "DrinkerStatus")
    prev_player_alc = tonumber(Helpers.safe_get(p_st, "AlcoholCurrent"))
    prev_fam_alc = alc_cur
    UIHooks.emit("fam_turn_started", {
        round = rnd, turn_seq = FamHand.turn_seq,
        alcohol = alc_cur, alcohol_max = alc_max, pct = fam_pct, hand_count = #FamHand.cards,
    })

    local played = 0
    for _ = 1, Config.FAM_MAX_CARDS_PER_TURN do
        all_glasses = get_board_glasses()
        local unselected
        if opts.filter_free_fn then
            unselected = opts.filter_free_fn(all_glasses)
        else
            unselected = split_glasses(all_glasses)
        end
        if #unselected == 0 then break end

        alc_cur = tonumber(Helpers.safe_get(st, "AlcoholCurrent")) or 0
        alc_max = math.max(1, tonumber(Helpers.safe_get(st, "AlcoholMax")) or 1)
        fam_pct = alc_cur / alc_max

        local best_idx, best_score = nil, 0
        for i, card in ipairs(FamHand.cards) do
            local force_this = (FamAI.force_bell_next and opts.is_leader and card.id == Config.SKILL_IDS.BELL_OF_CONFUSION and #unselected >= 2)
            local playable = force_this or FamHand.is_card_playable(card, alc_cur, #unselected)
            if playable then
                local sc = score_card(card, unselected, fam_pct, opts)
                if sc > best_score then
                    best_score = sc
                    best_idx = i
                end
            end
        end

        if not best_idx then
            break
        end

        local chosen = FamHand.cards[best_idx]
        local ok_exec, exec_err = execute_card(chosen, sub, gph, fam, unselected, opts)
        if ok_exec then
            FamHand.remove_card_at(best_idx)
            FamHand.mark_card_played(chosen)
            played = played + 1
            local post_glasses = get_board_glasses()
            log_board("AFTER_" .. FamHand.skill_name(chosen.id), post_glasses, sub)
            local S = Config.SKILL_IDS
            if chosen.id == S.BREAKTHROUGH or chosen.id == S.DOUBLE_FIST or chosen.id == S.BELL_OF_CONFUSION then
                break -- All three have bForceMoveToSelectGlass=true in vanilla (end trick phase immediately, even on Bell miss)
            end
        else
            log(string.format("SKIP %s (%s): %s",
                FamHand.skill_name(chosen.id), FamHand.rank_label(chosen.rank), tostring(exec_err)))
            UIHooks.emit("fam_card_skipped", {
                skill_id = chosen.id, skill_name = FamHand.skill_name(chosen.id),
                rank = chosen.rank, rank_label = FamHand.rank_label(chosen.rank), reason = tostring(exec_err),
            })
            break
        end
    end

    log(string.format("Round %d Turn#%d: End Fam turn (played %d card(s), hand=%d/%d).",
        rnd, FamHand.turn_seq, played, #FamHand.cards, Config.FAM_MAX_HAND))
    UIHooks.emit("fam_turn_ended", {
        round = rnd, turn_seq = FamHand.turn_seq,
        played_count = played, hand_count = #FamHand.cards, max_hand = Config.FAM_MAX_HAND,
    })
    return true, string.format("played %d", played)
end

-- Hook management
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

local all_bp_hooked = false

function FamAI.try_attach_bp_hooks()
    local all_done = true
    for _, t in ipairs(bp_hook_targets) do
        if not hooked[t.key] then
            local ok = try_hook(t.key, t.path, t.pre, t.post)
            if not ok then
                all_done = false
            end
        end
    end
    all_bp_hooked = all_done
    return all_done
end

function FamAI.get_hook_status()
    local lines = { "--- FamAI Hook Status ---" }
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

function FamAI.init()
    if initialized then return end
    initialized = true
    math.randomseed(os.time())

    -- 1. Native C++ hooks (/Script/Bacchus)
    if not native_hooks_registered then
        native_hooks_registered = true
        try_hook(
            "OnBartenderDrinked",
            "/Script/Bacchus.BCS_MainGameSubsystem:OnBartenderDrinkedForFamRuleGauge",
            function() end,
            function(_, last_drink_param)
                local ok = is_allowed_now()
                if not ok then return end
                local sub = Helpers.get_main_game_subsystem()
                if sub then sync_round_state(sub) end

                local can_draw, why_deb = FamHand.can_draw_now()
                if not can_draw then
                    log("Skipped duplicate draw trigger: " .. tostring(why_deb))
                    return
                end

                local drink_count = 0
                local drink_desc = {}
                pcall(function()
                    local arr = unwrap_val(last_drink_param)
                    local list = Helpers.array_to_table(arr)
                    drink_count = #list
                    for _, d in ipairs(list) do
                        if Helpers.is_valid(d) then
                            local did = Helpers.safe_get(d, "DrinkID")
                            local dalc = Helpers.safe_get(d, "Alcohol")
                            local dfa = Helpers.safe_get(d, "FinalAlcohol")
                            local dsp = Helpers.safe_get(d, "bIsSpecial")
                            drink_desc[#drink_desc + 1] = string.format("ID=%s/Alc=%s/Final=%s/Sp=%s",
                                tostring(did), tostring(dalc), tostring(dfa), tostring(dsp))
                        end
                    end
                end)

                local dstr = (#drink_desc > 0) and table.concat(drink_desc, ",") or ("count=" .. tostring(drink_count))

                -- Apply Stage 1 Fam drink modifiers (Breakthrough skip, Double-Fist reduce, Demon's Liver / Heavy Drunk)
                local skipped_drink = FamHand.skip_fam_drink_this_turn
                FamHand.skip_fam_drink_this_turn = false
                if skipped_drink then
                    FamHand.skipped_drink_turn_seq = FamHand.turn_seq
                end
                local df_mult = FamHand.double_fist_reduce_mult_pending
                FamHand.double_fist_reduce_mult_pending = nil

                if sub then
                    local fst = Helpers.safe_get(Helpers.safe_get(sub, "Bartender"), "DrinkerStatus")
                    if Helpers.is_valid(fst) then
                        local f_now = tonumber(Helpers.safe_get(fst, "AlcoholCurrent")) or 0
                        local f_max = tonumber(Helpers.safe_get(fst, "AlcoholMax")) or 0
                        local f_bust = Helpers.safe_get(fst, "bBusted")
                        local f_before = (prev_fam_alc ~= nil) and prev_fam_alc or f_now
                        local raw_delta = f_now - f_before
                        local mod_notes = {}
                        local target_alc = f_now

                        if skipped_drink then
                            target_alc = f_before
                            mod_notes[#mod_notes + 1] = "Breakthrough SKIP -> 0 delta"
                        else
                            local eff_delta = raw_delta
                            if df_mult and eff_delta > 0 then
                                local reduced = math.floor(eff_delta * df_mult)
                                mod_notes[#mod_notes + 1] = string.format("Double-Fist x%.2f (%d->%d)", df_mult, eff_delta, reduced)
                                eff_delta = reduced
                            end
                            local passive_off, p_names = FamHand.get_passive_alcohol_offset()
                            if passive_off ~= 0 and eff_delta > 0 then
                                local adjusted = math.max(0, eff_delta + passive_off)
                                mod_notes[#mod_notes + 1] = string.format("%s (%d->%d)", table.concat(p_names, "+"), eff_delta, adjusted)
                                eff_delta = adjusted
                            elseif passive_off ~= 0 and passive_off > 0 then
                                -- Heavy Drunk debuff still adds even on 0/water delta
                                eff_delta = eff_delta + passive_off
                                mod_notes[#mod_notes + 1] = string.format("%s (%+d)", table.concat(p_names, "+"), passive_off)
                            end
                            target_alc = math.max(0, f_before + eff_delta)
                        end

                        if target_alc ~= f_now then
                            pcall(function()
                                fst:SetCurrentAlcohol(target_alc, false)
                                if f_bust and target_alc <= f_max then
                                    fst.bBusted = false
                                end
                            end)
                            f_now = target_alc
                            f_bust = Helpers.safe_get(fst, "bBusted")
                        end

                        local mod_str = (#mod_notes > 0) and (" [" .. table.concat(mod_notes, "; ") .. "]") or ""
                        log(string.format("[CHEER RESULT] Fam drank (%s): %s -> %s / %s (Bust=%s)%s",
                            dstr, tostring(f_before), tostring(f_now), tostring(f_max), tostring(f_bust), mod_str))
                        prev_fam_alc = f_now
                    end
                end

                FamHand.mark_drawn_now()
                if skipped_drink then
                    log("Fam skipped drink (Breakthrough) -> no drink replenishment card drawn.")
                else
                    FamHand.tick_passive_cards_after_drink()
                    local added, why = FamHand.draw_random_from_level()
                    if added then
                        log(string.format("Replenished Fam hand after drinking (%s).", dstr))
                    else
                        log(string.format("Did not draw card after drinking (%s): %s", dstr, tostring(why)))
                    end
                end
            end
        )

        try_hook(
            "OnPlayerDrinked",
            "/Script/Bacchus.BCS_MainGameSubsystem:OnPlayerDrinkedForAchievement",
            function() end,
            function(_, last_drink_param)
                local sub = Helpers.get_main_game_subsystem()
                if not sub then return end
                local drink_desc = {}
                pcall(function()
                    local arr = unwrap_val(last_drink_param)
                    for _, d in ipairs(Helpers.array_to_table(arr)) do
                        if Helpers.is_valid(d) then
                            drink_desc[#drink_desc + 1] = string.format("ID=%s/Alc=%s/Final=%s/Sp=%s",
                                tostring(Helpers.safe_get(d, "DrinkID")),
                                tostring(Helpers.safe_get(d, "Alcohol")),
                                tostring(Helpers.safe_get(d, "FinalAlcohol")),
                                tostring(Helpers.safe_get(d, "bIsSpecial")))
                        end
                    end
                end)
                local pst = Helpers.safe_get(Helpers.safe_get(sub, "Player"), "DrinkerStatus")
                if Helpers.is_valid(pst) then
                    local p_now = tonumber(Helpers.safe_get(pst, "AlcoholCurrent")) or 0
                    local p_max = tonumber(Helpers.safe_get(pst, "AlcoholMax")) or 0
                    local p_bust = Helpers.safe_get(pst, "bBusted")
                    local p_before = (prev_player_alc ~= nil) and prev_player_alc or p_now
                    log(string.format("[PLAYER DRINK] (%s): %s -> %s / %s (Bust=%s)",
                        (#drink_desc > 0) and table.concat(drink_desc, ",") or "?",
                        tostring(p_before), tostring(p_now), tostring(p_max), tostring(p_bust)))
                    prev_player_alc = p_now
                end
            end
        )
    end

    -- 2. Blueprint hooks (attached lazily once match loads)
    bp_hook_targets = {
        {
            key = "ShuffleDrinksOnBoard",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_ShuffleDrinksOnBoard.GA_MainGameState_ShuffleDrinksOnBoard_C:K2_ActivateAbility",
            pre = function()
                local ok = is_allowed_now()
                if not ok then return end
                local sub = Helpers.get_main_game_subsystem()
                if sub then sync_round_state(sub) end
                FamHand.on_new_turn()
            end,
        },
        {
            key = "SelectGlassBartender",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectGlassBartender.GA_MainGameState_SelectGlassBartender_C:K2_ActivateAbility",
            pre = function()
                FamAI.run_turn("SelectGlassBartender", false)
            end,
        },
        {
            key = "GA_Fam_SelectGlass",
            path = "/Game/Bacchus/Gameplay/Character/Fam/Ability/GA_Fam_SelectGlass.GA_Fam_SelectGlass_C:K2_ActivateAbility",
            pre = function()
                FamAI.run_turn("GA_Fam_SelectGlass", false)
            end,
        },
    }

    FamAI.try_attach_bp_hooks()
    pcall(function()
        RegisterHook("/Script/Engine.PlayerController:ClientRestart", function()
            ExecuteInGameThreadWithDelay(500, function()
                FamAI.try_attach_bp_hooks()
            end)
        end)
    end)

    local retry_handle = nil
    retry_handle = LoopInGameThreadWithDelay(1500, function()
        if all_bp_hooked then
            if retry_handle then pcall(CancelDelayedAction, retry_handle) end
            return true
        end
        FamAI.try_attach_bp_hooks()
        return false
    end)

    log(string.format("Stage 1 MVP initialized (Hard mode only, max hand=%d, max %d cards/turn, UIHooks stubs active).",
        Config.FAM_MAX_HAND, Config.FAM_MAX_CARDS_PER_TURN))
end

return FamAI
