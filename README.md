# TallyLock check demo

Real GitHub runs of the [TallyLock check](https://github.com/TriplePassLabs/tallylock-action), for pull requests and for releases.

## See it on a real pull request

Both pull requests change the prompt of a small support assistant, and both stay open:

- [Trim the prompt](https://github.com/TriplePassLabs/tallylock-action-demo/pull/41) breaks three of 24 cases. The check is red, its comment names them, and GitHub blocks the merge.
- [Soften the tone](https://github.com/TriplePassLabs/tallylock-action-demo/pull/42) breaks none. The pass rate falls a little, which is noise, and the check is green.

The assistant, its eval and the workflow are in [`example/`](example/). `scenario/example.sh` puts them on the branch [`example`](https://github.com/TriplePassLabs/tallylock-action-demo/tree/example), requires the check there, and opens the two pull requests.

## The release demo

A small project that shows the [TallyLock release check](https://github.com/TriplePassLabs/tallylock-action) on real GitHub runs. Its "model" is integer arithmetic in `src/calc.py`. Its eval, `evals/run_eval.py`, checks six cases from `evals/cases.json` and writes the export DeepEval would write. It needs no network and no API key. The export says whether `OPENAI_API_KEY` was set, never its value.

`evals/lock.json` locks the six cases and the rules in `evals/rules/`. It was made with TallyLock 0.2.0b2 from PyPI:

```sh
python evals/run_eval.py --seed reference --out reference.json
tallylock lock new --profile deepeval-test-run-v1 --cases-from reference.json --name "demo arithmetic set" \
  --pass-rule evals/rules/pass-rule.json --cost evals/rules/cost.json \
  --interventions evals/rules/interventions.json --out evals/lock.json
```

`evals/lock-v2.json` is the same set under another name, used once to show that a lock change blocks.

## Workflows

- `release.yml` is the example workflow of the action's README: a tag `v*` runs the check, the store and, when the check passed, the release.
- `beta.yml` is a second gate, `beta`, on tags `beta/v*`. A tag with a hyphen makes a prerelease.
- `preview.yml` runs the check on pull requests, fork pull requests included. It stores nothing and creates no release.

The workflows pin the action to `ACTION_SHA` until `scenario/run.sh` writes the commit under test.

## The scenario

`scenario/setup.sh` turns on the repository settings the release check relies on: immutable releases, a read-only default token, a tag ruleset on `v*` and `beta/v*`, a branch ruleset on `tallylock-ledger`, and an environment `release` that only these tags can deploy to.

`scenario/run.sh all` then runs the live tests T-6 to T-15 one at a time: it pushes a change or a tag, waits for the workflow run, and checks the run, the gate report, the ledger store branch and the release. Each case prints PASS or FAIL with its run URL. See the comments at the top of each script for what they need.

The workflows name the gates and the ledger store branch literally. Repository variables and secrets are not passed to fork pull request runs, so nothing the check needs comes from them; only `TALLYLOCK_ON_EARLIER_BLOCKED`, used by tag pushes in T-14, is a variable. Tags are protected and immutable releases keep their assets, so the suite cannot run twice on the same tags. `SERIES=N` runs it again on new tags (`v0.1.0` becomes `vN.1.0`), with gates named `release-sN` and `beta-sN`, the store branch `tallylock-ledger-sN` and its own state, so the first case is again a first adoption. The first case writes those names into the workflows, with the action commit.

### Pull requests

`SERIES=N bash scenario/run.sh pulls` runs the pull request cases T-P1 to T-P23 of tallylock-action v2 (v2.1.6 or later), and `SERIES=N bash scenario/run.sh T-P3` runs one of them. Each needs T-P1 first. T-P1 makes a branch `pulls-sN` with the pull request workflow of the action's README (`scenario/pulls/tallylock.yml`), an eval of 40 cases, ten of them with hostile names, and their lock. Every case then opens a pull request against that branch. Some cases touch something else for a while and put it back: T-P10 pushes to the store branch, T-P15 puts a workflow on `main`, because GitHub runs a schedule only there, and T-P13, T-P19 and T-P20 make a ruleset for one branch of the series. T-P15 can wait up to 90 minutes for GitHub to start its first scheduled run.

| Case | What it shows |
|---|---|
| T-P1 | A push to the base branch records a baseline |
| T-P2 | No clear change right after a merge, in a branch whose last release has a receipt: the check waits for the run of that merge, and its comment names the same run. After a merge whose run takes minutes, it is compared with the run before, says so, and is compared with the new one when it runs again. Both times it is compared with the last release too |
| T-P3 | Worse, with the broken cases named |
| T-P4 | The next commit updates the same comment and counts the red answer (goes on with T-P3) |
| T-P5 | A re-run after red passes, and the red answer stays as a line |
| T-P6 | Better, against a base branch on which six cases fail |
| T-P7 | Not enough runs |
| T-P8 | A plain score: worse, then no clear change |
| T-P9 | A fork pull request: the text is in the job summary, not in a comment |
| T-P10 | Pushes to the store branch change nothing: a weak plan, planted runs, a run that never existed and a merge that hides the history |
| T-P11 | Hostile case names: GitHub renders no mention, link or image |
| T-P12 | Artifacts of the same name from several attempts of one run (goes on with T-P5) |
| T-P13 | A required check after the base branch changes: an old green check does not allow the merge (needs T-P6) |
| T-P14 | No baseline is left: the check blocks and says what to do, and passes after a new run of the base branch. Then the artifact of a newer run is deleted: the older baseline counts, and the comment names that run |
| T-P15 | A baseline from a scheduled run |
| T-P16 | The run of the base branch is run again: which attempt is the baseline, and what the comment says of it |
| T-P17 | The newest run of the base branch is run again and comes out weak, then a pull request breaks the same cases: it is compared with the run before |
| T-P18 | Two cases are added with a new lock, and a case is taken out. The changed file of `check-files` is named |
| T-P19 | A merge queue with the required check: one pull request goes through it, and one that breaks cases only there is not merged |
| T-P20 | An eval that gives no results on the base branch: red there and passed over, whatever the options say. The comment on a harmless change says where the cause may be, a repair can be merged, and then the change, brought up to date, is green |
| T-P21 | A partial outage: 2 of 5 runs without results, the line that lets them pass, then 3 of 5 |
| T-P22 | The line from the comment that accepts one lock: it accepts that one, and not the next |
| T-P23 | A second workflow file with the name of the first and a lock that is not there: two comments, which say so, and the commands that write the lock. With that lock the second check is green. When it gets a name of its own, it has a new comment, and its old one says that it is out of date |

## License

Apache-2.0. See [LICENSE](LICENSE).

A line from a fork pull request (T-L7, sign: true on main).
