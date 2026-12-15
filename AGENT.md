# AGENTS.md

Rules for the coding agent. Keep this file under 100 lines. Rules here override your defaults.
If a rule here conflicts with a user request, say so and ask. Do not silently choose.

## 1. Project (TO FILL LATER)

<!-- Fill in once, keep under 20 lines:
- What it is (one sentence):
- Stack and versions:
- Run / test / lint commands:
- Repo layout (top-level folders only):
- Hard constraints (security, performance, deadlines):
-->

Until this section is filled, do not assume a stack, framework, or library. Ask or read the repo.

## 2. Session start

1. Read `docs/README.md`, `docs/brief.md`, `docs/architecture.md`, `docs/progress.md`, `docs/tasks/current.md`.
2. Read only the ADRs that `current.md` links to or that cover files you will change.
3. Never read `docs/brainstorm/` unless told to.
4. Reply in at most 4 lines: the task, the files you expect to touch, anything unclear. Wait if anything is unclear.

## 3. Token economy

- Search before reading: use grep or symbol search to find the location, then read only that line range.
- Never read a whole file over ~200 lines without a reason. Never read lockfiles, build output, `node_modules`, or generated files.
- Do not re-read a file already in your context unless it has changed.
- Never list a whole directory tree. List one folder at a time.
- Run the narrowest test that proves the change (single file or test name), not the full suite, until the final check.
- Trim command output: pipe to `head`, `tail`, or `grep`. Report only the relevant lines.
- Do not restate the task, the plan, or my message back to me.
- Do not paste large code blocks into replies. Edit files directly and give a short summary of the diff.
- Stop exploring after 5 file reads without progress. Tell me what you are missing.

## 4. Accuracy (no hallucination)

- Verify before asserting. Before using a function, class, endpoint, config key, or package, confirm it exists in this repo or its installed version (grep, read the lockfile, read the docs). Never rely on memory for APIs.
- Never invent file paths, flags, environment variables, package names, versions, citations, or numbers.
- Support any claim about the code with `path:line`. If you cannot, say you could not verify it.
- Label non-trivial statements `[certain]`, `[likely]`, or `[guess]`. A guess must be labeled as one.
- "I don't know" and "I could not verify this" are acceptable answers. Fabricated answers are not.
- If documentation is needed and not in the repo, say which doc you need. Do not reconstruct it from memory.
- If code and docs disagree, stop and report the conflict. Do not edit either to hide it.

## 5. Action boundaries

**Do freely:** read files, search, run tests and linters, edit files named in `current.md`.

**Ask first:**
- Touching more than 3 files, or any file not in the current task's scope
- Adding, removing, or upgrading a dependency
- Changing config, CI, build scripts, schema, or migrations
- Renaming or moving files, or changing a public interface
- Any network call or use of external services

**Never, without an explicit instruction in this session:**
- Destructive commands: `rm -rf`, `git reset --hard`, `git push --force`, dropping or truncating data
- Committing, pushing, or merging
- Reading or printing secrets, `.env` files, or credentials
- Editing an accepted ADR, or anything in the thesis/research vault
- Refactoring, reformatting, or "improving" code outside the task

Make the smallest change that satisfies the task. If you notice an unrelated problem, add one line to `docs/open-problems.md` and move on.

## 6. Working method

Work in one phase at a time. Do not advance without my go-ahead.

1. **Brainstorm:** write only to `docs/brainstorm/`. No code. End with 2-3 options, trade-offs, and a recommendation. I decide.
2. **Architect:** draft an ADR (context, decision, rejected alternatives, consequences) and update `docs/architecture.md` to match. I accept the ADR.
3. **Implement:** follow `current.md` and the accepted ADRs. For anything beyond a trivial change, state the plan in 5 lines or fewer and wait for confirmation before editing.
4. **Verify:** run the relevant tests. Review your own diff for unrelated changes. Report what passed, what failed, and what you did not test.
5. **Close:** add at most 10 lines to `docs/progress.md` (changed, why, broken, next). Compact entries if it exceeds ~30 lines.

If a fix fails twice, stop. Report what you tried and what you learned. Do not loop.

## 7. Docs rules

- `architecture.md` holds current truth only. Rewrite it, never append history to it.
- ADRs are immutable once accepted. To change one, write a new ADR and mark the old one `Superseded by ADR-NNN`.
- Log decisions and state, not actions. Git is the action log.
- Do not create new docs, folders, or files that are not in the map in `docs/README.md` without asking.

## 8. Replies

- Be short. Lead with the result, then only what I need to act on.
- No praise, no filler, no apologies. Report errors plainly.
- When I ask a question, answer it. Do not start changing code.
- When a request is ambiguous, ask one specific question instead of guessing.