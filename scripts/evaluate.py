#!/usr/bin/env python3
"""Headless evaluation of live translation quality-of-experience.

Synthesizes test passages with macOS `say`, plays each through the built app in real time
(UT_AUDIO_FILE) with isolated settings (UT_DEFAULTS_SUITE), and summarizes the debug log:

  live latency        time per live translation update (p50 / p95)
  first output        time from the first stable source word of an utterance to its first caption, and from the
                      first spoken word (in Japanese and Chinese no word is stable before the utterance ends)
  finish latency      time from the end of an utterance to its final translation on screen
  after speech        time from the end of the speaker's speech to the final translation on screen
  turn                end-of-turn detection delay (end of speech → turn ended) and how it was decided
  erasure (NE)        visible characters taken back / final length (lower = steadier captions);
                      "committed" counts only text shown as final
  replaced            utterances whose final translation contradicted committed text
  revisions           second-pass revisions applied / evaluated
  memory              the app's peak resident memory, beside the estimate Settings shows (MemoryEstimate)
  WER / CER           recognition error against the script: word error rate for English and Korean, character
                      error rate for Japanese and Chinese (Korean also shows its CER: spacing varies)
  chrF                how close the captions, as finally shown (after any second-pass revision), are to the
                      passage's reference translation: character n-gram F-score, 0-100; "first pass" is the same
                      before revisions, and "revised … s later" how long after its caption a revision landed

--source picks the speech language and its macOS voice (SOURCES): en-US (Samantha), ja-JP (Kyoko), zh-CN (Tingting),
zh-TW (Meijia), ko-KR (Yuna). Every language has the same four passages; each serves as the reference translation for
the others (the English ones for ja/zh/ko → en, the Japanese ones for en → ja).

--prompt auto|<locale> runs the multilingual Nemotron with that language prompt (UT_NEMOTRON_PROMPT) instead of the
speech locale's; --turn-reset restarts its stream after every turn (UT_NEMOTRON_TURN_RESET), so the language tag it
writes once per stream is per turn. --mixed plays English (Samantha) and Japanese (Kyoko) in one file, alternating
segment by segment (the passages' pauses split them; each is said in one language, then the other, as an interpreter
would), plus "short" (one-word turns, English words inside Japanese), and reports per segment the language the
turns came out in (their script, and the model's tag), Japanese CER and English WER: the two-way captions question.
With Chinese or Korean speech (or English captioned in them) the other language is that one (its passages, no
"short"). --two-way turns the app's two-way captions on (no test hooks needed) and adds, per spoken language, how
many sentences were captioned in the other language, their chrF against the other language's passage text and the
first-caption lag.

--sloppy plays a messy meeting made on purpose: by default two technical passages (Windows guests on Debian KVM
hosts: UEFI and swtpm, VirtIO SCSI and the virtio-win drivers, VFIO passthrough; then the Japanese side's questions),
English and Japanese alternating as with --mixed, one English part 14 dB quieter, two Japanese voices chatting 18 dB
under it throughout (once coming forward to -6 dB), and English asides over the Japanese parts. It reports --mixed's
results for the foreground, how much of each layer was recognized, and how many turns ended and how often recognition
restarted. Run it with and without --two-way to compare.

--script-only LLM_BENCH skips the app and the speech: it translates the scripts sentence by sentence and scores them,
which separates the translation model's share of chrF from recognition and streaming.

usage: scripts/evaluate.py [--source en-US|ja-JP|zh-CN|zh-TW|ko-KR] [--target ja] [--script-only LLM_BENCH]
                           [--live apple|appleIntelligence|lmStudio|none]
                           [--revision off|appleHighFidelity|appleIntelligence|lmStudio]
                           [--stability 0.5] [--passage NAME] [--vad silero|energy] [--turn on|off]
Build the app first (scripts/build-app.sh).
"""
import argparse
import collections
import json
import os
import plistlib
import re
import statistics
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP = os.path.join(ROOT, "build", "Universal Translator.app", "Contents", "MacOS", "UniversalTranslator")
SUITE = "ut.eval"

PASSAGES = {
    "meeting": "Good morning everyone, and thanks for joining the call. Today I want to walk through three things: "
               "the launch timeline, the budget, and the hiring plan. [[slnc 700]] First, the timeline. We were hoping "
               "to ship in March, but because the vendor delivered the hardware late, we are now looking at the end of "
               "April. [[slnc 900]] That gives us about six weeks to finish testing, which is tight but doable if we keep "
               "the scope where it is. [[slnc 1200]] Any questions so far?",
    "technical": "The new caching layer sits between the application servers and the database. [[slnc 600]] When a "
                 "request comes in, we first check whether the result is already cached, and if it is, we return it "
                 "immediately without touching the database. [[slnc 800]] Otherwise we run the query, store the result "
                 "with a five minute expiry, and then respond. [[slnc 700]] In our tests this cut the average response "
                 "time from two hundred milliseconds to about forty.",
    "questions": "Where is the nearest train station? [[slnc 1200]] How long does it take to get there on foot? "
                 "[[slnc 1200]] Could you recommend a good place for lunch nearby? [[slnc 1200]] Thank you so much, "
                 "that is really helpful.",
    "monologue": "So what I keep coming back to is that the people who actually use the product every day are not the "
                 "people who buy it and that means the feedback we get from sales is always one step removed from what "
                 "is really happening on the ground which is why I think we need to spend more time with the support "
                 "team and less time in planning meetings that only include managers.",
}

# The same four passages in Japanese, Chinese (Simplified for zh-CN, Taiwanese wording in Traditional for zh-TW) and
# Korean, pauses in the same places. Each language's passages are the reference translation for speech in another:
# the English above for ja/zh/ko → en, and the Japanese for en → ja.
JA = {
    "meeting": "皆さん、おはようございます。会議にご参加いただきありがとうございます。今日は三つのことについてお話ししたいと思います。"
               "発売のスケジュール、予算、そして採用計画です。[[slnc 700]] まず、スケジュールです。3月の出荷を目指していましたが、"
               "ベンダーからのハードウェアの納品が遅れたため、現在は4月末を見込んでいます。[[slnc 900]] テストを終えるまで約6週間ですが、"
               "範囲を今のままに保てば、厳しいながらも可能です。[[slnc 1200]] ここまでで何か質問はありますか？",
    "technical": "新しいキャッシュ層は、アプリケーションサーバーとデータベースの間にあります。[[slnc 600]] リクエストが来ると、"
                 "まず結果がすでにキャッシュされているかを確認し、キャッシュされていれば、データベースにアクセスせずにすぐに返します。"
                 "[[slnc 800]] そうでなければ、クエリを実行し、結果を5分間の有効期限付きで保存してから応答します。[[slnc 700]] "
                 "テストでは、これにより平均応答時間が200ミリ秒から約40ミリ秒に短縮されました。",
    "questions": "一番近い駅はどこですか？[[slnc 1200]] 歩いてどのくらいかかりますか？[[slnc 1200]] "
                 "この近くでおすすめのランチの場所はありますか？[[slnc 1200]] 本当にありがとうございます、とても助かります。",
    "monologue": "結局私が何度も考えてしまうのは、毎日実際に製品を使っている人たちは、それを購入する人たちではないということで、"
                 "つまり営業から得られるフィードバックは、現場で実際に起きていることから常に一歩離れているということで、"
                 "だからこそ私たちはサポートチームともっと時間を過ごし、マネージャーだけが参加する企画会議に使う時間を減らすべきだと思うんです。",
}
ZH_CN = {
    "meeting": "大家早上好，感谢各位参加这次电话会议。今天我想讲三件事：发布时间表、预算和招聘计划。[[slnc 700]] "
               "首先是时间表。我们原本希望在三月发货，但由于供应商交付硬件延迟，现在预计要到四月底。[[slnc 900]] "
               "这样我们大约有六周时间完成测试，时间很紧，但只要保持现有范围，还是可以做到的。[[slnc 1200]] 到目前为止有什么问题吗？",
    "technical": "新的缓存层位于应用服务器和数据库之间。[[slnc 600]] 当请求进来时，我们先检查结果是否已经缓存，如果已经缓存，"
                 "就直接返回，不访问数据库。[[slnc 800]] 否则，我们执行查询，把结果以五分钟的过期时间保存起来，然后再响应。"
                 "[[slnc 700]] 在我们的测试中，这把平均响应时间从两百毫秒降到了大约四十毫秒。",
    "questions": "最近的火车站在哪里？[[slnc 1200]] 走路过去要多长时间？[[slnc 1200]] 你能推荐附近一个吃午饭的好地方吗？"
                 "[[slnc 1200]] 非常感谢，这真的很有帮助。",
    "monologue": "所以我一直在想的是，每天真正使用产品的人并不是购买产品的人，这意味着我们从销售那里得到的反馈总是和实际发生的情况"
                 "隔着一层，这就是为什么我认为我们需要花更多时间和支持团队在一起，少花时间开那些只有经理参加的规划会议。",
}
ZH_TW = {
    "meeting": "大家早安，感謝各位參加這次電話會議。今天我想談三件事：上市時程、預算和招募計畫。[[slnc 700]] "
               "首先是時程。我們原本希望在三月出貨，但因為供應商交付硬體延遲，現在預計要到四月底。[[slnc 900]] "
               "這樣我們大約有六週的時間完成測試，時間很緊，但只要維持目前的範圍，還是做得到的。[[slnc 1200]] 到目前為止有什麼問題嗎？",
    "technical": "新的快取層位於應用程式伺服器和資料庫之間。[[slnc 600]] 當請求進來時，我們會先檢查結果是否已經快取，如果已經快取，"
                 "就直接回傳，不存取資料庫。[[slnc 800]] 否則，我們會執行查詢，把結果以五分鐘的有效期限儲存起來，然後再回應。"
                 "[[slnc 700]] 在我們的測試中，這讓平均回應時間從兩百毫秒降到大約四十毫秒。",
    "questions": "最近的火車站在哪裡？[[slnc 1200]] 走路過去要多久？[[slnc 1200]] 你可以推薦附近一個吃午餐的好地方嗎？"
                 "[[slnc 1200]] 非常謝謝你，這真的很有幫助。",
    "monologue": "所以我一直在想的是，每天真正在使用產品的人並不是購買產品的人，這表示我們從業務那邊得到的回饋總是和實際發生的狀況"
                 "隔了一層，這就是為什麼我認為我們需要花更多時間跟客服團隊相處，少花時間開那些只有主管參加的規劃會議。",
}
KO = {
    "meeting": "여러분 안녕하세요, 통화에 참여해 주셔서 감사합니다. 오늘은 세 가지를 살펴보려고 합니다. 출시 일정, 예산, 그리고 "
               "채용 계획입니다. [[slnc 700]] 먼저 일정입니다. 3월에 출시하기를 바랐지만, 공급업체가 하드웨어를 늦게 납품해서 "
               "지금은 4월 말을 예상하고 있습니다. [[slnc 900]] 그러면 테스트를 마치는 데 약 6주가 남는데, 범위를 지금대로 "
               "유지한다면 빠듯하지만 가능합니다. [[slnc 1200]] 지금까지 질문 있으신가요?",
    "technical": "새 캐시 계층은 애플리케이션 서버와 데이터베이스 사이에 있습니다. [[slnc 600]] 요청이 들어오면 먼저 결과가 이미 "
                 "캐시되어 있는지 확인하고, 캐시되어 있으면 데이터베이스를 거치지 않고 바로 반환합니다. [[slnc 800]] 그렇지 "
                 "않으면 쿼리를 실행하고, 결과를 5분 만료 시간으로 저장한 다음 응답합니다. [[slnc 700]] 테스트에서 이를 통해 "
                 "평균 응답 시간이 200밀리초에서 약 40밀리초로 줄었습니다.",
    "questions": "가장 가까운 기차역이 어디예요? [[slnc 1200]] 걸어서 얼마나 걸려요? [[slnc 1200]] 근처에 점심 먹기 좋은 곳을 "
                 "추천해 주실 수 있나요? [[slnc 1200]] 정말 감사합니다, 정말 도움이 많이 됐어요.",
    "monologue": "그래서 제가 계속 생각하게 되는 건 매일 실제로 제품을 사용하는 사람들은 제품을 구매하는 사람들이 아니라는 거고 "
                 "그 말은 영업팀에서 받는 피드백이 항상 현장에서 실제로 일어나는 일과 한 단계 떨어져 있다는 뜻이고 그래서 저는 "
                 "우리가 지원팀과 더 많은 시간을 보내고 관리자들만 참여하는 기획 회의에는 시간을 덜 써야 한다고 생각합니다.",
}
# Speech locale → the macOS voice that speaks it and its passages.
SOURCES = {"en-US": ("Samantha", PASSAGES), "ja-JP": ("Kyoko", JA), "zh-CN": ("Tingting", ZH_CN),
           "zh-TW": ("Meijia", ZH_TW), "ko-KR": ("Yuna", KO)}
# Target language → reference translations of the passages.
REFERENCES = {"en": PASSAGES, "ja": JA, "zh": ZH_CN, "ko": KO}


def defaults_for(args):
    settings = {
        "targetLanguage": args.target,
        "sourceLocale": args.source,
        "hasCompletedFirstRun": True,
        "recognizer": args.recognizer,
        "twoWay": args.two_way,
        "secondListening": getattr(args, "second_listening", False),
        "translation": {"backend": args.live, "revision": args.revision, "localEngine": args.engine, "liveModel": args.live_model, "lmStudioURL": args.lmstudio_url,
                        "lmStudioModel": args.lmstudio_model, "lmStudioTemplate": args.lmstudio_template},
        "timing": {"stability": args.stability, "neuralVAD": args.vad == "silero", "smartTurn": args.turn == "on"},
    }
    if getattr(args, "sensitivity", None) is not None:
        settings["micSensitivity"] = args.sensitivity
    return {"settings.v1": json.dumps(settings).encode()}


def asleep_since(total, awake):
    """Seconds the Mac slept since `total`/`awake` were read from CLOCK_MONOTONIC_RAW and CLOCK_UPTIME_RAW: both are
    immune to clock changes, and only the second stops while the Mac sleeps."""
    return (time.clock_gettime(time.CLOCK_MONOTONIC_RAW) - total) - (time.clock_gettime(time.CLOCK_UPTIME_RAW) - awake)


def run_passage(name, text, args, workdir, audio=None):
    """Plays `text` (or the prebuilt `audio`: then `text` is None and recognition isn't scored here) through the app."""
    log = os.path.join(workdir, f"{name}.log")
    if audio is None:
        audio = os.path.join(workdir, f"{name}.aiff")
        subprocess.run(["say", "-v", args.voice, "-r", "175", "-o", audio, text + " [[slnc 2500]]"], check=True)
    duration = float(re.search(r"estimated duration: ([\d.]+)", subprocess.run(
        ["afinfo", audio], capture_output=True, text=True).stdout).group(1))
    subprocess.run(["defaults", "delete", SUITE], capture_output=True)
    subprocess.run(["defaults", "import", SUITE, "-"], input=plistlib.dumps(defaults_for(args)), check=True)
    env = dict(os.environ, UT_DEFAULTS_SUITE=SUITE, UT_AUDIO_FILE=audio, UT_DEBUG_LOG=log, UT_AUTOSTART="1")
    if args.prompt:
        env["UT_NEMOTRON_PROMPT"] = args.prompt
    if args.turn_reset:
        env["UT_NEMOTRON_TURN_RESET"] = "1"
    if args.offer:
        env["UT_TWO_WAY_LANGUAGES"] = args.offer
    proc = subprocess.Popen([APP], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    # The app stopped logging well before the end (seen with llama.cpp, no crash): record what it's doing. While the
    # passage is being spoken the log never rests for long, so 5 s of quiet then is a stall; caught only at the end
    # (10 s quiet), one in a passage's last 10 s would go unrecorded.
    sample = os.path.join(workdir, f"{name}.sample.txt")
    launched = time.time()
    clocks = (time.clock_gettime(time.CLOCK_MONOTONIC_RAW), time.clock_gettime(time.CLOCK_UPTIME_RAW))
    peak_rss = 0   # the app's largest resident memory while the passage played, in bytes
    # The passage plays from when the app starts listening (ENDPOINT), not from launch. Seen 2026-10-26: a first launch
    # from a new folder took about 12 s to start, and stopping the app at launch + duration cut off the passage's last
    # 12 s, which looked like the app had stalled (likely the occasional stall seen on a first passage).
    deadline, listening_at, exited = launched + 90, None, None
    while time.time() < deadline:
        time.sleep(0.5)
        if exited is None and proc.poll() is not None:
            exited = (time.time() - launched, proc.returncode)
            print(f"{name}: the app exited on its own {exited[0]:.0f} s after launch (status {exited[1]})",
                  file=sys.stderr)
        if listening_at is None and os.path.exists(log) and \
                "ENDPOINT" in open(log, encoding="utf-8", errors="replace").read():
            listening_at = time.time()
            deadline = listening_at + duration + args.tail
            if listening_at - launched > 5:
                print(f"{name}: slow start, listening {listening_at - launched:.0f} s after launch", file=sys.stderr)
        if proc.poll() is None:
            rss = subprocess.run(["ps", "-o", "rss=", "-p", str(proc.pid)], capture_output=True, text=True).stdout.strip()
            peak_rss = max(peak_rss, int(rss) * 1024 if rss.isdigit() else 0)
        if not os.path.exists(log) or os.path.exists(sample) or proc.poll() is not None:
            continue
        speaking = listening_at is not None and time.time() < listening_at + duration - 2.5
        if speaking and time.time() - os.path.getmtime(log) > 5:
            subprocess.run(["sample", str(proc.pid), "3", "-file", sample], capture_output=True)
    if not os.path.exists(sample) and os.path.exists(log) and time.time() - os.path.getmtime(log) > 10 \
            and proc.poll() is None:
        subprocess.run(["sample", str(proc.pid), "3", "-file", sample], capture_output=True)
    proc.terminate()
    # Seen 2026-10-24 (llama.cpp, while a build ran): the app took over 10 s to quit. Record what it was doing.
    quit_sample = os.path.join(workdir, f"{name}.quit-sample.txt")
    try:
        proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        subprocess.run(["sample", str(proc.pid), "3", "-file", quit_sample], capture_output=True)
        proc.kill()
        proc.wait()
        print(f"{name}: the app took more than 10 s to quit (sampled, then killed)", file=sys.stderr)
    # Seen 2026-11-10: closing the lid slept the Mac 88 s mid-passage. The app's log stopped and resumed, this loop
    # slept too (so took no sample), and the passage scored as 97 % misheard. A run the Mac slept through says nothing
    # about the app: say so (tier3 fails it as "slept", not as the app's fault).
    slept = asleep_since(*clocks)
    if slept > 5:
        print(f"{name}: the Mac slept {slept:.0f} s during the passage", file=sys.stderr)
    if args.keep_logs and os.path.exists(log):
        os.makedirs(args.keep_logs, exist_ok=True)
        subprocess.run(["cp", log, os.path.join(args.keep_logs, f"{name}.log")])
        if slept > 5:
            with open(os.path.join(args.keep_logs, f"{name}.slept.txt"), "w") as f:
                f.write(f"{slept:.0f}\n")
        for kept in (sample, quit_sample):
            if os.path.exists(kept):
                subprocess.run(["cp", kept, args.keep_logs])
    r = parse(open(log, encoding="utf-8").read() if os.path.exists(log) else "")
    r["peakMemory"] = peak_rss
    estimate = re.search(r"\] MEMORY estimate (\d+) of (\d+)", open(log, encoding="utf-8").read() if os.path.exists(log) else "")
    r["memoryEstimate"] = int(estimate.group(1)) if estimate else None
    if args.keep_logs:
        os.makedirs(args.keep_logs, exist_ok=True)
        with open(os.path.join(args.keep_logs, f"{name}.memory.json"), "w") as f:
            json.dump({"peak": peak_rss, "estimate": r["memoryEstimate"]}, f)
    if text is None:
        r["recognition"], r["cer"] = (0.0, 0, "WER"), None
        return r
    heard = " ".join(x.get("source", "") for x in r["sentences"])
    r["recognition"] = recognition_error(args.source, text, heard)
    r["cer"] = None if args.source.startswith("en") else cer(args.source, text, heard)
    reference = REFERENCES.get(args.target.split("-")[0], {}).get(name)
    r["chrf"] = (strip_markup(reference), " ".join(x["final"] for x in r["sentences"])) if reference else None
    r["chrf_first"] = (strip_markup(reference), " ".join(x.get("translation", "") for x in r["sentences"])) \
        if reference else None
    r["slowQuit"] = os.path.exists(quit_sample)
    r["slept"] = slept if slept > 5 else 0
    r["exited"] = exited
    r["startup"] = None if listening_at is None else listening_at - launched
    return r


def parse(log):
    live = [int(m) for m in re.findall(r"\] LIVE +(\d+)ms", log)]
    sentences = [dict(json.loads(m), at=float(t)) for t, m in re.findall(r"^\[ *([\d.]+)\] SENTENCE (\{.*\})$", log, re.M)]
    accepted = len(re.findall(r"\] REVISE .*accept\(", log))
    evaluated = len(re.findall(r"\] REVISE +\d+ms", log))
    turns = [(int(ms), reason) for ms, reason in re.findall(r"\] TURN end .*\(\+(\d+) ms\) p=\S+ (\w+)", log)]
    # Nemotron's finished turns: where they lie in the audio, the stream's language tag, the text.
    langs = [json.loads(m) for m in re.findall(r"\] NEMOTRON lang (\{.*\})$", log, re.M)]
    # A second-pass revision replaces its sentence's caption ("final": what the screen ends up showing).
    for s in sentences:
        s["final"] = s.get("translation", "")
    for t, m in re.findall(r"^\[ *([\d.]+)\] REVISED (\{.*\})$", log, re.M):
        revised = json.loads(m)
        for s in reversed(sentences):
            if s["source"] == revised["source"]:
                s["final"] = revised["translation"]
                s["revisedAfterMs"] = int((float(t) - s["at"]) * 1000)
                break
    # The second listening pass: per finished sentence, what the live recognizer heard, what Whisper heard, its verdict.
    asr2 = [json.loads(m) for m in re.findall(r"\] ASR2 (\{.*\})$", log, re.M)]
    return {"live": live, "sentences": sentences, "revised": accepted, "reviewed": evaluated, "turns": turns,
            "langs": langs, "restarts": len(re.findall(r"\] NEMOTRON reset$", log, re.M)), "asr2": asr2}


def second_listening_langs(r):
    """The finished sentences as turns for `sloppy_scores`, as the live recognizer heard them and as the second
    listening pass left them (Whisper's text where it was accepted). Both cover the same sentences."""
    turn = lambda a, text: {"start": a["start"], "end": a["end"], "tag": "", "text": text}
    live = [turn(a, a["live"]) for a in r["asr2"]]
    final = [turn(a, a["heard"] if a["verdict"] == "accepted" else a["live"]) for a in r["asr2"]]
    return live, final


def caption_delays(sentences):
    """Median and slowest seconds from speech to captions: to the first caption word (from the first spoken word), and
    to the finished caption (from the end of the sentence's speech)."""
    def stat(key):
        v = sorted(x[key] / 1000 for x in sentences if x.get(key, -1) >= 0)
        return (v[len(v) // 2], v[-1]) if v else (float("nan"), float("nan"))
    return {"first": stat("firstOutputAfterSpeechStartMs"), "finished": stat("finishAfterSpeechMs")}


def second_listening_summary(asr2):
    """How the pass went: verdicts, and how long each hearing took and waited for a pause."""
    if not asr2:
        return "second listening pass: no sentences"
    verdicts = collections.Counter(a["verdict"].split(":")[0] for a in asr2)
    ms = sorted(a["ms"] for a in asr2 if a["ms"] > 0)
    waited = sorted(a["waitedMs"] for a in asr2)
    return (f"second listening pass: {len(asr2)} sentences, " + ", ".join(f"{v} {k}" for k, v in verdicts.most_common())
            + (f"; hearing median {ms[len(ms) // 2] / 1000:.1f} s, longest {ms[-1] / 1000:.1f} s" if ms else "")
            + f"; waited median {waited[len(waited) // 2] / 1000:.1f} s, longest {waited[-1] / 1000:.1f} s")


ONES = "zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen " \
       "seventeen eighteen nineteen".split()
TENS = "_ _ twenty thirty forty fifty sixty seventy eighty ninety".split()


def number_words(n):
    if n < 20:
        return ONES[n]
    if n < 100:
        return TENS[n // 10] + ("" if n % 10 == 0 else " " + ONES[n % 10])
    if n < 1000:
        return ONES[n // 100] + " hundred" + ("" if n % 100 == 0 else " " + number_words(n % 100))
    return str(n)


def normalize_words(text):
    text = re.sub(r"\[\[.*?\]\]", " ", text.lower())
    text = re.sub(r"\d+", lambda m: " " + number_words(int(m.group())) + " ", text)
    return re.sub(r"[^a-z' ]+", " ", text).replace("'", "").split()


def edit_rate(r, h):
    d = list(range(len(h) + 1))
    for i in range(1, len(r) + 1):
        prev, d[0] = d[0], i
        for j in range(1, len(h) + 1):
            cur = min(d[j] + 1, d[j - 1] + 1, prev + (r[i - 1] != h[j - 1]))
            prev, d[j] = d[j], cur
    return d[len(h)] / max(1, len(r)), len(r)


def wer(reference, hypothesis):
    return edit_rate(normalize_words(reference), normalize_words(hypothesis))


def strip_markup(text):
    return re.sub(r"\s+", " ", re.sub(r"\[\[.*?\]\]", " ", text)).strip()


KANJI_DIGITS = "〇一二三四五六七八九"
HANGUL_DIGITS = "영일이삼사오육칠팔구"


def cjk_number(n, digits, units):
    """Numbers as they're spoken in Sino-Japanese/Chinese characters or Sino-Korean hangul: 200 → 二百 / 이백."""
    if n == 0:
        return digits[0]
    out = ""
    for unit, value in zip(units, (1000, 100, 10)):
        q, n = divmod(n, value)
        if q:
            out += (digits[q] if q > 1 else "") + unit
    return out + (digits[n] if n else "")


def normalize_chars(locale, text):
    """Characters to compare for a CJK recognition: no spaces or punctuation, digits written as spoken (the
    recognizer writes either), and 两 (two, before a measure word) as 二."""
    text = strip_markup(text).lower()
    if locale.startswith("ko"):
        text = re.sub(r"\d+", lambda m: cjk_number(int(m.group()), HANGUL_DIGITS, "천백십"), text)
    else:
        text = re.sub(r"\d+", lambda m: cjk_number(int(m.group()), KANJI_DIGITS, "千百十"), text)
        text = text.replace("两", "二").replace("兩", "二")
    return re.sub(r"[\W_]+", "", text)


def cer(locale, reference, hypothesis):
    return edit_rate(normalize_chars(locale, reference), normalize_chars(locale, hypothesis))


def korean_words(text):
    text = re.sub(r"\d+", lambda m: cjk_number(int(m.group()), HANGUL_DIGITS, "천백십"), strip_markup(text))
    return [w for w in (re.sub(r"[\W_]+", "", w) for w in text.split()) if w]


def recognition_error(locale, reference, hypothesis):
    """(error rate, reference length, measure): word error rate for languages written with spaces (English,
    Korean), character error rate for Japanese and Chinese."""
    if locale.startswith("ko"):
        return edit_rate(korean_words(reference), korean_words(hypothesis)) + ("WER",)
    if locale.split("-")[0] in ("ja", "zh"):
        return cer(locale, reference, hypothesis) + ("CER",)
    return wer(reference, hypothesis) + ("WER",)


def chrf(reference, hypothesis, order=6, beta=2):
    """chrF (Popović 2015, sacreBLEU's defaults): F-score of character 1–6-grams, spaces removed, recall weighted
    twice; 0–100. Measures how close a translation is to the reference without needing word boundaries."""
    ref, hyp = re.sub(r"\s+", "", reference), re.sub(r"\s+", "", hypothesis)
    precisions, recalls = [], []
    for n in range(1, order + 1):
        r = collections.Counter(ref[i:i + n] for i in range(len(ref) - n + 1))
        h = collections.Counter(hyp[i:i + n] for i in range(len(hyp) - n + 1))
        overlap = sum((r & h).values())
        if h:
            precisions.append(overlap / sum(h.values()))
        if r:
            recalls.append(overlap / sum(r.values()))
    p = statistics.mean(precisions) if precisions else 0.0
    rc = statistics.mean(recalls) if recalls else 0.0
    return 0.0 if p + rc == 0 else 100 * (1 + beta ** 2) * p * rc / (beta ** 2 * p + rc)


def pct(values, q):
    if not values:
        return float("nan")
    values = sorted(values)
    return values[min(len(values) - 1, int(round(q * (len(values) - 1))))]


def summarize(name, r):
    s = r["sentences"]
    live = r["live"][1:] or r["live"]  # first call includes model warm-up
    def mean(key):
        values = [x[key] for x in s if x.get(key, -1) >= 0]
        return statistics.mean(values) if values else float("nan")
    replaced = sum(1 for x in s if x["replacedCommitted"])
    turns = r.get("turns", [])
    turn_ms = statistics.mean([t for t, _ in turns]) if turns else float("nan")
    by_model = sum(1 for _, reason in turns if reason == "model")
    return (f"{name:10s} utt {len(s):2d} | live p50 {pct(live, .5):4.0f} p95 {pct(live, .95):5.0f} ms | "
            f"first {mean('firstOutputMs'):5.0f} ms (from speech start {mean('firstOutputAfterSpeechStartMs'):5.0f}) | finish {mean('finishAfterCompleteMs'):5.0f} ms | "
            f"after speech {mean('finishAfterSpeechMs'):5.0f} ms | turn +{turn_ms:4.0f} ms ({by_model}/{len(turns)} model) | "
            f"NE {mean('normalizedErasure'):.2f} (committed {mean('committedErasure'):.2f}) | "
            f"replaced {replaced}/{len(s)} | revised {r['revised']}/{r['reviewed']}"
            + (f" ({mean('revisedAfterMs') / 1000:.1f} s later)" if any("revisedAfterMs" in x for x in s) else "") + " | "
            f"{r['recognition'][2]} {r['recognition'][0]:.1%}" + (f" (CER {r['cer'][0]:.1%})" if r.get("cer") and
                                                                  r["recognition"][2] != "CER" else "") +
            (f" | chrF {chrf(*r['chrf']):.1f}" if r.get("chrf") else "") +
            (f" (first pass {chrf(*r['chrf_first']):.1f})" if r.get("chrf_first") and r["chrf_first"] != r["chrf"] else "") +
            (f" | memory {r['peakMemory'] / 2 ** 30:.1f} GB (estimate {r['memoryEstimate'] / 2 ** 30:.1f})"
             if r.get("peakMemory") and r.get("memoryEstimate") else "") +
            (" | tags " + ", ".join(f"{t or 'none'} {n}" for t, n in collections.Counter(
                x["tag"] for x in r["langs"]).most_common()) if r.get("langs") else ""))


# --mixed: short turns between the passages' segments, and English words inside Japanese (as they're written in
# Japanese meetings: Latin letters for product names and acronyms). Japanese only.
SHORT = [("en", "So, can everyone see my screen?"), ("ja", "はい、見えます。"), ("en", "Great."),
         ("ja", "ちょっと待ってください。"), ("en", "Yes."), ("ja", "はい。"), ("en", "Okay, thank you."),
         ("ja", "そうですね。"), ("ja", "次のミーティングはZoomでやりましょう。"), ("en", "Sounds good."),
         ("ja", "このPDFをSlackで送ってください。"), ("en", "Sure, I'll send it right after the call."),
         ("ja", "CPUの使用率が高いですね。"), ("en", "Right."), ("ja", "わかりました。"), ("en", "No.")]
# Which language each mixed passage starts in ("other": Japanese, Chinese or Korean), then segment by segment.
MIXED_FIRST = {"meeting": "en", "technical": "other", "questions": "en", "monologue": "en"}
SWITCH_PAUSE = 0.8   # seconds between one language and the other (an interpreter starting)
CJK = re.compile(r"[\u3040-\u30ff\u3400-\u9fff\uf900-\ufaff\uff66-\uff9f々〆ヶ\u1100-\u11ff\u3130-\u318f\uac00-\ud7af]")
# The other language's speech locale for a caption language (English speech captioned in it).
SPEECH_LOCALES = {"ja": "ja-JP", "zh": "zh-CN", "zh-Hans": "zh-CN", "zh-Hant": "zh-TW", "ko": "ko-KR"}


def mixed_other(args):
    """The other language's speech locale in a mixed run: the speech locale unless that's English, else the caption
    language's."""
    return args.source if not args.source.startswith("en") else SPEECH_LOCALES[args.target]


def mixed_names(other):
    return list(MIXED_FIRST) + (["short"] if other.startswith("ja") else [])


def segments(text):
    """A passage split at its [[slnc N]] pauses: [(text, pause after in seconds)]."""
    parts = re.split(r"\[\[slnc (\d+)\]\]", text)
    return [(parts[i].strip(), int(parts[i + 1]) / 1000 if i + 1 < len(parts) else 0) for i in range(0, len(parts), 2)
            if parts[i].strip()]


def mixed_script(name, other="ja-JP"):
    """[(language, text, pause after)] for a mixed passage; the language is "en" or the other's code ("ja", ...)."""
    code = other.split("-")[0]
    if name == "short":
        return [(lang, text, 0.8) for lang, text in SHORT]
    first = "en" if MIXED_FIRST[name] == "en" else code
    second = code if first == "en" else "en"
    texts = {"en": segments(PASSAGES[name]), code: segments(SOURCES[other][1][name])}
    assert len(texts["en"]) == len(texts[code]), name
    out = []
    for (a, pause), (b, _) in zip(texts[first], texts[second]):
        out += [(first, a, SWITCH_PAUSE), (second, b, max(pause, SWITCH_PAUSE))]
    return out


def build_mixed_audio(name, script, workdir, other="ja-JP"):
    """One WAV of the script, each part in its language's voice: (path, [(language, text, start s, end s)])."""
    import wave
    rate, frames, timed, t = 22050, [], [], 0.0
    for i, (lang, text, pause) in enumerate(script):
        part = os.path.join(workdir, f"{name}-{i}.wav")
        voice = SOURCES["en-US"][0] if lang == "en" else SOURCES[other][0]
        subprocess.run(["say", "-v", voice, "-r", "175", "--file-format=WAVE", f"--data-format=LEI16@{rate}",
                        "-o", part, text], check=True)
        with wave.open(part) as w:
            assert w.getframerate() == rate and w.getnchannels() == 1 and w.getsampwidth() == 2, part
            data = w.readframes(w.getnframes())
        timed.append((lang, text, t, t + len(data) / 2 / rate))
        frames.append(data + b"\0\0" * int(pause * rate))
        t += len(data) / 2 / rate + int(pause * rate) / rate
    frames.append(b"\0\0" * int(2.5 * rate))
    audio = os.path.join(workdir, f"{name}.wav")
    with wave.open(audio, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(b"".join(frames))
    return audio, timed


def script_language(text, other="ja"):
    """The language a turn came out in, by its script: the other language (kana and kanji, hanzi or hangul) if its
    characters outnumber its Latin words; None for a turn with neither (Nemotron finishes some turns with no text)."""
    if not CJK.search(text) and not re.search(r"[A-Za-z]", text):
        return None
    return other if len(CJK.findall(text)) >= max(1, len(re.findall(r"[A-Za-z]+", text))) else "en"


def split_by_script(text):
    """A turn's text as (other language, English): runs of kana/kanji/hanzi/hangul (and the punctuation after them) to
    the other language, Latin words to English, digits to whichever comes next (3月 → Japanese, 200 milliseconds →
    English), else before."""
    tokens = re.findall(r"\d+|[A-Za-z][A-Za-z']*|[^\sA-Za-z\d]+", text)
    kinds = ["d" if t[0].isdigit() else "en" if t[0].isascii() and t[0].isalpha() else
             "ja" if CJK.search(t) else "p" for t in tokens]
    for i, k in enumerate(kinds):
        if k == "d":
            after = next((x for x in kinds[i + 1:] if x in ("en", "ja")), None)
            before = next((x for x in reversed(kinds[:i]) if x in ("en", "ja")), None)
            kinds[i] = after or before or "en"
    ja = "".join(t for t, k in zip(tokens, kinds) if k == "ja" or (k == "p" and not t.isascii()))
    en = " ".join(t for t, k in zip(tokens, kinds) if k == "en")
    return ja, en


def assign_turns(timed, turns):
    """Each turn's index in `timed`: the part it overlaps most (turns start where the previous one ended, so they cover
    the pause before them too); and whether it also overlapped a part in the other language by 0.3 s or more."""
    out = []
    for turn in turns:
        overlaps = [max(0.0, min(turn["end"], end) - max(turn["start"], start)) for _, _, start, end in timed]
        best = max(range(len(timed)), key=lambda i: overlaps[i])
        spans = any(o >= 0.3 and timed[i][0] != timed[best][0] for i, o in enumerate(overlaps))
        out.append((best, spans))
    return out


def mixed_scores(name, timed, r, other="ja-JP"):
    """One mixed passage's results from its log (`parse`) and its parts (`build_mixed_audio`): per part the language
    its turns came out in; the other language's and English's reference and recognized text; and, for two-way
    captions, per spoken language its finished sentences (`SENTENCE` lines), how many came out in the wrong language
    or not at all, their captions against the other language's text (the passages translate each other), and lags."""
    code = other.split("-")[0]
    turns = r["langs"]
    placed = assign_turns(timed, turns) if turns and timed else []
    by_part = collections.defaultdict(list)
    for turn, (i, spans) in zip(turns, placed):
        by_part[i].append((turn, spans))
    totals, lines = collections.Counter(), []
    for i, (lang, text, start, end) in enumerate(timed):
        got = [(t, s) for t, s in by_part.get(i, []) if script_language(t["text"], code)]
        scripts = {script_language(t["text"], code) for t, _ in got}
        tags = {(t["tag"] or "none")[:2] for t, _ in got}
        script_ok = bool(got) and scripts == {lang}
        tag_ok = bool(got) and tags == {lang}
        spans = any(s for _, s in got)
        totals.update(parts=1, script_ok=script_ok, tag_ok=tag_ok, spans=spans, missed=not got)
        if len(text) <= 25 or name == "short":
            totals.update(short=1, short_script_ok=script_ok, short_tag_ok=tag_ok)
        heard = " / ".join(t["text"] for t, _ in got) or "(nothing)"
        lines.append(f"  {'ok ' if script_ok else 'BAD'} {lang} {start:6.2f}-{end:6.2f} script "
                     f"{','.join(sorted(scripts)) or '-'} tag {','.join(sorted(tags)) or '-'}"
                     f"{' spans a switch' if spans else ''} | {text} → {heard}")
    out = {"totals": totals, "lines": lines}
    if name != "short":
        other_heard, en_heard = zip(*(split_by_script(t["text"]) for t in turns)) if turns else ((), ())
        out["other"] = ("".join(t for l, t, _, _ in timed if l == code), "".join(other_heard))
        out["en"] = (" ".join(t for l, t, _, _ in timed if l == "en"), " ".join(en_heard))
    directions = {}
    for lang in ("en", code):
        said = [s for s in r["sentences"] if script_language(s["source"], code) == lang]
        into = code if lang == "en" else "en"
        reference = (" " if into == "en" or code == "ko" else "").join(t for l, t, _, _ in timed if l == into)
        directions[lang] = {
            "sentences": len(said),
            "wrong": sum(script_language(s.get("translation", ""), code) == lang for s in said),
            "untranslated": sum(script_language(s.get("translation", ""), code) is None for s in said),
            "reference": reference if name != "short" else "",
            "captions": " ".join(s.get("final", "") for s in said) if name != "short" else "",
            "lags": [s["firstOutputAfterSpeechStartMs"] for s in said if s.get("firstOutputAfterSpeechStartMs", -1) >= 0],
        }
    out["directions"] = directions
    return out


def run_mixed(args):
    other = mixed_other(args)
    code = other.split("-")[0]
    names = args.passage or mixed_names(other)
    print(f"mixed: en + {other} two-way={args.two_way} prompt={args.prompt or args.source} turn-reset={args.turn_reset} "
          f"source={args.source} target={args.target} live={args.live} revision={args.revision}")
    totals = collections.Counter()
    refs = {"other": ([], []), "en": ([], [])}
    directions = {lang: collections.defaultdict(list) for lang in ("en", code)}
    with tempfile.TemporaryDirectory() as workdir:
        for name in names:
            script = mixed_script(name, other)
            audio, timed = build_mixed_audio(name, script, workdir, other)
            if args.keep_logs:
                os.makedirs(args.keep_logs, exist_ok=True)
                with open(os.path.join(args.keep_logs, f"{name}.timed.json"), "w", encoding="utf-8") as f:
                    json.dump(timed, f, ensure_ascii=False)
            r = run_passage(name, None, args, workdir, audio=audio)
            scores = mixed_scores(name, timed, r, other)
            turns = r["langs"]
            print(f"\n{name}: {len(timed)} parts, {len(turns)} turns"
                  + (f" (first turn {turns[0]['start']:.2f}-{turns[0]['end']:.2f} s, first part "
                     f"{timed[0][2]:.2f}-{timed[0][3]:.2f} s)" if turns else ""))
            print("\n".join(scores["lines"]))
            totals.update(scores["totals"])
            for key in ("other", "en"):
                if key in scores:
                    refs[key][0].append(scores[key][0]), refs[key][1].append(scores[key][1])
            if "other" in scores:
                print(f"  {code} CER {cer(other, *scores['other'])[0]:.1%} | en WER {wer(*scores['en'])[0]:.1%}")
            for lang, d in scores["directions"].items():
                for k, v in d.items():
                    directions[lang][k] += v if isinstance(v, list) else [v]
                if args.two_way and d["sentences"]:
                    lag = sum(d["lags"]) / len(d["lags"]) / 1000 if d["lags"] else float("nan")
                    chrf_text = f" chrF {chrf(d['reference'], d['captions']):.1f}" if d["reference"] else ""
                    print(f"  {lang} → {code if lang == 'en' else 'en'}: {d['sentences']} sentences, {d['wrong']} "
                          f"captioned in the wrong language, {d['untranslated']} not at all{chrf_text}, first caption "
                          f"{lag:.1f} s after the speaker starts")
    n, s = totals["parts"], totals["short"]
    print(f"\noverall: language by script {totals['script_ok']}/{n}, by tag {totals['tag_ok']}/{n}; short parts "
          f"{totals['short_script_ok']}/{s} by script, {totals['short_tag_ok']}/{s} by tag; {totals['spans']} parts share a "
          f"turn with the other language; {totals['missed']} heard nothing")
    if refs["other"][0]:
        print(f"overall: {code} CER {cer(other, ''.join(refs['other'][0]), ''.join(refs['other'][1]))[0]:.1%} | en WER "
              f"{wer(' '.join(refs['en'][0]), ' '.join(refs['en'][1]))[0]:.1%}")
    if args.two_way:
        for lang, d in directions.items():
            lags = d["lags"]
            refs_text = " ".join(x for x in d["reference"] if x)
            print(f"overall two-way {lang} → {code if lang == 'en' else 'en'}: {sum(d['sentences'])} sentences, "
                  f"{sum(d['wrong'])} wrong language, {sum(d['untranslated'])} untranslated, chrF "
                  f"{chrf(refs_text, ' '.join(x for x in d['captions'] if x)):.1f}, first caption "
                  f"{(sum(lags) / len(lags) / 1000 if lags else float('nan')):.1f} s")
    subprocess.run(["defaults", "delete", SUITE], capture_output=True)


# --sloppy: a messy meeting made on purpose. The foreground is --mixed's interpreter-style English and Japanese (one
# English part quieter, as a soft-spoken engineer); under it two Japanese voices chat to each other throughout, once
# coming forward; and an American asks what's being said over the Japanese parts (a parallel conversation in the
# other language). The foreground is what the captions should carry; how much of the background and the asides got
# in is reported beside it, not as errors.
SLOPPY_QUIET_DB = -14         # the quiet English speaker's part (the second English part of a passage)
SLOPPY_BACKGROUND_DB = -18    # Japanese side conversation
SLOPPY_FORWARD_DB = -6        # ... while it comes forward (its lines starting 40-55 % into the passage)
SLOPPY_ASIDE_DB = -9          # English asides over the Japanese parts
SLOPPY_VOICES = {"background": ["Eddy (Japanese (Japan))", "Flo (Japanese (Japan))"], "aside": "Reed (English (US))"}
SLOPPY_ASIDES = ["What are they saying?", "Did he say VirtIO or VFIO?", "Ask them if that's Windows 11 or Server.",
                 "Hang on, let him finish.", "I think they're asking about activation.", "Is that a yes or a no?"]


def say_samples(text, voice, path, rate=22050):
    """`text` spoken by `voice` as 16-bit mono samples at `rate`."""
    import array
    import wave
    subprocess.run(["say", "-v", voice, "-r", "175", "--file-format=WAVE", f"--data-format=LEI16@{rate}", "-o", path,
                    text], check=True)
    with wave.open(path) as w:
        assert w.getframerate() == rate and w.getnchannels() == 1 and w.getsampwidth() == 2, path
        samples = array.array("h")
        samples.frombytes(w.readframes(w.getnframes()))
    return samples


def mix(layers, length):
    """Sums [(samples, start sample, gain dB)] into `length` samples, scaled down if it would clip."""
    import array
    out = array.array("d", bytes(8 * length))
    for samples, start, gain in layers:
        g = 10 ** (gain / 20)
        for i, s in enumerate(samples[: max(0, length - start)]):
            out[start + i] += s * g
    peak = max(1.0, max(abs(x) for x in out) / 29000)
    return array.array("h", (int(x / peak) for x in out))


def build_sloppy_audio(name, workdir, other="ja-JP", rate=22050):
    """One WAV of a sloppy meeting: (path, {"foreground"|"background"|"aside": [(language, text, start s, end s, dB)]})."""
    import wave
    code = other.split("-")[0]
    script = sloppy_script(name, other)
    layers, timed, t = [], {"foreground": [], "background": [], "aside": []}, 1.0
    english_parts = 0
    for i, (lang, text, pause) in enumerate(script):
        voice = SOURCES["en-US"][0] if lang == "en" else SOURCES[other][0]
        samples = say_samples(text, voice, os.path.join(workdir, f"{name}-fg{i}.wav"), rate)
        gain = 0
        if lang == "en":
            english_parts += 1
            gain = SLOPPY_QUIET_DB if english_parts == 2 else 0
        layers.append((samples, int(t * rate), gain))
        timed["foreground"].append((lang, text, t, t + len(samples) / rate, gain))
        if lang == code and SLOPPY_ASIDE_DB > -90:   # an aside over the other language
            aside = SLOPPY_ASIDES[len(timed["aside"]) % len(SLOPPY_ASIDES)]
            a = say_samples(aside, SLOPPY_VOICES["aside"], os.path.join(workdir, f"{name}-aside{i}.wav"), rate)
            layers.append((a, int((t + 0.6) * rate), SLOPPY_ASIDE_DB))
            timed["aside"].append(("en", aside, t + 0.6, t + 0.6 + len(a) / rate, SLOPPY_ASIDE_DB))
        t += len(samples) / rate + pause
    end = t
    # The side conversation: the other passages' sentences, two voices taking turns, from 1.5 s to the end.
    lines = [s for n in MIXED_FIRST if n != name
             for s in re.split(r"(?<=[。？！])", strip_markup(SOURCES[other][1][n])) if s.strip()]
    b, k = 1.5, 0
    while b < end and lines and SLOPPY_BACKGROUND_DB > -90:
        text = lines[k % len(lines)]
        voice = SLOPPY_VOICES["background"][k % 2]
        samples = say_samples(text, voice, os.path.join(workdir, f"{name}-bg{k}.wav"), rate)
        gain = SLOPPY_FORWARD_DB if 0.40 * end <= b <= 0.55 * end else SLOPPY_BACKGROUND_DB
        layers.append((samples, int(b * rate), gain))
        timed["background"].append((code, text, b, b + len(samples) / rate, gain))
        b += len(samples) / rate + 0.4
        k += 1
    length = int((end + 2.5) * rate)
    audio = os.path.join(workdir, f"{name}.wav")
    with wave.open(audio, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(mix(layers, length).tobytes())
    return audio, timed


def invented(references, hypothesis):
    """Share of `hypothesis`'s items that match none of `references` (each in order): text the recognizer made up, or
    took from speech that isn't in the meeting."""
    import difflib
    if not hypothesis:
        return float("nan")
    found = set()
    for reference in references:
        matcher = difflib.SequenceMatcher(None, reference, hypothesis, autojunk=False)
        for m in matcher.get_matching_blocks():
            found.update(range(m.b, m.b + m.size))
    return 1 - len(found) / len(hypothesis)


def recall(reference, hypothesis):
    """Share of `reference`'s items (characters or words) found, in order, in `hypothesis`."""
    import difflib
    if not reference:
        return float("nan")
    matcher = difflib.SequenceMatcher(None, reference, hypothesis, autojunk=False)
    return sum(m.size for m in matcher.get_matching_blocks()) / len(reference)


def sloppy_scores(name, timed, r, other="ja-JP"):
    """A sloppy passage's results: --mixed's for the foreground (language per part, two-way directions), how much of
    each layer was recognized (characters for the other language, words for English), and how often the app ended a
    turn and restarted recognition."""
    code = other.split("-")[0]
    fg = [tuple(x[:4]) for x in timed["foreground"]]
    out = mixed_scores(name, fg, r, other)
    heard_other, heard_en = zip(*(split_by_script(t["text"]) for t in r["langs"])) if r["langs"] else ((), ())
    hyp_other = normalize_chars(other, "".join(heard_other))
    hyp_en = normalize_words(" ".join(heard_en))

    def layer(parts, lang):
        # The reference split as the recognized text is: a Japanese line's Latin product names (CPU, macvtap) count
        # with English words, not against its kana and kanji.
        text = (" " if lang == "en" else "").join(t for l, t, *_ in parts if l == lang)
        own, latin = split_by_script(text)
        return recall(normalize_words(latin), hyp_en) if lang == "en" else recall(normalize_chars(other, own), hyp_other)
    def refs(lang):
        # English words include a Japanese line's Latin product names (KVM, UEFI), as `layer` counts them: a recognizer
        # writing them in Latin letters hasn't made them up.
        own = lambda t: split_by_script(t)[1 if lang == "en" else 0]
        layers = [" ".join(own(t) for l, t, *_ in timed[k] if l == lang or lang == "en")
                  for k in ("foreground", "background", "aside")]
        return [normalize_words(x) if lang == "en" else normalize_chars(other, x) for x in layers if x]
    out["invented"] = {code: invented(refs(code), hyp_other), "en": invented(refs("en"), hyp_en)}
    quiet = [p for p in timed["foreground"] if p[4] < 0]
    out["recall"] = {"foreground en": layer([p for p in timed["foreground"] if p[4] == 0], "en"),
                     "quiet en": layer(quiet, "en"),
                     f"foreground {code}": layer(timed["foreground"], code),
                     f"background {code}": layer(timed["background"], code),
                     "asides en": layer(timed["aside"], "en")}
    out["counts"] = {"turn ends": len(r["turns"]), "restarts": r["restarts"],
                     "sentences": len(r["sentences"])}
    return out


def run_sloppy(args):
    global SLOPPY_QUIET_DB, SLOPPY_BACKGROUND_DB, SLOPPY_FORWARD_DB, SLOPPY_ASIDE_DB
    for name in ("quiet", "background", "forward", "aside"):
        value = getattr(args, f"{name}_db")
        if value is not None:
            globals()[f"SLOPPY_{name.upper()}_DB"] = value
    other = mixed_other(args)
    code = other.split("-")[0]
    names = args.passage or list(SLOPPY_PASSAGES)
    print(f"sloppy: en + {other} two-way={args.two_way} source={args.source} target={args.target} live={args.live} "
          f"revision={args.revision} (quiet {SLOPPY_QUIET_DB} dB, background {SLOPPY_BACKGROUND_DB} dB, forward "
          f"{SLOPPY_FORWARD_DB} dB, asides {SLOPPY_ASIDE_DB} dB)")
    totals, sums, counts = collections.Counter(), collections.defaultdict(list), collections.Counter()
    with tempfile.TemporaryDirectory() as workdir:
        for name in names:
            audio, timed = build_sloppy_audio(name, workdir, other)
            if args.keep_logs:
                os.makedirs(args.keep_logs, exist_ok=True)
                with open(os.path.join(args.keep_logs, f"{name}.timed.json"), "w", encoding="utf-8") as f:
                    json.dump(timed, f, ensure_ascii=False)
            r = run_passage(name, None, args, workdir, audio=audio)
            scores = sloppy_scores(name, timed, r, other)
            print(f"\n{name}: {len(timed['foreground'])} foreground parts, {len(timed['background'])} background lines, "
                  f"{len(timed['aside'])} asides; " + ", ".join(f"{v} {k}" for k, v in scores["counts"].items()))
            print("\n".join(scores["lines"]))
            print("  recognized: " + ", ".join(f"{k} {v:.0%}" for k, v in scores["recall"].items() if v == v)
                  + " | made up: " + ", ".join(f"{k} {v:.0%}" for k, v in scores["invented"].items() if v == v))
            delays = caption_delays(r["sentences"])
            print(f"  caption delay: first words median {delays['first'][0]:.1f} s (slowest {delays['first'][1]:.1f}), "
                  f"finished median {delays['finished'][0]:.1f} s (slowest {delays['finished'][1]:.1f}) after the speech")
            if r["memoryEstimate"]:
                print(f"  memory: peak {r['peakMemory'] / 2**30:.2f} GB resident, estimate {r['memoryEstimate'] / 2**30:.2f} GB")
            sums["caption delay: first words median s"].append(delays["first"][0])
            sums["caption delay: finished median s"].append(delays["finished"][0])
            if r["asr2"]:
                print("  " + second_listening_summary(r["asr2"]))
                for label, langs in zip(("sentences as first heard", "after the second listening pass"),
                                        second_listening_langs(r)):
                    s2 = sloppy_scores(name, timed, dict(r, langs=langs), other)
                    print(f"  {label}: " + ", ".join(f"{k} {v:.0%}" for k, v in s2["recall"].items() if v == v)
                          + " | made up: " + ", ".join(f"{k} {v:.0%}" for k, v in s2["invented"].items() if v == v))
                    for k, v in s2["recall"].items():
                        sums[f"{label}: {k}"].append(v)
            totals.update(scores["totals"])
            counts.update(scores["counts"])
            for k, v in scores["recall"].items():
                sums[k].append(v)
            for lang, d in scores["directions"].items():
                if args.two_way and d["sentences"]:
                    print(f"  {lang} → {code if lang == 'en' else 'en'}: {d['sentences']} sentences, {d['wrong']} in the "
                          f"wrong language" + (f", chrF {chrf(d['reference'], d['captions']):.1f}" if d["reference"] else ""))
    print(f"\noverall: language by script {totals['script_ok']}/{totals['parts']} foreground parts; "
          + ", ".join(f"{v} {k}" for k, v in counts.items()))
    present = {k: [x for x in v if x == x] for k, v in sums.items()}   # NaN: a layer left out
    print("overall recognized: " + ", ".join(f"{k} {sum(v) / len(v):.0%}" for k, v in present.items()
                                             if v and not k.startswith("caption delay")))
    print("overall " + ", ".join(f"{k} {sum(v) / len(v):.1f}" for k, v in present.items() if v and k.startswith("caption delay")))
    subprocess.run(["defaults", "delete", SUITE], capture_output=True)


# The sloppy meeting's own passages: technical talk as in the meetings it stands in for, Windows guests on Debian KVM
# hosts. Japanese written as Japanese engineers write it (product names and acronyms in Latin letters, some
# three-word English names inside a Japanese sentence). Each segment is the other language's translation.
SLOPPY_PASSAGES = {
    "kvm": ("en",
            "Okay, let's walk through how we bring the Windows images up on the Debian hosts. Everything runs on KVM "
            "with QEMU, and we manage it through libvirt. [[slnc 1200]] First, the firmware. Windows 11 needs UEFI with "
            "Secure Boot, so each guest boots from OVMF, and we give it a virtual TPM 2.0 through swtpm. [[slnc 1200]] "
            "The disks are qcow2 files on the host, attached through a VirtIO SCSI controller. Windows doesn't ship "
            "those drivers, so we attach the virtio-win ISO during setup and load the storage driver from it. "
            "[[slnc 1200]] After the install we add the network driver, the balloon driver and the QEMU guest agent, "
            "then turn on the Hyper-V enlightenments so Windows knows it's virtualized. [[slnc 1200]] For the GPU "
            "workloads we use VFIO passthrough. The IOMMU has to be enabled in the BIOS and on the kernel command line, "
            "and the card is bound to vfio-pci before libvirt starts the guest. [[slnc 1200]] Finally we run sysprep, "
            "shut the guest down, and keep that disk as the golden image. New machines are clones of it, created with "
            "virt-install from our Ansible playbook.",
            "では、DebianホストでWindowsイメージをどう立ち上げるか説明します。すべてKVMとQEMUで動いていて、管理はlibvirtで"
            "行っています。 [[slnc 1200]] まずファームウェアです。Windows 11にはセキュアブート付きのUEFIが必要なので、各ゲストは"
            "OVMFから起動し、swtpmで仮想TPM 2.0を渡しています。 [[slnc 1200]] ディスクはホスト上のqcow2ファイルで、VirtIO SCSI"
            "コントローラ経由で接続します。Windowsにはそのドライバが入っていないので、セットアップ中にvirtio-winのISOを接続して、"
            "そこからストレージドライバを読み込みます。 [[slnc 1200]] インストール後にネットワークドライバ、バルーンドライバ、"
            "QEMUゲストエージェントを追加し、Hyper-Vのエンライトメントを有効にして、Windowsに仮想化されていることを認識させます。 "
            "[[slnc 1200]] GPUを使う処理にはVFIOパススルーを使います。IOMMUをBIOSとカーネルのコマンドラインの両方で有効にし、"
            "libvirtがゲストを起動する前にカードをvfio-pciにバインドしておきます。 [[slnc 1200]] 最後にsysprepを実行してゲストを"
            "シャットダウンし、そのディスクをゴールデンイメージとして保存します。新しいマシンはそのクローンで、Ansibleの"
            "プレイブックからvirt-installで作成します。"),
    "kvm-questions": ("ja",
            "I have a question. Do you use live migration, and what is the shared storage? [[slnc 1200]] Have you set up "
            "CPU pinning and hugepages? We're worried about latency. [[slnc 1200]] How do you handle Windows activation? "
            "Do you have a KMS server? [[slnc 1200]] Is the network a bridge or macvtap? Where do you split the VLANs?",
            "質問があります。ライブマイグレーションは使っていますか？共有ストレージは何ですか？ [[slnc 1200]] CPUのピン留めと"
            "ヒュージページは設定していますか？レイテンシが気になります。 [[slnc 1200]] Windowsのライセンス認証はどうしていますか？"
            "KMSサーバーはありますか？ [[slnc 1200]] ネットワークはブリッジですか、それともmacvtapですか？VLANはどこで分けていますか？"),
}


def sloppy_script(name, other="ja-JP"):
    """[(language, text, pause after)] for a sloppy passage: its own technical ones, or any --mixed passage."""
    if name not in SLOPPY_PASSAGES:
        return mixed_script(name, other)
    assert other.startswith("ja"), "the technical sloppy passages are English and Japanese only"
    first, english, japanese = SLOPPY_PASSAGES[name]
    texts = {"en": segments(english), "ja": segments(japanese)}
    second = "ja" if first == "en" else "en"
    assert len(texts["en"]) == len(texts["ja"]), name
    out = []
    for (a, pause), (b, _) in zip(texts[first], texts[second]):
        out += [(first, a, SWITCH_PAUSE), (second, b, max(pause, SWITCH_PAUSE))]
    return out


# --whisper MODEL --from-logs DIR: how much a larger speech model would recover as a second recognition pass, without
# the app. Each turn the app recognized in a kept --sloppy run (its NEMOTRON lang lines: where the turn lay in the
# audio) is cut from the same meeting audio and recognized again by whisper.cpp (whisper-cli), the way a second pass
# would hear it once the turn is over; the turns' text is replaced and scored as the app's was. "whole meeting" runs
# Whisper over the entire recording, once per language, as an after-the-meeting upper bound.
WHISPER_TERMS = ("KVM, QEMU, libvirt, OVMF, UEFI, Secure Boot, swtpm, TPM 2.0, qcow2, VirtIO SCSI, virtio-win, Hyper-V, "
                 "VFIO, IOMMU, vfio-pci, sysprep, virt-install, Ansible, KMS, macvtap, VLAN, hugepages, CPU pinning")


def whisper_text(model, wav, language="auto", prompt=None):
    """(text, seconds) of whisper-cli on one 16 kHz WAV."""
    cmd = ["whisper-cli", "-m", model, "-l", language, "-nt", "-np", "-f", wav]
    if prompt:
        cmd += ["--prompt", prompt]
    started = time.time()
    out = subprocess.run(cmd, capture_output=True, text=True, check=True).stdout
    return " ".join(l.strip() for l in out.splitlines() if l.strip()), time.time() - started


def cut_wav(source, start, end, path):
    import wave
    with wave.open(source) as w:
        rate = w.getframerate()
        w.setpos(max(0, int(start * rate)))
        frames = w.readframes(max(0, int((end - max(0, start)) * rate)))
        params = w.getparams()
    with wave.open(path, "wb") as out:
        out.setparams(params)
        out.writeframes(frames)


def run_whisper(args):
    model, logs = os.path.expanduser(args.whisper), args.from_logs
    other = mixed_other(args)
    names = args.passage or list(SLOPPY_PASSAGES)
    variants = {"app (Nemotron, live)": None, "Whisper per turn, language auto": "auto",
                "Whisper per turn, language from the turn's script": "script",
                "Whisper per turn, script + terms prompt": "terms",
                "hybrid: Whisper's Japanese (terms prompt) + the app's English": "hybrid"}
    sums = {v: collections.defaultdict(list) for v in list(variants) + ["Whisper whole meeting (after the fact)"]}
    seconds, audio_seconds = [], []
    with tempfile.TemporaryDirectory() as workdir:
        for name in names:
            audio, timed = build_sloppy_audio(name, workdir, other)
            saved = json.load(open(os.path.join(logs, f"{name}.timed.json"), encoding="utf-8"))
            assert [p[1] for p in timed["foreground"]] == [p[1] for p in saved["foreground"]] and \
                [round(p[2], 2) for p in timed["background"]] == [round(p[2], 2) for p in saved["background"]], \
                f"{name}: the rebuilt meeting isn't the one the app heard (different levels or voices?)"
            wav16 = os.path.join(workdir, f"{name}-16k.wav")
            subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", audio, wav16], check=True)
            r = parse(open(os.path.join(logs, f"{name}.log"), encoding="utf-8").read())
            print(f"\n{name}: {len(r['langs'])} turns")
            for label, mode in variants.items():
                langs = []
                for i, t in enumerate(r["langs"]):
                    if mode is None:
                        langs.append(t)
                        continue
                    seg = os.path.join(workdir, f"{name}-turn{i}.wav")
                    cut_wav(wav16, t["start"] - 0.3, t["end"] + 0.3, seg)
                    code = other.split("-")[0]
                    lang = "auto" if mode == "auto" else code if mode == "hybrid" else (script_language(t["text"], code) or "auto")
                    if mode == "hybrid" and not CJK.search(t["text"]):
                        langs.append(t)   # an English turn: the app's text stands
                        continue
                    text, took = whisper_text(model, seg, lang, WHISPER_TERMS if mode in ("terms", "hybrid") else None)
                    if mode == "hybrid":   # the other language from Whisper, English from the app
                        text = split_by_script(text)[0] + " " + split_by_script(t["text"])[1]
                    if mode == "script":
                        seconds.append(took)
                        audio_seconds.append(t["end"] - t["start"] + 0.6)
                    langs.append(dict(t, text=text))
                    if args.verbose:
                        print(f"  [{label[:20]}] {t['start']:.1f}-{t['end']:.1f} {t['text'][:60]!r} → {text[:80]!r}")
                s = sloppy_scores(name, timed, dict(r, langs=langs), other)
                for k, v in list(s["recall"].items()) + [(f"made up {k}", v) for k, v in s["invented"].items()]:
                    if v == v:
                        sums[label][k].append(v)
                print(f"  {label}: " + ", ".join(f"{k} {v:.0%}" for k, v in s["recall"].items() if v == v)
                      + " | made up " + ", ".join(f"{k} {v:.0%}" for k, v in s["invented"].items() if v == v))
            # The whole recording, once in each language, each language's text taken from its own run.
            ja, _ = whisper_text(model, wav16, other.split("-")[0])
            en, _ = whisper_text(model, wav16, "en")
            whole = [{"start": 0, "end": timed["foreground"][-1][3] + 2, "tag": "", "text": split_by_script(ja)[0] + " " + split_by_script(en)[1]}]
            s = sloppy_scores(name, timed, dict(r, langs=whole), other)
            label = "Whisper whole meeting (after the fact)"
            for k, v in list(s["recall"].items()) + [(f"made up {k}", v) for k, v in s["invented"].items()]:
                if v == v:
                    sums[label][k].append(v)
            print(f"  {label}: " + ", ".join(f"{k} {v:.0%}" for k, v in s["recall"].items() if v == v))
    print("\noverall:")
    for label, d in sums.items():
        print(f"  {label}: " + ", ".join(f"{k} {sum(v) / len(v):.0%}" for k, v in d.items()))
    if seconds:
        ratio = sorted(s / a for s, a in zip(seconds, audio_seconds))
        print(f"  Whisper per turn: median {sorted(seconds)[len(seconds) // 2]:.1f} s per turn (model load included), "
              f"{ratio[len(ratio) // 2]:.2f} s per second of audio, longest {max(seconds):.1f} s")


MODELS = os.path.expanduser("~/Library/Application Support/Universal Translator/Models")
LANGUAGE_NAMES = {"en": "English", "ja": "Japanese", "zh": "Chinese", "ko": "Korean"}


def script_only(args):
    """chrF of the scripts themselves translated by Hy-MT2 (1.8B, or --script-model) through llm-bench, one sentence at a time, without
    speech or context: how much of the score is the translation model's own."""
    llama = "Hy-MT3-1.8B-Q4_K_M.gguf" if args.live_model == "hyMT3" else "Hy-MT2-1.8B-Q4_K_M.gguf"
    model = args.script_model or os.path.join(MODELS, llama if args.engine == "llamaCpp"
                                              else "hy-mt2-1.8b-8bit-mlx")
    target = args.target.split("-")[0]
    references, translations = [], []
    with tempfile.TemporaryDirectory() as workdir:
        for name in args.passage or list(PASSAGES):
            text = strip_markup(SOURCES[args.source][1][name])
            path = os.path.join(workdir, f"{name}.txt")
            with open(path, "w", encoding="utf-8") as f:
                f.write("\n".join(l for l in re.split(r"(?<=[。？！?!.])\s*", text) if l.strip()) + "\n")
            out = subprocess.run([args.script_only, "--translate", model, LANGUAGE_NAMES[target], path],
                                 capture_output=True, text=True, check=True).stdout
            translation = " ".join(l for l in out.splitlines() if not re.match(r"(llama\.cpp|MLX): load", l))
            reference = strip_markup(REFERENCES[target][name])
            references.append(reference)
            translations.append(translation)
            print(f"{name:10s} chrF {chrf(reference, translation):5.1f} | {translation}", flush=True)
    print(f"{'overall':10s} chrF {chrf(' '.join(references), ' '.join(translations)):5.1f}")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--source", choices=sorted(SOURCES), default="en-US", help="speech language (and its voice)")
    p.add_argument("--target", help="caption language (default: ja for English speech, otherwise en)")
    p.add_argument("--live", default="localLLM")
    p.add_argument("--revision", default="localLLMLarge")
    p.add_argument("--stability", type=float, default=0.5)
    p.add_argument("--voice", help="default: the source language's voice in SOURCES")
    p.add_argument("--recognizer", choices=["nemotron", "appleSpeech"], default="nemotron")
    p.add_argument("--live-model", choices=["hyMT2", "hyMT3"], default="hyMT2", help="the live 1.8B on llama.cpp")
    p.add_argument("--engine", choices=["llamaCpp", "mlx"], default="llamaCpp", help="runtime for the Hy-MT2 models")
    p.add_argument("--vad", choices=["silero", "energy"], default="silero")
    p.add_argument("--sensitivity", type=float, help="Voice detection sensitivity, 0-1 (the app's default: 0.6)")
    p.add_argument("--lmstudio-url", default="http://localhost:1234")
    p.add_argument("--lmstudio-model", default="")
    p.add_argument("--lmstudio-template", default="automatic")
    p.add_argument("--turn", choices=["on", "off"], default="on")
    p.add_argument("--passage", choices=sorted(PASSAGES) + ["short"] + sorted(SLOPPY_PASSAGES), action="append",
                   help="\"short\": --mixed only; " + ", ".join(SLOPPY_PASSAGES) + ": --sloppy only (its default)")
    p.add_argument("--tail", type=float, default=5.0, help="seconds to keep running after the audio ends")
    p.add_argument("--keep-logs", metavar="DIR", help="copy each passage's debug log here")
    p.add_argument("--script-only", metavar="LLM_BENCH", help="no app, no speech: translate the scripts with this "
                   "llm-bench binary (swift build --product llm-bench) and score them")
    p.add_argument("--prompt", help="Nemotron's language prompt instead of the speech locale's (\"auto\" or a locale); "
                   "runs the multilingual model")
    p.add_argument("--turn-reset", action="store_true", help="restart Nemotron's stream after every turn (a language "
                   "tag per turn)")
    p.add_argument("--mixed", action="store_true", help="English and Japanese (or Chinese or Korean: the speech language, "
                   "or the caption language for English speech) alternating in one file (see above)")
    p.add_argument("--offer", metavar="CODES", help="two-way pairs the app doesn't offer yet, to measure them "
                   "(UT_TWO_WAY_LANGUAGES, e.g. zh,ko)")
    p.add_argument("--whisper", metavar="MODEL", help="no app: a whisper.cpp model recognizing each turn of the kept "
                   "--sloppy run in --from-logs again, as a second recognition pass would (see above)")
    p.add_argument("--from-logs", metavar="DIR", help="with --whisper: a --sloppy run's --keep-logs folder")
    p.add_argument("--verbose", action="store_true", help="with --whisper: print each turn's text both ways")
    p.add_argument("--sloppy", action="store_true", help="a messy meeting made on purpose (see above): --mixed's "
                   "English and Japanese with a quiet speaker, a Japanese side conversation and English asides")
    for layer, what in (("quiet", "the quiet English part"), ("background", "the Japanese side conversation"),
                        ("forward", "the side conversation while it comes forward"), ("aside", "the English asides")):
        p.add_argument(f"--{layer}-db", type=float, help=f"--sloppy: level of {what} in dB (-99 leaves it out)")
    p.add_argument("--second-listening", action="store_true", help="the second listening pass (Whisper re-hearing each "
                   "finished sentence; its model must be downloaded): --sloppy also scores the sentences before and after it")
    p.add_argument("--two-way", action="store_true", help="two-way captions (the app's setting): with --mixed, also "
                   "scores each spoken language's captions in the other")
    p.add_argument("--script-model", metavar="PATH", help="with --script-only: this model instead of Hy-MT2 1.8B "
                   "(e.g. the 7B second-pass model's .gguf)")
    args = p.parse_args()
    args.target = args.target or ("ja" if args.source.startswith("en") else "en")
    args.voice = args.voice or SOURCES[args.source][0]
    if args.script_only:
        return script_only(args)
    if args.whisper:   # no app: nothing to build or quit
        return run_whisper(args)
    if not os.path.exists(APP):
        sys.exit("Build the app first: scripts/build-app.sh")
    subprocess.run(["pkill", "-x", "UniversalTranslator"], capture_output=True)
    if args.sloppy:
        return run_sloppy(args)
    if args.mixed:
        return run_mixed(args)
    names = args.passage or list(PASSAGES)
    print(f"source={args.source} voice={args.voice} target={args.target} prompt={args.prompt or '-'} "
          f"turn-reset={args.turn_reset} live={args.live} live_model={args.live_model} revision={args.revision} engine={args.engine} stability={args.stability} "
          f"vad={args.vad} turn={args.turn} recognizer={args.recognizer}")
    all_live, all_sentences, all_turns, revised, reviewed = [], [], [], 0, 0
    errors, ref_units, char_errors, ref_chars, references, translations, first = 0.0, 0, 0.0, 0, [], [], []
    with tempfile.TemporaryDirectory() as workdir:
        for name in names:
            r = run_passage(name, SOURCES[args.source][1][name], args, workdir)
            print(summarize(name, r), flush=True)
            all_live += r["live"][1:]
            all_sentences += r["sentences"]
            all_turns += r["turns"]
            errors += r["recognition"][0] * r["recognition"][1]
            ref_units += r["recognition"][1]
            if r["cer"]:
                char_errors += r["cer"][0] * r["cer"][1]
                ref_chars += r["cer"][1]
            if r["chrf"]:
                references.append(r["chrf"][0])
                translations.append(r["chrf"][1])
                first.append(r["chrf_first"][1])
            revised += r["revised"]
            reviewed += r["reviewed"]
    print(summarize("overall", {"live": [0] + all_live, "sentences": all_sentences, "revised": revised,
                                "reviewed": reviewed, "turns": all_turns,
                                "recognition": (errors / max(1, ref_units), ref_units, r["recognition"][2]),
                                "cer": (char_errors / max(1, ref_chars), ref_chars) if ref_chars else None,
                                "chrf": (" ".join(references), " ".join(translations)) if references else None,
                                "chrf_first": (" ".join(references), " ".join(first)) if references else None}))
    subprocess.run(["defaults", "delete", SUITE], capture_output=True)


if __name__ == "__main__":
    main()
