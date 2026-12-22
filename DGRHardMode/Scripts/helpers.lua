-- DGR-HardMode safe helpers for /Script/Bacchus objects
local Config = require("config")

local Helpers = {}

function Helpers.log(msg)
    if Config.DEBUG_LOG then
        print(tostring(msg) .. "\n")
    end
end

function Helpers.is_valid(obj)
    if type(obj) ~= "userdata" then return false end
    local ok, valid = pcall(function()
        return obj:IsValid()
    end)
    return ok and valid == true
end

function Helpers.safe_str(val)
    if val == nil then return "nil" end
    local t = type(val)
    if t == "string" then return val end
    if t == "number" or t == "boolean" then return tostring(val) end
    local ok, s = pcall(function()
        if val.ToString then return val:ToString() end
        if val.GetFullName then return val:GetFullName() end
        return tostring(val)
    end)
    return ok and tostring(s) or "<unprintable>"
end

function Helpers.safe_name(obj)
    if not Helpers.is_valid(obj) then return "Invalid" end
    local ok, n = pcall(function() return obj:GetFullName() end)
    return ok and n or "Unknown"
end

function Helpers.safe_get(obj, fn_or_field, ...)
    if not Helpers.is_valid(obj) then return nil end
    local args = { ... }
    local ok, res = pcall(function()
        if type(fn_or_field) == "function" then
            return fn_or_field(obj, table.unpack(args))
        end
        return obj[fn_or_field]
    end)
    if ok then return res end
    return nil
end

function Helpers.find_first_live(class_name)
    local obj = nil
    pcall(function()
        obj = FindFirstOf(class_name)
    end)
    if Helpers.is_valid(obj) then
        local nm = Helpers.safe_name(obj)
        if nm:find("Default__", 1, true) then
            local fallback = nil
            pcall(function()
                local all = FindAllOf(class_name) or {}
                for _, item in ipairs(all) do
                    if Helpers.is_valid(item) and not Helpers.safe_name(item):find("Default__", 1, true) then
                        fallback = item
                        break
                    end
                end
            end)
            return fallback
        end
        return obj
    end
    return nil
end

function Helpers.get_main_game_subsystem()
    return Helpers.find_first_live("BCS_MainGameSubsystem")
end

function Helpers.get_progress_subsystem()
    return Helpers.find_first_live("BCS_PlayerProgressSubsystem")
end

function Helpers.get_user_settings_subsystem()
    return Helpers.find_first_live("BCS_UserSettingsSubsystem")
end

function Helpers.get_status_check_subsystem()
    return Helpers.find_first_live("BCS_StatusCheckSubsystem")
end

function Helpers.get_input_lock_subsystem()
    return Helpers.find_first_live("BCS_InputLockSubsystem")
end

function Helpers.get_player_controller()
    local ok, pc = pcall(function()
        local UEHelpers = require("UEHelpers")
        return UEHelpers.GetPlayerController()
    end)
    if ok and Helpers.is_valid(pc) then
        return pc
    end
    return Helpers.find_first_live("PlayerController")
end

function Helpers.get_difficulty()
    local prog = Helpers.get_progress_subsystem()
    if not prog then return nil, false end
    local ok, diff = pcall(function() return prog:GetDifficulty() end)
    if not ok or diff == nil then return nil, false end
    -- EBCS_Difficulty: Normal = 0, Hard = 1
    local is_hard = (diff == 1)
    return diff, is_hard
end

function Helpers.is_hard_mode_active()
    local _, is_hard = Helpers.get_difficulty()
    return is_hard
end

function Helpers.get_drinker(target)
    local sub = Helpers.get_main_game_subsystem()
    if not sub then return nil end
    local t = string.lower(tostring(target or ""))
    if t == "player" or t == "p" then
        return Helpers.safe_get(sub, "Player")
    elseif t == "fam" or t == "bartender" or t == "f" or t == "b" then
        return Helpers.safe_get(sub, "Bartender")
    end
    return nil
end

function Helpers.array_to_table(arr)
    local out = {}
    if arr == nil or type(arr) ~= "userdata" then return out end
    -- Prefer indexed access first to avoid RE-UE4SS TArray:ForEach stack corruption (LuaTArray.cpp:141)
    local indexed_ok = false
    local n = 0
    local ok_len = pcall(function() n = arr:GetArrayNum() end)
    if not ok_len or type(n) ~= "number" then
        ok_len = pcall(function() n = #arr end)
    end
    if ok_len and type(n) == "number" and n >= 0 and n < 4096 then
        indexed_ok = pcall(function()
            for i = 1, n do
                local elem = arr[i]
                if type(elem) == "userdata" then
                    local ok_get, inner = pcall(function() return elem:get() end)
                    if ok_get then elem = inner end
                end
                out[#out + 1] = elem
            end
        end)
    end
    if not indexed_ok then
        out = {}
        pcall(function()
            arr:ForEach(function(_, elem)
                local v = elem
                if type(elem) == "userdata" then
                    local ok_get, inner = pcall(function() return elem:get() end)
                    if ok_get then v = inner end
                end
                out[#out + 1] = v
            end)
        end)
    end
    return out
end

function Helpers.refresh_player_hand_ui(prog)
    local notified = false
    local synced = 0
    if prog and Helpers.is_valid(prog) then
        notified = pcall(function()
            prog:NotifyCurrentSkillItemsRearranged()
        end)
        local hand = Helpers.array_to_table(Helpers.safe_get(prog, "CurrentSkillItems"))
        pcall(function()
            local widgets = FindAllOf("BCS_HandCardsWidget") or {}
            for _, w in ipairs(widgets) do
                if Helpers.is_valid(w) and not Helpers.safe_name(w):find("Default__", 1, true) then
                    local ok_s = pcall(function() w:SyncHandCards(hand) end)
                    if ok_s then synced = synced + 1 end
                end
            end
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
    return notified, synced
end

-- Grants SkillEffect.Drink.Skip.Player on MainGameDirector until turn-end so
-- GA_MainGameState_SelectGlassBartender does NOT bounce back to SelectGlassPlayer
-- when IsSelectedByPlayerAndBartender() sees count(SelectedBy != nullptr) == 1 < 2
-- after Fam skipped her glass pick via Breakthrough.
function Helpers.activate_skip_select_glass_on_director(sub)
    sub = sub or Helpers.get_main_game_subsystem()
    if not Helpers.is_valid(sub) then
        return false, "MainGameSubsystem invalid"
    end
    local skip_path = "/Game/Bacchus/Gameplay/MainGame/SkillItem/Skill/Ability/GA_SkillEffect_SkipSelectGlass.GA_SkillEffect_SkipSelectGlass_C"
    local skip_cls = nil
    pcall(function() skip_cls = StaticFindObject(skip_path) end)
    if not Helpers.is_valid(skip_cls) then
        pcall(function() skip_cls = LoadAsset(skip_path) end)
    end
    local lib = nil
    pcall(function()
        lib = StaticFindObject("/Script/Bacchus.Default__BCS_AbilitySystemFunctionLibrary")
    end)
    if not Helpers.is_valid(skip_cls) or not Helpers.is_valid(lib) then
        return false, "GA_SkillEffect_SkipSelectGlass_C or AbilitySystemFunctionLibrary unavailable"
    end
    local ok_act, act_err = pcall(function()
        lib:GiveAbilityAndActivateOnceOnDirector(sub, skip_cls, {})
    end)
    if not ok_act then
        return false, tostring(act_err)
    end
    return true, "ok"
end

return Helpers
