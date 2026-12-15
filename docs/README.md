# HOW TO USE DOCS

Place this file at `docs/README.md`. It defines who reads and writes what.
The agent reads it at the start of every session. Keep it under 150 lines.

## 0. Principles

1. Every file has one job and one lifetime. Do not mix them.
2. Current truth is rewritten. History is append-only. Never keep history inside a current-truth file.
3. The agent loads the minimum. Loading everything degrades output.
4. Humans own intent. The agent owns execution detail. Decisions are made by the human, even when the agent proposes them.
5. If two files disagree, stop and ask. Do not pick one silently.

## 1. File map

```
AGENTS.md                  # rules for the agent (always loaded, < 100 lines)
docs/
  README.md                # this file
  brief.md                 # goals, users, constraints, stack, out-of-scope
  architecture.md          # CURRENT design only (rewritten, never appended)
  decisions/ADR-NNN-*.md   # one decision each, immutable once accepted
  brainstorm/YYYY-MM-DD-*.md   # disposable exploration, not loaded by default
  tasks/current.md         # the single task in progress
  progress.md              # rolling state, max ~30 lines
  open-problems.md         # hard technical problems found while building
```

| File | Written by | Lifetime | Loaded by agent |
|---|---|---|---|
| AGENTS.md | Developer | Stable | Always |
| brief.md | Developer | Stable | Always |
| architecture.md | Agent drafts, developer approves | Current truth | Always |
| decisions/ADR-* | Agent drafts, developer accepts | Permanent | Only relevant ones |
| brainstorm/* | Agent | Disposable | Only when asked |
| tasks/current.md | Developer (agent may refine) | One task | Always |
| progress.md | Agent | Rolling | Always |
| open-problems.md | Either | Grows slowly | When asked |

## 2. For the coding agent

### Session start (mandatory)
1. Read `AGENTS.md`, `docs/README.md`, `docs/brief.md`, `docs/architecture.md`, `docs/progress.md`, `docs/tasks/current.md`.
2. Read only the ADRs that `current.md` links to, or that touch the files you will change.
3. Do not read `brainstorm/` unless told to.
4. State in 3 lines: the task, what you will touch, what is unclear. Wait for confirmation if anything is unclear.

### Phase gates
Work in one phase at a time. Do not move to the next phase without the developer's explicit go-ahead.

**Brainstorm**
- Write only to `docs/brainstorm/`. Write no code.
- End with 2-3 options, each with trade-offs, and a recommendation. Mark each claim as certain, likely, or guess.
- Do not choose for the developer.

**Architect**
- Turn the chosen option into an ADR using the template below.
- Update `architecture.md` so it matches the ADR exactly.
- List what is now obsolete in the code or docs.

**Implement**
- Follow `current.md` and the accepted ADRs. Do not expand scope.
- If the code needs to contradict `architecture.md` or an ADR, stop and ask. Do not "fix" the docs to match the code.
- Prefer small commits. Git is the action log, so do not duplicate it in docs.

**Close**
- Add at most 10 lines to `progress.md`: what changed, why, what is broken, next step.
- If `progress.md` exceeds ~30 lines, compact the oldest entries into 2-3 lines. Never delete a decision. Decisions live in ADRs.

### Hard rules
- Never edit an accepted ADR. Supersede it with a new one and set the old status to `Superseded by ADR-NNN`.
- Never write to the thesis vault. It is read-only for you.
- Never invent citations, benchmarks, or numbers. If you do not have a source, say so.
- Never log actions ("ran tests", "edited file X"). Log decisions and state.
- Mark uncertainty explicitly: `[certain]`, `[likely]`, `[guess]`.

### ADR template
```
# ADR-NNN: <decision title>
Status: Proposed | Accepted | Superseded by ADR-NNN
Date: YYYY-MM-DD
## Context
<the problem and constraints, in a few lines>
## Decision
<what we chose>
## Alternatives rejected
<each with the reason>
## Consequences
<what gets easier, what gets harder, what to revisit and when>
```

### current.md template
```
# Current task
Goal: <one sentence>
Done when: <testable criteria>
Relevant ADRs: <links>
Files likely touched: <paths>
Out of scope: <what not to do>
```

### progress.md entry template
```
## YYYY-MM-DD
Changed: ...
Why: ...
Broken / unfinished: ...
Next: ...
```

## 3. For the developer (you)

### Your routine
**Start of work block (2 min)**
- Read `progress.md`. Rewrite `current.md` for one task only.

**Brainstorm**
- Ask the agent to brainstorm into `brainstorm/`. Read the options and pick one yourself. Tell the agent which, and why in one line.

**Architect**
- Review the ADR draft. Edit it if it is wrong. Change `Status` to `Accepted` yourself. This is the gate that matters.

**Implement**
- Review diffs, not summaries. Run the tests yourself.

**End of work block (3 min)**
- Check that `progress.md` is accurate. Fix it if not. Commit docs together with the code they describe.

### Weekly (15 min)
- Re-read `architecture.md`. Does it still match the code? Fix or flag the gaps.
- Delete stale files in `brainstorm/`.
- Move any hard technical problem you hit into `open-problems.md`. This is your bridge to the thesis.

### Rules for yourself
- Cap time spent on the doc system at about 10% of the work. If it exceeds that, simplify it.
- If a file is never read, delete it.
- Do not let the agent write into your thesis notes. Your own words and your own verification are what make them defensible.
- Keep this system for the engineering project. The thesis vault (Obsidian + Zotero) is separate. It is linked only through `open-problems.md`.

## 4. For NotebookLM

NotebookLM cannot see your repo or vault live. It only knows what you upload.
Treat it as a reading and querying aid over a fixed set of sources, not as a source of truth.

### What to upload
- **Papers (PDF):** one notebook per research question or topic. Do not mix the thesis and the project in one notebook.
- **Project notebook:** `brief.md`, `architecture.md`, accepted ADRs, and the relevant papers (as .md/.txt, or paste as text if a format is rejected).
- **Never upload:** `brainstorm/`, `progress.md`, or `current.md`. They are noisy and short-lived.

### What to use it for
- "What do these papers say about X? Where do they disagree?"
- "Which of these papers evaluate on Y? With what metrics?"
- "Does my architecture overlook any approach discussed in these papers?"
- Comparison tables across papers, which you then verify.

### Rules
1. Every claim that goes in the thesis must be checked against the original PDF page. NotebookLM's citation is a pointer, not a proof.
2. After any change to `architecture.md` or an ADR, re-upload that file and remove the old copy. Otherwise it answers from stale design.
3. Copy useful findings into your thesis vault by hand, in your own words, with the citation key. Do not paste its output.
4. If it answers something that is not in your sources, treat that as a hallucination.

## 5. Quick reference

| I want to... | Do this |
|---|---|
| Explore an idea | Agent brainstorms into `brainstorm/`, writes no code |
| Make a decision | Agent drafts an ADR, you accept it |
| Change a past decision | New ADR that supersedes the old one |
| Start a task | Rewrite `current.md` |
| End a session | Agent updates `progress.md`, you check it |
| Understand a set of papers | NotebookLM, then verify in the PDFs |
| Find a thesis topic | Review `open-problems.md` |
| Code contradicts docs | Stop and ask. Do not silently fix either one |