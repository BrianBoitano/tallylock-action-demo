# A support assistant, checked on every pull request

`evals/prompt.txt` is the prompt of a small support assistant, and `evals/run_eval.py` puts 24 questions to it. The model is a stand-in that needs no key and no network, and three of its answers are flaky, as with a real model. [Two open pull requests](https://github.com/TriplePassLabs/tallylock-action-demo/pulls?q=is%3Apr+is%3Aopen+base%3Aexample) change the prompt, and on each of them [the TallyLock check](https://github.com/TriplePassLabs/tallylock-action) says what that did.
