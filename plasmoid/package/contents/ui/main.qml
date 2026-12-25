import QtQuick
import QtQuick.Layouts
import org.kde.plasma.plasmoid
import org.kde.plasma.components as PlasmaComponents
import org.kde.plasma.plasma5support as Plasma5Support
import org.kde.kirigami as Kirigami

PlasmoidItem {
    id: root

    // Pin popup: when checked in FullRepresentation.qml, prevent the popup
    // from auto-closing on window deactivation. The setting persists in
    // Plasmoid.configuration.pinPopup; this binding wires it to the popup.
    hideOnWindowDeactivate: !Plasmoid.configuration.pinPopup


    // State: "offline", "idle", "recording", "transcribing", "streaming", "switching", "preparing", "diarize-ready", "diarizing", "meeting-ui-open", "meeting-recording"
    property string state: "offline"

    // ASR daemon execution provider — écrit par le daemon dans /dev/shm/.dictee_provider.
    // Valeurs : "cuda" (GPU actif) | "cpu" (fallback silencieux ! badge G rouge)
    //        | "cpu-forced" (DICTEE_FORCE_CPU=1) | "cpu-only" (pas de GPU/CUDA)
    //        | "" (daemon pas démarré)
    property string provider: ""

    property bool dicteeInstalled: true
    property bool dicteeConfigured: false
    property string lastTranscription: ""
    // Niveau audio micro (0.0 - 1.0)
    property real audioLevel: 0.0
    // Bandes de frequences (pour le mode spectre des barres)
    property var audioBands: []
    // Etat effectif (preview force recording)
    readonly property string effectiveState: Plasmoid.configuration.previewMode ? "recording" : state
    // No ASR engine running and popup closed: stop the fast polls, only look
    // every few seconds whether an engine (or a meeting) has started.
    readonly property bool dormant: effectiveState === "offline" && !expanded
    readonly property int dormantPollMs: 5000

    // Sensibilité active selon le style d'animation (contrôle la courbe de puissance)
    readonly property real activeSensitivity: {
        var style = Plasmoid.configuration.animationStyle || "bars"
        switch (style) {
        case "bars":     return Plasmoid.configuration.barSensitivity      || 2.0
        case "wave":     return Plasmoid.configuration.waveSensitivity     || 2.0
        case "pulse":    return Plasmoid.configuration.pulseSensitivity    || 2.0
        case "dots":     return Plasmoid.configuration.dotSensitivity      || 2.0
        case "waveform": return Plasmoid.configuration.waveformSensitivity || 2.0
        default:         return Plasmoid.configuration.audioSensitivity    || 2.0
        }
    }

    // Couleur des barres selon l'etat
    property color barColor: {
        switch (effectiveState) {
        case "recording":
            return Kirigami.Theme.highlightColor
        case "transcribing":
            return Kirigami.Theme.positiveTextColor
        case "streaming":
            return "#00BCD4"
        case "offline":
            return Kirigami.Theme.negativeTextColor
        case "idle":
            return Kirigami.Theme.textColor
        default:
            return Kirigami.Theme.textColor
        }
    }

    switchWidth: Kirigami.Units.gridUnit * 18
    switchHeight: Kirigami.Units.gridUnit * 12

    toolTipMainText: "Dictee"
    toolTipSubText: {
        var keySuffix = root.pttKey ? " • " + root.pttKey : ""
        switch (state) {
        case "offline":
            if (!root.dicteeInstalled) return i18n("Dictée not installed")
            if (!root.dicteeConfigured) return i18n("Dictée not configured — run dictee-setup")
            return i18n("Daemon stopped")
        case "idle":
            return i18n("Daemon active") + keySuffix
        case "recording":
            return i18n("Recording…") + keySuffix
        case "transcribing":
            return i18n("Transcribing…")
        case "streaming":
            return i18n("Dictating (live)…")
        case "switching":
            return i18n("Switching backend…")
        case "preparing":
            return i18n("Preparing…")
        case "diarize-ready":
            return i18n("Diarize ready") + keySuffix
        case "diarizing":
            return i18n("Diarizing…")
        default:
            return ""
        }
    }

    // DataSource pour les commandes ponctuelles (etat, actions)
    Plasma5Support.DataSource {
        id: executable
        engine: "executable"
        connectedSources: []
        onNewData: function(source, data) {
            var stdout = data["stdout"].trim()

            if (source === daemonCheckCmd) {
                // Check if dictee is installed and configured
                if (stdout === "not-installed") {
                    root.dicteeInstalled = false
                    root.dicteeConfigured = false
                    console.log("[dictee-plasmoid] daemonCheck: not-installed → offline")
                    root.state = "offline"
                } else if (stdout === "not-configured") {
                    root.dicteeInstalled = true
                    root.dicteeConfigured = false
                    console.log("[dictee-plasmoid] daemonCheck: not-configured → offline")
                    root.state = "offline"
                } else {
                    root.dicteeInstalled = true
                    root.dicteeConfigured = true
                    // Polling lent : offline/idle — jamais pendant recording/transcribing
                    if (stdout === "offline" && root.state !== "recording" && root.state !== "transcribing" && root.state !== "streaming" && root.state !== "switching" && root.state !== "preparing" && root.state !== "diarize-ready" && root.state !== "diarizing" && root.state !== "meeting-ui-open" && root.state !== "meeting-recording") {
                        console.log("[dictee-plasmoid] daemonCheck: OFFLINE (root.state=" + root.state + ")")
                        root.state = "offline"
                    } else if (stdout !== "offline" && root.state === "offline") {
                        console.log("[dictee-plasmoid] daemonCheck: was offline → idle")
                        root.state = "idle"
                    }
                }
            } else if (source.indexOf("/dev/shm/.dictee_state") !== -1) {
                if (source === root.stateCmd) root.stateCmd = ""
                // While dormant, "idle" may be a leftover of a dead engine:
                // only daemonCheckCmd can tell that one is running.
                if (stdout.length > 0 && !(root.dormant && stdout === "idle")) {
                    parseState(stdout)
                }
            } else if (source.indexOf("/dev/shm/.dictee_provider") !== -1) {
                // Provider trim (le daemon écrit sans \n mais robustesse).
                root.provider = stdout.trim()
            } else if (source === readConfCmd) {
                var parts = stdout.trim().split("|")
                if (parts.length >= 3) {
                    root.currentAsrBackend = parts[0] || "parakeet"
                    // Don't overwrite translate backend during grace period after user change
                    if (Date.now() - root.backendUserChangeTime > 3000) {
                        var tb = parts[1] || "trans"
                        var te = parts[2] || "google"
                        if (tb === "trans") {
                            root.currentTranslateBackend = te
                        } else {
                            root.currentTranslateBackend = tb
                        }
                    }
                }
                if (parts.length >= 4) {
                    root.currentAudioSource = parts[3] || ""
                }
                if (parts.length >= 5) {
                    root.currentLangTarget = parts[4] || "en"
                }
                if (parts.length >= 6) {
                    root.currentLangSource = parts[5] || "fr"
                }
                if (parts.length >= 7) {
                    root.audioContextEnabled = (parts[6] === "true")
                }
                if (parts.length >= 9) {
                    // OR between pp_normal and pp_translate (defaults: true)
                    var pp_st  = (parts[7] === "" ? "true" : parts[7])
                    var trpp_st = (parts[8] === "" ? "true" : parts[8])
                    root.shortTextEnabled = (pp_st === "true" || trpp_st === "true")
                }
                if (parts.length >= 10) {
                    root.llmPostprocessEnabled = (parts[9] === "true")
                }
                if (parts.length >= 11) {
                    root.pttKey = _pttLabel(parts[10] || "67")
                }
                if (parts.length >= 12) {
                    var q = (parts[11] || "fp32").toLowerCase()
                    root.currentParakeetQuant = (q === "int8") ? "int8" : "fp32"
                }
                if (parts.length >= 14) {
                    var wm = (parts[13] || "small")
                    root.currentWhisperModel =
                        (wm === "tiny" || wm === "medium") ? wm : "small"
                }
                if (parts.length >= 15) {
                    root.currentWhisperRustModel = parts[14] || "large-v3"
                }
                if (parts.length >= 16) {
                    // Absent key = v3 (the daemon's default)
                    root.currentParakeetModel =
                        ((parts[15] || "").toLowerCase() === "ultra") ? "ultra" : "v3"
                }
                if (parts.length >= 13) {
                    var fc = (parts[12] || "0").toLowerCase()
                    root.forceCpuActive = (fc === "1" || fc === "true" || fc === "yes")
                    // Auto-reset DICTEE_FORCE_CPU if the constraint forces a position
                    // and the conf disagrees — but never while the daemon is busy.
                    var _idleStates = ["idle", "offline"]
                    // gpuVramGbReady : empêche l'auto-reset tant que nvidia-smi
                    // n'a pas répondu (sinon hasGpu=false par défaut → décide
                    // faussement "pas de GPU" → force CPU au boot du plasmoid).
                    if (!root.forceCpuSensitive && _idleStates.indexOf(root.state) !== -1
                            && root.gpuVramGbReady) {
                        var _wantCpu = (root.forceCpuForcedPosition === "cpu")
                        var _currentCpu = (fc === "1" || fc === "true" || fc === "yes")
                        if (_wantCpu !== _currentCpu) {
                            executable.run("dictee-switch-backend force_cpu " + (_wantCpu ? "1" : "0"))
                        }
                    }
                }
            } else if (source === readGpuVramCmd) {
                // Parse "nvidia-smi memory.total" output: a single integer in MB,
                // or empty if no NVIDIA / nvidia-smi missing.
                var raw = stdout.trim()
                if (raw === "") {
                    root.gpuVramGb = 0.0
                } else {
                    var mb = parseInt(raw, 10)
                    root.gpuVramGb = isNaN(mb) ? 0.0 : Math.round(mb / 1024 * 10) / 10
                }
                // Flag pour le bloc d'auto-reset DICTEE_FORCE_CPU plus haut :
                // tant qu'on n'a pas vraiment lu nvidia-smi, on ne décide rien.
                root.gpuVramGbReady = true
            } else if (source.indexOf("dictee-translate-langs") !== -1) {
                var langs = stdout.trim()
                var newList = langs.length > 0 ? langs.split(",") : []
                // Only update if the list actually changed (avoids resetting combo scroll)
                if (JSON.stringify(newList) !== JSON.stringify(root.availableLangTarget)) {
                    root.availableLangTarget = newList
                }
            } else if (source === checkInstalledCmd) {
                var parts = stdout.trim().split("---")
                var asrList = parts[0].trim().split("\n").filter(function(s) { return s.length > 0 })
                if (asrList.length > 0) {
                    root.installedAsr = asrList
                }
                if (parts.length > 1) {
                    var trList = parts[1].trim().split("\n").filter(function(s) { return s.length > 0 })
                    if (trList.length > 0) {
                        root.installedTranslate = trList
                    }
                }
            } else if (source === listAudioSourcesCmd) {
                var lines = stdout.trim().split("\n").filter(function(s) { return s.length > 0 })
                var sources = []
                for (var i = 0; i < lines.length; i++) {
                    var p = lines[i].split("|")
                    if (p.length >= 3) {
                        sources.push({ value: p[0], icon: p[1], label: p[2] })
                    }
                }
                root.audioSourceList = sources
            } else if (source === micVolumeCmd) {
                // Parse "Volume: 0.50" or "Volume: 0.50 [MUTED]"
                var volMatch = stdout.match(/Volume:\s+(\d+\.?\d*)/)
                // Skip while the user is dragging the slider (don't fight them);
                // the periodic re-read otherwise keeps it synced with the system.
                if (volMatch && !root.micSliderActive) {
                    root.micVolume = parseFloat(volMatch[1])
                }
                root.micMuted = stdout.indexOf("[MUTED]") !== -1
            } else if (source === ltCheckCmd) {
                root.ltRunning = (stdout.trim() === "true")
            } else if (source === ollamaCheckCmd) {
                root.ollamaStatus = stdout.trim()  // "ok", "no-model", or "stopped"
            } else if (stdout.indexOf("DICTEE_DEBUG_ON") !== -1) {
                root.debugEnabled = true
                _dbg("debug enabled via DICTEE_DEBUG=true")
            } else if (source.indexOf("transcribe-client --last") !== -1) {
                if (stdout.length > 0) {
                    root.lastTranscription = stdout
                }
            } else if (source.indexOf("dictee-plasmoid.owner") !== -1) {
                // Claim response: "active" if we own the lockfile, "passive:<nonce>"
                // if another instance is currently master.
                var trimmed = stdout.trim()
                if (trimmed === "active") {
                    if (!root.isActive) {
                        _dbg("singleton: now ACTIVE (claimed ownership)")
                        root.isActive = true
                    }
                } else if (trimmed.indexOf("passive:") === 0) {
                    if (root.isActive) {
                        _dbg("singleton: now PASSIVE (owner=" + trimmed.substr(8, 12) + "...)")
                        root.isActive = false
                    }
                }
            }
            disconnectSource(source)
        }
        function run(cmd) {
            connectSource(cmd)
        }
    }

    // DataSource pour lire le niveau audio — ping-pong entre 2 sources
    Plasma5Support.DataSource {
        id: audioExec
        engine: "executable"
        connectedSources: []
        onNewData: function(source, data) {
            var output = data["stdout"].trim()
            if (output.length > 0) {
                var gate = Plasmoid.configuration.noiseGate || 0.0
                var parts = output.split(" ")
                if (parts.length > 1) {
                    var bands = []
                    var sum = 0
                    for (var i = 0; i < parts.length; i++) {
                        var v = parseFloat(parts[i])
                        if (!isNaN(v)) {
                            v = Math.min(1.0, v)
                            if (v < gate) v = 0.0
                            bands.push(v)
                            sum += v
                        }
                    }
                    if (bands.length > 0) {
                        root.audioBands = bands
                        root.audioLevel = sum / bands.length
                    }
                } else {
                    var level = parseFloat(output)
                    if (!isNaN(level)) {
                        level = Math.min(1.0, level)
                        if (level < gate) level = 0.0
                        root.audioLevel = level
                    }
                }
            }
            root.audioReadPending = false
            disconnectSource(source)
        }
    }

    // Ping-pong : 2 noms de source seulement, jamais d'accumulation
    property int audioSlot: 0
    property bool audioReadPending: false
    readonly property var audioCmds: [
        "cat /dev/shm/.dictee_audio_bands #A",
        "cat /dev/shm/.dictee_audio_bands #B"
    ]

    // Keep the mic slider live-synced with the system @DEFAULT_SOURCE@ level
    // while the popup is open, so an external change (meeting, system mixer,
    // dictee-setup) is reflected here too. Re-reads wpctl every 150 ms (light;
    // skipped onto the existing micVolume parse, which ignores it mid-drag).
    Timer {
        id: micVolTimer
        interval: 150
        running: root.expanded
        repeat: true
        onTriggered: executable.run(root.micVolumeCmd)
    }

    // Timer de lecture niveau audio (~12 fps)
    Timer {
        id: audioTimer
        interval: 80
        running: root.effectiveState === "recording" || root.effectiveState === "streaming" || root.expanded
        repeat: true
        onTriggered: {
            if (!root.audioReadPending) {
                root.audioReadPending = true
                root.audioSlot = 1 - root.audioSlot
                audioExec.connectSource(root.audioCmds[root.audioSlot])
            }
        }
        onRunningChanged: {
            if (!running) {
                root.audioLevel = 0.0
                root.audioBands = []
            }
        }
    }

    // Commande lente : vérifier si le daemon tourne (pour offline/idle)
    property string daemonCheckCmd: "bash -c 'command -v dictee >/dev/null 2>&1 || { echo not-installed; exit; }; conf=${XDG_CONFIG_HOME:-$HOME/.config}/dictee.conf; [ -f \"$conf\" ] || { echo not-configured; exit; }; grep -q ^DICTEE_SETUP_DONE=true \"$conf\" || { echo not-configured; exit; }; for s in dictee dictee-vosk dictee-whisper dictee-whisper-rust dictee-canary dictee-nemotron dictee-kyutai; do systemctl --user is-active $s 2>/dev/null | grep -qx active && echo idle && exit; done; echo offline'"

    // Current backend state (read from config)
    property string currentAsrBackend: "parakeet"
    property string currentTranslateBackend: "google"
    property var installedAsr: ["parakeet", "canary", "vosk", "whisper", "whisper-rust", "nemotron", "kyutai"]  // updated by checkInstalledCmd
    property var installedTranslate: ["google", "bing", "ollama", "libretranslate"]  // updated by checkInstalledCmd
    property real micVolume: 0.5  // microphone volume (0.0-1.5)
    property bool micMuted: false
    property bool micSliderActive: false  // user is dragging the mic slider — pause live re-read
    property string micVolumeCmd: "wpctl get-volume @DEFAULT_SOURCE@"
    property string activeButton: ""  // "dictate", "dictate-translate", or "diarize"
    property string currentLangSource: "fr"
    property string currentLangTarget: "en"
    property var availableLangTarget: []
    property real backendUserChangeTime: 0  // timestamp of last user-initiated backend change
    property string readConfCmd: "bash -c 'source \"${XDG_CONFIG_HOME:-$HOME/.config}/dictee.conf\" 2>/dev/null; echo \"$DICTEE_ASR_BACKEND|$DICTEE_TRANSLATE_BACKEND|$DICTEE_TRANS_ENGINE|$DICTEE_AUDIO_SOURCE|$DICTEE_LANG_TARGET|$DICTEE_LANG_SOURCE|$DICTEE_AUDIO_CONTEXT|$DICTEE_PP_SHORT_TEXT|$DICTEE_TRPP_SHORT_TEXT|$DICTEE_LLM_POSTPROCESS|$DICTEE_PTT_KEY|$DICTEE_PARAKEET_QUANT|$DICTEE_FORCE_CPU|$DICTEE_WHISPER_MODEL|$DICTEE_WHISPER_RUST_MODEL|$DICTEE_PARAKEET_MODEL\"'"
    property string pttKey: "F9"
    // Map evdev keycode (DICTEE_PTT_KEY) to a human label. Covers F1..F24 +
    // common keys; unknown codes fall back to "key{kc}". Mirrors the table
    // in dictee-tray.py:_PTT_KEY_LABELS — kept in sync manually.
    function _pttLabel(raw) {
        if (!raw) return "F9"
        var kc = parseInt(raw, 10)
        if (isNaN(kc)) return raw
        if (kc >= 59 && kc <= 68) return "F" + (kc - 58)        // F1..F10
        if (kc === 87) return "F11"
        if (kc === 88) return "F12"
        if (kc >= 183 && kc <= 194) return "F" + (kc - 170)     // F13..F24
        var named = { 1: "Esc", 14: "BackSpace", 28: "Enter", 57: "Space",
                      103: "Up", 105: "Left", 106: "Right", 108: "Down" }
        return named[kc] || ("key" + kc)
    }
    property string translateLangsCmd: "dictee-translate-langs"
    property bool audioContextEnabled: false
    property bool shortTextEnabled: true
    property bool llmPostprocessEnabled: false
    property string currentParakeetQuant: "fp32"  // "fp32" or "int8" — Parakeet model variant
    property string currentParakeetModel: "v3"    // "v3" or "ultra" — DICTEE_PARAKEET_MODEL
    // Whisper model sizes selected in dictee-setup (dictee.conf) — shown in
    // parentheses in the ASR combo (the combo picks the ENGINE only).
    property string currentWhisperModel: "small"
    property string currentWhisperRustModel: "large-v3"
    property bool forceCpuActive: false           // DICTEE_FORCE_CPU=1 → true
    // Total NVIDIA VRAM in GB (0.0 if no NVIDIA / nvidia-smi missing).
    // Probed once at startup; used by the Force CPU tooltip to compute the
    // right one of the 6 warning cases (same logic as dictee-setup.py
    // _refresh_force_cpu_warning and dictee-tray.py _force_cpu_warning).
    property real gpuVramGb: 0.0
    // Flag : true dès que readGpuVramCmd a répondu. Empêche le code
    // d'auto-reset DICTEE_FORCE_CPU de décider "pas de GPU" pendant la
    // fenêtre où la conf est déjà lue mais nvidia-smi pas encore — sinon
    // restart silencieux du daemon en CPU à chaque démarrage du plasmoid.
    property bool gpuVramGbReady: false

    // Compute Force CPU switch constraint from current backend + quant + GPU state.
    // Returns { sensitive: bool, forced: "cpu"|"gpu"|null, tooltip: string|null }.
    // Mirrors _force_cpu_constraint() in dictee-tray.py — keep in sync.
    function _forceCpuConstraint(backend, quant, vram) {
        var b = (backend || "parakeet").toLowerCase()
        var q = (quant || "fp32").toLowerCase()
        var hasGpu = (vram || 0) > 0

        if (b === "canary") {
            return {
                sensitive: false,
                forced: "gpu",
                tooltip: hasGpu
                    ? i18n("Canary requires NVIDIA GPU (encoder too heavy for CPU)")
                    : i18n("Canary requires NVIDIA GPU — none detected, transcription will fail")
            }
        }
        if (b === "whisper-rust") {
            return { sensitive: false, forced: "gpu",
                     tooltip: i18n("Whisper-Rust runs on GPU only (Vulkan, no CPU fallback)") }
        }
        if (b === "kyutai") {
            return {
                sensitive: false,
                forced: "gpu",
                tooltip: hasGpu
                    ? i18n("Kyutai requires NVIDIA GPU (no CPU mode)")
                    : i18n("Kyutai requires NVIDIA GPU — none detected, transcription will fail")
            }
        }
        if (b === "vosk") {
            return { sensitive: false, forced: "cpu",
                     tooltip: i18n("Vosk runs on CPU by design") }
        }
        if (b === "parakeet" && q === "int8") {
            return { sensitive: false, forced: "cpu",
                     tooltip: i18n("Parakeet INT8 is CPU-optimized (GPU is 5× slower)") }
        }
        if (!hasGpu) {
            return { sensitive: false, forced: "cpu",
                     tooltip: i18n("No NVIDIA GPU detected") }
        }
        return { sensitive: true, forced: null, tooltip: null }
    }

    // Computed constraint — updates automatically when backend/quant/VRAM change.
    readonly property var forceCpuConstraint: _forceCpuConstraint(root.currentAsrBackend, root.currentParakeetQuant, root.gpuVramGb)
    // Convenience properties consumed by FullRepresentation.qml
    readonly property bool forceCpuSensitive: forceCpuConstraint.sensitive
    readonly property string forceCpuForcedPosition: forceCpuConstraint.forced || ""
    readonly property string forceCpuConstrainedTooltip: forceCpuConstraint.tooltip || ""
    property string readGpuVramCmd: "bash -c \"nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -1 | tr -d ' '\""
    property string currentAudioSource: ""
    property var audioSourceList: []
    property string listAudioSourcesCmd: "dictee-audio-sources"
    property string checkInstalledCmd: "bash -c '" +
        "dd=${XDG_DATA_HOME:-$HOME/.local/share}/dictee; " +
        // Parakeet: "parakeet" when any model is there, plus one line per
        // model (v3 in tdt, Ultra in tdt-ultra) to grey out the other entries.
        "{ [ -d /usr/share/dictee/tdt ] || [ -d \"$dd/tdt\" ] || [ -d /usr/share/dictee/tdt-ultra ] || [ -d \"$dd/tdt-ultra\" ]; } && command -v transcribe-daemon >/dev/null 2>&1 && echo parakeet; " +
        "{ [ -d /usr/share/dictee/tdt ] || [ -d \"$dd/tdt\" ]; } && echo parakeet-v3; " +
        "{ [ -d /usr/share/dictee/tdt-ultra ] || [ -d \"$dd/tdt-ultra\" ]; } && echo parakeet-ultra; " +
        // Canary: Rust native (transcribe-daemon --canary), needs CUDA libs bundled
        // (CPU-only install is too slow in practice → hide Canary from the UI)
        "{ [ -d /usr/share/dictee/canary ] || [ -f \"$dd/canary/encoder-model.onnx\" ]; } " +
        "  && command -v transcribe-daemon >/dev/null 2>&1 " +
        "  && [ -f /usr/lib/dictee/libonnxruntime_providers_cuda.so ] " +
        "  && echo canary; " +
        "[ -d \"$dd/vosk-env/lib\" ] && echo vosk; " +
        "[ -d \"$dd/whisper-env/lib\" ] && echo whisper; " +
        // Whisper-Rust: shared transcribe-daemon (--whisper) + at least one ggml
        // model on disk (system or user dir). No venv — it's the Rust daemon.
        "{ ls /usr/share/dictee/whisper-rust/ggml-*.bin >/dev/null 2>&1 || ls \"$dd/whisper-rust\"/ggml-*.bin >/dev/null 2>&1; } && command -v transcribe-daemon >/dev/null 2>&1 && echo whisper-rust; " +
        "{ [ -d /usr/share/dictee/nemotron ] || [ -d \"$dd/nemotron\" ]; } && command -v transcribe-daemon >/dev/null 2>&1 && echo nemotron; " +
        // Kyutai: dedicated Rust daemon (transcribe-daemon-kyutai), GPU-only
        "{ [ -d /usr/share/dictee/kyutai ] || [ -f \"$dd/kyutai/model.safetensors\" ]; } && command -v transcribe-daemon-kyutai >/dev/null 2>&1 && echo kyutai; " +
        "echo ---; " +
        "command -v trans >/dev/null 2>&1 && echo google && echo bing; " +
        "command -v ollama >/dev/null 2>&1 && { m=$(. \"${XDG_CONFIG_HOME:-$HOME/.config}/dictee.conf\" 2>/dev/null; echo \"${DICTEE_OLLAMA_MODEL:-translategemma}\"); ollama list 2>/dev/null | grep -q \"${m%%:*}\" && echo ollama; }; " +
        "command -v docker >/dev/null 2>&1 && echo libretranslate'"

    property string lastTranslateBackendForLangs: ""
    property bool ltRunning: false
    // `docker inspect` requires the `docker` group. plasmashell inherits
    // the supplementary groups of the graphical login session — if the
    // user was added to docker after that login (install.sh, postinst,
    // wizard's pkexec usermod), the new group only takes effect at next
    // login. Without a bridge, the inspect call fails with permission
    // denied → echo false → the plasmoid shows LT as down even when the
    // container is running. `sg docker -c …` runs the command with docker
    // as primary group, no reboot needed; Arch dropped sg (#35) and ships
    // util-linux's newgrp, which takes -c. Same order as dictee's
    // _dotool_group_bridge. id -nG "$USER" reads /etc/group (persistent),
    // id -nG alone the groups this process actually has.
    property string ltCheckCmd: "bash -c '" +
        "q=\"docker inspect -f {{.State.Running}} dictee-libretranslate 2>/dev/null || echo false\"; " +
        "if id -nG 2>/dev/null | grep -qw docker; then bash -c \"$q\"; " +
        "elif ! id -nG \"$USER\" 2>/dev/null | grep -qw docker; then echo false; " +
        "elif command -v sg >/dev/null 2>&1; then sg docker -c \"$q\"; " +
        "elif newgrp --help 2>&1 | grep -q -- -c; then newgrp docker -c \"$q\"; " +
        "else echo false; fi'"
    // Ollama status: "ok" = running + model present, "no-model" = running but model missing, "stopped" = service down
    property string ollamaStatus: "ok"
    property string ollamaCheckCmd: "bash -c '" +
        "if ! curl -s --max-time 2 http://localhost:11434/api/tags >/dev/null 2>&1; then echo stopped; " +
        "else m=$(. \"${XDG_CONFIG_HOME:-$HOME/.config}/dictee.conf\" 2>/dev/null; echo \"${DICTEE_OLLAMA_MODEL:-translategemma}\"); " +
        "[[ \"$m\" == *:* ]] || m=\"${m}:latest\"; " +
        "if ollama list 2>/dev/null | awk \"NR>1{print \\$1}\" | grep -qx \"$m\"; then echo ok; else echo no-model; fi; fi'"
    function refreshBackends() {
        executable.run(readConfCmd)
        executable.run(checkInstalledCmd)
        executable.run(micVolumeCmd)
        executable.run(listAudioSourcesCmd)
        // VRAM only needs to be probed once (total VRAM doesn't change at runtime).
        // We probe on each refresh anyway — cheap (nvidia-smi <100 ms cached).
        executable.run(readGpuVramCmd)
        // Refresh translate langs (always — combo may be empty on first open)
        root.lastTranslateBackendForLangs = root.currentTranslateBackend
        executable.run(translateLangsCmd + " " + root.currentTranslateBackend)
        // Check translation backend status
        if (root.currentTranslateBackend === "libretranslate") {
            executable.run(ltCheckCmd)
        } else if (root.currentTranslateBackend === "ollama") {
            executable.run(ollamaCheckCmd)
        }
    }

    // State reader: one bash that waits for the file to differ from the known
    // state, instead of a new process on every tick. It looks every 100 ms with
    // builtins only (no fork) and gives up after `tries` looks, so it never
    // outlives plasmashell by more than a few seconds.
    // Four names take turns, because the executable engine hands back the old
    // answer to a name asked again within 10 ms. Never an endless counter: every
    // executable DataSource in plasmashell keeps each name it ever saw, and a new
    // one makes all of them rebuild their list, up to a 2 s freeze after hours.
    // `known` is part of the name, so a dropped reader whose name comes back
    // still waits for the right thing.
    property int stateTick: 0
    property string stateCmd: ""    // the running reader, "" when none
    function _stateCmd(known, tries) {
        // the state comes from a file: let nothing but a plain word reach the shell
        if (!/^[a-z-]+$/.test(known)) known = ""
        return "bash -c 'exec 9<> <(:); for ((i = 1; ; i++)); do s=; " +
               "{ read -r s < /dev/shm/.dictee_state; } 2>/dev/null; " +
               "[ -n \"$s\" ] && [ \"$s\" != \"$1\" ] && break; " +
               "[ $i -ge $2 ] && break; read -rt 0.1 -u 9; done; echo \"$s\"' " +
               "state \"" + known + "\" " + tries + " " + (stateTick = (stateTick + 1) % 4)
    }
    // The state changed some other way (engine check, safety timer, button):
    // the running reader waits on the old one, let the next tick start another.
    onStateChanged: stateCmd = ""

    // Provider polling — change rarement (1× au boot daemon), polled
    // dans daemonPollTimer (lent). Ping-pong A/B pour bust le cache DataSource.
    property int providerSlot: 0
    readonly property var providerCmds: [
        "cat /dev/shm/.dictee_provider 2>/dev/null #A",
        "cat /dev/shm/.dictee_provider 2>/dev/null #B"
    ]

    // Debug — reads DICTEE_DEBUG from config, logs to journalctl --user -u plasma-plasmashell
    property bool debugEnabled: false
    function _dbg(msg) {
        if (debugEnabled) console.log("[dictee-plasmoid] " + msg)
    }

    // Multi-instance guard — several dictee widgets on the same panel/desktop
    // race on dictee.conf writes and trigger duplicate daemon start/stop calls.
    // A lockfile with a freshness heartbeat elects one instance as "active";
    // others display a passive banner and disable their actions.
    property string instanceNonce: Date.now().toString(36) + "-" + Math.random().toString(36).substr(2, 10)
    property bool isActive: true
    property int ownerSlot: 0

    // Build a claim command. `force=true` is used by the "Take over anyway"
    // button to override a running master. The #A/#B tag forces a fresh
    // DataSource source name (engine caches by source string).
    function _ownerClaimCmd(force) {
        var tag = root.ownerSlot === 0 ? "#A" : "#B"
        var forceFlag = force ? "1" : "0"
        return "bash -c '" +
            "f=${XDG_RUNTIME_DIR:-/tmp}/dictee-plasmoid.owner; " +
            "nonce=\"" + root.instanceNonce + "\"; " +
            "force=" + forceFlag + "; " +
            "now=$(date +%s); " +
            "existing=\"\"; existing_ts=0; " +
            "if [ -f \"$f\" ]; then " +
            "  IFS=\"|\" read -r existing existing_ts < \"$f\" 2>/dev/null || true; " +
            "fi; " +
            "age=$((now - ${existing_ts:-0})); " +
            "if [ \"$force\" = \"1\" ] || [ -z \"$existing\" ] || [ \"$existing\" = \"$nonce\" ] || [ \"$age\" -gt 6 ]; then " +
            "  printf \"%s|%s\" \"$nonce\" \"$now\" > \"${f}.tmp\" && mv -f \"${f}.tmp\" \"$f\"; " +
            "  echo active; " +
            "else " +
            "  echo passive:\"$existing\"; " +
            "fi' " + tag
    }

    Timer {
        id: ownerTimer
        interval: 3000
        running: !root.dormant
        repeat: true
        triggeredOnStart: true
        onTriggered: {
            root.ownerSlot = 1 - root.ownerSlot
            executable.run(root._ownerClaimCmd(false))
        }
    }

    function parseState(output) {
        var newState = output.trim()
        if (newState === root.state || newState === "") return
        console.log("[dictee-plasmoid] parseState: " + root.state + " → " + newState)

        // Stop all safety timers on any transition
        transcribingTimer.stop()
        recordingTimer.stop()
        streamingTimer.stop()
        diarizingTimer.stop()
        switchingTimer.stop()
        preparingTimer.stop()
        diarizeReadyTimer.stop()

        if (newState === "cancelled") {
            root.activeButton = ""
            root.state = "idle"
            return
        }

        root.state = newState

        // Start safety timers for active states
        switch (newState) {
        case "recording":
            recordingTimer.restart()
            break
        case "transcribing":
            transcribingTimer.restart()
            break
        case "streaming":
            streamingTimer.restart()
            break
        case "diarizing":
            diarizingTimer.restart()
            break
        case "switching":
            switchingTimer.restart()
            break
        case "preparing":
            preparingTimer.restart()
            break
        case "diarize-ready":
            diarizeReadyTimer.restart()
            break
        case "idle":
            root.activeButton = ""
            break
        }
    }

    // Fast timer: keeps a state reader running (see _stateCmd) so the recording
    // animation reacts immediately to F9. (The idle 1000ms throttle added by
    // 578960b was reverted 2026-05-28: it lagged the animation start by ~1s and
    // is unrelated to the real #8 stutter fix, which is the keyboard rescan moved
    // off the hot path in dictee-ptt — a timing bug independent of CPU power.)
    Timer {
        id: fastPollTimer
        interval: 150
        running: !root.dormant
        repeat: true
        triggeredOnStart: true
        onTriggered: root.readState()
    }

    function readState() {
        if (root.stateCmd === "") {
            root.stateCmd = root._stateCmd(root.state, root.dormant ? 1 : 50)
            executable.run(root.stateCmd)
        }
    }

    // Timer lent : vérifie si le daemon est en ligne (toutes les N secondes)
    Timer {
        id: daemonPollTimer
        interval: root.dormant ? Math.max(root.dormantPollMs, Plasmoid.configuration.pollingInterval)
                               : Plasmoid.configuration.pollingInterval
        running: true
        repeat: true
        triggeredOnStart: true
        // Ticks since the last background refreshBackends().
        property int backendsTick: 0
        onTriggered: {
            if (root.dormant) {
                executable.run(daemonCheckCmd)
                // A meeting writes its state without any engine running.
                root.readState()
                return
            }
            // Provider polling embarqué ici (changement rare, slow poll OK).
            root.providerSlot = 1 - root.providerSlot
            executable.run(root.providerCmds[root.providerSlot])
            executable.run(daemonCheckCmd)
            // refreshBackends() fans out to seven external commands — wpctl,
            // two dictee scripts, nvidia-smi, plus `sg docker … docker inspect`
            // or an `ollama list`. At the 1.5 s default that is ~400 000
            // processes a day, for values read only by FullRepresentation,
            // i.e. only while the popup is open (and total VRAM, which cannot
            // change at all). onExpandedChanged already refreshes on open, so
            // poll at full rate while expanded and keep a ~30 s background pass
            // so a backend started meanwhile is still noticed.
            var every = Math.max(1, Math.round(30000 / Math.max(1, interval)))
            if (root.expanded || ++backendsTick >= every) {
                backendsTick = 0
                refreshBackends()
            }
        }
    }

    // Timer pour l'etat transcribing (temporaire, 8s max)
    Timer {
        id: transcribingTimer
        interval: 8000
        running: false
        repeat: false
        onTriggered: {
            if (root.state === "transcribing") {
                root.state = "idle"
            }
        }
    }

    // Timer de sécurité pour recording (60s max — si le script crash)
    Timer {
        id: recordingTimer
        interval: 60000
        running: false
        repeat: false
        onTriggered: {
            if (root.state === "recording") {
                _dbg("TIMEOUT: recording 60s — forcing idle")
                root.state = "idle"
            }
        }
    }

    // Timer de sécurité pour diarizing (120s max — si dictee-transcribe crash)
    Timer {
        id: diarizingTimer
        interval: 120000
        running: false
        repeat: false
        onTriggered: {
            if (root.state === "diarizing") {
                _dbg("TIMEOUT: diarizing 120s — cancelling")
                executable.run("dictee --cancel")
            }
        }
    }

    // Timer de sécurité pour switching (15s max — si dictee-switch-backend crash)
    Timer {
        id: switchingTimer
        interval: 15000
        running: false
        repeat: false
        onTriggered: {
            if (root.state === "switching") {
                _dbg("TIMEOUT: switching 15s — forcing offline")
                root.state = "offline"
            }
        }
    }

    // Timer de sécurité pour preparing (30s max)
    Timer {
        id: preparingTimer
        interval: 30000
        running: false
        repeat: false
        onTriggered: {
            if (root.state === "preparing") {
                _dbg("TIMEOUT: preparing 30s — cancelling")
                executable.run("dictee --cancel")
            }
        }
    }

    // Timer de sécurité pour diarize-ready (120s max — user forgot?)
    Timer {
        id: diarizeReadyTimer
        interval: 120000
        running: false
        repeat: false
        onTriggered: {
            if (root.state === "diarize-ready") {
                _dbg("TIMEOUT: diarize-ready 120s — cancelling")
                executable.run("dictee --cancel")
            }
        }
    }

    // Timer de sécurité pour streaming (3600s max — session live oubliée)
    Timer {
        id: streamingTimer
        interval: 3600000
        running: false
        repeat: false
        onTriggered: {
            if (root.state === "streaming") {
                _dbg("TIMEOUT: streaming 3600s — forcing idle")
                root.state = "idle"
            }
        }
    }

    compactRepresentation: CompactRepresentation {
        state: root.effectiveState
        // barColor calculated locally in the compact using its
        // Complementary palette (panel-aware contrast).
        audioLevel: root.audioLevel
        audioBands: root.audioBands
        sensitivity: root.activeSensitivity
        isActive: root.isActive
        provider: root.provider
    }

    fullRepresentation: FullRepresentation {
        state: root.state
        provider: root.provider
        dicteeInstalled: root.dicteeInstalled
        dicteeConfigured: root.dicteeConfigured
        barColor: root.barColor
        lastTranscription: root.lastTranscription
        isActive: root.isActive
        onActionRequested: function(action) {
            handleAction(action)
        }
    }

    function handleAction(action) {
        _dbg("action: " + action + " (state=" + root.state + ")")

        switch (action) {
        case "dictate":
            // Close popup so dotool keystrokes land on the previously focused
            // editor. Auto-pin via activeButton was tried (commit 62016a4) on
            // the assumption that animation-speech-ctl would steal back the
            // window activation — but its window has set_accept_focus(False)
            // + KeyboardMode.NONE and never steals it. Reverted to the
            // pre-62016a4 explicit close. Proper focus-restore (KWin Scripting
            // on Wayland + xdotool on X11) deferred to v1.4.
            if ((root.state === "recording" || root.state === "streaming") && !Plasmoid.configuration.pinPopup)
                root.expanded = false
            executable.run(root.activeButton === "diarize" ? "dictee --diarize" : "dictee")
            break
        case "dictate-translate":
            if ((root.state === "recording" || root.state === "streaming") && !Plasmoid.configuration.pinPopup)
                root.expanded = false
            executable.run("dictee --translate")
            break
        case "diarize-prepare":
            executable.run("dictee-switch-backend diarize true")
            break
        case "cancel":
            executable.run("dictee --cancel")
            break
        case "start-daemon":
            executable.run("bash -c '" +
                "conf=${XDG_CONFIG_HOME:-$HOME/.config}/dictee.conf; " +
                "svc=dictee; " +
                "if [ -f \"$conf\" ]; then " +
                "  b=$(grep ^DICTEE_ASR_BACKEND= \"$conf\" | cut -d= -f2); " +
                "  case $b in vosk) svc=dictee-vosk;; whisper) svc=dictee-whisper;; whisper-rust) svc=dictee-whisper-rust;; canary) svc=dictee-canary;; nemotron) svc=dictee-nemotron;; kyutai) svc=dictee-kyutai;; esac; " +
                "fi; " +
                "systemctl --user enable --now $svc; echo idle > /dev/shm/.dictee_state'")
            break
        case "stop-daemon":
            executable.run("bash -c 'echo offline > /dev/shm/.dictee_state; for s in dictee dictee-vosk dictee-whisper dictee-whisper-rust dictee-canary dictee-nemotron dictee-kyutai; do systemctl --user disable --now $s 2>/dev/null; systemctl --user reset-failed $s 2>/dev/null; done'")
            break
        case "reset": {
            var svcMap = { "parakeet": "dictee", "vosk": "dictee-vosk", "whisper": "dictee-whisper", "whisper-rust": "dictee-whisper-rust", "canary": "dictee-canary", "nemotron": "dictee-nemotron", "kyutai": "dictee-kyutai" }
            var svc = svcMap[root.currentAsrBackend] || "dictee"
            executable.run("dictee-reset " + svc)
            root.activeButton = ""
            break
        }
        case "meeting-live":
            executable.run("dictee-meeting-live")
            break
        case "cheatsheet":
            executable.run("dictee-cheatsheet --toggle")
            break
        case "transcribe-file":
            executable.run("env QT_QPA_PLATFORMTHEME=kde dictee-transcribe")
            break
        case "setup":
            if (root.dicteeConfigured) {
                executable.run("env QT_QPA_PLATFORMTHEME=kde dictee-setup")
            } else {
                executable.run("env QT_QPA_PLATFORMTHEME=kde dictee-setup --wizard")
            }
            break
        case "take-over":
            root.ownerSlot = 1 - root.ownerSlot
            executable.run(root._ownerClaimCmd(true))
            break
        }
    }

    function preStartAudioDaemon() {
        var cmd = "dictee-plasmoid-level"
        var style = Plasmoid.configuration.animationStyle || "bars"
        if (style === "bars") {
            cmd += " " + Plasmoid.configuration.barCount
        } else if (style === "waveform") {
            cmd += " " + Plasmoid.configuration.waveformBars
        }
        if (root.currentAudioSource) {
            cmd += " " + root.currentAudioSource
        }
        executable.run(cmd)
    }

    onCurrentTranslateBackendChanged: {
        // Refresh available target languages when translation backend changes
        executable.run(translateLangsCmd + " " + root.currentTranslateBackend)
    }

    onCurrentAudioSourceChanged: {
        // Relancer le daemon level avec la nouvelle source (stop + délai + start)
        executable.run("bash -c 'dictee-plasmoid-level stop; sleep 0.3; " +
            "dictee-plasmoid-level " +
            (function() {
                var style = Plasmoid.configuration.animationStyle || "bars"
                var bars = (style === "waveform") ? Plasmoid.configuration.waveformBars : Plasmoid.configuration.barCount
                return bars + (root.currentAudioSource ? " " + root.currentAudioSource : "")
            })() + "'")
    }

    // Refresh config when popup opens (catches changes from dictee-setup Apply)
    // Lance le daemon level uniquement quand expanded ou recording (économise
    // ~18% CPU baseline + parec capture continu sur CPU faible)
    onExpandedChanged: {
        if (expanded) {
            daemonPollTimer.restart()
            refreshBackends()
            preStartAudioDaemon()
        } else if (root.effectiveState !== "recording" && root.effectiveState !== "transcribing" && root.effectiveState !== "streaming") {
            executable.run("dictee-plasmoid-level stop")
        }
    }

    onEffectiveStateChanged: {
        if (effectiveState === "recording" || effectiveState === "transcribing" || effectiveState === "streaming") {
            preStartAudioDaemon()
        } else if (!root.expanded) {
            executable.run("dictee-plasmoid-level stop")
        }
    }

    // Load debug flag — daemon level lancé à la demande via onExpandedChanged/onEffectiveStateChanged
    Component.onCompleted: {
        // Clear a level daemon left over from a previous plasmashell. It is
        // only ever stopped from a QML signal, and none of them fires when the
        // process hosting them dies (crash, restart, logout): onDestruction
        // cannot run a command through a DataSource that is being destroyed
        // with it. On a fresh load no signal fires either, since nothing
        // *changes* — so without this the daemon and its microphone capture
        // survive indefinitely (observed: 21 h). Skipped in preview mode,
        // whose state is pinned to "recording" and would never restart it.
        if (root.effectiveState !== "recording") {
            executable.run("dictee-plasmoid-level stop")
        }
        executable.run("bash -c 'grep -q \"^DICTEE_DEBUG=true\" \"${XDG_CONFIG_HOME:-$HOME/.config}/dictee.conf\" 2>/dev/null && echo DICTEE_DEBUG_ON'")
        refreshBackends()
    }

    Component.onDestruction: {
        executable.run("dictee-plasmoid-level stop")
    }
}
