--!nonstrict
-- Dank Recorder - headless service ([[service]]).
--
-- Owns the gpu-screen-recorder process and the state machine, and publishes the
-- result on the plugin's shared "status" channel. The bar pill, the control-center
-- tile, the popout panel and the confirmation bar are thin clients: they mirror
-- "status" and drive the recorder by writing to the "command" channel.
--
-- States, as in the DMS plugin:
--   idle       nothing running
--   resolving  choosing the capture source (focused output, monitor list, slurp)
--   armed      waiting for Start / Cancel on the confirmation bar
--   starting   a candidate command is running, inside its 2.5 s probe window; the
--              window ends early once the recorder writes its first bytes
--   recording  the probe passed
--   paused     SIGUSR2 sent, elapsed time frozen
--   stopping   SIGINT sent, waiting for the process to flush and exit

noctalia.setUpdateInterval(250)

local PROBE_TICKS = 10 -- 2.5 s deadline: a candidate that cannot capture dies inside it
local CHECK_TICKS = 4 -- 1 s liveness and elapsed refresh
local LOG_TAIL_BYTES = 1500

-- The confirmation bar's [[layer]] entry. Layers are addressed by their local id.
local CONFIRM_LAYER = "confirm"
-- The editor is a [[panel]], addressed by its full entry id.
local EDITOR_PANEL = "nuarthy/dank-recorder:editor"
-- Gap between the bar and the output edge it sits on.
local CONFIRM_INSET = 24

-- ── Small helpers ──────────────────────────────────────────────────────────

local function log(message)
    noctalia.log(`dank-recorder: {message}`)
end

local function tr(key)
    return noctalia.tr(key)
end

local function cfg(key)
    return noctalia.getConfig(key)
end

local function confString(key, fallback)
    local value = cfg(key)
    if type(value) == "string" then
        return value
    end
    return fallback
end

local function confBool(key, fallback)
    local value = cfg(key)
    if type(value) == "boolean" then
        return value
    end
    return fallback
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

local function push(argv, extra)
    for _, value in ipairs(extra) do
        argv[#argv + 1] = value
    end
    return argv
end

-- ── Paths and settings ─────────────────────────────────────────────────────

local function runtimeDir()
    local dir = noctalia.pluginDataDir()
    if dir == nil or dir == "" then
        dir = noctalia.expandPath("~/.cache/noctalia/dank-recorder")
    end
    noctalia.mkdirAll(dir)
    return dir
end

local pidFile = runtimeDir() .. "/recorder.pid"
local logFile = runtimeDir() .. "/gpu-screen-recorder.log"
local positionFile = runtimeDir() .. "/confirm_position"

local function outputDirectory()
    local configured = noctalia.string.trim(confString("output_dir", ""))
    if configured ~= "" then
        return noctalia.expandPath(configured)
    end
    local videos = noctalia.getenv("XDG_VIDEOS_DIR")
    if videos ~= nil and videos ~= "" then
        return videos .. "/Screencasts"
    end
    return noctalia.expandPath("~/Videos/Screencasts")
end

local function frameRate()
    local value = tonumber(confString("frame_rate", "60"))
    if value == 30 or value == 60 or value == 120 then
        return value
    end
    return 60
end

local function codecName()
    local value = confString("codec", "h264")
    if value == "h264" or value == "hevc" or value == "av1" then
        return value
    end
    return "h264"
end

local function containerName()
    return if confString("container", "mp4") == "mkv" then "mkv" else "mp4"
end

local function qualityName()
    local value = confString("quality", "very_high")
    if value == "medium" or value == "high" or value == "very_high" or value == "ultra" then
        return value
    end
    return "very_high"
end

local function encoderMode()
    return if confString("encoder_mode", "auto") == "cpu" then "cpu" else "auto"
end

-- Runtime audio overrides. Noctalia plugins cannot write their own settings, so the
-- confirmation bar's Sound and Mic buttons override `audio_source` for this session.
-- They are independent: the setting only gives the starting pair.
local soundOverride = nil
local micOverride = nil

local function configuredAudioSource()
    local value = confString("audio_source", "output")
    if value == "none" or value == "output" or value == "input" or value == "both" then
        return value
    end
    return "output"
end

local function soundEnabled()
    if soundOverride ~= nil then
        return soundOverride
    end
    local source = configuredAudioSource()
    return source == "output" or source == "both"
end

local function micEnabled()
    if micOverride ~= nil then
        return micOverride
    end
    local source = configuredAudioSource()
    return source == "input" or source == "both"
end

-- The gsr audio source from the two toggles: desktop output, microphone, both, or none.
local function audioSource()
    local sound = soundEnabled()
    local mic = micEnabled()
    if sound and mic then
        return "both"
    elseif sound then
        return "output"
    elseif mic then
        return "input"
    end
    return "none"
end

local function audioArgument()
    local source = audioSource()
    if source == "output" then
        return "default_output"
    elseif source == "input" then
        return "default_input"
    elseif source == "both" then
        return "default_output|default_input"
    end
    return ""
end

local function audioText()
    local source = audioSource()
    if source == "none" then
        return tr("audio.muted")
    elseif source == "both" then
        return tr("audio.both")
    elseif source == "input" then
        return tr("audio.microphone")
    end
    return tr("audio.sound")
end

local function audioIcon()
    local source = audioSource()
    if source == "none" then
        return "volume-off"
    elseif source == "input" then
        return "microphone"
    elseif source == "both" then
        return "headphones"
    end
    return "volume"
end

-- Labels for the two individual buttons on the confirmation bar.
local function soundText()
    return if soundEnabled() then tr("audio.sound") else tr("audio.sound-off")
end

local function micText()
    return if micEnabled() then tr("audio.mic") else tr("audio.mic-off")
end

-- ── State ──────────────────────────────────────────────────────────────────

local recState = "idle"
local elapsedSeconds = 0
local backend = ""
local canvasLabel = ""
local lastFile = ""
local lastError = ""
local tick = 0

local armed = { source = "", region = "", isRegion = false, origin = "" }
local requestId = 0
local pid = 0
local pendingFile = ""
local candidates = {}
local candidateIndex = 1
local startTick = 0
local startedAtMs = 0
local baseElapsedMs = 0
-- The edge the confirmation bar sits on, and the value the setting had when it was read,
-- so an unrelated settings change does not undo a Move.
local confirmPosition = "bottom"
local confirmSetting = "bottom"
-- The display the bar is configured for, published so the bar can name it. The bar is on
-- screen only while armed, so this is what tells a bar on the wrong display apart from a
-- canvas that was resolved for another one.
local confirmDisplay = ""
-- True while slurp is open for the Region control, so the bar can hide out of the way of
-- the selection. Cleared when the selection returns, is cancelled, or the bar is dismissed.
local regionSelecting = false

local gpus = {}
local gpuSummary = ""
local infoVendor = ""
local hardwareCodecs = {}
local capsSummary = ""

local function nextRequest()
    requestId += 1
    return requestId
end

local function publish()
    noctalia.state.set("status", {
        state = recState,
        elapsed = elapsedSeconds,
        backend = backend,
        canvas = canvasLabel,
        lastFile = lastFile,
        error = lastError,
        audioOn = audioSource() ~= "none",
        audioText = audioText(),
        audioIcon = audioIcon(),
        audioSource = audioSource(),
        soundOn = soundEnabled(),
        soundText = soundText(),
        soundIcon = if soundEnabled() then "volume" else "volume-off",
        micOn = micEnabled(),
        micText = micText(),
        micIcon = if micEnabled() then "microphone" else "microphone-off",
        target = if armed.isRegion then tr("confirm.selected-region") else tr("confirm.live-desktop"),
        isRegion = armed.isRegion,
        outputs = #noctalia.outputs(),
        gpus = gpuSummary,
        caps = capsSummary,
        outputDir = outputDirectory(),
        position = confirmPosition,
        display = confirmDisplay,
        selecting = regionSelecting,
    })
end

local function setState(next)
    if recState == next then
        return
    end
    recState = next
    log(`state -> {next}`)
    publish()
end

local function notifyInfo(key, detail)
    if confBool("notify", true) then
        noctalia.notify(tr(key), detail)
    end
end

local function notifyError(key, detail)
    if confBool("notify", true) then
        noctalia.notifyError(tr(key), detail)
    end
end

-- ── GPU inventory and encoder capabilities ─────────────────────────────────

local GPU_PROBE = table.concat({
    'for node in /dev/dri/by-path/pci-*-render; do',
    '  [ -e "$node" ] || continue;',
    '  base=$(basename "$node"); pci=${base#pci-}; pci=${pci%-render};',
    '  vendor=$(cat "/sys/bus/pci/devices/$pci/vendor" 2>/dev/null);',
    '  device=$(cat "/sys/bus/pci/devices/$pci/device" 2>/dev/null);',
    '  echo "$base|${vendor#0x}:${device#0x}|$(basename "$(readlink -f "$node")")";',
    'done',
}, " ")

local function vendorLabel(vendorId)
    local id = tostring(vendorId):lower()
    if id == "1002" then
        return "AMD"
    elseif id == "10de" then
        return "NVIDIA"
    elseif id == "8086" then
        return "Intel"
    end
    return "GPU " .. id
end

local function detectGpus()
    noctalia.runAsync({ "sh", "-c", GPU_PROBE }, function(result)
        local found = {}
        for line in (result.stdout or ""):gmatch("[^\n]+") do
            local node, ids, renderNode = line:match("^([^|]+)|([^|]*)|(.*)$")
            if node ~= nil and ids ~= nil and ids ~= "" then
                local vendor, device = ids:match("^([^:]*):?(.*)$")
                found[#found + 1] = {
                    node = node,
                    vendor = vendor,
                    device = device,
                    renderNode = renderNode,
                    label = vendorLabel(vendor),
                }
            end
        end
        gpus = found
        local summary = {}
        for _, gpu in ipairs(found) do
            summary[#summary + 1] = `{gpu.label} ({gpu.vendor}:{gpu.device})`
        end
        gpuSummary = if #summary > 0 then table.concat(summary, ", ") else tr("gpu.none")
        log(`GPUs: {gpuSummary}`)
        publish()
    end, 5000)
end

local function vendorName(vendor)
    if vendor == "nvidia" then
        return "NVIDIA"
    elseif vendor == "intel" then
        return "Intel"
    elseif vendor == "amd" then
        return "AMD"
    end
    return "GPU"
end

local function encoderKind(vendor)
    if vendor == "nvidia" then
        return "NVENC"
    elseif vendor == "intel" then
        return "Quick Sync"
    end
    return "VAAPI"
end

local function hasHardwareCodec(codec)
    for _, entry in ipairs(hardwareCodecs) do
        if entry == codec then
            return true
        end
    end
    return false
end

local function detectCapabilities()
    noctalia.runAsync({ "gpu-screen-recorder", "--info" }, function(result)
        local codecs = {}
        local vendor = ""
        local section = ""
        for raw in (result.stdout or ""):gmatch("[^\n]+") do
            local line = noctalia.string.trim(raw)
            if line ~= "" then
                if line:match("^section=") then
                    section = line:sub(9)
                elseif section == "gpu_info" and line:match("^vendor|") then
                    vendor = line:sub(8)
                elseif section == "video_codecs" and line:find("|", 1, true) == nil then
                    if not line:match("_software$") then
                        codecs[#codecs + 1] = line
                    end
                end
            end
        end
        hardwareCodecs = codecs
        infoVendor = vendor
        capsSummary = if #codecs > 0
            then vendorName(vendor) .. " · " .. table.concat(codecs, ", ")
            else tr("gpu.cpu-only")
        log(`hardware encoders: {capsSummary}`)
        publish()
    end, 5000)
end

local function preferredGpu()
    local wanted = ({ amd = "1002", nvidia = "10de", intel = "8086" })[confString("gpu_preference", "auto")]
    if wanted == nil then
        return nil
    end
    for _, gpu in ipairs(gpus) do
        if gpu.vendor == wanted then
            return gpu
        end
    end
    return nil
end

local function expectedBackend()
    if encoderMode() == "cpu" then
        return "CPU (x264)"
    end
    local codec = codecName()
    if not hasHardwareCodec(codec) then
        return `CPU (no {codec} GPU encoder)`
    end
    return `{vendorName(infoVendor)} GPU ({encoderKind(infoVendor)}, {codec})`
end

-- ── Outputs and labels ─────────────────────────────────────────────────────

local function outputByConnector(name)
    for _, output in ipairs(noctalia.outputs()) do
        if output.name == name then
            return output
        end
    end
    return nil
end

-- The display that covers a point in the compositor's layout. Outputs report the same
-- logical space that slurp's region geometry uses, so a region can name its own display
-- without asking where the keyboard focus is.
local function outputAt(x, y)
    for _, output in ipairs(noctalia.outputs()) do
        local left = output.x or 0
        local top = output.y or 0
        if x >= left and x < left + (output.width or 0) and y >= top and y < top + (output.height or 0) then
            return output
        end
    end
    return nil
end

-- The display a selected region sits on: the one holding its centre, so a region that
-- spans two displays still lands on exactly one of them. nil when the region does not
-- parse or no output covers it.
local function regionOutput(region)
    local width, height, x, y = region:match("^(%d+)x(%d+)%+(%-?%d+)%+(%-?%d+)$")
    if width == nil then
        return nil
    end
    return outputAt(tonumber(x) + tonumber(width) / 2, tonumber(y) + tonumber(height) / 2)
end

-- The connected outputs as "name x,y WxH", for the one log line that explains a placement
-- when a bar lands on a display the user did not expect.
local function describeOutputs()
    local parts = {}
    for _, output in ipairs(noctalia.outputs()) do
        parts[#parts + 1] =
            `{output.name} {tostring(output.x)},{tostring(output.y)} {tostring(output.width)}x{tostring(output.height)}`
    end
    return if #parts > 0 then table.concat(parts, " | ") else "none"
end

local function focusedOutput()
    local name = noctalia.focusedOutputName()
    local byName = if name ~= nil and name ~= "" then outputByConnector(name) else nil
    if byName ~= nil then
        return byName
    end
    for _, output in ipairs(noctalia.outputs()) do
        if output.focused then
            return output
        end
    end
    return nil
end

-- The connector of the display that currently has focus, or nil when the shell
-- cannot name one.
local function focusedConnector()
    local name = noctalia.focusedOutputName()
    if type(name) == "string" and name ~= "" then
        return name
    end
    local output = focusedOutput()
    if output ~= nil then
        return output.name
    end
    return nil
end

-- gpu-screen-recorder's own first monitor. `-w screen` is not "the whole desktop":
-- the man page defines it as "record the first monitor found", which is the main
-- display even when another one is focused.
local firstMonitor = ""

local function detectFirstMonitor()
    noctalia.runAsync({ "gpu-screen-recorder", "--list-monitors" }, function(result)
        local line = (result.stdout or ""):match("^[^\n]+")
        if line ~= nil then
            local name = noctalia.string.trim(line:match("^[^|]+") or "")
            if name ~= "" then
                firstMonitor = name
                log(`first monitor: {firstMonitor}`)
            end
        end
    end, 5000)
end

local function firstMonitorConnector()
    if firstMonitor ~= "" then
        return firstMonitor
    end
    local outputs = noctalia.outputs()
    if #outputs > 0 then
        return outputs[1].name
    end
    return "screen"
end

local function canvasText(source, region)
    if region ~= nil and region ~= "" then
        local width, height, x, y = region:match("^(%d+)x(%d+)%+(-?%d+)%+(-?%d+)$")
        if width ~= nil then
            return `{width} × {height}  at {x}, {y}`
        end
        return region
    end
    if source == "portal" then
        -- The portal picks the source itself; claiming a size here would be a guess.
        return "Full screen"
    end
    local output = if source == "focused" then focusedOutput() else outputByConnector(source)
    local size = if output ~= nil then `  {output.width} × {output.height}` else ""
    local label = if source == "focused" then "Full screen" else source
    return label .. size
end

local function timestamp()
    return noctalia.formatTime("%Y-%m-%d_%H-%M-%S")
end

-- ── Process control ────────────────────────────────────────────────────────

local function readPid()
    local raw = noctalia.readFile(pidFile)
    if raw == nil then
        return 0
    end
    return tonumber(noctalia.string.trim(raw)) or 0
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

-- gpu-screen-recorder writes the container header as soon as the encoder opens, so a
-- non-empty output file is proof that the capture is running. Measured on gsr 6.1.3:
-- the file has bytes roughly 250-350 ms after launch. The probe window stays a deadline
-- for the candidates that never get that far.
local function captureStarted()
    local info = noctalia.fileInfo(pendingFile)
    return info ~= nil and info.isDir == false and info.size > 0
end

local function signal(targetPid, name)
    if targetPid ~= nil and targetPid > 0 then
        noctalia.runAsync({ "kill", "-" .. name, tostring(targetPid) })
    end
end

-- SIGINT first, then SIGTERM after 8 s and SIGKILL 2 s later, matching the DMS
-- timers. It runs detached so it still completes if the runtime is reloaded.
local function escalation(targetPid)
    local p = tostring(targetPid)
    local cmd = `kill -INT {p} 2>/dev/null`
        .. `; n=0; while [ $n -lt 80 ]; do [ -d /proc/{p} ] || exit 0; sleep 0.1; n=$((n+1)); done`
        .. `; kill -TERM {p} 2>/dev/null; sleep 2; kill -KILL {p} 2>/dev/null; exit 0`
    noctalia.runAsync(cmd)
end

local function logTail()
    local contents = noctalia.readFile(logFile)
    if contents == nil or contents == "" then
        return ""
    end
    if #contents > LOG_TAIL_BYTES then
        contents = contents:sub(-LOG_TAIL_BYTES)
    end
    local lines = {}
    for line in contents:gmatch("[^\n]+") do
        if noctalia.string.trim(line) ~= "" then
            lines[#lines + 1] = noctalia.string.trim(line)
        end
    end
    local tail = {}
    for index = math.max(1, #lines - 2), #lines do
        tail[#tail + 1] = lines[index]
    end
    return table.concat(tail, "\n")
end

local function currentElapsedMs()
    if recState == "recording" then
        return baseElapsedMs + (noctalia.nowMs() - startedAtMs)
    end
    return baseElapsedMs
end

-- ── Command candidates ─────────────────────────────────────────────────────

local function baseArguments(source, region, file)
    local argv = { "gpu-screen-recorder", "-w", source }
    if region ~= "" then
        push(argv, { "-region", region })
    end
    push(argv, {
        "-f", tostring(frameRate()),
        "-k", codecName(),
        "-c", containerName(),
        "-cr", "limited",
        "-cursor", if confBool("record_cursor", true) then "yes" else "no",
        "-q", qualityName(),
        "-v", "no",
    })
    local audio = audioArgument()
    if audio ~= "" then
        push(argv, { "-a", audio })
    end
    if confBool("low_power", false) then
        push(argv, { "-low-power", "yes" })
    end
    push(argv, { "-o", file })
    return argv
end

local function buildCandidates(source, region, file)
    local argv = baseArguments(source, region, file)

    if encoderMode() == "cpu" then
        -- The software encoder is h264-only; honouring a configured hevc/av1 here
        -- would make every candidate die inside the probe window.
        if codecName() ~= "h264" then
            log(`cpu encoder forces h264 (configured {codecName()})`)
        end
        local cpuArgv = baseArguments(source, region, file)
        cpuArgv[#cpuArgv + 1] = "-encoder"
        cpuArgv[#cpuArgv + 1] = "cpu"
        return { { argv = cpuArgv, env = "", file = file } }
    end

    local list = {}
    local gpu = preferredGpu()
    if gpu ~= nil then
        list[#list + 1] = {
            argv = push({ table.unpack(argv) }, { "-fallback-cpu-encoding", "yes" }),
            env = `DRI_PRIME={gpu.vendor}:{gpu.device}`,
            file = file,
        }
    end
    -- Always present: let gpu-screen-recorder pick the GPU that drives the monitor,
    -- then drop to the CPU encoder when no GPU encoder works.
    list[#list + 1] = {
        argv = push({ table.unpack(argv) }, { "-fallback-cpu-encoding", "yes" }),
        env = "",
        file = file,
    }
    return list
end

-- ── Capture flow ───────────────────────────────────────────────────────────

-- Declared ahead of their callers: the candidate chain recurses, and the arming
-- helpers below are reached from the asynchronous source resolution.
local launchCandidate, advanceCandidate, arm

-- Show the editor for a recording. The panel reads "editor-file" in onOpen, so a panel
-- that is already open picks the new file up through its watch instead of being toggled
-- shut and open again. `editor-open` is published by the panel itself.
local function openEditor(file)
    if file == "" then
        return
    end
    noctalia.state.set("editor-file", file)
    if noctalia.state.get("editor-open") == true then
        return
    end
    log(`opening the editor: {file}`)
    noctalia.togglePanel(EDITOR_PANEL)
end

local function finishStop()
    pid = 0
    setState("idle")
    elapsedSeconds = 0
    baseElapsedMs = 0
    startedAtMs = 0
    local file = pendingFile
    if file == "" then
        notifyInfo("notify.stopped", tr("notify.no-file"))
        return
    end
    -- The process can exit before writing anything when it fails during startup,
    -- so confirm the file exists before claiming it was saved.
    local info = noctalia.fileInfo(file)
    if info ~= nil and info.isDir == false and info.size > 0 then
        lastFile = file
        log(`recording saved: {file}`)
        notifyInfo("notify.saved", file)
        if confBool("open_editor", true) then
            openEditor(file)
        end
    else
        log(`recording stopped with no output file: {file}`)
        notifyInfo("notify.stopped", tr("notify.no-file"))
    end
    publish()
end

local function handleUnexpectedExit()
    local detail = logTail()
    log(`recorder exited on its own; tail: {detail}`)
    elapsedSeconds = 0
    baseElapsedMs = 0
    startedAtMs = 0
    lastError = if detail ~= "" then detail else tr("notify.exited")
    setState("idle")
    notifyError("notify.stopped-unexpectedly", lastError)
end

local function refineBackend()
    local text = (noctalia.readFile(logFile) or ""):lower()
    if text:find("trying cpu encoding", 1, true) or text:find("cpu encoding instead", 1, true)
        or text:find("libx264", 1, true) then
        backend = "CPU (fallback)"
    elseif text:find("nvenc", 1, true) then
        backend = "NVIDIA GPU (NVENC)"
    elseif text:find("vaapi", 1, true) then
        backend = `{vendorName(infoVendor)} GPU ({encoderKind(infoVendor)})`
    else
        backend = expectedBackend()
    end
end

local function beginRecording()
    startedAtMs = noctalia.nowMs()
    baseElapsedMs = 0
    elapsedSeconds = 0
    backend = expectedBackend()
    setState("recording")
    notifyInfo("notify.started", pendingFile)
end

local function failStart()
    local detail = logTail()
    if detail == "" then
        detail = tr("notify.exited")
    end
    lastError = detail
    pid = 0
    setState("idle")
    notifyError("notify.start-failed", detail)
end

function launchCandidate()
    local candidate = candidates[candidateIndex]
    if candidate == nil then
        failStart()
        return
    end
    pendingFile = candidate.file
    pid = 0
    startTick = tick
    setState("starting")
    local prefix = if candidate.env ~= "" then candidate.env .. " " else ""
    local cmd = `echo $$ > {shq(pidFile)}; {prefix}exec {joinArgs(candidate.argv)} >> {shq(logFile)} 2>&1`
    log(`launching candidate {candidateIndex}/{#candidates}: {cmd}`)
    if not noctalia.runAsync(cmd) then
        log("runAsync refused the recorder command")
        advanceCandidate()
    end
end

function advanceCandidate()
    candidateIndex += 1
    if candidateIndex <= #candidates then
        log(`candidate failed to start, trying {candidateIndex}/{#candidates}`)
        launchCandidate()
    else
        failStart()
    end
end

local function launch(source, region)
    local launchedAt = nextRequest()
    local dir = outputDirectory()
    local file = `{dir}/{timestamp()}.{containerName()}`
    local ok, err = noctalia.mkdirAll(dir)
    if not ok then
        log(`cannot create the recording folder {dir}: {err}`)
        setState("idle")
        notifyError("notify.mkdir-failed", dir)
        return false
    end
    if launchedAt ~= requestId then
        return false
    end
    noctalia.removeFile(pidFile)
    pendingFile = file
    candidates = buildCandidates(source, region or "", file)
    candidateIndex = 1
    launchCandidate()
    return true
end

local function resolveFocusedOutput(id)
    local name = noctalia.focusedOutputName()
    if name ~= nil and name ~= "" then
        if id == requestId then
            arm(name, "")
        end
        return
    end
    -- A [[service]] gets no focused-output snapshot from the host, so this call returns nil
    -- for a start that arrives over the command channel. The output the host last treated as
    -- interactive is still in noctalia.outputs(), and it beats the recorder's own first
    -- monitor: `gpu-screen-recorder --list-monitors` lists the main display first, which on
    -- a laptop plus external monitor is the internal panel every single time.
    local flagged = focusedOutput()
    if flagged ~= nil then
        log(`focused output from the output list: {flagged.name}`)
        if id == requestId then
            arm(flagged.name, "")
        end
        return
    end
    noctalia.runAsync({ "gpu-screen-recorder", "--list-monitors" }, function(result)
        if id ~= requestId or recState ~= "resolving" then
            return
        end
        local first = ""
        for line in (result.stdout or ""):gmatch("[^\n]+") do
            local name = noctalia.string.trim(line:match("^[^|]+") or "")
            if name ~= "" then
                first = name
                break
            end
        end
        arm(if first ~= "" then first else "focused", "")
    end, 5000)
end

local function selectRegion(id, cancelKey, origin)
    -- Region geometry is WxH+X+Y, which is slurp's -f format, and %o appends the connector
    -- of the output the selection starts on. slurp resolves that from the compositor's own
    -- output layout, so the display no longer has to be derived from output coordinates
    -- that a shell may report differently. slurp reads stdin; point it at /dev/null so it
    -- does not block before drawing its overlay.
    noctalia.runAsync("slurp -f '%wx%h+%x+%y;%o' </dev/null", function(result)
        if id ~= requestId then
            return
        end
        -- slurp has closed: the bar comes back to full opacity before anything else happens.
        regionSelecting = false
        publish()
        local answer = noctalia.string.trim(result.stdout or "")
        -- Older slurp builds print the unknown specifier literally, so everything after the
        -- separator is checked against the connected outputs before it is trusted.
        local region, named = answer:match("^([^;]+);(.+)$")
        if region == nil then
            region = answer
            named = nil
        end
        if result.exitCode ~= 0 or not region:match("^%d+x%d+%+%-?%d+%+%-?%d+$") then
            if recState == "resolving" then
                setState("idle")
            end
            notifyInfo(cancelKey)
            return
        end
        log(`region selected: {region} ({tostring(named)})`)
        -- The bar belongs to the display the region was drawn on, not to whichever
        -- display holds keyboard focus: slurp covers every output, so the two differ
        -- whenever the user selects on the other monitor. `origin` is the display the
        -- request came from, and is the fallback when the region names none.
        local output = if named ~= nil then outputByConnector(named) else nil
        if output == nil then
            output = regionOutput(region)
        end
        arm("region", region, if output ~= nil then output.name else origin)
    end, 60000)
end

-- ── Confirmation bar ───────────────────────────────────────────────────────

-- The bar is a [[layer]], so its geometry is the plugin's: it is centred and anchored to
-- one edge, and the margin below sets the gap. Noctalia hands a layer's script no pointer
-- events except the ones its own controls consume, so the bar cannot be dragged; the Move
-- control on the bar swaps the edge instead, and the choice is kept in the plugin data
-- directory so the next recording starts where the last one did.

-- Anything an earlier version saved as a screen anchor collapses to the edge it names.
local function normalizePosition(name)
    if name == "top" or name == "bottom" then
        return name
    end
    if type(name) == "string" and name:find("^top") then
        return "top"
    end
    return "bottom"
end

local function isCaptureSource(name)
    return name == "focused" or name == "region" or name == "portal"
end

-- The Move control wins over the setting for the rest of the session, so the position is
-- kept in the plugin data directory rather than in the config a plugin cannot write.
local function configuredPosition()
    return normalizePosition(confString("confirm_position", "bottom"))
end

local function loadConfirmPosition()
    local saved = noctalia.readFile(positionFile)
    if saved ~= nil then
        return normalizePosition(noctalia.string.trim(saved))
    end
    return configuredPosition()
end

local function saveConfirmPosition(name)
    noctalia.runAsync(`printf '%s' {shq(name)} > {shq(positionFile)}`)
end

confirmSetting = configuredPosition()
confirmPosition = loadConfirmPosition()

-- The output the armed canvas covers, so the bar appears on the display that will be
-- recorded rather than on whichever one has keyboard focus.
local function confirmOutput()
    local source = armed.origin
    if source == "" and not isCaptureSource(armed.source) then
        source = armed.source
    end
    if source ~= "" and not isCaptureSource(source) then
        local output = outputByConnector(source)
        if output ~= nil then
            return output
        end
    end
    return focusedOutput()
end

-- Anchors and margins for one edge. Only that edge is anchored: a layer with no width and
-- no anchor along the other axis is sized to its content and centred there by the
-- compositor, so the card keeps its own padding whatever it holds and on any display. The
-- bottom position anchors to the bottom edge, which places the bar above the shell's own
-- bar and dock instead of over them.
local function edgePlacement(position)
    if position == "top" then
        return { "top" }, { top = CONFIRM_INSET }
    end
    return { "bottom" }, { bottom = CONFIRM_INSET }
end

local function applyConfirmPlacement()
    local output = confirmOutput()
    local target = "focused"
    if output ~= nil then
        target = output.name
    end
    local anchors, margins = edgePlacement(confirmPosition)
    confirmDisplay = target
    -- The layer is per output, so this line names the display the bar lands on: it is what
    -- tells a misplaced bar apart from a canvas that was resolved for another display.
    log(`confirm bar on {target}`)
    noctalia.layer.configure(CONFIRM_LAYER, {
        output = target,
        -- Content width: a fixed width is what squeezed the controls against the card edge.
        width = 0,
        anchors = anchors,
        margins = margins,
    })
end

local function hideConfirmPanel()
    noctalia.layer.hide(CONFIRM_LAYER)
end

-- Swap the bar between the top and bottom edges. The status channel carries the new
-- position so the bar can label its Move control.
local function moveConfirm()
    confirmPosition = if confirmPosition == "top" then "bottom" else "top"
    log(`confirm bar position -> {confirmPosition}`)
    saveConfirmPosition(confirmPosition)
    if recState == "armed" then
        applyConfirmPlacement()
    end
    publish()
    return confirmPosition
end

local function clearArmed()
    armed.origin = ""
    armed.source = ""
    armed.region = ""
    armed.isRegion = false
    canvasLabel = ""
    -- A cancelled or started bar must not leave the bar hidden for the next one.
    regionSelecting = false
end

-- Arm the recorder and show the confirmation bar. With confirmation off, start now.
function arm(source, region, origin)
    -- One line per start, so a bar on an unexpected display can be traced from the log:
    -- the source that was captured, the display the request named, and what the shell
    -- reports for focus and for the outputs themselves.
    log(
        `arm source={source} origin={tostring(origin)} focus={tostring(noctalia.focusedOutputName())} outputs={describeOutputs()}`
    )
    if not confBool("confirm_before_recording", true) then
        return if launch(source, region) then "started" else "failed"
    end
    armed.source = source
    armed.region = region or ""
    armed.isRegion = armed.region ~= ""
    armed.origin = origin or ""
    canvasLabel = canvasText(source, armed.region)
    -- Place before publishing: the status the bar reads then names the display the bar was
    -- configured for, so the bar can show it and a wrong target is visible on screen.
    applyConfirmPlacement()
    setState("armed")
    publish()
    noctalia.layer.show(CONFIRM_LAYER)
    return "armed"
end

local function confirmStart()
    if recState ~= "armed" then
        return "not-armed"
    end
    local source = armed.source
    local region = armed.region
    clearArmed()
    hideConfirmPanel()
    launch(source, region)
    return "started"
end

local function cancelArmed()
    if recState ~= "armed" then
        return "not-armed"
    end
    nextRequest()
    clearArmed()
    hideConfirmPanel()
    setState("idle")
    notifyInfo("notify.cancelled")
    return "cancelled"
end

local function reselectRegion()
    if recState ~= "armed" then
        return "not-armed"
    end
    -- The bar hides while slurp is open, so the selection is drawn against the screen and
    -- not against the bar it is about to replace.
    regionSelecting = true
    publish()
    selectRegion(nextRequest(), "notify.region-cancelled", armed.origin)
    return "selecting"
end

-- Step the armed target, and the bar with it, to the next connected display. The canvas bar
-- exposes this because the focused output is not always the display the user is working on,
-- and gsr's own keywords cannot express "the other monitor".
local function cycleOutput()
    if recState ~= "armed" then
        return "not-armed"
    end
    local names = {}
    for _, output in ipairs(noctalia.outputs()) do
        names[#names + 1] = output.name
    end
    if #names == 0 then
        return "no-outputs"
    end
    -- Step from the display the bar is on rather than from the capture source: with a region
    -- or the portal the source names no display, and stepping from it always landed back on
    -- the first one. The bar follows the new display, so the canvas and the bar never
    -- describe two different monitors.
    local current = confirmOutput()
    local currentName = if current ~= nil then current.name else ""
    local nextName = names[1]
    for index, name in ipairs(names) do
        if name == currentName then
            nextName = names[(index % #names) + 1]
            break
        end
    end
    nextRequest()
    return arm(nextName, "", nextName)
end

local function useFullScreen()
    if recState ~= "armed" then
        return "not-armed"
    end
    nextRequest()
    local target = if armed.origin ~= "" then armed.origin else focusedConnector()
    return arm(if target ~= nil then target else "focused", "", armed.origin)
end

-- ── Public actions ─────────────────────────────────────────────────────────

-- "fullscreen" is the focused display: what the canvas bar's Full screen button and
-- the popout's Full screen tile mean. "primary" stays the first monitor.
local CAPTURE_MODES = { focused = true, fullscreen = true, primary = true, monitor = true, region = true, portal = true }

local function begin(modeOverride)
    if recState == "armed" then
        notifyInfo("notify.confirm-first")
        return "armed"
    end
    if recState ~= "idle" then
        notifyInfo("notify.busy")
        return "busy"
    end
    lastError = ""
    if type(modeOverride) == "string" and not CAPTURE_MODES[modeOverride]
        and outputByConnector(modeOverride) ~= nil then
        -- `start HDMI-A-1`: an explicit connector from IPC or a keybind.
        local id = nextRequest()
        setState("resolving")
        if id == requestId then
            return arm(modeOverride, "", nil)
        end
    end

    local mode = if type(modeOverride) == "string" and CAPTURE_MODES[modeOverride] then modeOverride else nil
    if mode == nil then
        local configured = confString("capture_target", "focused")
        mode = if CAPTURE_MODES[configured] then configured else "focused"
    end

    if mode == "fullscreen" then
        mode = "focused"
    end

    local origin = pendingOrigin
    pendingOrigin = nil
    local id = nextRequest()
    setState("resolving")

    if mode == "region" then
        selectRegion(id, "notify.region-cancelled", origin)
        return "selecting"
    end
    if origin ~= nil and (mode == "focused") then
        return arm(origin, "", origin)
    end
    if mode == "portal" then
        return arm("portal", "", origin)
    end
    if mode == "primary" then
        return arm(firstMonitorConnector(), "")
    end
    if mode == "monitor" then
        local monitor = noctalia.string.trim(confString("monitor", ""))
        if monitor ~= "" then
            return arm(monitor, "")
        end
    end
    resolveFocusedOutput(id)
    return "started"
end

local function requestStop()
    if recState == "armed" then
        return cancelArmed()
    end
    if recState == "idle" then
        return "not-recording"
    end
    if recState == "resolving" then
        nextRequest()
        setState("idle")
        notifyInfo("notify.cancelled")
        return "cancelled"
    end
    if recState == "stopping" then
        return "stopping"
    end
    if recState == "recording" then
        baseElapsedMs = currentElapsedMs()
    end
    if pid <= 0 then
        pid = readPid()
    end
    setState("stopping")
    log(`stopping recording (pid {pid})`)
    escalation(pid)
    return "stopping"
end

local function toggleRecording()
    if recState == "idle" then
        return begin(nil)
    end
    return requestStop()
end

local function togglePause()
    if recState == "recording" then
        if pid <= 0 then
            pid = readPid()
        end
        signal(pid, "USR2")
        baseElapsedMs = currentElapsedMs()
        setState("paused")
        notifyInfo("notify.paused")
        return "paused"
    end
    if recState == "paused" then
        if pid <= 0 then
            pid = readPid()
        end
        signal(pid, "USR2")
        startedAtMs = noctalia.nowMs()
        setState("recording")
        notifyInfo("notify.resumed")
        return "recording"
    end
    return "not-recording"
end

local function toggleAudio()
    soundOverride = not soundEnabled()
    publish()
    return if soundOverride then "sound" else "muted"
end

local function toggleMic()
    micOverride = not micEnabled()
    publish()
    return if micOverride then "microphone" else "mic-off"
end

local function openFolder()
    noctalia.runAsync({ "xdg-open", outputDirectory() })
    return "opened"
end

local function openLast()
    if lastFile == "" then
        return "empty"
    end
    noctalia.runAsync({ "xdg-open", lastFile })
    return "opened"
end

-- Open the editor for the last recording this session produced. The popout's Edit button
-- and `edit-last` reach this after the editor was closed.
local function editLast()
    if lastFile == "" then
        notifyInfo("notify.no-recording")
        return "empty"
    end
    local info = noctalia.fileInfo(lastFile)
    if info == nil or info.isDir then
        notifyError("notify.missing-recording", lastFile)
        return "missing"
    end
    openEditor(lastFile)
    return "opened"
end

local function statusJson()
    return noctalia.json.encode({
        state = recState,
        elapsed = elapsedSeconds,
        backend = backend,
        canvas = canvasLabel,
        lastFile = lastFile,
        error = lastError,
        audioSource = audioSource(),
        soundOn = soundEnabled(),
        micOn = micEnabled(),
        gpus = gpuSummary,
        caps = capsSummary,
        outputDir = outputDirectory(),
        position = confirmPosition,
        pid = pid,
    })
end

local function formatElapsed(seconds)
    local total = math.max(0, math.floor(seconds))
    local hours = math.floor(total / 3600)
    local minutes = math.floor((total % 3600) / 60)
    local rest = total % 60
    if hours > 0 then
        return string.format("%d:%02d:%02d", hours, minutes, rest)
    end
    return string.format("%d:%02d", minutes, rest)
end

-- ── Command dispatch ───────────────────────────────────────────────────────

local START_ACTIONS = {
    ["start"] = true,
    ["start-capture"] = true,
    ["start-fullscreen"] = true,
    ["start-region"] = true,
    ["start-portal"] = true,
    ["start-focused"] = true,
    -- `toggle` arms a recording while idle, and the control-center tile sends nothing else,
    -- so it carries the display it was clicked on.
    ["toggle"] = true,
}

local function handleAction(action, payload)
    if type(action) ~= "string" then
        return
    end
    local modeOverride = if type(payload) == "string" and payload ~= "" then payload else nil

    if action == "start" or action == "start-capture" then
        return begin(modeOverride)
    elseif action == "start-region" then
        return begin("region")
    elseif action == "start-portal" then
        return begin("portal")
    elseif action == "start-fullscreen" then
        return begin("fullscreen")
    elseif action == "start-focused" then
        return begin("focused")
    elseif action == "confirm" then
        return confirmStart()
    elseif action == "cancel" then
        return cancelArmed()
    elseif action == "reselect" then
        return reselectRegion()
    elseif action == "fullscreen" then
        return useFullScreen()
    elseif action == "cycle-output" or action == "next-output" then
        return cycleOutput()
    elseif action == "move-confirm" or action == "next-position" then
        return moveConfirm()
    elseif action == "stop" then
        return requestStop()
    elseif action == "toggle" then
        return toggleRecording()
    elseif action == "pause" then
        return togglePause()
    elseif action == "toggle-audio" then
        return toggleAudio()
    elseif action == "toggle-mic" or action == "toggle-microphone" then
        return toggleMic()
    elseif action == "open-folder" then
        return openFolder()
    elseif action == "open-last" then
        return openLast()
    elseif action == "edit-last" or action == "edit" then
        return editLast()
    elseif action == "status" then
        local json = statusJson()
        log(`status: {json}`)
        if recState == "recording" or recState == "paused" then
            local summary = `{tr("panel.recording")} {formatElapsed(elapsedSeconds)}`
            if backend ~= "" then
                summary = summary .. " · " .. backend
            end
            noctalia.notify(tr("panel.title"), summary)
        else
            noctalia.notify(tr("panel.title"), tr("widget.tap-to-record"))
        end
        return json
    end
    log(`unknown command '{action}'`)
end

local function normalizeEvent(event)
    local text = tostring(event or "")
    return (text:gsub("(%u)", function(char)
        return "-" .. char:lower()
    end))
end

-- ── Timers ─────────────────────────────────────────────────────────────────

function update()
    tick += 1

    if recState == "starting" then
        if pid <= 0 then
            pid = readPid()
        end
        local alive = isAlive(pid)
        local settled = tick - startTick >= PROBE_TICKS
        -- The probe window is a deadline, not a wait. Once the recorder has written its
        -- first bytes the recording is running, and saying so now is what puts the
        -- notification on screen at the start of the file instead of seconds into it.
        if alive and (settled or captureStarted()) then
            beginRecording()
        elseif not alive and (settled or pid > 0) then
            -- A pid that is already gone died inside the window; try the next candidate
            -- instead of idling out the rest of it.
            advanceCandidate()
        end
    elseif recState == "recording" or recState == "paused" then
        if tick % CHECK_TICKS == 0 then
            if pid <= 0 then
                pid = readPid()
            end
            if isAlive(pid) then
                local seconds = math.floor(currentElapsedMs() / 1000)
                if seconds ~= elapsedSeconds then
                    elapsedSeconds = seconds
                    publish()
                end
            else
                handleUnexpectedExit()
            end
        end
    elseif recState == "stopping" then
        if pid <= 0 then
            pid = readPid()
        end
        if not isAlive(pid) then
            refineBackend()
            finishStop()
        end
    end
end

-- ── Lifecycle ──────────────────────────────────────────────────────────────

function onIpc(event, payload)
    handleAction(normalizeEvent(event), payload)
end

function onConfigChanged()
    log("settings changed")
    soundOverride = nil
    micOverride = nil
    -- The setting wins over a position the Move control saved earlier, so changing it in
    -- the settings GUI always takes effect.
    local configured = configuredPosition()
    if configured ~= confirmSetting then
        confirmSetting = configured
        confirmPosition = configured
        saveConfirmPosition(configured)
        if recState == "armed" then
            applyConfirmPlacement()
        end
    end
    detectGpus()
    detectCapabilities()
    publish()
end

function onExit(_signal, reason)
    if recState == "idle" or recState == "armed" then
        return
    end
    log(`stopping capture on service exit ({tostring(reason)})`)
    if pid <= 0 then
        pid = readPid()
    end
    escalation(pid)
end

-- The pill, the tile and both panels drive the recorder through this channel.
noctalia.state.watch("command", function(command)
    local action = nil
    if type(command) == "table" then
        action = command.action
    elseif type(command) == "string" then
        action = command
    end
    -- A command's display belongs to that command only: clear it first, so a stop or a
    -- pause never leaves a stale monitor behind for the next recording.
    pendingOrigin = nil
    if type(action) == "string" and START_ACTIONS[normalizeEvent(action)]
        and type(command) == "table" and type(command.output) == "string"
        and command.output ~= "" then
        pendingOrigin = command.output
    end
    if type(action) == "string" then
        log(`command '{action}'`)
        handleAction(normalizeEvent(action), nil)
    end
end)

function onOutputsChanged()
    detectFirstMonitor()
    publish()
end

log("service loaded")
detectGpus()
detectCapabilities()
detectFirstMonitor()
publish()
