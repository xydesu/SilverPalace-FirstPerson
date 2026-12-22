-- SPFirstPerson v0.5.0 for Silver Palace (Aurora / UnLua, Lua 5.4)
-- Hooks g_LuaCoreTicker (global per-frame ticker) so ticks always run in-game.
-- Features:
--   * Z: toggle First-Person / Third-Person (configurable via "key")
--   * F8: toggle live in-game settings GUI (configurable via "menu_key")
--   * Body visibility modes: head_only (default), show_all, hide_all
--   * Neck modes: hide_neck (default, clean collar edge) / hide_head
--   * Shadow clone keeps full head/hair/hat silhouette in the player's shadow
--   * Native bUseControllerRotationYaw + smoothed relative eye height (zero twitch/jump)
--   * Hybrid look tracking: ctrl_rot -> cam_sys -> mouse_delta -> mouse_axis
--   * Live config persistence in SilverPalace/Saved/SPFirstPerson_Config.txt

local M = {}

local VERSION = "0.6.0"
local CONFIG_FILE = "SPFirstPerson_Config.txt"
local STATUS_FILE = "SPFirstPerson_Status.txt"
local DEFAULT_CONFIG_KEY = "SPFP_CFG"

local HEAD_SOCKETS = {
    "head",
    "Head",
    "Bip001 Head",
    "Bip001-Head",
    "head_end",
    "neck_01",
    "Neck",
}

local HEAD_BONES = {
    "head",
    "Head",
    "Bip001 Head",
    "Bip001-Head",
    "head_01",
}

local NECK_BONES = {
    "neck_01",
    "neck",
    "Neck",
    "Bip001 Neck",
    "Bip001-Neck",
    "neck_02",
    "head",
    "Head",
    "Bip001 Head",
}

local HEAD_PART_KEYWORDS = {
    "head", "face", "hair", "hat", "cap", "helm", "eye", "brow",
    "lash", "glass", "mask", "earring", "hairpin", "wig", "bang",
    "ponytail", "fringe", "braid", "crown", "beret", "bonnet", "mouth",
    "tooth", "teeth", "tongue",
}

local HIDE_MODES = { "head_only", "show_all", "hide_all" }
local HIDE_MODE_LABELS = {
    head_only = "Head Only",
    show_all = "Show All",
    hide_all = "Hide All",
}

local NECK_MODES = { "hide_neck", "hide_head" }
local NECK_MODE_LABELS = {
    hide_neck = "Hide Neck",
    hide_head = "Hide Head",
}

local DEFAULTS = {
    key = "Z",
    menu_key = "F8",
    fov = 90.0,
    mouse_sens = 0.15,
    invert_y = false,
    pitch_limit = 85.0,
    eye_height = 60.0,
    mount_eye_height = 135.0,
    forward_offset = 10.0,
    up_offset = 2.0,
    eye_smooth = 12.0,
    hide_mode = "head_only",
    neck_mode = "hide_neck",
    full_shadow = false,
    keep_shadow = true,
    auto_resume = true,
    use_head_socket = true,
    follow_camera = true,
    show_hud = true,
    show_toast = true,
}

local S = {
    installed = false,
    hookSource = "unknown",
    initCalled = 0,
    coreTicks = 0,
    fastTicks = 0,
    ticks = 0,
    lastFastElapsed = -10,
    lastTimeStamp = nil,
    lastDt = 0.016,
    shutdown = false,

    configLoaded = false,
    cfg = {},
    enabled = false,
    active = false,
    pausedReason = nil,
    lastBlocked = "none",
    failed = false,
    lastError = nil,
    stage = "installed",
    lastActiveStage = "none",

    elapsed = 0,
    nextStatus = 0,
    lastStatus = "",
    nextHudUpdate = 0,

    -- Hotkey state
    prevKeyDown = false,
    keyDownHits = 0,
    keyQueryOk = false,
    cachedKey = nil,
    cachedKeyName = nil,

    prevMenuKeyDown = false,
    cachedMenuKey = nil,
    cachedMenuKeyName = nil,

    -- World / player / camera state
    world = nil,
    pc = nil,
    pawn = nil,
    lastPawnClass = "none",
    origViewTarget = nil,
    origFOV = nil,
    fpCamera = nil,
    hitResult = nil,
    hiddenMeshes = {},     -- array of restored mesh records
    hiddenBones = {},      -- array of {comp, bone}
    shadowClones = {},     -- array of {clone, origMesh, origCastShadow}
    shadowStatus = "none",
    appliedHideMode = nil,
    appliedNeckMode = nil,
    appliedFullShadow = nil,
    hiddenPartNames = {},
    pawnMeshNames = {},
    pawnMeshSockets = {},
    lastEye = nil,
    smoothRelZ = nil,
    lastCapHalf = 0,
    lastRawHeadDz = 0,
    lastBaseRelZ = 0,
    lastRot = nil,
    socketUsed = "none",
    lastVTClass = "none",
    lastCamFOV = nil,
    toggles = 0,
    savedRotFlags = nil,   -- {pawn, moveComp, useCtrlYaw, orientToMove, useCtrlDesired, origMeshRelYaw}
    lastPawnYaw = 0,
    lastMeshRelYaw = 0,
    lastOrientFlag = "n/a",
    lastUseCtrlFlag = "n/a",

    -- First-person look state
    fpYaw = 0,
    fpPitch = 0,
    prevCtrlYaw = nil,
    prevCtrlPitch = nil,
    prevCamYaw = nil,
    prevCamPitch = nil,
    lookSource = "none",
    lookMoveHits = 0,
    lastMouseDX = 0,
    lastMouseDY = 0,
    keyMouseX = nil,
    keyMouseY = nil,
    ignoreLook = "unseen",

    -- Status badge & toast state
    hudMode = "none",
    hudBorder = nil,
    hudText = nil,
    hudCanvas = nil,
    hudLastText = "",
    hudLastError = nil,
    welcomeToastSent = false,
    toastCount = 0,
    toastOk = "unseen",

    -- In-game settings GUI state
    menuOpen = false,
    menuForcedCursor = false,
    menuBorder = nil,
    menuCanvas = nil,
    menuButtons = {},
    menuValueTexts = {},
    menuError = nil,
}

local function copyDefaults()
    local c = {}
    for k, v in pairs(DEFAULTS) do c[k] = v end
    return c
end

local function lookup(o, k)
    return o[k]
end

local function field(o, k)
    if not o then return nil end
    local ok, v = pcall(lookup, o, k)
    if ok then return v end
    return nil
end

local function call(o, k, ...)
    local fn = field(o, k)
    if type(fn) ~= "function" then return nil, false end
    local ok, res = pcall(fn, o, ...)
    if ok then return res, true end
    return nil, false
end

local function callStatic(o, k, ...)
    local fn = field(o, k)
    if type(fn) ~= "function" then return nil, false end
    local ok, res = pcall(fn, ...)
    if ok then return res, true end
    return nil, false
end

local function valid(obj)
    if not obj then return false end
    local res, ok = call(obj, "IsValid")
    return ok and res == true
end

local function clamp(v, minV, maxV)
    if minV and v < minV then return minV end
    if maxV and v > maxV then return maxV end
    return v
end

local function roundStep(v, decimals)
    local m = 10 ^ (decimals or 2)
    return math.floor(v * m + 0.5) / m
end

local function savedDir()
    local pathUtil = field(_SP, "PathUtil")
    local dirType = field(pathUtil, "DirectoryType")
    return field(dirType, "Saved")
end

local function writeSaved(filename, text)
    local lm = field(_SP, "LoadManager")
    if not lm then return false end
    local dir = savedDir()
    if dir == nil then return false end
    local res, ok = call(lm, "SaveStringToFile", filename, text, dir)
    return ok and res ~= false
end

local function readSaved(filename)
    local lm = field(_SP, "LoadManager")
    if not lm then return nil end
    local dir = savedDir()
    if dir == nil then return nil end
    local res, ok = call(lm, "LoadFileToString", filename, DEFAULT_CONFIG_KEY, dir)
    if ok and type(res) == "string" then return res end
    return nil
end

local function parseBool(val, fallback)
    if type(val) ~= "string" then return fallback end
    local v = val:lower()
    if v == "1" or v == "true" or v == "yes" or v == "on" then return true end
    if v == "0" or v == "false" or v == "no" or v == "off" then return false end
    return fallback
end

local function parseNum(val, fallback, minV, maxV)
    local n = tonumber(val)
    if not n or n ~= n then return fallback end
    return clamp(n, minV, maxV)
end

local function normalizeChoice(val, list, fallback)
    if type(val) ~= "string" then return fallback end
    local v = val:lower()
    for _, item in ipairs(list) do
        if v == item then return item end
    end
    return fallback
end

local function saveConfig()
    local c = S.cfg
    local lines = {
        "# SP First Person v" .. VERSION .. " settings",
        "# Changes made in the F8 menu are saved automatically.",
        "key=" .. tostring(c.key or DEFAULTS.key),
        "menu_key=" .. tostring(c.menu_key or DEFAULTS.menu_key),
        "fov=" .. string.format("%.1f", c.fov),
        "mouse_sens=" .. string.format("%.2f", c.mouse_sens),
        "invert_y=" .. (c.invert_y and "1" or "0"),
        "pitch_limit=" .. string.format("%.1f", c.pitch_limit),
        "eye_height=" .. string.format("%.1f", c.eye_height),
        "mount_eye_height=" .. string.format("%.1f", c.mount_eye_height),
        "forward_offset=" .. string.format("%.1f", c.forward_offset),
        "up_offset=" .. string.format("%.1f", c.up_offset),
        "eye_smooth=" .. string.format("%.1f", c.eye_smooth),
        "hide_mode=" .. tostring(c.hide_mode or DEFAULTS.hide_mode),
        "neck_mode=" .. tostring(c.neck_mode or DEFAULTS.neck_mode),
        "full_shadow=" .. (c.full_shadow and "1" or "0"),
        "keep_shadow=" .. (c.keep_shadow and "1" or "0"),
        "auto_resume=" .. (c.auto_resume and "1" or "0"),
        "use_head_socket=" .. (c.use_head_socket and "1" or "0"),
        "follow_camera=" .. (c.follow_camera and "1" or "0"),
        "show_hud=" .. (c.show_hud and "1" or "0"),
        "show_toast=" .. (c.show_toast and "1" or "0"),
    }
    return writeSaved(CONFIG_FILE, table.concat(lines, "\n") .. "\n")
end

local function loadConfig()
    S.cfg = copyDefaults()
    local text = readSaved(CONFIG_FILE)
    if not text then return end
    for line in text:gmatch("[^\r\n]+") do
        local trimmed = line:match("^%s*(.-)%s*$")
        if trimmed ~= "" and trimmed:sub(1, 1) ~= "#" then
            local k, v = trimmed:match("^([%w_]+)%s*=%s*(.-)%s*$")
            if k and v then
                k = k:lower()
                if k == "key" and v ~= "" then
                    S.cfg.key = v
                elseif k == "menu_key" and v ~= "" then
                    S.cfg.menu_key = v
                elseif k == "fov" then
                    S.cfg.fov = parseNum(v, S.cfg.fov, 40.0, 140.0)
                elseif k == "mouse_sens" then
                    S.cfg.mouse_sens = parseNum(v, S.cfg.mouse_sens, 0.01, 2.0)
                elseif k == "invert_y" then
                    S.cfg.invert_y = parseBool(v, S.cfg.invert_y)
                elseif k == "pitch_limit" then
                    S.cfg.pitch_limit = parseNum(v, S.cfg.pitch_limit, 30.0, 89.5)
                elseif k == "eye_height" then
                    S.cfg.eye_height = parseNum(v, S.cfg.eye_height, 50.0, 300.0)
                elseif k == "mount_eye_height" then
                    S.cfg.mount_eye_height = parseNum(v, S.cfg.mount_eye_height, 80.0, 450.0)
                elseif k == "forward_offset" then
                    S.cfg.forward_offset = parseNum(v, S.cfg.forward_offset, -50.0, 80.0)
                elseif k == "up_offset" then
                    S.cfg.up_offset = parseNum(v, S.cfg.up_offset, -60.0, 80.0)
                elseif k == "eye_smooth" then
                    S.cfg.eye_smooth = parseNum(v, S.cfg.eye_smooth, 0.0, 30.0)
                elseif k == "hide_mode" then
                    S.cfg.hide_mode = normalizeChoice(v, HIDE_MODES, DEFAULTS.hide_mode)
                elseif k == "neck_mode" then
                    S.cfg.neck_mode = normalizeChoice(v, NECK_MODES, DEFAULTS.neck_mode)
                elseif k == "full_shadow" then
                    S.cfg.full_shadow = parseBool(v, S.cfg.full_shadow)
                elseif k == "hide_player" then
                    local hp = parseBool(v, true)
                    S.cfg.hide_mode = hp and "hide_all" or "show_all"
                elseif k == "keep_shadow" then
                    S.cfg.keep_shadow = parseBool(v, S.cfg.keep_shadow)
                elseif k == "auto_resume" then
                    S.cfg.auto_resume = parseBool(v, S.cfg.auto_resume)
                elseif k == "use_head_socket" then
                    S.cfg.use_head_socket = parseBool(v, S.cfg.use_head_socket)
                elseif k == "follow_camera" then
                    S.cfg.follow_camera = parseBool(v, S.cfg.follow_camera)
                elseif k == "show_hud" then
                    S.cfg.show_hud = parseBool(v, S.cfg.show_hud)
                elseif k == "show_toast" then
                    S.cfg.show_toast = parseBool(v, S.cfg.show_toast)
                end
            end
        end
    end
end

local function fmtNum(n)
    if type(n) ~= "number" then return "n/a" end
    return string.format("%.2f", n)
end

local function fmtVec(v)
    if not v then return "n/a" end
    local x, y, z = field(v, "X"), field(v, "Y"), field(v, "Z")
    if type(x) ~= "number" or type(y) ~= "number" or type(z) ~= "number" then return "n/a" end
    return string.format("%.1f,%.1f,%.1f", x, y, z)
end

local function className(obj)
    if not valid(obj) then return "none" end
    local cls = call(obj, "GetClass")
    local name = cls and call(cls, "GetName")
    if type(name) == "string" and name ~= "" then return name end
    return "unknown"
end

local function objName(obj)
    if not valid(obj) then return "none" end
    local n = call(obj, "GetName")
    if type(n) == "string" and n ~= "" then return n end
    return "unknown"
end

local function writeStatus(force)
    if not force and S.elapsed < S.nextStatus then return end
    S.nextStatus = S.elapsed + 1.0
    local boneNames = {}
    for _, rec in ipairs(S.hiddenBones) do
        boneNames[#boneNames + 1] = tostring(rec.bone)
    end
    local lines = {
        "SPFirstPerson " .. VERSION,
        "hook=" .. tostring(S.hookSource),
        "init_called=" .. tostring(S.initCalled),
        "ticks=" .. tostring(S.ticks),
        "fast_ticks=" .. tostring(S.fastTicks),
        "core_ticks=" .. tostring(S.coreTicks),
        "last_dt=" .. fmtNum(S.lastDt),
        "stage=" .. tostring(S.stage),
        "last_active_stage=" .. tostring(S.lastActiveStage),
        "shutdown=" .. (S.shutdown and "1" or "0"),
        "enabled=" .. (S.enabled and "1" or "0"),
        "active=" .. (S.active and "1" or "0"),
        "menu_open=" .. (S.menuOpen and "1" or "0"),
        "paused=" .. tostring(S.pausedReason or "none"),
        "blocked=" .. tostring(S.lastBlocked),
        "key=" .. tostring(S.cfg.key or DEFAULTS.key),
        "menu_key=" .. tostring(S.cfg.menu_key or DEFAULTS.menu_key),
        "key_query_ok=" .. (S.keyQueryOk and "1" or "0"),
        "key_down_hits=" .. tostring(S.keyDownHits),
        "toggles=" .. tostring(S.toggles),
        "fov=" .. fmtNum(S.cfg.fov),
        "forward_offset=" .. fmtNum(S.cfg.forward_offset),
        "up_offset=" .. fmtNum(S.cfg.up_offset),
        "eye_smooth=" .. fmtNum(S.cfg.eye_smooth),
        "mouse_sens=" .. fmtNum(S.cfg.mouse_sens),
        "hide_mode=" .. tostring(S.cfg.hide_mode),
        "neck_mode=" .. tostring(S.cfg.neck_mode),
        "full_shadow=" .. (S.cfg.full_shadow and "1" or "0"),
        "shadow_clones=" .. tostring(#S.shadowClones),
        "shadow_status=" .. tostring(S.shadowStatus),
        "follow_camera=" .. (S.cfg.follow_camera and "1" or "0"),
        "socket=" .. tostring(S.socketUsed),
        "world_ok=" .. (valid(S.world) and "1" or "0"),
        "pc_ok=" .. (valid(S.pc) and "1" or "0"),
        "pawn=" .. tostring(S.lastPawnClass),
        "vt=" .. tostring(S.lastVTClass),
        "orig_fov=" .. fmtNum(S.lastCamFOV),
        "camera_actor=" .. (valid(S.fpCamera) and "valid" or "none"),
        "hidden_meshes=" .. tostring(#S.hiddenMeshes),
        "hidden_bones=" .. (#boneNames > 0 and table.concat(boneNames, ",") or "none"),
        "hidden_part_names=" .. (#S.hiddenPartNames > 0 and table.concat(S.hiddenPartNames, ",") or "none"),
        "pawn_meshes=" .. (#S.pawnMeshNames > 0 and table.concat(S.pawnMeshNames, ",") or "none"),
        "pawn_mesh_sockets=" .. (#S.pawnMeshSockets > 0 and table.concat(S.pawnMeshSockets, ",") or "none"),
        "eye=" .. fmtVec(S.lastEye),
        "cap_half=" .. fmtNum(S.lastCapHalf),
        "raw_head_dz=" .. fmtNum(S.lastRawHeadDz),
        "base_rel_z=" .. fmtNum(S.lastBaseRelZ),
        "smooth_rel_z=" .. fmtNum(S.smoothRelZ),
        "pawn_yaw=" .. fmtNum(S.lastPawnYaw),
        "mesh_rel_yaw=" .. fmtNum(S.lastMeshRelYaw),
        "orient_move=" .. tostring(S.lastOrientFlag),
        "use_ctrl_yaw=" .. tostring(S.lastUseCtrlFlag),
        "fp_rot=" .. string.format("%.1f,%.1f", S.fpPitch, S.fpYaw),
        "look_src=" .. tostring(S.lookSource),
        "look_hits=" .. tostring(S.lookMoveHits),
        "last_mouse=" .. string.format("%.2f,%.2f", S.lastMouseDX, S.lastMouseDY),
        "ignore_look=" .. tostring(S.ignoreLook),
        "hud_mode=" .. tostring(S.hudMode),
        "toast_ok=" .. tostring(S.toastOk),
        "toast_count=" .. tostring(S.toastCount),
    }
    if S.hudLastError then
        lines[#lines + 1] = "hud_error=" .. tostring(S.hudLastError)
    end
    if S.menuError then
        lines[#lines + 1] = "menu_error=" .. tostring(S.menuError)
    end
    if S.lastError then
        lines[#lines + 1] = "error=" .. tostring(S.lastError)
    end
    local text = table.concat(lines, "\n") .. "\n"
    if force or text ~= S.lastStatus then
        if writeSaved(STATUS_FILE, text) then
            S.lastStatus = text
        end
    end
end

-- =========================================================
-- UMG shared helpers
-- =========================================================

local function makeLinearColor(r, g, b, a)
    local ctor = field(UE, "FLinearColor")
    if not ctor then return nil end
    local ok, col = pcall(ctor, r, g, b, a)
    if ok and col then return col end
    return nil
end

local function makeSlateColor(r, g, b, a)
    local ctor = field(UE, "FSlateColor")
    local lc = makeLinearColor(r, g, b, a)
    if not ctor or not lc then return nil end
    local ok, sc = pcall(ctor)
    if ok and sc then
        pcall(function() sc.SpecifiedColor = lc end)
        return sc
    end
    return nil
end

local function makeMargin(l, t, r, b)
    local ctor = field(UE, "FMargin")
    if not ctor then return nil end
    local ok, m = pcall(ctor)
    if ok and m then
        pcall(function()
            m.Left = l
            m.Top = t
            m.Right = r
            m.Bottom = b
        end)
        return m
    end
    return nil
end

local function makeAnchors(minX, minY, maxX, maxY)
    local ctor = field(UE, "FAnchors")
    if not ctor then return nil end
    local ok, a = pcall(ctor)
    if ok and a then
        pcall(function()
            a.Minimum.X = minX
            a.Minimum.Y = minY
            a.Maximum.X = maxX
            a.Maximum.Y = maxY
        end)
        return a
    end
    return nil
end

local function makeVec2(x, y)
    local ctor = field(UE, "FVector2D")
    if not ctor then return nil end
    local ok, v = pcall(ctor, x, y)
    if ok and v then return v end
    return nil
end

local function setWidgetText(widget, text)
    if not valid(widget) then return end
    local s = tostring(text)
    local ksl = field(UE, "UKismetTextLibrary")
    local ftxt = ksl and callStatic(ksl, "Conv_StringToText", s)
    if ftxt then
        call(widget, "SetText", ftxt)
    else
        call(widget, "SetText", s)
    end
end

local function setTextColor(widget, r, g, b, a)
    if not valid(widget) then return end
    local sc = makeSlateColor(r, g, b, a or 1.0)
    if sc then
        call(widget, "SetColorAndOpacity", sc)
    end
end

local function newObject(classNameStr, owner)
    local newObj = field(_G, "NewObject") or field(UE, "NewObject")
    if type(newObj) ~= "function" then return nil end
    local cls = field(UE, classNameStr)
    if not cls then return nil end
    local ok, obj = pcall(newObj, cls, owner)
    if ok and valid(obj) then return obj end
    return nil
end

local function makeText(owner, text, size, r, g, b)
    local t = newObject("USPTextBlock", owner) or newObject("UTextBlock", owner)
    if not valid(t) then return nil end
    local font = field(t, "Font")
    if font then
        pcall(function() font.Size = size or 14 end)
        call(t, "SetFont", font)
    end
    local visEnum = field(UE, "ESlateVisibility")
    local hitInv = field(visEnum, "HitTestInvisible") or field(visEnum, "SelfHitTestInvisible")
    if hitInv ~= nil then
        call(t, "SetVisibility", hitInv)
    end
    setWidgetText(t, text)
    setTextColor(t, r or 0.92, g or 0.95, b or 1.0, 1.0)
    local shOff = makeVec2(1, 1)
    if shOff then call(t, "SetShadowOffset", shOff) end
    local shCol = makeLinearColor(0, 0, 0, 0.85)
    if shCol then call(t, "SetShadowColorAndOpacity", shCol) end
    return t
end

local function showToast(msg)
    if not S.cfg.show_toast then return false end
    local ui = field(_SP, "UIManager")
    if not ui then
        S.toastOk = "no_ui_mgr"
        return false
    end
    local _, ok = call(ui, "ShowToastWidget", tostring(msg))
    if ok then
        S.toastCount = S.toastCount + 1
        S.toastOk = "yes"
        return true
    end
    S.toastOk = "call_failed"
    return false
end

local function isCanvas(obj)
    if not valid(obj) then return false end
    local cls = field(UE, "UCanvasPanel")
    if not cls then return false end
    local res, ok = call(obj, "IsA", cls)
    return ok and res == true
end

local function findRootCanvas()
    local ui = field(_SP, "UIManager")
    if not ui then return nil, nil end
    local main = call(ui, "GetMainWidget")
    if not valid(main) then return nil, nil end

    if isCanvas(main) then
        return main, main
    end
    local root = call(main, "GetRootWidget")
    if isCanvas(root) then
        return root, main
    end
    local wt = field(main, "WidgetTree")
    local wtRoot = wt and field(wt, "RootWidget")
    if isCanvas(wtRoot) then
        return wtRoot, main
    end
    if valid(root) then
        local c0 = call(root, "GetChildAt", 0)
        if isCanvas(c0) then
            return c0, main
        end
    end
    return nil, main
end

-- =========================================================
-- Status badge
-- =========================================================

local function destroyHudBadge()
    if valid(S.hudBorder) then
        call(S.hudBorder, "RemoveFromParent")
    end
    S.hudBorder = nil
    S.hudText = nil
    S.hudCanvas = nil
    S.hudLastText = ""
end

local function ensureHudBadge()
    if not S.cfg.show_hud then
        S.hudMode = "disabled"
        return false
    end
    if valid(S.hudBorder) and valid(S.hudText) and valid(S.hudCanvas) then
        return true
    end

    destroyHudBadge()
    local canvas, owner = findRootCanvas()
    if not valid(canvas) or not valid(owner) then
        return false
    end

    local border = newObject("UBorder", owner)
    local textWidget = makeText(owner, "", 14, 0.9, 0.95, 1.0)
    if not valid(border) or not valid(textWidget) then
        S.hudLastError = "create_badge_failed"
        return false
    end

    local visEnum = field(UE, "ESlateVisibility")
    local hitInv = field(visEnum, "HitTestInvisible") or field(visEnum, "SelfHitTestInvisible")
    if hitInv ~= nil then
        call(border, "SetVisibility", hitInv)
    end
    local bg = makeLinearColor(0.02, 0.04, 0.08, 0.82)
    if bg then call(border, "SetBrushColor", bg) end
    local pad = makeMargin(12, 5, 12, 5)
    if pad then call(border, "SetPadding", pad) end

    call(border, "SetContent", textWidget)
    local slot = call(canvas, "AddChild", border)
    if not slot then
        S.hudLastError = "add_child_failed"
        return false
    end

    local anc = makeAnchors(0.5, 0.0, 0.5, 0.0)
    if anc then call(slot, "SetAnchors", anc) end
    local align = makeVec2(0.5, 0.0)
    if align then call(slot, "SetAlignment", align) end
    local off = makeMargin(0, 118, 560, 32)
    if off then call(slot, "SetOffsets", off) end
    call(slot, "SetAutoSize", true)
    call(slot, "SetZOrder", 99990)

    S.hudBorder = border
    S.hudText = textWidget
    S.hudCanvas = canvas
    S.hudMode = "umg"
    S.hudLastError = nil
    return true
end

local function hudStatusTextAndColor()
    local keyName = S.cfg.key or DEFAULTS.key
    local menuName = S.cfg.menu_key or DEFAULTS.menu_key
    if S.lastError then
        return string.format("[SPFP v%s] ERR: %s", VERSION, tostring(S.lastError)), 1.0, 0.35, 0.35
    elseif S.menuOpen then
        return string.format("[SPFP v%s] SETTINGS OPEN | %s=Close | %s=FP", VERSION, menuName, keyName), 0.70, 0.85, 1.0
    elseif S.active then
        local modeLbl = HIDE_MODE_LABELS[S.cfg.hide_mode] or S.cfg.hide_mode
        return string.format("[SPFP v%s] FP ON | FOV %.0f | %s | %s | %s=Off %s=Menu", VERSION, S.cfg.fov, modeLbl, S.lookSource, keyName, menuName), 0.35, 0.95, 1.0
    elseif S.pausedReason then
        return string.format("[SPFP v%s] PAUSED:%s | t=%d", VERSION, tostring(S.pausedReason), S.ticks), 1.0, 0.80, 0.30
    elseif valid(S.pawn) and S.lastBlocked ~= "none" then
        return string.format("[SPFP v%s] 3P (%s) | %s=FP %s=Menu", VERSION, S.lastBlocked, keyName, menuName), 0.95, 0.85, 0.45
    elseif valid(S.pawn) then
        return string.format("[SPFP v%s] 3P READY | %s=FP %s=Menu", VERSION, keyName, menuName), 0.45, 1.0, 0.55
    else
        return string.format("[SPFP v%s] LOADED (wait pawn) | t=%d", VERSION, S.ticks), 0.85, 0.85, 0.85
    end
end

local function updateHud(force)
    if not S.cfg.show_hud then
        if valid(S.hudBorder) then destroyHudBadge() end
        S.hudMode = "disabled"
        return
    end
    if not force and S.elapsed < S.nextHudUpdate then return end
    S.nextHudUpdate = S.elapsed + 0.25

    local msg, r, g, b = hudStatusTextAndColor()
    if ensureHudBadge() then
        if force or msg ~= S.hudLastText then
            setWidgetText(S.hudText, msg)
            setTextColor(S.hudText, r, g, b, 1.0)
            S.hudLastText = msg
        end
        return
    end

    local ksl = field(UE, "UKismetSystemLibrary")
    local lc = makeLinearColor(r, g, b, 1.0)
    if ksl and valid(S.world) and lc then
        local _, ok = callStatic(ksl, "PrintString", S.world, msg, true, false, lc, 0.35, "SPFP_STATUS")
        if ok then S.hudMode = "print" end
    end
end

-- =========================================================
-- Gameplay / Input / Mesh & Shadow clone helpers
-- =========================================================

local function isGameplayBlocked(pc)
    if field(pc, "bShowMouseCursor") == true then
        return "cursor"
    end
    local ws = field(_SP, "WorldStateSystem")
    local states = field(UE, "EWorldState")
    if ws and states then
        local cur = call(ws, "GetCurrentWorldState")
        local normal = field(states, "EWS_Normal")
        if cur ~= nil and normal ~= nil and cur ~= normal then
            return "world_state"
        end
    end
    local cam = field(_SP, "CameraSystem")
    if cam then
        local obs = call(cam, "IsObserveCameraActive")
        if obs == true then return "observe" end
        local core = field(cam, "CoreModule")
        local proxy = call(cam, "GetPhotoDummyCameraProxy")
            or call(core, "GetPhotoDummyCameraProxy")
            or field(cam, "PhotoCameraProxy")
            or field(core, "PhotoCameraProxy")
        if field(proxy, "bPhotoCameraActive") == true
            or field(cam, "bPhotoCameraActive") == true
            or field(core, "bPhotoCameraActive") == true then
            return "photo"
        end
    end
    return nil
end

local function isKeyJustPressed(pc, keyName, cacheField, nameField, prevField)
    if not S[cacheField] or S[nameField] ~= keyName then
        local fkeyCtor = field(UE, "FKey")
        if not fkeyCtor then return false, false end
        local ok, key = pcall(fkeyCtor)
        if not ok or not key then return false, false end
        local okSet = pcall(function() key.KeyName = keyName end)
        if not okSet then return false, false end
        S[cacheField] = key
        S[nameField] = keyName
    end
    local down, ok = call(pc, "IsInputKeyDown", S[cacheField])
    if not ok then return false, false end
    local isDown = (down == true)
    local justPressed = isDown and not S[prevField]
    S[prevField] = isDown
    return justPressed, true
end

local function isHotkeyPressed(pc)
    local just, ok = isKeyJustPressed(pc, S.cfg.key or DEFAULTS.key, "cachedKey", "cachedKeyName", "prevKeyDown")
    S.keyQueryOk = ok
    if just then S.keyDownHits = S.keyDownHits + 1 end
    return just
end

local function isMenuKeyPressed(pc)
    local just = isKeyJustPressed(pc, S.cfg.menu_key or DEFAULTS.menu_key, "cachedMenuKey", "cachedMenuKeyName", "prevMenuKeyDown")
    return just
end

local function isMounted(pawn)
    local name = className(pawn):lower()
    return name:find("horse") ~= nil or name:find("vehicle") ~= nil or name:find("mount") ~= nil
end

local function collectPawnMeshComponents(pawn)
    local skinned = {}
    local static = {}
    local names = {}
    local sockets = {}
    if not valid(pawn) then return skinned, static, names, sockets end

    local clsSkinned = field(UE, "USkinnedMeshComponent")
    if clsSkinned then
        local comps = call(pawn, "K2_GetComponentsByClass", clsSkinned)
        if comps then
            local len = call(comps, "Length") or 0
            for i = 1, len do
                local c = call(comps, "Get", i)
                if valid(c) then
                    local nm = objName(c)
                    -- Skip our own shadow clone components
                    local isClone = false
                    for _, sc in ipairs(S.shadowClones) do
                        if sc.clone == c then isClone = true; break end
                    end
                    if not isClone then
                        skinned[#skinned + 1] = c
                        names[#names + 1] = nm
                        local sock = call(c, "GetAttachSocketName")
                        sockets[#sockets + 1] = nm .. "@" .. tostring(sock or "None")
                    end
                end
            end
        end
    end
    if #skinned == 0 then
        local mainMesh = field(pawn, "Mesh")
        if valid(mainMesh) then
            skinned[#skinned + 1] = mainMesh
            names[#names + 1] = objName(mainMesh)
        end
    end

    local clsStatic = field(UE, "UStaticMeshComponent")
    if clsStatic then
        local comps = call(pawn, "K2_GetComponentsByClass", clsStatic)
        if comps then
            local len = call(comps, "Length") or 0
            for i = 1, len do
                local c = call(comps, "Get", i)
                if valid(c) then
                    local nm = objName(c)
                    static[#static + 1] = c
                    names[#names + 1] = nm
                    local sock = call(c, "GetAttachSocketName")
                    sockets[#sockets + 1] = nm .. "@" .. tostring(sock or "None")
                end
            end
        end
    end
    return skinned, static, names, sockets
end

local function looksLikeHeadPart(comp)
    local cname = objName(comp):lower()
    local sock = call(comp, "GetAttachSocketName")
    local sname = (sock ~= nil) and tostring(sock):lower() or ""
    if sname == "none" then sname = "" end
    for _, kw in ipairs(HEAD_PART_KEYWORDS) do
        if cname:find(kw, 1, true) or (sname ~= "" and sname:find(kw, 1, true)) then
            return true
        end
    end
    return false
end

local function hideSingleMesh(c)
    local prevHidden = field(c, "bHiddenInGame")
    local prevShadow = field(c, "bCastHiddenShadow")
    local _, okHide = call(c, "SetHiddenInGame", true, false)
    if okHide then
        if S.cfg.keep_shadow then
            call(c, "SetCastHiddenShadow", true)
        end
        S.hiddenMeshes[#S.hiddenMeshes + 1] = {
            comp = c,
            mode = "hidden_in_game",
            hiddenInGame = (prevHidden == true),
            castHiddenShadow = (prevShadow == true),
        }
        return true
    end
    local prevOwner = field(c, "bOwnerNoSee")
    local _, okOwner = call(c, "SetOwnerNoSee", true)
    if okOwner then
        S.hiddenMeshes[#S.hiddenMeshes + 1] = {
            comp = c,
            mode = "owner_no_see",
            ownerNoSee = (prevOwner == true),
        }
        return true
    end
    local prevVis = call(c, "IsVisible")
    local _, okVis = call(c, "SetVisibility", false, false)
    if okVis then
        S.hiddenMeshes[#S.hiddenMeshes + 1] = {
            comp = c,
            mode = "visibility",
            visible = (prevVis ~= false),
        }
        return true
    end
    return false
end

local function destroyShadowClones()
    for i = #S.shadowClones, 1, -1 do
        local rec = S.shadowClones[i]
        if valid(rec.origMesh) and rec.origCastShadow ~= nil then
            call(rec.origMesh, "SetCastShadow", rec.origCastShadow == true)
        end
        if valid(rec.clone) then
            call(rec.clone, "K2_DestroyComponent", rec.clone)
        end
    end
    S.shadowClones = {}
end

local function createShadowClone(pawn, origMesh)
    if not S.cfg.full_shadow or not S.cfg.keep_shadow then
        S.shadowStatus = "disabled"
        return false
    end
    local meshAsset = call(origMesh, "GetSkeletalMeshAsset") or field(origMesh, "SkeletalMesh")
    if not valid(meshAsset) then
        S.shadowStatus = "no_asset"
        return false
    end
    local clone = newObject("USkeletalMeshComponent", pawn)
    if not valid(clone) then
        S.shadowStatus = "new_comp_failed"
        return false
    end

    local _, okAsset = call(clone, "SetSkeletalMeshAsset", meshAsset)
    if not okAsset then
        okAsset = select(2, call(clone, "SetSkeletalMesh", meshAsset, false))
    end
    if not okAsset then
        call(clone, "K2_DestroyComponent", clone)
        S.shadowStatus = "set_asset_failed"
        return false
    end

    -- Register first, then attach so UE5 initializes scene transform & shadow proxy properly
    call(clone, "RegisterComponent")
    local attachRule = field(UE, "EAttachmentRule")
    local snap = field(attachRule, "SnapToTarget") or 2
    call(clone, "K2_AttachToComponent", origMesh, "None", snap, snap, snap, false)

    -- Follow original mesh animation pose (UE5.4: SetLeaderPoseComponent; fallback SetMasterPoseComponent)
    local _, okPose = call(clone, "SetLeaderPoseComponent", origMesh, true)
    if not okPose then
        okPose = select(2, call(clone, "SetMasterPoseComponent", origMesh, true))
    end
    if not okPose then
        call(clone, "K2_DestroyComponent", clone)
        S.shadowStatus = "pose_sync_failed"
        return false
    end

    -- Keep component visible to the shadow pass & pose ticker while skipping the main camera pass
    -- (SetHiddenInGame(true) + bCastHiddenShadow is ignored by some custom renderers).
    local _, okRmp = call(clone, "SetRenderInMainPass", false)
    if not okRmp then
        okRmp = pcall(function() clone.bRenderInMainPass = false end)
    end
    if not okRmp then
        call(clone, "K2_DestroyComponent", clone)
        S.shadowStatus = "no_render_main_pass_toggle"
        return false
    end

    call(clone, "SetRenderInDepthPass", false)
    call(clone, "SetCollisionEnabled", 0) -- ECollisionEnabled::NoCollision
    call(clone, "SetHiddenInGame", false, false)
    call(clone, "SetVisibility", true, false)
    call(clone, "SetCastShadow", true)
    call(clone, "SetCastHiddenShadow", true)
    call(clone, "SetComponentTickEnabled", true)
    pcall(function() clone.VisibilityBasedAnimTickOption = 0 end) -- AlwaysTickPoseAndRefreshBones

    local isReg, okReg = call(clone, "IsRegistered")
    if okReg and isReg == false then
        call(clone, "K2_DestroyComponent", clone)
        S.shadowStatus = "not_registered"
        return false
    end

    local prevCast = field(origMesh, "CastShadow")
    if prevCast == nil then prevCast = true end
    call(origMesh, "SetCastShadow", false)

    S.shadowClones[#S.shadowClones + 1] = {
        clone = clone,
        origMesh = origMesh,
        origCastShadow = (prevCast ~= false),
    }
    S.shadowStatus = "ok_rmp"
    return true
end

local function restoreMeshes()
    destroyShadowClones()

    for i = #S.hiddenBones, 1, -1 do
        local rec = S.hiddenBones[i]
        if valid(rec.comp) then
            call(rec.comp, "UnHideBoneByName", rec.bone)
        end
    end
    S.hiddenBones = {}

    for i = #S.hiddenMeshes, 1, -1 do
        local rec = S.hiddenMeshes[i]
        local c = rec.comp
        if valid(c) then
            if rec.mode == "hidden_in_game" then
                call(c, "SetCastHiddenShadow", rec.castHiddenShadow == true)
                call(c, "SetHiddenInGame", rec.hiddenInGame == true, false)
            elseif rec.mode == "owner_no_see" then
                call(c, "SetOwnerNoSee", rec.ownerNoSee == true)
            elseif rec.mode == "visibility" then
                call(c, "SetVisibility", rec.visible ~= false, false)
            end
        end
    end
    S.hiddenMeshes = {}
    S.hiddenPartNames = {}
    S.appliedHideMode = nil
    S.appliedNeckMode = nil
    S.appliedFullShadow = nil
    S.shadowStatus = "none"
end

local function applyHideMode(pawn)
    restoreMeshes()
    if not valid(pawn) then return end

    local mode = S.cfg.hide_mode or DEFAULTS.hide_mode
    local neckMode = S.cfg.neck_mode or DEFAULTS.neck_mode
    S.appliedHideMode = mode
    S.appliedNeckMode = neckMode
    S.appliedFullShadow = S.cfg.full_shadow

    local skinned, static, names, sockets = collectPawnMeshComponents(pawn)
    S.pawnMeshNames = names
    S.pawnMeshSockets = sockets

    if mode == "show_all" then
        return
    end

    if mode == "hide_all" then
        for _, c in ipairs(skinned) do
            if hideSingleMesh(c) then
                S.hiddenPartNames[#S.hiddenPartNames + 1] = objName(c)
            end
        end
        for _, c in ipairs(static) do
            if hideSingleMesh(c) then
                S.hiddenPartNames[#S.hiddenPartNames + 1] = objName(c)
            end
        end
        return
    end

    -- head_only: keep torso, arms, outfit, legs & weapons visible!
    local pboEnum = field(UE, "EPhysBodyOp")
    local pboNone = field(pboEnum, "PBO_None")
    if pboNone == nil then pboNone = 0 end

    local boneCandidates = (neckMode == "hide_neck") and NECK_BONES or HEAD_BONES
    for _, c in ipairs(skinned) do
        if looksLikeHeadPart(c) then
            if hideSingleMesh(c) then
                S.hiddenPartNames[#S.hiddenPartNames + 1] = objName(c)
            end
        else
            local hidBone = nil
            for _, boneName in ipairs(boneCandidates) do
                local idx, okIdx = call(c, "GetBoneIndex", boneName)
                if okIdx and type(idx) == "number" and idx >= 0 then
                    local _, okHide = call(c, "HideBoneByName", boneName, pboNone)
                    if okHide then
                        hidBone = boneName
                        S.hiddenBones[#S.hiddenBones + 1] = { comp = c, bone = boneName }
                        break
                    end
                end
            end
            -- Spawn a shadow-only full-body clone so the shadow keeps its head!
            if hidBone then
                createShadowClone(pawn, c)
            end
        end
    end

    for _, c in ipairs(static) do
        if looksLikeHeadPart(c) then
            if hideSingleMesh(c) then
                S.hiddenPartNames[#S.hiddenPartNames + 1] = objName(c)
            end
        end
    end
end

-- =========================================================
-- Camera positioning (smoothed relative Z) & rotation
-- =========================================================

local function getEyeHeight(pawn)
    if isMounted(pawn) then
        S.lastCapHalf = 0
        return S.cfg.mount_eye_height
    end
    local cap = field(pawn, "CapsuleComponent")
    if valid(cap) then
        local half = call(cap, "GetScaledCapsuleHalfHeight")
        if type(half) == "number" and half > 30 and half < 200 then
            S.lastCapHalf = half
            -- UE5 ACharacter location is the CAPSULE CENTER (feet = Z - half, top of head = Z + half).
            -- Eye level is ~0.68 * half above the center (~1.68 * half above feet).
            return half * 0.68
        end
    end
    S.lastCapHalf = 0
    return S.cfg.eye_height
end

local function computeEyeLocation(pawn, rot, dt)
    local pawnLoc = call(pawn, "K2_GetActorLocation")
    if not pawnLoc then return nil end
    local px, py, pz = field(pawnLoc, "X"), field(pawnLoc, "Y"), field(pawnLoc, "Z")
    if type(px) ~= "number" or type(py) ~= "number" or type(pz) ~= "number" then
        return nil
    end

    -- Base eye height anchored to pawn location (prevents horizontal bob & walk twitch!)
    local baseRelZ = getEyeHeight(pawn)
    S.lastBaseRelZ = baseRelZ
    local targetRelZ = baseRelZ
    S.socketUsed = "capsule"

    if S.cfg.use_head_socket then
        local mesh = field(pawn, "Mesh")
        if valid(mesh) then
            for _, sock in ipairs(HEAD_SOCKETS) do
                local hasSock, okHas = call(mesh, "DoesSocketExist", sock)
                if okHas and hasSock == true then
                    local sloc, okLoc = call(mesh, "GetSocketLocation", sock)
                    if okLoc and sloc then
                        local sz = field(sloc, "Z")
                        if type(sz) == "number" then
                            local dz = sz - pz
                            S.lastRawHeadDz = dz
                            if dz > 20 and dz < 160 then
                                -- Clamp animation spikes (sprint start/stop) relative to capsule eye height
                                targetRelZ = clamp(dz, baseRelZ - 12.0, baseRelZ + 10.0)
                                S.socketUsed = sock
                                break
                            end
                        end
                    end
                end
            end
        end
    end

    -- Smooth only relative Z so slopes/jumps stay instant while sprint bobbing is damped out
    local smooth = S.cfg.eye_smooth or 0.0
    if S.smoothRelZ == nil or smooth <= 0.0 then
        S.smoothRelZ = targetRelZ
    else
        local stepDt = (type(dt) == "number" and dt > 0 and dt < 0.25) and dt or 0.016
        local alpha = 1.0 - math.exp(-smooth * stepDt)
        S.smoothRelZ = S.smoothRelZ + (targetRelZ - S.smoothRelZ) * alpha
    end

    local yawRad = math.rad(field(rot, "Yaw") or 0)
    local fx, fy = math.cos(yawRad), math.sin(yawRad)
    local ex = px + fx * S.cfg.forward_offset
    local ey = py + fy * S.cfg.forward_offset
    local ez = pz + S.smoothRelZ + S.cfg.up_offset

    local vecCtor = field(UE, "FVector")
    if vecCtor then
        local ok, vec = pcall(vecCtor, ex, ey, ez)
        if ok and vec then return vec end
    end
    return nil
end

local function setCameraTransform(actor, loc, rot)
    if not valid(actor) then return false end
    if not S.hitResult then
        local hitCtor = field(UE, "FHitResult")
        if hitCtor then
            local okH, hit = pcall(hitCtor)
            if okH and hit then S.hitResult = hit end
        end
    end
    local _, ok = call(actor, "K2_SetActorLocationAndRotation", loc, rot, false, S.hitResult, false)
    if ok then return true end
    local _, okLoc = call(actor, "K2_SetActorLocation", loc, false, S.hitResult, false)
    local _, okRot = call(actor, "K2_SetActorRotation", rot, false)
    return okLoc or okRot
end

local function ensureCameraActor(world, loc, rot)
    if valid(S.fpCamera) then return S.fpCamera end
    local camClass = field(UE, "ACameraActor")
    if not camClass then return nil end
    local staticCls = callStatic(camClass, "StaticClass")
    if not staticCls then return nil end

    local transCtor = field(UE, "FTransform")
    local actor = nil
    if transCtor then
        local okT, tr = pcall(transCtor)
        if okT and tr then
            pcall(function() tr.Translation = loc end)
            local spawned, okS = call(world, "SpawnActor", staticCls, tr)
            if okS and valid(spawned) then actor = spawned end
        end
    end
    if not valid(actor) then
        local gs = field(UE, "UGameplayStatics")
        if gs and transCtor then
            local okT, tr = pcall(transCtor)
            if okT and tr then
                pcall(function() tr.Translation = loc end)
                local deferred, okBegin = callStatic(gs, "BeginDeferredActorSpawnFromClass", world, staticCls, tr)
                if okBegin and valid(deferred) then
                    local fin, okFin = callStatic(gs, "FinishSpawningActor", deferred, tr)
                    if okFin and valid(fin) then actor = fin end
                end
            end
        end
    end
    if valid(actor) then
        local camComp = field(actor, "CameraComponent") or call(actor, "GetCameraComponent")
        if valid(camComp) then
            call(camComp, "SetConstrainAspectRatio", false)
            call(camComp, "SetFieldOfView", S.cfg.fov)
        end
        setCameraTransform(actor, loc, rot)
        S.fpCamera = actor
    end
    return S.fpCamera
end

local function destroyCameraActor()
    if valid(S.fpCamera) then
        call(S.fpCamera, "K2_DestroyActor")
    end
    S.fpCamera = nil
end

local function applyViewTarget(pc, target)
    if not valid(pc) or not valid(target) then return false end
    local _, ok = call(pc, "SetViewTargetWithBlend", target, 0.0)
    if ok then return true end
    local _, ok2 = call(pc, "SetViewTarget", target)
    return ok2
end

local function angleDiff(a, b)
    local d = (a - b) % 360.0
    if d > 180.0 then d = d - 360.0 end
    return d
end

local function normalizeYaw(y)
    y = y % 360.0
    if y > 180.0 then y = y - 360.0 end
    return y
end

local function clampPitch(p)
    local lim = S.cfg.pitch_limit or 85.0
    if p > lim then return lim end
    if p < -lim then return -lim end
    return p
end

local function makeRotator(pitch, yaw, roll)
    local ctor = field(UE, "FRotator")
    if not ctor then return nil end
    local ok, r = pcall(ctor, pitch, yaw, roll or 0.0)
    if ok and r then return r end
    return nil
end

local function readCameraSystemRot()
    local cam = field(_SP, "CameraSystem")
    if not cam then return nil, nil end
    local r, ok = call(cam, "GetCameraViewRotation")
    if ok and r then
        local p, y = field(r, "Pitch"), field(r, "Yaw")
        if type(p) == "number" and type(y) == "number" then
            return p, y
        end
    end
    return nil, nil
end

local function readInitialLookRotation(pc)
    local mgr = field(pc, "PlayerCameraManager")
    if valid(mgr) then
        local r, ok = call(mgr, "GetCameraRotation")
        if ok and r then
            local p, y = field(r, "Pitch"), field(r, "Yaw")
            if type(p) == "number" and type(y) == "number" then
                return clampPitch(p), normalizeYaw(y)
            end
        end
    end
    local cr, okC = call(pc, "GetControlRotation")
    if okC and cr then
        local p, y = field(cr, "Pitch"), field(cr, "Yaw")
        if type(p) == "number" and type(y) == "number" then
            return clampPitch(p), normalizeYaw(y)
        end
    end
    return 0.0, 0.0
end

local function readMouseDelta(pc)
    local fn = field(pc, "GetInputMouseDelta")
    if type(fn) == "function" then
        local ok, dx, dy = pcall(fn, pc, 0.0, 0.0)
        if ok and type(dx) == "number" and type(dy) == "number" then
            return dx, dy, "mouse_delta"
        end
    end
    local fkeyCtor = field(UE, "FKey")
    if fkeyCtor then
        if not S.keyMouseX then
            local okX, kx = pcall(fkeyCtor)
            if okX and kx and pcall(function() kx.KeyName = "MouseX" end) then S.keyMouseX = kx end
        end
        if not S.keyMouseY then
            local okY, ky = pcall(fkeyCtor)
            if okY and ky and pcall(function() ky.KeyName = "MouseY" end) then S.keyMouseY = ky end
        end
        if S.keyMouseX and S.keyMouseY then
            local ax, okX = call(pc, "GetInputAxisKeyValue", S.keyMouseX)
            local ay, okY = call(pc, "GetInputAxisKeyValue", S.keyMouseY)
            if okX and okY and type(ax) == "number" and type(ay) == "number" then
                return ax, ay, "mouse_axis"
            end
        end
    end
    return 0.0, 0.0, "none"
end

local function updateFirstPersonRotation(pc)
    local ign, okIgn = call(pc, "IsLookInputIgnored")
    S.ignoreLook = okIgn and (ign and "1" or "0") or "n/a"

    local ctrlRot = call(pc, "GetControlRotation")
    local cp = ctrlRot and field(ctrlRot, "Pitch")
    local cy = ctrlRot and field(ctrlRot, "Yaw")
    local ctrlChanged = false
    if type(cp) == "number" and type(cy) == "number" then
        if S.prevCtrlYaw ~= nil and S.prevCtrlPitch ~= nil then
            if math.abs(angleDiff(cy, S.prevCtrlYaw)) > 0.001 or math.abs(angleDiff(cp, S.prevCtrlPitch)) > 0.001 then
                ctrlChanged = true
            end
        end
    end

    local camp, camy = readCameraSystemRot()
    local camChanged = false
    if camp ~= nil and camy ~= nil then
        if S.prevCamYaw ~= nil and S.prevCamPitch ~= nil then
            if math.abs(angleDiff(camy, S.prevCamYaw)) > 0.001 or math.abs(angleDiff(camp, S.prevCamPitch)) > 0.001 then
                camChanged = true
            end
        end
    end

    local dx, dy, mouseSrc = readMouseDelta(pc)
    S.lastMouseDX, S.lastMouseDY = dx, dy
    local mouseMoved = (math.abs(dx) > 0.0001 or math.abs(dy) > 0.0001)

    local wroteCtrl = false
    if ctrlChanged then
        S.fpYaw = normalizeYaw(cy)
        S.fpPitch = clampPitch(cp)
        S.lookSource = "ctrl_rot"
        S.lookMoveHits = S.lookMoveHits + 1
    elseif camChanged then
        S.fpYaw = normalizeYaw(camy)
        S.fpPitch = clampPitch(camp)
        S.lookSource = "cam_sys"
        S.lookMoveHits = S.lookMoveHits + 1
        wroteCtrl = true
    elseif mouseMoved then
        local sens = S.cfg.mouse_sens or 0.15
        local signY = S.cfg.invert_y and -1.0 or 1.0
        S.fpYaw = normalizeYaw(S.fpYaw + dx * sens)
        S.fpPitch = clampPitch(S.fpPitch + dy * sens * signY)
        S.lookSource = mouseSrc
        S.lookMoveHits = S.lookMoveHits + 1
        wroteCtrl = true
    elseif type(cy) == "number" and math.abs(angleDiff(cy, S.fpYaw)) > 0.25 then
        -- Keep UE5 movement reference yaw locked to camera yaw
        wroteCtrl = true
    end

    local newRot = makeRotator(S.fpPitch, S.fpYaw, 0.0)
    if wroteCtrl and newRot then
        call(pc, "SetControlRotation", newRot)
        S.prevCtrlYaw = S.fpYaw
        S.prevCtrlPitch = S.fpPitch
    else
        S.prevCtrlYaw = cy
        S.prevCtrlPitch = cp
    end
    S.prevCamYaw = camy
    S.prevCamPitch = camp

    return newRot or ctrlRot
end

local function restorePawnRotationFlags()
    local rec = S.savedRotFlags
    if not rec then return end
    if valid(rec.pawn) and rec.useCtrlYaw ~= nil then
        pcall(function() rec.pawn.bUseControllerRotationYaw = rec.useCtrlYaw end)
    end
    if valid(rec.moveComp) then
        if rec.orientToMove ~= nil then
            pcall(function() rec.moveComp.bOrientRotationToMovement = rec.orientToMove end)
        end
        if rec.useCtrlDesired ~= nil then
            pcall(function() rec.moveComp.bUseControllerDesiredRotation = rec.useCtrlDesired end)
        end
    end
    if valid(rec.pawn) and rec.origMeshRelYaw ~= nil then
        local mesh = field(rec.pawn, "Mesh")
        if valid(mesh) then
            local mr = call(mesh, "K2_GetRelativeRotation")
            local mp = mr and field(mr, "Pitch") or 0.0
            local mroll = mr and field(mr, "Roll") or 0.0
            local r = makeRotator(mp, rec.origMeshRelYaw, mroll)
            if r then call(mesh, "K2_SetRelativeRotation", r, false, S.hitResult, false) end
        end
    end
    S.savedRotFlags = nil
end

local function applyPawnFollowCamera(pawn, yaw, snapIfFar)
    if not valid(pawn) then return end
    if not S.cfg.follow_camera or isMounted(pawn) then
        restorePawnRotationFlags()
        return
    end

    if not S.savedRotFlags or S.savedRotFlags.pawn ~= pawn then
        restorePawnRotationFlags()
        local moveComp = field(pawn, "CharacterMovement")
        local mesh = field(pawn, "Mesh")
        local mr = valid(mesh) and call(mesh, "K2_GetRelativeRotation")
        S.savedRotFlags = {
            pawn = pawn,
            moveComp = valid(moveComp) and moveComp or nil,
            useCtrlYaw = field(pawn, "bUseControllerRotationYaw"),
            orientToMove = valid(moveComp) and field(moveComp, "bOrientRotationToMovement") or nil,
            useCtrlDesired = valid(moveComp) and field(moveComp, "bUseControllerDesiredRotation") or nil,
            origMeshRelYaw = mr and field(mr, "Yaw") or nil,
        }
    end

    -- Re-apply every tick so C++ movement states cannot silently turn orient-to-movement back on
    pcall(function() pawn.bUseControllerRotationYaw = true end)
    local mc = S.savedRotFlags.moveComp
    if valid(mc) then
        pcall(function() mc.bOrientRotationToMovement = false end)
        pcall(function() mc.bUseControllerDesiredRotation = false end)
        local om = field(mc, "bOrientRotationToMovement")
        S.lastOrientFlag = (om == nil) and "n/a" or (om and "1" or "0")
    end
    local uc = field(pawn, "bUseControllerRotationYaw")
    S.lastUseCtrlFlag = (uc == nil) and "n/a" or (uc and "1" or "0")

    local aRot = call(pawn, "K2_GetActorRotation")
    local aYaw = aRot and field(aRot, "Yaw")
    if type(aYaw) == "number" then S.lastPawnYaw = aYaw end

    -- Keep pawn facing camera yaw tightly (fixes A/D sideways turning in action RPGs)
    if snapIfFar and (type(aYaw) ~= "number" or math.abs(angleDiff(aYaw, yaw)) > 0.35) then
        local yawRot = makeRotator(0.0, yaw, 0.0)
        if yawRot then
            call(pawn, "K2_SetActorRotation", yawRot, false)
        end
    end

    -- Record & keep mesh relative yaw locked if locomotion twists the mesh directly
    local mesh = field(pawn, "Mesh")
    if valid(mesh) then
        local mr = call(mesh, "K2_GetRelativeRotation")
        local my = mr and field(mr, "Yaw")
        if type(my) == "number" then
            S.lastMeshRelYaw = my
            if S.savedRotFlags.origMeshRelYaw ~= nil and math.abs(angleDiff(my, S.savedRotFlags.origMeshRelYaw)) > 1.0 then
                local mp = field(mr, "Pitch") or 0.0
                local mroll = field(mr, "Roll") or 0.0
                local fixR = makeRotator(mp, S.savedRotFlags.origMeshRelYaw, mroll)
                if fixR then call(mesh, "K2_SetRelativeRotation", fixR, false, S.hitResult, false) end
            end
        end
    end
end

local function deactivate(reason, destroyActor, keepDiagnostics)
    restorePawnRotationFlags()
    restoreMeshes()
    if S.active and valid(S.pc) then
        local restore = valid(S.origViewTarget) and S.origViewTarget or (valid(S.pawn) and S.pawn or nil)
        if restore then
            applyViewTarget(S.pc, restore)
        end
        if S.origFOV then
            local mgr = field(S.pc, "PlayerCameraManager")
            if valid(mgr) then
                call(mgr, "UnlockFOV")
            end
        end
    end
    S.active = false
    S.pausedReason = reason
    S.origViewTarget = nil
    S.origFOV = nil
    S.smoothRelZ = nil
    if destroyActor then
        destroyCameraActor()
    end
    if not keepDiagnostics then
        S.stage = reason and ("paused:" .. reason) or "third_person"
    end
    pcall(updateHud, true)
    writeStatus(true)
end

local function activate(world, pc, pawn)
    local p, y = readInitialLookRotation(pc)
    S.fpPitch = p
    S.fpYaw = y
    S.smoothRelZ = nil
    S.lookSource = "init"
    local cr = call(pc, "GetControlRotation")
    S.prevCtrlPitch = cr and field(cr, "Pitch") or p
    S.prevCtrlYaw = cr and field(cr, "Yaw") or y
    local camp, camy = readCameraSystemRot()
    S.prevCamPitch = camp
    S.prevCamYaw = camy

    local rot = makeRotator(S.fpPitch, S.fpYaw, 0.0) or cr
    if not rot then return false, "no_control_rotation" end
    local eye = computeEyeLocation(pawn, rot, 0.016)
    if not eye then return false, "no_eye_location" end

    local camActor = ensureCameraActor(world, eye, rot)
    if not valid(camActor) then return false, "spawn_camera_failed" end

    local curVT = call(pc, "GetViewTarget")
    if valid(curVT) and curVT ~= camActor then
        S.origViewTarget = curVT
    else
        S.origViewTarget = pawn
    end

    local mgr = field(pc, "PlayerCameraManager")
    if valid(mgr) then
        local fov = call(mgr, "GetFOVAngle")
        if type(fov) == "number" and fov > 20 and fov < 160 then
            S.origFOV = fov
        end
    end

    -- Sync control rotation before switching view target
    call(pc, "SetControlRotation", rot)
    local camComp = field(camActor, "CameraComponent") or call(camActor, "GetCameraComponent")
    if valid(camComp) then
        call(camComp, "SetFieldOfView", S.cfg.fov)
    end
    setCameraTransform(camActor, eye, rot)

    if not applyViewTarget(pc, camActor) then
        return false, "set_view_target_failed"
    end

    applyHideMode(pawn)
    applyPawnFollowCamera(pawn, S.fpYaw, true)
    S.active = true
    S.pausedReason = nil
    S.lastEye = eye
    S.lastRot = rot
    S.stage = "first_person"
    S.lastActiveStage = "first_person"
    pcall(updateHud, true)
    writeStatus(true)
    return true
end

local function updateFirstPerson(world, pc, pawn, freezeRotation, dt)
    local rot
    if freezeRotation then
        rot = makeRotator(S.fpPitch, S.fpYaw, 0.0)
    else
        rot = updateFirstPersonRotation(pc)
    end
    if not rot then return end
    local eye = computeEyeLocation(pawn, rot, dt)
    if not eye then return end

    local camActor = ensureCameraActor(world, eye, rot)
    if not valid(camActor) then
        deactivate("camera_lost", true, false)
        return
    end

    local camComp = field(camActor, "CameraComponent") or call(camActor, "GetCameraComponent")
    if valid(camComp) then
        call(camComp, "SetFieldOfView", S.cfg.fov)
    end
    setCameraTransform(camActor, eye, rot)

    local curVT = call(pc, "GetViewTarget")
    if curVT ~= camActor then
        applyViewTarget(pc, camActor)
    end

    if not freezeRotation then
        applyPawnFollowCamera(pawn, S.fpYaw, true)
    end

    if S.appliedHideMode ~= S.cfg.hide_mode
        or S.appliedNeckMode ~= S.cfg.neck_mode
        or S.appliedFullShadow ~= S.cfg.full_shadow then
        applyHideMode(pawn)
    end

    S.lastEye = eye
    S.lastRot = rot
end

-- =========================================================
-- In-game Settings GUI (F8)
-- =========================================================

local function cycleChoice(current, list, dir)
    local idx = 1
    for i, m in ipairs(list) do
        if m == current then idx = i; break end
    end
    idx = ((idx - 1 + dir) % #list) + 1
    return list[idx]
end

local function refreshMenuValues()
    if not S.menuOpen then return end
    local vt = S.menuValueTexts
    setWidgetText(vt.hide_mode, HIDE_MODE_LABELS[S.cfg.hide_mode] or S.cfg.hide_mode)
    setWidgetText(vt.neck_mode, NECK_MODE_LABELS[S.cfg.neck_mode] or S.cfg.neck_mode)
    setWidgetText(vt.fov, string.format("%.0f", S.cfg.fov))
    setWidgetText(vt.forward_offset, string.format("%.0f", S.cfg.forward_offset))
    setWidgetText(vt.up_offset, string.format("%.0f", S.cfg.up_offset))
    setWidgetText(vt.eye_smooth, string.format("%.0f", S.cfg.eye_smooth))
    setWidgetText(vt.mouse_sens, string.format("%.2f", S.cfg.mouse_sens))
    setWidgetText(vt.pitch_limit, string.format("%.0f", S.cfg.pitch_limit))
    setWidgetText(vt.invert_y, S.cfg.invert_y and "ON" or "OFF")
    setWidgetText(vt.full_shadow, S.cfg.full_shadow and "ON" or "OFF")
    setWidgetText(vt.keep_shadow, S.cfg.keep_shadow and "ON" or "OFF")
    setWidgetText(vt.auto_resume, S.cfg.auto_resume and "ON" or "OFF")
    setWidgetText(vt.use_head_socket, S.cfg.use_head_socket and "ON" or "OFF")
    setWidgetText(vt.follow_camera, S.cfg.follow_camera and "ON" or "OFF")
    setWidgetText(vt.show_hud, S.cfg.show_hud and "ON" or "OFF")
    setWidgetText(vt.fp_toggle, S.enabled and "FP: ON" or "FP: OFF")
end

local function destroyMenu()
    if valid(S.menuBorder) then
        call(S.menuBorder, "RemoveFromParent")
    end
    S.menuBorder = nil
    S.menuCanvas = nil
    S.menuButtons = {}
    S.menuValueTexts = {}
end

local function setMenuOpen(open)
    if S.menuOpen == open then return end
    S.menuOpen = open

    if valid(S.pc) then
        if open then
            if field(S.pc, "bShowMouseCursor") ~= true then
                S.menuForcedCursor = true
                pcall(function() S.pc.bShowMouseCursor = true end)
                local wbl = field(UE, "UWidgetBlueprintLibrary")
                if wbl then
                    local lockEnum = field(UE, "EMouseLockMode")
                    local doNotLock = field(lockEnum, "DoNotLock") or 0
                    callStatic(wbl, "SetInputMode_GameAndUIEx", S.pc, nil, doNotLock, false)
                end
            else
                S.menuForcedCursor = false
            end
        else
            saveConfig()
            if S.menuForcedCursor then
                pcall(function() S.pc.bShowMouseCursor = false end)
                local wbl = field(UE, "UWidgetBlueprintLibrary")
                if wbl then
                    callStatic(wbl, "SetInputMode_GameOnly", S.pc)
                end
                S.menuForcedCursor = false
            end
            destroyMenu()
        end
    elseif not open then
        saveConfig()
        destroyMenu()
    end

    pcall(updateHud, true)
    writeStatus(true)
end

local function makeMenuButton(owner, label, width, action)
    local btn = newObject("UButton", owner)
    if not valid(btn) then return nil end
    local bg = makeLinearColor(0.14, 0.20, 0.30, 0.92)
    if bg then call(btn, "SetBackgroundColor", bg) end

    local txt = makeText(owner, label, 13, 0.95, 0.98, 1.0)
    if valid(txt) then
        call(btn, "SetContent", txt)
    end

    local sb = newObject("USizeBox", owner)
    local out = btn
    if valid(sb) then
        call(sb, "SetWidthOverride", width or 34)
        call(sb, "SetHeightOverride", 24)
        call(sb, "SetContent", btn)
        out = sb
    end

    S.menuButtons[#S.menuButtons + 1] = { btn = btn, action = action, wasPressed = false, labelWidget = txt }
    return out
end

local function addMenuRow(owner, vbox, label, valueKey, minusAct, plusAct)
    local row = newObject("UHorizontalBox", owner)
    if not valid(row) then return end

    local lbl = makeText(owner, label, 12, 0.85, 0.90, 0.98)
    if valid(lbl) then
        local sbL = newObject("USizeBox", owner)
        local childL = lbl
        if valid(sbL) then
            call(sbL, "SetWidthOverride", 140)
            call(sbL, "SetContent", lbl)
            childL = sbL
        end
        local sl = call(row, "AddChild", childL)
        if sl then call(sl, "SetVerticalAlignment", 2) end
    end

    local bMinus = makeMenuButton(owner, "<", 28, minusAct)
    if valid(bMinus) then
        local s1 = call(row, "AddChild", bMinus)
        if s1 then
            local p = makeMargin(2, 1, 2, 1)
            if p then call(s1, "SetPadding", p) end
        end
    end

    local valTxt = makeText(owner, "-", 12, 0.40, 0.95, 1.0)
    if valid(valTxt) then
        S.menuValueTexts[valueKey] = valTxt
        local sbV = newObject("USizeBox", owner)
        local childV = valTxt
        if valid(sbV) then
            call(sbV, "SetWidthOverride", 96)
            call(sbV, "SetContent", valTxt)
            childV = sbV
        end
        local sv = call(row, "AddChild", childV)
        if sv then
            call(sv, "SetHorizontalAlignment", 2)
            call(sv, "SetVerticalAlignment", 2)
        end
    end

    local bPlus = makeMenuButton(owner, ">", 28, plusAct)
    if valid(bPlus) then
        local s2 = call(row, "AddChild", bPlus)
        if s2 then
            local p = makeMargin(2, 1, 2, 1)
            if p then call(s2, "SetPadding", p) end
        end
    end

    local rSlot = call(vbox, "AddChild", row)
    if rSlot then
        local p = makeMargin(0, 2, 0, 2)
        if p then call(rSlot, "SetPadding", p) end
    end
end

local function addToggleRow(owner, vbox, label, valueKey, toggleAct)
    local row = newObject("UHorizontalBox", owner)
    if not valid(row) then return end

    local lbl = makeText(owner, label, 12, 0.85, 0.90, 0.98)
    if valid(lbl) then
        local sbL = newObject("USizeBox", owner)
        local childL = lbl
        if valid(sbL) then
            call(sbL, "SetWidthOverride", 204)
            call(sbL, "SetContent", lbl)
            childL = sbL
        end
        local sl = call(row, "AddChild", childL)
        if sl then call(sl, "SetVerticalAlignment", 2) end
    end

    local bTog = makeMenuButton(owner, "OFF", 96, toggleAct)
    if valid(bTog) then
        local entry = S.menuButtons[#S.menuButtons]
        if entry and valid(entry.labelWidget) then
            S.menuValueTexts[valueKey] = entry.labelWidget
        end
        local st = call(row, "AddChild", bTog)
        if st then
            local p = makeMargin(2, 1, 2, 1)
            if p then call(st, "SetPadding", p) end
        end
    end

    local rSlot = call(vbox, "AddChild", row)
    if rSlot then
        local p = makeMargin(0, 2, 0, 2)
        if p then call(rSlot, "SetPadding", p) end
    end
end

local function ensureMenu()
    if valid(S.menuBorder) and valid(S.menuCanvas) then return true end
    destroyMenu()

    local canvas, owner = findRootCanvas()
    if not valid(canvas) or not valid(owner) then
        S.menuError = "no_canvas"
        return false
    end

    local border = newObject("UBorder", owner)
    local vbox = newObject("UVerticalBox", owner)
    if not valid(border) or not valid(vbox) then
        S.menuError = "create_panel_failed"
        return false
    end

    local bg = makeLinearColor(0.03, 0.05, 0.10, 0.92)
    if bg then call(border, "SetBrushColor", bg) end
    local pad = makeMargin(14, 10, 14, 10)
    if pad then call(border, "SetPadding", pad) end

    -- Header row
    local header = newObject("UHorizontalBox", owner)
    if valid(header) then
        local title = makeText(owner, "SP First Person v" .. VERSION, 14, 0.45, 0.95, 1.0)
        if valid(title) then
            local sbT = newObject("USizeBox", owner)
            local childT = title
            if valid(sbT) then
                call(sbT, "SetWidthOverride", 262)
                call(sbT, "SetContent", title)
                childT = sbT
            end
            local st = call(header, "AddChild", childT)
            if st then call(st, "SetVerticalAlignment", 2) end
        end
        local bClose = makeMenuButton(owner, "X", 34, function()
            setMenuOpen(false)
        end)
        if valid(bClose) then call(header, "AddChild", bClose) end
        local hs = call(vbox, "AddChild", header)
        if hs then
            local p = makeMargin(0, 0, 0, 6)
            if p then call(hs, "SetPadding", p) end
        end
    end

    -- Body & camera rows
    addMenuRow(owner, vbox, "Body Mode", "hide_mode",
        function()
            S.cfg.hide_mode = cycleChoice(S.cfg.hide_mode, HIDE_MODES, -1)
            if S.active and valid(S.pawn) then applyHideMode(S.pawn) end
        end,
        function()
            S.cfg.hide_mode = cycleChoice(S.cfg.hide_mode, HIDE_MODES, 1)
            if S.active and valid(S.pawn) then applyHideMode(S.pawn) end
        end)
    addMenuRow(owner, vbox, "Neck Mode", "neck_mode",
        function()
            S.cfg.neck_mode = cycleChoice(S.cfg.neck_mode, NECK_MODES, -1)
            if S.active and valid(S.pawn) then applyHideMode(S.pawn) end
        end,
        function()
            S.cfg.neck_mode = cycleChoice(S.cfg.neck_mode, NECK_MODES, 1)
            if S.active and valid(S.pawn) then applyHideMode(S.pawn) end
        end)
    addMenuRow(owner, vbox, "FOV", "fov",
        function() S.cfg.fov = clamp(roundStep(S.cfg.fov - 5, 1), 40, 140) end,
        function() S.cfg.fov = clamp(roundStep(S.cfg.fov + 5, 1), 40, 140) end)
    addMenuRow(owner, vbox, "Forward Offset", "forward_offset",
        function() S.cfg.forward_offset = clamp(roundStep(S.cfg.forward_offset - 2, 1), -50, 80) end,
        function() S.cfg.forward_offset = clamp(roundStep(S.cfg.forward_offset + 2, 1), -50, 80) end)
    addMenuRow(owner, vbox, "Up Offset", "up_offset",
        function() S.cfg.up_offset = clamp(roundStep(S.cfg.up_offset - 2, 1), -60, 80) end,
        function() S.cfg.up_offset = clamp(roundStep(S.cfg.up_offset + 2, 1), -60, 80) end)
    addMenuRow(owner, vbox, "Eye Smooth", "eye_smooth",
        function() S.cfg.eye_smooth = clamp(roundStep(S.cfg.eye_smooth - 2, 1), 0, 30) end,
        function() S.cfg.eye_smooth = clamp(roundStep(S.cfg.eye_smooth + 2, 1), 0, 30) end)
    addMenuRow(owner, vbox, "Mouse Sens", "mouse_sens",
        function() S.cfg.mouse_sens = clamp(roundStep(S.cfg.mouse_sens - 0.02, 2), 0.01, 2.0) end,
        function() S.cfg.mouse_sens = clamp(roundStep(S.cfg.mouse_sens + 0.02, 2), 0.01, 2.0) end)
    addMenuRow(owner, vbox, "Pitch Limit", "pitch_limit",
        function() S.cfg.pitch_limit = clamp(roundStep(S.cfg.pitch_limit - 5, 1), 30, 89.5) end,
        function() S.cfg.pitch_limit = clamp(roundStep(S.cfg.pitch_limit + 5, 1), 30, 89.5) end)

    -- Toggles
    addToggleRow(owner, vbox, "Full Head Shadow", "full_shadow", function()
        S.cfg.full_shadow = not S.cfg.full_shadow
        if S.active and valid(S.pawn) then applyHideMode(S.pawn) end
    end)
    addToggleRow(owner, vbox, "Follow Camera", "follow_camera", function()
        S.cfg.follow_camera = not S.cfg.follow_camera
        if S.active and valid(S.pawn) then
            applyPawnFollowCamera(S.pawn, S.fpYaw, true)
        elseif not S.cfg.follow_camera then
            restorePawnRotationFlags()
        end
    end)
    addToggleRow(owner, vbox, "Invert Y", "invert_y", function()
        S.cfg.invert_y = not S.cfg.invert_y
    end)
    addToggleRow(owner, vbox, "Keep Shadow", "keep_shadow", function()
        S.cfg.keep_shadow = not S.cfg.keep_shadow
        if S.active and valid(S.pawn) then applyHideMode(S.pawn) end
    end)
    addToggleRow(owner, vbox, "Auto Resume", "auto_resume", function()
        S.cfg.auto_resume = not S.cfg.auto_resume
    end)
    addToggleRow(owner, vbox, "Head Socket", "use_head_socket", function()
        S.cfg.use_head_socket = not S.cfg.use_head_socket
    end)
    addToggleRow(owner, vbox, "HUD Badge", "show_hud", function()
        S.cfg.show_hud = not S.cfg.show_hud
        pcall(updateHud, true)
    end)

    -- Footer action buttons
    local footer = newObject("UHorizontalBox", owner)
    if valid(footer) then
        local bSave = makeMenuButton(owner, "Save", 92, function()
            if saveConfig() then
                pcall(showToast, "SPFP: Settings saved")
            else
                pcall(showToast, "SPFP: Save failed")
            end
        end)
        local bReset = makeMenuButton(owner, "Reset", 92, function()
            local keepKey, keepMenu = S.cfg.key, S.cfg.menu_key
            S.cfg = copyDefaults()
            S.cfg.key, S.cfg.menu_key = keepKey, keepMenu
            if S.active and valid(S.pawn) then applyHideMode(S.pawn) end
            saveConfig()
            pcall(showToast, "SPFP: Reset to defaults")
        end)
        local bFP = makeMenuButton(owner, "FP: OFF", 104, function()
            if not valid(S.world) or not valid(S.pc) or not valid(S.pawn) then return end
            S.toggles = S.toggles + 1
            S.enabled = not S.enabled
            if S.enabled then
                local ok, err = activate(S.world, S.pc, S.pawn)
                if not ok then
                    S.enabled = false
                    S.lastError = err
                end
            else
                deactivate(nil, true, false)
            end
        end)
        if valid(bFP) then
            local entry = S.menuButtons[#S.menuButtons]
            if entry and valid(entry.labelWidget) then
                S.menuValueTexts.fp_toggle = entry.labelWidget
            end
        end
        for _, w in ipairs({ bSave, bReset, bFP }) do
            if valid(w) then
                local sl = call(footer, "AddChild", w)
                if sl then
                    local p = makeMargin(3, 6, 3, 2)
                    if p then call(sl, "SetPadding", p) end
                end
            end
        end
        call(vbox, "AddChild", footer)
    end

    local hint = makeText(owner, (S.cfg.menu_key or "F8") .. ": Close & Save  |  " .. (S.cfg.key or "Z") .. ": Toggle FP", 11, 0.65, 0.72, 0.82)
    if valid(hint) then
        local hsl = call(vbox, "AddChild", hint)
        if hsl then
            local p = makeMargin(0, 4, 0, 0)
            if p then call(hsl, "SetPadding", p) end
            call(hsl, "SetHorizontalAlignment", 2)
        end
    end

    call(border, "SetContent", vbox)
    local slot = call(canvas, "AddChild", border)
    if not slot then
        S.menuError = "add_panel_failed"
        return false
    end

    local anc = makeAnchors(1.0, 0.5, 1.0, 0.5)
    if anc then call(slot, "SetAnchors", anc) end
    local align = makeVec2(1.0, 0.5)
    if align then call(slot, "SetAlignment", align) end
    local off = makeMargin(-24, 0, 340, 520)
    if off then call(slot, "SetOffsets", off) end
    call(slot, "SetAutoSize", true)
    call(slot, "SetZOrder", 99999)

    S.menuBorder = border
    S.menuCanvas = canvas
    S.menuError = nil
    refreshMenuValues()
    return true
end

local function pollMenuButtons()
    if not S.menuOpen or #S.menuButtons == 0 then return end
    for _, entry in ipairs(S.menuButtons) do
        local b = entry.btn
        if valid(b) and type(entry.action) == "function" then
            local pressed, okP = call(b, "IsPressed")
            local hovered, okH = call(b, "IsHovered")
            local isP = okP and pressed == true
            local isH = okH and hovered == true
            if entry.wasPressed and not isP and isH then
                pcall(entry.action)
                refreshMenuValues()
                pcall(updateHud, true)
                writeStatus(true)
            end
            entry.wasPressed = isP
        end
    end
end

-- =========================================================
-- Main tick & lifecycle
-- =========================================================

function M.Tick(dt)
    if S.failed or S.shutdown then return end
    if type(dt) ~= "number" or dt < 0 or dt > 0.5 then dt = 0.016 end
    S.ticks = S.ticks + 1
    S.lastDt = dt
    S.elapsed = S.elapsed + dt

    if not S.configLoaded then
        S.configLoaded = true
        pcall(loadConfig)
        S.stage = "ticking"
        writeStatus(true)
    end

    local world = call(_SP, "GetWorld")
    if not valid(world) then
        if S.menuOpen then setMenuOpen(false) end
        if S.active then deactivate("no_world", true, false) end
        S.world, S.pc, S.pawn = nil, nil, nil
        S.stage = "wait_world"
        pcall(updateHud, false)
        writeStatus(false)
        return
    end

    if world ~= S.world then
        if S.menuOpen then setMenuOpen(false) end
        if S.active or valid(S.fpCamera) then
            deactivate("world_changed", true, false)
        end
        destroyHudBadge()
        S.world = world
        S.prevKeyDown = false
        S.prevMenuKeyDown = false
    end

    local gs = field(UE, "UGameplayStatics")
    local pc = gs and callStatic(gs, "GetPlayerController", world, 0)
    if not valid(pc) then
        local gi = call(world, "GetGameInstance")
        if valid(gi) then
            local gpc = call(gi, "GetFirstLocalPlayerController")
            if valid(gpc) then pc = gpc end
        end
    end
    if not valid(pc) then
        if S.menuOpen then setMenuOpen(false) end
        if S.active then deactivate("no_pc", true, false) end
        S.pc, S.pawn = nil, nil
        S.stage = "wait_pc"
        pcall(updateHud, false)
        writeStatus(false)
        return
    end

    local pawn = field(pc, "Pawn")
    if not valid(pawn) then
        if S.menuOpen then setMenuOpen(false) end
        if S.active then deactivate("no_pawn", false, false) end
        S.pc = pc
        S.pawn = nil
        S.stage = "wait_pawn"
        pcall(updateHud, false)
        writeStatus(false)
        return
    end

    if pawn ~= S.pawn or pc ~= S.pc then
        local wasActive = S.active
        if wasActive then
            restorePawnRotationFlags()
            restoreMeshes()
        end
        S.pc = pc
        S.pawn = pawn
        S.smoothRelZ = nil
        S.lastPawnClass = className(pawn)
        local curVT = call(pc, "GetViewTarget")
        if valid(curVT) then S.lastVTClass = className(curVT) end
        local mgr = field(pc, "PlayerCameraManager")
        if valid(mgr) then
            local fov = call(mgr, "GetFOVAngle")
            if type(fov) == "number" then S.lastCamFOV = fov end
        end
        if wasActive then
            applyHideMode(pawn)
            applyPawnFollowCamera(pawn, S.fpYaw, true)
        end
    end

    if not S.welcomeToastSent then
        S.welcomeToastSent = true
        pcall(showToast, string.format("SPFP v%s loaded (%s: FP, %s: Settings)", VERSION, S.cfg.key or DEFAULTS.key, S.cfg.menu_key or DEFAULTS.menu_key))
    end

    if isMenuKeyPressed(pc) then
        setMenuOpen(not S.menuOpen)
    end

    if S.menuOpen then
        ensureMenu()
        pollMenuButtons()
        if S.active then
            updateFirstPerson(world, pc, pawn, true, dt)
        end
        S.prevKeyDown = false
        pcall(updateHud, false)
        writeStatus(false)
        return
    end

    local blocked = isGameplayBlocked(pc)
    S.lastBlocked = blocked or "none"
    if blocked then
        S.prevKeyDown = false
        if S.active then
            deactivate(blocked, false, false)
        else
            S.stage = "ready_blocked:" .. blocked
        end
        pcall(updateHud, false)
        writeStatus(false)
        return
    end

    S.stage = S.active and "first_person" or "ready"
    S.lastActiveStage = S.stage

    if isHotkeyPressed(pc) then
        S.toggles = S.toggles + 1
        S.enabled = not S.enabled
        if S.enabled then
            local ok, err = activate(world, pc, pawn)
            if not ok then
                S.enabled = false
                S.lastError = err
                S.stage = "activate_failed"
                pcall(showToast, "SPFP Error: " .. tostring(err))
                pcall(updateHud, true)
                writeStatus(true)
            else
                S.lastError = nil
                pcall(showToast, "First Person: ON")
            end
        else
            deactivate(nil, true, false)
            pcall(showToast, "First Person: OFF")
        end
        return
    end

    if S.enabled then
        if not S.active then
            if S.cfg.auto_resume then
                local ok, err = activate(world, pc, pawn)
                if not ok then
                    S.lastError = err
                end
            else
                S.enabled = false
            end
        else
            updateFirstPerson(world, pc, pawn, false, dt)
        end
    end

    pcall(updateHud, false)
    writeStatus(false)
end

local function computeDtFromTimeStamp(ts)
    local dt = 0.016
    if type(ts) == "number" then
        if type(S.lastTimeStamp) == "number" then
            local diff = ts - S.lastTimeStamp
            if diff > 0 and diff < 0.5 then
                dt = diff
            end
        end
        S.lastTimeStamp = ts
    end
    return dt
end

function M.Shutdown()
    S.shutdown = true
    S.enabled = false
    if S.menuOpen then pcall(setMenuOpen, false) end
    pcall(destroyMenu)
    pcall(destroyHudBadge)
    pcall(deactivate, "shutdown", true, true)
    writeStatus(true)
end

local function safeTick(ts)
    if S.failed or S.shutdown then return end
    local ok, err = pcall(M.Tick, computeDtFromTimeStamp(ts))
    if not ok then
        S.failed = true
        S.lastError = tostring(err)
        S.stage = "error"
        pcall(updateHud, true)
        pcall(writeStatus, true)
    end
end

function M.Install(TargetClass, hookSource)
    if S.installed or type(TargetClass) ~= "table" then return end
    S.installed = true
    S.hookSource = hookSource or "g_LuaCoreTicker"
    S.stage = "installed"
    pcall(writeStatus, true)

    if type(TargetClass.OnLuaFastCoreTick) == "function" or type(TargetClass.OnLuaCoreTick) == "function" then
        local origInit = TargetClass.OnInit
        TargetClass.OnInit = function(self, ...)
            S.initCalled = S.initCalled + 1
            S.shutdown = false
            pcall(writeStatus, true)
            if origInit then
                return origInit(self, ...)
            end
        end

        local origFast = TargetClass.OnLuaFastCoreTick
        TargetClass.OnLuaFastCoreTick = function(self, ts, ...)
            local r
            if origFast then
                r = origFast(self, ts, ...)
            end
            S.fastTicks = S.fastTicks + 1
            S.lastFastElapsed = S.elapsed
            safeTick(ts)
            return r
        end

        local origCore = TargetClass.OnLuaCoreTick
        TargetClass.OnLuaCoreTick = function(self, ts, ...)
            local r
            if origCore then
                r = origCore(self, ts, ...)
            end
            S.coreTicks = S.coreTicks + 1
            if (S.elapsed - S.lastFastElapsed) > 0.25 or S.fastTicks == 0 then
                safeTick(ts)
            end
            return r
        end

        local origDeInit = TargetClass.OnDeInit
        TargetClass.OnDeInit = function(self, ...)
            pcall(M.Shutdown)
            if origDeInit then
                return origDeInit(self, ...)
            end
        end
        return
    end

    local origTick = TargetClass.OnCoreTick
    TargetClass.OnCoreTick = function(self, dt, ...)
        local r
        if origTick then r = origTick(self, dt, ...) end
        S.coreTicks = S.coreTicks + 1
        safeTick(nil)
        return r
    end

    local origUnInit = TargetClass.OnUnInitialize
    TargetClass.OnUnInitialize = function(self, ...)
        pcall(M.Shutdown)
        if origUnInit then return origUnInit(self, ...) end
    end
end

return M
