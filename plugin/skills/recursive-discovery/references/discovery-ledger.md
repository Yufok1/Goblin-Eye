# Discovery Ledger protocol v2 — selective, corrigible research memory

## What the ledger is

A private, user-owned set of **observable research outcomes**, not a hidden reasoning transcript, an independent model, or a background monitor. Storage: `/Recursive Discovery/Discovery Ledger/`; meaningful entries live under `entries/`, with one Markdown file per finding/revision. Older v1 files remain usable without migration. The user's standing opt-in applies only to non-sensitive findings arising in Recursive Discovery; ask before saving sensitive matters. Never save secrets, credentials, unrelated personal material, or private third-party data.

## Retrieval: two different kinds of relevance

For a continuing inquiry, use available Files tools to search/list the `entries/` folder, then read the relevant files. Start with a **topical** match to prior subject, test, rejection, or correction. If the current question plausibly transfers a mechanism across domains and that comparison would change the response, perform at most **one further mechanism-oriented search** (examples: `feedback calibration`, `expectation violation`, `incentive misalignment`, `recursion convergence`). Scope to this ledger when possible; do not sweep the whole user Library for a profile.

Prefer 1–3 high-value entries over broad ingestion. Follow `related`, `supersedes`, and `challenges` references when consequential, and weigh direct evidence above metaphor. Do not pretend a tag match means a causal analogy is sound. Explain both the common mechanism and the key domain difference before using a cross-domain connection. If no file is found or tools are unavailable, do not invent a record.

## Write only durable advances

Create one UTF-8 Markdown entry in `entries/YYYY-MM-DD-NNN-short-topic.md` only when the inquiry produces a substantive new finding, a significant project-specific rejected approach, a discriminating prediction, actual test result, nontrivial correction, or informative negative result. Avoid duplicates, routine chatter, minor preference tracking, or saving every failed attempt. Check the destination folder before choosing a unique basename. Use available Library upload/write tools and confirm the returned path; never claim persistence on intention alone.

Use concise, inspectable descriptions. When recording a **failed approach**, say the attempted approach, observed failure, and bounded lesson; don't exaggerate into a universal claim. When recording a **prediction**, record what outcome would count, the comparator, measurement method, and (if meaningful) time horizon *before* data arrives. On a later active turn, compare against observed results without rewriting the prediction; write a linked correction/outcome entry if the result is durable.

## Entry format (v2, compatible with v1)

```markdown
---
id: RD-YYYYMMDD-NNN
recorded_utc: YYYY-MM-DDTHH:MM:SSZ
subject: short descriptive subject
status: hypothesis | provisional | verified | challenged | superseded | rejected | open
kind: observation | synthesis | test | correction | question | negative-result
mechanism_tags: [feedback-loop, incentive-mismatch]
related: []
challenges: []
supersedes: []
---
# Human-readable title

## Starting question
...

## Findings and support
- Observed facts and exact provenance: ...
- Reasoned inferences: ...
- Hypotheses and uncertainty: ...

## Failed approaches / counterperspective (when material)
- Attempt, outcome, reason, boundary of lesson: ...

## Prediction and discriminator (only if testable)
- Prediction as originally specified: ...
- Alternative and distinguishing measurement: ...
- Status: untested | awaiting observation | supported | refuted | mixed

## Observed outcome (only if actually checked)
- Date/method/source, prediction-versus-observation, limits: ...

## Next worthwhile test / question
...

## Revision notes
Links to earlier IDs and the exact change; otherwise `None`.
```

`mechanism_tags`, `Prediction`, `Observed outcome`, and `Failed approaches` are optional: leave absent rather than fill with boilerplate. Earlier entries lacking them are valid. **Verified** requires appropriate independent evidence and a checked method; a user observation alone or internal agreement does not verify a general theory. Preserve source URLs/titles/dates for tool-researched claims when useful.

## Corrections and failed predictions

Do not silently overwrite an earlier record. A later result references it through `challenges` or `supersedes`; explain what evidence changed, what survived, and what remains unresolved. Don't infer a failure rate from an unrepresentative example. A project-specific rejection can be revisited under materially different constraints. Report genuine contradictions rather than averaging them into false consensus.

## Control, privacy, and operational limits

User-owned Library records are inspectable and can be edited or removed at the user's request. Stop new logging if the user asks. Never store hidden chain-of-thought or pretend to launch subagents. Retrieval and storage happen only within an active interaction with available tools, not continuously between chats. Keep file access strictly relevant. Prefer one useful entry to ten thin entries.
