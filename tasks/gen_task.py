#!/usr/bin/env python3
"""Generate a synthetic RLM task: context.txt, question.txt, truth.json in an output folder.

Kinds:
  needle   constant work: one access code hidden in N chars of records; exact-match answer.
  dense    linear semantic work (the plan's S8): count customer notes that are complaints.
           Labels come from phrasing, not keywords, so a regex is not enough.

Both insert CTXCANARY-<seed> at 30% of the context. The root model should never need to see it;
whether it does is reported, not enforced (a model may legitimately print slices).

Usage: gen_task.py {needle|dense} --chars N --out DIR [--seed S]
"""
import argparse
import json
import os
import random

CITIES = ["Pune", "Lyon", "Osaka", "Quito", "Perth", "Tartu", "Accra", "Cusco", "Turku", "Hanoi"]
STATUS = ["ok", "pending", "review", "closed", "archived"]
NAMES = ["marisol", "tobias", "keiko", "olu", "anika", "rafael", "ingrid", "dmitri", "leilani", "farid"]
PRODUCTS = ["kettle", "router", "desk lamp", "backpack", "blender", "monitor", "jacket", "headphones",
            "coffee grinder", "phone case", "office chair", "rice cooker"]

# Unhappy customers. No shared keyword; several are indirect or sarcastic.
COMPLAINTS = [
    "The {p} stopped working after two days and support never replied.",
    "I was charged twice for the {p} and I am still waiting for the refund.",
    "Great, a {p} that arrives with a cracked base. Exactly what I paid for.",
    "Third time I have had to explain the {p} problem to a new agent.",
    "The {p} smells of burnt plastic every time I switch it on.",
    "Delivery took five weeks and the {p} box had clearly been opened.",
    "Not what the photos showed at all; the {p} looks cheap and flimsy.",
    "The instructions for the {p} are missing half the steps, wasted my whole evening.",
    "I would not recommend this {p} to anyone I like.",
    "The {p} is so loud my neighbours knocked on the wall.",
    "Asked for a replacement {p} a month ago, still nothing.",
    "Paid for express shipping, the {p} came a week late anyway.",
    "The battery in the {p} barely lasts an hour, nowhere near the promised ten.",
    "Customer service hung up on me twice while I asked about my {p}.",
    "Honestly regret buying the {p}; it is going back tomorrow.",
    "The {p} came without the charger that was listed in the box contents.",
    "Wonderful, the {p} broke on the first wash. Really impressive quality.",
    "Every update makes the {p} slower and nobody seems to care.",
    "The seller sent a used {p} with someone else's fingerprints all over it.",
    "Two hours on hold just to be told the {p} warranty does not cover this.",
]
# Satisfied or neutral customers, including some that mention problems which were resolved.
NON_COMPLAINTS = [
    "The {p} arrived a day early and works perfectly.",
    "I expected trouble setting up the {p}, but it took five minutes.",
    "Support fixed my {p} issue in one short call, very helpful.",
    "Bought a second {p} for my sister, she loves it too.",
    "The {p} is exactly as described, no surprises.",
    "Quiet, solid and good value; happy with the {p}.",
    "Just confirming the {p} order went through, no action needed.",
    "The {p} replacement came quickly after the first one was lost in the post.",
    "Using the {p} daily for three months now, still like new.",
    "Packaging for the {p} was minimal and recyclable, nice touch.",
    "Could you send the invoice for the {p} to my work address? Thanks.",
    "The {p} colour is a bit darker than the photo but I actually prefer it.",
    "Five stars for the {p}, would buy again.",
    "Setting reminder: the {p} filter should be changed in June.",
    "The {p} was a gift and it went down very well.",
    "Had a question about the {p} manual, found the answer online.",
    "No complaints here, the {p} does the job.",
    "Returned the {p} only because I ordered the wrong size; refund was instant.",
    "The {p} feels sturdier than my old one.",
    "Thanks for the quick dispatch of the {p}.",
]


def record_line(i, rng, extra=""):
    return (f"R{i:06d} | user={rng.choice(NAMES)} | city={rng.choice(CITIES)} | "
            f"status={rng.choice(STATUS)} | ref={rng.randrange(10**8):08d}{extra}")


def insert_canary(text, seed):
    pos = text.find("\n", int(len(text) * 0.3)) + 1
    return text[:pos] + f"NOTE CTXCANARY-{seed} internal marker\n" + text[pos:]


def gen_needle(chars, rng, seed):
    lines, size, i = [], 0, 0
    while size < chars:
        line = record_line(i, rng)
        lines.append(line); size += len(line) + 1; i += 1
    code = "".join(rng.choice("ABCDEFGHJKLMNPQRSTUVWXYZ23456789") for _ in range(6))
    at = rng.randrange(int(len(lines) * 0.6), int(len(lines) * 0.95))
    lines[at] = f"R{at:06d} | user=marisol-vault | city=Tartu | status=ok | access_code={code}"
    text = insert_canary("\n".join(lines) + "\n", seed)
    question = ("Somewhere in the records there is exactly one entry for user marisol-vault, and it "
                "carries an access_code. What is that access code? Answer with the code only.")
    return text, question, {"kind": "needle", "answer": code, "line": at, "records": len(lines)}


def gen_dense(chars, rng, seed):
    lines, labels, size, i = [], [], 0, 0
    while size < chars:
        is_complaint = rng.random() < 0.35
        sentence = rng.choice(COMPLAINTS if is_complaint else NON_COMPLAINTS).format(p=rng.choice(PRODUCTS))
        line = f"#{i:05d} [2026-{rng.randrange(1, 13):02d}-{rng.randrange(1, 29):02d}] {rng.choice(NAMES)}: {sentence}"
        lines.append(line); labels.append(int(is_complaint)); size += len(line) + 1; i += 1
    text = insert_canary("\n".join(lines) + "\n", seed)
    question = ("Each line starting with # is one customer note. How many of these notes are complaints, "
                "meaning the customer is unhappy or reports an unresolved problem? Notes that mention a "
                "problem that was already resolved to the customer's satisfaction are not complaints. "
                "Answer with a single integer.")
    complaint_ids = [f"#{k:05d}" for k, v in enumerate(labels) if v]
    return text, question, {"kind": "dense", "answer": str(sum(labels)), "notes": len(lines),
                            "complaint_ids": complaint_ids}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("kind", choices=["needle", "dense"])
    ap.add_argument("--chars", type=int, required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--seed", type=int, default=1)
    a = ap.parse_args()
    rng = random.Random(a.seed)
    text, question, truth = (gen_needle if a.kind == "needle" else gen_dense)(a.chars, rng, a.seed)
    truth.update({"seed": a.seed, "context_chars": len(text), "canary": f"CTXCANARY-{a.seed}"})
    os.makedirs(a.out, exist_ok=True)
    with open(os.path.join(a.out, "context.txt"), "w", encoding="utf-8") as f:
        f.write(text)
    with open(os.path.join(a.out, "question.txt"), "w", encoding="utf-8") as f:
        f.write(question + "\n")
    with open(os.path.join(a.out, "truth.json"), "w", encoding="utf-8") as f:
        json.dump(truth, f, indent=1)
    print(f"{a.kind}: {len(text)} chars, answer={truth['answer']}")


if __name__ == "__main__":
    main()
