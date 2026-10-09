---
name: review-standards
description: The user's personal code review standards, applied in any project — comment style (short, current state only), minimal root-cause fixes over defensive layers, and whatever rules are added below over time. Use when reviewing a diff, branch, PR or file for the user, when asked to "review", "clean up" or "tidy" code, or when the user says "review it the usual way". Also handles `/review-standards add <rule>` to record a new rule.
---

# Review standards

The user's review rules. Apply them to the code under review, and follow them when writing
code too. Each rule has a **Why** so you can judge edge cases instead of matching text.

If invoked with `add <rule>`, skip to **Adding a rule** below.

## How to review

1. Work out the scope: the given target, otherwise the uncommitted diff, otherwise the current
   branch against its base. Review only code in scope. Report pre-existing issues outside it only
   if the user asked for a sweep.
2. Check every rule below against the scope. Use the **Check** hints to find candidates, then read
   each one in context before reporting it.
3. Report findings grouped by rule, as `path:line` plus a one-line problem and the proposed text.
   Leave out rules with no findings.
4. Apply the fixes when the user asked for that ("clean up", "fix", "tidy"). Otherwise ask first.
   After editing, run the project's type check or build. Comment edits can break doc-comment
   syntax or string literals.

## Rules

### Comments are short

One line that states the non-obvious fact: a constraint, a reason, or a gotcha. Use multiple
lines only when the reasoning can't be compressed. Don't restate what the code, the type
signature or a name already says. Don't explain a decision at length when a pointer is enough
("see the router note above", "see PLAN.md"). Don't describe what the code already shows (what a
struct contains, which fields exist) or explain general language, library or format knowledge.
Those details add nothing and go stale when the code changes. Don't justify a design choice that
makes sense on its face, such as a separate config struct per section. Justify only choices a
reader would question. Delete such a comment outright rather than shortening it.

**Why:** long comments go unread and drift out of date. The user flagged a 4-line comment
explaining two error types as too long; one line said it. They also flagged
"`[app]`: everything except the database. All keys live under named sections, since TOML nests
any key after a `[table]` header under that table." as overly specific, adding no value, and
liable to become untrue, and "`[database]`. Separate from `Config` so `migrate` can load only
this section." as justifying something that needs no justification.

**Check:** comment blocks of 3 or more lines; doc comments longer than the item they document;
comments that paraphrase the next line; comments that list or summarise an item's contents;
comments explaining how a language, library or file format works rather than why this code
does something; "Separate/split out so …" or "X rather than Y because …" where no reader would
ask for Y.

Example:
```rust
// Before (4 lines):
// `PasswordHash::new` (the `phc` crate's parser) and `Argon2::hash_password` above return
// different, unrelated error types (`phc::Error` vs. `password_hash::Error`) despite both
// living under the `argon2::password_hash` module — hence the boxed `dyn Error` source
// field on `AppError::PasswordHash` rather than one concrete type.
// After:
// Returns `phc::Error`, not `password_hash::Error` like above; hence the boxed source.
```

### Comments describe the current state, never the change

A comment says what the code does and why. It never says how the code differed before:
"now", "no longer", "the old X", "the original message", "added to", "instead of the previous",
"matching the old behavior". History belongs in commit messages. The same applies to comments
explaining code that is *absent* because it was removed ("No foo() call here — …"). Restate
those as the current fact ("The router guard bootstraps the session.") or delete them.

**Why:** a reader of the file never saw the old version, so change-relative wording describes
something they can't see and goes stale after one more change.

**Check:** `grep -nEi '(//|#|/\*|<!--|\*).*\b(now|no longer|old|original|previously|used to|added|removed|replaced|anymore|instead of the)\b'`.
Skip false positives: a test step that describes runtime state changing ("the refresh token is
now revoked") is current-state wording.

### Fixes are minimal and at the root cause

Fix a bug where its cause lives, with the smallest change. Don't add defensive layers such as
retries, reload loops, redirect detection, loop guards, extra cache rules or fallback branches to
paper over a problem whose real cause is elsewhere, often infra config. Robustness extras are an
optional suggestion, never bundled into the fix. Staging doesn't need to degrade gracefully.

**Why:** in canst a staging-only CORS error got an app-side workaround (manual redirect
detection, auto-reload, a no-cache rule) before anyone found that the cause was the Ingress
config. The user rejected the whole workaround.

**Check:** in a diff that fixes a bug, flag any added code that handles the symptom rather than
the cause. Also check the diagnosis against everything the user reported. A single observation
that contradicts the theory, such as "it happens even after a force reload", means the theory is
wrong.

## Adding a rule

**Rule (always on).** When the user corrects code style or review judgment in any session and the
correction is general rather than project-specific, ask whether it should become a rule here.
Edit this file only after an explicit yes.

**`/review-standards add <rule>`**, or a yes to the question above:
1. If the rule overlaps an existing one, extend that one instead of adding a near-duplicate.
2. Write it in the same shape: a short imperative heading, the rule in a few sentences,
   **Why** (the concrete incident, if any), **Check** (how to find violations), and optionally a
   before/after example from the real code.
3. Show the user the new or changed section.
