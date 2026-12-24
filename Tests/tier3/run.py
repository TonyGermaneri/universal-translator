#!/usr/bin/env python3
"""Tier 3: the built app, live. Each test launches build/Universal Translator.app with test hooks (isolated
settings, debug log, audio from a file or a tapped process) and checks what it did, so these are the end-to-end
checks behind the macOS 15 port and the Dock icon.

  first_run_gate   macOS 15, no models: listening refuses and names the downloads (no Apple fallback)
  dock             in the Dock by default; with "menu bar only", only while Settings or the transcript is open
  overlay_display  a position saved on a display (as a drag saves it) puts the captions there, on each display
  overlay_grip     hovering over the captions shows the move grip; it leaves with the pointer; none when locked
                   (moves the mouse pointer, and puts it back)
  model_import     hand-downloaded models (copies of the real ones) are checked and installed; a corrupt one isn't
  diagnostics      listening diagnostics: a file of the app's decisions (turn ends, restarts, input level), no words
  sloppy_two_way   the messy meeting through two-way captions: each part in its own language, each speaker heard
                   (limits in SLOPPY_TWO_WAY)
  second_listening  the sloppy two-way meeting with the second listening pass (Whisper re-hearing each finished
                   sentence): every sentence re-heard, more of each speaker recognized (limits in SECOND_LISTENING)
  sloppy_scoring   evaluate.py --sloppy's messy meeting and its per-layer scoring (no app)
  mixed_scoring    evaluate.py --mixed's scoring of two-way speech on a made-up log (no app)
  two_way          two-way captions (the setting, Japanese and Korean ⇄ English): the languages alternating, each part
                   heard in its own language, each language's sentences captioned in the other (limits in TWO_WAY)
  engine_llamacpp  Nemotron + Silero VAD + Smart Turn + Hy-MT2 1.8B (llama.cpp), scripts/evaluate.py's passages
  engine_mlx       the same with Hy-MT2 1.8B on MLX
  to_english_llamacpp  Japanese, Chinese and Korean speech (Kyoko, Tingting, Meijia, Yuna) to English captions on llama.cpp:
                   recognition error, chrF against the reference English, caption lag (limits in TO_ENGLISH)
  to_english_mlx   the same on MLX
  second_pass      Japanese speech with the Hy-MT2 7B second pass: captions revised, English no worse than before
  memory_release   after Stop Listening the translation models are freed (UT_IDLE_RELEASE shortens the 90 s)
  memory_pressure  macOS memory pressure while listening frees the 7B; captions go on with the 1.8B
  memory_squeeze   the same with real pressure: memory taken from macOS until it warns (only with --squeeze: the
                   Mac swaps for a few seconds)
  memory_reconfigure  Settings changed while listening free the models the new choices don't use
  memory_pressure_reenable  turning the 7B back on under pressure doesn't load it
  system_audio     a tapped process (UT_TAP_PID), launched with `open` so the app asks for its own permission
  mic              the real microphone hearing speech the Mac says aloud (only with --speaker: it plays out loud)

usage: Tests/tier3/run.py [--only NAME ...] [--speaker] [--squeeze] [--quick] [--keep DIR]
  --quick   two passages per engine instead of four; for to_english one per language instead of two
Build first (scripts/build-app.sh). Needs the models downloaded; a test that can't run says why and counts as a skip,
listed at the end. One run at a time: it refuses to start while any copy of the app is running.
"""
import argparse
import collections
import importlib.util
import json
import os
import platform
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
APP = os.path.join(ROOT, "build", "Universal Translator.app")
BIN = os.path.join(APP, "Contents", "MacOS", "UniversalTranslator")
SUITE = "ut.tier3"
MODELS = os.path.expanduser("~/Library/Application Support/Universal Translator/Models")
# Local names from LocalModels.swift (the files or folders isDownloaded checks).
NEEDED = {
    "Nemotron (Latin)": "nemotron-asr-latin-560ms",
    "Silero VAD": "silero-vad-unified-v6.0.0.mlmodelc",
    "Smart Turn": "smart_turn.mlmodelc",
}
LIVE = {"llamaCpp": ("Hy-MT2 1.8B", "Hy-MT2-1.8B-Q4_K_M.gguf"), "mlx": ("Hy-MT2 1.8B (MLX)", "hy-mt2-1.8b-8bit-mlx")}
# The model id each engine's runner logs its generations under ("LLM <id> ...").
LIVE_ID = {"llamaCpp": "hy-mt2-1.8b-q4", "mlx": "hy-mt2-1.8b-mlx-8bit"}

spec = importlib.util.spec_from_file_location("evaluate", os.path.join(ROOT, "scripts", "evaluate.py"))
evaluate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(evaluate)


class Skip(Exception):
    pass


def macos_major():
    return int(platform.mac_ver()[0].split(".")[0])


def settings(**fields):
    """Isolated settings (UT_DEFAULTS_SUITE) on top of the app's defaults."""
    s = {"hasCompletedFirstRun": True, "targetLanguage": "ja", "sourceLocale": "en-US", "recognizer": "nemotron",
         "translation": {"backend": "localLLM", "revision": "off", "localEngine": "llamaCpp"}}
    s.update(fields)
    subprocess.run(["defaults", "delete", SUITE], capture_output=True)
    subprocess.run(["defaults", "import", SUITE, "-"], input=plistlib.dumps({"settings.v1": json.dumps(s).encode()}),
                   check=True)


def quit_app():
    subprocess.run(["pkill", "-x", "UniversalTranslator"], capture_output=True)
    for _ in range(50):
        if subprocess.run(["pgrep", "-x", "UniversalTranslator"], capture_output=True).returncode != 0:
            return
        time.sleep(0.1)


def launch(env, via_open=False):
    """The app with test hooks. `open` makes the app responsible for its own permissions; run directly, it borrows
    the terminal's (fine for the microphone, but macOS refuses system-audio recording to most terminals)."""
    env = dict(env, UT_DEFAULTS_SUITE=SUITE)
    if via_open:
        # An app started by `open` runs from /, so a relative path in its environment points nowhere: seen
        # 2026-11-13, `--keep .build/x` left system_audio's log unwritten and the test reported nothing heard.
        relative = [f"{k}={v}" for k, v in env.items() if "/" in v and not os.path.isabs(v)]
        if relative:
            raise ValueError(f"relative paths for an app started with open: {', '.join(relative)}")
        args = ["open", "-n"]
        for k, v in env.items():
            args += ["--env", f"{k}={v}"]
        subprocess.run(args + [APP], check=True)
    else:
        subprocess.Popen([BIN], env=dict(os.environ, **env), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def wait_for(path, pattern, timeout):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if os.path.exists(path) and re.search(pattern, open(path, encoding="utf-8").read()):
            return True
        time.sleep(0.3)
    return False


def say(text, out=None):
    subprocess.run(["say", "-r", "160"] + (["-o", out] if out else []) + [text], check=True)


def sentences(log):
    return [json.loads(m) for m in re.findall(r"\] SENTENCE (\{.*\})", log)]


def stalled_at(passage_text, log, locale="en-US"):
    """None if the recognized text reaches the passage's last words (last four characters in Japanese or Chinese,
    in the second half of what was heard); otherwise the last log time, in seconds. Seen 2026-10-23: a llama.cpp run
    that stopped logging mid-passage (no crash), which otherwise only shows as a high word error rate."""
    def units(text):
        if locale.split("-")[0] in ("ja", "zh"):
            return list(evaluate.normalize_chars(locale, text))
        return evaluate.korean_words(text) if locale.startswith("ko") else evaluate.normalize_words(text)
    n = 4 if locale.split("-")[0] in ("ja", "zh") else 3
    end = units(passage_text)[-n:]
    heard = units(" ".join(s["source"] for s in sentences(log)))
    if any(heard[i:i + n] == end for i in range(len(heard) // 2, len(heard))):
        return None
    times = re.findall(r"^\[ *([\d.]+)\]", log, re.M)
    return float(times[-1]) if times else 0.0


def stalled_run(logs, p, text, log, locale="en-US"):
    """An evaluate.py passage that stalled: its end wasn't heard *and* evaluate.py sampled the app because its log
    had gone quiet for 10 s. The last log time, or None. Seen 2026-10-25: Japanese recognized as Chinese never
    reaches the passage's last words though the app kept working; that's for the recognition limits to judge."""
    stall = stalled_at(text, log, locale)
    return stall if stall is not None and os.path.exists(os.path.join(logs, f"{p}.sample.txt")) else None


def require_models(*names):
    missing = [n for n, local in names if not os.path.exists(os.path.join(MODELS, local))]
    if missing:
        raise Skip("not downloaded: " + ", ".join(missing))


# ------------------------------------------------------------------------------------------------------ tests

def test_first_run_gate(work, args):
    if macos_major() >= 26:
        raise Skip("macOS 26 falls back to Apple's engines; the gate is for earlier systems")
    settings()
    log, audio = os.path.join(work, "gate.log"), os.path.join(work, "hello.aiff")
    say("Good morning everyone.", audio)
    empty = tempfile.mkdtemp(dir=work)
    launch({"UT_MODELS_DIR": empty, "UT_AUDIO_FILE": audio, "UT_DEBUG_LOG": log, "UT_AUTOSTART": "1"})
    ok = wait_for(log, r"START failed", 20)
    quit_app()
    text = open(log, encoding="utf-8").read() if os.path.exists(log) else ""
    assert ok, "listening didn't fail without models (it should refuse, not fall back)"
    for part in ("Download NVIDIA Nemotron Speech", "Hy-MT2 1.8B", "Settings → General", "macOS 26"):
        assert part in text, f"the error doesn't mention {part!r}: {text.strip()[-300:]}"
    assert "RECOGNIZER" not in text, "a recognizer started anyway"
    return "refused, naming both models"


def test_dock(work, args):
    def app_type():
        time.sleep(3)
        pid = subprocess.run(["pgrep", "-nx", "UniversalTranslator"], capture_output=True, text=True).stdout.strip()
        out = subprocess.run(["lsappinfo", "info", "-only", "ApplicationType", pid], capture_output=True, text=True).stdout
        quit_app()
        return out.rsplit("=", 1)[-1].strip().strip('"')
    results = {}
    for name, extra, menu_bar_only in (("default", {}, False), ("menu bar only", {}, True),
                                       ("menu bar only + settings", {"UT_OPEN": "settings"}, True),
                                       ("menu bar only + transcript", {"UT_OPEN": "transcript"}, True)):
        settings(menuBarOnly=menu_bar_only)
        launch(extra)
        results[name] = app_type()
    expected = {"default": "Foreground", "menu bar only": "UIElement", "menu bar only + settings": "Foreground",
                "menu bar only + transcript": "Foreground"}
    assert results == expected, f"got {results}, expected {expected}"
    return "in the Dock by default; menu bar only hides it until a window opens"


def test_model_import(work, args):
    """A hand-downloaded model (copies of the real downloads) is checked and installed by the app; a corrupted copy
    is refused and leaves nothing behind."""
    require_models(("Silero VAD", NEEDED["Silero VAD"]), LIVE["llamaCpp"])
    settings()
    results = []
    for label, model_id, local, corrupt in (("Silero VAD folder", "silero-vad-v6", NEEDED["Silero VAD"], False),
                                            ("Hy-MT2 1.8B file", "hy-mt2-1.8b-q4", LIVE["llamaCpp"][1], False),
                                            ("corrupted Silero VAD", "silero-vad-v6", NEEDED["Silero VAD"], True)):
        source = os.path.join(work, f"download-{len(results)}", local)
        os.makedirs(os.path.dirname(source))
        subprocess.run(["cp", "-cR", os.path.join(MODELS, local), source], check=True)  # APFS clone: instant
        if corrupt:
            with open(os.path.join(source, "weights", "weight.bin"), "ab") as f:
                f.write(b"\0")
        models, log = tempfile.mkdtemp(dir=work), os.path.join(work, f"import-{len(results)}.log")
        launch({"UT_MODELS_DIR": models, "UT_IMPORT_MODEL": f"{model_id}={source}", "UT_DEBUG_LOG": log})
        done = wait_for(log, rf"IMPORT {model_id} (ok|failed)", 60)
        quit_app()
        text = open(log, encoding="utf-8").read() if os.path.exists(log) else ""
        assert done, f"{label}: the app didn't finish the import"
        installed = os.path.exists(os.path.join(models, local))
        if corrupt:
            assert "failed" in text and "weights/weight.bin doesn't match its checksum" in text, f"{label}: {text.strip()}"
            assert not installed, f"{label}: installed anyway"
        else:
            assert f"IMPORT {model_id} ok" in text, f"{label}: {text.strip()}"
            assert installed, f"{label}: not in the models folder"
        results.append(label)
    return "imported " + ", ".join(results[:2]) + "; refused the corrupted copy"


def geometry(pid=None):
    out = subprocess.run(["swift", os.path.join(ROOT, "Tests", "tier3", "geometry.swift")] + ([str(pid)] if pid else []),
                         capture_output=True, text=True, check=True).stdout
    return json.loads(out)


def test_overlay_display(work, args):
    """A position saved on a display (as a drop saves it) puts the overlay on that display: each attached one."""
    screens = geometry()["screens"]
    placed = []
    for screen in screens[:2]:
        # First run shows sample captions to measure (and opens Settings, a layer-0 window).
        settings(hasCompletedFirstRun=False,
                 overlay={"anchor": "custom", "customX": 0.5, "customY": 0.5, "screenMode": "specific",
                          "screenName": screen["name"]})
        launch({})
        time.sleep(3)
        pid = subprocess.run(["pgrep", "-nx", "UniversalTranslator"], capture_output=True, text=True).stdout.strip()
        windows = geometry(pid)["windows"]
        quit_app()
        # The overlay panel, at whatever level the settings give it; Settings is layer 0, the menu bar icon 25.
        panel = [w for w in windows if w["onscreen"] and w["layer"] not in (0, 25) and w["w"] > 100]
        assert panel, f"no overlay on screen for {screen['name']}: {windows}"
        w = max(panel, key=lambda w: w["w"])
        cx = w["x"] + w["w"] / 2
        slack = 24
        assert screen["x"] - slack <= w["x"] and w["x"] + w["w"] <= screen["x"] + screen["w"] + slack \
            and screen["y"] - slack <= w["y"] and w["y"] + w["h"] <= screen["y"] + screen["h"] + slack, \
            f"overlay {w} isn't on {screen['name']} {screen}"
        assert abs(cx - (screen["x"] + screen["w"] / 2)) <= 0.05 * screen["w"], \
            f"overlay isn't centered on {screen['name']}: center {cx:.0f}, display {screen}"
        placed.append(f"{screen['name']} (at {w['x']:.0f},{w['y']:.0f})")
    detail = "placed on " + " and ".join(placed)
    return detail + ("" if len(screens) > 1 else " (only one display attached: the second-display case didn't run)")


def mouse(x=None, y=None):
    """Where the pointer is (and moves it to x, y first if given), in the same coordinates as geometry()."""
    cmd = ["swift", os.path.join(ROOT, "Tests", "tier3", "mouse.swift")] + ([str(x), str(y)] if x is not None else [])
    return [float(v) for v in subprocess.run(cmd, capture_output=True, text=True, check=True).stdout.split()]


def test_overlay_grip(work, args):
    """Hovering over the captions shows the move grip on their top edge; it goes when the pointer leaves, and never
    shows with the position locked. (Moves the mouse pointer, and puts it back.)"""
    def windows_with(**fields):
        # First run shows sample captions (and opens Settings, a layer-0 window).
        settings(hasCompletedFirstRun=False, overlay=fields)
        launch({})
        time.sleep(3)
        pid = subprocess.run(["pgrep", "-nx", "UniversalTranslator"], capture_output=True, text=True).stdout.strip()
        return pid
    def overlay_and_grip(pid):
        wins = [w for w in geometry(pid)["windows"] if w["onscreen"] and w["layer"] not in (0, 25)]
        captions = max(wins, key=lambda w: w["w"], default=None)
        grips = [w for w in wins if abs(w["w"] - 92) < 3 and abs(w["h"] - 26) < 3]
        return captions, (grips[0] if grips else None)
    home = mouse()
    try:
        pid = windows_with()
        captions, _ = overlay_and_grip(pid)
        assert captions, "no sample captions on screen"
        mouse(captions["x"] + captions["w"] / 2, captions["y"] + captions["h"] / 2)
        time.sleep(0.8)
        _, grip = overlay_and_grip(pid)
        assert grip, "hovering over the captions didn't show the grip"
        assert abs((grip["x"] + grip["w"] / 2) - (captions["x"] + captions["w"] / 2)) <= 4, f"grip {grip} not centered on {captions}"
        assert abs((grip["y"] + grip["h"] / 2) - captions["y"]) <= 4 or grip["y"] >= captions["y"], \
            f"grip {grip} isn't on the captions' top edge {captions}"
        mouse(captions["x"] + 5, max(0, captions["y"] - 300))   # well away from both
        time.sleep(1.5)
        _, grip = overlay_and_grip(pid)
        assert not grip, "the grip stayed after the pointer left"
        quit_app()

        pid = windows_with(lockPosition=True)
        captions, _ = overlay_and_grip(pid)
        assert captions, "no sample captions on screen (locked run)"
        mouse(captions["x"] + captions["w"] / 2, captions["y"] + captions["h"] / 2)
        time.sleep(0.8)
        _, grip = overlay_and_grip(pid)
        assert not grip, "the grip showed with the position locked"
    finally:
        quit_app()
        mouse(*home)
    return "grip on hover, gone after leaving, none when locked"


def test_reading_aid(work, args):
    """Reading aids on the sample captions: furigana (Japanese), pinyin and zhuyin (Chinese) under the characters, on the
    translation line and on the original-speech line, which get taller by about the readings' size; Traditional
    characters in place of Simplified, which changes the text but not the height."""
    def panel_height(log, **fields):
        # First run shows sample captions (and opens Settings, a layer-0 window).
        settings(hasCompletedFirstRun=False, **fields)
        launch({"UT_DEBUG_LOG": log})
        time.sleep(3)
        pid = subprocess.run(["pgrep", "-nx", "UniversalTranslator"], capture_output=True, text=True).stdout.strip()
        wins = [w for w in geometry(pid)["windows"] if w["onscreen"] and w["layer"] not in (0, 25) and w["w"] > 100]
        quit_app()
        assert wins, f"no sample captions on screen: {fields}"
        return max(wins, key=lambda w: w["w"])["h"]
    font = 34   # the default caption size; the original speech is 55 % of it
    ja_target, ja_source = {"targetLanguage": "ja", "sourceLocale": "en-US"}, {"targetLanguage": "en", "sourceLocale": "ja-JP"}
    zh_target, zh_source = {"targetLanguage": "zh", "sourceLocale": "en-US"}, {"targetLanguage": "en", "sourceLocale": "zh-CN"}
    # (layout, line, languages, aids, text the log must show, height the readings add: None = no readings)
    cases = [(layout, line, langs, {"ja": "furigana"}, "本日(ほんじつ)はご参加(さんか)", size)
             for layout in ("rolling", "marquee")
             for line, langs, size in (("ja translation", ja_target, font), ("ja original speech", ja_source, font * 0.55))]
    cases += [("rolling", "zh translation", zh_target, {"zh": "pinyin"}, "感(gǎn)谢(xiè)大(dà)家(jiā)", font),
              ("rolling", "zh original speech", zh_source, {"zh": "pinyin,traditional"}, "感(gǎn)謝(xiè)", font * 0.55),
              ("marquee", "zh translation", zh_target, {"zh": "traditional"}, "感謝大家今天的參與", None),
              ("rolling", "zh original speech", zh_source, {"zh": "zhuyin,traditional"}, "感(ㄍㄢˇ)謝(ㄒㄧㄝˋ)", font * 0.55),
              ("marquee", "zh translation", zh_target, {"zh": "zhuyin"}, "感(ㄍㄢˇ)谢(ㄒㄧㄝˋ)", font)]
    offs, results = {}, []
    for layout, line, langs, aids, expected, size in cases:
        log = os.path.join(work, f"reading-{layout}-{line.replace(' ', '-')}-{len(results)}.log")
        key = (layout, json.dumps(langs, sort_keys=True))
        if key not in offs:
            offs[key] = panel_height(log + ".off", overlay={"layout": layout}, **langs)
        off = offs[key]
        on = panel_height(log, overlay={"layout": layout, "readingAids": aids}, **langs)
        text = open(log, encoding="utf-8").read() if os.path.exists(log) else ""
        label = f"{layout}, {line}, {aids}"
        assert expected in text, f"{label}: the log doesn't show {expected}: {text.strip()[:300]}"
        if size is None:
            assert abs(on - off) <= 2, f"{label}: captions {off:.0f} pt tall as written, {on:.0f} converted"
            results.append(f"{layout} {line} converted, same height")
        else:
            assert on - off >= 0.35 * size, f"{label}: captions {off:.0f} pt tall without readings, {on:.0f} with"
            results.append(f"{layout} {line} +{on - off:.0f} pt")
    return "; ".join(results)


def test_reading_aid_settings(work, args):
    """The reading-aid pickers show in General, under the languages, for the languages on screen, each once; Overlay
    Appearance has only a note pointing there (pickers in both places were redundant)."""
    results = []
    for langs, expected in (({"sourceLocale": "ja-JP", "targetLanguage": "ja"}, "ja"),
                            ({"sourceLocale": "zh-TW", "targetLanguage": "en"}, "zh")):
        for page in ("general", "appearance"):
            log = os.path.join(work, f"reading-aid-{page}-{expected}.log")
            settings(**langs)
            launch({"UT_DEBUG_LOG": log, "UT_OPEN": "settings", "UT_SETTINGS_SECTION": page})
            shown = wait_for(log, r"READING AID (pickers|note)", 20)
            time.sleep(1)
            quit_app()
            text = open(log, encoding="utf-8").read() if os.path.exists(log) else ""
            assert shown, f"{page}, {langs}: nothing about reading aids: {text.strip()[-300:]}"
            pickers = re.findall(r"READING AID pickers: (.*)", text)
            if page == "general":
                assert pickers and pickers[-1].strip() == expected, f"general, {langs}: pickers for {pickers}, expected {expected!r}"
            else:
                assert not pickers, f"appearance, {langs}: pickers there too ({pickers})"
                assert "READING AID note in appearance" in text, f"appearance, {langs}: no note pointing to General"
        results.append(expected)
    return "pickers in General (" + ", ".join(results) + "), only a note in Overlay Appearance"


def test_translation_settings(work, args):
    """Settings → Translation opens on settings saved before its redesign showing what they load (one Live
    translation choice over the stored backend and live model; Hy-MT3 greyed out on MLX; rows only for the models in
    use; TranslateGemma for Croatian), and leaves them as saved: the picker is a view over them, not a migration."""
    cases = [
        ("old default", {}, {"backend": "localLLM", "revision": "localLLMLarge", "localEngine": "llamaCpp"},
         ["live=hyMT2 ", "offered=hyMT3,hyMT2,", "second=localLLMLarge ", "rows=hy-mt2-1.8b-q4,hy-mt2-7b-q4 ", "engine=advanced"]),
        ("hy-mt3 alone", {}, {"backend": "localLLM", "revision": "off", "localEngine": "llamaCpp", "liveModel": "hyMT3"},
         ["live=hyMT3 ", "second=off ", "rows=hy-mt3-1.8b-q4 "]),
        ("hy-mt3 on mlx", {}, {"backend": "localLLM", "revision": "localLLMLarge", "localEngine": "mlx", "liveModel": "hyMT3"},
         ["live=hyMT2 ", "offered=hyMT3(disabled),hyMT2,", "rows=hy-mt2-1.8b-mlx-8bit,hy-mt2-7b-mlx-4bit "]),
        ("lm studio + 1.8B", {}, {"backend": "lmStudio", "revision": "localLLMSmall", "localEngine": "llamaCpp", "liveModel": "hyMT3"},
         ["live=lmStudio ", "second=localLLMSmall ", "rows=hy-mt3-1.8b-q4 "]),
        ("translation off", {}, {"backend": "none", "revision": "localLLMLarge", "localEngine": "llamaCpp"},
         ["live=off ", "rows= "]),
        ("croatian", {"targetLanguage": "hr"}, {"backend": "localLLM", "revision": "localLLMLarge", "localEngine": "llamaCpp"},
         ["live=translateGemma ", "offered=translateGemma,", "second=off ", "rows=translategemma-4b-q4 ", "engine=hidden"]),
    ]
    for name, fields, translation, expected in cases:
        log = os.path.join(work, f"translation-settings-{name.replace(' ', '-')}.log")
        settings(translation=dict(translation), **fields)
        launch({"UT_DEBUG_LOG": log, "UT_OPEN": "settings", "UT_SETTINGS_SECTION": "translation"})
        shown = wait_for(log, r"TRANSLATION SETTINGS", 20)
        time.sleep(1)
        quit_app()
        text = open(log, encoding="utf-8").read() if os.path.exists(log) else ""
        assert shown, f"{name}: the Translation page didn't show: {text.strip()[-300:]}"
        line = re.findall(r"TRANSLATION SETTINGS (.*)", text)[0] + " "
        for part in expected:
            assert part in line, f"{name}: expected {part!r} in {line!r}"
        saved = subprocess.run(["defaults", "export", SUITE, "-"], capture_output=True, check=True).stdout
        stored = json.loads(plistlib.loads(saved)["settings.v1"])["translation"]
        changed = {k: (v, stored.get(k)) for k, v in translation.items() if stored.get(k) != v}
        assert not changed, f"{name}: opening the page changed saved settings {changed}"
    return f"{len(cases)} saved settings shown as what they load, none changed"


def test_mixed_scoring(work, args):
    """evaluate.py --mixed's scoring, on a made-up log (no app): which language a turn came out in, the split of a
    turn's text into Japanese and English, and the turn each spoken part is matched to by time. Checked to fail with
    digits always sent to English, and with turns matched by start time only."""
    e = evaluate
    for name in list(e.MIXED_FIRST) + ["short"]:
        script = e.mixed_script(name)
        if {l for l, _, _ in script} != {"en", "ja"} or any(not t for _, t, _ in script):
            raise AssertionError(f"{name}: the mixed script isn't both languages")
    for text, lang in [("はい。", "ja"), ("Yes.", "en"), ("次のミーティングはZoomでやりましょう。", "ja"),
                       ("CPUの使用率が高いですね。", "ja"), ("OK.", "en"), ("Sure, I'll send it.", "en"),
                       ("", None), (" 。", None)]:
        if e.script_language(text) != lang:
            raise AssertionError(f"{text!r} read as {e.script_language(text)}, not {lang}")
    ja, en = e.split_by_script("3月の出荷です。 We cut it to 200 milliseconds.")
    if ja != "3月の出荷です。" or en != "We cut it to 200 milliseconds":
        raise AssertionError(f"split {ja!r} / {en!r}")
    timed = [("en", "Yes.", 0.0, 0.5), ("ja", "はい。", 1.3, 1.9), ("en", "Right.", 2.7, 3.2)]
    # Turns run from the previous turn's end, so the first covers the pause after "Yes." and the second starts there.
    turns = [{"start": 0.0, "end": 1.2}, {"start": 1.2, "end": 2.6}, {"start": 2.6, "end": 3.9}]
    if e.assign_turns(timed, turns) != [(0, False), (1, False), (2, False)]:
        raise AssertionError(f"turns matched {e.assign_turns(timed, turns)}")
    if e.assign_turns(timed, [{"start": 0.0, "end": 2.0}])[0][1] is not True:
        raise AssertionError("a turn over both languages wasn't marked")
    log = '[  1.00] NEMOTRON lang {"end":1.2,"start":0,"tag":"en-US","text":"Yes."}\n'
    if e.parse(log)["langs"] != [{"end": 1.2, "start": 0, "tag": "en-US", "text": "Yes."}]:
        raise AssertionError("the NEMOTRON lang line wasn't parsed")
    return "script, split, matching and log line as expected"


# Two-way captions (evaluate.py --mixed --two-way: the passages' segments alternating between English (Samantha) and the
# other language's voice, plus one-word replies in Japanese; llama.cpp, Hy-MT2 1.8B, no second pass). The measurement
# behind the design (2026-12-23, test hooks: auto prompt, reset every turn): Japanese language by script 37/42 parts (the
# misses one-word replies that came out empty, and one turn the endpointer didn't split), CER 1.8 %, English WER
# 1.6 %, first caption 4.6 s (ja → en) and 2.0 s (en → ja) after the speaker starts, as one-way. Through the setting
# (2026-12-23, all passages; chrF against the other language's passage text, varying by about 4 between runs):
#   ja-JP  37/42, CER 2.0 %, WER 1.6 %; ja → en chrF 61.8 at 4.3 s, en → ja 48.7 at 1.9 s (25 sentences each)
#   ko-KR  25/26, CER 3.4 %, WER 1.2 %; ko → en chrF 63.3 at 5.2 s (the monologue waits for the 16-word fallback,
#          11 s, as one-way), en → ko 46.9 at 2.2 s
# Not offered: zh-CN 26/26, CER 4.5 % (an English turn swallowed the start of the Chinese after it), zh → en 61.2,
# en → zh 40.2; zh-TW en → zh chrF 13.3.
TWO_WAY = {  # speech locale: limits; spoken language: (chrF floor of its captions in the other, first-caption lag ms)
    "ja-JP": {"script": 0.83, "cer": 0.04, "wer": 0.04, "ja": (55, 6500), "en": (42, 3500)},
    "ko-KR": {"script": 0.83, "cer": 0.06, "wer": 0.04, "ko": (56, 7500), "en": (40, 3500)},
}
TWO_WAY_WRONG = 0.1   # sentences captioned in their own language, or not at all


def test_two_way(work, args):
    """English and Japanese (and Korean) alternating through the app's two-way setting (no test hooks): Nemotron on
    its auto prompt with a reset after every turn, each spoken part coming out in its own script, and each language's
    sentences captioned in the other. --quick: Japanese only, the meeting and the one-word replies."""
    require_models(("Nemotron (all languages)", "nemotron-asr-multilingual-560ms"), *list(NEEDED.items())[1:],
                   LIVE["llamaCpp"])
    results = []
    for locale, limits in TWO_WAY.items():
        if args.quick and locale != "ja-JP":
            continue
        code, name = locale.split("-")[0], evaluate.LANGUAGE_NAMES[locale.split("-")[0]]
        logs = os.path.join(work, f"two-way-{locale}")
        passages = ["meeting", "short"] if args.quick else evaluate.mixed_names(locale)
        run_evaluate("llamaCpp", logs, passages, "--mixed", "--two-way", "--source", locale, "--target", "en")
        totals, refs, directions = collections.Counter(), {"other": ([], []), "en": ([], [])}, \
            collections.defaultdict(lambda: collections.defaultdict(list))
        for p in passages:
            label = f"{locale} {p}"
            slept = os.path.join(logs, f"{p}.slept.txt")
            assert not os.path.exists(slept), f"{label}: the Mac slept {open(slept).read().strip()} s during the passage: rerun it"
            log = open(os.path.join(logs, f"{p}.log"), encoding="utf-8").read()
            assert "ENDPOINT vad=silero turn=smart-turn" in log, f"{label}: not on Silero VAD + Smart Turn"
            assert f"TWOWAY {name} ⇄ English" in log, f"{label}: two-way captions didn't start"
            assert "NEMOTRON prompt auto reset=true defer=false" in log, \
                f"{label}: Nemotron isn't on its auto prompt with a reset per turn"
            timed = [tuple(t) for t in json.load(open(os.path.join(logs, f"{p}.timed.json"), encoding="utf-8"))]
            scores = evaluate.mixed_scores(p, timed, evaluate.parse(log), locale)
            totals.update(scores["totals"])
            for key in ("other", "en"):
                if key in scores:
                    refs[key][0].append(scores[key][0]), refs[key][1].append(scores[key][1])
            for lang, d in scores["directions"].items():
                for k, v in d.items():
                    directions[lang][k] += v if isinstance(v, list) else [v]
        script = totals["script_ok"] / totals["parts"]
        assert script >= limits["script"], f"{locale}: language by script {totals['script_ok']}/{totals['parts']} " \
                                           f"parts (limit {limits['script']:.0%})"
        cer = evaluate.cer(locale, "".join(refs["other"][0]), "".join(refs["other"][1]))[0]
        wer = evaluate.wer(" ".join(refs["en"][0]), " ".join(refs["en"][1]))[0]
        assert cer <= limits["cer"], f"{locale}: {name} CER {cer:.1%} (limit {limits['cer']:.0%})"
        assert wer <= limits["wer"], f"{locale}: English WER {wer:.1%} (limit {limits['wer']:.0%})"
        results.append(f"{locale} script {totals['script_ok']}/{totals['parts']} CER {cer:.1%} WER {wer:.1%}")
        for lang in (code, "en"):
            d, into = directions[lang], "en" if lang == code else code
            n, wrong = sum(d["sentences"]), sum(d["wrong"]) + sum(d["untranslated"])
            assert n, f"{locale}: no {lang} sentence finished"
            assert wrong <= max(1, TWO_WAY_WRONG * n), f"{lang} → {into}: {wrong} of {n} sentences not captioned in {into}"
            floor, lag_limit = limits[lang]
            score = evaluate.chrf(" ".join(x for x in d["reference"] if x), " ".join(x for x in d["captions"] if x))
            assert d["lags"], f"{lang} → {into}: no sentence has a speech start"
            lag = sum(d["lags"]) / len(d["lags"])
            assert score >= floor, f"{lang} → {into}: chrF {score:.1f} (floor {floor})"
            assert lag <= lag_limit, f"{lang} → {into}: first caption {lag / 1000:.1f} s after the speaker starts " \
                                     f"(limit {lag_limit / 1000:.1f} s)"
            results.append(f"{lang} → {into} {n} sentences chrF {score:.1f} lag {lag / 1000:.1f} s")
    return "; ".join(results)


# The sloppy meeting through two-way captions (evaluate.py --sloppy --two-way: technical English and Japanese over a
# Japanese side conversation, a quiet English speaker, English asides; llama.cpp, no second pass). Measured 2026-12-23:
# the side conversation filled the pause where the interpreter switched language, so the turn didn't end there and
# the new language lost its first words: 16 of 20 parts in the right language, English 92 %, the quiet speaker 68 %,
# Japanese 74 % recognized. Splitting a turn where its words change language and decoding the rest again
# (NemotronRecognizer.languageCut, replayStart): 19/20, 92 %, 70 %, 77 % (made up: Japanese 19 %, English 13 %).
SLOPPY_TWO_WAY = {"script": 0.9, "foreground en": 0.85, "quiet en": 0.55, "foreground ja": 0.7}


def test_sloppy_two_way(work, args):
    """The sloppy meeting through two-way captions: each part comes out in its own language even with the side
    conversation filling the pauses between languages, and enough of each speaker is recognized."""
    require_models(("Nemotron (all languages)", "nemotron-asr-multilingual-560ms"), *list(NEEDED.items())[1:],
                   LIVE["llamaCpp"])
    logs = os.path.join(work, "sloppy-two-way")
    run_evaluate("llamaCpp", logs, list(evaluate.SLOPPY_PASSAGES), "--sloppy", "--two-way", "--source", "ja-JP",
                 "--target", "en")
    totals, recalls, splits = collections.Counter(), collections.defaultdict(list), 0
    for p in evaluate.SLOPPY_PASSAGES:
        slept = os.path.join(logs, f"{p}.slept.txt")
        assert not os.path.exists(slept), f"{p}: the Mac slept {open(slept).read().strip()} s during the passage: rerun it"
        log = open(os.path.join(logs, f"{p}.log"), encoding="utf-8").read()
        assert "TWOWAY Japanese ⇄ English" in log, f"{p}: two-way captions didn't start"
        splits += log.count("NEMOTRON language change")
        timed = json.load(open(os.path.join(logs, f"{p}.timed.json"), encoding="utf-8"))
        s = evaluate.sloppy_scores(p, timed, evaluate.parse(log))
        totals.update(s["totals"])
        for k, v in s["recall"].items():
            if v == v:
                recalls[k].append(v)
    script = totals["script_ok"] / totals["parts"]
    assert script >= SLOPPY_TWO_WAY["script"], f"language by script {totals['script_ok']}/{totals['parts']} parts " \
                                               f"(limit {SLOPPY_TWO_WAY['script']:.0%})"
    got = {k: sum(v) / len(v) for k, v in recalls.items()}
    for k, floor in SLOPPY_TWO_WAY.items():
        if k != "script":
            assert got[k] >= floor, f"{k} {got[k]:.0%} recognized (floor {floor:.0%})"
    return f"script {totals['script_ok']}/{totals['parts']}, {splits} language-change splits, " + \
        ", ".join(f"{k} {got[k]:.0%}" for k in SLOPPY_TWO_WAY if k != "script")


# The second listening pass (SecondListening.swift) on the same meeting: Whisper large-v3-turbo (5-bit) re-hears each
# finished turn. Measured through the app 2026-12-24 (three runs): sentences as first heard English 92 %, the quiet
# speaker 70 %, Japanese 78 %; after the pass 95, 88 and 85-87 %; made up English 19 %, Japanese 13 % (live: 13, 19);
# caption delay, first words 3.4-3.6 s median (3.2 with the pass off), finished 0.6 s (0.6). Cut by estimated word
# times instead of by turn, the quiet speaker went down to 49 %; waiting for pauses, sentences waited 100 s and most
# were never re-heard. Made up English was mostly the scorer's: a Japanese line's KVM, UEFI or GPU counted as invented
# English (fixed: 12 % live, 15 % after). The rest: an English turn split off at a language change was heard up to the
# Japanese's first word, and Whisper wrote the interpreter's Japanese as English ("We're going to shut down the
# guest"); ended where the next turn starts (`NemotronRecognizer.splitOffTurn`), "kvm" went from 14 → 19 % to
# 14 → 11-12 % (three runs, 2026-12-24; overall 11-16 %). Still made up: a turn whose Japanese the live model missed
# altogether isn't split, and Whisper translates it ("Windows's license is installed", 2 runs in 3). Dropping trailing
# sentences that share no word with the live text would also drop the quiet speaker's "We're worried about latency"
# (quiet 86 → 69 %): not done.
SECOND_LISTENING = {"after: foreground en": 0.92, "after: quiet en": 0.8, "after: foreground ja": 0.8,
                    "made up en": 0.18, "made up ja": 0.2}
SECOND_LISTENING_MADE_UP_EN = {"kvm": 0.15}   # per passage: without splitOffTurn's audio end, 19 %
SECOND_LISTENING_DELAY = {"first": 4.5, "finished": 1.0}   # seconds, median over the passages
WHISPER = ("Whisper large-v3-turbo", "ggml-large-v3-turbo-q5_0.bin")


def crash_reports_since(started):
    """The app's crash reports written since `started` (macOS writes them a few seconds after the crash)."""
    folder = os.path.expanduser("~/Library/Logs/DiagnosticReports")
    time.sleep(5)
    return sorted(f for f in os.listdir(folder) if f.startswith("UniversalTranslator-")
                  and os.path.getmtime(os.path.join(folder, f)) >= started) if os.path.isdir(folder) else []


def test_second_listening(work, args):
    """The sloppy two-way meeting with the second listening pass: every finished sentence is re-heard by Whisper and
    the sentences end up recognized better than the live model heard them, without making up much."""
    require_models(("Nemotron (all languages)", "nemotron-asr-multilingual-560ms"), *list(NEEDED.items())[1:],
                   LIVE["llamaCpp"], WHISPER)
    logs = os.path.join(work, "second-listening")
    started = time.time()
    run_evaluate("llamaCpp", logs, list(evaluate.SLOPPY_PASSAGES), "--sloppy", "--two-way", "--second-listening",
                 "--source", "ja-JP", "--target", "en")
    # 2026-12-24: every quit with Whisper loaded crashed (its ggml's Metal teardown at exit, the model still loaded).
    crashed = crash_reports_since(started)
    assert not crashed, f"the app crashed ({', '.join(crashed)} in ~/Library/Logs/DiagnosticReports)"
    before, after, made_up, heard, verdicts = collections.defaultdict(list), collections.defaultdict(list), \
        collections.defaultdict(list), 0, collections.Counter()
    delays, retranslated = collections.defaultdict(list), 0
    for p in evaluate.SLOPPY_PASSAGES:
        slept = os.path.join(logs, f"{p}.slept.txt")
        assert not os.path.exists(slept), f"{p}: the Mac slept {open(slept).read().strip()} s during the passage: rerun it"
        log = open(os.path.join(logs, f"{p}.log"), encoding="utf-8").read()
        assert "TWOWAY Japanese ⇄ English" in log, f"{p}: two-way captions didn't start"
        assert "MEMORY loaded whisper-large-v3-turbo-q5_0" in log, f"{p}: the second listening pass didn't load Whisper"
        assert "REVISE with the live model" in log, f"{p}: corrected sentences aren't translated again (option A)"
        r = evaluate.parse(log)
        settled = log.count("] SETTLED | ")
        assert r["asr2"] and len(r["asr2"]) == settled, f"{p}: {len(r['asr2'])} sentences re-heard of {settled} finished"
        verdicts.update(a["verdict"].split(":")[0] for a in r["asr2"])
        retranslated += log.count("] REVISE ") - log.count("REVISE with the live model")
        for k, (median, _) in evaluate.caption_delays(r["sentences"]).items():
            delays[k].append(median)
        heard += sum(a["verdict"] in ("accepted", "same") for a in r["asr2"])
        timed = json.load(open(os.path.join(logs, f"{p}.timed.json"), encoding="utf-8"))
        live, final = evaluate.second_listening_langs(r)
        for into, langs in ((before, live), (after, final)):
            s = evaluate.sloppy_scores(p, timed, dict(r, langs=langs))
            for k, v in s["recall"].items():
                if v == v:
                    into[k].append(v)
            if into is after:
                for k, v in s["invented"].items():
                    if v == v:
                        made_up[k].append(v)
                limit = SECOND_LISTENING_MADE_UP_EN.get(p)
                assert limit is None or s["invented"]["en"] <= limit, \
                    f"{p}: {s['invented']['en']:.0%} of English made up after the pass (limit {limit:.0%})"
    total = sum(verdicts.values())
    assert heard >= 0.8 * total, f"only {heard} of {total} sentences re-heard ({dict(verdicts)})"
    assert retranslated > 0, "no corrected sentence was translated again"
    peak, estimate = memory_checked(logs, list(evaluate.SLOPPY_PASSAGES))   # Whisper's 0.5 GB counted in Settings
    delay = {k: sum(v) / len(v) for k, v in delays.items()}
    for k, limit in SECOND_LISTENING_DELAY.items():
        assert delay[k] <= limit, f"captions slower with the pass: {k} {delay[k]:.1f} s median (limit {limit} s)"
    got = {f"after: {k}": sum(v) / len(v) for k, v in after.items()}
    got.update({f"made up {k}": sum(v) / len(v) for k, v in made_up.items()})
    was = {f"after: {k}": sum(v) / len(v) for k, v in before.items()}
    for k, limit in SECOND_LISTENING.items():
        if k.startswith("made up"):
            assert got[k] <= limit, f"{k} {got[k]:.0%} (limit {limit:.0%})"
        else:
            assert got[k] >= limit, f"{k[7:]} {got[k]:.0%} recognized after the pass (floor {limit:.0%}; before {was[k]:.0%})"
    return f"{total} sentences ({', '.join(f'{v} {k}' for k, v in verdicts.most_common())}), {retranslated} translated " \
        f"again; caption delay {delay['first']:.1f} / {delay['finished']:.1f} s; memory {peak / 2**30:.1f} GB " \
        f"(estimate {estimate / 2**30:.1f}); " + \
        ", ".join(f"{k[7:]} {was[k]:.0%} → {got[k]:.0%}" for k in SECOND_LISTENING if k.startswith("after")) + \
        ", " + ", ".join(f"{k} {got[k]:.0%}" for k in SECOND_LISTENING if k.startswith("made up"))


def test_sloppy_scoring(work, args):
    """evaluate.py --sloppy's meeting (no app): the technical passages alternate English and Japanese, one English part is
    quieter, the Japanese side conversation runs under all of it and comes forward once, asides land on the Japanese
    parts; and the layers are scored separately (background speech heard isn't counted against the foreground)."""
    e = evaluate
    for name in e.SLOPPY_PASSAGES:
        script = e.sloppy_script(name)
        if {l for l, _, _ in script} != {"en", "ja"} or [l for l, _, _ in script][::2] != [e.SLOPPY_PASSAGES[name][0]] * (len(script) // 2):
            raise AssertionError(f"{name}: not alternating from {e.SLOPPY_PASSAGES[name][0]}")
    audio, timed = e.build_sloppy_audio("kvm-questions", work)
    fg, bg, asides = timed["foreground"], timed["background"], timed["aside"]
    if [p[4] for p in fg if p[0] == "en"][1] != e.SLOPPY_QUIET_DB or sum(p[4] < 0 for p in fg) != 1:
        raise AssertionError(f"not exactly the second English part quieter: {[p[4] for p in fg]}")
    end = fg[-1][3]
    if bg[0][2] > 2 or bg[-1][3] < end - 6 or {p[4] for p in bg} != {e.SLOPPY_BACKGROUND_DB, e.SLOPPY_FORWARD_DB}:
        raise AssertionError(f"the side conversation doesn't run under the whole meeting, once forward: {bg}")
    japanese = [p for p in fg if p[0] == "ja"]
    if len(asides) != len(japanese) or any(not (j[2] < a[2] < j[3]) for a, j in zip(asides, japanese)):
        raise AssertionError("asides don't start over the Japanese parts")
    with open(audio, "rb") as f:
        if f.read(4) != b"RIFF":
            raise AssertionError("no WAV written")
    # Made-up result: the foreground heard exactly, plus background Japanese mixed into one turn.
    turns = [{"start": p[2] - 0.1, "end": p[3] + 0.1, "tag": "", "text": p[1] + (bg[0][1] if i == 1 else "")}
             for i, p in enumerate(fg)]
    r = {"langs": turns, "sentences": [], "turns": [(500, "model")] * len(fg), "restarts": len(fg)}
    s = e.sloppy_scores("kvm-questions", timed, r)
    if s["recall"]["foreground ja"] < 0.99 or s["recall"]["foreground en"] < 0.99 or s["recall"]["background ja"] > 0.5:
        raise AssertionError(f"layer recall {s['recall']}")
    # Nothing made up: the Latin product names in Japanese parts (CPU, macvtap) are said, not invented English.
    if max(s["invented"].values()) > 0.01:
        raise AssertionError(f"exact text scored as made up: {s['invented']}")
    if s["counts"] != {"turn ends": len(fg), "restarts": len(fg), "sentences": 0}:
        raise AssertionError(f"counts {s['counts']}")
    if e.parse("[  2.00] NEMOTRON reset\n[  3.00] NEMOTRON resetting\n")["restarts"] != 1:
        raise AssertionError("restart lines miscounted")
    return f"{len(fg)} foreground parts, {len(bg)} background lines, {len(asides)} asides; layers scored apart"


def test_stall_capture(work, args):
    """The engine tests' evidence for a stuck app: evaluate.py samples an app whose log has gone quiet, and one that
    doesn't quit when asked, then kills it. Checked with a stand-in app that logs once, then ignores everything."""
    fake = os.path.join(work, "stuck-app")
    with open(fake, "w") as f:
        f.write("#!/bin/bash\ntrap '' TERM\necho '[   0.50] ENDPOINT vad=silero turn=smart-turn' >> \"$UT_DEBUG_LOG\"\n"
                "while true; do sleep 1; done\n")
    os.chmod(fake, 0o755)
    opts = argparse.Namespace(source="en-US", voice="Samantha", tail=9.0, keep_logs=os.path.join(work, "stuck"), target="ja",
                              live="localLLM", revision="off", engine="llamaCpp", stability=0.5, vad="silero", turn="on",
                              recognizer="nemotron", lmstudio_url="", lmstudio_model="", lmstudio_template="automatic",
                              live_model="hyMT2", prompt=None, turn_reset=False, two_way=False, offer=None,
                              second_listening=False, sensitivity=None)
    real = evaluate.APP
    evaluate.APP = fake
    try:
        r = evaluate.run_passage("stuck", "Hello there.", opts, work)
    finally:
        evaluate.APP = real
    kept = sorted(os.listdir(opts.keep_logs))
    assert "stuck.sample.txt" in kept, f"a quiet log wasn't sampled: {kept}"
    assert "stuck.quit-sample.txt" in kept and r["slowQuit"], f"a slow quit wasn't sampled: {kept}"
    assert subprocess.run(["pgrep", "-f", fake], capture_output=True).returncode != 0, "the stuck app was left running"
    # The engine tests call that a stall; the same unfinished log without the sample (the app kept logging) isn't.
    log = open(os.path.join(opts.keep_logs, "stuck.log"), encoding="utf-8").read()
    assert stalled_run(opts.keep_logs, "stuck", "Hello there.", log) is not None, "a sampled quiet log isn't a stall"
    unsampled = os.path.join(work, "misheard")
    os.makedirs(unsampled)
    shutil.copy(os.path.join(opts.keep_logs, "stuck.log"), unsampled)
    assert stalled_run(unsampled, "stuck", "Hello there.", log) is None, "a log that never went quiet counts as a stall"

    # A stall in the last 10 s of a passage would leave less than the end-of-run
    # check's 10 s of quiet: it's sampled while the passage is still being spoken. Stand-in: starts listening, logs
    # for 4 s, then goes quiet (and quits normally).
    quiet = os.path.join(work, "quiet-app")
    with open(quiet, "w") as f:
        f.write("#!/bin/bash\necho '[   0.10] ENDPOINT vad=silero turn=smart-turn' >> \"$UT_DEBUG_LOG\"\n"
                "for i in 1 2 3 4 5 6 7 8; do echo \"[ $i] volatile\" >> \"$UT_DEBUG_LOG\"; sleep 0.5; done\n"
                "while true; do sleep 1; done\n")
    os.chmod(quiet, 0o755)
    opts.tail, opts.keep_logs = 1.0, None
    text = "Hello there. [[slnc 9000]] Goodbye."
    evaluate.APP, started = quiet, time.time()
    try:
        evaluate.run_passage("quiet", text, opts, work)
    finally:
        evaluate.APP = real
    sample = os.path.join(work, "quiet.sample.txt")
    assert os.path.exists(sample), "a log that went quiet mid-passage wasn't sampled"
    # About 13.5 s of audio: sampled during it, not by the end-of-run check (from 14.5 s, then 3 s of sampling).
    assert os.path.getmtime(sample) - started < 13.5, \
        f"sampled only at the end ({os.path.getmtime(sample) - started:.1f} s after launch)"

    # A slow start (seen 2026-10-26: about 12 s on a first launch from a new folder) still gets the whole passage:
    # stopping the app at launch + duration cut the end off, which looked like a stall. Stand-in: listens after 8 s.
    slow = os.path.join(work, "slow-app")
    with open(slow, "w") as f:
        f.write("#!/bin/bash\nsleep 8\necho '[   0.10] ENDPOINT vad=silero turn=smart-turn' >> \"$UT_DEBUG_LOG\"\n"
                "while true; do echo '[ 1] volatile' >> \"$UT_DEBUG_LOG\"; sleep 0.5; done\n")
    os.chmod(slow, 0o755)
    opts.keep_logs = os.path.join(work, "slow")
    evaluate.APP = slow
    try:
        r = evaluate.run_passage("slow", "Hello there. [[slnc 3000]]", opts, work)
    finally:
        evaluate.APP = real
    slow_log = os.path.join(opts.keep_logs, "slow.log")
    heard = open(slow_log, encoding="utf-8").read().count("volatile") if os.path.exists(slow_log) else 0
    assert r["startup"] and r["startup"] >= 7, f"listening didn't start late, or wasn't noticed: {r['startup']}"
    assert heard >= 10, f"a slow start was cut off: {heard} log lines after it started listening"

    # The Mac sleeping mid-passage (seen 2026-11-10: lid closed for 88 s) is reported as that, not scored as the
    # app's recognition. Stand-in: the slow app, with evaluate.py's sleep clock faking 88 s asleep.
    opts.keep_logs = os.path.join(work, "slept")
    real_clock, evaluate.APP = evaluate.asleep_since, slow
    evaluate.asleep_since = lambda total, awake: 88.0
    try:
        r = evaluate.run_passage("slept", "Hello there.", opts, work)
    finally:
        evaluate.APP, evaluate.asleep_since = real, real_clock
    assert r["slept"] == 88 and os.path.exists(os.path.join(opts.keep_logs, "slept.slept.txt")), "a sleep wasn't recorded"
    try:
        checked_passage("llamaCpp", opts.keep_logs, "slept", "Hello there.")
        raise AssertionError("a passage the Mac slept through was judged anyway")
    except AssertionError as error:
        assert "slept 88 s" in str(error), f"a passage the Mac slept through failed for another reason: {error}"
    awake = (time.clock_gettime(time.CLOCK_MONOTONIC_RAW), time.clock_gettime(time.CLOCK_UPTIME_RAW))
    assert abs(evaluate.asleep_since(*awake)) < 1, "the sleep clock counts time awake as asleep"
    return ("a quiet log and a slow quit are both sampled; the stuck app is killed; only a quiet log is a stall; "
            "a stall mid-passage is sampled while it's spoken; a slow start still gets the whole passage; "
            "a passage the Mac slept through fails as that")


def test_transcript(work, args):
    """With the transcript saved automatically, a live session (a spoken passage, llama.cpp) leaves one text file
    with every finished sentence: its clock time, what was said and the translation."""
    require_models(*NEEDED.items(), LIVE["llamaCpp"])
    folder = os.path.join(work, "transcripts")
    audio = os.path.join(work, "transcript.aiff")
    log = os.path.join(work, "transcript.log")
    say(evaluate.PASSAGES["questions"] + " [[slnc 2500]]", out=audio)
    duration = float(re.search(r"estimated duration: ([\d.]+)", subprocess.run(
        ["afinfo", audio], capture_output=True, text=True).stdout).group(1))
    settings(saveTranscript=True)
    launch({"UT_AUDIO_FILE": audio, "UT_AUTOSTART": "1", "UT_DEBUG_LOG": log, "UT_TRANSCRIPTS_DIR": folder})
    # Until the passage's last sentence is in, plus the 1 s before the file is rewritten. Seen 2026-10-25: the app
    # went quiet at 11 s (the llama.cpp stall, 4 reruns fine), which a fixed wait passed off as a short transcript.
    deadline, stuck = time.time() + duration + 20, None
    while time.time() < deadline:
        time.sleep(0.5)
        content = open(log, encoding="utf-8").read() if os.path.exists(log) else ""
        if stalled_at(evaluate.PASSAGES["questions"], content) is None:
            time.sleep(2)
            break
        if os.path.exists(log) and time.time() - os.path.getmtime(log) > 8:
            pid = subprocess.run(["pgrep", "-nx", "UniversalTranslator"], capture_output=True, text=True).stdout.strip()
            stuck = os.path.join(ROOT, ".build", f"stall-transcript-{time.strftime('%Y%m%d-%H%M%S')}")
            os.makedirs(stuck, exist_ok=True)
            if pid:
                subprocess.run(["sample", pid, "3", "-file", os.path.join(stuck, "sample.txt")], capture_output=True)
            shutil.copy(log, stuck)
            break
    quit_app()
    assert stuck is None, f"the app stalled mid-passage; log and process sample in {stuck}"
    finished = sentences(open(log, encoding="utf-8").read()) if os.path.exists(log) else []
    assert finished, "no sentence finished"
    saved = sorted(os.listdir(folder)) if os.path.isdir(folder) else []
    assert len(saved) == 1 and re.fullmatch(r"Transcript \d{4}-\d\d-\d\d \d\d\.\d\d\.\d\d\.txt", saved[0]), \
        f"expected one transcript file, found {saved}"
    text = open(os.path.join(folder, saved[0]), encoding="utf-8").read()
    assert text.startswith("Universal Translator transcript, ") and "English (United States) → Japanese" in text, text[:200]
    entries = re.findall(r"^\[(\d\d:\d\d:\d\d)\] (.+)\n→ (.+)$", text, re.M)
    assert len(entries) == len(finished), f"{len(finished)} sentences finished, {len(entries)} in the file:\n{text}"
    said = [e[1] for e in entries]
    for s in finished:
        assert s["source"] in said, f"not in the file: {s['source']}"
    return f"{len(entries)} sentences in {saved[0]}"


def test_diagnostics(work, args):
    """With listening diagnostics on (two-way, English ⇄ Japanese), a spoken passage leaves one Diagnostics file with
    the app's decisions as they happened: turn ends, a recognition restart after every turn, the input level about once
    a second, a line per finished sentence; and none of the passage's words. The captions carry the badge meanwhile."""
    require_models(("Nemotron (all languages)", "nemotron-asr-multilingual-560ms"), *list(NEEDED.items())[1:],
                   LIVE["llamaCpp"])
    folder = os.path.join(work, "diagnostics")
    audio = os.path.join(work, "diagnostics.aiff")
    log = os.path.join(work, "diagnostics.log")
    passage = evaluate.PASSAGES["questions"]
    say(passage + " [[slnc 2500]]", out=audio)
    duration = float(re.search(r"estimated duration: ([\d.]+)", subprocess.run(
        ["afinfo", audio], capture_output=True, text=True).stdout).group(1))
    settings(diagnostics=True, twoWay=True)
    launch({"UT_AUDIO_FILE": audio, "UT_AUTOSTART": "1", "UT_DEBUG_LOG": log, "UT_TRANSCRIPTS_DIR": folder})
    deadline = time.time() + duration + 20
    while time.time() < deadline:
        time.sleep(0.5)
        content = open(log, encoding="utf-8").read() if os.path.exists(log) else ""
        if stalled_at(passage, content) is None:
            time.sleep(2)
            break
    quit_app()
    content = open(log, encoding="utf-8").read() if os.path.exists(log) else ""
    finished = sentences(content)
    assert finished, "no sentence finished"
    saved = sorted(f for f in os.listdir(folder) if f.startswith("Diagnostics ")) if os.path.isdir(folder) else []
    assert len(saved) == 1 and re.fullmatch(r"Diagnostics \d{4}-\d\d-\d\d \d\d\.\d\d\.\d\d\.txt", saved[0]), \
        f"expected one diagnostics file, found {saved}"
    text = open(os.path.join(folder, saved[0]), encoding="utf-8").read()
    lines = text.splitlines()
    assert all(re.match(r"\d\d:\d\d:\d\d\.\d{3} ", l) for l in lines), f"a line without its clock time:\n{text}"
    assert lines[0].endswith("listening started: two-way, English (United States) ⇄ Japanese") or \
        lines[0].endswith("listening started: two-way, English ⇄ Japanese"), lines[0]
    turns = sum("turn ended after" in l for l in lines)
    restarts = sum("speech recognition restarted (after every turn)" in l for l in lines)
    levels = sum(re.search(r"input -?\d+ dB, (no )?voice$", l) is not None for l in lines)
    said = sum("sentence finished" in l for l in lines)
    assert turns >= 3 and restarts >= 3, f"{turns} turn ends, {restarts} restarts:\n{text}"
    assert levels >= 0.8 * duration, f"{levels} level lines in a {duration:.0f} s passage"
    assert said == len(finished), f"{len(finished)} sentences finished, {said} in the file"
    words = {w.lower() for w in re.findall(r"[A-Za-z]{4,}", evaluate.strip_markup(passage))}
    leaked = sorted(w for w in words if re.search(rf"\b{w}\b", text.lower()))
    assert not leaked, f"words of the passage in the diagnostics file: {leaked}"
    return f"{turns} turn ends, {restarts} restarts, {levels} level lines, {said} sentences, no words"


def run_evaluate(engine_name, logs, passages, *extra):
    cmd = [sys.executable, "-I", os.path.join(ROOT, "scripts", "evaluate.py"), "--revision", "off",
           "--engine", engine_name, "--keep-logs", logs, *extra]
    for p in passages:
        cmd += ["--passage", p]
    subprocess.run(cmd, check=True, capture_output=True)


def checked_passage(engine_name, logs, p, text, locale="en-US"):
    """One passage's log from evaluate.py, checked for what every engine run needs: the neural endpointing, the
    engine's model translating, finished sentences, no stall and no slow quit. Returns evaluate.parse's result."""
    label = p if locale == "en-US" else f"{locale} {p}"
    slept = os.path.join(logs, f"{p}.slept.txt")
    assert not os.path.exists(slept), f"{label}: the Mac slept {open(slept).read().strip()} s during the passage " \
                                      "(lid closed or idle sleep), so the run says nothing about the app: rerun it"
    log = open(os.path.join(logs, f"{p}.log"), encoding="utf-8").read()
    # The neural VAD and end-of-turn model, not the energy fallback a failed download leaves behind.
    assert "ENDPOINT vad=silero turn=smart-turn" in log, f"{label}: not on Silero VAD + Smart Turn"
    assert f"LLM {LIVE_ID[engine_name]} " in log, f"{label}: {LIVE[engine_name][0]} didn't translate anything"
    r = evaluate.parse(log)
    assert r["sentences"], f"{label}: no sentence finished"
    stall = stalled_run(logs, p, text, log, locale)
    slow_quit = os.path.exists(os.path.join(logs, f"{p}.quit-sample.txt"))
    if stall is not None or slow_quit:
        # evaluate.py sampled the stuck app; keep the samples and the log past the run's temporary folder.
        kept = os.path.join(ROOT, ".build", f"stall-{engine_name}-{locale}-{p}-{time.strftime('%Y%m%d-%H%M%S')}")
        os.makedirs(kept, exist_ok=True)
        for f in (f"{p}.log", f"{p}.sample.txt", f"{p}.quit-sample.txt"):
            if os.path.exists(os.path.join(logs, f)):
                shutil.copy(os.path.join(logs, f), kept)
    assert stall is None, f"{label}: the app stopped before the end of the passage (last log line at {stall:.1f} s); " \
                          f"log and process sample in {kept}"
    assert not slow_quit, f"{label}: the app took more than 10 s to quit; log and process sample in {kept}"
    return r


def memory_checked(logs, passages):
    """The memory Settings says the chosen engines take (MemoryEstimate, logged at start) against the app's peak resident
    memory while the passages played. Measured 2026-10-26: 84 % of the estimate with the second pass off, 103 % with
    the 7B. Returns (peak, estimate) in bytes."""
    figures = [json.load(open(os.path.join(logs, f"{p}.memory.json"))) for p in passages]
    assert all(f["estimate"] for f in figures), "the app didn't log its memory estimate"
    peak, estimate = max(f["peak"] for f in figures), figures[0]["estimate"]
    assert 0.6 * estimate <= peak <= 1.15 * estimate, \
        f"peak memory {peak / 2 ** 30:.1f} GB, Settings estimates {estimate / 2 ** 30:.1f} GB (allowed 60-115 %)"
    return peak, estimate


def engine(engine_name, work, args):
    require_models(*NEEDED.items(), LIVE[engine_name])
    logs = os.path.join(work, engine_name)
    passages = ["meeting", "questions"] if args.quick else sorted(evaluate.PASSAGES)
    run_evaluate(engine_name, logs, passages)
    total, errors, words, live = 0, 0, 0, []
    for p in passages:
        r = checked_passage(engine_name, logs, p, evaluate.PASSAGES[p])
        for s in r["sentences"]:
            assert not s["replacedCommitted"], f"{p}: a final caption was replaced: {s['source']}"
            assert s["committedErasure"] == 0, f"{p}: text shown as final changed: {s['source']}"
        rate, n = evaluate.wer(evaluate.PASSAGES[p], " ".join(s["source"] for s in r["sentences"]))
        errors, words, total = errors + rate * n, words + n, total + len(r["sentences"])
        live += r["live"]
    wer = errors / max(1, words)
    p50 = sorted(live)[len(live) // 2] if live else float("nan")
    assert wer <= 0.05, f"word error rate {wer:.1%} (limit 5%)"
    assert p50 <= 600, f"live translation p50 {p50} ms (limit 600 ms)"
    peak, estimate = memory_checked(logs, passages)
    return (f"{total} sentences, WER {wer:.1%}, live p50 {p50} ms, nothing final changed, "
            f"memory {peak / 2 ** 30:.1f} GB (estimate {estimate / 2 ** 30:.1f})")


# Speech in Japanese, Chinese and Korean captioned in English: the direction the app was built for, and what the
# org's managers need (scripts/evaluate.py's passages, scored against the English ones). Limits per passage (--quick
# runs only the meeting), a margin beyond the measurement of 2026-10-26 (M4, llama.cpp / MLX), after Japanese and
# Chinese were split into words and all three began waiting for clauses (SourceFrontier.waitsForClauses):
#   meeting    ja CER 5.8 % (2.6 % in other runs), chrF 43.1/45.0, first caption 3.2/3.3 s after the speaker starts,
#              final 0.44/0.60 s after speech ends; zh CER 0.8 %, 47.1/45.5, 2.9/3.0 s, 0.46/0.53 s; ko WER 17.4 %
#              (CER 0.6 %), 51.0/51.7, 3.7/3.9 s, 0.52/0.66 s
#   monologue  ja CER 0 %, chrF 59.8/64.4, 8.1/8.3 s (31 s before: no caption until the utterance ended),
#              0.60/0.76 s; zh CER 0 %, 68.7/65.2, 5.1/5.3 s, 0.59/0.72 s; ko WER 4.2 % (CER 0 %), 59.9/58.2,
#              10.2/10.3 s (no commas: it waits for the 16-word fallback), 0.60/0.73 s
# chrF varies by about 4 between identical runs (recognition does). Korean's WER mostly counts spacing
# (참여해 주셔서 / 참여해주셔서), so its CER is limited too. zh-TW (Meijia) is recognized with Nemotron's zh-CN prompt
# and shown in Traditional characters (its own zh-TW prompt wrote only <unk>, CER 490 %): meeting CER 5.9 %, chrF
# 46.4/47.4, 2.8/2.9 s, 0.44/0.56 s; monologue CER 0 %, 57.1/59.2, 5.2/5.3 s, 0.60/0.74 s (2026-10-26; its errors are
# Taiwanese words: 快取 → 快曲, 伺服器 → 四服器, 和 heard as 漢).
TO_ENGLISH = {  # locale: {passage: (recognition error limit, chrF floor, first-caption lag ms, after-speech ms)}
    "ja-JP": {"meeting": (0.08, 38, 4200, 1000), "monologue": (0.03, 56, 10000, 1200)},
    "zh-CN": {"meeting": (0.03, 40, 3700, 900), "monologue": (0.03, 58, 6200, 1100)},
    "zh-TW": {"meeting": (0.09, 40, 3700, 900), "monologue": (0.04, 52, 6200, 1100)},
    "ko-KR": {"meeting": (0.22, 45, 4700, 1000), "monologue": (0.08, 52, 12000, 1100)},
}
TO_ENGLISH_KO_CER = 0.03
# Words a turn must start with. Completing a Japanese turn's last chunk with silence cost the next turn its first word
# (2026-10-26, in every run: 三月の出荷 → の出荷); turns now end on the real audio (NemotronRecognizer.defersTurnEnds).
TO_ENGLISH_HEARD = {("ja-JP", "meeting"): ["三月の出荷"]}


def to_english(engine_name, work, args):
    require_models(("Nemotron (all languages)", "nemotron-asr-multilingual-560ms"), *list(NEEDED.items())[1:],
                   LIVE[engine_name])
    passages = ["meeting"] if args.quick else ["meeting", "monologue"]
    results = []
    for locale, limits in TO_ENGLISH.items():
        logs = os.path.join(work, f"{engine_name}-{locale}")
        run_evaluate(engine_name, logs, passages, "--source", locale)
        for p in passages:
            error_limit, chrf_floor, lag_limit, after_limit = limits[p]
            stats = to_english_stats(engine_name, logs, [p], locale)
            rate, measure, chrf, lag, after = (stats[k] for k in ("error", "measure", "chrf", "lag", "after"))
            label = f"{locale} {p}"
            assert rate <= error_limit, f"{label}: recognition {measure} {rate:.1%} (limit {error_limit:.0%})"
            if stats["cer"] is not None:
                assert stats["cer"] <= TO_ENGLISH_KO_CER, \
                    f"{label}: recognition CER {stats['cer']:.1%} (limit {TO_ENGLISH_KO_CER:.0%})"
            for words in TO_ENGLISH_HEARD.get((locale, p), []):
                assert evaluate.normalize_chars(locale, words) in stats["heard"], f"{label}: {words} wasn't heard"
            assert chrf >= chrf_floor, f"{label}: English captions chrF {chrf:.1f} against the reference (floor {chrf_floor})"
            assert lag <= lag_limit, \
                f"{label}: first caption {lag / 1000:.1f} s after the speaker starts (limit {lag_limit / 1000:.1f} s)"
            assert after <= after_limit, f"{label}: final caption {after:.0f} ms after speech ends (limit {after_limit} ms)"
            results.append(f"{label} {measure} {rate:.1%} chrF {chrf:.0f} lag {lag / 1000:.1f} s")
    return "; ".join(results)


def to_english_stats(engine_name, logs, passages, locale):
    errors, units, char_errors, chars, references, captions, lags, after = 0.0, 0, 0.0, 0, [], [], [], []
    for p in passages:
        text = evaluate.SOURCES[locale][1][p]
        r = checked_passage(engine_name, logs, p, text, locale)
        rate, n, measure = evaluate.recognition_error(locale, text, " ".join(s["source"] for s in r["sentences"]))
        errors, units = errors + rate * n, units + n
        if locale.startswith("ko"):
            c, m = evaluate.cer(locale, text, " ".join(s["source"] for s in r["sentences"]))
            char_errors, chars = char_errors + c * m, chars + m
        references.append(evaluate.strip_markup(evaluate.PASSAGES[p]))
        captions.append(" ".join(s["translation"] for s in r["sentences"]))
        for s in r["sentences"]:
            assert s["firstOutputAfterSpeechStartMs"] >= 0, f"{locale} {p}: no speech start for {s['source']}"
            lags.append(s["firstOutputAfterSpeechStartMs"])
            if s["finishAfterSpeechMs"] >= 0:
                after.append(s["finishAfterSpeechMs"])
    heard = "".join(s["source"] for p in passages for s in checked_passage(engine_name, logs, p,
                                                                             evaluate.SOURCES[locale][1][p], locale)["sentences"])
    return {"error": errors / max(1, units), "measure": measure, "cer": char_errors / chars if chars else None,
            "heard": evaluate.normalize_chars(locale, heard) if locale[:2] in ("ja", "zh") else heard,
            "chrf": evaluate.chrf(" ".join(references), " ".join(captions)),
            "lag": sum(lags) / len(lags), "after": sum(after) / max(1, len(after))}


def test_to_english_llamacpp(work, args):
    return to_english("llamaCpp", work, args)


def test_to_english_mlx(work, args):
    return to_english("mlx", work, args)


# The second pass (Hy-MT2 7B on llama.cpp) revising Japanese → English captions during pauses. Measured 2026-10-26
# (M4, all four passages): chrF 62.1 first pass → 64.6 revised, 7 of 14 checked captions revised, a median 2.8 s
# after they first showed; live captions unchanged. On meeting + questions: 53.0 → 56.7, 6 revised.
SECOND_PASS_PASSAGES = ["meeting", "questions"]
SECOND_PASS_CHRF = 50


def test_second_pass(work, args):
    """Japanese speech with the 7B second pass: it runs, revises some captions, and the English as finally shown is
    at least as close to the reference as the first pass was."""
    require_models(("Nemotron (all languages)", "nemotron-asr-multilingual-560ms"), *list(NEEDED.items())[1:],
                   LIVE["llamaCpp"], ("Hy-MT2 7B", "Hy-MT2-7B-Q4_K_M.gguf"))
    logs = os.path.join(work, "second-pass")
    cmd = [sys.executable, "-I", os.path.join(ROOT, "scripts", "evaluate.py"), "--revision", "localLLMLarge",
           "--engine", "llamaCpp", "--source", "ja-JP", "--keep-logs", logs]
    for p in SECOND_PASS_PASSAGES:
        cmd += ["--passage", p]
    subprocess.run(cmd, check=True, capture_output=True)
    references, first, final, revised = [], [], [], 0
    for p in SECOND_PASS_PASSAGES:
        r = checked_passage("llamaCpp", logs, p, evaluate.JA[p], "ja-JP")
        log = open(os.path.join(logs, f"{p}.log"), encoding="utf-8").read()
        assert "LLM hy-mt2-7b-q4 " in log, f"{p}: the 7B didn't translate anything"
        references.append(evaluate.strip_markup(evaluate.PASSAGES[p]))
        first.append(" ".join(s["translation"] for s in r["sentences"]))
        final.append(" ".join(s["final"] for s in r["sentences"]))
        revised += sum(1 for s in r["sentences"] if "revisedAfterMs" in s)
    before = evaluate.chrf(" ".join(references), " ".join(first))
    after = evaluate.chrf(" ".join(references), " ".join(final))
    assert revised > 0, "no caption was revised"
    assert after >= before, f"revisions made the English worse: chrF {before:.1f} → {after:.1f}"
    assert after >= SECOND_PASS_CHRF, f"revised English chrF {after:.1f} (floor {SECOND_PASS_CHRF})"
    peak, estimate = memory_checked(logs, SECOND_PASS_PASSAGES)
    return (f"{revised} captions revised, chrF {before:.1f} → {after:.1f}, "
            f"memory {peak / 2 ** 30:.1f} GB (estimate {estimate / 2 ** 30:.1f})")


SMALL_ID, LARGE_ID = "hy-mt2-1.8b-q4", "hy-mt2-7b-q4"
LARGE = ("Hy-MT2 7B", "Hy-MT2-7B-Q4_K_M.gguf")


def resident(pid):
    out = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return int(out) * 1024 if out.isdigit() else 0


def log_time(log, pattern):
    """Seconds after launch of the first log line matching `pattern`, or None."""
    m = re.search(r"^\[ *([\d.]+)\] " + pattern, log, re.M)
    return float(m.group(1)) if m else None


def listening_with_both_models(work, name, **hooks):
    """The app listening to the meeting passage (English → Japanese) with the 1.8B live and the 7B second pass,
    with extra test hooks. Returns (pid, log path, audio seconds) once both models are loaded."""
    require_models(*NEEDED.items(), LIVE["llamaCpp"], LARGE)
    audio, log = os.path.join(work, f"{name}.aiff"), os.path.join(work, f"{name}.log")
    say(evaluate.PASSAGES["meeting"] + " [[slnc 3000]]", out=audio)
    duration = float(re.search(r"estimated duration: ([\d.]+)", subprocess.run(
        ["afinfo", audio], capture_output=True, text=True).stdout).group(1))
    settings(translation={"backend": "localLLM", "revision": "localLLMLarge", "localEngine": "llamaCpp"})
    launch(dict({"UT_AUDIO_FILE": audio, "UT_AUTOSTART": "1", "UT_DEBUG_LOG": log}, **hooks))
    assert wait_for(log, rf"MEMORY loaded {LARGE_ID}", 90), "the 7B second pass never loaded"
    assert wait_for(log, rf"MEMORY loaded {SMALL_ID}", 5), "the 1.8B never loaded"
    pid = subprocess.run(["pgrep", "-nx", "UniversalTranslator"], capture_output=True, text=True).stdout.strip()
    assert pid, "the app isn't running"
    return int(pid), log, duration


def test_memory_release(work, args):
    """Measured 2026-12-03: the models (7.3 GB wired with the 7B) stayed in memory from the first Start until quit.
    Now they're freed a while after listening stops: here 5 s (UT_IDLE_RELEASE) after a stop at the passage's end."""
    stop_at = 75  # seconds after launch: the passage (about 30 s) has been heard; checked against the log below
    pid, log, duration = listening_with_both_models(work, "memory-release", UT_STOP_AT=str(stop_at),
                                                    UT_IDLE_RELEASE="5")
    peak, deadline = 0, time.time() + stop_at + 60
    while not wait_for(log, r"MEMORY released", 0.5):
        peak = max(peak, resident(pid))
        assert time.time() < deadline, "the models were never freed after Stop Listening"
    assert wait_for(log, rf"MEMORY released {SMALL_ID} \(idle\)", 5) and \
        wait_for(log, rf"MEMORY released {LARGE_ID} \(idle\)", 5), "not every translation model was freed"
    text = open(log, encoding="utf-8").read()
    released = log_time(text, "MEMORY released")
    # Log times count from the app's first log line, a moment after launch.
    assert released >= stop_at + 4, f"freed {released:.1f} s after launch, before the delay after the stop ({stop_at} s)"
    assert stalled_at(evaluate.PASSAGES["meeting"], text) is None, "the passage wasn't heard to its end before the stop"
    time.sleep(3)  # llama.cpp frees off the main thread
    after = resident(pid)
    models = sum(os.path.getsize(os.path.join(MODELS, f)) for f in (LIVE["llamaCpp"][1], LARGE[1]))
    assert peak - after >= 0.8 * models, \
        f"resident memory {peak / 2 ** 30:.1f} → {after / 2 ** 30:.1f} GB after the release; the models are {models / 2 ** 30:.1f} GB"
    return f"{peak / 2 ** 30:.1f} GB while listening → {after / 2 ** 30:.1f} GB {released - stop_at:.0f} s after Stop"


def test_memory_pressure(work, args):
    """macOS reporting memory pressure while listening frees the 7B second pass (the models are wired memory, which
    macOS can't reclaim itself); the 1.8B keeps captioning. UT_MEMORY_PRESSURE_AT reports it as macOS would."""
    pid, log, duration = listening_with_both_models(work, "memory-pressure", UT_MEMORY_PRESSURE_AT="20:warning")
    peak, deadline = 0, time.time() + 60
    while not wait_for(log, rf"MEMORY released {LARGE_ID} \(pressure\)", 0.5):
        peak = max(peak, resident(pid))
        assert time.time() < deadline, "memory pressure didn't free the 7B"
    released = log_time(open(log, encoding="utf-8").read(), rf"MEMORY released {LARGE_ID}")
    time.sleep(3)
    after = resident(pid)
    # The rest of the passage, then a little for its last caption.
    started = log_time(open(log, encoding="utf-8").read(), "ENDPOINT") or 0
    time.sleep(max(0, started + duration + 3 - released))
    quit_app()
    text = open(log, encoding="utf-8").read()
    assert not re.search(rf"MEMORY released {SMALL_ID}", text), "the live model was freed while listening"
    after_lines = re.findall(r"^\[ *([\d.]+)\] (SENTENCE|LLM hy-mt2-7b-q4) ", text, re.M)
    finished_after = [t for t, kind in after_lines if kind == "SENTENCE" and float(t) > released]
    seven_after = [t for t, kind in after_lines if kind.startswith("LLM") and float(t) > released + 1]
    assert finished_after, "no caption finished after the 7B was freed"
    assert not seven_after, f"the 7B translated again at {seven_after[0]} s after it was freed"
    size = os.path.getsize(os.path.join(MODELS, LARGE[1]))
    assert peak - after >= 0.8 * size, \
        f"resident memory {peak / 2 ** 30:.1f} → {after / 2 ** 30:.1f} GB; the 7B is {size / 2 ** 30:.1f} GB"
    return (f"{peak / 2 ** 30:.1f} → {after / 2 ** 30:.1f} GB at {released:.0f} s, "
            f"{len(finished_after)} captions finished after")


def swapped_out():
    """Bytes macOS has swapped out since boot."""
    out = subprocess.run(["vm_stat"], capture_output=True, text=True).stdout
    return int(re.search(r"Swapouts:\s+(\d+)", out).group(1)) * 16384


def pressure_level():
    """macOS's kern.memorystatus_vm_pressure_level: 1 normal, 2 warning, 4 critical."""
    return int(subprocess.run(["sysctl", "-n", "kern.memorystatus_vm_pressure_level"],
                              capture_output=True, text=True).stdout.strip() or 1)


def test_memory_squeeze(work, args):
    """memory_pressure fakes the signal; this takes memory from macOS until it really reports pressure, then gives the
    app 5 s to free the 7B. On 2026-12-17 (macOS 15.8, M4, 24 GB) this caught the app's pressure DispatchSource never
    firing while the level read 'warning' (a bare process with that source got nothing either), so the app now reads
    the level itself. The same day the warning came 3 s before the first swap-out, or after 167 MB when memory went
    faster."""
    if not args.squeeze:
        raise Skip("takes memory until macOS reports pressure: pass --squeeze")
    pid, log, _ = listening_with_both_models(work, "memory-squeeze")
    page = os.urandom(16384)  # every page different from a run of zeros: the compressor can't shrink it
    held, start, limit = [], swapped_out(), 20 * 2 ** 30
    try:
        while pressure_level() == 1:
            assert len(held) * 2 ** 28 < limit, "macOS reported no pressure with 20 GB taken"
            held.append(bytearray(page) * (2 ** 28 // 16384))
            time.sleep(0.1)
        taken, warned = len(held) * 2 ** 28, time.time()
        freed = wait_for(log, rf"MEMORY released {LARGE_ID} \(pressure\)", 5)
        swapped = swapped_out() - start
    finally:
        held.clear()
    text = open(log, encoding="utf-8").read()
    quit_app()
    assert freed, f"macOS reported pressure with {taken / 2 ** 30:.2f} GB taken, and 5 s later the 7B wasn't freed"
    assert re.search(r"MEMORY pressure (warning|critical)", text), "the 7B was freed without a pressure report"
    return (f"pressure with {taken / 2 ** 30:.2f} GB taken; 7B freed within {time.time() - warned:.0f} s; "
            f"{swapped / 2 ** 20:.0f} MB swapped by then")


def test_memory_reconfigure(work, args):
    """2026-12-22, on a real call: with the live translator switched to None mid-session, the 1.8B and 7B stayed
    loaded (5.5 GB) though nothing used them, so macOS's warning freed nothing. Settings changed while listening now
    free what the new choices don't use (UT_TRANSLATION_AT changes them as Settings would)."""
    pid, log, _ = listening_with_both_models(work, "memory-reconfigure", UT_TRANSLATION_AT="25:none,localLLMLarge")
    peak = resident(pid)
    assert wait_for(log, rf"MEMORY released {SMALL_ID} \(unused\)", 40), "the 1.8B stayed loaded with no live translator"
    assert wait_for(log, rf"MEMORY released {LARGE_ID} \(unused\)", 5), \
        "the 7B stayed loaded with no live translator (there's no second pass without one)"
    time.sleep(3)  # llama.cpp frees off the main thread
    after = resident(pid)
    quit_app()
    models = sum(os.path.getsize(os.path.join(MODELS, f)) for f in (LIVE["llamaCpp"][1], LARGE[1]))
    assert peak - after >= 0.8 * models, \
        f"resident memory {peak / 2 ** 30:.1f} → {after / 2 ** 30:.1f} GB; the models are {models / 2 ** 30:.1f} GB"
    return f"{peak / 2 ** 30:.1f} → {after / 2 ** 30:.1f} GB after switching the live translator to None"


def test_memory_pressure_reenable(work, args):
    """The response to pressure fires when the level changes, so turning the second pass off and on during a warning
    loaded the 7B again and kept it. Now a start or settings change under pressure doesn't load it."""
    pid, log, _ = listening_with_both_models(work, "memory-reenable", UT_MEMORY_PRESSURE_AT="20:warning",
                                             UT_TRANSLATION_AT="28:localLLM,off;36:localLLM,localLLMLarge")
    assert wait_for(log, rf"MEMORY released {LARGE_ID} \(pressure\)", 40), "pressure didn't free the 7B"
    assert wait_for(log, r"REVISE off: memory pressure at start", 30), \
        "turning the second pass back on under pressure didn't hold the 7B back"
    time.sleep(5)
    text = open(log, encoding="utf-8").read()
    quit_app()
    released = log_time(text, rf"MEMORY released {LARGE_ID}")
    reloads = [float(t) for t in re.findall(rf"^\[ *([\d.]+)\] MEMORY loaded {LARGE_ID}", text, re.M) if float(t) > released]
    assert not reloads, f"the 7B loaded again at {reloads[0]:.1f} s under pressure"
    assert re.search(rf"MEMORY loaded {SMALL_ID}|^\[ *[\d.]+\] LIVE", text, re.M), "live captions stopped"
    return f"7B freed at {released:.0f} s and not loaded again when the second pass was turned back on"


def test_engine_llamacpp(work, args):
    return engine("llamaCpp", work, args)


def test_engine_mlx(work, args):
    return engine("mlx", work, args)


TAP_TEXT = "Where is the nearest train station? How long does it take to get there on foot?"


def test_system_audio(work, args):
    try:
        launch({"UT_DEBUG_LOG": ".build/relative/tap.log"}, via_open=True)
        raise AssertionError("an app started with open was given a relative log path")
    except ValueError:
        pass
    require_models(*NEEDED.items(), LIVE["llamaCpp"])
    settings(audioSource="systemAudio")
    audio, log = os.path.join(work, "tap.aiff"), os.path.join(work, "tap.log")
    # Silence first, so the tap (which mutes the process) is in place before the speech starts.
    say("[[slnc 6000]] Where is the nearest train station? [[slnc 1200]] "
        "How long does it take to get there on foot? [[slnc 2500]]", audio)
    player = subprocess.Popen(["afplay", audio])
    time.sleep(0.3)
    launch({"UT_TAP_PID": str(player.pid), "UT_DEBUG_LOG": log, "UT_AUTOSTART": "1"}, via_open=True)
    player.wait()
    time.sleep(4)
    quit_app()
    heard = sentences(open(log, encoding="utf-8").read()) if os.path.exists(log) else []
    assert heard, ("nothing heard from the tapped process. If macOS didn't ask, allow Universal Translator under "
                   "System Settings → Privacy & Security → Screen & System Audio Recording (ad-hoc builds lose it "
                   "on every rebuild)")
    rate, _ = evaluate.wer(TAP_TEXT, " ".join(s["source"] for s in heard))
    assert rate <= 0.15, f"word error rate {rate:.0%}: {[s['source'] for s in heard]}"
    return f"{len(heard)} sentences from the tapped process, WER {rate:.0%}"


MIC_TEXT = ("Good morning everyone, and thanks for joining the call. "
            "Today I want to talk about the launch timeline and the budget.")


def test_mic(work, args):
    if not args.speaker:
        raise Skip("plays speech out loud: pass --speaker")
    require_models(*NEEDED.items(), LIVE["llamaCpp"])
    settings(audioSource="microphone")
    log = os.path.join(work, "mic.log")
    launch({"UT_DEBUG_LOG": log, "UT_AUTOSTART": "1"})
    assert wait_for(log, r"ENDPOINT vad=", 30), "the app didn't start listening"
    time.sleep(2)
    say(MIC_TEXT)
    time.sleep(5)
    quit_app()
    heard = sentences(open(log, encoding="utf-8").read())
    assert heard, ("nothing heard: check the terminal's microphone permission (System Settings → Privacy & "
                   "Security → Microphone) and the speaker volume")
    rate, _ = evaluate.wer(MIC_TEXT, " ".join(s["source"] for s in heard))
    assert rate <= 0.15, f"word error rate {rate:.0%}: {[s['source'] for s in heard]}"
    return f"{len(heard)} sentences from the microphone, WER {rate:.0%}"


TESTS = [("first_run_gate", test_first_run_gate), ("dock", test_dock), ("overlay_display", test_overlay_display),
         ("overlay_grip", test_overlay_grip), ("reading_aid", test_reading_aid),
         ("reading_aid_settings", test_reading_aid_settings), ("translation_settings", test_translation_settings),
         ("model_import", test_model_import),
         ("mixed_scoring", test_mixed_scoring), ("sloppy_scoring", test_sloppy_scoring), ("stall_capture", test_stall_capture), ("transcript", test_transcript), ("diagnostics", test_diagnostics),
         ("engine_llamacpp", test_engine_llamacpp),
         ("engine_mlx", test_engine_mlx), ("to_english_llamacpp", test_to_english_llamacpp),
         ("to_english_mlx", test_to_english_mlx), ("two_way", test_two_way), ("sloppy_two_way", test_sloppy_two_way), ("second_listening", test_second_listening), ("second_pass", test_second_pass),
         ("memory_release", test_memory_release), ("memory_pressure", test_memory_pressure),
         ("memory_squeeze", test_memory_squeeze), ("memory_reconfigure", test_memory_reconfigure),
         ("memory_pressure_reenable", test_memory_pressure_reenable),
         ("system_audio", test_system_audio), ("mic", test_mic)]


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--only", action="append", choices=[n for n, _ in TESTS])
    p.add_argument("--speaker", action="store_true", help="allow the microphone test (plays speech out loud)")
    p.add_argument("--squeeze", action="store_true", help="allow the real memory-pressure test (the Mac swaps briefly)")
    p.add_argument("--quick", action="store_true", help="fewer passages per engine (see above)")
    p.add_argument("--keep", metavar="DIR", help="keep logs here")
    args = p.parse_args()
    if not os.access(BIN, os.X_OK):
        sys.exit(f"No app at {APP}: run scripts/build-app.sh")
    if subprocess.run(["pgrep", "-x", "UniversalTranslator"], capture_output=True).returncode == 0:
        sys.exit("Universal Translator is running (another tier3 run, or the app itself): quit it first")

    work = os.path.abspath(args.keep) if args.keep else tempfile.mkdtemp(prefix="ut-tier3-")
    os.makedirs(work, exist_ok=True)
    print(f"tier3: macOS {platform.mac_ver()[0]}, logs in {work}")
    results = []
    try:
        for name, test in TESTS:
            if args.only and name not in args.only:
                continue
            started = time.time()
            try:
                detail = test(work, args)
                results.append((name, "pass", detail))
            except Skip as e:
                results.append((name, "skip", str(e)))
            except (AssertionError, subprocess.CalledProcessError) as e:
                results.append((name, "FAIL", str(e) or type(e).__name__))
            finally:
                quit_app()
            print(f"  {results[-1][1]:4}  {name:16} {time.time() - started:5.0f} s  {results[-1][2]}", flush=True)
    finally:
        subprocess.run(["defaults", "delete", SUITE], capture_output=True)
        if not args.keep:
            shutil.rmtree(work, ignore_errors=True)
    counts = {k: sum(1 for r in results if r[1] == k) for k in ("pass", "FAIL", "skip")}
    print(f"tier3: {counts['pass']} passed, {counts['FAIL']} failed, {counts['skip']} skipped")
    for name, status, detail in results:
        if status == "skip":
            print(f"  skipped {name}: {detail}")
    sys.exit(1 if counts["FAIL"] else 0)


if __name__ == "__main__":
    main()
