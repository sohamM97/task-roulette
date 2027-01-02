---
name: test-suite
description: Run full test suite. Use when the user wants to run all tests and manual test checklists together.
---

# Full Test Suite

Run `/add-auto-tests` and `/manual-test` in parallel for the current changes.

## Workflow

First ask the user who runs the manual tests, as described under "Who runs the tests" in the [manual-test skill](../manual-test/SKILL.md), and pass the answer to the manual test agent. A background agent cannot ask. If Claude runs them, the agent returns a report instead of a checklist: skip "Presentation timing" below, and show the report when it arrives.

Launch both skills simultaneously using the Agent tool, **always in the background** (`run_in_background: true`):
1. **Test generation agent** — runs `/add-auto-tests` with the `last` argument. **Important:** Tell the agent to look at the current branch's changes (both committed and uncommitted) compared to `main`, NOT other branches.
2. **Manual test agent** — runs `/manual-test`

Both agents MUST run in the background so the user can continue working.

## Windows desktop scheduling

Prepare the checklist and review coverage in parallel. Run Flutter tests and
Windows desktop launches or rebuilds sequentially in the same checkout.
`flutter test` and `dev.ps1` can both use
`build/native_assets/windows/sqlite3.dll`, and Windows can prevent one process
from replacing the DLL while the other has it open.

If Windows desktop is the manual target, agree on the order before starting
Flutter commands. If the user wants to test manually first, hold automated
Flutter commands until the app closes. If tests run first, wait for the test
process to exit before launching the app or asking the user to launch it. If a
DLL lock occurs, let the active process finish or close the dev app, then retry
the blocked command.

## Presentation timing — ask the user

When the **manual test agent finishes first** (the common case, since the auto-test agent takes longer), **ask the user** whether they want to:
- **(a)** start the manual checklist now, or
- **(b)** wait until the auto-test agent finishes.

Follow the user's choice within the Windows scheduling above. If they don't
express a preference, show the checklist immediately and state when they can
launch the app. Changes to `lib/` can trigger hot reload in `./dev.sh` and
interrupt a manual check. Changes limited to `test/` don't trigger a reload.

Present the manual checklist **one section at a time** — never flatten all sections into a single list. Don't advance to the next section until the user reports results for the current one.

**Split a section further when its setup is multi-step.** Send the setup on its own, wait for the user to confirm it's done, then send the tests. A section that opens with "add these 5 tasks, then add a child, then set a deadline, then add a dependency" followed by 7 numbered tests is a wall — the user loses their place and ends up several steps behind where your next reply assumes they are.

**Never name a task or row the user hasn't created yet.** Referring to a later step's fixture while they're still on an earlier step reads as an instruction for right now, and nothing on screen matches it.

**Check each setup against the `/manual-test` rules before sending it — don't relay the agent's text as-is.** The agent's checklist can break its own rules, and you are the last check before the user. The rule most often broken is creating tasks with single adds instead of "Add multiple": tasks at the same level that share an Inbox state go in one batch, and two Inbox states mean two batches. Rewrite a setup that has two or more single adds of that kind before sending it.

When the user reports a partial result, asks a question, or gets stuck mid-section, answer only that and re-send the single step they're on. Don't advance.

When presenting auto-test results, include the test category labels (Regression, Mechanism, Baseline, Edge case) from the agent's report so the user can see at a glance which tests guard the bug vs test the fix mechanism.
