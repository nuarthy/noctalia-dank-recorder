--!nonstrict
-- Dank Recorder - the recording editor ([[panel]] "editor").
--
-- The service opens this panel when a recording stops. It is a persistent panel, so it
-- keeps its place while the user opens another panel, and it holds the interactive
-- controls (the file-name field, the trim, speed and crop sliders) because a panel takes
-- keyboard focus.
--
-- The shell's UI vocabulary has no video node at plugin API 36, so the preview is a frame
-- sequence rendered by ffmpeg into the plugin's cache directory: a scrub, a play control
-- that steps it in real time, and the exact crop in every frame. The export uses the same
-- crop maths, so what the preview shows is what Save writes.
--
-- One recording is open at a time. `edit` holds the unsaved trim, speed, mute and crop;
-- the source file is never touched until Save replaces it (through a temporary file and a
-- rename) or Copy writes a second file. Undo and redo step through `history`.
--
-- Panels get their size from the manifest. Everything below the header is built from the
-- shared ui.* controls and renders again on every state change.

local SPEEDS = { 0.5, 1, 1.5, 2, 3 }
-- Aspect choices for the crop tool. "off" keeps the whole frame; every other id is the
-- ratio of the crop box inside the source.
local ASPECTS = {
    { id = "off", label = "editor.crop-off" },
    { id = "16:9", label = "16:9", ratio = 16 / 9 },
    { id = "9:16", label = "9:16", ratio = 9 / 16 },
    { id = "1:1", label = "1:1", ratio = 1 },
    { id = "4:3", label = "4:3", ratio = 4 / 3 },
    { id = "21:9", label = "21:9", ratio = 21 / 9 },
}
-- The shortest clip the trim points produce. Below this the encoder has nothing to do.
local MIN_CLIP = 0.3
-- How long "Delete?", "Replace?" and the close confirmation stay armed.
local CONFIRM_MS = 4000
-- Frames written per preview render. 480 keeps a long recording within a few megabytes
-- and a one-minute one at the 8 fps ceiling the frame tick can show.
local PREVIEW_FRAMES = 480
local PREVIEW_MAX_FPS = 8
local PREVIEW_MIN_FPS = 0.1

-- ── Small helpers ──────────────────────────────────────────────────────────

local function log(message)
    noctalia.log(`dank-recorder editor: {message}`)
end

local function tr(key)
    return noctalia.tr(key)
end

local function confBool(key, fallback)
    local value = noctalia.getConfig(key)
    if type(value) == "boolean" then
        return value
    end
    return fallback
end

local function notify(key, detail)
    if confBool("notify", true) then
        noctalia.notify(tr(key), detail)
    end
end

local function notifyError(key, detail)
    if confBool("notify", true) then
        noctalia.notifyError(tr(key), detail)
    end
end

local function clamp(value, low, high)
    if value < low then
        return low
    end
    if value > high then
        return high
    end
    return value
end

-- Single-quote a value for /bin/sh.
local function shq(value)
    return "'" .. tostring(value):gsub("'", [['\'']]) .. "'"
end

local function joinArgs(argv)
    local parts = {}
    for _, value in ipairs(argv) do
        parts[#parts + 1] = shq(value)
    end
    return table.concat(parts, " ")
end

local function formatTime(seconds)
    local total = math.max(0, tonumber(seconds) or 0)
    local hours = math.floor(total / 3600)
    local minutes = math.floor((total % 3600) / 60)
    local rest = total % 60
    if hours > 0 then
        return string.format("%d:%02d:%04.1f", hours, minutes, rest)
    end
    return string.format("%d:%04.1f", minutes, rest)
end

local function formatSpeed(speed)
    if speed == math.floor(speed) then
        return string.format("%d×", speed)
    end
    return string.format("%.1f×", speed)
end

local function evenFloor(value)
    local number = math.floor(value / 2) * 2
    return if number < 2 then 2 else number
end

local function dataDir()
    local dir = noctalia.pluginDataDir()
    if dir == nil or dir == "" then
        dir = noctalia.expandPath("~/.cache/noctalia/dank-recorder")
    end
    return dir
end

local function editorDir()
    return dataDir() .. "/editor"
end

local function outputDirectory()
    local configured = noctalia.getConfig("output_dir")
    if type(configured) ~= "string" then
        configured = ""
    end
    configured = noctalia.string.trim(configured)
    if configured ~= "" then
        return noctalia.expandPath(configured)
    end
    local videos = noctalia.getenv("XDG_VIDEOS_DIR")
    if videos ~= nil and videos ~= "" then
        return videos .. "/Screencasts"
    end
    return noctalia.expandPath("~/Videos/Screencasts")
end

local function isAlive(targetPid)
    if targetPid == nil or targetPid <= 0 then
        return false
    end
    local stat = noctalia.readFile(`/proc/{targetPid}/stat`)
    if stat == nil then
        return false
    end
    local close = stat:find(")", 1, true)
    if close == nil then
        return false
    end
    local stateChar = stat:sub(close + 2, close + 2)
    return stateChar ~= "Z" and stateChar ~= "X"
end

local function signal(targetPid, name)
    if targetPid ~= nil and targetPid > 0 then
        noctalia.runAsync({ "kill", "-" .. name, tostring(targetPid) })
    end
end

-- The last few lines of a process log, for a failure message.
local function logTail(path)
    local contents = noctalia.readFile(path)
    if contents == nil or contents == "" then
        return ""
    end
    if #contents > 2000 then
        contents = contents:sub(-2000)
    end
    local lines = {}
    for line in contents:gmatch("[^\n]+") do
        local trimmed = noctalia.string.trim(line)
        if trimmed ~= "" then
            lines[#lines + 1] = trimmed
        end
    end
    local tail = {}
    for index = math.max(1, #lines - 2), #lines do
        tail[#tail + 1] = lines[index]
    end
    return table.concat(tail, " · ")
end

-- A base name that cannot leave the recordings folder or hide the file. The field keeps
-- whatever the user typed; only the path this returns is sanitized.
local function sanitizeName(text)
    local name = tostring(text or "")
    name = name:gsub("%z", "")
    name = name:gsub("[/\\]", "-")
    name = name:gsub("[\1-\31]", "")
    name = name:gsub("^%s+", ""):gsub("%s+$", "")
    name = name:gsub("%.$", "")
    if #name > 120 then
        name = name:sub(1, 120)
    end
    if name == "" or name == "." or name == ".." then
        return nil
    end
    return name
end

local KNOWN_EXTENSIONS = { mp4 = true, mkv = true, mov = true, webm = true }
-- Containers this editor can write: H.264 with AAC is valid in all three. A typed .webm
-- is named as an error instead of producing a file ffmpeg refuses to mux.
local TARGET_EXTENSIONS = { mp4 = true, mkv = true, mov = true }

-- Split a typed name into the name and the container extension. A dot only counts as an
-- extension when it names a container the recorder or ffmpeg can mux, so "clip 2.0"
-- stays a name.
local function splitName(text)
    local name = noctalia.string.trim(tostring(text or ""))
    local stem, extension = name:match("^(.*)%.([%w]+)$")
    if stem ~= nil and stem ~= "" and extension ~= nil then
        local lower = extension:lower()
        if KNOWN_EXTENSIONS[lower] then
            return noctalia.string.trim(stem), lower
        end
    end
    return name, nil
end

local function sourceParts(path)
    local base = tostring(path):match("^.*/([^/]+)$") or tostring(path)
    local stem, extension = base:match("^(.*)%.([%w]+)$")
    if stem ~= nil and stem ~= "" and extension ~= nil and #extension <= 5 then
        return stem, extension:lower()
    end
    return base, "mp4"
end

-- ── Editor state ───────────────────────────────────────────────────────────

-- The open recording. `duration` and the dimensions come from ffprobe.
local source = {
    path = "",
    name = "",
    ext = "mp4",
    duration = 0,
    width = 0,
    height = 0,
    audio = false,
}

-- The identity edit every load starts from.
local function identityEdit(duration)
    return {
        start = 0,
        finish = duration,
        speed = 1,
        muted = false,
        aspect = "off",
        zoom = 100,
        offsetX = 0,
        offsetY = 0,
    }
end

local edit = identityEdit(0)
local name = ""
local nameKey = "name-0"
local session = 0

local loaded = false
local loading = false
local loadError = ""
local loadHint = ""
local loadSerial = 0
local message = ""
local messageError = false

local playhead = 0
local playing = false
local lastFrameIndex = -1
local lastTenths = -1
local lastPlaybackRender = 0
local openPanel = false

local preview = {
    dir = "",
    fps = 0,
    count = 0,
    ready = false,
    extracting = false,
    serial = 0,
    error = "",
}

local history = {}
local historyIndex = 1

-- "speed" or "crop"; nil closes the contextual row under the timeline.
local tool = nil
-- Which point the timeline bar moves: the playhead, the trim start, or the trim end.
local timelineMode = "playhead"
-- The value the timeline slider was last rendered with. The host also fires onChange
-- when a render pushes a value into the slider, so the handler ignores its own sync.
local timelineValue = 0

-- Deadlines for the two-step buttons. Anything left over is cleared by update().
local pending = { save = 0, delete = 0, close = 0 }
-- A crop slider can fire onDragEnd for every keyboard step. The preview waits for a
-- quiet moment instead of rendering a frame sequence per step.
local pendingCropAt = 0

local export = {
    running = false,
    canceled = false,
    signaled = false,
    pid = 0,
    startedAt = 0,
    elapsed = -1,
    mode = "save",
    target = "",
    temp = "",
    pidFile = "",
    statusFile = "",
    logFile = "",
    scriptFile = "",
}

-- ── Edit maths ─────────────────────────────────────────────────────────────

local function editedDuration()
    local length = (edit.finish - edit.start) / edit.speed
    return math.max(0, length)
end

local function playheadFrame()
    if not preview.ready or preview.count == 0 then
        return 1
    end
    local sourceTime = clamp(edit.start + playhead * edit.speed, 0, source.duration)
    local index = math.floor(sourceTime * preview.fps) + 1
    return clamp(index, 1, preview.count)
end

local function previewFramePath()
    if not preview.ready or preview.count == 0 then
        return nil
    end
    return string.format("%s/frame-%05d.jpg", preview.dir, playheadFrame())
end

-- The box the crop keeps, in source pixels. Aspect chooses the largest box of that shape
-- that fits, zoom shrinks it around that maximum, and the offsets slide it through the
-- slack. Both sides are even so libx264's yuv420p output is valid.
local function cropRect()
    if edit.aspect == "off" or source.width <= 0 or source.height <= 0 then
        return nil
    end
    local ratio = nil
    for _, aspect in ipairs(ASPECTS) do
        if aspect.id == edit.aspect then
            ratio = aspect.ratio
        end
    end
    if ratio == nil then
        return nil
    end
    local sourceRatio = source.width / source.height
    local maxWidth, maxHeight
    if ratio >= sourceRatio then
        maxWidth = source.width
        maxHeight = source.width / ratio
    else
        maxHeight = source.height
        maxWidth = source.height * ratio
    end
    local zoom = clamp(edit.zoom, 30, 100) / 100
    local width = evenFloor(maxWidth * zoom)
    local height = evenFloor(width / ratio)
    if height > maxHeight then
        height = evenFloor(maxHeight)
        width = evenFloor(height * ratio)
    end
    local slackX = math.max(0, source.width - width)
    local slackY = math.max(0, source.height - height)
    local x = math.floor(slackX * (clamp(edit.offsetX, -100, 100) + 100) / 200 / 2) * 2
    local y = math.floor(slackY * (clamp(edit.offsetY, -100, 100) + 100) / 200 / 2) * 2
    return {
        width = width,
        height = height,
        x = clamp(x, 0, slackX),
        y = clamp(y, 0, slackY),
    }
end

local function cropFilter()
    local rect = cropRect()
    if rect == nil then
        return nil
    end
    return `crop={rect.width}:{rect.height}:{rect.x}:{rect.y}`
end

local function hasEdits()
    local trimmed = edit.start > 0.05 or (source.duration - edit.finish) > 0.05
    return trimmed
        or math.abs(edit.speed - 1) > 0.001
        or edit.muted == true
        or edit.aspect ~= "off"
end

local function snapshot()
    return {
        start = edit.start,
        finish = edit.finish,
        speed = edit.speed,
        muted = edit.muted,
        aspect = edit.aspect,
        zoom = edit.zoom,
        offsetX = edit.offsetX,
        offsetY = edit.offsetY,
    }
end

local function sameSnapshot(a, b)
    if a == nil or b == nil then
        return false
    end
    return math.abs(a.start - b.start) < 0.01
        and math.abs(a.finish - b.finish) < 0.01
        and math.abs(a.speed - b.speed) < 0.001
        and a.muted == b.muted
        and a.aspect == b.aspect
        and math.abs(a.zoom - b.zoom) < 0.01
        and math.abs(a.offsetX - b.offsetX) < 0.01
        and math.abs(a.offsetY - b.offsetY) < 0.01
end

local function sameCrop(a, b)
    if a == nil or b == nil then
        return false
    end
    return a.aspect == b.aspect
        and math.abs(a.zoom - b.zoom) < 0.01
        and math.abs(a.offsetX - b.offsetX) < 0.01
        and math.abs(a.offsetY - b.offsetY) < 0.01
end

local function pausePlayback()
    if playing then
        playing = false
        panel.setNeedsFrameTick(false)
    end
end

local function clampPlayhead()
    playhead = clamp(playhead, 0, editedDuration())
end

-- Declared before the helpers that use them, which in turn are called from buttons.
local render
local extractPreview
local commitEdit

local function applySnapshot(next)
    local before = snapshot()
    edit = {
        start = next.start,
        finish = next.finish,
        speed = next.speed,
        muted = next.muted,
        aspect = next.aspect,
        zoom = next.zoom,
        offsetX = next.offsetX,
        offsetY = next.offsetY,
    }
    clampPlayhead()
    if not sameCrop(before, edit) then
        extractPreview()
    else
        render()
    end
end

function commitEdit()
    local current = snapshot()
    if sameSnapshot(current, history[historyIndex]) then
        return
    end
    while #history > historyIndex do
        table.remove(history)
    end
    history[#history + 1] = current
    historyIndex = #history
    render()
end

local function resetHistory()
    history = { snapshot() }
    historyIndex = 1
end

-- ── Preview frames ─────────────────────────────────────────────────────────

-- Delete every preview directory except the one being shown. A failed run cleans after
-- itself, so only completed frame sets are removed here.
local function cleanPreviewDirs(keep)
    local files = noctalia.listDir(editorDir())
    if files == nil then
        return
    end
    for _, entry in ipairs(files) do
        local path = editorDir() .. "/" .. entry
        if entry:find("^preview%-") and path ~= keep then
            noctalia.runAsync({ "rm", "-rf", path })
        end
    end
end

function extractPreview()
    if source.path == "" or source.duration <= 0 then
        return
    end
    pendingCropAt = 0
    pausePlayback()
    preview.serial += 1
    local serial = preview.serial
    local rate = clamp(PREVIEW_FRAMES / source.duration, PREVIEW_MIN_FPS, PREVIEW_MAX_FPS)
    local frames = math.floor(source.duration * rate) + 2
    local dir = `{editorDir()}/preview-{math.floor(noctalia.nowMs())}-{serial}`
    preview.extracting = true
    preview.ready = false
    preview.count = 0
    preview.fps = rate
    preview.dir = dir
    preview.error = ""

    local ok, err = noctalia.mkdirAll(dir)
    if not ok then
        preview.extracting = false
        preview.error = tostring(err or tr("editor.preview-failed"))
        render()
        return
    end

    local filters = { string.format("fps=%.4f", rate) }
    local crop = cropFilter()
    if crop ~= nil then
        filters[#filters + 1] = crop
    end
    -- Fit the preview box without letterboxing bars of its own: 960 × 540 is the panel's
    -- preview area, and a portrait crop still fits inside it.
    filters[#filters + 1] = "scale=960:540:force_original_aspect_ratio=decrease"
    local args = {
        "ffmpeg",
        "-y",
        "-nostdin",
        "-v",
        "error",
        "-i",
        source.path,
        "-an",
        "-sn",
        "-vf",
        table.concat(filters, ","),
        "-frames:v",
        tostring(frames),
        "-q:v",
        "4",
        dir .. "/frame-%05d.jpg",
    }
    log(`preview: {table.concat(filters, ",")} at {string.format("%.2f", rate)} fps`)
    render()
    noctalia.runAsync(args, function(result)
        if serial ~= preview.serial then
            return
        end
        preview.extracting = false
        if result.exitCode ~= 0 or result.timedOut then
            preview.error = if result.timedOut then tr("editor.preview-timeout") else tr("editor.preview-failed")
            log(`preview failed: {noctalia.string.trim(result.stderr or "")}`)
            render()
            return
        end
        local files = noctalia.listDir(dir)
        local count = 0
        if files ~= nil then
            for _, entry in ipairs(files) do
                if entry:match("^frame%-%d+%.jpg$") then
                    count += 1
                end
            end
        end
        if count == 0 then
            preview.error = tr("editor.preview-failed")
            render()
            return
        end
        preview.count = count
        preview.ready = true
        preview.error = ""
        cleanPreviewDirs(dir)
        log(`preview ready: {count} frames`)
        render()
    end, 60000)
end

-- ── Loading ────────────────────────────────────────────────────────────────

local function clearConfirmations()
    pending.save = 0
    pending.delete = 0
    pending.close = 0
end

local function loadFile(path, options)
    options = options or {}
    if type(path) ~= "string" or path == "" then
        render()
        return
    end
    if export.running then
        message = tr("editor.busy-export")
        messageError = false
        render()
        return
    end
    loadSerial += 1
    local serial = loadSerial
    session += 1
    source.path = path
    loaded = false
    loading = true
    loadError = ""
    loadHint = ""
    message = options.message or ""
    messageError = false
    playing = false
    pendingCropAt = 0
    panel.setNeedsFrameTick(false)
    playhead = 0
    preview.serial += 1
    preview.ready = false
    preview.extracting = false
    preview.count = 0
    preview.dir = ""
    preview.error = ""
    clearConfirmations()
    tool = nil
    timelineMode = "playhead"
    render()

    if not noctalia.commandExists("ffmpeg") or not noctalia.commandExists("ffprobe") then
        loading = false
        loadError = tr("editor.no-ffmpeg")
        loadHint = tr("editor.no-ffmpeg-hint")
        log("ffmpeg or ffprobe is missing")
        render()
        return
    end

    local args = {
        "ffprobe",
        "-v",
        "error",
        "-show_entries",
        "format=duration:stream=codec_type,duration,width,height",
        "-of",
        "json",
        path,
    }
    noctalia.runAsync(args, function(result)
        if serial ~= loadSerial then
            return
        end
        loading = false
        if result.exitCode ~= 0 then
            loadError = tr("editor.load-failed")
            loadHint = tr("editor.load-failed-hint")
            log(`ffprobe failed: {noctalia.string.trim(result.stderr or "")}`)
            render()
            return
        end
        local data = noctalia.json.decode(result.stdout or "")
        if type(data) ~= "table" then
            loadError = tr("editor.load-failed")
            loadHint = tr("editor.load-failed-hint")
            render()
            return
        end
        local duration = tonumber(data.format and data.format.duration)
        local width = 0
        local height = 0
        local audio = false
        for _, stream in ipairs(data.streams or {}) do
            if stream.codec_type == "audio" then
                audio = true
            elseif stream.codec_type == "video" and width == 0 then
                width = tonumber(stream.width) or 0
                height = tonumber(stream.height) or 0
            end
            if duration == nil then
                duration = tonumber(stream.duration)
            end
        end
        if duration == nil or duration <= 0 or width <= 0 or height <= 0 then
            loadError = tr("editor.no-video")
            loadHint = tr("editor.load-failed-hint")
            render()
            return
        end
        source.name, source.ext = sourceParts(path)
        source.duration = duration
        source.width = width
        source.height = height
        source.audio = audio
        edit = identityEdit(duration)
        name = source.name
        nameKey = `name-{session}`
        resetHistory()
        loaded = true
        clampPlayhead()
        log(`opened {path}: {string.format("%.2f", duration)} s, {width}x{height}, audio {tostring(audio)}`)
        if noctalia.fileExists(editorDir()) then
            noctalia.runAsync({ "rm", "-rf", editorDir() })
        end
        noctalia.mkdirAll(editorDir())
        extractPreview()
        render()
    end, 15000)
end

local function resetEditor()
    loaded = false
    loading = false
    loadError = ""
    loadHint = ""
    pendingCropAt = 0
    source = { path = "", name = "", ext = "mp4", duration = 0, width = 0, height = 0, audio = false }
    edit = identityEdit(0)
    name = ""
    preview = {
        dir = "",
        fps = 0,
        count = 0,
        ready = false,
        extracting = false,
        serial = preview.serial + 1,
        error = "",
    }
    history = {}
    historyIndex = 1
    playhead = 0
    timelineMode = "playhead"
end

-- ── Export ─────────────────────────────────────────────────────────────────

local function effectiveTarget()
    local stem, typedExtension = splitName(name)
    local safe = sanitizeName(stem)
    if safe == nil then
        return nil
    end
    if typedExtension ~= nil and not TARGET_EXTENSIONS[typedExtension] then
        return nil
    end
    local extension = if typedExtension ~= nil then typedExtension else source.ext
    return outputDirectory() .. "/" .. safe .. "." .. extension, safe, extension
end

local function unsupportedExtension()
    local _, typedExtension = splitName(name)
    return typedExtension ~= nil and not TARGET_EXTENSIONS[typedExtension]
end

local function buildExportArgs(target)
    local speed = edit.speed
    local args = {
        "ffmpeg",
        "-y",
        "-nostdin",
        "-v",
        "error",
        "-ss",
        string.format("%.3f", edit.start),
        "-t",
        string.format("%.3f", edit.finish - edit.start),
        "-i",
        source.path,
        "-map",
        "0:v:0",
    }
    if source.audio and not edit.muted then
        args[#args + 1] = "-map"
        args[#args + 1] = "0:a:0"
    end
    args[#args + 1] = "-sn"
    args[#args + 1] = "-dn"

    local filters = {}
    local crop = cropFilter()
    if crop ~= nil then
        filters[#filters + 1] = crop
    end
    if math.abs(speed - 1) > 0.001 then
        filters[#filters + 1] = `setpts=(PTS-STARTPTS)/{string.format("%.4f", speed)}`
    end
    if #filters > 0 then
        args[#args + 1] = "-vf"
        args[#args + 1] = table.concat(filters, ",")
    end

    if source.audio and not edit.muted then
        args[#args + 1] = "-c:a"
        args[#args + 1] = "aac"
        args[#args + 1] = "-b:a"
        args[#args + 1] = "192k"
        if math.abs(speed - 1) > 0.001 then
            args[#args + 1] = "-af"
            args[#args + 1] = `atempo={string.format("%.4f", speed)}`
        end
    else
        args[#args + 1] = "-an"
    end

    args[#args + 1] = "-c:v"
    args[#args + 1] = "libx264"
    args[#args + 1] = "-preset"
    args[#args + 1] = "veryfast"
    args[#args + 1] = "-crf"
    args[#args + 1] = "20"
    args[#args + 1] = "-pix_fmt"
    args[#args + 1] = "yuv420p"
    if target:sub(-4) == ".mp4" then
        args[#args + 1] = "-movflags"
        args[#args + 1] = "+faststart"
    end
    args[#args + 1] = target
    return args
end

local function cleanupExportFiles()
    if export.pidFile ~= "" then
        noctalia.removeFile(export.pidFile)
    end
    if export.statusFile ~= "" then
        noctalia.removeFile(export.statusFile)
    end
end

local function failExport(detail)
    export.running = false
    export.pid = 0
    export.canceled = false
    export.signaled = false
    cleanupExportFiles()
    if export.temp ~= "" then
        noctalia.removeFile(export.temp)
    end
    message = tr("editor.export-failed")
    if detail ~= nil and detail ~= "" then
        message = message .. ": " .. detail
    end
    messageError = true
    log(`export failed: {detail}`)
    notifyError("editor.export-failed", detail)
    render()
end

local function startExport(target, mode)
    local directory = target:match("^(.*)/[^/]*$") or outputDirectory()
    local ok, err = noctalia.mkdirAll(directory)
    if not ok then
        message = tr("editor.mkdir-failed")
        messageError = true
        log(`cannot create {directory}: {err}`)
        render()
        return
    end
    local extension = target:match("%.([%w]+)$") or source.ext
    local temp = `{directory}/.{math.floor(noctalia.nowMs())}-{sanitizeName(source.name) or "clip"}.part.{extension}`
    local statusFile = editorDir() .. "/export.status"
    local pidFile = editorDir() .. "/export.pid"
    local logFile = editorDir() .. "/export.log"
    local scriptFile = editorDir() .. "/export.sh"
    noctalia.mkdirAll(editorDir())

    -- A copy keeps the source bytes, so it is only safe when the target names the same
    -- container; anything else goes through ffmpeg, even with no other edit.
    local sameContainer = target:lower():sub(-#source.ext - 1) == "." .. source.ext:lower()
    local copyOnly = mode == "copy" or (not hasEdits() and sameContainer)
    local command
    if copyOnly then
        command = table.concat({ "cp", "--", shq(source.path), shq(temp) }, " ")
    else
        command = joinArgs(buildExportArgs(temp))
    end

    -- The wrapper owns the finish: it moves the finished file into place, removes a
    -- partial one, and records its exit code. That way a closed panel or a reloaded
    -- plugin still produces the file, and Save only replaces the recording after a
    -- successful encode.
    local script = table.concat({
        "#!/bin/sh",
        "child=",
        `trap '[ -n "$child" ] && kill -TERM "$child" 2>/dev/null' TERM INT`,
        command .. " &",
        "child=$!",
        'wait "$child"',
        "code=$?",
        `if [ "$code" -eq 0 ]; then mv -f {shq(temp)} {shq(target)}; code=$?; fi`,
        `if [ "$code" -ne 0 ]; then rm -f {shq(temp)}; fi`,
        `printf '%s' "$code" > {shq(statusFile)}`,
        "",
    }, "\n")
    local written = noctalia.writeFile(scriptFile, script)
    if not written then
        failExport(tr("editor.export-failed"))
        return
    end
    noctalia.removeFile(statusFile)
    noctalia.removeFile(pidFile)

    export.running = true
    export.canceled = false
    export.signaled = false
    export.pid = 0
    export.startedAt = noctalia.nowMs()
    export.elapsed = -1
    export.mode = mode
    export.target = target
    export.temp = temp
    export.pidFile = pidFile
    export.statusFile = statusFile
    export.logFile = logFile
    export.scriptFile = scriptFile
    message = ""
    messageError = false
    clearConfirmations()

    local launch = `echo $$ > {shq(pidFile)}; exec /bin/sh {shq(scriptFile)} >> {shq(logFile)} 2>&1`
    log(`export ({mode}): {command}`)
    if not noctalia.runAsync(launch) then
        failExport(tr("editor.export-failed"))
        return
    end
    render()
end

local function finishExport()
    local mode = export.mode
    local target = export.target
    export.running = false
    export.pid = 0
    export.canceled = false
    export.signaled = false
    cleanupExportFiles()
    local exists = noctalia.fileExists(target)
    if not exists then
        failExport(tr("editor.export-missing"))
        return
    end
    if mode == "copy" then
        message = tr("editor.copied") .. " " .. target
        messageError = false
        log(`copied to {target}`)
        notify("editor.copied", target)
        render()
        return
    end
    if target == source.path then
        -- The edit is now the recording itself: reload so the trim, speed, crop and the
        -- preview describe the saved file rather than the file it replaced.
        log(`saved in place: {target}`)
        notify("editor.saved", target)
        loadFile(target, { message = tr("editor.saved") .. " " .. target })
        return
    end
    message = tr("editor.saved") .. " " .. target
    messageError = false
    log(`saved to {target}`)
    notify("editor.saved", target)
    render()
end

local function pollExport()
    if not export.running then
        return
    end
    if export.pid <= 0 then
        export.pid = tonumber(noctalia.string.trim(noctalia.readFile(export.pidFile) or "")) or 0
    end
    if export.canceled and export.pid > 0 and not export.signaled then
        export.signaled = true
        signal(export.pid, "TERM")
    end

    -- The status file is written by the wrapper just before it exits, so it is also the
    -- answer when a recycled pid makes isAlive() lie.
    local code = noctalia.string.trim(noctalia.readFile(export.statusFile) or "")
    if code == "" then
        if export.pid <= 0 then
            if noctalia.nowMs() - export.startedAt > 5000 then
                failExport(tr("editor.export-exited"))
            end
            return
        end
        if isAlive(export.pid) then
            local seconds = math.floor((noctalia.nowMs() - export.startedAt) / 1000)
            if seconds ~= export.elapsed then
                export.elapsed = seconds
                render()
            end
            return
        end
        failExport(tr("editor.export-exited"))
        return
    end

    if export.canceled and code ~= "0" then
        export.running = false
        export.pid = 0
        export.canceled = false
        export.signaled = false
        cleanupExportFiles()
        noctalia.removeFile(export.temp)
        message = tr("editor.export-cancelled")
        messageError = false
        log("export cancelled")
        render()
        return
    end
    if code ~= "0" then
        failExport(logTail(export.logFile))
        return
    end
    finishExport()
end

-- ── Actions ────────────────────────────────────────────────────────────────

local function cropChanged()
    -- A slider fires onDragEnd on a click that moved nothing too; only commit and
    -- re-render the frame sequence when the crop really changed. The render itself is
    -- debounced so arrow-key steps do not launch one ffmpeg each.
    if sameSnapshot(snapshot(), history[historyIndex]) then
        render()
        return
    end
    commitEdit()
    pendingCropAt = noctalia.nowMs() + 600
end

function onOpen(_context)
    openPanel = true
    noctalia.state.set("editor-open", true)
    panel.setWantsSecondTicks(true)
    local requested = noctalia.state.get("editor-file")
    local lastFile = nil
    local status = noctalia.state.get("status")
    if type(status) == "table" then
        lastFile = status.lastFile
    end
    if type(requested) == "string" and requested ~= ""
        and requested ~= source.path and noctalia.fileExists(requested) then
        loadFile(requested)
        return
    end
    if loaded and source.path ~= "" and noctalia.fileExists(source.path) then
        render()
        return
    end
    if type(requested) == "string" and requested ~= "" and not noctalia.fileExists(requested) then
        resetEditor()
        loadError = tr("editor.load-failed")
        loadHint = tr("editor.load-failed-hint")
        render()
        return
    end
    if type(lastFile) == "string" and lastFile ~= "" and noctalia.fileExists(lastFile) then
        loadFile(lastFile)
        return
    end
    resetEditor()
    render()
end

function onClose()
    openPanel = false
    noctalia.state.set("editor-open", false)
    playing = false
    panel.setNeedsFrameTick(false)
    clearConfirmations()
end

function onConfigChanged()
    render()
end

function onExit()
    playing = false
    -- A running export finalizes itself in its wrapper script, so leave its files alone.
    if not export.running then
        noctalia.runAsync({ "rm", "-rf", editorDir() })
    end
end

noctalia.state.watch("editor-file", function(path)
    if not openPanel then
        return
    end
    if type(path) == "string" and path ~= "" and path ~= source.path then
        loadFile(path)
    end
end)

-- ── Playback and edit handlers ─────────────────────────────────────────────

function onPlayPause()
    if not preview.ready or not loaded or editedDuration() <= 0 then
        return
    end
    if pendingCropAt > 0 then
        -- A recent crop change has not reached the frame sequence yet. Play after it
        -- does, so the preview never plays the previous crop.
        extractPreview()
        return
    end
    if playing then
        pausePlayback()
        render()
        return
    end
    if playhead >= editedDuration() - 0.001 then
        playhead = 0
    end
    -- Playback always drives the playhead, even if a trim point was selected.
    timelineMode = "playhead"
    playing = true
    lastFrameIndex = -1
    lastTenths = -1
    panel.setNeedsFrameTick(true)
    render()
end

-- The timeline bar moves one selected point. Selecting Start or End also moves the
-- preview to that edge, so the frame under the point is visible while trimming.
function onTimelineMode(mode)
    if mode ~= "playhead" and mode ~= "start" and mode ~= "end" then
        return
    end
    pausePlayback()
    timelineMode = mode
    if mode == "start" then
        playhead = 0
    elseif mode == "end" then
        playhead = editedDuration()
    end
    render()
end

function onModePlayhead()
    onTimelineMode("playhead")
end

function onModeStart()
    onTimelineMode("start")
end

function onModeEnd()
    onTimelineMode("end")
end

function onTimeline(value)
    local sourceTime = clamp(tonumber(value) or 0, 0, source.duration)
    -- The host also fires onChange when render() pushes a value into the slider.
    -- Ignore that sync so playback is not paused by its own frame updates.
    if math.abs(sourceTime - timelineValue) < 0.03 then
        return
    end
    pausePlayback()
    if timelineMode == "start" then
        edit.start = clamp(sourceTime, 0, math.max(0, edit.finish - MIN_CLIP))
        -- The preview follows the point being moved, not the old playhead.
        playhead = 0
    elseif timelineMode == "end" then
        local low = math.min(edit.start + MIN_CLIP, math.max(0, source.duration - 0.05))
        edit.finish = clamp(sourceTime, low, source.duration)
        playhead = editedDuration()
    else
        local clamped = clamp(sourceTime, edit.start, edit.finish)
        playhead = clamp((clamped - edit.start) / edit.speed, 0, editedDuration())
    end
    render()
end

function onTimelineCommit()
    if timelineMode ~= "playhead" then
        commitEdit()
    end
end

function onToggleSound()
    if not source.audio then
        return
    end
    pausePlayback()
    edit.muted = not edit.muted
    commitEdit()
end

function onToggleSpeed()
    tool = if tool == "speed" then nil else "speed"
    render()
end

function onToggleCrop()
    tool = if tool == "crop" then nil else "crop"
    render()
end

function onSetSpeed(value)
    local speed = tonumber(value) or 1
    local allowed = false
    for _, option in ipairs(SPEEDS) do
        if math.abs(option - speed) < 0.001 then
            allowed = true
        end
    end
    if not allowed then
        return
    end
    pausePlayback()
    -- Keep the preview on the same source moment: the playhead is output time, so a
    -- speed change would otherwise jump it to another part of the recording.
    local sourceTime = edit.start + playhead * edit.speed
    edit.speed = speed
    playhead = clamp((sourceTime - edit.start) / edit.speed, 0, editedDuration())
    commitEdit()
end

function onSetAspect(id)
    if edit.aspect == id then
        return
    end
    pausePlayback()
    edit.aspect = id
    commitEdit()
    extractPreview()
end

function onCropZoom(value)
    edit.zoom = clamp(tonumber(value) or 100, 30, 100)
    render()
end

function onCropX(value)
    edit.offsetX = clamp(tonumber(value) or 0, -100, 100)
    render()
end

function onCropY(value)
    edit.offsetY = clamp(tonumber(value) or 0, -100, 100)
    render()
end

function onCropCommit()
    cropChanged()
end

function onRetryPreview()
    if loaded and not preview.extracting then
        extractPreview()
    end
end

function onRetryLoad()
    if source.path ~= "" then
        loadFile(source.path)
    end
end

function onUndo()
    if historyIndex <= 1 then
        return
    end
    pausePlayback()
    historyIndex -= 1
    applySnapshot(history[historyIndex])
end

function onRedo()
    if historyIndex >= #history then
        return
    end
    pausePlayback()
    historyIndex += 1
    applySnapshot(history[historyIndex])
end

function onNameChange(value)
    name = tostring(value or "")
    pending.save = 0
    render()
end

function onNameSubmit(value)
    name = tostring(value or name)
    render()
end

function onSave()
    if export.running or loading or not loaded then
        return
    end
    local target = effectiveTarget()
    if target == nil then
        message = if unsupportedExtension() then tr("editor.extension-unsupported") else tr("editor.name-required")
        messageError = true
        render()
        return
    end
    if pending.save > 0 then
        pending.save = 0
        startExport(target, "save")
        return
    end
    if noctalia.fileExists(target) then
        pending.save = noctalia.nowMs() + CONFIRM_MS
        render()
        return
    end
    startExport(target, "save")
end

local function uniqueCopyTarget()
    local stem = splitName(name)
    local safe = sanitizeName(stem) or sanitizeName(source.name) or "recording"
    -- A copy keeps the source bytes, so it always keeps the source container whatever
    -- extension the name field shows.
    local extension = source.ext
    for index = 1, 99 do
        local suffix = if index == 1 then " copy" else ` copy {index}`
        local candidate = outputDirectory() .. "/" .. safe .. suffix .. "." .. extension
        if not noctalia.fileExists(candidate) then
            return candidate
        end
    end
    return nil
end

function onCopy()
    if export.running or loading or not loaded then
        return
    end
    local target = uniqueCopyTarget()
    if target == nil then
        message = tr("editor.copy-failed")
        messageError = true
        render()
        return
    end
    startExport(target, "copy")
end

local function removeSource()
    local path = source.path
    local command = if noctalia.commandExists("gio")
        then { "gio", "trash", path }
        else { "rm", "-f", path }
    if not noctalia.fileExists(path) then
        message = tr("editor.delete-missing")
        messageError = true
        render()
        return
    end
    noctalia.runAsync(command, function(result)
        if result.exitCode ~= 0 then
            message = tr("editor.delete-failed")
            messageError = true
            if result.stderr ~= nil and result.stderr ~= "" then
                message = message .. ": " .. noctalia.string.trim(result.stderr)
            end
            render()
            return
        end
        log(`deleted {path}`)
        notify("editor.deleted", path)
        noctalia.state.set("editor-file", nil)
        resetEditor()
        openPanel = false
        noctalia.state.set("editor-open", false)
        panel.setNeedsFrameTick(false)
        panel.close()
    end, 15000)
end

function onDelete()
    if export.running or loading or not loaded then
        return
    end
    if pending.delete > 0 then
        pending.delete = 0
        removeSource()
        return
    end
    pending.delete = noctalia.nowMs() + CONFIRM_MS
    render()
end

local function closeEditor()
    openPanel = false
    noctalia.state.set("editor-open", false)
    playing = false
    panel.setNeedsFrameTick(false)
    panel.close()
end

function onCloseClick()
    if export.running then
        return
    end
    if hasEdits() then
        if pending.close > 0 then
            pending.close = 0
            closeEditor()
            return
        end
        pending.close = noctalia.nowMs() + CONFIRM_MS
        render()
        return
    end
    closeEditor()
end

function onCancelExport()
    if not export.running then
        return
    end
    export.canceled = true
    message = tr("editor.export-cancelling")
    messageError = false
    render()
end

-- Second ticks handle the confirmation deadlines, the crop render debounce, the export
-- poll and its elapsed label.
function update()
    local now = noctalia.nowMs()
    local expired = false
    for key, deadline in pairs(pending) do
        if deadline > 0 and now >= deadline then
            pending[key] = 0
            expired = true
        end
    end
    if pendingCropAt > 0 and now >= pendingCropAt then
        extractPreview()
    end
    if export.running then
        pollExport()
    end
    if expired then
        render()
    end
end

function onFrameTick(deltaMs)
    if not playing then
        return
    end
    local delta = tonumber(deltaMs) or 0
    if delta <= 0 or delta > 500 then
        delta = 100
    end
    playhead = playhead + delta / 1000
    local total = editedDuration()
    if playhead >= total then
        playhead = total
        playing = false
        panel.setNeedsFrameTick(false)
        render()
        return
    end
    local frame = playheadFrame()
    local tenths = math.floor(playhead * 10)
    -- At 3× a 8 fps preview would otherwise swap 24 JPEGs a second; cap the visible
    -- refresh near 12 fps. The playhead still advances every tick.
    local now = noctalia.nowMs()
    if (frame ~= lastFrameIndex or tenths ~= lastTenths) and now - lastPlaybackRender >= 80 then
        lastFrameIndex = frame
        lastTenths = tenths
        lastPlaybackRender = now
        render()
    end
end

-- ── Layout ─────────────────────────────────────────────────────────────────

local function header()
    local subtitle
    if loading then
        subtitle = tr("editor.loading")
    elseif loadError ~= "" then
        subtitle = loadError
    elseif loaded then
        subtitle = `{source.name} · {formatTime(source.duration)} · {source.width} × {source.height}`
    else
        subtitle = tr("editor.empty-hint")
    end
    return ui.row({ height = 34, gap = 9, align = "center" }, {
        ui.column({
            width = 30,
            height = 30,
            radius = 9,
            fill = "primary/0.14",
            align = "center",
            justify = "center",
        }, {
            ui.glyph({ name = "video", size = 16, color = "primary" }),
        }),
        ui.column({ gap = 1, flexGrow = 1 }, {
            ui.label({ text = tr("editor.title"), fontSize = 16, fontWeight = "bold", color = "on_surface" }),
            ui.label({
                text = subtitle,
                fontSize = 11,
                color = if loadError ~= "" then "error" else "on_surface_variant",
                maxLines = 1,
            }),
        }),
        ui.button({
            glyph = "x",
            variant = "ghost",
            controlSize = "sm",
            tooltip = tr("editor.close"),
            enabled = not export.running,
            onClick = "onCloseClick",
        }),
    })
end

-- The status line names what is happening, or where Save will write when nothing is.
local function statusText()
    if loadError ~= "" then
        return loadError, "error"
    end
    if loading then
        return tr("editor.loading"), "on_surface_variant"
    end
    if export.running then
        local text = tr("editor.exporting")
        if export.elapsed >= 0 then
            text = text .. " " .. tostring(export.elapsed) .. " s"
        end
        return text, "primary"
    end
    if pending.close > 0 then
        return tr("editor.close-confirm"), "error"
    end
    if pending.delete > 0 then
        return tr("editor.delete-confirm-hint"), "error"
    end
    if pending.save > 0 then
        local target = effectiveTarget()
        if target == source.path then
            return tr("editor.replace-confirm") .. " " .. target, "primary"
        end
        return tr("editor.overwrite-confirm") .. " " .. tostring(target), "primary"
    end
    if message ~= "" then
        return message, if messageError then "error" else "on_surface_variant"
    end
    if preview.extracting then
        return tr("editor.preparing-preview"), "on_surface_variant"
    end
    if unsupportedExtension() then
        return tr("editor.extension-unsupported"), "error"
    end
    local target = effectiveTarget()
    if target ~= nil then
        return tr("editor.save-to") .. " " .. target, "on_surface_variant"
    end
    return tr("editor.name-required"), "error"
end

local function statusLine()
    local text, color = statusText()
    return ui.label({
        text = text,
        fontSize = 11,
        color = color,
        maxLines = 2,
        height = 28,
    })
end

-- The host sizes an image without an explicit height to its width, which would make the
-- preview square. The card grows, but the image keeps a fixed height per tool so it
-- always fits the panel and the frame sequence is drawn as a rectangle.
local function previewImageHeight()
    if tool == "crop" then
        return 190
    elseif tool == "speed" then
        return 240
    end
    return 280
end

local function previewSection()
    local frame = preview.ready and previewFramePath() or nil
    if frame ~= nil then
        return ui.column({
            flexGrow = 1,
            minHeight = 140,
            radius = 12,
            fill = "surface_container",
            border = "outline/0.4",
            borderWidth = 1,
            align = "stretch",
            justify = "center",
            padding = 4,
        }, {
            ui.image({
                key = "frame",
                path = frame,
                width = 880,
                height = previewImageHeight(),
                fit = "contain",
                radius = 10,
            }),
        })
    end

    local text = if loading
        then tr("editor.loading")
        elseif preview.extracting
        then tr("editor.preparing-preview")
        else (preview.error ~= "" and preview.error or tr("editor.preview-empty"))
    local placeholder = {
        ui.glyph({
            name = if preview.error ~= "" then "alert-triangle" else "photo",
            size = 30,
            color = if preview.error ~= "" then "error" else "on_surface_variant",
        }),
        ui.label({
            text = text,
            fontSize = 12,
            color = if preview.error ~= "" then "error" else "on_surface_variant",
        }),
    }
    if preview.error ~= "" then
        placeholder[#placeholder + 1] = ui.button({
            text = tr("editor.retry"),
            variant = "secondary",
            controlSize = "sm",
            onClick = "onRetryPreview",
        })
    end
    return ui.column({
        flexGrow = 1,
        minHeight = 140,
        radius = 12,
        fill = "surface_container",
        border = "outline/0.4",
        borderWidth = 1,
        align = "center",
        justify = "center",
        padding = 4,
    }, {
        ui.column({ gap = 8, align = "center", justify = "center" }, placeholder),
    })
end

-- One bar with three points. The bar is the only control with a real drag, so the mode
-- buttons choose which point it moves; the other two stay visible as markers.
local function timelineModeButton(label, mode, handler)
    local selected = timelineMode == mode
    return ui.button({
        text = label,
        variant = if selected then "primary" else "secondary",
        controlSize = "sm",
        selected = selected,
        enabled = not export.running,
        onClick = handler,
    })
end

local function timelineSection()
    local total = math.max(source.duration, 0.001)
    local startFraction = clamp(edit.start / total, 0, 1)
    local playFraction = clamp((edit.start + playhead * edit.speed) / total, startFraction, 1)
    local endFraction = clamp(edit.finish / total, playFraction, 1)
    local busy = export.running
    local selection = `{formatTime(edit.start)} – {formatTime(edit.finish)}`
    local speedChip = if math.abs(edit.speed - 1) > 0.001 then formatSpeed(edit.speed) else nil
    -- The bar's handle is the selected point. Source time keeps it aligned with the
    -- points above the bar even when the speed changes.
    local activeValue = edit.start + playhead * edit.speed
    if timelineMode == "start" then
        activeValue = edit.start
    elseif timelineMode == "end" then
        activeValue = edit.finish
    end
    -- Remember what this render sends to the slider; onTimeline ignores the echo.
    timelineValue = activeValue

    local playRow = {
        ui.button({
            glyph = if playing then "player-pause" else "player-play",
            variant = "secondary",
            controlSize = "sm",
            tooltip = if playing then tr("editor.pause") else tr("editor.play"),
            enabled = preview.ready,
            onClick = "onPlayPause",
        }),
        ui.label({ text = formatTime(playhead), fontSize = 14, fontWeight = "semibold", color = "on_surface" }),
        ui.label({ text = "/ " .. formatTime(editedDuration()), fontSize = 12, color = "on_surface_variant" }),
        ui.spacer({ flexGrow = 1 }),
        ui.label({ text = selection, fontSize = 12, color = "on_surface_variant" }),
    }
    if speedChip ~= nil then
        playRow[#playRow + 1] = ui.column({
            paddingH = 7,
            paddingV = 2,
            radius = 6,
            fill = "primary/0.14",
            align = "center",
            justify = "center",
        }, {
            ui.label({ text = speedChip, fontSize = 11, fontWeight = "semibold", color = "primary" }),
        })
    end

    -- The in, playhead, and out points sit directly above the main bar. There is no
    -- track background here, so this is not a second bar; the slider below is the bar.
    local pointRow = ui.row({ height = 8, align = "stretch", paddingH = 2 }, {
        ui.spacer({ flexGrow = math.max(0.001, startFraction) }),
        ui.box({
            width = 3,
            radius = 1,
            fill = if timelineMode == "start" then "primary" else "primary/0.6",
        }),
        ui.spacer({ flexGrow = math.max(0.001, playFraction - startFraction) }),
        ui.box({ width = 2, fill = "error" }),
        ui.spacer({ flexGrow = math.max(0.001, endFraction - playFraction) }),
        ui.box({
            width = 3,
            radius = 1,
            fill = if timelineMode == "end" then "primary" else "primary/0.6",
        }),
        ui.spacer({ flexGrow = math.max(0.001, 1 - endFraction) }),
    })

    return ui.column({ gap = 6 }, {
        ui.row({ height = 30, gap = 8, align = "center" }, playRow),
        ui.row({ height = 30, gap = 6, align = "center" }, {
            ui.label({
                text = tr("editor.timeline"),
                width = 52,
                fontSize = 12,
                fontWeight = "medium",
                color = "on_surface",
            }),
            timelineModeButton(tr("editor.playhead"), "playhead", "onModePlayhead"),
            timelineModeButton(tr("editor.start"), "start", "onModeStart"),
            timelineModeButton(tr("editor.end"), "end", "onModeEnd"),
            ui.spacer({ flexGrow = 1 }),
            ui.label({
                text = tr("editor.timeline-hint"),
                fontSize = 11,
                color = "on_surface_variant",
                maxLines = 1,
            }),
        }),
        ui.column({ gap = 0, paddingH = 6 }, {
            pointRow,
            -- The bar itself. Its handle is the selected point, so dragging the bar
            -- moves that point; this replaces the separate scrub and trim sliders.
            ui.slider({
                key = "timeline",
                min = 0,
                max = total,
                step = 0.05,
                value = activeValue,
                controlSize = "md",
                enabled = not busy and preview.ready,
                onChange = "onTimeline",
                onDragEnd = if timelineMode == "playhead" then nil else "onTimelineCommit",
            }),
        }),
    })
end

local function speedSection()
    local buttons = {}
    for _, speed in ipairs(SPEEDS) do
        local selected = math.abs(edit.speed - speed) < 0.001
        buttons[#buttons + 1] = ui.button({
            text = formatSpeed(speed),
            variant = if selected then "primary" else "secondary",
            controlSize = "sm",
            selected = selected,
            enabled = not export.running,
            onClick = function()
                onSetSpeed(tostring(speed))
            end,
        })
    end
    return ui.column({
        gap = 6,
        paddingH = 10,
        paddingV = 8,
        radius = 10,
        fill = "surface_container",
        border = "outline/0.4",
        borderWidth = 1,
    }, {
        ui.row({ gap = 8, align = "center" }, {
            ui.label({ text = tr("editor.speed"), width = 52, fontSize = 12, fontWeight = "medium", color = "on_surface" }),
            ui.row({ gap = 6, align = "center" }, buttons),
            ui.spacer({ flexGrow = 1 }),
            ui.label({ text = tr("editor.speed-hint"), fontSize = 11, color = "on_surface_variant" }),
        }),
    })
end

local function cropSection()
    local buttons = {}
    for _, aspect in ipairs(ASPECTS) do
        local selected = edit.aspect == aspect.id
        buttons[#buttons + 1] = ui.button({
            text = if aspect.ratio == nil then tr(aspect.label) else aspect.label,
            variant = if selected then "primary" else "secondary",
            controlSize = "sm",
            selected = selected,
            enabled = not export.running,
            onClick = function()
                onSetAspect(aspect.id)
            end,
        })
    end

    local rows = {
        ui.row({ gap = 8, align = "center" }, {
            ui.label({ text = tr("editor.crop"), width = 52, fontSize = 12, fontWeight = "medium", color = "on_surface" }),
            ui.row({ gap = 6, align = "center" }, buttons),
            ui.spacer({ flexGrow = 1 }),
            ui.label({
                text = if cropRect() ~= nil
                    then `{cropRect().width} × {cropRect().height}`
                    else tr("editor.crop-full-frame"),
                fontSize = 11,
                color = "on_surface_variant",
            }),
        }),
    }

    if edit.aspect ~= "off" then
        rows[#rows + 1] = ui.row({ gap = 14, align = "stretch" }, {
            ui.column({ gap = 2, flexGrow = 1 }, {
                ui.label({ text = tr("editor.crop-size") .. " " .. tostring(math.floor(edit.zoom)) .. "%", fontSize = 11, color = "on_surface_variant" }),
                ui.slider({
                    key = "crop-zoom",
                    min = 30,
                    max = 100,
                    step = 1,
                    value = edit.zoom,
                    flexGrow = 1,
                    controlSize = "sm",
                    enabled = not export.running,
                    onChange = "onCropZoom",
                    onDragEnd = "onCropCommit",
                }),
            }),
            ui.column({ gap = 2, flexGrow = 1 }, {
                ui.label({ text = tr("editor.crop-x") .. " " .. tostring(math.floor(edit.offsetX)) .. "%", fontSize = 11, color = "on_surface_variant" }),
                ui.slider({
                    key = "crop-x",
                    min = -100,
                    max = 100,
                    step = 1,
                    value = edit.offsetX,
                    flexGrow = 1,
                    controlSize = "sm",
                    enabled = not export.running,
                    onChange = "onCropX",
                    onDragEnd = "onCropCommit",
                }),
            }),
            ui.column({ gap = 2, flexGrow = 1 }, {
                ui.label({ text = tr("editor.crop-y") .. " " .. tostring(math.floor(edit.offsetY)) .. "%", fontSize = 11, color = "on_surface_variant" }),
                ui.slider({
                    key = "crop-y",
                    min = -100,
                    max = 100,
                    step = 1,
                    value = edit.offsetY,
                    flexGrow = 1,
                    controlSize = "sm",
                    enabled = not export.running,
                    onChange = "onCropY",
                    onDragEnd = "onCropCommit",
                }),
            }),
        })
    end

    return ui.column({
        gap = 6,
        paddingH = 10,
        paddingV = 8,
        radius = 10,
        fill = "surface_container",
        border = "outline/0.4",
        borderWidth = 1,
    }, rows)
end

local function toolSection()
    if tool == "speed" then
        return speedSection()
    elseif tool == "crop" then
        return cropSection()
    end
    return nil
end

local function toolbarSection()
    local busy = export.running
    local ready = loaded and not loading
    local saveText = tr("editor.save")
    if pending.save > 0 then
        saveText = if effectiveTarget() == source.path then tr("editor.replace") else tr("editor.overwrite")
    end
    local deleteText = if pending.delete > 0 then tr("editor.delete-confirm") else tr("editor.delete")
    local saveEnabled = ready
        and not busy
        and effectiveTarget() ~= nil
        and not (not hasEdits() and effectiveTarget() == source.path)

    local children = {
        ui.button({
            glyph = "arrow-back-up",
            variant = "ghost",
            controlSize = "md",
            tooltip = tr("editor.undo-tooltip"),
            enabled = ready and not busy and historyIndex > 1,
            onClick = "onUndo",
        }),
        ui.button({
            glyph = "arrow-forward-up",
            variant = "ghost",
            controlSize = "md",
            tooltip = tr("editor.redo-tooltip"),
            enabled = ready and not busy and historyIndex < #history,
            onClick = "onRedo",
        }),
        ui.separator({ orientation = "vertical", thickness = 1, spacing = 3, height = 22 }),
        ui.button({
            text = if edit.muted then tr("editor.muted") else tr("editor.sound"),
            glyph = if edit.muted then "volume-off" else "volume",
            variant = if edit.muted then "outline" else "secondary",
            controlSize = "md",
            tooltip = if source.audio then tr("editor.sound-tooltip") else tr("editor.no-sound"),
            enabled = ready and not busy and source.audio,
            onClick = "onToggleSound",
        }),
        ui.button({
            text = formatSpeed(edit.speed),
            glyph = "gauge",
            variant = "secondary",
            controlSize = "md",
            selected = tool == "speed",
            tooltip = tr("editor.speed-tooltip"),
            enabled = ready and not busy,
            onClick = "onToggleSpeed",
        }),
        ui.button({
            text = tr("editor.crop"),
            glyph = "crop",
            variant = if edit.aspect ~= "off" then "primary" else "secondary",
            controlSize = "md",
            selected = tool == "crop",
            tooltip = tr("editor.crop-tooltip"),
            enabled = ready and not busy,
            onClick = "onToggleCrop",
        }),
        ui.spacer({ flexGrow = 1 }),
        ui.button({
            text = deleteText,
            glyph = "trash",
            variant = if pending.delete > 0 then "destructive" else "ghost",
            controlSize = "md",
            tooltip = tr("editor.delete-tooltip"),
            enabled = ready and not busy,
            onClick = "onDelete",
        }),
        ui.button({
            text = tr("editor.copy"),
            glyph = "copy",
            variant = "secondary",
            controlSize = "md",
            tooltip = tr("editor.copy-tooltip"),
            enabled = ready and not busy,
            onClick = "onCopy",
        }),
    }

    if busy then
        children[#children + 1] = ui.button({
            text = tr("editor.cancel"),
            glyph = "x",
            variant = "destructive",
            controlSize = "md",
            onClick = "onCancelExport",
        })
    else
        local saveTooltip = tr("editor.save-tooltip")
        if unsupportedExtension() then
            saveTooltip = tr("editor.extension-unsupported")
        elseif not hasEdits() and effectiveTarget() == source.path then
            saveTooltip = tr("editor.no-changes")
        end
        children[#children + 1] = ui.button({
            text = saveText,
            glyph = "device-floppy",
            variant = "primary",
            controlSize = "md",
            tooltip = saveTooltip,
            enabled = saveEnabled,
            onClick = "onSave",
        })
    end

    return ui.row({ height = 38, gap = 6, align = "center" }, children)
end

local function fileSection()
    local _, typedExtension = splitName(name)
    local unsupported = unsupportedExtension()
    local extensionLabel = "." .. (typedExtension or source.ext)
    return ui.column({ gap = 3 }, {
        ui.row({ height = 38, gap = 8, align = "center" }, {
            ui.label({ text = tr("editor.file-name"), width = 62, fontSize = 12, fontWeight = "medium", color = "on_surface" }),
            ui.input({
                key = nameKey,
                value = name,
                placeholder = source.name,
                flexGrow = 1,
                controlSize = "md",
                enabled = not export.running,
                onChange = "onNameChange",
                onSubmit = "onNameSubmit",
            }),
            ui.column({
                paddingH = 8,
                paddingV = 4,
                radius = 6,
                fill = if unsupported then "error/0.15" else "primary/0.14",
                align = "center",
                justify = "center",
            }, {
                ui.label({
                    text = extensionLabel,
                    fontSize = 11,
                    fontWeight = "semibold",
                    color = if unsupported then "error" else "primary",
                }),
            }),
        }),
    })
end

local function body()
    if not loaded then
        local failed = loadError ~= ""
        local text = if failed
            then loadError
            elseif loading
            then tr("editor.loading")
            else tr("editor.empty")
        local hint = if failed then loadHint else tr("editor.empty-hint")
        if hint == "" then
            hint = tr("editor.load-failed-hint")
        end
        local children = {
            ui.glyph({
                name = if failed then "alert-triangle" elseif loading then "loader-2" else "video-off",
                size = 38,
                color = if failed then "error" else "on_surface_variant",
            }),
            ui.label({
                text = text,
                fontSize = 15,
                fontWeight = "semibold",
                color = if failed then "error" else "on_surface",
                textAlign = "center",
            }),
            ui.label({ text = hint, fontSize = 12, color = "on_surface_variant", textAlign = "center" }),
        }
        if failed and source.path ~= "" then
            children[#children + 1] = ui.button({
                text = tr("editor.retry"),
                variant = "secondary",
                controlSize = "sm",
                onClick = "onRetryLoad",
            })
        end
        return ui.column({ flexGrow = 1, align = "center", justify = "center", gap = 10 }, children)
    end

    local rows = {
        previewSection(),
        timelineSection(),
    }
    local tools = toolSection()
    if tools ~= nil then
        rows[#rows + 1] = tools
    end
    rows[#rows + 1] = toolbarSection()
    rows[#rows + 1] = fileSection()
    rows[#rows + 1] = statusLine()
    return ui.column({ flexGrow = 1, gap = 10 }, rows)
end

function render()
    panel.render(ui.column({ flexGrow = 1, gap = 10 }, {
        header(),
        body(),
    }))
end

-- ── Load ───────────────────────────────────────────────────────────────────

render()
