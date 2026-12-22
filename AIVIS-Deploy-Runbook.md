# AIVIS.ONE — Manual Deploy & Operations Runbook

> **This repo is PUBLIC.** This document contains no secrets and never will — every credential it
> references is a POINTER to the operator's credentials file, kept outside this repo,
> outside git entirely, on the operator's own machine. If you don't have access to that file, get it
> from whoever manages the server before you start.
>
> This runbook exists so that running `scripts/install_aivis.sh` — and everything after it — is a
> job any operator can do alone, without having sat in on the sessions that built the script. It
> covers two different situations, not one — a brand-new machine and a re-install of a box that
> already has this stack on it — and says explicitly, at every point they diverge, which one you're
> doing. §1 asks you to decide which before you start.
>
> **This document has two parts, not one.** Part One (§1-§8) is the install itself —
> follow it top to bottom and stop; nothing after it is required reading to get the product running.
> Part Two (§9-§12) covers the commands the install leaves permanently on the box — `aivis update`,
> `aivis backup`, and the rest — for whenever you come back to operate a live box later. The person
> who installs this box and the person who operates it afterward are the same person, by hand,
> forever — which is why both live in one file instead of two.

---

**PART ONE — INSTALL**

## 1. Before you start — decide which install this is, then gather what you need

**This runbook covers two permanent situations, not one:**
- **Clean-box install** — nothing at `/opt/aivis` yet on this machine. This is what a brand-new
  production box gets: production eventually migrates to a new machine, and this is the path that
  runs there.
- **Re-install** — `/opt/aivis/repo` already exists on this box. This is what today's box gets, every
  time, from now on. **A re-install with `y` is meant to leave the same server a fresh OS would**: it
  removes the previous containers, their data and the cloned code, and the install itself removes
  what older versions put on the host and no longer use (the storage console's site, its password
  file and certificate, the MinIO client and its saved credentials). The teardown
  itself does **not** touch the product's own certificates, the deploy user, `/opt/aivis` itself, or
  the deploy key
  — several prompts and checks below behave differently as a result, and are marked **RE-INSTALL:**
  where that matters. **Two things are a separate case, and surviving the teardown is not the same as
  surviving the run: the nginx site files. The teardown leaves them alone; the install phase that
  follows in the same run replaces them, unconditionally.** All three nginx site files (`api`, the apex
  `aivis.one`, `files`) are rewritten and re-linked from scratch, clean-box or re-install alike (see §5). **By the
  time the script finishes, they are not what they were before you started.**
  **A re-install also doesn't touch the host-level
  packages the script installs** — Docker, Nginx, Certbot. Each of those is only ever
  installed once; every later run, including this one, finds them already present and leaves the
  version exactly as it was. A re-install is not a way to upgrade any of them.

Know which one this is before you continue — you cannot tell from the script's banner, only from
whether `/opt/aivis/repo` exists on the box you're on: `ls -ld /opt/aivis/repo` — present means
RE-INSTALL, absent means clean-box.

What to have ready either way:

- **The Telegram bot token** (the operator's credentials file, §2, the target `@aivisonebot` row) —
  you'll type this in during the install, once.
- **Two browser tabs open on GitHub → Settings → Deploy keys**, logged in as someone with admin
  rights: one on `aivis-one/aivis`, one on `aivis-one/comms`. **There are two repositories on this
  box now**, each with its own key — GitHub refuses the same public key as a deploy key on two
  repos, so one key cannot cover both. On a clean-box install you'll paste a key into each tab
  mid-install and the script will wait for you; on a re-install you will most likely not touch
  either tab (§4 item 2).
- **The comms stack** is cloned and brought up by this same installer — there is no second script
  to run and no manual step afterwards. You do not need credentials for it: it mints its own.
- **The Mailgun API key** (`CREDENTIALS.md` §3) -- **required**. The install asks for it and does
  not continue without it: the password reset, the registration code and the document letters go
  out by email, and comms refuses to start at all when a type routed to email has no keys. There is
  no later step that could add it -- `.env` is not edited by hand on this box.
- Root SSH access to the target box (the operator's credentials file, §1).
- **The DNS records, in place BEFORE the install reaches certbot:** `aivis.one`, `api.aivis.one` and
  `files.aivis.one`, each an A record to this box. **There is no `app.aivis.one`** — the cabinet
  lives at `https://aivis.one/app/`, and the old host has no record, no nginx site and no
  certificate. `mail.aivis.one` is Mailgun's and points at no web server. **If Cloudflare is in front
  of `aivis.one` as a proxy** (SSL mode "full"), create the apex record as *DNS only* (grey cloud)
  for the install and switch it to *Proxied* afterwards: certbot proves the domain over plain HTTP,
  and a proxy that redirects to HTTPS before the origin has a certificate turns that into a failure.
  Then run the renewal rehearsal at the end of §5.

## 2. Run inside `tmux` — do not run this over a bare SSH session

```
tmux new -s install
```

The install takes several minutes and includes long-running steps (package installs, a Docker
build, database migrations). **If your SSH connection drops partway through, a bare session dies
with it and leaves the box half-built** — some system packages installed, no application running,
no clean way to tell how far it got. `tmux` keeps the install running on the server itself; if you
get disconnected, reconnect and `tmux attach -t install` to pick up exactly where you left off.

## 3. Download the script and verify it — never pipe `curl` straight into `bash`

The script's own header comment suggests `curl -fsSL <url> | bash`. **Don't do that here.** If the
download is interrupted partway — a network blip, a dropped connection — `bash` receives a
truncated script and starts executing it anyway; by the time it hits a syntax error and stops, it
may already have run `apt-get install`, written files, or worse, and it reports nothing that looks
like a download failure.

Instead:

```
curl -fsSL https://raw.githubusercontent.com/aivis-one/aivis/main/scripts/install_aivis.sh -o install_aivis.sh
sha256sum install_aivis.sh
```

Compare that hash against the same file computed independently. If you have your own clone of the
repo, first confirm it's actually at the commit GitHub is serving: the download above comes from
`raw.githubusercontent.com/.../main/...`, i.e. `origin/main`, and your local `main` can be ahead or
behind that without you knowing it.

```
git fetch origin
git rev-parse main origin/main
```

If the two commits differ, don't compare against local `main` — either read the blob straight off
`origin/main` (`git show origin/main:scripts/install_aivis.sh | sha256sum`), or `git pull` first and
re-check. If you have no local clone at all, compare instead against the file's byte count and hash
on GitHub's own web UI for the commit you expect to be running. Only once they match:

```
bash install_aivis.sh
```

**A mismatch here is not automatically a tampered download, and there are two distinct innocent
causes, not one.** If you compare against a hash taken by running `sha256sum` on a file checked out
of *your own clone*, and that clone was made with `core.autocrlf=true` (a common default on
Windows), git rewrites the file's line endings the moment it's checked out — the bytes on disk are
no longer the bytes in the git blob, and that `sha256sum` will never match, regardless of whether
the download is genuine. Reading the blob directly (`git show <commit>:scripts/install_aivis.sh |
sha256sum`, the commit you actually confirmed above) is immune to this; don't run `sha256sum` on a
file your clone checked out. **The second cause is the commit check you just did, and skipping it
fails in both directions:** if your local clone is AHEAD of `origin/main` and the extra commit
touched the script, you'll get a mismatch that reads exactly like tampering when nothing is wrong;
if your local clone is BEHIND, the comparison can "match" a stale script and report nothing wrong at
all — a check that cannot fail is not a check. **Always compute the comparison hash fresh, in this
same session, against the commit you just confirmed** — a value copied from an earlier chat, note, or
transcript is a hash of whatever commit was current back then, not of what you're installing now,
and a stale value will read as a tampered download even when nothing is wrong.

## 4. Every prompt, in the order you will actually meet them

**The number of pauses is no longer fixed, and that is deliberate.** On a clean box you will meet
ten: the wipe prompt does not fire, but **two** deploy-key prompts do, one per repository. On a
re-install of a box whose keys GitHub already holds you may meet as few as eight — the key prompts
test the connection FIRST and stay silent when it works, so neither of them appears. Do not count
prompts to decide whether the run is going correctly; read them.

Each one is listed here in execution order, with the exact answer.

1. **`Remove existing installation and start fresh? (y/n)`** — only appears on a **RE-INSTALL**
   (§1); skip straight to item 2 on a clean-box install.
   **`y` here is destructive far beyond the code.** It removes every container and every data volume
   the previous installation of this product created -- the Postgres database, Redis, every object
   in the storage, and anything an older version left behind (such as the old MinIO data) -- found
   by the product's own label, whatever version made them. comms and payments are not touched. If
   any of it cannot be removed, the script names what is left and stops **before** deleting anything
   else; running the installation again starts from the same place. It then deletes
   `/opt/aivis/repo` entirely, which takes
   `backend/.env` with it: **every credential in that file that you have not already copied into
   the operator's credentials file is gone for good the instant you answer `y`.** Treat this prompt as
   if it read "delete the database, forever?" — on a box carrying real data, that is exactly what it
   does; today's box is empty enough that the cost is low, but the prompt does not know which box
   it's running on. **Anything other than `y` aborts the script immediately** — there is no "keep
   what's there and continue" option, so don't answer this one absent-mindedly.
2. **`Press ENTER after adding the deploy key to GitHub...`** — **this prompt can now fire twice,
   once per repository**, and the block above it names which one (`GitHub Deploy Key -- aivis repo`
   / `-- comms repo`). They are separate keys with separate GitHub pages; adding one does not cover
   the other.
   - **It only fires when the connection actually fails.** The script generates the key if absent,
     writes its SSH host alias, and then TESTS the connection. A key GitHub already knows passes the
     test and the prompt never appears — which is why a re-install of this box is usually silent
     here. **A prompt appearing is information: it means that key does not currently authenticate.**
   - **The privilege differs per repository, and the script prints which one it wants.** For
     `aivis` it says to tick **Allow write access** — the install itself and every later
     `update` commit and push a regenerated types file when the API has drifted from it. For `comms` it says **read-only is enough, do NOT tick write** —
     nothing on this box ever pushes there. Follow what it prints; the two instructions are not
     interchangeable.
   - **Only press ENTER once the key is visibly saved on GitHub's page**, not right after pasting
     it. The script re-tests immediately, and **this time the test is a gate**: if it still fails,
     the install stops here with the URL to add the key to. That is a change from earlier versions
     of this runbook, which said the SSH check only warns and lets the run continue — it no longer
     does, and an install that used to limp past a missing key now refuses to.
   - **RE-INSTALL:** keys live in `/root/.ssh/` and the wipe does not touch that directory, so they
     survive. If a prompt does appear on a re-install, the honest reading is not "press ENTER, it's
     already there" — it is "this key stopped working"; look at the GitHub page before answering.

3. **Telegram Bot Token** — type the value from the operator's credentials file, §2 (the `@aivisonebot` row).
   **The script now verifies the token by using it**: it calls Telegram's `getMe`, and a typo, a
   revoked token or a placeholder is rejected on the spot with Telegram's own answer printed, and
   the prompt asks again. **The token is required: ENTER asks again too** -- the backend refuses to
   start without a real token, and nothing after the install can set it. The prompt ends only on the
   `✓ Telegram bot: @name` line (or on Ctrl-C, which stops the install before `.env` is written).
   **You are not asked for the bot's URL, and you must not look for that prompt.** It is derived
   from the username Telegram answers with for the token you just typed, which is the only way the
   two can never name different bots. comms builds every deep-link button from that URL.
4. **Mailgun API Key (required)** — type the value from `CREDENTIALS.md` §3. ENTER asks again: without
   the key comms does not start, and the product sends no password reset, no registration code and
   no document letter. **The script verifies the key by using it** -- one test-mode message for
   `mail.aivis.one` (accepted by Mailgun, never delivered; it shows in the Mailgun log as test mode),
   asked of the US region first, then the EU one. Where it is accepted is the region the install
   records; you are not asked for a region. Refused in both regions, the prompt says so with both HTTP
   codes and asks again; no answer from either, it says Mailgun is unreachable and asks again.
7. **Storage root access key** — **press ENTER.** ⚠
8. **Storage root secret key** — **press ENTER.** ⚠

   **Prompts 7–8 together: press ENTER twice, type nothing.** The script already generated two
   independent random values before asking. They are the root key of the storage (RustFS) and are
   used only by the storage server and its one-shot init container -- there is no storage console on
   this box and nothing to log in to with them.
10. **`Add this DKIM DNS record... Press ENTER to continue.`** — the script prints a DNS TXT record
    it will not show you again this run. Copy it down even if you're not adding it right now (mail/DKIM
    is out of scope for this product as currently run — see §7) — you'll need it whenever that work
    does happen.
    **On a RE-INSTALL, this is very likely the SAME record as last time, not a new one:** the DKIM key
    pair is only generated if it doesn't already exist on the box — the same guarded pattern as the
    deploy key at item 2 — and nothing in the wipe branch touches it. If you already added a DKIM TXT
    record from an earlier install, you don't need to add this one again; copying it down still costs
    nothing and confirms the two match.
    Press ENTER once you've copied it.

## 5. Post-install verification

```
docker ps
```
Expect **ten** containers, not five — this box runs two stacks.

- Five `aivis-*` (`aivis-app`, `aivis-frontend`, `aivis-postgres`, `aivis-redis`, `aivis-storage`),
  all `Up ... (healthy)`. `aivis-storage-init` is a one-shot: it exits 0 after creating the buckets
  and the backend's key, and does not appear here. That is correct, not a failure.
- Five `comms-*` (`comms-app`, `comms-worker`, `comms-consumer`, `comms-postgres`, `comms-redis`).
  The comms API is **internal by design**: no published port, no nginx route, no public URL. It is
  reachable only from `aivis-app` over the shared docker network, which is why nothing in §6's
  browser check touches it.

**The two stacks are joined by exactly two things**, and both are worth being able to name:

```
docker network inspect aivis-shared --format '{{range .Containers}}{{.Name}} {{end}}'
```
Expect `aivis-app` and the five `comms-*`. Only the aivis BACKEND is on that network — the
frontend, database, Redis and the storage have no business talking to comms. That is the first join.

The second is the profile: comms reads its notification dictionary straight out of this checkout,
at `/opt/aivis/repo/comms-profile/`, by bind-mount. There is no second copy on the comms side.
Editing that directory is a commit in this repo followed by a roll-out — never a hand edit on the
box.

```
grep -c '^COMMS_' /opt/aivis/repo/backend/.env
```
Expect `3` (`COMMS_SERVICE_TOKEN`, `COMMS_API_URL`, `COMMS_REDIS_URL`). The installer verifies this
itself and refuses to finish without it, so a completed install cannot have got this wrong — the
command is here so you can recognise the three names later, not because the install might have
skipped them.

```
sudo certbot certificates
```
Expect two certificate lineages: one covering `api.aivis.one` + `aivis.one` together (named `api.aivis.one`), one for
`files.aivis.one`. Both should show as issued by Let's Encrypt's production CA with
roughly 90 days of validity — **if either says "STAGING" anywhere in its issuer, `AIVIS_CERTBOT_STAGING`
was set when it shouldn't have been for a real cutover** (see §8's final note on that flag).

**Renewal-failure notices from Let's Encrypt go to `admin@aivis.one`** — fixed in the script, not
something you configure here. Confirm that mailbox is actually read before you rely on this cutting
over cleanly again in 90 days: nothing else in this install surfaces a silent renewal failure.

**On a RE-INSTALL, two valid lineages here is not proof this run did anything.** The teardown in §4
item 1 never removes certificates, so if they were already valid from an earlier install, this
command reports them as fine whether or not this run's certificate steps changed anything at all —
and both of those steps end in `|| warn`, so a failure in them is silent. **A check that cannot fail
here is not a check; treat this command as informational, not as proof.** The two `curl` lines below
are what actually gate the install.

```
curl -s https://api.aivis.one/health
curl -s -o /dev/null -w '%{http_code}\n' https://aivis.one/
curl -s -o /dev/null -w '%{http_code}\n' https://aivis.one/app/
curl -sI https://aivis.one/login | head -3
```
The first should return JSON with `"status":"ok"` (and `"db":"ok"`, `"redis":"ok"`). The third
should print `200` — the cabinet's HTML at `/app/`. The second, `/`, is the company site, which is
published from Cloudflare and not from this server: it prints `200` where Cloudflare serves the site,
and `403` from a server with nothing in `/var/www/aivis-site`. The last shows a
`302` with `location: https://aivis.one/app/login`. A request to `https://app.aivis.one` must not answer at all.

**If either HTTPS `curl` above hangs, refuses the connection, or fails TLS — while `sudo certbot
certificates` just showed a valid, non-staging lineage covering that domain — this is the specific
failure to expect on a RE-INSTALL, and it is reasoned, not something anyone has observed yet on a
real run.** The script rewrites the nginx site files from scratch on every install, and those files
are plain HTTP until `certbot --nginx --redirect` adds the TLS block back in; against a certificate
that's already valid for the same names, certbot can decide there's nothing to reissue and skip
adding that block, and because that certbot call ends in `|| warn`, nothing in the script's own
output would flag it. The result is a site serving plain HTTP again even though the certificate
itself is fine, and `sudo certbot certificates` above cannot see the difference. **Repair:**
```
certbot --nginx --cert-name api.aivis.one -d api.aivis.one -d aivis.one
```
Run the same shape against `files.aivis.one` on its own if that site shows the identical
symptom — it's a separate certificate lineage, issued by a separate `certbot` call in the script,
and carries the same risk for the same reason.

**Also verify — do not assume — that `https://files.aivis.one` answers.** It is the public storage
site: every download link, KYC document and roadmap cover the product hands a browser points at it.
```
curl -s -o /dev/null -w "%{http_code}\n" https://files.aivis.one/health
curl -sI http://127.0.0.1:9000/health
```
**No `-k` on the first line, deliberately** — a re-install can silently leave a site on plain HTTP
even while its certificate stays valid (above), and skipping TLS verification would hide exactly that.
Expect `200` from both: the first proves the site, its certificate and the proxy; the second, run on
the box, proves the storage itself answers on the loopback port the site proxies to. A `502` from the
first with `200` from the second means the site is wrong; failure of both means the storage is down
(`aivis logs storage`).

**Record the two storage root values this run just generated — nothing in the install does it for
you.** §4 items 7-8 had you press ENTER twice; the resulting random values live in
`/opt/aivis/repo/backend/.env` as `RUSTFS_ACCESS_KEY` and `RUSTFS_SECRET_KEY`.

**Treat both as gone for good the moment you next answer `y` at §4 item 1.** That prompt deletes this
exact `.env` file and tears down the running containers in the same run. Record them now, on the
assumption that this is the only chance you get.

Read them off the box:
```
grep -E '^(RUSTFS_ACCESS_KEY|RUSTFS_SECRET_KEY)=' /opt/aivis/repo/backend/.env
```
**That command prints the values to your screen — do not run it during a screenshare or a recorded
session.** Copy the two into `AIVIS-Server/CREDENTIALS.md` yourself, by hand, right now. No agent
should ever be asked to do that copying.

**These three are not the only secrets `.env` holds — the rest get no prompt at all, and that's
expected.** The database password, the Redis password, the session-signing key, two webhook secrets,
and the backend's own storage key pair (separate from the root key above) are all
generated the same way at install time: silently, never shown on screen, never asked about. **None of
it needs recording, by you.** Every one of them regenerates from scratch on the next install, and the
systems they authenticate — the database, Redis, and the object store — are destroyed by that same `y`
at §4 item 1. This step asks nothing of you: no value here requires action on your part, and there is
nowhere you need to copy anything to.

**That is a statement about what you need to do, not about what the box does on its own.** The daily
backup (§11) already keeps its own, separate, unencrypted trail of these same values regardless of
anything you do here — that trail exists whether or not you act on this paragraph, and this paragraph
still asks nothing of you. If the backup's retention matters to you, §11 is where it's covered.

**That holds only as long as it stays true that nothing outside this box has a copy of any of them —
which is the case today.** If a crypto payment provider or any other external service is ever
configured with `CRYPTO_WEBHOOK_SECRET` (or any of the other six), a re-install silently invalidates it
without telling anyone; that is the one circumstance under which this paragraph stops holding.

**If Cloudflare proxies `aivis.one`, rehearse the renewal once the apex is Proxied again.** The 3 AM
cron renews over plain HTTP, and a proxy that redirects HTTP to HTTPS can make that fail months
later, silently. Run on the box:
```
sudo certbot renew --dry-run
```
Expect `Congratulations, all simulated renewals succeeded`. A failure naming `aivis.one` means the
proxy is in the way of the challenge: tell whoever manages the Cloudflare zone before the
certificate's 90 days run out.

## 6. The browser acceptance check — this is the one that actually matters

Command-line checks above prove the box is up. They do **not** prove the browser can actually talk
to it — the frontend's Content-Security-Policy is baked in at build time to allow connections to
exactly one API host, and a mismatch there is invisible to every check above; the browser just
silently blocks the request.

Open `https://aivis.one/app/` in a real browser, **in a clean profile with no extensions active**
(incognito/private with extensions disabled works) — an extension can trip the page's Content-
Security-Policy on its own and log a console error indistinguishable from a real one, in the same
panel, against the same page. With DevTools open (Console + Network tabs), filter Network to
`api.aivis.one`. Do anything that triggers an API call (loading the page is usually enough, or
attempting to log in).

**What you're looking for:**
- The CORS preflight request (`OPTIONS`) to `api.aivis.one` returns **200**.
- The real request that follows returns **401**.
- **Zero CSP errors in the Console.**

**401 is the success signal here — read that twice if it doesn't feel right.** A 401 means the
request physically reached the backend, went through CORS, went through the CSP, and got a real
application-level response back; you're simply not logged in yet, which is exactly what a fresh
install with no session should show. Anyone who hasn't been told this will see "401 Unauthorized"
in red in their Network tab and assume something is broken. It isn't — it's the proof that nothing
upstream of the backend is broken. The failure mode this check exists to catch is a *CSP error and
no request at all*, not a 401.

## 7. Expected warnings — do not treat these as install failures

- **A wall of OS/RAM/disk/DNS warnings before you see any prompt at all.** The very first thing the
  script does, before item 1 of §4, is a set of automated checks — OS version, RAM, disk space, and DNS
  resolution for the four domains — and every one of them only ever warns, never aborts the script.
  Several `[WARN]` lines scrolling by before you've typed anything is normal, not a sign the install has
  already failed. **The DNS ones are worth reading anyway** — a warning that a domain doesn't resolve to
  this box yet is telling you, right at the start, about the exact certificate failure you'd otherwise
  only meet later at §5/§8; fixing the DNS record before the script reaches certbot avoids the retry.
- **Ubuntu's default nginx site disappears.** The script removes
  `/etc/nginx/sites-enabled/default` unconditionally while writing its own site files. Harmless on a
  box dedicated to this product (the only case this runbook covers) — worth knowing only if this nginx
  instance is ever asked to serve anything else, since that config is gone without asking.
- **`docker compose build` starts by pruning the entire host's Docker build cache**, not just this
  project's. Same as above — harmless on a dedicated box, worth knowing if this box is ever asked to
  build anything else with Docker.
- **A live mail relay starts on this box regardless of whether product mail is ever configured.**
  Postfix and OpenDKIM are installed and started unconditionally by this section — this isn't optional,
  and nothing in this runbook turns it off, whether or not this product's mail features are ever
  turned on.
- **Anything mail-related** — Postfix, OpenDKIM, a Mailgun-shaped complaint in `.env`. Mail is
  deliberately out of scope for this product as currently run. The install no longer aborts on a
  mail-service restart failure (it warns and continues) — but even a clean mail warning is not a
  real problem right now. Don't chase it as if it were.
- **The install seeds no demo data at all, and no longer prints "Storefront seeded" or "Test
  accounts seeded"** (T-72). Both steps and the scripts behind them are gone. After an install the
  database holds bootstrap only: the Platform user, the legal documents and the platform default
  templates. An empty storefront and no test logins are the expected result, not a failure.
- **The projects and the test accounts are a separate, deliberate command.** `aivis seed` lays the
  projects SANKORD and NUTREEX (texts in English and Russian, four portfolios and three instalment
  plans each, roadmaps) and the platform's test accounts with their starting picture (a support
  operator, an agent, investors with deposits, purchases, an instalment and a gift) from
  `backend/scripts/seed_profiles/default.json`; it acts as the box's own admin and creates none. It
  refuses outright on `APP_ENV=production` (which this install sets) unless `AIVIS_SEED_DEMO=1` is
  exported — export it only on a box that is meant to carry the test accounts.
- **No `needrestart` dialogs should appear at all.** If one does anyway, `NEEDRESTART_MODE=a` didn't
  take effect — check `env | grep NEEDRESTART` before doing anything else; something about how the
  script was invoked (e.g. running individual sections by hand instead of the whole file) likely
  skipped the top of the script where it's set.

## 8. If it stops here, this is why

The script aborts on its own (not by design) at a handful of points. In order of how bad the
half-finished state is if you land there:

- **Docker build/start fails** (`docker compose build app` / `up`, or later `build frontend`) —
  almost always means the ports (8000/3000/9000) are already in use. Check `ss -ltnp`; something from a previous attempt
  probably never got torn down.
- **`nginx -t` fails** at either of its two checkpoints (right after the API/frontend sites are
  written, or right after the storage site is written) — this **usually** means something *outside*
  this install's own files is broken (nginx was already in a bad state before you started), but the
  site file the script just wrote could itself be malformed too. Read the error `nginx -t` prints —
  it names the offending file either way, so start there rather than assuming which case you're in.
- **`git clone` fails** — the deploy key from prompt 2 above wasn't actually saved on GitHub, or was
  saved without write access, before you pressed ENTER. **On a RE-INSTALL there's a second possible
  cause with the identical symptom:** the script reuses whatever deploy key already exists on the
  box rather than generating a new one (§4 item 2), so if an *earlier* install ever added that same
  key to GitHub as read-only, this step fails for a permissions reason that has nothing to do with
  today's run. Either way, go back to the GitHub tab, confirm the key is really there with
  Read/write access, then re-run.
- **The app health check times out (`App did not respond within 120s`), but the script does not stop
  there.** It's a warning, not an abort — the very next steps (storage-init, database migrations,
  seeding) all assume the app and its dependencies are actually up. If the app genuinely isn't healthy,
  one of those steps — most likely the migration step right after — fails immediately, with nothing
  protecting it. A health-check warning followed by a hard failure a few lines later is one connected
  problem, not two: check `docker compose logs app` for why the app never became healthy.
- **A seeding step fails** partway through — generic application-level issue at that point, not
  specific to this being a fresh install. Check `docker compose logs app` from
  `/opt/aivis/repo`.
- **Mail service restart (OpenDKIM/Postfix) reports a warning, not a failure** — this used to abort
  the whole install; it no longer does. If you see the warning, the install continued regardless;
  mail itself is out of scope for this product as currently run (§7 above) so this is not something to
  fix right now.

**This list is not exhaustive, and it cannot be — read this before assuming a failure you hit isn't
covered above.** Every command in this script runs under a blanket trap that catches any unhandled
failure anywhere in the file: `[ERROR] Installation failed at line N` is not vague noise — `N` is a
literal, directly-readable line number in `scripts/install_aivis.sh`, and opening the file to that line
is a real next step, not a formality. The points listed above are the ones common enough, or
consequential enough, to walk through individually; any *other* command failing anywhere in the
script's roughly two thousand lines aborts exactly the same way, even though it isn't named here.

**The permanently-installed management script, `/opt/aivis/repo/scripts/aivis-manage.sh` (Part Two),
does not work this way.** Unlike the installer, it has no equivalent blanket protection — each of its
commands only stops on a failure if that specific line explicitly checks for one. This is why, for
example, `aivis db restore`
(§11) can print "✓ Database restored" even after a restore that partly failed: the installer would have
caught and stopped on that kind of failure; the management script it leaves behind does not.

**One knob worth knowing about if you expect to retry more than once:** setting
`AIVIS_CERTBOT_STAGING=1` before running the script makes both certificate requests use Let's
Encrypt's staging environment instead of issuing real, trusted certificates — useful if you're
rehearsing and might fail-and-retry several times, since real issuances are capped at 5 per domain
set per rolling week. **Unset it (or don't set it at all) for the actual cutover run** — a staging
certificate is not trusted by real browsers and §6's acceptance check will not pass with one.

---

**PART TWO — OPERATING THE BOX AFTER INSTALL**

Everything from here on is a different moment in time from Part One, not a different reader. It
documents `aivis` — the management command the install leaves permanently on the box, and what its
commands actually do once the box is live. `/usr/local/bin/aivis` is a symlink to a small shim at
`/opt/aivis/scripts/manage.sh` (written once, never rewritten), which in turn execs the real script —
`/opt/aivis/repo/scripts/aivis-manage.sh`, tracked in the repo and updated by `aivis update` like any
other file. You do not need any of this to install the product; come back to it when you're about to
run one of these commands, not before.

## 9. `aivis update` — the command you will run for the rest of this product's life

**Read this paragraph before your first update after this change lands, or you will conclude the box
is broken when it is not.**

`aivis update` copies the management script to `/tmp` and finishes the run from that copy. It has to:
the very next thing it does is pull the file it is currently executing, and bash reads a script by
byte offset, so a mid-run rewrite drops the interpreter into the middle of a different line. The
consequence is exact and easy to miss: **logic that arrives in a pull does not run during that same
pull.** It runs on the next one.

So on a box that does not yet have the shared docker network, **the first `aivis update` after this
change will fail, and will leave the stand down.** The old script is what executes: it stops the
stack, then tries to start it, and the start needs a network only the new script knows how to create.
**The fix is to run the same command a second time.** The second run executes the new script, creates
the network, brings comms up and returns the stack. One command, twice — not a recovery procedure,
just the shape of a self-updating script.

This is also why this change is delivered by a **reinstall**, not by an update: the code that creates
the network and installs comms lives in the installer, and the installer does not run on a live box
at all.

**The company site is not published from this server.** It is published from Cloudflare:
`aivis update` builds nothing for it, and `aivis site` only says so. A release an earlier version
published here stays where it is (`/var/www/aivis-site`, a link into `/var/www/aivis-site-releases/`,
with `/etc/nginx/snippets/aivis-site-headers.conf`), and nginx keeps serving it to what reaches this
server directly: it is the way back while it stands. `aivis nginx render` creates the folder empty
where it is missing.

**The first `aivis update` on a server that last ran the version with the site step fails at that
step, once.** The run executes the copy of the script it started with: the backend and the cabinet are
built and started, then it prints `The legal pages do not build ...` and `Company site not deployed`
and stops without recording the deployed commit. The published release is not touched. Run
`aivis update` again (a full cycle; `--frontend-only` refuses, because the recorded deployed commit is still the old one and `backend/` differs from it): the
new script has no site step.

The single most important thing to know once you are past that: **a plain `aivis update` takes the
whole site offline for the entire run, not just the backend.** `docker compose down` with no service
name stops every container, frontend included; only the backend, database, Redis, and the storage come back
immediately after. The frontend does not return until the very end — after the backend image rebuilds,
migrations run, the database reseeds, a smoke check runs, and (unless you pass `--skip-tests`) the full
test suite runs. If you assumed `update` was a quick, low-impact refresh, it isn't: budget for a full
outage window, not a blip. `aivis update --frontend-only` is the one mode that skips all of this — it
refuses outright if anything backend-side differs between what is running and the checkout, or if the
box does not know what is running, so it can't silently do the wrong thing, but when it does run, only
the frontend goes down.

**A failed migration and a failed test suite are not the same kind of failure, even though both can
print in red.** If the database migration fails, or the post-seed smoke check fails, `aivis update`
stops right there — the frontend rebuild never happens, and the site stays down until you fix whatever
broke and re-run it. If instead the *test suite* fails, the update keeps going: the frontend still
rebuilds and comes back up, on the theory that a broken test shouldn't take a working site offline —
only the command's own exit code tells you something failed. Read the last few lines of output rather
than assuming "it printed red, the site must be down" or "it finished, the site must be fine" — neither
follows automatically from the other here. A red test suite does **not** make the next `aivis update`
rebuild the same commit: the code is running, so it is recorded as deployed, and the next run builds
only when a new commit arrives.

**`aivis update` -- and the install -- can commit and push to the public GitHub repo without asking
you first.** Both regenerate the OpenAPI-derived frontend types from the running backend before they
build the frontend (`aivis gen-types --commit`, one copy). If those differ from what's committed, the
script commits the change
under a bot identity (`aivis-bot`) and pushes it to `origin` on your current branch — automatically, no
confirmation. If you think of `update` as something that only touches this box, it doesn't: it can also
change the public repo's history. This is also why the deploy key needs write access (§4 item 2) — a
read-only key makes this specific step fail, loudly, with a printed error, but not until the first
time a schema change actually triggers a push. The commit stays on the box and the next `aivis update`
pushes it before anything else.

**Its own destructive confirmation prompt is the script's second one, and deserves the same reading as
§4 item 1's wipe prompt.** If `update` finds uncommitted changes in `/opt/aivis/repo`, it asks
`Discard local changes and update? (y/n)` -- before it touches comms or anything else. Answering `n`
cancels the whole run with nothing changed. Answering `y` discards every edit to every file already
tracked by git in that checkout — if anyone has ever hand-edited a file directly on the server (a quick
fix, a config tweak), it is gone the moment you answer `y` here. Untracked new files are not touched,
only edits to files git already knows about. If you don't recognize the changes it's warning you about,
stop and look at them (`git -C /opt/aivis/repo status`) before answering — the prompt itself does not
tell you what the changes are, only that they exist.

**`aivis update` now updates comms too, and in a fixed order -- three steps.**

1. **The product's files arrive first.** `/opt/aivis/repo` is brought to the commit on GitHub before
   anything restarts. comms reads its notification dictionary straight out of this checkout, and
   a new comms can refuse to start on an old dictionary -- so the dictionary has to be on disk before
   comms restarts. Nothing is built at this step; only files move. If this step cannot finish -- no
   network to GitHub, local commits that cannot be pushed, a history on GitHub that no longer contains
   the box's commit -- the run stops here with nothing touched.
2. **Then the services**, walking the service registry (`scripts/services.conf`) top to bottom: comms
   first. comms is updated by its own CLI, not by anything in this repo. A box without comms is not an
   error: that service is reported as skipped and the run continues. If a service fails, the run stops
   there, and the product is not built.
3. **Then the product is built** -- a service's code has to be current before the product that calls it.

After that, comms is restarted once more, unconditionally, so the notification dictionary in this
checkout is the one being served even when comms' own code did not change. **If that restart fails, the
likeliest cause is the profile commit you just pulled** — comms validates its profile at startup and
refuses to boot on a bad one. The command prints the recovery path (revert that commit, roll out
again) rather than only the verdict.

**Whether the product is rebuilt is decided by what is running, not by what is on disk.** Because the
files arrive before the services, a run that stops at comms leaves the checkout newer than the running
product. The box keeps a record of the commit that was last built and came up healthy --
`/opt/aivis/deployed-commit`, written at the end of every product cycle that passed its final health
check -- and `aivis update` builds whenever the checkout is not that commit. So after a run that stopped
at a service, the next `aivis update` builds the product; it does not say "Already up to date". Each run
prints both commits (`Deployed: ... checkout: ...`), and `aivis version` shows them too.

**When the box has no record yet, the next `aivis update` runs the full cycle, even if nothing
changed.** That is the case on a freshly installed box, and on an existing box for one run after this
behaviour arrives: the run that brings it still executes the old script (see the top of this section),
which does not write the record. So on an existing box, **run `aivis update` twice** -- the second run
is a full cycle and ends with `✓ Recorded deployed commit ...`. If a comms upgrade that depends on a new
dictionary is coming, do both runs before it. Until the record exists, `aivis update --frontend-only`
refuses and says why.

**The branch is now taken from the registry, not from whatever is checked out.** If someone left
`/opt/aivis/repo` on another branch, `update` says so and puts it back, instead of quietly treating
that branch as what this server tracks. It refuses to do so if there are unpushed commits on the
branch it would leave — those are not the script's to discard.

**"✓ Update complete" is not the same assurance §6 asks you to get after an install.** The command's own
final check is a single local `curl` to the backend's health endpoint, checked only for the word
`"status"` in the response — no HTTPS, no browser, no CSP check. If you want the level of confidence §6
describes, repeat §6 by hand after an update; the command finishing successfully does not give you that
on its own.

## 10. `aivis status`

Read-only and safe to run anytime. One thing worth knowing if you're troubleshooting a certificate
problem: it checks `https://files.aivis.one/health` (the public storage site) WITH TLS verification,
so a `✓` there does rule out the plain-HTTP-after-re-install regression §5 describes for that site.
It also checks the storage itself on the loopback port, `http://127.0.0.1:9000/health`.

## 11. `aivis backup` and `aivis db restore`

**`aivis db restore <file>` warns "This will overwrite the current database!" — against a database that
already has data in it, it does not actually overwrite.** The dumps this system produces (by `aivis
backup` or `aivis db dump`) are not built with a "clean" flag, so they contain no instruction to drop
existing objects first. Restoring one into a database that still has the old schema and data replays
the dump's statements on top of what's already there, which fails, statement by statement, rather than
cleanly replacing anything — and the command reports "✓ Database restored" whether or not any of those
statements actually succeeded, because (per §8) the management script has no built-in mechanism to
notice a partial failure. **Treat `db restore` as safe only against a database you have already emptied
or recreated** — restoring into a live, populated database is not the clean swap the prompt describes,
and you cannot rely on the printed output to tell you it went wrong.

**The daily backup keeps a rolling week of unencrypted copies of every secret in `.env` — including the
ones §5 tells you don't need recording.** `aivis backup` runs automatically every day (cron, 4 AM) and
archives `backend/.env` in full, alongside a database dump and a storage snapshot (`rc mirror`, run in the pinned `storage-init`
image), into
`/opt/aivis/backups/` — a location the install's wipe (§4 item 1) never reaches, on a 7-day rotation.
§5 is still right that *you* don't need to act on this — every one of those secrets regenerates on the
next install regardless — but the box itself is quietly keeping week-old copies of them anyway, on
disk, without restricted permissions. Nothing in this runbook asks you to manage these files; it's
worth knowing they exist if that matters to you.

**The backup's storage half can fail without you finding out.** If mirroring the object-storage bucket
fails, the backup still completes — database and `.env` only — and prints a warning, but on the
scheduled daily run that warning goes into `/var/log/aivis-backup.log`, a file nothing in this runbook
or the script itself tells you to check. A backup that "succeeded" every night for weeks could still be
missing every object in the storage; the only way to know is to read that log yourself. There is no
`aivis` command that restores the storage from such a snapshot.

## 12. A few more worth knowing

- **Nothing on this box checks the frontend, and `aivis test frontend` now says so instead of
  printing a tick** (T-90). It used to run `npx eslint` inside the `frontend` container, which is
  nginx with a built bundle — no sources, no node — so the command failed, a `|| true` swallowed it,
  and the verb reported success for work that never ran. `aivis lint` is backend only for the same
  reason. The frontend is type-checked where it is built: `aivis update` runs `npm run build`, which
  is `vue-tsc --noEmit && vite build`, so a type error stops the update. Linting it needs a checkout
  with `node_modules` and `npm run lint`.
- **`aivis db connect` passes anything after it straight to psql** (T-90) — `aivis db connect -c
  "SELECT version_num FROM alembic_version;"` prints the answer instead of opening a prompt. With no
  arguments it is the interactive session it always was. Before T-90 the arguments were silently
  dropped.

- **`aivis seed --reset` has no confirmation prompt at all** — unlike the install wipe, `update`'s
  discard, and `db restore`, this one just runs. What it deletes is bounded rather than announced: only
  rows whose `users.seeded_profile` matches the profile being run, plus what hangs off them. A person
  who registered by hand — including at the demo e-mail domain — has no marker and is never deleted.
  It stops with an error, having deleted nothing, if a live user registered through a seeded agent's
  referral link.
- **`aivis update` no longer re-seeds anything but bootstrap** (T-72). It used to re-run the demo
  storefront and the test logins on every update; only demo data changed, but it changed silently.
- **There is no storage console.** MinIO's console and its `storage-mc-admin` site were removed with
  the move to RustFS (H32); `aivis storage stats` prints the bucket size and object count.
- **After you hand-edit `.env`** (adding a Mailgun key you skipped during install, per §4
  item 4) **the install's own completion banner tells you to run `aivis restart app`** — this
  runbook otherwise never mentions that step, but the app container needs a restart to pick up a
  hand-edited `.env`.
- **`aivis deploy` is a working, undocumented synonym for `aivis update`** — same command, absent from
  the script's own help text.
