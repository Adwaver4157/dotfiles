---
description: Generate a concise one-line Conventional Commit from staged changes and commit (no push; prints the push commands for the user).
---

Create a commit from the currently **staged** changes.

Steps:
1. Run `git diff --cached`. If nothing is staged, stop and tell the user to stage
   files first — do NOT run `git add -A` / `git add .` yourself.
2. Infer the primary intent of the change.
3. Commit with a **single-line** Conventional Commit message:
   `type(scope): description`
   - types: feat, fix, perf, refactor, chore, docs, test, style
   - one line only; add a short body ONLY if the change is genuinely non-obvious
   - scope is optional and conceptual (never a filename)
   - description: English, imperative, concise
4. Do NOT add a `Co-Authored-By` trailer or any "Generated with Claude Code" footer.
5. Do NOT push. Instead, end your reply with the exact commands the user should
   run to push, ready to copy, so they never have to ask:
   - Check the state first: `git rev-parse --abbrev-ref @{u}` (is there an
     upstream?) and `git status -sb` (ahead/behind).
   - Upstream exists: `cd <repo or worktree path> && git push`
   - No upstream yet: `cd <repo or worktree path> && git push -u origin <branch>`
   - Branch has no pull request and is not the default branch: also give the
     `gh pr create --base <default> --head <branch> --title "<title>"` command
     (with `--body-file <path>` if a body was prepared).
   - If the branch is behind its upstream, say so and give `git pull --rebase`
     before the push. Never suggest a force push.
   - Mention anything the push triggers that the user should know about first
     (e.g. CI that publishes files, a required approval).

If the user passed text after `/commit`, treat it as the intent to ground the message.
