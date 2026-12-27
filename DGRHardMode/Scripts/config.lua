-- DGR-HardMode configuration
local Config = {
    MOD_NAME = "DGR-HardMode",
    MOD_VERSION = "1.1.0",

    -- Only apply gameplay difficulty changes on Hard difficulty (EBCS_Difficulty.Hard == 1).
    -- Dev console and diagnostics work regardless of difficulty.
    HARD_MODE_ONLY = true,

    -- Stage 1 MVP: Fam plays cards before selecting her glass (vanilla turn order).
    STAGE1_ENABLED = true,
    -- Step 2A: Symmetric player-side restrictions (2-turn cooldowns, 3-trick cap, per-card limits, <=1 glass block).
    PLAYER_RULES_ENABLED = true,
    -- Step 2B: Symmetric alternating turns, glass locking, Bell mirror, empty-board Breakthrough Cheer skip.
    TURN_MANAGER_ENABLED = true,
    -- Step 2C: Fam hand inspection (StatusCheck hooks) & custom cards skeleton (Bad Buzz / Adrenaline).
    CUSTOM_CARDS_ENABLED = true,
    -- Stage 3 (v1.0): Native UMG HUD overlay (Turn indicator, Trick counter, Fam hand panel, Bell splash).
    HUD_ENABLED = true,
    -- If true, "Check Fam's hand" button appears only during drink selection (EBCS_StatusCheckPhase::HandCheck == 3).
    -- If false (default), mirrors both "Check Hand" (3) and "Check Status" (1/2) via StatusCheckSubsystem:GetAvailablePhase().
    FAM_BTN_ONLY_HAND_CHECK = false,
    MAX_TRICKS_PER_TURN = 3,     -- Symmetric cap for both player and Fam
    FAM_MAX_HAND = 4,            -- Player limit (5) - 1 = 4 fixed cap
    FAM_MAX_CARDS_PER_TURN = 3,  -- Matches MAX_TRICKS_PER_TURN
    FAM_STARTING_HAND_COUNT = 2, -- Starting cards when entering Level 2+ match
    FAM_DEFENSIVE_PCT = 0.65,    -- >= 65% alcohol -> Fam prefers water / defensive plays

    -- Per-turn limits (TZ v1.0 §2)
    PER_TURN_LIMITS = {
        [8] = 2, -- Heaven or Hell <= 2 per turn
        [4] = 1, -- Demon's Blessing <= 1 per turn
    },

    -- Strong cards that go on 2-turn cooldown after being played (TZ v1.0 §2, revised from 1 round)
    -- Formula: unlock_turn = turn_seq + cd + 1 (played T1 -> locked T2, T3 -> ready T4)
    COOLDOWN_TURNS = {
        [4] = 2, -- Demon's Blessing
        [2] = 2, -- Double-Fist
        [5] = 2, -- Bell of Confusion
    },

    -- Canonical SkillItemID mapping from live dump (dgr_live_dump.txt)
    SKILL_IDS = {
        CHECK = 1,
        DOUBLE_FIST = 2,
        COOL_OFF = 3,
        DEMONS_BLESSING = 4,
        BELL_OF_CONFUSION = 5,
        BREAKTHROUGH = 6,
        DOPING = 7,
        HEAVEN_OR_HELL = 8,
        PUKEY_KISS = 9,
        RESET_SHOT = 10,
        DEMONS_LIVER_1 = 101,
        DEMONS_LIVER_2 = 102,
        DEMONS_LIVER_3 = 103,
        DEMONS_LIVER_4 = 104,
        HEAVY_DRUNK_1 = 201,
        HEAVY_DRUNK_2 = 202,
        HEAVY_DRUNK_3 = 203,
        HEAVY_DRUNK_4 = 204,
        ADRENALINE = 301,
        LIVER_SHOT = 302,
    },

    SKILL_NAMES = {
        [1] = "Check",
        [2] = "Double-Fist",
        [3] = "Cool Off",
        [4] = "Demon's Blessing",
        [5] = "Bell of Confusion",
        [6] = "Breakthrough",
        [7] = "Doping",
        [8] = "Heaven or Hell",
        [9] = "Pukey Kiss",
        [10] = "Reset Shot",
        [101] = "Demon's Liver Lv.1",
        [102] = "Demon's Liver Lv.2",
        [103] = "Demon's Liver Lv.3",
        [104] = "Demon's Liver MAX",
        [201] = "Heavy Drunk Lv.1",
        [202] = "Heavy Drunk Lv.2",
        [203] = "Heavy Drunk Lv.3",
        [204] = "Heavy Drunk MAX",
        [301] = "Adrenaline",
        [302] = "Liver Shot",
    },

    -- Passive BuffDebuff (SkillType=2) alcohol offsets
    PASSIVE_ALCOHOL_OFFSETS = {
        [101] = -1,
        [102] = -2,
        [103] = -3,
        [104] = -4,
        [201] = 1,
        [202] = 2,
        [203] = 3,
        [204] = 4,
    },

    -- Fallback activation thresholds [Lv1, Lv2, Lv3, MAX] if asset not loaded
    FALLBACK_RANK_REQ = {
        [1] = { 1, 13, 25, 37 },
        [2] = { 2, 14, 26, 38 },
        [3] = { 2, 14, 26, 38 },
        [4] = { 10, 22, 34, 46 },
        [5] = { 10, 22, 34, 46 },
        [6] = { 2, 14, 26, 38 },
        [7] = { 1, 13, 25, 37 },
        [8] = { 2, 14, 26, 38 },
        [301] = { 38, 38, 38, 38 },
        [302] = { 1, 13, 25, 37 },
    },

    -- Custom player cards injected into standard card pool (v1.0.2: Adrenaline only)
    ADRENALINE_ENABLED = true,
    -- nil = auto equal share with vanilla standard cards on each drink (avg AdditionalSkills weight);
    -- set a positive number to override relative weight explicitly.
    ADRENALINE_DRAW_WEIGHT = 8,
    ADRENALINE_ICON_FILE = "adrenaline_card_lv4.png",
    ADRENALINE_REQUIRED_ALCOHOL = 38,

    -- Liver Shot (ID=302): unlocked when Doping (ID=7) reaches MAX; 10% chance to replace Doping when drawn
    LIVER_SHOT_ENABLED = true,
    LIVER_SHOT_REPLACE_CHANCE = 0.10,
    LIVER_SHOT_ICON_FILE = "liver_shot_card_lv4.png",
    LIVER_SHOT_ICON_FILES = {
        "liver_shot_card_lv1.png",
        "liver_shot_card_lv2.png",
        "liver_shot_card_lv3.png",
        "liver_shot_card_lv4.png",
    },
    LIVER_SHOT_REQUIRED_ALCOHOL = 1,

    -- TrickList ("Хмельной трюк") standard-cards dividing frame & Liver Shot offset (1920x1080)
    TRICKLIST_STD_FRAME_FILE = "tricklist_std_frame.png",
    TRICKLIST_STD_HEADING_FILE = "tricklist_std_heading.png",
    TRICKLIST_CANVAS_OFFSET_X = 130, -- WB_TrickList inner CanvasPanel origin offset in 1920x1080 screen space
    TRICKLIST_CANVAS_OFFSET_Y = 143,
    TRICKLIST_STD_FRAME_X = 212,
    TRICKLIST_STD_FRAME_Y = 152,
    TRICKLIST_STD_FRAME_W = 862,
    TRICKLIST_STD_FRAME_H = 339,
    TRICKLIST_STD_HEADING_X = 432,
    TRICKLIST_STD_HEADING_Y = 130,
    TRICKLIST_STD_HEADING_W = 420,
    TRICKLIST_STD_HEADING_H = 44,
    TRICKLIST_STD_HEADING_FONT_SIZE = 20,
    TRICKLIST_LIVER_SHOT_GAP_EXTRA = 27,

    -- Drink asset paths (from live dump [6])
    DRINK_WATER_PATH = "/Game/Bacchus/Gameplay/MainGame/Drink/DA_Drink_0030.DA_Drink_0030",
    DRINK_SPIRITUS_PATH = "/Game/Bacchus/Gameplay/MainGame/Drink/DA_Drink_0040.DA_Drink_0040",

    -- Localization: nil = auto-detect from game culture / Windows locale, or force "ru" / "en"
    -- Note: strictly for future player-facing UI/cards; technical logs are always EN.
    LANGUAGE_OVERRIDE = nil,

    -- Output directory for runtime diagnostic dumps & IPC bridge (repo debug/ folder)
    DUMP_DIR = "C:/Users/SeniorBebricks/source/DGR-HardMode/debug",
    LIVE_DUMP_FILENAME = "dgr_live_dump.txt",
    -- Fallback assets path (resolved dynamically relative to Scripts/ when possible)
    ASSETS_DIR = "C:/Users/SeniorBebricks/source/DGR-HardMode/DGRHardMode/assets",

    -- Verbose logging to UE4SS.log
    DEBUG_LOG = true,
}

return Config
