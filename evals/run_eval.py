"""A small deterministic eval for the pull request scenario (T-P1 to T-P23). No network and no API calls.

names.json beside it holds the case names, some of them hostile. model/answers.json is what the pull requests change. It
is no part of the test, so it lies in a folder of its own. It says what the "model" gets wrong:
  fail                cases that fail in every run
  fail_first_attempt  cases that fail only in the first attempt of a workflow run, as a flaky model does
  fail_second_attempt cases that fail only in the second attempt, when there are any (T-P17)
  fail_in_queue       cases that fail only in a merge queue, when there are any (T-P19)
  die                 the runs, by their seed, that stop before they write a result, as in an outage (T-P20, T-P21)
  slow_push           how many seconds each run takes longer in the run of a push (T-P2)
  score               the score that --plain prints, plus a little noise that depends on the seed
DEMO_FAIL, a JSON list of case names, takes the place of fail (T-P10). It writes results.jsonl, one line a case.
"""
import argparse
import json
import os
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--seed", type=int, default=0)
    parser.add_argument("--plain", action="store_true", help="print a tallylock: score= line, write no cases")
    args = parser.parse_args()
    model = json.loads((HERE/"model"/"answers.json").read_text(encoding="utf-8"))
    if os.environ.get("GITHUB_EVENT_NAME") == "push":
        time.sleep(model.get("slow_push", 0))
    if args.seed in model.get("die", []):
        sys.exit("The eval got no answer, so it stops before it writes a result.")
    if args.plain:
        print(f"tallylock: score={model['score'] + args.seed % 3 * 0.002:.3f}")
        return
    attempt = os.environ.get("GITHUB_RUN_ATTEMPT", "1")
    failing = set(json.loads(os.environ["DEMO_FAIL"]) if "DEMO_FAIL" in os.environ else model["fail"])
    if attempt == "1":
        failing |= set(model["fail_first_attempt"])
    if attempt == "2":
        failing |= set(model.get("fail_second_attempt", []))
    if os.environ.get("GITHUB_EVENT_NAME") == "merge_group":
        failing |= set(model.get("fail_in_queue", []))
    names = json.loads((HERE/"names.json").read_text(encoding="utf-8"))
    run = f"run {os.environ.get('GITHUB_RUN_ID', 'local')}.{attempt} seed {args.seed}"
    lines = [json.dumps({"case": name, "pass": name not in failing, "run": run}) for name in names]
    Path("results.jsonl").write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"{sum(name not in failing for name in names)} of {len(names)} cases passed ({run}).")


if __name__ == "__main__":
    main()
