#!/usr/bin/env python3
"""Run every static check in this folder.

    python checks/run.py              # the checks; exit 0 = all pass, 1 = a failure
    python checks/run.py --selftest   # prove each check can FAIL, then that it passes

WHAT THIS IS. Static checks on the repository that the type checker and the
unit tests cannot express: things that are true of the CSS and the router as a
whole rather than of one module, and -- since H23 and H22 -- of the comms
profile and the frontend's nginx config, which live in the checkout but not in
the backend image the test suite runs from. Each one exists because the product
had, or must never have, the defect it looks for.

WHY --selftest MATTERS AS MUCH AS THE CHECKS. A check that cannot fail passes
forever and proves nothing. `--selftest` plants the defect each check is meant
to catch -- in a throwaway copy, never in the real tree -- and asserts the check
rejects it, then restores and asserts it accepts again. If you change a check,
run the selftest before trusting a green run.

WHERE IT RUNS: first in `npm run gate` (frontend/package.json) and as the CI
step "Static checks" (.github/workflows/ci.yml). Nothing here needs pip --
standard library only.
"""
from __future__ import annotations

import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)

import breakpoints  # noqa: E402
import comms_profile  # noqa: E402
import deploy_addresses  # noqa: E402
import ds_copies  # noqa: E402
import nginx_headers  # noqa: E402
import preauth  # noqa: E402
import reftruth  # noqa: E402
import routes  # noqa: E402
import shell_layout  # noqa: E402
import tokens  # noqa: E402

CHECKS = [
    ("breakpoints", "every width breakpoint used is a declared one", breakpoints),
    ("shell layout", "the shell chrome has one source and the storefront is outside it",
     shell_layout),
    ("tokens", "every var(--x) that paints resolves to a declared token", tokens),
    ("routes", "the router table is well formed and every name is unique", routes),
    ("pre-auth width", "every screen without a breakpoint says why it is fixed-width", preauth),
    ("ref truthiness", "every ref or computed tested for truth carries .value", reftruth),
    ("comms profile", "no type routed to email can be muted by a category", comms_profile),
    ("nginx headers", "every frontend nginx response keeps the security headers",
     nginx_headers),
    ("deploy addresses", "no deployment address in the product's code", deploy_addresses),
    ("ds copies", "the design system's copies under frontend/ equal their manifest", ds_copies),
]


def main(argv: list[str]) -> int:
    selftest = "--selftest" in argv
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")

    print("repository checks -- repository root: %s" % ROOT)
    print()
    failed = []
    for name, blurb, module in CHECKS:
        print("=== %s -- %s" % (name, blurb))
        try:
            if selftest:
                for line in module.selftest(ROOT):
                    print(line)
                print("  SELFTEST OK")
            else:
                ok, lines = module.run(ROOT)
                for line in lines:
                    print("  " + line)
                print("  %s" % ("PASS" if ok else "FAIL"))
                if not ok:
                    failed.append(name)
        except Exception as exc:  # a check that cannot run is a failure, never a skip
            print("  ERROR: %s: %s" % (type(exc).__name__, exc))
            failed.append(name)
        print()

    if failed:
        print("FAILED: %s" % ", ".join(failed))
        return 1
    print("ALL %d CHECKS %s" % (len(CHECKS), "SELFTESTED" if selftest else "PASS"))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
