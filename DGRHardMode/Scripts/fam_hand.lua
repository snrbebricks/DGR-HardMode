-- DGR-HardMode Fam hand, deck progression, cooldowns, per-turn limits, and honest glass memory
-- Rule: All technical output is strictly EN.
local Config = require("config")
local Helpers = require("helpers")
local UIHooks = require("ui_hooks")

local FamHand = {}

-- Runtime state (reset per match)
FamHand.cards = {}             -- array of { id = int, rank = int (1..4), uid = int }
FamHand.cooldowns = {}         -- [skill_id] = earliest_turn_playable (int, vs turn_seq)
FamHand.used_this_turn = {}    -- [skill_id] = count (int)
FamHand.known_glasses = {}     -- [glass_fullname] = { drink_id, alcohol, mult, is_water, is_spiritus }
FamHand.round_number = 0       -- Game round (changes after bust / new round)
FamHand.turn_seq = 0           -- Monotonic drinking-turn counter (increments on every ShuffleDrinksOnBoard)
FamHand.last_played_turn = -1  -- Guard: FamAI runs once per drinking turn
FamHand.last_draw_time = -1.0  -- Guard: debounce duplicate OnBartenderDrinked signals within same drink
FamHand.last_level = 0
FamHand.next_uid = 1

-- Per-turn effect flags for exact vanilla mirroring & Step 2B turn coordination
FamHand.skip_fam_drink_this_turn = false
FamHand.skipped_drink_turn_seq = -1
FamHand.skip_select_glass_activated = false
FamHand.breaking_glass_keys = {} -- [glass_fullname] = glass actor currently playing shatter animation
FamHand.double_fist_reduce_mult_pending = nil -- nil or multiplier (e.g. 0.5)
FamHand.double_fist_active_this_turn = false
FamHand.bell_applied_this_turn = false

-- Testing override: 0 = use real GameLevel, 1..4 = emulate specific Fam progression level
FamHand.forced_level = 0

-- Cached SkillItemDataAssets by SkillItemID
local skill_asset_cache = {}
local custom_asset_registry = {} -- persists across reset_match() (e.g. runtime-injected Adrenaline ID=301)
local drink_template_cache = {}

local logger_fn = nil

function FamHand.set_logger(fn)
    logger_fn = fn
end

local function log(msg)
    local s = "[FAM-HAND] " .. tostring(msg)
    Helpers.log(s)
    if logger_fn then
        pcall(logger_fn, s)
    end
end

function FamHand.get_effective_level()
    if FamHand.forced_level >= 1 and FamHand.forced_level <= 4 then
        return FamHand.forced_level
    end
    local prog = Helpers.get_progress_subsystem()
    if not prog then return 1 end
    local lvl = tonumber(Helpers.safe_get(prog, function(o) return o:GetCurrentGameLevel() end)) or 1
    if lvl < 1 then lvl = 1 end
    return lvl
end

-- Returns card pool as array of { id = SkillItemID, rank = 1..4 } per TZ v1.0 §3
function FamHand.get_pool_for_level(level)
    local S = Config.SKILL_IDS
    if level <= 1 then
        return {}
    elseif level == 2 then
        return {
            { id = S.CHECK,             rank = 1 },
            { id = S.HEAVEN_OR_HELL,    rank = 1 },
            { id = S.DOUBLE_FIST,       rank = 1 },
        }
    elseif level == 3 then
        return {
            { id = S.CHECK,             rank = 2 },
            { id = S.HEAVEN_OR_HELL,    rank = 2 },
            { id = S.DOUBLE_FIST,       rank = 2 },
            { id = S.DEMONS_BLESSING,   rank = 1 },
            { id = S.BELL_OF_CONFUSION, rank = 1 },
            { id = S.BREAKTHROUGH,      rank = 1 },
            { id = S.DOPING,            rank = 1 },
        }
    else -- Level 4+ (and Challenge 5+)
        return {
            { id = S.CHECK,             rank = 4 }, -- MAX
            { id = S.HEAVEN_OR_HELL,    rank = 4 }, -- MAX
            { id = S.DOUBLE_FIST,       rank = 4 }, -- MAX
            { id = S.DEMONS_BLESSING,   rank = 2 },
            { id = S.BELL_OF_CONFUSION, rank = 2 },
            { id = S.BREAKTHROUGH,      rank = 2 },
            { id = S.DOPING,            rank = 2 },
        }
    end
end

function FamHand.register_custom_asset(skill_id, asset)
    local sid = tonumber(skill_id)
    if not sid or sid <= 0 then return false end
    if Helpers.is_valid(asset) then
        custom_asset_registry[sid] = asset
        skill_asset_cache[sid] = asset
        return true
    end
    custom_asset_registry[sid] = nil
    skill_asset_cache[sid] = nil
    return false
end

function FamHand.get_skill_asset(skill_id)
    local sid = tonumber(skill_id)
    if not sid or sid <= 0 then return nil end
    local custom = custom_asset_registry[sid]
    if custom and Helpers.is_valid(custom) then
        return custom
    end
    local cached = skill_asset_cache[sid]
    if cached and Helpers.is_valid(cached) then
        return cached
    end
    local found = nil
    pcall(function()
        local items = FindAllOf("BCS_SkillItemDataAsset") or {}
        for _, item in ipairs(items) do
            if Helpers.is_valid(item) then
                local n = Helpers.safe_name(item)
                if not n:find("Default__", 1, true)
                    and not n:find("Transient", 1, true)
                    and not n:find("FamSkill", 1, true)
                    and not n:find("REINST_", 1, true)
                    and not n:find("SKEL_", 1, true)
                then
                    local id = tonumber(Helpers.safe_get(item, "SkillItemID"))
                    if id == sid then
                        found = item
                        break
                    end
                end
            end
        end
    end)
    if not Helpers.is_valid(found) then
        local asset_path = string.format("/Game/Bacchus/Gameplay/MainGame/SkillItem/DA_SkillItemV2_%04d.DA_SkillItemV2_%04d",
            math.floor(sid), math.floor(sid))
        pcall(function() found = StaticFindObject(asset_path) end)
        if not Helpers.is_valid(found) then
            pcall(function() found = LoadAsset(asset_path) end)
        end
    end
    if Helpers.is_valid(found) then
        skill_asset_cache[sid] = found
        return found
    end
    return nil
end

function FamHand.get_drink_template(path)
    local cached = drink_template_cache[path]
    if cached and Helpers.is_valid(cached) then
        return cached
    end
    local obj = nil
    pcall(function()
        obj = StaticFindObject(path)
    end)
    if not Helpers.is_valid(obj) then
        pcall(function()
            obj = LoadAsset(path)
        end)
    end
    if Helpers.is_valid(obj) then
        drink_template_cache[path] = obj
        return obj
    end
    return nil
end

function FamHand.get_required_alcohol(skill_id, rank)
    local r = math.max(1, math.min(4, tonumber(rank) or 1))
    local asset = FamHand.get_skill_asset(skill_id)
    if asset then
        local reqs = Helpers.array_to_table(Helpers.safe_get(asset, "RankRequiredAlcohol"))
        local v = tonumber(reqs[r])
        if v ~= nil then
            return v
        end
        local base = tonumber(Helpers.safe_get(asset, "RequiredAlcohol"))
        if base ~= nil then
            return base
        end
    end
    local fb = Config.FALLBACK_RANK_REQ[skill_id]
    if fb and fb[r] ~= nil then
        return fb[r]
    end
    return 0
end

function FamHand.skill_name(skill_id)
    return Config.SKILL_NAMES[skill_id] or ("Skill#" .. tostring(skill_id))
end

function FamHand.rank_label(rank)
    if rank >= 4 then return "MAX" end
    return "Lv." .. tostring(rank)
end

function FamHand.reset_match()
    FamHand.cards = {}
    FamHand.cooldowns = {}
    FamHand.used_this_turn = {}
    FamHand.known_glasses = {}
    FamHand.round_number = 0
    FamHand.turn_seq = 0
    FamHand.last_played_turn = -1
    FamHand.last_draw_time = -1.0
    FamHand.last_level = 0
    FamHand.skip_fam_drink_this_turn = false
    FamHand.skipped_drink_turn_seq = -1
    FamHand.skip_select_glass_activated = false
    FamHand.breaking_glass_keys = {}
    FamHand.double_fist_reduce_mult_pending = nil
    FamHand.double_fist_active_this_turn = false
    FamHand.bell_applied_this_turn = false
    skill_asset_cache = {}
    drink_template_cache = {}
    log("Match state reset.")
    UIHooks.emit("fam_hand_updated", {
        cards = FamHand.cards,
        max_hand = Config.FAM_MAX_HAND,
        round = 0,
        turn_seq = 0,
        reason = "reset_match",
    })
end

function FamHand.on_new_round(round_num)
    if round_num ~= FamHand.round_number then
        FamHand.round_number = round_num
        FamHand.known_glasses = {}
        FamHand.used_this_turn = {}
        log(string.format("Round %d started: cleared known_glasses and per-turn counters (cooldowns are turn-based).", round_num))
    end
end

-- Called on every ShuffleDrinksOnBoard (new drinking turn within the same or new round)
function FamHand.on_new_turn()
    FamHand.turn_seq = FamHand.turn_seq + 1
    FamHand.known_glasses = {} -- Honest memory resets every shuffle!
    FamHand.used_this_turn = {}
    FamHand.skip_fam_drink_this_turn = false
    FamHand.skipped_drink_turn_seq = -1
    FamHand.skip_select_glass_activated = false
    FamHand.breaking_glass_keys = {}
    FamHand.double_fist_reduce_mult_pending = nil
    FamHand.double_fist_active_this_turn = false
    FamHand.bell_applied_this_turn = false
    local expired = {}
    for id, unlock_turn in pairs(FamHand.cooldowns) do
        if FamHand.turn_seq >= unlock_turn then
            FamHand.cooldowns[id] = nil
            expired[#expired + 1] = FamHand.skill_name(id)
        end
    end
    local exp_str = (#expired > 0) and (" | expired cooldowns: " .. table.concat(expired, ", ")) or ""
    log(string.format("Turn #%d (Round %d) started: board shuffled, cleared known_glasses and per-turn limits%s.",
        FamHand.turn_seq, FamHand.round_number, exp_str))
    UIHooks.emit("fam_hand_updated", {
        cards = FamHand.cards,
        max_hand = Config.FAM_MAX_HAND,
        round = FamHand.round_number,
        turn_seq = FamHand.turn_seq,
        reason = "new_turn",
    })
end

function FamHand.can_draw_now()
    local now = os.clock()
    if FamHand.last_draw_time >= 0 and (now - FamHand.last_draw_time) < 0.75 then
        return false, string.format("debounced (%.2fs since last draw)", now - FamHand.last_draw_time)
    end
    return true, "ok"
end

function FamHand.mark_drawn_now()
    FamHand.last_draw_time = os.clock()
end

function FamHand.add_card(skill_id, rank, force_allow, meta)
    if not force_allow and #FamHand.cards >= Config.FAM_MAX_HAND then
        return false, "hand full"
    end
    local r = math.max(1, math.min(4, tonumber(rank) or 1))
    local uid = FamHand.next_uid
    FamHand.next_uid = FamHand.next_uid + 1
    local card = {
        id = skill_id,
        rank = r,
        uid = uid,
    }
    if meta then
        for k, v in pairs(meta) do
            card[k] = v
        end
    end
    FamHand.cards[#FamHand.cards + 1] = card
    local sname = FamHand.skill_name(skill_id)
    local rlbl = FamHand.rank_label(r)
    local extra = card.turns_left and (" [turns=" .. tostring(card.turns_left) .. "]") or ""
    log(string.format("Added %s (%s) [uid=%d]%s | hand=%d/%d",
        sname, rlbl, uid, extra, #FamHand.cards, Config.FAM_MAX_HAND))
    UIHooks.emit("fam_card_drawn", {
        skill_id = skill_id,
        skill_name = sname,
        rank = r,
        rank_label = rlbl,
        uid = uid,
        hand_count = #FamHand.cards,
        max_hand = Config.FAM_MAX_HAND,
    })
    UIHooks.emit("fam_hand_updated", {
        cards = FamHand.cards,
        max_hand = Config.FAM_MAX_HAND,
        round = FamHand.round_number,
        turn_seq = FamHand.turn_seq,
        reason = "add_card",
    })
    return true
end

function FamHand.get_passive_alcohol_offset()
    local total = 0
    local names = {}
    for _, c in ipairs(FamHand.cards) do
        local off = Config.PASSIVE_ALCOHOL_OFFSETS[c.id]
        if off then
            total = total + off
            names[#names + 1] = string.format("%s(%+d)", FamHand.skill_name(c.id), off)
        end
    end
    return total, names
end

-- Decrement auto-remove timers on passive BuffDebuff cards after a drink resolves
function FamHand.tick_passive_cards_after_drink()
    local removed = {}
    for i = #FamHand.cards, 1, -1 do
        local c = FamHand.cards[i]
        if Config.PASSIVE_ALCOHOL_OFFSETS[c.id] then
            local left = (tonumber(c.turns_left) or 1) - 1
            c.turns_left = left
            if left <= 0 then
                table.remove(FamHand.cards, i)
                removed[#removed + 1] = FamHand.skill_name(c.id)
                log(string.format("Auto-removed passive %s [uid=%d] | hand=%d/%d",
                    FamHand.skill_name(c.id), c.uid, #FamHand.cards, Config.FAM_MAX_HAND))
            end
        end
    end
    if #removed > 0 then
        UIHooks.emit("fam_hand_updated", {
            cards = FamHand.cards,
            max_hand = Config.FAM_MAX_HAND,
            round = FamHand.round_number,
            turn_seq = FamHand.turn_seq,
            reason = "auto_remove",
        })
    end
    return removed
end

function FamHand.get_card_auto_remove_turns(skill_id)
    local asset = FamHand.get_skill_asset(skill_id)
    if asset then
        local t = tonumber(Helpers.safe_get(asset, "AutoRemoveRemainTurn"))
        if t and t > 0 then
            return t
        end
    end
    return 1
end

function FamHand.is_passive_card(card)
    return card and Config.PASSIVE_ALCOHOL_OFFSETS[card.id] ~= nil
end

function FamHand.draw_random_from_level(level)
    local eff_lv = level or FamHand.get_effective_level()
    local pool = FamHand.get_pool_for_level(eff_lv)
    if #pool == 0 then return false, "empty pool (level 1)" end
    if #FamHand.cards >= Config.FAM_MAX_HAND then return false, "hand full" end

    local pick = pool[math.random(1, #pool)]
    return FamHand.add_card(pick.id, pick.rank, false)
end

-- Pin last_level to current effective level so manual fam_give cards aren't wiped at Round 1 start
function FamHand.pin_current_level()
    FamHand.last_level = FamHand.get_effective_level()
end

-- Ensures Fam has her level-appropriate starting hand when entering Level 2+
function FamHand.ensure_initialized_for_level()
    local lv = FamHand.get_effective_level()
    if lv ~= FamHand.last_level then
        FamHand.last_level = lv
        FamHand.cards = {}
        FamHand.cooldowns = {}
        if lv >= 2 then
            local count = math.min(Config.FAM_STARTING_HAND_COUNT, Config.FAM_MAX_HAND)
            for _ = 1, count do
                FamHand.draw_random_from_level(lv)
            end
            log(string.format("Initialized Fam hand for Level %d (%d cards).", lv, #FamHand.cards))
        else
            log("Level 1 active: Fam has no trick cards (vanilla boss rules only).")
        end
        UIHooks.emit("fam_hand_updated", {
            cards = FamHand.cards,
            max_hand = Config.FAM_MAX_HAND,
            round = FamHand.round_number,
            turn_seq = FamHand.turn_seq,
            reason = "init_level",
        })
    end
end

function FamHand.remove_card_at(index)
    local card = table.remove(FamHand.cards, index)
    if card then
        UIHooks.emit("fam_hand_updated", {
            cards = FamHand.cards,
            max_hand = Config.FAM_MAX_HAND,
            round = FamHand.round_number,
            turn_seq = FamHand.turn_seq,
            reason = "card_used",
        })
    end
    return card
end

function FamHand.mark_card_played(card)
    if not card then return end
    local id = card.id
    FamHand.used_this_turn[id] = (FamHand.used_this_turn[id] or 0) + 1
    local cd = Config.COOLDOWN_TURNS[id]
    if cd and cd > 0 then
        FamHand.cooldowns[id] = FamHand.turn_seq + cd + 1
        local sname = FamHand.skill_name(id)
        log(string.format("%s put on cooldown until turn #%d (%d turn(s)).", sname, FamHand.cooldowns[id], cd))
        UIHooks.emit("fam_cooldown_set", {
            skill_id = id,
            skill_name = sname,
            unlock_turn = FamHand.cooldowns[id],
        })
    end
end

function FamHand.is_card_playable(card, fam_alcohol, unselected_glass_count)
    local id = card.id
    if FamHand.is_passive_card(card) then
        return false, "passive BuffDebuff card"
    end
    local req = FamHand.get_required_alcohol(id, card.rank)
    if fam_alcohol < req then
        return false, string.format("alcohol %d < req %d", fam_alcohol, req)
    end

    local unlock_turn = FamHand.cooldowns[id]
    if unlock_turn and FamHand.turn_seq < unlock_turn then
        return false, string.format("cooldown until turn #%d", unlock_turn)
    end

    local limit = Config.PER_TURN_LIMITS[id]
    if limit and (FamHand.used_this_turn[id] or 0) >= limit then
        return false, string.format("per-turn limit %d reached", limit)
    end

    local S = Config.SKILL_IDS
    if unselected_glass_count <= 1 then
        if id == S.DOUBLE_FIST or id == S.BELL_OF_CONFUSION then
            return false, "blocked at 1 remaining glass"
        end
        if id == S.BREAKTHROUGH and not Config.TURN_MANAGER_ENABLED then
            return false, "MVP guard: won't break last remaining glass"
        end
    end

    return true, "ok"
end

function FamHand.remember_glass(glass)
    if not Helpers.is_valid(glass) then return nil end
    local key = Helpers.safe_name(glass)
    local dd = Helpers.safe_get(glass, "DrinkData")
    local drink_id = tonumber(Helpers.safe_get(dd, "DrinkID")) or 0
    local alc = tonumber(Helpers.safe_get(dd, "Alcohol")) or 0
    local eff = Helpers.safe_get(glass, "EffectToDrink")
    local mult = 1.0
    if eff ~= nil then
        pcall(function()
            local m = tonumber(eff.Multiplier)
            if m and m > 0 then mult = m end
        end)
    end
    local info = {
        drink_id = drink_id,
        alcohol = alc,
        mult = mult,
        effective_alcohol = alc * mult,
        is_water = (drink_id == 30 or alc < 0),
        is_spiritus = (drink_id == 40 or alc >= 9),
    }
    FamHand.known_glasses[key] = info
    pcall(function() glass.bIsKnownToBartender = true end)
    UIHooks.emit("fam_glass_checked", {
        glass_key = key,
        drink_id = drink_id,
        alcohol = alc,
        mult = mult,
    })
    return info
end

function FamHand.get_known_glass(glass)
    if not Helpers.is_valid(glass) then return nil end
    return FamHand.known_glasses[Helpers.safe_name(glass)]
end

function FamHand.format_summary()
    local lines = {}
    local eff_lv = FamHand.get_effective_level()
    lines[#lines + 1] = string.format(
        "--- Fam Hand (EffLevel=%d, Forced=%d, Round=%d, TurnSeq=%d, Cards=%d/%d) ---",
        eff_lv, FamHand.forced_level, FamHand.round_number, FamHand.turn_seq, #FamHand.cards, Config.FAM_MAX_HAND
    )
    if #FamHand.cards == 0 then
        lines[#lines + 1] = "  (empty)"
    else
        for i, c in ipairs(FamHand.cards) do
            if FamHand.is_passive_card(c) then
                local off = Config.PASSIVE_ALCOHOL_OFFSETS[c.id] or 0
                lines[#lines + 1] = string.format("  [%d] ID=%d %s [PASSIVE %+d, turns_left=%s]",
                    i, c.id, FamHand.skill_name(c.id), off, tostring(c.turns_left or 1))
            else
                local req = FamHand.get_required_alcohol(c.id, c.rank)
                local cd = FamHand.cooldowns[c.id]
                local cd_str = (cd and FamHand.turn_seq < cd) and (" [CD until T#" .. cd .. "]") or ""
                lines[#lines + 1] = string.format("  [%d] ID=%d %s (%s) reqAlc=%d%s",
                    i, c.id, FamHand.skill_name(c.id), FamHand.rank_label(c.rank), req, cd_str)
            end
        end
    end

    local known_count = 0
    for _ in pairs(FamHand.known_glasses) do known_count = known_count + 1 end
    lines[#lines + 1] = string.format("  known_glasses (%d):", known_count)
    for k, info in pairs(FamHand.known_glasses) do
        local short = k:match("([^.]+)$") or k
        lines[#lines + 1] = string.format("    %s -> DrinkID=%d Alc=%d (x%.1f = %.1f)",
            short, info.drink_id, info.alcohol, info.mult, info.effective_alcohol)
    end
    return lines
end

return FamHand
