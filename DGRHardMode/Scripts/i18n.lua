-- DGR-HardMode localization (RU / EN baseline, extensible for future languages)
local Config = require("config")

local I18N = {}

I18N.SUPPORTED = {
    en = true,
    ru = true,
}

I18N.STRINGS = {
    en = {
        mod_loaded = "[DGR-HardMode] Loaded v%s (lang: %s). Press ` (Tilde) for console, type 'dgr help'.",
        console_ready = "[DGR-HardMode] Dev console ready (key: %s). Type 'dgr help' for commands.",
        console_failed = "[DGR-HardMode] Failed to create/configure UConsole: %s",
        help_header = "=== DGR-HardMode Developer Console ===",
        help_body = table.concat({
            "  dgr help                    - Show this help",
            "  dgr state                   - Print current match state (difficulty, level, round, alcohol, glasses, cards)",
            "  dgr dump [filename]         - Dump loaded GA_MainGameState_*, GA_Fam_*, DA_GameLevel_*, Rule, SkillItems",
            "  dgr alc <player|fam> <val>  - Set current alcohol",
            "  dgr alcmax <player|fam> <v> - Set max alcohol",
            "  dgr coin <val>              - Set player coins",
            "  dgr level <1-5>             - Set current game level index",
            "  dgr glass                   - Reveal all glasses on board (debug)",
            "  dgr lang <ru|en>            - Switch mod language",
        }, "\n"),
        err_no_subsys = "MainGameSubsystem not available (are you in a match?).",
        err_no_progress = "PlayerProgressSubsystem not available.",
        err_bad_args = "Invalid arguments. Type 'dgr help'.",
        err_no_drinker = "Target drinker (%s) not found.",
        err_no_status = "DrinkerStatus component not found on %s.",
        err_no_board = "GlassPlacementHandler not found.",
        err_unknown_cmd = "Unknown subcommand '%s'. Type 'dgr help'.",
        err_unknown_lang = "Unsupported language '%s'. Available: ru, en.",
        ok_lang = "Language switched to: %s",
        ok_alc = "Set %s alcohol = %d",
        ok_alcmax = "Set %s max alcohol = %d",
        ok_coin = "Set coins = %d",
        ok_level = "Set game level = %d",
        ok_glass = "Revealed %d glass(es) on board.",
        ok_dump = "Live dump written to: %s (%d lines)",
        err_dump = "Failed to write dump to %s: %s",
        state_header = "--- DGR Match State ---",
        state_diff = "Difficulty: %s (Hard=%s)",
        state_level = "GameLevel: %s | Round: %s | Turn: %s | Phase: %s",
        state_coins = "Coins: %s | FamRuleGauge: %s",
        state_drinker = "%s: Alcohol %s / %s (%.1f%%) | Bust=%s",
        state_fam_skills = "Active Fam Skills (%d): %s",
        state_glasses = "Glasses on Board (%d):",
        state_player_hand = "Player Skill Hand (%d):",
        -- Stage 3 (v1.0) Player-facing HUD UI strings
        hud_turn_player = "Turn: You",
        hud_turn_fam = "Turn: Fam",
        hud_tricks = "Tricks: %d/%d",
        hud_fam_cards = "Fam's Cards",
        hud_btn_fam_hand = "Check Fam's hand",
        hud_btn_back = "Back",
        hud_fam_empty = "Fam currently has no cards in hand.",
        hud_fam_category_trick = "Drunk Trick",
        hud_fam_category_passive = "Passive Effect",
        hud_fam_rank_fmt = "%s Lv.%d",
        hud_fam_rank_max_fmt = "%s MAX",
        hud_fam_meta_req = "Required alcohol: %d",
        hud_fam_meta_cd = "Cooldown: %d turn(s)",
        hud_fam_meta_ready = "Ready",
        hud_fam_meta_turns = "Turns remaining: %d",
        hud_fam_cd_badge = "CD: %d",
        hud_fam_hover_hint = "Hover over a card to inspect its description and status.",
        hud_bell_one_more = "ONE MORE",
        hud_cheer_skipped = "Empty board — Draw!",
        hud_deny_cooldown = "Cooldown: %d turn(s)",
        hud_deny_turn_cap = "Turn trick limit (%d/%d)",
        hud_deny_card_limit = "Per-turn card limit reached",
        hud_deny_low_glass = "Needs >= 2 free glasses",
        card_adrenaline_name = "Adrenaline",
        -- Per-rank descriptions for Adrenaline (edit here freely; Lv.1..3 stay "???" until MAX)
        card_adrenaline_desc_lv1 = "???",
        card_adrenaline_desc_lv2 = "???",
        card_adrenaline_desc_lv3 = "???",
        card_adrenaline_desc_lv4 = "Steal a chosen card from Femme's hand.",
        card_adrenaline_desc = "Steal a chosen card from Femme's hand.",
        card_adrenaline_unlock_req = "Unlock: max out Check, Double-Fist, and Cool Off.",
        soul_dareka03_desc = 'The "Check," "Double-Fist," and "Cool Off" Drunken Deception cards will be enhanced, and the "Adrenaline" Drunken Deception card is unlocked. Their Lv. MAX effects become available once your intoxication is high enough.',
        -- Liver Shot (ID=302) & TrickList dividing frame (edit these strings freely!)
        card_liver_shot_name = "Liver Shot",
        card_liver_shot_desc_lv1 = "Break 1 random card in Femme's hand and inflict Heavy Drunk Lv.1 (+1 alcohol).",
        card_liver_shot_desc_lv2 = "Break 1 random card in Femme's hand and inflict Heavy Drunk Lv.2 (+2 alcohol).",
        card_liver_shot_desc_lv3 = "Break 1 random card in Femme's hand and inflict Heavy Drunk Lv.3 (+3 alcohol).",
        card_liver_shot_desc_lv4 = "Break 1 random card in Femme's hand and inflict Heavy Drunk MAX (+4 alcohol).",
        card_liver_shot_desc = "Break 1 random card in Femme's hand and inflict Heavy Drunk.",
        card_liver_shot_unlock_req = "Unlock: max out Doping.",
        soul_gluttony04_desc = 'The "Doping" Drunken Deception card will be enhanced, and the new "Liver Shot" card is unlocked (10% chance to replace Doping with Liver Shot). Its Lv. MAX effect becomes available once your intoxication is high enough.',
        tricklist_standard_heading = "Standard Cards",
        hud_fam_steal_header = "Pick a card to steal",
        hud_adrenaline_wasted = "Adrenaline wasted — Femme's hand is empty",
    },
    ru = {
        mod_loaded = "[DGR-HardMode] Загружен v%s (язык: %s). Нажми ` (ё/Tilde) для консоли, команда 'dgr help'.",
        console_ready = "[DGR-HardMode] Консоль разработчика готова (клавиша: %s). Команды: 'dgr help'.",
        console_failed = "[DGR-HardMode] Не удалось создать/настроить UConsole: %s",
        help_header = "=== Консоль разработчика DGR-HardMode ===",
        help_body = table.concat({
            "  dgr help                    - Показать справку",
            "  dgr state                   - Показать состояние матча (сложность, уровень, раунд, алкоголь, рюмки, карты)",
            "  dgr dump [файл]             - Выгрузить GA_MainGameState_*, GA_Fam_*, DA_GameLevel_*, Rule, SkillItems",
            "  dgr alc <player|fam> <знач> - Установить текущее опьянение",
            "  dgr alcmax <player|fam> <v> - Установить лимит опьянения",
            "  dgr coin <знач>             - Установить монеты игрока",
            "  dgr level <1-5>             - Установить текущий уровень игры",
            "  dgr glass                   - Открыть все рюмки на столе (отладка)",
            "  dgr lang <ru|en>            - Переключить язык мода",
        }, "\n"),
        err_no_subsys = "MainGameSubsystem недоступен (ты точно внутри матча?).",
        err_no_progress = "PlayerProgressSubsystem недоступен.",
        err_bad_args = "Неверные аргументы. Введи 'dgr help'.",
        err_no_drinker = "Цель (%s) не найдена.",
        err_no_status = "Компонент DrinkerStatus не найден у %s.",
        err_no_board = "GlassPlacementHandler не найден.",
        err_unknown_cmd = "Неизвестная подкоманда '%s'. Введи 'dgr help'.",
        err_unknown_lang = "Язык '%s' не поддерживается. Доступно: ru, en.",
        ok_lang = "Язык переключён на: %s",
        ok_alc = "Алкоголь %s установлен: %d",
        ok_alcmax = "Лимит алкоголя %s установлен: %d",
        ok_coin = "Монеты установлены: %d",
        ok_level = "Уровень игры установлен: %d",
        ok_glass = "Открыто рюмок на столе: %d",
        ok_dump = "Дамп записан в: %s (%d строк)",
        err_dump = "Не удалось записать дамп в %s: %s",
        state_header = "--- Состояние матча DGR ---",
        state_diff = "Сложность: %s (Hard=%s)",
        state_level = "Уровень: %s | Раунд: %s | Ход: %s | Фаза: %s",
        state_coins = "Монеты: %s | Шкала правил Фемм: %s",
        state_drinker = "%s: Алкоголь %s / %s (%.1f%%) | Bust=%s",
        state_fam_skills = "Активные правила Фемм (%d): %s",
        state_glasses = "Рюмки на столе (%d):",
        state_player_hand = "Карты в руке игрока (%d):",
        -- Stage 3 (v1.0) Player-facing HUD UI strings
        hud_turn_player = "Ход: Ты",
        hud_turn_fam = "Ход: Фамм",
        hud_tricks = "Трюки: %d/%d",
        hud_fam_cards = "Карты Фамм",
        hud_btn_fam_hand = "Проверить руку Фамм",
        hud_btn_back = "Назад",
        hud_fam_empty = "У Фамм сейчас нет карт в руке.",
        hud_fam_category_trick = "Хмельной трюк",
        hud_fam_category_passive = "Пассивный эффект",
        hud_fam_rank_fmt = "%s ур. %d",
        hud_fam_rank_max_fmt = "%s MAX",
        hud_fam_meta_req = "Нужно опьянения: %d",
        hud_fam_meta_cd = "КД: ещё %d ход(а)",
        hud_fam_meta_ready = "Готово",
        hud_fam_meta_turns = "Осталось ходов: %d",
        hud_fam_cd_badge = "КД: %d",
        hud_fam_hover_hint = "Наведите на карту, чтобы увидеть описание и статус.",
        hud_bell_one_more = "ЕЩЕ ОДНУ",
        hud_cheer_skipped = "Стол пуст — ничья!",
        hud_deny_cooldown = "Перезарядка: %d ход(а)",
        hud_deny_turn_cap = "Лимит трюков за ход (%d/%d)",
        hud_deny_card_limit = "Лимит карты за ход",
        hud_deny_low_glass = "Нужно >= 2 свободных рюмок",
        card_adrenaline_name = "Адреналин",
        -- Описания Адреналина по уровням (можно менять вручную прямо здесь; ур. 1-3 = "???")
        card_adrenaline_desc_lv1 = "???",
        card_adrenaline_desc_lv2 = "???",
        card_adrenaline_desc_lv3 = "???",
        card_adrenaline_desc_lv4 = "Украсть выбранную карту из руки Фамм.",
        card_adrenaline_desc = "Украсть выбранную карту из руки Фамм.",
        card_adrenaline_unlock_req = "Условие: прокачайте Проверка, Две руки и Охлаждение до MAX.",
        soul_dareka03_desc = "Хмельные трюки «Проверка», «Две руки» и «Охлаждение» усиливаются, открывается хмельной трюк «Адреналин». В зависимости от опьянения открывается эффект ур. MAX.",
        -- Удар по печени (ID=302) и заголовок рамки в «Хмельном трюке» (можно менять вручную прямо здесь!)
        card_liver_shot_name = "Удар по печени",
        card_liver_shot_desc_lv1 = "Сломать 1 случайную карту в руке Фамм и наложить «Тяжёлое похмелье» ур. 1 (+1 к опьянению).",
        card_liver_shot_desc_lv2 = "Сломать 1 случайную карту в руке Фамм и наложить «Тяжёлое похмелье» ур. 2 (+2 к опьянению).",
        card_liver_shot_desc_lv3 = "Сломать 1 случайную карту в руке Фамм и наложить «Тяжёлое похмелье» ур. 3 (+3 к опьянению).",
        card_liver_shot_desc_lv4 = "Сломать 1 случайную карту в руке Фамм и наложить «Тяжёлое похмелье» ур. MAX (+4 к опьянению).",
        card_liver_shot_desc = "Сломать 1 случайную карту в руке Фамм и наложить «Тяжёлое похмелье».",
        card_liver_shot_unlock_req = "Условие: прокачайте Допинг до MAX.",
        soul_gluttony04_desc = "Трюк «Допинг» усиливается, открывается новая карта «Удар по печени» (с шансом 10% заменит карту «Допинг» на «Удар по печени»). В зависимости от опьянения открывается эффект ур. MAX.",
        tricklist_standard_heading = "Стандартные карты",
        hud_fam_steal_header = "Выберите карту для кражи",
        hud_adrenaline_wasted = "Адреналин сгорел — рука Фамм пуста",
    },
}

I18N.current_lang = Config.LANGUAGE_OVERRIDE or "en"

function I18N.detect_language()
    if Config.LANGUAGE_OVERRIDE and I18N.SUPPORTED[Config.LANGUAGE_OVERRIDE] then
        I18N.current_lang = Config.LANGUAGE_OVERRIDE
        return I18N.current_lang
    end

    -- Check game culture via KismetInternationalizationLibrary if available
    local ok, culture = pcall(function()
        local klib = StaticFindObject("/Script/Engine.Default__KismetInternationalizationLibrary")
        if klib and klib:IsValid() then
            return klib:GetCurrentCulture():ToString()
        end
        return nil
    end)

    if ok and type(culture) == "string" and #culture >= 2 then
        local prefix = string.lower(string.sub(culture, 1, 2))
        if I18N.SUPPORTED[prefix] then
            I18N.current_lang = prefix
            return I18N.current_lang
        end
    end

    -- Fallback: check Windows env LANG / locale hint
    local env_lang = os.getenv("LANG") or os.getenv("LC_ALL") or ""
    if string.lower(env_lang):find("^ru") then
        I18N.current_lang = "ru"
    else
        I18N.current_lang = "en"
    end
    return I18N.current_lang
end

function I18N.set_language(lang)
    if type(lang) ~= "string" then return false end
    local l = string.lower(lang)
    if not I18N.SUPPORTED[l] then return false end
    I18N.current_lang = l
    return true
end

function I18N.get_language()
    return I18N.current_lang
end

function I18N.t(key, ...)
    local dict = I18N.STRINGS[I18N.current_lang] or I18N.STRINGS.en
    local template = dict[key] or I18N.STRINGS.en[key] or key
    if select("#", ...) > 0 then
        local ok, formatted = pcall(string.format, template, ...)
        if ok then return formatted end
    end
    return template
end

-- Pluralized cooldown message: "Доступно через N ход(а/ов)" / "Available in N turn(s)"
function I18N.format_available_in(turns)
    local n = math.max(1, math.floor(tonumber(turns) or 1))
    if I18N.current_lang == "ru" then
        local m100 = n % 100
        local m10 = n % 10
        local unit = "ходов"
        if m10 == 1 and m100 ~= 11 then
            unit = "ход"
        elseif m10 >= 2 and m10 <= 4 and (m100 < 12 or m100 > 14) then
            unit = "хода"
        end
        return string.format("Доступно через %d %s", n, unit)
    end
    return (n == 1) and "Available in 1 turn" or string.format("Available in %d turns", n)
end

return I18N
