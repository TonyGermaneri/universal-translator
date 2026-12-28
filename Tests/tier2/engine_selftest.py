"""Judges the app's UT_ENGINE_SELFTEST run for Tests/tier2/check.sh: llama.cpp and whisper.cpp in one process.

usage: engine_selftest.py <stdout file> <stderr file> <exit status>
Prints a one-line verdict; exits 1 if anything is wrong.
"""
import re
import sys

EN = ("The second listening pass runs while the live captions keep translating. "
      "Please restart the virtual machine after the firmware update.")
JA = "本日はお忙しいところ、会議にご参加いただきありがとうございます。新しいサーバーは来月から使えます。"
SENTENCES = 4  # EngineSelfTest.sentences: 2 translated alone, then all 4 twice alongside Whisper


def words(text):
    return re.findall(r"[a-z0-9']+", text.lower())


def chars(text):
    return [c for c in text if c.isalnum()]


def edits(a, b):
    row = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        prev, row[0] = row[0], i
        for j, y in enumerate(b, 1):
            prev, row[j] = row[j], min(row[j] + 1, row[j - 1] + 1, prev + (x != y))
    return row[-1]


def japanese_share(text):
    letters = [c for c in text if c.isalpha()]
    jp = [c for c in letters if "\u3040" <= c <= "\u30ff" or "\u4e00" <= c <= "\u9fff"]
    return len(jp) / len(letters) if letters else 0


def main(out_path, err_path, status):
    out = open(out_path, encoding="utf-8", errors="replace").read()
    err = open(err_path, encoding="utf-8", errors="replace").read()
    problems = []
    if status != "0" or "SELFTEST done ok" not in out:
        errors = [line[len("SELFTEST error "):] for line in out.splitlines() if line.startswith("SELFTEST error ")]
        problems.append(f"exit {status}" + (f" ({'; '.join(errors)})" if errors else ""))

    asr = {}  # (phase, language) -> [(seconds, audio seconds, text)]
    for m in re.finditer(r"^SELFTEST asr (alone|together) (\w+) ([\d.]+)s ([\d.]+)s-audio ?(.*)$", out, re.M):
        asr.setdefault((m[1], m[2]), []).append((float(m[3]), float(m[4]), m[5]))
    llm = {}
    for m in re.finditer(r"^SELFTEST llm (alone|together) ([\d.]+)s ?(.*)$", out, re.M):
        llm.setdefault(m[1], []).append((float(m[2]), m[3]))

    for language, reference, limit in (("en", EN, 0.05), ("ja", JA, 0.10)):
        alone = asr.get(("alone", language), [])
        together = asr.get(("together", language), [])
        if len(alone) != 1 or len(together) != 2:
            problems.append(f"{language}: {len(alone)} transcripts alone, {len(together)} together (expected 1 and 2)")
            continue
        for phase, (_, _, text) in [("alone", alone[0])] + [("together", t) for t in together]:
            ref, hyp = (words(reference), words(text)) if language == "en" else (chars(reference), chars(text))
            rate = edits(ref, hyp) / len(ref)
            if rate > limit:
                problems.append(f"{language} {phase}: error rate {rate:.0%} (limit {limit:.0%}): {text!r}")
        # Whisper's beam search is deterministic: running beside llama.cpp must not change what it hears.
        if any(t[2] != alone[0][2] for t in together):
            problems.append(f"{language}: transcript changed while llama.cpp ran beside it")

    if len(llm.get("alone", [])) != 2 or len(llm.get("together", [])) != 2 * SENTENCES:
        problems.append(f"{len(llm.get('alone', []))} translations alone, {len(llm.get('together', []))} together "
                        f"(expected 2 and {2 * SENTENCES})")
    for phase, results in llm.items():
        for _, text in results:
            if japanese_share(text) < 0.8:
                problems.append(f"translation {phase} isn't Japanese: {text!r}")

    # Each framework's own ggml must have found the GPU: two Metal device inits, and Whisper on it (not the CPU).
    if err.count("ggml_metal_device_init: GPU name:") < 2:
        problems.append("fewer than two ggml Metal devices initialized (one framework fell back to the CPU)")
    if not re.search(r"whisper_backend_init_gpu: using MTL\d+ backend", err):
        problems.append("Whisper isn't on the GPU")

    if problems:
        print("; ".join(problems))
        return 1
    asr_together = [s / a for v in (asr[("together", "en")], asr[("together", "ja")]) for s, a, _ in v]
    llm_alone = sorted(s for s, _ in llm["alone"])
    llm_together = max(s for s, _ in llm["together"])
    load = re.search(r"^SELFTEST whisper load ([\d.]+)s", out, re.M)
    print(f"Whisper load {load[1] if load else '?'} s, {max(asr_together):.2f} s per audio second beside llama.cpp; "
          f"translation {llm_alone[-1]:.2f} s alone, up to {llm_together:.2f} s beside Whisper; same transcripts both ways")
    return 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:4]))
