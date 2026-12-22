# checks/ -- static checks on the repository

```bash
python checks/run.py            # run them; exit 0 = all pass
python checks/run.py --selftest # prove each one can FAIL, then that it passes
```

Standard library only. No pip install, no node. Python is already a project
dependency (`backend/pyproject.toml`), so this adds no toolchain.

## What this is

Checks on the repository that the type checker and the unit tests cannot
express: properties of the CSS or the router **as a whole** rather than of one
module, and of files that live in the checkout but not in the backend image the
test suite runs from (the comms profile, the frontend's nginx config). The list
is `CHECKS` in `run.py`; the table below adds what the list cannot carry -- why
each one exists.

Every one of them exists because the product actually had the defect it looks
for. None of them is a style preference.

| check | what it asserts | the defect it was written for |
|---|---|---|
| `breakpoints.py` | the declared `--bp-*` set and the widths actually in use are the SAME set — every width in a `@media` query is declared, AND every declared token is used by something | seven different breakpoints lived in 31 media queries across 22 files and only two were named anywhere. The converse direction was added later, after `--bp-tier-lg` sat declared-and-unused while the one rule keyed to its value carried a bare literal |
| `shell_layout.py` | the frame has one source (AppShell on the system's K25 shell, one menu component, one 880 tier block); the storefront stays without a menu; the roles come from the route; staff keeps its wider measure | four shells carried the same `@media (min-width: 820px)` block byte for byte — a tier change had to be made in four places |
| `tokens.py` | every `var(--x)` that paints resolves to a declared token | an undeclared custom property does not error and does not warn; the declaration is silently dropped |
| `routes.py` | every route is named, every name is unique, and the table parses as the tree it is | a duplicate route name does not throw — Vue Router keeps the last one and every `push({ name })` for the shadowed route goes somewhere else |
| `preauth.py` | every route with no width breakpoint anywhere in its closure carries a declared, non-empty reason for being fixed-width, and the set of such routes is re-derived from the router on every run | twelve pre-auth screens looked like twelve missing breakpoints and were not one — they cap with a design token and centre, and a `max-width` on a centred card is width behaviour. The defect was the SILENCE: nothing said the narrowness was deliberate, so the next reader would have “fixed” it |
| `reftruth.py` | every ref or computed tested for truth carries `.value` -- a declaration of the form `const NAME = <factory>(...)` for a factory that returns a ref, or a name destructured from `storeToRefs(...)`, is never used as a truth value without it | a ref is an object, so testing one for truth always says yes: two `if (!canDoKycApprove)` guards in StaffUsersView.vue were dead, and every staff member without `kyc_approve` fired a request that answered 403. `vue-tsc` accepts it and a unit test cannot reach the branch |
| `comms_profile.py` | no type the comms profile (`comms-profile/types.yaml`) routes to email carries a `category` -- stated on the property, so a new email type is held to it without editing the check | a category is the mute gate in comms: one written on a type that carries a login code, a password reset or a signed document would let a person switch off the mail they need to get into their own account. The test suite runs from an image built out of `./backend`, where the profile does not exist |
| `nginx_headers.py` | every `add_header` in `frontend/nginx.conf` sits at `server` level and none in a nested block; the three security headers are declared there non-empty and `always`; Cache-Control comes from a `map` whose default is `no-cache` and which is `immutable` only for `/assets/` | nginx inherits `add_header` into a `location` only if it declares none of its own. One `Cache-Control` line per location dropped `nosniff`, the CSP and `Referrer-Policy` from `/assets/`, `/icons/`, `/manifest.json` and `/health` without a warning -- measured with curl in H22 (P-110) |
| `ds_copies.py` | every copy of the design system under `frontend/` (the four stylesheets in `src/styles/ds/`, the icon sprite, the fonts) equals its line in `frontend/src/styles/ds/SOURCE.sha256`; no font is unlisted or missing, and the manifest is neither missing nor empty. The design system's own export writes the manifest, never a hand | a copy edited in the cabinet is a second source of truth that nothing notices. The system is not in this repository, so a change to it that was never exported is not seen here |
| `deploy_addresses.py` | no deployment address in the product's code (`backend`, `frontend`, `scripts`, `comms-profile`, compose, CI): `aivis.one` in lowercase anywhere, the domain in any case after `//`, `@` or a label, the bot's handle and links, the production box's address. Legal texts and `*.md` are not scanned, the brand's `aria-label` is allowed in two named files -- each with its reason, printed on every run. `--built PATH --expect ORIGIN` scans a built bundle or a rendered nginx config for the address forms (CI, after building for `example.com`) | the product stood up only on `aivis.one`: an API fallback, `.env.production`, the CSP and a privacy link carried the production addresses, so a box on another domain served a white page of CSP errors (H35 P-127). The brand in capitals is a name and passes by the rule, not by a list. It cannot catch a hard-coded address of some other domain |

## Why `--selftest` matters as much as the checks

A check that cannot fail passes forever and proves nothing.

`--selftest` plants the exact defect each check is meant to catch — in a
throwaway copy of what the check reads, never in the real tree -- asserts the
check rejects it, restores, and asserts it accepts again. Every plant prints its
own line: **`python checks/run.py --selftest` is the count**, and this file does
not repeat it. It did until H22, twice, and both times the figure went stale in
commits that added a check or a plant without anyone thinking of them as
touching this paragraph.

**If you change a check, run the selftest before you trust a green run.** Two
of these checks were wrong on their first version and their own selftest is
what caught it.

**`breakpoints.py` gained its second direction on 2026-08-25, and the hole it
closed is worth stating.** Asserting that every width IN USE is declared says
nothing about a token declared and used by NOTHING — `--bp-tier-lg` sat exactly
there, a tier that existed only in this stylesheet's opinion of itself, while
the single rule keyed to its value carried a bare literal. Three plants guard
the new direction: an orphan token is caught; **the same token named only inside
a comment is still caught**, because prose is not use and if the masker stopped
working this half could never fail; and a token a script reads by name SURVIVES,
because the check must not punish a legitimate use. The control that proves it:
neuter the branch and the new selftest goes red while the old one stays green.

**`routes.py` was the exception until 2026-08-25, and it is worth naming rather
than quietly repairing.** Its selftest parsed the live route table and exercised
the tree-walker on a synthetic string — both of which pass on a tree that is
fine — and never called `run()` at all, so neither of its two failure branches
had ever been shown to fire. Both are now planted and both fire. **The check had
been correct the whole time; its selftest simply did not say so, and those are
two different statements.** The control that proves the repair is not the
obvious one: `run()` is unchanged, so the new selftest passes against the old
file either way. What bites is neutering each branch of `run()` in a throwaway
copy — the new selftest goes red on both, the old one stays green on both.

## Two things in here that are easy to get wrong

**Comments are masked, never stripped.** Deleting a comment shifts every line
below it, so any `file:line` a check reports would be off. `mask_comments`
overwrites a comment with spaces and keeps its newlines, so offsets stay exact.

**A `.vue` file is three languages.** `<template>` is HTML, `<script>` is
TypeScript, `<style>` is CSS, and each needs a different comment rule — one
masker over a whole SFC lets a `/*` inside a `//` comment swallow the template.
Which surfaces a check reads is a property of the QUESTION, not of the file
type: a rule census reads `<style>` only, while a check on what actually paints
must also read inline `style=` attributes.

## Wired into `npm run gate`, 2026-08-25

The shake-out period is over and it was not ceremonial: three defects were found
INSIDE these checks during it, each by a selftest or by a second reader. Two
lines in `frontend/package.json`:

```json
"checks": "python ../checks/run.py",
"gate":   "npm run checks && npm run type-check && npm run test && npm run audit && npm run build"
```

**The checks run FIRST, not last.** They are stdlib-only and take under a second;
the build is the expensive step, and failing fast is the whole reason to have
them in the chain at all.

### The two premises under that recipe, both measured rather than assumed

**The relative path.** `../checks/run.py` only works if the script's working
directory is the package directory. It is, in BOTH invocations this repository
actually uses — measured with a probe script that printed `process.cwd()`:

| invocation | script cwd |
|---|---|
| `npm --prefix frontend run gate` from the repo root | `…/aivis/frontend` |
| `npm run gate` from inside `frontend/` | `…/aivis/frontend` |

They agree, so the relative path stands. Had they differed, the fix would have
been to make the path independent of cwd rather than to pick a winner.

**The interpreter.** The script says `python`, and that is a real dependency on a
name nobody voted for, so here is exactly what was measured on the machine this
was wired on (Windows 11, via npm's own shell, not via a POSIX shell):

| name | resolves to |
|---|---|
| `python` | Python 3.13.13 |
| `python3` | Python 3.14.5, the WindowsApps shim |

Both run, and they are **not the same interpreter**. `python` was kept because it
resolves to a real installation rather than a Store shim and because every run in
this project's record was made with it. **The known limit, stated rather than
hidden: on a POSIX box where only `python3` exists, this line needs to say
`python3`.** Nothing here needs pip — standard library only — and Python is
already a project dependency via `backend/pyproject.toml`.

### What the wiring control proved

A gate that NAMES the checks but would go green if they failed is worse than no
wiring, because everyone believes it. So the wiring has its own control: plant an
undeclared `777px` breakpoint in the real tree, **assert the break is LIVE**
(`checks/run.py` alone fails and names 777) before believing anything about the
gate, then read the gate's exit code **without a pipe** — a pipe gives you the
last command's code, which has produced a false zero here twice.

```
checks pass on the untouched tree                 exit 0
THE BREAK IS LIVE: checks fail and name 777       exit 1
gate NON-ZERO from the repo root (--prefix)       exit 1
the gate's output names the planted width         777 present
gate NON-ZERO from inside frontend/               exit 1
checks pass again after restore                   exit 0
gate ZERO again after restore                     exit 0
the victim file is byte-identical                 sha256 match
```

The plant is restored in a `finally`, so a crash mid-run cannot leave the tree
broken, and the file's sha256 is compared before and after.

## Adding a check

Give the module a `run(root) -> (ok, lines)` and a `selftest(root) -> lines`,
add it to `CHECKS` in `run.py`, and make the selftest plant a real defect. A
check whose selftest only asserts that the current tree passes is not tested —
it is just running.
