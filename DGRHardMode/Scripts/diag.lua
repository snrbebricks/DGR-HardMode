-- DGR-HardMode runtime diagnostic dumper (strictly EN output)
local Config = require("config")
local Helpers = require("helpers")

local Diag = {}

local function write_lines(path, lines)
    local f, err = io.open(path, "w")
    if not f then
        return false, err
    end
    f:write(table.concat(lines, "\n"))
    f:write("\n")
    f:close()
    return true, #lines
end

local function dump_class_functions(lines, class_obj)
    if not Helpers.is_valid(class_obj) then return end
    local count = 0
    local ok = pcall(function()
        class_obj:ForEachFunction(function(fn)
            if Helpers.is_valid(fn) then
                lines[#lines + 1] = "    UFUNC: " .. Helpers.safe_str(fn:GetFName())
                count = count + 1
            end
        end)
    end)
    if not ok or count == 0 then
        pcall(function()
            local ref = class_obj:Reflection()
            if ref then
                ref:ForEachFunction(function(fn)
                    if Helpers.is_valid(fn) then
                        lines[#lines + 1] = "    UFUNC: " .. Helpers.safe_str(fn:GetFName())
                    end
                end)
            end
        end)
    end
end

local function dump_class_properties(lines, class_obj)
    if not Helpers.is_valid(class_obj) then return end
    pcall(function()
        class_obj:ForEachProperty(function(prop)
            if Helpers.is_valid(prop) then
                lines[#lines + 1] = "    UPROP: " .. Helpers.safe_str(prop:GetFName())
            end
        end)
    end)
end

local function dump_drinker_status(lines, label, drinker)
    if not Helpers.is_valid(drinker) then
        lines[#lines + 1] = label .. ": <invalid>"
        return
    end
    local status = Helpers.safe_get(drinker, "DrinkerStatus")
    if not Helpers.is_valid(status) then
        lines[#lines + 1] = label .. ": DrinkerStatus=<invalid>"
        return
    end
    lines[#lines + 1] = string.format(
        "  %s: Alcohol=%s / %s (DefaultMax=%s, Pct=%s) | Bust=%s | Level=%s | TotalTP=%s",
        label,
        tostring(Helpers.safe_get(status, "AlcoholCurrent")),
        tostring(Helpers.safe_get(status, "AlcoholMax")),
        tostring(Helpers.safe_get(status, "DefaultAlcoholMax")),
        tostring(Helpers.safe_get(status, "AlcoholCurrentPercent")),
        tostring(Helpers.safe_get(status, "bBusted")),
        tostring(Helpers.safe_get(status, "Level")),
        tostring(Helpers.safe_get(status, "TotalTP"))
    )
end

local function dump_skill_item(lines, item)
    if not Helpers.is_valid(item) then return end
    local id = Helpers.safe_get(item, "SkillItemID")
    local name = Helpers.safe_str(Helpers.safe_get(item, "ItemName"))
    local enabled = Helpers.safe_get(item, "bIsEnabled")
    local special = Helpers.safe_get(item, "bIsSpecial")
    local req = Helpers.safe_get(item, "RequiredAlcohol")
    local req_pct = Helpers.safe_get(item, "bRequiredAlcoholIsPercentage")
    local req_mode = Helpers.safe_get(item, "RankRequiredAlcoholMode")
    local unopen = Helpers.safe_get(item, "bRequiresUnopenedGlass")
    local auto_rm = Helpers.safe_get(item, "bAutoRemove")
    local rank_reqs = Helpers.array_to_table(Helpers.safe_get(item, "RankRequiredAlcohol"))
    local rank_str_parts = {}
    for _, v in ipairs(rank_reqs) do
        rank_str_parts[#rank_str_parts + 1] = tostring(v)
    end
    lines[#lines + 1] = string.format(
        "  [ID=%s] %s | name='%s' | enabled=%s special=%s unopen=%s autoRm=%s | req=%s (isPct=%s mode=%s ranks=[%s])",
        tostring(id),
        Helpers.safe_name(item),
        name,
        tostring(enabled),
        tostring(special),
        tostring(unopen),
        tostring(auto_rm),
        tostring(req),
        tostring(req_pct),
        tostring(req_mode),
        table.concat(rank_str_parts, ",")
    )
end

function Diag.run_live_dump(filename)
    local out_name = filename or Config.LIVE_DUMP_FILENAME
    local out_path = Config.DUMP_DIR .. "/" .. out_name
    local lines = {}

    lines[#lines + 1] = "=== DGR-HardMode Live Diagnostic Dump (EN) ==="
    lines[#lines + 1] = "Timestamp: " .. os.date("%Y-%m-%d %H:%M:%S")
    lines[#lines + 1] = ""

    -- 1. Difficulty & progress
    local prog = Helpers.get_progress_subsystem()
    lines[#lines + 1] = "[1] PlayerProgressSubsystem"
    if prog then
        local diff, is_hard = Helpers.get_difficulty()
        lines[#lines + 1] = string.format("  Difficulty=%s (IsHard=%s)", tostring(diff), tostring(is_hard))
        lines[#lines + 1] = string.format(
            "  GameLevel=%s (Max=%s) | Round=%s | ClearedRound=%s | Coins=%s | PlayerLevel=%s | HandLimit=%s",
            tostring(Helpers.safe_get(prog, function(o) return o:GetCurrentGameLevel() end)),
            tostring(Helpers.safe_get(prog, function(o) return o:GetMaxGameLevel() end)),
            tostring(Helpers.safe_get(prog, function(o) return o:GetCurrentRoundIndex() end)),
            tostring(Helpers.safe_get(prog, function(o) return o:GetClearedRoundIndex() end)),
            tostring(Helpers.safe_get(prog, function(o) return o:GetCoin() end)),
            tostring(Helpers.safe_get(prog, function(o) return o:GetPlayerLevel() end)),
            tostring(Helpers.safe_get(prog, function(o) return o:GetHandLimit() end))
        )
        lines[#lines + 1] = string.format(
            "  AlcoholMax=%s (Base=%s) | LP=%s/%s | InChallenge=%s",
            tostring(Helpers.safe_get(prog, function(o) return o:GetAlcoholMax() end)),
            tostring(Helpers.safe_get(prog, function(o) return o:GetBaseAlcoholMax() end)),
            tostring(Helpers.safe_get(prog, function(o) return o:GetLP() end)),
            tostring(Helpers.safe_get(prog, function(o) return o:GetMaxLP() end)),
            tostring(Helpers.safe_get(prog, function(o) return o:IsInChallengeMode() end))
        )

        lines[#lines + 1] = ""
        lines[#lines + 1] = "[1b] GameLevelData (Levels 1..4 full, Level 5 summary)"
        for lvl = 1, 5 do
            local gl = Helpers.safe_get(prog, function(o) return o:GetGameLevelData(lvl) end)
            if Helpers.is_valid(gl) then
                local rounds = Helpers.array_to_table(Helpers.safe_get(gl, "Rounds"))
                lines[#lines + 1] = string.format(
                    "  Level %d: %s (LevelIndex=%s, RerollCostBase=%s, ComboChance=%s, Rounds=%d)",
                    lvl,
                    Helpers.safe_name(gl),
                    tostring(Helpers.safe_get(gl, "LevelIndex")),
                    tostring(Helpers.safe_get(gl, "RerollCostBase")),
                    tostring(Helpers.safe_get(gl, "FamSkillComboBaseChance")),
                    #rounds
                )
                if lvl <= 4 then
                    for ri, rd in ipairs(rounds) do
                        local fam_max = nil
                        pcall(function() fam_max = rd.FamAlcoholMax end)
                        lines[#lines + 1] = string.format("    Round[%d]: FamAlcoholMax=%s (x1.5=%s)",
                            ri, tostring(fam_max),
                            fam_max and tostring(math.floor(fam_max * 1.5 + 0.5)) or "?")
                    end
                elseif #rounds > 0 then
                    local f1, fN = nil, nil
                    pcall(function() f1 = rounds[1].FamAlcoholMax end)
                    pcall(function() fN = rounds[#rounds].FamAlcoholMax end)
                    lines[#lines + 1] = string.format("    Round[1]=%s .. Round[%d]=%s (base)",
                        tostring(f1), #rounds, tostring(fN))
                end
            else
                lines[#lines + 1] = string.format("  Level %d: <not loaded>", lvl)
            end
        end
    else
        lines[#lines + 1] = "  <not available>"
    end

    lines[#lines + 1] = ""

    -- 2. MainGameSubsystem & drinkers
    local sub = Helpers.get_main_game_subsystem()
    lines[#lines + 1] = "[2] MainGameSubsystem"
    if sub then
        lines[#lines + 1] = string.format(
            "  Phase=%s | Turn=%s | RoundNum=%s | ReverseGlass=%s | FamRuleGauge=%s/%s | FamAlcoholMax=%s",
            tostring(Helpers.safe_get(sub, "CurrentPhase")),
            tostring(Helpers.safe_get(sub, "CurrentTurn")),
            tostring(Helpers.safe_get(sub, function(o) return o:GetCurrentRoundNumber() end)),
            tostring(Helpers.safe_get(sub, "bIsReverseGlassSelect")),
            tostring(Helpers.safe_get(sub, "FamRuleGauge")),
            tostring(Helpers.safe_get(sub, function(o) return o:GetFamRuleGaugeMax() end)),
            tostring(Helpers.safe_get(sub, function(o) return o:GetCurrentFamAlcoholMax() end))
        )
        dump_drinker_status(lines, "Player", Helpers.safe_get(sub, "Player"))
        dump_drinker_status(lines, "Bartender (Fam)", Helpers.safe_get(sub, "Bartender"))

        -- Active Fam rules
        local fam_skills = Helpers.array_to_table(Helpers.safe_get(sub, "CurrentFamSkills"))
        lines[#lines + 1] = string.format("  CurrentFamSkills (%d):", #fam_skills)
        for i, fs in ipairs(fam_skills) do
            lines[#lines + 1] = string.format("    [%d] %s", i, Helpers.safe_name(fs))
        end

        -- Glasses on board
        local gph = Helpers.safe_get(sub, "GlassPlacementHandler")
        if Helpers.is_valid(gph) then
            local glasses = Helpers.array_to_table(Helpers.safe_get(gph, "GlassesOnBoard"))
            lines[#lines + 1] = string.format("  GlassesOnBoard (%d):", #glasses)
            for i, g in ipairs(glasses) do
                if Helpers.is_valid(g) then
                    local dd = Helpers.safe_get(g, "DrinkData")
                    lines[#lines + 1] = string.format(
                        "    [%d] %s | DrinkID=%s Alc=%s Final=%s Special=%s | openP=%s knowP=%s knowF=%s | sel=%s",
                        i,
                        Helpers.safe_name(g),
                        tostring(Helpers.safe_get(dd, "DrinkID")),
                        tostring(Helpers.safe_get(dd, "Alcohol")),
                        tostring(Helpers.safe_get(dd, "FinalAlcohol")),
                        tostring(Helpers.safe_get(dd, "bIsSpecial")),
                        tostring(Helpers.safe_get(g, "bIsOpenedToPlayer")),
                        tostring(Helpers.safe_get(g, "bIsKnownToPlayer")),
                        tostring(Helpers.safe_get(g, "bIsKnownToBartender")),
                        Helpers.safe_name(Helpers.safe_get(g, "SelectedBy"))
                    )
                end
            end
        end

        -- MainGameRule summary
        local rule = Helpers.safe_get(sub, "MainGameRule")
        if Helpers.is_valid(rule) then
            lines[#lines + 1] = ""
            lines[#lines + 1] = "[3] MainGameRule"
            lines[#lines + 1] = "  " .. Helpers.safe_name(rule)
            local hm = Helpers.safe_get(rule, "HardModifiers")
            if hm ~= nil then
                local fields = {
                    "SpecialDrinkRateMultiplier",
                    "DrinkRerollCostMultiplier",
                    "FamRuleChangeCostMultiplier",
                    "TrickUseCoinCostMultiplier",
                    "SoulCostMultiplier",
                    "XPMultiplier",
                    "FamAlcoholMaxMultiplier",
                }
                for _, fn in ipairs(fields) do
                    local v = nil
                    pcall(function() v = hm[fn] end)
                    lines[#lines + 1] = string.format("  HardModifiers.%s = %s", fn, tostring(v))
                end
            end
            lines[#lines + 1] = string.format(
                "  OverkillAlcoholMargin=%s | InitialCoins=%s | InitialAlcoholMax=%s | FamRuleGaugeMax=%s",
                tostring(Helpers.safe_get(rule, "OverkillAlcoholMargin")),
                tostring(Helpers.safe_get(rule, "InitialCoins")),
                tostring(Helpers.safe_get(rule, "InitialAlcoholMax")),
                tostring(Helpers.safe_get(rule, "FamRuleGaugeMax"))
            )
        end
    else
        lines[#lines + 1] = "  <not available (enter a match)>"
    end

    -- 4. Full scan via ForEachUObject for State Machine & Ability Classes
    lines[#lines + 1] = ""
    lines[#lines + 1] = "[4] State Machine & Ability Classes (via ForEachUObject)"
    local patterns = { "GA_MainGameState_", "GA_Fam", "BP_MainGameDirector", "BP_MainGame", "GA_SkillEffect_" }
    local seen_classes = {}
    local found_classes = {}

    local ok_iter = pcall(function()
        ForEachUObject(function(obj)
            if not Helpers.is_valid(obj) then return end
            local is_cls = false
            pcall(function() is_cls = obj:IsClass() end)
            if not is_cls then return end
            local cname = Helpers.safe_name(obj)
            if seen_classes[cname] then return end
            for _, pat in ipairs(patterns) do
                if cname:find(pat, 1, true) then
                    seen_classes[cname] = true
                    found_classes[#found_classes + 1] = { name = cname, obj = obj }
                    break
                end
            end
        end)
    end)

    if not ok_iter then
        lines[#lines + 1] = "  ERR: ForEachUObject failed"
    end

    table.sort(found_classes, function(a, b) return a.name < b.name end)
    lines[#lines + 1] = string.format("  Total matched classes: %d", #found_classes)
    for _, entry in ipairs(found_classes) do
        local cls = entry.obj
        local super_name = "None"
        pcall(function()
            local sup = cls:GetSuperStruct()
            if Helpers.is_valid(sup) then
                super_name = Helpers.safe_name(sup)
            end
        end)
        lines[#lines + 1] = string.format("  CLASS: %s (Super: %s)", entry.name, super_name)

        -- If it's a MainGameStateAbility, inspect its CDO NextStateAbilityClass!
        if entry.name:find("GA_MainGameState_", 1, true) then
            pcall(function()
                local cdo = cls:GetCDO()
                if Helpers.is_valid(cdo) then
                    local next_cls = Helpers.safe_get(cdo, "NextStateAbilityClass")
                    local sc_phase = Helpers.safe_get(cdo, "StatusCheckPhase")
                    local end_fam = Helpers.safe_get(cdo, "bEndsFamSkillOnBegin")
                    lines[#lines + 1] = string.format(
                        "    CDO: NextState=%s | StatusCheckPhase=%s | EndsFamSkill=%s",
                        Helpers.safe_name(next_cls),
                        tostring(sc_phase),
                        tostring(end_fam)
                    )
                end
            end)
        end

        dump_class_properties(lines, cls)
        dump_class_functions(lines, cls)
    end

    -- 4b. Also list live instances of GA_MainGameState_* / AbilitySet on Director
    lines[#lines + 1] = ""
    lines[#lines + 1] = "[4b] MainGameDirector AbilitySet"
    if sub then
        local dir = Helpers.safe_get(sub, "MainGameDirector")
        lines[#lines + 1] = "  Director: " .. Helpers.safe_name(dir)
        local aset = Helpers.safe_get(dir, "AbilitySet")
        lines[#lines + 1] = "  AbilitySet: " .. Helpers.safe_name(aset)
        if Helpers.is_valid(aset) then
            local granted = Helpers.array_to_table(Helpers.safe_get(aset, "GrantedGameplayAbilities"))
            lines[#lines + 1] = string.format("  GrantedGameplayAbilities (%d):", #granted)
            for i, ga in ipairs(granted) do
                local cls_name = "?"
                pcall(function() cls_name = Helpers.safe_name(ga.Ability) end)
                lines[#lines + 1] = string.format("    [%d] %s", i, cls_name)
            end
        end
    end

    -- 5. Loaded SkillItemDataAssets
    lines[#lines + 1] = ""
    lines[#lines + 1] = "[5] Loaded UBCS_SkillItemDataAsset"
    local seen_items = {}
    pcall(function()
        local items = FindAllOf("BCS_SkillItemDataAsset") or {}
        for _, item in ipairs(items) do
            if Helpers.is_valid(item) then
                local n = Helpers.safe_name(item)
                if not n:find("Default__", 1, true) and not seen_items[n] then
                    seen_items[n] = true
                    dump_skill_item(lines, item)
                end
            end
        end
    end)

    -- 6. Loaded DrinkDataAssets
    lines[#lines + 1] = ""
    lines[#lines + 1] = "[6] Loaded UBCS_DrinkDataAsset (unique templates)"
    local seen_drinks = {}
    pcall(function()
        local drinks = FindAllOf("BCS_DrinkDataAsset") or {}
        for _, d in ipairs(drinks) do
            if Helpers.is_valid(d) then
                local n = Helpers.safe_name(d)
                if not n:find("Default__", 1, true) and not n:find("Transient", 1, true) and not seen_drinks[n] then
                    seen_drinks[n] = true
                    lines[#lines + 1] = string.format(
                        "  [ID=%s] %s | Alc=%s Special=%s TransformOnly=%s",
                        tostring(Helpers.safe_get(d, "DrinkID")),
                        n,
                        tostring(Helpers.safe_get(d, "Alcohol")),
                        tostring(Helpers.safe_get(d, "bIsSpecial")),
                        tostring(Helpers.safe_get(d, "bDrawOnlyByTransform"))
                    )
                end
            end
        end
    end)

    -- 7. Write file (with fallback to ue4ss working dir if repo path unreachable)
    local ok, res = write_lines(out_path, lines)
    if not ok then
        local fallback = out_name
        local ok2, res2 = write_lines(fallback, lines)
        if ok2 then
            return true, fallback, res2
        end
        return false, out_path, res
    end
    return true, out_path, res
end

return Diag
