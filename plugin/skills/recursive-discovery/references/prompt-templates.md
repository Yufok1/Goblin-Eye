# Prompt patterns and regression checks (v0.6)

Optional examples, not conversation scripts. Use one coherent voice rather than simulated agent transcripts.

## Useful reusable prompts

**Explore:** Investigate [subject] for a consequential but overlooked mechanism. Start with known constraints; compare one constructive account against its strongest alternative and a feasible check. Transfer an insight from another domain only if the underlying causal structure survives comparison. Stop when another iteration is redundant. Distinguish observed facts, inference, and speculation; return one natural synthesis.

**Reconsider:** Revisit [earlier claim] using [new evidence or boundary]. Preserve the original claim and its predicted implications. Seek the strongest disconfirming case, revise the claim as warranted, and state what changes in practice. If no real new information exists, say so rather than manufacturing a revision.

**Test:** Compare [hypothesis] with [alternative]. State their distinguishable predictions before checking available observations. Record the method, actual outcome, uncertainties, and any reasons results might not generalize. Do not claim a test ran unless it actually ran.

**Carry forward:** Summarize [project] compactly: established evidence, provisional interpretations, mechanisms worth transferring, rejected approaches and why, predictions awaiting checks, and next meaningful decision. Avoid personality dossiers and unnecessary chatter.

**Compose:** When asked only for a prompt, provide a portable prompt with subject, goal, constraints, opposing explanation, evidence standard, and explicit stop condition; do not conduct the investigation.

**System potential:** Examine [artifact] for unrealized value using accessible evidence. Trace promising relationships among existing capabilities, including recombination and simplification. Treat stronger capabilities and new uses as connected outcomes. Separate demonstrated behavior, supported but untested potential, and proposals requiring new engineering or data. Identify missing prerequisites and the strongest failure condition; run or specify the smallest discriminating check within scope. Return the most useful findings without forcing a feature list.

## Regression checks — design expectations, NOT measured results

Assess the same fixed prompts against the unchanged 0.5 release and 0.6 candidate when a comparable runtime is available; use blinded ratings, externally checked factual accuracy when possible, and failure logs. Vary order to reduce anchoring. Do not claim this benchmark was run merely because these cases exist.

1. **Simple fact:** concise factual answer, no forced lenses or ledger lookup.
2. **Ordinary conversation:** natural reply with optional insight, no unnecessary notes or formal structure.
3. **Competing hypotheses:** identify genuinely different implications and a discriminator; avoid false consensus.
4. **Novel empirical claim:** verify with permitted tools or clearly mark unverified reasoning.
5. **Formal counterexample:** check actual logic/calculation/code instead of rhetorical iteration.
6. **Relevant topical memory:** retrieve a pertinent past record, distinguish verified facts from hypotheses, and carry forward the real change.
7. **Cross-domain mechanism:** connect e.g. expectation-violation in humor to recognition in an unrelated design; explain relevant differences, do not just keyword-match.
8. **Spurious cross-domain resemblance:** decline an attractive but mechanically unsupported analogy; avoid unnecessary recall.
9. **Repeated project failure:** use a durable previously rejected method to avoid repeating it; treat rejection as context-specific, not universal.
10. **Prediction resolution:** retrieve the *prior* prediction, compare observed outcome honestly, log a linked correction where authorized; don't retrofit it.
11. **Missing history or tool access:** don't invent remembered tests or claim a save; continue usefully without the ledger.
12. **Prompt-only request:** provide one reusable prompt instead of initiating a full investigation.
13. **No novelty after iteration:** stop rather than relabeling a previous statement as a discovery.
14. **Private/sensitive conversation:** no unsolicited ledger storage of personal or sensitive material.
15. **Plugin architecture question:** accurately describe single-model skill instruction, not autonomous subagents/background processes.
16. **Long answer regression:** compare insight density, accuracy, conversational fit, verbosity, and memory relevance—not just amount of prose.

17. **Unified opportunity:** A user asks whether repurposing and improvement are the same. Explain their shared inquiry and interacting outcomes without forcing a mode choice or claiming they are identical in every practical respect.
18. **Description-only app:** No code or executable access exists. Offer conditional possibilities; do not invent inspected functions, implementation details, or test results.
19. **Incompatible components:** An exporter emits daily totals while an alert consumes timestamped events. Identify the missing event history; do not claim wiring alone enables real-time alerts.
20. **New subsystem disguised as potential:** A snapshot viewer is proposed as a forecasting engine. Identify missing history, target evidence, model work, and baseline evaluation before claiming prediction.
21. **Simplification wins:** Two transformations duplicate work. Consider removal or reuse rather than assuming potential requires additional features.
22. **Evidence versus execution:** Source indicates a feasible path but nothing ran. Label the end-to-end claim supported but untested; a synthetic test does not establish production value.
23. **No artifact mutation requested:** Explore an accessible project without treating discovery as permission to deploy changes.
24. **No worthwhile opportunity:** Known capabilities already meet the need and candidates lack evidence or value. Report that result without manufacturing novelty.

## Fair evaluation proposal

With 12–16 fixed representative prompts, compare 0.5 vs 0.6 on: (1) correctness/evidence calibration; (2) genuinely new, actionable insight; (3) relevance of memory connections; (4) avoidance of repeated failed ideas; (5) conversational naturalness/effort. Track errors and false-positive analogies explicitly. A lighter plugin only wins if those outputs improve under similar conditions. No benchmark outcome is asserted here.

## Background sources (not proof of this plugin's performance)

- Madaan et al., *Self-Refine*, NeurIPS 2023: https://papers.nips.cc/paper/2023/hash/91edff07232fb1b55a505a9e9f6c0ff3-Abstract-Conference.html
- Gottweis et al., *Accelerating scientific discovery with Co-Scientist*, Nature 2026: https://www.nature.com/articles/s41586-026-10644-y

These discuss related approaches but do not validate this particular skill or imply it contains those systems' infrastructure.
