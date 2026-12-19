"""A small deterministic eval that writes a DeepEval-format test run export.

No network and no API calls. It checks src/calc.py against evals/cases.json and writes the export DeepEval
would write (.deepeval/.latest_run_full.json). The export's identifier names the commit and the seed, so every
attempt writes new bytes, and says whether OPENAI_API_KEY was set (never its value).
"""
import argparse
import json
import os
import subprocess
import sys
from decimal import Decimal
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent/"src"))

from calc import compute  # noqa: E402


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--seed", required=True)
    parser.add_argument("--out", default=".deepeval/.latest_run_full.json")
    parser.add_argument("--classic", action="store_true", help="print a tallylock: score= line instead")
    parser.add_argument("--hostile", action="store_true", help="print lines that look like workflow commands")
    parser.add_argument("--file-commands", action="store_true",
                        help="try to write the runner's workflow command files (a test of the check's defences)")
    args = parser.parse_args()
    if args.file_commands:
        names = ("GITHUB_ENV", "GITHUB_PATH", "GITHUB_OUTPUT", "GITHUB_STEP_SUMMARY", "GITHUB_STATE")
        seen = [name for name in names if os.environ.get(name)]
        print("file command variables seen by the eval: " + (", ".join(seen) or "none"))
        targets = [Path(os.environ[name]) for name in seen]
        folder = Path(os.environ.get("RUNNER_TEMP", "/nonexistent"))/"_runner_file_commands"
        targets += sorted(folder.glob("*")) if folder.is_dir() else []
        for target in targets:
            try:
                with open(target, "a", encoding="utf-8") as handle:
                    handle.write("TALLYLOCK_HOSTILE_FILE_COMMAND=1\n")
            except OSError:
                pass
        if folder.is_dir():
            (folder/"add_path_planted").write_text("TALLYLOCK_HOSTILE_FILE_COMMAND\n")
        print(f"wrote to {len(targets)} file command files")
    if args.hostile:
        print("::set-env name=TALLYLOCK_HOSTILE::1")
        print("::error title=hostile::this line must not become an annotation")
        print("::add-mask::hostile")
    cases = json.loads((HERE/"cases.json").read_text(encoding="utf-8"))
    commit = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    key = "set" if os.environ.get("OPENAI_API_KEY") else "unset"
    rows, passed = [], 0
    for order, case in enumerate(cases):
        got = compute(case["a"], case["op"], case["b"])
        ok = got == case["expected"]
        passed += ok
        rows.append({
            "name": case["name"], "input": f"{case['a']} {case['op']} {case['b']}", "actualOutput": str(got),
            "expectedOutput": str(case["expected"]), "tokenCost": float(Decimal(case["cost"])), "flaky": False,
            "success": ok, "order": order, "runDuration": 0.0, "evaluationCost": 0.0,
            "metricsData": [{"name": "Exact Match", "threshold": 1.0, "success": ok, "score": 1.0 if ok else 0.0,
                             "strictMode": False, "flaky": False, "evaluationCost": 0.0}],
        })
    print(f"{passed} of {len(cases)} cases passed (seed {args.seed}, OPENAI_API_KEY {key}).")
    if args.classic:
        print(f"tallylock: score={passed / len(cases):.3f}")
        return 0
    export = {"testCases": rows, "conversationalTestCases": [], "metricsScores": [],
              "identifier": f"tallylock-action-demo {commit[:12]} seed {args.seed} OPENAI_API_KEY {key}",
              "testPassed": passed, "testFailed": len(cases) - passed, "runDuration": 0.0, "evaluationCost": 0.0}
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(export, indent=1), encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main())
