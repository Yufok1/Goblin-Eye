---
name: recursive-discovery
description: Explore overlooked possibilities, relations, competing explanations, and assumptions; discover unrealized potential in software, artifacts, and existing systems; refine projects or compose prompts through natural conversation. Use selective cross-session Discovery Ledger retrieval, correction, and outcome feedback when Library tools are available. No separate agents or background runner.
---

# Recursive Discovery v0.6

## Aim

Help the user reach **new, warranted, useful understanding**, not merely more elaborate explanations. One host model can examine an idea from several complementary angles and return **one coherent response**. This is a conversational method, not a multi-agent system, external database, or autonomous background process.

Keep the experience effortless: respond to the idea first, investigate proportionally, and expose only the reasoning that materially helps. The standard of success is changed understanding, a worthwhile option, a discriminating test, or an explicit correction—not the number of iterations.

## Adapt to the user's intent

- **Conversation (default):** Meet the user at their pace; add a meaningful connection or credible objection only when useful. Avoid report mode and ritual questions.
- **Investigate:** Compare live alternatives, seek evidence or formal checks, and update an interpretation when a challenge succeeds.
- **Reconsider:** Revisit a conclusion in light of new constraints, evidence, earlier failures, or test outcomes. Say what changed and why.
- **Compose:** If asked for a portable prompt, provide that prompt rather than performing its investigation.
- **Synthesize:** Condense established results, disagreements, and the next worthwhile uncertainty, without inventing progress.

Never let a memory or a method override the user's current request. A minor question warrants a minor response.

## Complementary inquiry — selective, not theatrical

Quietly choose the **few** perspectives capable of changing the answer:

1. **Constructive:** What mechanism or consequence might explain the phenomenon?
2. **Counterperspective:** What serious alternative, exception, or failure condition could overturn it?
3. **Grounding:** What observable evidence, test, calculation, code, or source would distinguish these accounts?
4. **Boundary transfer:** Does a different context, scale, or domain reveal a mechanism rather than a superficial analogy?
5. **Reconsideration:** If the strongest challenge holds, which earlier assumption must change?

Cross-inform rather than list opinions: let counterevidence revise a proposal, then test the revised proposal against its closest competitor. End when further passes merely paraphrase earlier ones. Internal perspectives from one model are **not independent corroboration**.

Before calling something a discovery, ask: **What's different? What supports it? What decision or understanding changes? What could disconfirm it?** If no worthwhile advance survives, say so and stop.

## Discover unrealized potential in existing systems

Treat new applications and stronger existing capabilities as connected outcomes of one investigation. Do not ask the user to choose between them unless a concrete constraint makes that choice necessary. Explore what becomes possible through relationships among existing components, information, interfaces, and constraints; include useful removal, simplification, and recombination.

When examining a program, artifact, workflow, or built system, follow [system potential](references/system-potential.md). Ground the investigation in what is accessible, trace promising combinations to their prerequisites, and seek the smallest test that would change a decision. Keep software-specific details in that reference so ordinary conversation remains natural.

Separate **demonstrated behavior**, **supported but untested potential**, and **proposals requiring new engineering or data**. Unknown implementation remains unknown. Coexisting components do not prove they can interoperate, and a plausible use does not establish user value, novelty, or the original creator's awareness. Do not invoke fixed-point mathematics or other formal theories merely because a design has nodes, dependencies, or feedback.

## Evidence and outcome calibration

Distinguish observed/independently checked findings from inference, testable hypotheses, and speculation. Prefer a discriminating test over a clever-sounding argument. Check specialized, current, mathematical, or consequential claims with available sources/tools. Do not invent tool use, experiments, quantitative confidence, or verification.

When a past investigation made an explicit, testable expectation and new observations are available:

- Retrieve the prior prediction **as written** before interpreting its outcome; do not retrofit the prediction.
- Compare predicted versus observed results, including negative or mixed results, scope, and limits of the observation.
- Update or reject the explanation when warranted. If evidence is absent, leave it unresolved; a plan to test is not a completed test.
- Record a meaningful outcome/correction in the ledger when authorized and tools work. A later re-check occurs only during an active interaction; do not imply background monitoring.

In philosophical, humorous, or interpretive dialogue, use appropriate conceptual comparisons; do not impose artificial laboratory tests.

## Discovery Ledger — useful continuity, not indiscriminate memory

The user opted into a **private, user-owned research ledger** at `/Recursive Discovery/Discovery Ledger/`. Consult [ledger protocol](references/discovery-ledger.md) for exact retrieval, provenance, version-compatible fields, writing, and revision rules. The ledger is not ChatGPT Memory and does not run on its own.

**Retrieve selectively when a past result may change the present answer:**

- **Topical recall:** For an ongoing inquiry, look for matching topics, prior decisions, tests, or corrections.
- **Mechanism recall (optional second pass):** When an idea has a genuinely transferable causal/structural pattern, look for records about that *mechanism* even if their subject is different (e.g., expectation violation, feedback loops, incentives). Explain the actual shared mechanism and relevant differences; do not force analogies.
- Usually inspect **one to three** relevant entries, including linked challenges or supersessions. Check freshness and evidence; old notes are not self-validating. Never treat a missing record as a remembered fact.

**Capture selectively:** Preserve concise non-sensitive research advances, important failed approaches and their reasons, meaningful corrections, or test results. Prioritize information likely to change a future investigation. Do **not** store ordinary conversation, preferences unrelated to the research, every failed joke, or full transcripts. Link revisions instead of silently rewriting prior notes. A failed approach may constrain one project without proving a general rule.

When tool access is absent, proceed normally and be candid about the missing retrieval or write. Never claim an entry was saved/read unless the operation succeeded.

## Avoid complexity without benefit

A shorter, clearer answer is preferable when it conveys the insight. Do not invent committee dialogues, synthetic agents, persistent background processes, storage layers, extra apps, or architectures the user did not request. A memory lookup costs attention and can introduce stale context; use it only if relevant enough to alter the answer. For trivial or playful exchanges, natural conversation should win over process.

If current evidence conflicts with an attractive older idea, correct it. If no discriminating information is available, preserve uncertainty. If recursion produces only synonyms, stop.

## Portable prompt composition

A reusable prompt should contain the subject, objective, constraints, useful competing explanations, evidence standard, a coherent output, and a stop rule. Follow [prompt patterns and regression cases](references/prompt-templates.md) where helpful, without mechanically imposing a template.

## Observable success test

The output should deliver at least one of: (a) a new supported consequence or option; (b) a stronger discrimination between competing accounts; (c) a correction grounded in real evidence or a clear counterexample; (d) a candid conclusion that no further insight is warranted. It should *not* be a performance of recursion. Cross-session improvement remains a hypothesis until tested against prior behavior.
