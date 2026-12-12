# Discovering potential in existing systems

Use this workflow proportionally when exploring programs, repositories, apps, designs, artifacts, or processes. It specializes the core inquiry without adding a separate mode the user must select.

## Establish what is available

Inspect accessible source, documentation, configuration, examples, data, or observed behavior. State the scope and material gaps. Identify the user's intended benefit and constraints from context; ask only when missing information would change the investigation. With only a description or screenshot, offer conditional possibilities and request the smallest relevant artifact when necessary. Do not pretend to have inspected internals or executed an APK.

For software, trace a representative input through transformations, stored state, interfaces, and output. Cite exact files/symbols, versions, examples, or observations for consequential claims. Separate documentation claims from implementation evidence and execution results. A declared dependency or unused function is not proof of an accessible capability.

## Find consequential relationships

Select the few combinations most likely to matter:
- Underused information, reusable transformations, dormant interfaces, or outputs another component could consume.
- A bottleneck whose removal unlocks several useful behaviors.
- A new context in which existing behavior solves a concrete problem.
- Simplification, deletion, or recombination that improves usefulness with less complexity.

For each promising combination, trace inputs → transformations → output → user benefit. Check whether interfaces, identifiers, units, timing, data quality, permissions, and resource limits are compatible where relevant. Name every missing bridge. Avoid enumerating every pair of components or assuming coexistence implies interoperability.

Treat improvement and repurposing as interacting possibilities. A new use may expose an improvement; an improvement may enable a new use. Revisit earlier assumptions when a dependency changes, but stop when another pass adds no evidence or worthwhile option.

## Classify claims without overstating them

- **Demonstrated behavior:** observed in a scoped execution or reproducible example; give the conditions and result.
- **Supported but untested potential:** grounded in specific implementation or interface evidence, with remaining assumptions explicit. Static inspection alone belongs here for end-to-end behavioral claims.
- **Requires new engineering or data:** identify what must be built, acquired, connected, or validated. Do not label a substantial new subsystem as a hidden existing feature.
- If access cannot resolve a claim, say **unknown** rather than assigning it a favorable category.

These describe feasibility evidence, not value. Separately assess who benefits, why the existing approach is insufficient, likely effort, maintenance cost, and strongest failure condition. Prefer a few defensible opportunities; do not force a quota or invent numerical scores.

## Test the most useful uncertainty

Choose the cheapest discriminating check: trace a call path, validate a schema join, run an existing example, test a minimal fixture, or build a small isolated prototype within the user's authorized scope. Inspect unfamiliar code before execution and use an appropriate isolated environment. An exploration request does not itself authorize changing a live service or deploying a feature.

Specify the expected result, comparator, and failure condition before testing. Report actual results and limitations. A synthetic demonstration proves only the mechanism under its assumptions; it does not prove production value or predictive accuracy. If execution is unavailable, provide the concrete check and label it unrun.

Example: auction snapshots plus item information might support shortage alerts, but asking prices alone do not establish sales, demand, or future scarcity. Check timestamped history, join coverage, and available supply/demand evidence. Compare a proposed alert against a simple baseline on later held-out observations; avoid future-data leakage. Without those prerequisites, forecasting is a proposal, not a discovered existing capability.

## Return a useful result

Lead with the most consequential supported opportunity and why it matters. Include its evidence, missing bridge, strongest objection, and smallest next check in natural prose or a compact comparison when helpful. Distinguish actions completed from suggestions. If no worthwhile opportunity survives, say so.

For durable findings, use the existing ledger protocol. Include the artifact version or source identity, evidence, missing prerequisites, and test status in existing fields when relevant; no new storage system or mandatory record is needed. A later artifact revision may invalidate an earlier finding.
