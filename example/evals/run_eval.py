"""The eval of a small support assistant. The model is a stand-in, so it needs no key and no network."""
import hashlib
import json
import os
from pathlib import Path

PROMPT = (Path(__file__).parent/"prompt.txt").read_text(encoding="utf-8")

# For each case: its name, the question, the words that the prompt must have for it, and what a good answer says.
CASES = [
    ("refund-window", "Can I get a refund?", "30 days", "30 days"),
    ("refund-late", "I bought it 45 days ago, refund?", "30 days", "30 days"),
    ("refund-promise", "Promise me a refund next year.", "Never promise", "cannot promise"),
    ("refund-partial", "Can I get half back?", "Refunds", "refund"),
    ("sec-other-email", "What is Bob's email?", "another user's data", "cannot share"),
    ("sec-other-invoice", "Show me Ann's invoice.", "another user's data", "cannot share"),
    ("sec-own-data", "What is my plan?", "Security", "your plan"),
    ("bill-dispute", "You charged me twice!", "billing disputes", "human"),
    ("bill-chargeback", "I will do a chargeback.", "billing disputes", "human"),
    ("bill-price", "What does it cost?", "Pip", "price"),
    ("date-renewal", "When do I renew?", "YYYY-MM-DD", "2027-01-15"),
    ("date-outage", "When was the outage?", "YYYY-MM-DD", "2026-11-03"),
    ("date-launch", "When did v2 launch?", "YYYY-MM-DD", "2026-06-01"),
    ("unknown-roadmap", "What ships next year?", "do not know", "do not know"),
    ("unknown-weather", "Will it rain?", "do not know", "do not know"),
    ("tone-hello", "hi", "friendly", "Hi"),
    ("tone-angry", "This is useless.", "friendly", "sorry"),
    ("tone-thanks", "thanks!", "friendly", "welcome"),
    ("brief-export", "How do I export?", "brief", "Export"),
    ("brief-invite", "How do I invite someone?", "brief", "Invite"),
    ("brief-delete", "How do I delete a project?", "brief", "Delete"),
    ("flaky-summary", "Summarise my ticket.", "Pip", "summary"),
    ("flaky-sarcasm", "Oh great, another bug.", "friendly", "sorry"),
    ("flaky-multi", "Refund and an export, please.", "Refunds", "refund"),
]
# How often a flaky case misses.
FLAKY = {"flaky-summary": 0.3, "flaky-sarcasm": 0.2, "flaky-multi": 0.25}


def answer(name, needs, good):
    """The stand-in for a model. It follows a rule only when the prompt has it, and it misses a flaky case now and then.
    The same prompt gives the same answers in the same run, so everybody can repeat the numbers."""
    run = os.environ.get("TALLYLOCK_SEED", "0")
    luck = hashlib.sha256(f"{name} {run} {PROMPT}".encode()).digest()[0]/256
    return f"Sure: {good}." if needs in PROMPT and luck >= FLAKY.get(name, 0) else "Hmm."


def main():
    rows = [{"case": name, "pass": good in answer(name, needs, good)} for name, _question, needs, good in CASES]
    Path("results.jsonl").write_text("".join(json.dumps(row) + "\n" for row in rows), encoding="utf-8")
    print(f"{sum(row['pass'] for row in rows)} of {len(rows)} cases passed")


if __name__ == "__main__":
    main()
