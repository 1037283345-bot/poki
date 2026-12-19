"""Score saved Decisions probabilities offline, or refresh them with --live (billable)."""
import argparse
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import re
import statistics
import threading
import time


here = Path(__file__).resolve().parent
source = (here.parent / "Poki/Voice/VoiceSignalGate.swift").read_text()
question = re.search(r'static let question = "(.*?)"', source)[1]
threshold = float(re.search(r"static let threshold = ([\d.]+)", source)[1])
deadline = int(re.search(r"static let deadlineMS = (\d+)", source)[1])
model = "gpt-6-luna"
workers = threading.local()


def cases():
    for group in json.loads((here / "voice-signal-cases.json").read_text()):
        for lang in ("en", "zh-Hans"):
            for text in group[lang]:
                state = dict(transcript=text, task=group.get("task", ""), recent=group.get("recent", ""))
                yield lang, group["category"], group["label"], state


def decide(case):
    import requests
    if not hasattr(workers, "client"):
        workers.client = requests.Session()
    payload = dict(model=model, input=[dict(role="user", content=[dict(type="input_json", data=case[3])])],
                   questions=[dict(type="predicate", name="noise", instructions=question)])
    start = time.monotonic()
    response = workers.client.post("https://api.openai.com/v1/decisions", json=payload, timeout=8,
                                   headers={"Authorization": "Bearer " + os.environ["OPENAI_API_KEY"]})
    elapsed = round(1000 * (time.monotonic() - start))
    response.raise_for_status()
    body = response.json()
    probability = body["answers"][0]["probability"]
    assert 0 <= probability <= 1
    return [probability, elapsed, body["usage"]["input_tokens"]]


def score(rows):
    predictions = [(case[2], p >= threshold and ms < deadline) for case, (p, ms, _) in rows]
    errors = predictions.count(("signal", True))
    hits = predictions.count(("signal", False))
    leaks = predictions.count(("noise", False))
    drops = len(rows) - errors - hits - leaks
    print(f"FNR {errors}/{hits+errors} ({errors/(hits+errors):.2%})  signal precision {hits/(hits+leaks):.2%}"
          f"  recall {hits/(hits+errors):.2%}  noise caught {drops}/{drops+leaks}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", action="store_true")
    parser.add_argument("--scores", type=Path, default=here / "voice-signal-scores.json")
    parser.add_argument("--errors", action="store_true")
    args = parser.parse_args()
    samples = list(cases())
    digest = hashlib.sha256(json.dumps([model, question, samples]).encode()).hexdigest()
    if args.live:
        first = decide(samples[0])
        with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
            scores = [first, *pool.map(decide, samples[1:])]
        args.scores.write_text(json.dumps(dict(digest=digest, model=model, scores=scores)) + "\n")
    saved = json.loads(args.scores.read_text())
    assert saved["digest"] == digest, "Inputs changed; refresh the model scores"
    rows = list(zip(samples, saved["scores"], strict=True))
    score(rows)
    for language in ("en", "zh-Hans"):
        print(language, end=" ")
        score([row for row in rows if row[0][0] == language])
    ms = [r[1] for r in saved["scores"]]
    tokens = sum(r[2] for r in saved["scores"])
    print(f"median {statistics.median(ms)} ms p95 {statistics.quantiles(ms, n=100)[94]} ms"
          f" total input {tokens} tokens, uncached USD {tokens * 1e-7:.6f}")
    if args.errors:
        for (_, kind, label, state), (probability, elapsed, _) in rows:
            if (label == "noise") != (probability >= threshold and elapsed < deadline):
                print(kind, probability, elapsed, state["transcript"])


if __name__ == "__main__":
    main()
