#!/bin/bash

# ==============================================================================
# AIVIS.ONE Platform -- VPS Installation Script
# ==============================================================================
#
# WHAT THIS SCRIPT DOES:
#   1.  Pre-flight checks (OS, RAM, disk, DNS for the served domains)
#   2.  Fix locale (en_US.UTF-8)
#   3.  Install system deps (Docker, Nginx, Certbot, UFW, git, dnsutils,
#       and the tools the steps below run)
#   4.  Configure firewall (22/80/443 only)
#   5.  Create deploy user `aivis` (non-root, docker group)
#   6.  Generate SSH deploy key -> add to GitHub -> clone repo
#   7.  Prompt for the secrets only a person has (bot token, Mailgun key,
#       optional storage root-key overrides)
#   8.  Write .env once: random passwords (incl. storage secrets) + step 7
#   9.  Build the company site, configure Nginx (<domain>: site at /, cabinet
#       at /app/; api.<domain>; files.<domain>)
#   10. Obtain SSL certificates (Let's Encrypt) + auto-renewal cron
#   11. Assert the host runs no local mail transfer agent
#   12. Set up the public storage site (files.<domain> -> RustFS S3 API)
#   13. Build backend -> start backend + infra -> healthcheck -> storage-init
#       -> migrations -> seeds -> frontend types from the running backend
#       -> build + start frontend (the order `aivis update` uses)
#   14. Create `aivis` management script -> symlink /usr/local/bin/aivis
#   15. Set up backup cron (4 AM daily, 7-day rotation)
#
# USAGE:
#   curl -fsSL https://raw.githubusercontent.com/aivis-one/aivis/main/scripts/install_aivis.sh | bash
#
# REQUIREMENTS:
#   - Ubuntu 22.04+ (fresh VPS, root access)
#   - A registered domain. The installer asks for it first (the apex,
#     <domain> below) together with the e-mail Let's Encrypt writes to;
#     every other address is derived from the apex here and nowhere else.
#     This script manages the apex: the static company site at /, the
#     cabinet at /app/ (/login redirects into it). There is no app.<domain>.
#   - Cloudflare may stay in front of the apex as a proxy (SSL mode
#     "full"); the origin certificate below is issued for it all the same.
#   - Records:
#       <domain>            A record to the server IP
#       api.<domain>        A record to the server IP
#       files.<domain>      A record to the server IP (public storage:
#                           presigned download links)
#       mail.<domain>       the Mailgun sending domain (MX / SPF / DKIM at
#                           Mailgun; no A record needed)
#   - GitHub repository aivis-one/aivis exists
# ==============================================================================

set -euo pipefail

# Ubuntu 22.04 runs `needrestart` after every apt transaction. Left at its
# interactive default, it opens two whiptail dialogs mid-install -- a
# "Pending kernel upgrade" msgbox and a "Which services should be restarted?"
# checklist -- and the install sits there waiting for a human until answered
# (measured: ~10 minutes lost on the live run). Mode 'a' = restart services
# automatically, no prompts. Must be set before the first `apt-get install`
# below, which is why it lives here rather than nearer the mail section.
export NEEDRESTART_MODE=a

# ==============================================================================
# CONFIGURATION
# ==============================================================================

INSTALL_BASE="/opt/aivis"
GITHUB_REPO="aivis-one/aivis"
DEPLOY_USER="aivis"
# The deployment addresses (FRONTEND_DOMAIN, API_DOMAIN, MAIL_DOMAIN,
# FILES_DOMAIN, MAIL_FROM, CERTBOT_EMAIL) are not constants of the
# product: they are asked for in "Deployment Addresses" below, before
# anything else runs, and derived there from one answer.
# Mailgun's two regional API bases, US first: the region is not a setting
# of this script -- it is found out for the key the owner types
# (prompt_mailgun), by asking each region in turn.
MAILGUN_US_BASE="https://api.mailgun.net"
MAILGUN_EU_BASE="https://api.eu.mailgun.net"
# The model gateway the comms llm channel calls (H39 P-129; comms
# deploy/INTEGRATION.md section 11 -- an OpenAI-compatible base address,
# `gateway: true`). Named once, here: the key check below and the key set
# written into the comms env both read it.
OPENROUTER_BASE="https://openrouter.ai/api/v1"
APP_PORT="8000"
FRONTEND_PORT="3000"

# The characters a value may carry into an env file this installer
# writes: our own backend/.env (prompt_value, prompt_telegram_bot) and
# the env files of the other stacks (validate_deliverable, which says why
# the set is exactly this). One definition for both directions.
ENV_SAFE_RE='^[A-Za-z0-9:._@/-]+$'

# Let's Encrypt staging switch (decision 35). Unset/default -> production
# certificates, command line byte-identical to before this flag existed.
# AIVIS_CERTBOT_STAGING=1 -> both certbot calls below add --staging
# (untrusted test certs, no rate-limit exposure). Exists because retries
# are expected during a rehearsal and both worst install-abort points sit
# AFTER both certificates are already issued, against a cap of 5 real
# issuances per identical domain set per rolling 168 hours.
CERTBOT_STAGING_FLAG=""
if [ "${AIVIS_CERTBOT_STAGING:-0}" = "1" ]; then
    CERTBOT_STAGING_FLAG="--staging"
fi

# ==============================================================================
# COLORS & LOGGING
# ==============================================================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

log()     { echo -e "${GREEN}[$(date +'%H:%M:%S')]${NC} $1"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $1"; }
error()   { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }
info()    { echo -e "${BLUE}[INFO]${NC} $1"; }
success() { echo -e "${GREEN}✓${NC} $1"; }
section() { echo -e "\n${CYAN}${BOLD}=== $1 ===${NC}\n"; }

handle_error() {
    echo -e "\n${RED}[ERROR]${NC} Installation failed at line ${1}."
    echo "Check output above for details."
    exit 1
}
trap 'handle_error ${LINENO}' ERR

if [ "$EUID" -ne 0 ]; then
    error "Run as root: sudo bash install_aivis.sh"
fi

# ==============================================================================
# BANNER
# ==============================================================================

clear
echo -e "${CYAN}${BOLD}"
echo "╔══════════════════════════════════════════════════╗"
echo "║      AIVIS.ONE Platform -- VPS Installation      ║"
echo "╚══════════════════════════════════════════════════╝"
echo -e "${NC}"

# ==============================================================================
# DEPLOYMENT ADDRESSES
# ==============================================================================
#
# THE ONE SOURCE OF EVERY ADDRESS THIS SERVER IS REACHED AT. Two answers:
# the apex domain and the e-mail certbot registers with. Everything else
# is derived from the apex right here:
#
#   FRONTEND_DOMAIN  <apex>         company site at /, cabinet under /app/
#   API_DOMAIN       api.<apex>     the backend API
#   FILES_DOMAIN     files.<apex>   the public storage site (presigned links)
#   MAIL_DOMAIN      mail.<apex>    the Mailgun sending domain; nothing on
#                                   this host serves it (no A record, no
#                                   certificate, no local relay)
#
# From here they travel, never retyped: API_DOMAIN and FRONTEND_DOMAIN into
# $INSTALL_BASE/aivis.conf (the management script, which builds the
# frontend with them), CORS_ORIGINS / FRONTEND_BASE_URL / STORAGE_PUBLIC_URL
# / MAILGUN_DOMAIN into backend/.env (the backend, comms, and `aivis nginx
# render files`). No file in the repository carries a deployment address.
#
# Asked first because the pre-flight DNS check below already needs them.
#
# certbot's --email is its own answer and does NOT derive from the apex:
# an address chosen for the web host could belong to a domain without
# mail, and Let's Encrypt expiry warnings would go nowhere, surfacing
# months later as an expired certificate.

# A lowercase DNS name of two labels or more, no scheme, no path, no port,
# no trailing dot. Uppercase is refused rather than folded: the answer is
# echoed back as typed, and a silent change would be a second value.
DOMAIN_RE='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$'
# Local part as certbot accepts it; the domain part as DOMAIN_RE.
EMAIL_RE='^[A-Za-z0-9._+-]+@([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$'

prompt_deploy_domain() {
    local answer
    while true; do
        read -rp "  Domain (the apex, e.g. example.com): " answer < /dev/tty
        if [ -z "$answer" ]; then
            warn "  The domain is required -- every address of this server derives from it. Try again."
            continue
        fi
        if ! [[ "$answer" =~ $DOMAIN_RE ]] || [ "${#answer}" -gt 253 ]; then
            warn "  '$answer' is not a domain name: lowercase letters, digits, '-' and '.',"
            warn "  no https://, no path, no trailing dot. Try again."
            continue
        fi
        FRONTEND_DOMAIN="$answer"
        return 0
    done
}

prompt_certbot_email() {
    local answer
    while true; do
        read -rp "  E-mail for Let's Encrypt expiry notices: " answer < /dev/tty
        if [ -z "$answer" ]; then
            warn "  The e-mail is required -- certificate expiry warnings go there. Try again."
            continue
        fi
        if ! [[ "$answer" =~ $EMAIL_RE ]]; then
            warn "  '$answer' is not an e-mail address this installer accepts. Try again."
            continue
        fi
        CERTBOT_EMAIL="$answer"
        return 0
    done
}

section "Deployment Addresses"

prompt_deploy_domain
prompt_certbot_email
API_DOMAIN="api.${FRONTEND_DOMAIN}"
FILES_DOMAIN="files.${FRONTEND_DOMAIN}"
MAIL_DOMAIN="mail.${FRONTEND_DOMAIN}"
MAIL_FROM="noreply@${MAIL_DOMAIN}"

success "Site and cabinet: ${FRONTEND_DOMAIN}"
success "API:              ${API_DOMAIN}"
success "Files:            ${FILES_DOMAIN}"
success "Mail (Mailgun):   ${MAIL_DOMAIN}"
success "Certbot e-mail:   ${CERTBOT_EMAIL}"

# ==============================================================================
# PRE-FLIGHT CHECKS
# ==============================================================================

section "Pre-flight Checks"

preflight_checks() {
    # OS check
    if [ -f /etc/os-release ]; then
        source /etc/os-release
        if [ "$ID" = "ubuntu" ]; then
            success "OS: Ubuntu $VERSION_ID"
        else
            warn "OS: $ID $VERSION_ID (Ubuntu 22.04+ recommended)"
        fi
    else
        warn "Cannot detect OS. Proceeding anyway."
    fi

    # RAM check (>= 2GB)
    local MEM_MB
    MEM_MB=$(free -m | awk '/Mem:/ {print $2}')
    if [ "$MEM_MB" -lt 2000 ]; then
        warn "RAM: ${MEM_MB}MB (recommended: 2048MB+)"
    else
        success "RAM: ${MEM_MB}MB ✓"
    fi

    # Disk check (>= 10GB free)
    local FREE_GB
    FREE_GB=$(df -BG / | tail -1 | awk '{print $4}' | tr -d 'G')
    if [ "$FREE_GB" -lt 10 ]; then
        warn "Disk: ${FREE_GB}GB free (recommended: 10GB+)"
    else
        success "Disk: ${FREE_GB}GB free ✓"
    fi

    # DNS check for the three served domains. We warn (not error) on mismatch / missing
    # so that an operator running the script on a fresh VPS without all DNS
    # records yet can still see what's missing and fix it before certbot
    # attempts HTTP-01 challenge.
    local SERVER_IP
    SERVER_IP=$(curl -s --max-time 5 ifconfig.me 2>/dev/null || true)
    if [ -z "$SERVER_IP" ]; then
        warn "Could not detect server's public IP via ifconfig.me"
    fi

    local DOMAIN
    # MAIL_DOMAIN is NOT in this loop. Every domain here is checked for
    # an A record pointing at this box, and mail.<domain> has no reason
    # to have one: it is the Mailgun SENDING domain (MX / SPF / DKIM on
    # Mailgun's side), nothing on this host answers for it, and certbot
    # below does not ask for a certificate for it either. Warning about
    # a missing A record would send the next operator to create a record
    # that serves nothing.
    #
    # The apex may sit behind Cloudflare's proxy: then it resolves to
    # Cloudflare's addresses, not to this box, and the warning below for it
    # is expected, not a fault -- the certificate is issued over HTTP and the
    # proxy passes the challenge through.
    for DOMAIN in "$API_DOMAIN" "$FRONTEND_DOMAIN" "$FILES_DOMAIN"; do
        local RESOLVED_IP
        RESOLVED_IP=$(dig +short "$DOMAIN" 2>/dev/null | head -1 || true)
        if [ -z "$RESOLVED_IP" ]; then
            warn "DNS: $DOMAIN does not resolve. Add A record -> $SERVER_IP. SSL setup will fail."
        elif [ -n "$SERVER_IP" ] && [ "$RESOLVED_IP" = "$SERVER_IP" ]; then
            success "DNS: $DOMAIN -> $RESOLVED_IP ✓"
        else
            warn "DNS: $DOMAIN -> $RESOLVED_IP (server IP: $SERVER_IP). SSL may fail. (Expected for a domain behind Cloudflare's proxy.)"
        fi
    done

    success "Pre-flight checks complete"
}

preflight_checks

# ==============================================================================
# PREVIOUS INSTALLATION CHECK
# ==============================================================================

# A RE-INSTALL MUST LEAVE THE SAME SERVER A FRESH OS WOULD. One command on
# any server, used before or not, gives the same result -- so what the
# previous install ran is removed by what it IS, not by what the current
# checkout says it should be.
#
# WHY THE LABEL AND NOT THE COMPOSE FILE. `docker compose down` removes the
# services named in the docker-compose.yml it is run next to. The checkout
# can describe a different version than the one that is running -- a
# failed `aivis update` moves the checkout first, on purpose -- and then
# the running services it does not list survive the teardown. Observed
# 12.10 (H32): aivis-minio outlived the re-install, kept 127.0.0.1:9000,
# and the new storage could not start. Every container and volume this
# product ever created carries the compose project label below (the
# project name is declared in docker-compose.yml, `name: aivis`), so the
# label finds them whatever version made them. comms and payments are
# their own projects ("comms", "payments") and are not touched.
#
# CHECKED BEFORE ANYTHING ELSE IS DELETED. If anything of the old stack is
# still there, the install stops with the checkout untouched, so running
# it again starts from the same place.
AIVIS_PROJECT_LABEL="com.docker.compose.project=aivis"

remove_previous_stack() {
    # No docker on the server: no stack ever ran here.
    if ! command -v docker > /dev/null 2>&1; then
        return 0
    fi
    if ! docker info > /dev/null 2>&1; then
        error "Docker on this server is not responding, so the previous installation cannot be removed. Nothing has been deleted. Run the installation again."
    fi

    # 1. The ordinary teardown, from the checkout when there is one: stops
    #    the services, removes the project network and the volumes it
    #    declares. --remove-orphans also takes the containers of this
    #    project that this compose file no longer lists.
    if [ -f "$INSTALL_BASE/repo/docker-compose.yml" ]; then
        (cd "$INSTALL_BASE/repo" && docker compose down -v --remove-orphans) \
            || warn "The previous stack did not stop cleanly; removing what is left of it directly."
    fi

    # 2. Whatever still carries the label: containers first (a volume in
    #    use cannot be removed), then volumes -- including the ones no
    #    current compose file declares (aivis_minio_data after H32).
    local ids
    ids=$(docker ps -aq --filter "label=${AIVIS_PROJECT_LABEL}")
    if [ -n "$ids" ]; then
        # shellcheck disable=SC2086
        docker rm -f $ids > /dev/null 2>&1 || true
    fi
    ids=$(docker volume ls -q --filter "label=${AIVIS_PROJECT_LABEL}")
    if [ -n "$ids" ]; then
        # shellcheck disable=SC2086
        docker volume rm $ids > /dev/null 2>&1 || true
    fi

    # 3. Nothing of it may remain. Names, in words, and no commands: the
    #    remedy is running the install again.
    local left_containers left_volumes
    left_containers=$(docker ps -a --filter "label=${AIVIS_PROJECT_LABEL}" --format '{{.Names}}' | paste -sd ' ' -)
    left_volumes=$(docker volume ls -q --filter "label=${AIVIS_PROJECT_LABEL}" | paste -sd ' ' -)
    if [ -n "$left_containers" ] || [ -n "$left_volumes" ]; then
        error "Parts of the previous installation could not be removed and are still on this server:${left_containers:+ programs: ${left_containers}.}${left_volumes:+ data stores: ${left_volumes}.} The installation stopped before deleting anything else. Run the installation again."
    fi
}

if [ -d "$INSTALL_BASE/repo" ]; then
    warn "Found existing installation at $INSTALL_BASE"
    echo ""
    read -rp "Remove existing installation and start fresh? (y/n): " -n 1 < /dev/tty
    echo
    if [[ $REPLY =~ ^[Yy]$ ]]; then
        log "Stopping existing services and removing their data..."
        remove_previous_stack
        success "Previous services and their data removed"
        log "Removing existing installation..."
        rm -rf "$INSTALL_BASE/repo"
        # The record of what `aivis update` last deployed. A fresh OS has
        # none; left behind it names a commit this install never ran.
        rm -f "$INSTALL_BASE/deployed-commit"
        rm -f /usr/local/bin/aivis
        # Orphan from the pre-shim install scheme: the management script
        # used to be a physical file written here, outside the repo, and
        # this cleanup path never removed it because nothing here used to
        # know it was disposable. Left behind, it looks like a management
        # script to whoever finds it next -- remove it explicitly.
        rm -f "$INSTALL_BASE/aivis"
        success "Previous installation removed"
    else
        error "Cannot proceed with existing installation. Exiting."
    fi
fi

# ==============================================================================
# FIX LOCALE
# ==============================================================================

section "Locale"

apt-get update -qq
apt-get install -y -qq locales > /dev/null
locale-gen en_US.UTF-8 > /dev/null 2>&1
update-locale LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
export LANG=en_US.UTF-8
export LC_ALL=en_US.UTF-8
success "Locale: en_US.UTF-8"

# ==============================================================================
# SYSTEM DEPENDENCIES
# ==============================================================================

section "System Dependencies"

apt-get update -qq
apt-get install -y \
    apt-transport-https \
    ca-certificates \
    curl \
    gnupg \
    lsb-release \
    git \
    ufw \
    dnsutils \
    software-properties-common \
    python3-certbot-nginx \
    python3 \
    > /dev/null 2>&1

success "Base packages installed"

# Docker
if command -v docker &>/dev/null; then
    success "Docker already installed: $(docker --version)"
else
    log "Installing Docker..."
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
        -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    echo \
        "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] \
        https://download.docker.com/linux/ubuntu \
        $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
        | tee /etc/apt/sources.list.d/docker.list > /dev/null
    apt-get update -qq
    apt-get install -y docker-ce docker-ce-cli containerd.io \
        docker-buildx-plugin docker-compose-plugin > /dev/null 2>&1
    systemctl enable docker
    systemctl start docker
    success "Docker installed: $(docker --version)"
fi

# Nginx
if command -v nginx &>/dev/null; then
    success "Nginx already installed"
else
    log "Installing Nginx..."
    apt-get install -y nginx > /dev/null 2>&1
    systemctl enable nginx
    systemctl start nginx
    success "Nginx installed"
fi

# Certbot
if command -v certbot &>/dev/null; then
    success "Certbot already installed"
else
    log "Installing Certbot..."
    apt-get install -y certbot python3-certbot-nginx > /dev/null 2>&1
    success "Certbot installed"
fi

# ==============================================================================
# FIREWALL
# ==============================================================================

section "Firewall"

ufw default deny incoming  > /dev/null 2>&1
ufw default allow outgoing > /dev/null 2>&1
ufw allow 22/tcp  > /dev/null 2>&1
ufw allow 80/tcp  > /dev/null 2>&1
ufw allow 443/tcp > /dev/null 2>&1
# NO PORT 25 RULE. The opening for "Docker SMTP to Postfix" lived here
# while the backend reached a local relay on the host; there is no local
# relay any more (see "Local Mail Transfer Agent" below, which also
# withdraws the rule from a box that still carries it).
echo "y" | ufw enable > /dev/null 2>&1
success "UFW: 22 (SSH) + 80 (HTTP) + 443 (HTTPS)"

# ==============================================================================
# DEPLOY USER
# ==============================================================================

section "Deploy User"

if id "$DEPLOY_USER" &>/dev/null; then
    success "User '$DEPLOY_USER' already exists"
else
    useradd -m -s /bin/bash "$DEPLOY_USER"
    success "User '$DEPLOY_USER' created"
fi
usermod -aG docker "$DEPLOY_USER"
success "User '$DEPLOY_USER' in docker group"

# ==============================================================================
# SSH DEPLOY KEY + GITHUB CLONE
# ==============================================================================

section "SSH Deploy Key & Repository"

# `ssh -T` against GitHub exits 1 even on SUCCESS ("does not provide shell
# access"), and this script runs under `set -o pipefail`, so the obvious
# `ssh | grep -q` form propagates that 1 through a MATCHING grep -- the
# test fails on a perfectly good key, every time. Capture the banner
# instead; `|| true` keeps the assignment from tripping the ERR trap.
github_probe() {
    # SUCCESS IS STILL DECIDED BY THE BANNER, not by the exit code, and
    # that has not changed: a working deploy key makes `ssh -T` exit 1,
    # because GitHub authenticates you and then refuses the shell. The
    # grep below is the same test it always was.
    #
    # WHAT CHANGED IS THE SILENCE. stderr went into the variable, so any
    # question ssh asked was captured instead of shown, and there was no
    # timeout -- the screen simply stopped, and the operator could not
    # tell a slow network from a prompt nobody would ever answer. With
    # twelve services in the registry that is twelve places to hang.
    #
    #   BatchMode=yes            -- an authentication question becomes a
    #                               refusal instead of an invisible wait.
    #   StrictHostKeyChecking=accept-new -- but NOT the host-key
    #                               question: on a fresh machine that one
    #                               is legitimate, and BatchMode alone
    #                               would turn a first install into a
    #                               refusal. provision_deploy_key seeds
    #                               known_hosts with ssh-keyscan before
    #                               this runs, and this is the belt for
    #                               the case where that seeding silently
    #                               failed.
    #   ConnectTimeout / timeout -- an unreachable GitHub answers in
    #                               seconds, not never. The outer
    #                               `timeout` covers the whole exchange,
    #                               the inner option only the TCP part.
    local alias="$1" banner status
    banner=$(timeout 25 ssh -T \
        -o BatchMode=yes \
        -o StrictHostKeyChecking=accept-new \
        -o ConnectTimeout=10 \
        "git@${alias}" 2>&1) && status=0 || status=$?

    if echo "$banner" | grep -q "successfully authenticated"; then
        return 0
    fi

    # Every failure path says something. `timeout` reports 124 when it
    # had to kill the command, which is the one case the operator most
    # needs named: it is indistinguishable from a hang otherwise.
    if [ "$status" -eq 124 ]; then
        warn "GitHub did not answer within 25s for ${alias} -- network or firewall, not the key"
    elif [ -n "$banner" ]; then
        warn "ssh to ${alias} said: ${banner}"
    else
        warn "ssh to ${alias} failed silently (exit ${status})"
    fi
    return 1
}

# Provision ONE GitHub deploy key: generate if absent, add the host alias
# if absent, then TEST -- and only interrupt the operator if the test
# fails.
#
# THE BLOCK IS UNCONDITIONAL, and there is exactly one of it per registry
# record. Every record prints its key and waits for ENTER, whether or not
# GitHub already holds that key: two records means two prompts, twelve
# means twelve. The operator counts them against the registry, so no
# branch may skip a prompt because the key exists or because the probe
# would have passed -- a run that silently skipped the keys already added
# is indistinguishable from a run that broke before reaching them.
#
# WHY A KEY PER REPOSITORY AT ALL: GitHub refuses the same public key as a
# deploy key on two repositories. One key cannot reach both aivis and
# comms, so each service gets its own, with its own `Host github.com-<name>`
# alias -- that alias is how git picks the right identity.
#
# WHY A REINSTALL USUALLY NEEDS NOTHING DONE ON GITHUB, even though it
# still asks: the wipe removes /opt/* and the docker state and does NOT
# touch /root/.ssh. The keys survive it and GitHub still holds the public
# halves, so the answer to every one of these prompts is a bare ENTER --
# the key on screen is the same one already added. Delete /root/.ssh as
# part of a wipe and each prompt becomes real work again.
#
#   $1 name    service id (key file and host alias are named after it)
#   $2 repo    owner/repo, for the URL printed to the operator
#   $3 access  "write" or "read" -- from the registry, never guessed: the
#              instruction differs materially and a claim about privilege
#              belongs where it can be reviewed.
provision_deploy_key() {
    local name="$1" repo="$2" access="$3"
    local key="/root/.ssh/id_ed25519_${name}_deploy"
    local host_alias="github.com-${name}"

    # An undeclared privilege is a stop, not a default. Guessing "read"
    # would print the wrong instruction to the operator and the failure
    # would surface days later, as a push that cannot. The check lives
    # HERE, where the key is created, so it covers the bootstrap's product
    # call as well as every service the loop passes in -- there is no
    # second pass to do it in.
    if [ "$access" != "read" ] && [ "$access" != "write" ]; then
        error "Service '$name' declares access='$access' -- expected 'read' or 'write'. Refusing to guess which instruction to give the operator."
    fi

    mkdir -p /root/.ssh
    chmod 700 /root/.ssh
    if ! grep -q "github.com" /root/.ssh/known_hosts 2>/dev/null; then
        ssh-keyscan -H github.com >> /root/.ssh/known_hosts 2>/dev/null
    fi

    if [ ! -f "$key" ]; then
        ssh-keygen -t ed25519 -C "${name}-deploy@$(hostname)" -f "$key" -N "" > /dev/null 2>&1
        success "Deploy key generated for $name"
    fi

    # The alias has to exist before the probe below runs, and the probe
    # runs after the prompt -- so the config block is written here, before
    # either.
    if ! grep -q "Host ${host_alias}\b" /root/.ssh/config 2>/dev/null; then
        cat >> /root/.ssh/config << SSH_CONFIG_EOF

# ${name} deploy key (${access})
Host ${host_alias}
    HostName github.com
    User git
    IdentityFile ${key}
    IdentitiesOnly yes
SSH_CONFIG_EOF
        chmod 600 /root/.ssh/config
    fi

    # ALWAYS PRINTED, ALWAYS ASKED, working key or not. One registry
    # record, one key block and one pause: two services means two keys,
    # nineteen means nineteen. That count is what the operator checks the
    # run against, so nothing about it may depend on whether GitHub
    # already knows the key -- a silent run and a broken run would look
    # identical, and the operator would have no way to tell them apart.
    echo ""
    echo -e "${CYAN}===============================================${NC}"
    echo -e "${CYAN}  GitHub Deploy Key -- ${name} repo${NC}"
    echo -e "${CYAN}===============================================${NC}"
    echo ""
    # The public half is what the operator is about to paste. Without
    # this guard a missing .pub -- half a key pair copied from another
    # box, or one file deleted by hand -- makes `cat` fail under set -e
    # and takes the whole install down on a line that says nothing about
    # what to do next.
    if [ ! -f "${key}.pub" ]; then
        error "Private key ${key} exists but its public half ${key}.pub is missing. Restore it with: ssh-keygen -y -f ${key} > ${key}.pub"
    fi
    cat "${key}.pub"
    echo ""
    echo -e "${YELLOW}Go to: https://github.com/${repo}/settings/keys${NC}"
    echo -e "${YELLOW}Click 'Add deploy key', paste the key above.${NC}"
    if [ "$access" = "write" ]; then
        echo -e "${RED}IMPORTANT: tick 'Allow write access'.${NC}"
        echo -e "${YELLOW}('aivis update' pushes regenerated API types back to this repo.)${NC}"
    else
        echo -e "${GREEN}READ-ONLY is enough: do NOT tick 'Allow write access'.${NC}"
        echo -e "${YELLOW}(nothing on this box ever pushes to ${repo}.)${NC}"
    fi
    echo -e "${YELLOW}Already added from an earlier install? Press ENTER, it is a no-op.${NC}"
    echo ""
    read -r -p "Press ENTER after adding the deploy key to GitHub..." < /dev/tty

    # The probe runs HERE and nowhere else: it verifies what the operator
    # just did. Testing before the prompt would let a key GitHub already
    # knows skip the block entirely, which is exactly the output that went
    # missing.
    if github_probe "$host_alias"; then
        success "GitHub connection OK ($name)"
        return 0
    fi

    error "Cannot connect to GitHub with the ${name} deploy key. Add it at https://github.com/${repo}/settings/keys"
}

# Provision a GitHub deploy key for every service the registry declares,
# except the product itself -- its key is the bootstrap below that made
# the registry readable in the first place, and a second pass over it
# would ask the operator twice about one key.
#
# This is what the registry buys: an N-th service is one record in
# services.conf and zero lines here. Eleven services plus the product is
# twelve records, twelve keys and twelve prompts.
#
# The privilege of EVERY record is checked here, including the product's,
# which this loop then skips. provision_deploy_key checks the value it is
# handed -- but the product's value reaches it from the bootstrap as a
# literal, so a services.conf whose product record lost its access field
# would otherwise be caught by nothing at all.
#
# DEFINED ABOVE ITS CALL ON PURPOSE: bash executes top to bottom, and a
# definition placed below the call site does not exist when the call runs.
provision_service_keys() {
    local record name repo access
    for record in "${AIVIS_SERVICES[@]}"; do
        name=$(svc_field "$record" 1)
        repo=$(svc_field "$record" 2)
        access=$(svc_field "$record" 7)

        if [ "$access" != "read" ] && [ "$access" != "write" ]; then
            error "Service '$name' declares access='$access' in services.conf -- expected 'read' or 'write'. Refusing to guess which instruction to give the operator."
        fi

        [ "$(svc_field "$record" 5)" = "internal" ] && continue

        provision_deploy_key "$name" "$repo" "$access"
    done
}

# BOOTSTRAP, and the one service that cannot come from the registry:
# services.conf lives INSIDE the aivis repo, so it cannot be read before
# aivis is cloned, and aivis cannot be cloned without this key. Every
# OTHER service is provisioned by the loop after the clone -- see
# provision_service_keys().
setup_ssh() {
    log "Setting up SSH for GitHub..."
    provision_deploy_key "aivis" "$GITHUB_REPO" "write" || return 1
    REPO_URL="git@github.com-aivis:$GITHUB_REPO.git"
}

setup_ssh

# Clone repository
mkdir -p "$INSTALL_BASE"
cd "$INSTALL_BASE"
git clone "$REPO_URL" repo
success "Repository cloned to $INSTALL_BASE/repo"
# root:root, NOT the deploy user. Everything that ever touches this
# checkout runs as root -- the installer, the `aivis` CLI (a root shim),
# every `docker compose` call -- and git 2.35+ refuses to operate on a
# repository owned by somebody other than the caller ("detected dubious
# ownership"), which is a HARD failure, not a warning: `aivis update`
# dies on its first fetch.
#
# The deploy user still exists and is still in the docker group; it is
# simply not the owner of the code. Nothing in either script runs as it
# -- checked by form: no sudo -u, no su -, no runuser, no systemd User=.
# Giving it the checkout bought nothing and cost the update cycle.
#
# The alternative -- teaching the CLI `git config --global --add
# safe.directory` -- was rejected: it is a plaster over an ownership
# mismatch that has no reason to exist, it has to be repeated in front
# of every git command anyone ever adds, and the donor installer does
# not have it precisely because it chowns to root here.
chown -R root:root "$INSTALL_BASE/repo"

# Only now can the registry be read -- it ships inside the checkout the
# clone above just made. Everything after this point is registry-driven:
# the same file scripts/aivis-manage.sh sources, so install and update can
# never disagree about a branch or a path.
SERVICES_CONF="$INSTALL_BASE/repo/scripts/services.conf"
if [ ! -f "$SERVICES_CONF" ]; then
    error "Service registry not found at $SERVICES_CONF -- this checkout cannot say which services this server runs."
fi
# shellcheck source=/dev/null
source "$SERVICES_CONF"

provision_service_keys

# ------------------------------------------------------------------------
# Install-specific config for the management script, and make the tracked
# script executable. Done here, right after the clone, rather than down
# with the rest of the management-command setup near the end of this file:
# the Nginx Configuration section below needs to invoke
# `aivis-manage.sh nginx render` as the one source of the three site
# templates, so both the config file and the +x bit must already exist by
# the time we get there.
# ------------------------------------------------------------------------
cat > "$INSTALL_BASE/aivis.conf" << AIVIS_CONF_EOF
API_DOMAIN=${API_DOMAIN}
FRONTEND_DOMAIN=${FRONTEND_DOMAIN}
APP_PORT=${APP_PORT}
FRONTEND_PORT=${FRONTEND_PORT}
AIVIS_CONF_EOF
success "Install config written: $INSTALL_BASE/aivis.conf"

chmod +x "$INSTALL_BASE/repo/scripts/aivis-manage.sh"

# ==============================================================================
# GENERATE .ENV
# ==============================================================================

section "Environment Configuration"

ENV_FILE="$INSTALL_BASE/repo/backend/.env"

gen_password() {
    openssl rand -base64 32 | tr -d "=+/" | cut -c1-32
}

gen_secret() {
    openssl rand -base64 64 | tr -d '\n'
}

# Short identifier (16 chars) for access keys -- the storage root key and
# the backend's key, where a 32-char random string is needlessly unwieldy.
gen_short_id() {
    openssl rand -base64 32 | tr -d "=+/" | cut -c1-16
}

log "Generating random secrets..."

# Generate all secrets ONCE before writing -- ensures DATABASE_URL and
# POSTGRES_PASSWORD always contain the same password (no double gen_password calls).
DB_PASS=$(gen_password)
REDIS_PASS=$(gen_password)
SECRET=$(gen_secret)
# The secret_token for the bot's webhook (Telegram echoes it in a header;
# 1-256 characters of letters, digits, _ and -, which gen_password gives).
TELEGRAM_WEBHOOK_SECRET_VAL=$(gen_password)

# Storage secrets. The root key is what the RustFS server boots on and
# what storage-init uses to bootstrap; the backend's key (ACCESS/SECRET) is
# what the backend actually uses at runtime -- a service account limited
# to the two buckets.
STORAGE_ROOT_KEY_VAL=$(gen_short_id)
STORAGE_ROOT_SECRET_VAL=$(gen_password)
STORAGE_ACCESS_KEY_VAL=$(gen_short_id)
STORAGE_SECRET_KEY_VAL=$(gen_password)

# ------------------------------------------------------------------------
# ASK FIRST, WRITE ONCE (P-108).
#
# Every value that needs a person is asked for BEFORE backend/.env
# exists, and the file is then written whole, in one atomic move, with
# nothing left to fill in. There is no "configure later": after this
# installer the owner's only tool on the box is `aivis <command>`, and no
# command edits this file -- so a value not given here is never given.
# The file used to be written with PLACEHOLDER in three keys and patched
# by sed afterwards; ENTER kept the placeholder, and the backend booted
# production on it.
#
# Interrupting a prompt (Ctrl-C, or end of input on the terminal) stops
# the install before .env is written: the ERR trap fires on the failed
# `read`, and there is no half-filled file to find later.
#
# NO SED ON TYPED VALUES. The old writer ran each typed value through
# `sed "s|KEY=.*|KEY=VALUE|"` unescaped: '&' in a password pasted the
# matched text into the file, '|' broke the expression and killed the
# install. Values now reach the file only through the heredoc below,
# which does not expand the result of a substitution a second time.
#
# The ONE set of placeholder values ("nothing was said") lives in the
# backend validator, app/core/config.py (_PLACEHOLDERS), and is not
# repeated here: anything that reaches .env is judged there on the first
# start, loudly and by name. These prompts refuse what they can see
# without that list -- an empty answer, and a character that would not
# survive the env file (ENV_SAFE_RE).
# ------------------------------------------------------------------------

# Ask until the answer is usable; store it in the variable NAMED by $1.
# $4, when given, is the value ENTER keeps (a generated random secret);
# without it the value is required and ENTER asks again.
# shellcheck disable=SC2034  # prompt_result is a nameref: it assigns the caller's variable
prompt_value() {
    local -n prompt_result="$1"
    local prompt_label="$2"
    local prompt_min_len="$3"
    local prompt_keep="${4:-}"
    local prompt_answer

    while true; do
        # Echo intentionally left ON: the operator wants to see what was
        # typed while typing it, not after. Trade-off accepted -- typed
        # values land in the terminal's own scrollback, and in any session
        # recording (script/asciinema/tmux capture) if one is running.
        # `read` with the default IFS trims surrounding blanks, so an
        # answer of spaces arrives here as empty.
        read -rp "  $prompt_label: " prompt_answer < /dev/tty
        if [ -z "$prompt_answer" ]; then
            if [ -n "$prompt_keep" ]; then
                prompt_result="$prompt_keep"
                success "  $prompt_label: keeping the generated value"
                return 0
            fi
            warn "  $prompt_label is required -- nothing after this installer can set it. Try again."
            continue
        fi
        if ! [[ "$prompt_answer" =~ $ENV_SAFE_RE ]]; then
            warn "  $prompt_label: only letters, digits and : . _ @ / - are accepted. Try again."
            continue
        fi
        if [ "${#prompt_answer}" -lt "$prompt_min_len" ]; then
            warn "  $prompt_label: must be at least $prompt_min_len characters (got ${#prompt_answer}). Try again."
            continue
        fi
        prompt_result="$prompt_answer"
        success "  $prompt_label set"
        return 0
    done
}

# -- Telegram: ask for the token, DERIVE the URL ------------------------------
# The bot URL is not a second question. It is built from the username
# Telegram itself answers with FOR THIS TOKEN, so the two can never name
# different bots -- a hand-typed URL can, and the result is a comms stack
# in real mode sending working buttons that point at somebody else's bot.
# Both values are non-empty, so no validator downstream would catch it.
#
# The link domain is a constant here rather than a literal further down:
# domains live at the edge, in one named place, and comms refuses profile
# data that carries one at all.
TELEGRAM_LINK_DOMAIN="telegram.me"

# Required. Sets TELEGRAM_BOT_TOKEN_VAL and TELEGRAM_BOT_URL_VAL.
prompt_telegram_bot() {
    local token username getme

    while true; do
        read -rp "  Telegram Bot Token: " token < /dev/tty
        if [ -z "$token" ]; then
            warn "  Telegram Bot Token is required -- the backend refuses to start"
            warn "  without one, and nothing after this installer can set it. Try again."
            continue
        fi
        if ! [[ "$token" =~ $ENV_SAFE_RE ]]; then
            warn "  Telegram Bot Token: only letters, digits and : . _ @ / - are accepted. Try again."
            continue
        fi

        # Verify the token by using it. A typo, a revoked token or a
        # placeholder dies HERE, in front of the person who can fix it,
        # instead of as a silent auth failure on the first real login.
        # Parsed with grep/sed to avoid a jq dependency.
        log "  Verifying token with Telegram (getMe)..."
        getme=$(curl -s --max-time 15 "https://api.telegram.org/bot${token}/getMe" || true)
        if ! echo "$getme" | grep -q '"ok":true'; then
            warn "  Telegram rejected that token (getMe failed). Try again."
            warn "  Response: ${getme:-<empty>}"
            continue
        fi
        username=$(echo "$getme" | grep -o '"username":"[^"]*"' | head -1 | sed 's/"username":"//; s/"//' || true)
        if [ -z "$username" ]; then
            warn "  Could not read the bot username out of the getMe response. Try again."
            continue
        fi

        TELEGRAM_BOT_TOKEN_VAL="$token"
        TELEGRAM_BOT_URL_VAL="https://${TELEGRAM_LINK_DOMAIN}/${username}"
        success "  Telegram bot: @${username}"
        return 0
    done
}

# Ask one region whether it accepts this key for MAIL_DOMAIN; print the
# HTTP code (000 when the request never got an answer).
#
# THE SAME CALL comms makes -- POST /v3/{domain}/messages -- with
# o:testmode=yes: Mailgun accepts and validates it exactly as a real send
# and delivers nothing (one "test mode" event in its log). Asking anything
# else would prove something comms does not rely on: a domain sending key,
# which is all comms needs, cannot read /v3/domains/... and would be
# refused there though it sends fine.
#
# The key goes to curl on stdin (-K -), not in argv, where every process
# listing on the box would show it while the request runs.
mailgun_probe() {
    local base="$1" key="$2"
    printf 'user = "api:%s"\n' "$key" | curl -s -o /dev/null -w '%{http_code}' \
        --max-time 15 -K - \
        -F from="$MAIL_FROM" -F to="$MAIL_FROM" \
        -F subject="aivis install: Mailgun region check" \
        -F text="Test-mode message, never delivered." \
        -F o:testmode=yes \
        "${base}/v3/${MAIL_DOMAIN}/messages" || true
}

# Required. Sets MAILGUN_API_KEY_VAL and MAILGUN_API_URL_VAL.
#
# Required, not optional: comms-profile/types.yaml routes four types to
# email, and comms refuses to start when a routed channel has no keys --
# without this key the whole comms service stays down, not just email.
#
# THE REGION IS FOUND OUT, NOT WRITTEN. It used to be a literal
# (MAILGUN_API_URL=https://api.eu.mailgun.net), so a US domain got the EU
# endpoint and no letter could ever leave. Now each region is asked, US
# first, with the key just typed: where it answers 200 is the region.
# Neither answering 200 -- a typo, a placeholder typed by hand, a key of
# another account, a domain this key does not hold -- asks again, the way
# the Telegram token is verified with getMe above.
prompt_mailgun() {
    local key us eu

    while true; do
        read -rp "  Mailgun API Key: " key < /dev/tty
        if [ -z "$key" ]; then
            warn "  Mailgun API Key is required -- nothing after this installer can set it. Try again."
            continue
        fi
        if ! [[ "$key" =~ $ENV_SAFE_RE ]]; then
            warn "  Mailgun API Key: only letters, digits and : . _ @ / - are accepted. Try again."
            continue
        fi

        log "  Verifying the key with Mailgun for ${MAIL_DOMAIN} (test-mode message)..."
        us=$(mailgun_probe "$MAILGUN_US_BASE" "$key")
        if [ "$us" = "200" ]; then
            MAILGUN_API_KEY_VAL="$key"
            MAILGUN_API_URL_VAL="$MAILGUN_US_BASE"
            success "  Mailgun: key accepted for ${MAIL_DOMAIN}, region US"
            return 0
        fi
        eu=$(mailgun_probe "$MAILGUN_EU_BASE" "$key")
        if [ "$eu" = "200" ]; then
            MAILGUN_API_KEY_VAL="$key"
            MAILGUN_API_URL_VAL="$MAILGUN_EU_BASE"
            success "  Mailgun: key accepted for ${MAIL_DOMAIN}, region EU"
            return 0
        fi

        if [ "$us" = "000" ] && [ "$eu" = "000" ]; then
            warn "  Mailgun is unreachable from this server (no answer from either region). Try again."
        else
            warn "  Mailgun accepted this key for ${MAIL_DOMAIN} in neither region"
            warn "  (US: HTTP ${us}, EU: HTTP ${eu}). Try again."
        fi
    done
}

# -- Support language (H39 P-129) --------------------------------------------
# The ONE language support staff read and write; every message a person
# writes to support is translated into it, and every reply into the
# person's own language. No default, on purpose: the backend refuses to
# start without it (app/core/config.py, SUPPORT_LANGUAGE), and a guessed
# language would put every operator of this box in one nobody chose. The
# set is the interface languages -- config.py SUPPORT_LANGUAGES.
#
# Required. Sets SUPPORT_LANGUAGE_VAL.
prompt_support_language() {
    local answer

    while true; do
        read -rp "  Support language -- the one language support staff read and write (en/ru): " answer < /dev/tty
        answer=$(echo "$answer" | tr '[:upper:]' '[:lower:]')
        case "$answer" in
            en|ru)
                SUPPORT_LANGUAGE_VAL="$answer"
                success "  Support language: $answer"
                return 0
                ;;
            "")
                warn "  Support language is required -- the backend refuses to start without it. Try again."
                ;;
            *)
                warn "  Support language must be en or ru (got '$answer'). Try again."
                ;;
        esac
    done
}

# -- The model key for support translation (H39 P-129) ----------------------
# Support messages are translated by a model that comms calls (its llm
# channel). comms reads the key from ITS env, /opt/comms/.env, as a named
# key set: LLM_KEY_SETS with the set `llm.text`, which the product profile
# names (comms-profile/types.yaml). comms REFUSES TO START with that
# profile and no such set -- and with comms goes all mail, the login
# codes included -- so an empty key is never an answer here.
#
# The key is NOT written into backend/.env: the backend never calls the
# model, and a secret kept where nothing reads it is a second copy to
# leak. It travels from this prompt to deliver_comms_llm in a shell
# variable and nowhere else, and it is never printed: the prompt does not
# echo it, and every message below names the model only.
#
# ALREADY SET IS KEPT. The comms env outlives a reinstall of the product
# (remove_previous_stack leaves /opt/comms alone), and a key set that is
# there is a key the owner already gave: it is not asked for again.
LLM_KEY_SETS_VAL=""
LLM_KEEP_EXISTING=0

# The comms env path, derived from the registry exactly as setup_comms and
# `aivis update` derive it: next to the comms checkout, outside it.
comms_env_path() {
    local r
    for r in "${AIVIS_SERVICES[@]}"; do
        if [ "$(svc_field "$r" 1)" = "comms" ]; then
            echo "$(dirname "$(svc_field "$r" 3)")/.env"
            return 0
        fi
    done
    return 1
}

# The HTTP code OpenRouter answers for this key on its key-info route
# (000 when there was no answer). The key goes to curl on stdin (-K -),
# never in argv, where every process listing on the box would show it.
openrouter_key_probe() {
    local key="$1"
    printf 'header = "Authorization: Bearer %s"\n' "$key" | curl -s -o /dev/null \
        -w '%{http_code}' --max-time 15 -K - "${OPENROUTER_BASE}/key" || true
}

# Required unless already set. Sets LLM_KEY_SETS_VAL, or LLM_KEEP_EXISTING=1.
prompt_llm() {
    local comms_env existing key code model models

    comms_env=$(comms_env_path || true)
    if [ -n "$comms_env" ] && [ -f "$comms_env" ]; then
        existing=$(grep -E '^LLM_KEY_SETS=' "$comms_env" | tail -n 1 | cut -d= -f2- || true)
        existing="${existing#\'}"
        existing="${existing%\'}"
        if [ -n "$existing" ]; then
            LLM_KEEP_EXISTING=1
            success "  Model key: already set in $comms_env (LLM_KEY_SETS) -- kept, not asked again"
            return 0
        fi
    fi

    while true; do
        # -s: the key is not echoed.
        read -rsp "  OpenRouter API key (not shown while typing): " key < /dev/tty
        echo ""
        if [ -z "$key" ]; then
            warn "  The OpenRouter key is required -- comms does not start without it. Try again."
            continue
        fi
        if ! [[ "$key" =~ ^[A-Za-z0-9_-]+$ ]]; then
            warn "  The key may hold only letters, digits, _ and -. Try again."
            continue
        fi
        log "  Verifying the key with OpenRouter..."
        code=$(openrouter_key_probe "$key")
        if [ "$code" = "200" ]; then
            success "  OpenRouter accepted the key"
            break
        fi
        if [ "$code" = "000" ]; then
            warn "  OpenRouter is unreachable from this server. Try again."
        else
            warn "  OpenRouter refused the key (HTTP ${code}). Try again."
        fi
    done

    log "  Fetching OpenRouter's model list..."
    models=$(curl -s --max-time 30 "${OPENROUTER_BASE}/models" || true)
    while true; do
        read -rp "  Model for support translation (as OpenRouter names it, e.g. vendor/model): " model < /dev/tty
        if [ -z "$model" ]; then
            warn "  The model is required. Try again."
            continue
        fi
        if ! [[ "$model" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9._:-]+$ ]]; then
            warn "  A model id is vendor/model: letters, digits and . _ : - only. Try again."
            continue
        fi
        # comms refuses to start on a free route outside development
        # (its INTEGRATION.md section 11, `key_set`).
        if [[ "$model" == *:free ]]; then
            warn "  '$model' is a free route; comms refuses those outside development. Try again."
            continue
        fi
        if [ -z "$models" ]; then
            warn "  OpenRouter's model list could not be read; '$model' is taken unchecked."
        elif ! echo "$models" | grep -Fq "\"id\":\"${model}\"" \
            && ! echo "$models" | grep -Fq "\"id\": \"${model}\""; then
            warn "  OpenRouter has no model '$model'. Try again."
            continue
        fi
        break
    done

    # The key set comms reads (INTEGRATION.md section 11): one set,
    # `llm.text`, through the gateway. Every value in it is drawn from the
    # whitelists above, so the JSON needs no escaping and holds no quote
    # of the kind that wraps it in the env file.
    LLM_KEY_SETS_VAL="{\"llm.text\": {\"endpoint\": \"${OPENROUTER_BASE}\", \"key\": \"${key}\", \"model\": \"${model}\", \"gateway\": true}}"
    success "  Model for support translation: $model"
}

# The website sign-in through Telegram (H45) -- OPTIONAL, both keys or
# neither: app/core/config.py refuses to start with only one. ENTER at the
# client ID skips the sign-in (no Telegram button on the login screens); it
# can be switched on later with `aivis telegram-login set`. The secret is not
# echoed. The values come from BotFather: the bot -> Login widget -> Switch
# to OpenID Connect Login, with the return address printed below.
#
# Optional. Sets TELEGRAM_LOGIN_CLIENT_ID_VAL and TELEGRAM_LOGIN_CLIENT_SECRET_VAL
# (both empty when skipped).
tg_login_value_ok() {
    [[ "$1" =~ ^[^[:space:]\"\'\\\$\`#]+$ ]]
}

prompt_telegram_login() {
    local client_id secret
    TELEGRAM_LOGIN_CLIENT_ID_VAL=""
    TELEGRAM_LOGIN_CLIENT_SECRET_VAL=""
    log "  Website sign-in through Telegram (optional; ENTER skips it)."
    log "  Return address to register in BotFather: https://${FRONTEND_DOMAIN}/app/auth/telegram/return"
    while true; do
        read -rp "  Telegram login client ID [ENTER = skip]: " client_id < /dev/tty
        if [ -z "$client_id" ]; then
            success "  Website sign-in through Telegram: skipped (aivis telegram-login set switches it on later)"
            return 0
        fi
        if tg_login_value_ok "$client_id"; then
            break
        fi
        warn "  The client ID may not hold a space, quote, \\, \$, \` or #. Try again."
    done
    while true; do
        read -rsp "  Telegram login client secret (not shown while typing): " secret < /dev/tty
        echo ""
        if tg_login_value_ok "$secret"; then
            break
        fi
        warn "  The secret is required once the client ID is given, and may not hold a space, quote, \\, \$, \` or #. Try again."
    done
    TELEGRAM_LOGIN_CLIENT_ID_VAL="$client_id"
    TELEGRAM_LOGIN_CLIENT_SECRET_VAL="$secret"
    success "  Website sign-in through Telegram: both keys taken"
}

echo ""
log "Enter secrets (all required, except the optional Telegram website sign-in at the end):"
echo ""
prompt_telegram_bot
prompt_mailgun
prompt_llm
prompt_support_language
prompt_telegram_login

# Storage root key -- ENTER keeps the random values generated above by
# gen_short_id / gen_password, and is the recommended answer. Typing a
# value is for restoring one specific known credential. There is no
# storage console on this box (H32): the root key is used only by the
# storage server and by storage-init, never typed into a browser.
echo ""
log "Storage root key (RustFS). ENTER is RECOMMENDED on both: it keeps an"
log "independently generated random value."
prompt_value STORAGE_ROOT_KEY_VAL "Storage root access key" 3 "$STORAGE_ROOT_KEY_VAL"
prompt_value STORAGE_ROOT_SECRET_VAL "Storage root secret key" 8 "$STORAGE_ROOT_SECRET_VAL"
echo ""

# Write atomically via temp file -- if interrupted, .env is never half-written.
cat > "${ENV_FILE}.tmp" << ENV_TEMPLATE
# =============================================================================
# AIVIS.ONE Backend -- Environment (generated by install_aivis.sh)
# Generated: $(date -u +"%Y-%m-%d %H:%M:%S UTC")
# =============================================================================

# -- Application --
APP_ENV=production
LOG_LEVEL=INFO
CORS_ORIGINS=https://${FRONTEND_DOMAIN}
# Base of every absolute link the backend emails out (password reset,
# document letters). Built from FRONTEND_DOMAIN -- the one place the site
# address is stated -- and nowhere else; no trailing slash. The cabinet
# lives under /app/, so the base carries it: links come out as
# https://<domain>/app/password-reset/confirm?... (CORS_ORIGINS above is an
# origin and has no path.)
FRONTEND_BASE_URL=https://${FRONTEND_DOMAIN}/app

# -- Database --
DATABASE_URL=postgresql+asyncpg://aivis:${DB_PASS}@postgres:5432/aivis
POSTGRES_DB=aivis
POSTGRES_USER=aivis
POSTGRES_PASSWORD=${DB_PASS}

# -- Redis --
REDIS_PASSWORD=${REDIS_PASS}
REDIS_URL=redis://:${REDIS_PASS}@redis:6379/0

# -- Object storage (RustFS, S3-compatible) --
# Root key -- consumed by the RustFS server (docker-compose, under its own
# variable names) and by storage-init bootstrap only. Backend MUST use the
# service account below, never root.
RUSTFS_ACCESS_KEY=${STORAGE_ROOT_KEY_VAL}
RUSTFS_SECRET_KEY=${STORAGE_ROOT_SECRET_VAL}
# Backend service account (created by storage-init).
STORAGE_ACCESS_KEY=${STORAGE_ACCESS_KEY_VAL}
STORAGE_SECRET_KEY=${STORAGE_SECRET_KEY_VAL}
# Endpoint as seen from inside the docker network -- every operation.
STORAGE_ENDPOINT=http://storage:9000
# Address download links are SIGNED for -- the public site that forwards
# to the storage with the Host header unchanged. Built from FILES_DOMAIN.
STORAGE_PUBLIC_URL=https://${FILES_DOMAIN}
STORAGE_BUCKET=aivis-attachments
STORAGE_REGION=us-east-1
# Presigned URL TTL: 15 min for auth flow, 24h for public flow.
STORAGE_PRESIGNED_TTL_AUTH=900
STORAGE_PRESIGNED_TTL_PUBLIC=86400
# Hard limit on uploaded file size (MB). Mirrored in nginx client_max_body_size.
STORAGE_MAX_FILE_SIZE_MB=100

# -- Auth --
SECRET_KEY=${SECRET}
SESSION_TTL_DAYS=30
MAX_CONCURRENT_SESSIONS=5

# -- Telegram --
TELEGRAM_BOT_TOKEN=${TELEGRAM_BOT_TOKEN_VAL}
# Derived from the token by the installer (Telegram getMe), never typed.
# The backend reads it for the letters' support link
# (core/email_vars.py). It lives here because backend/.env is the SINGLE
# source the comms hand-over reads from: comms builds every deep-link
# button from it, and a value invented in two places is a value that can
# disagree with itself.
TELEGRAM_BOT_URL=${TELEGRAM_BOT_URL_VAL}
# The webhook's secret_token: the backend refuses a /telegram/webhook call
# whose X-Telegram-Bot-Api-Secret-Token header differs. Registered with
# Telegram by the setWebhook step at the end of the install.
TELEGRAM_WEBHOOK_SECRET=${TELEGRAM_WEBHOOK_SECRET_VAL}
# Website sign-in through Telegram (H45, OpenID Connect): both or neither
# (app/core/config.py refuses one). Empty = no Telegram button on the
# website. Changed later with `aivis telegram-login set|clear`.
TELEGRAM_LOGIN_CLIENT_ID=${TELEGRAM_LOGIN_CLIENT_ID_VAL}
TELEGRAM_LOGIN_CLIENT_SECRET=${TELEGRAM_LOGIN_CLIENT_SECRET_VAL}

# -- Telegram Auth Security --
AUTH_RATE_LIMIT_MAX_REQUESTS=5
AUTH_RATE_LIMIT_WINDOW_SECONDS=60
AUTH_INIT_DATA_TTL_SECONDS=300
AUTH_CLOCK_SKEW_SECONDS=60

# -- Email (HAND-OVER ONLY -- the backend reads none of these) --
# The product does not send email. comms does, and these four values are
# the source deliver_comms_email reads to write its four EMAIL_* keys
# into the comms env. Same arrangement as TELEGRAM_BOT_URL: written
# here, consumed by the hand-over, ignored by app/core/config.py.
#
# MAILGUN_API_URL is where the REGION is stated -- found out by
# prompt_mailgun for the key above, never written as a literal; the
# hand-over derives eu/us from it rather than repeating the fact.
#
# The six SMTP_* variables that used to sit here are gone with the local
# MTA (this installer no longer installs Postfix, and removes it if it
# finds one). SMTP_FROM_EMAIL is a historical NAME for the sender
# address; deliver_comms_email maps it to comms' EMAIL_FROM_ADDRESS.
SMTP_FROM_EMAIL=${MAIL_FROM}
MAILGUN_API_KEY=${MAILGUN_API_KEY_VAL}
MAILGUN_DOMAIN=${MAIL_DOMAIN}
MAILGUN_API_URL=${MAILGUN_API_URL_VAL}

# -- Crypto payments service (H7) --
# Rendered EMPTY here. The service issues these values on its own
# install pass (deploy contract, section 9 of the payments TOR), and its
# hand-over -- driven by setup_payments below -- writes them into this
# file together with PAYMENTS_WEBHOOK_SECRET, then setup_payments
# verifies all three are non-empty.
#
# CRYPTO_NETWORKS was rendered here with the value TRC20,ERC20,BEP20,PoS
# and had to go, not for tidiness: a rendered .env overrides the
# application default, so leaving this line would have re-imposed the
# old network names on every fresh install and made every invoice
# creation fail with network_not_supported -- while the repository
# looked correct.
PAYMENTS_API_URL=
PAYMENTS_SERVICE_TOKEN=

# -- Support (H39 P-129) --
# The one language support staff read and write; asked by the installer,
# no default (app/core/config.py refuses to start without it).
SUPPORT_LANGUAGE=${SUPPORT_LANGUAGE_VAL}

# -- Installments --
INSTALLMENT_DEFAULT_DAYS=7
INSTALLMENT_WORKER_HOUR=3

# -- Agent --
AGENT_APPLICATION_COOLDOWN_DAYS=30
ENV_TEMPLATE

mv "${ENV_FILE}.tmp" "$ENV_FILE"
success ".env generated (random secrets + the values entered above)"

chmod 600 "$ENV_FILE"
success ".env secured (chmod 600)"

# ==============================================================================
# NGINX CONFIGURATION
# ==============================================================================

section "Nginx Configuration"

# API (backend).
#
# client_max_body_size 100M -- mirrors STORAGE_MAX_FILE_SIZE_MB hard limit
# (see Refactor 2 §1.6). Multipart attachment upload endpoint
# `POST /api/v1/staff/companies/{id}/attachments` arrives in a later
# iteration; setting the limit now means we don't have to come back and
# reload nginx when the endpoint goes live.
# Templates now live in scripts/aivis-manage.sh (`nginx render`) -- this
# call runs the exact same rendering code the operator uses later to push
# template changes, not a copy of it.
rm -f /etc/nginx/sites-enabled/default
# The apex block serves the company site from disk and includes the headers
# generated from its build, so the site is built and published BEFORE the
# block is rendered (`aivis site`, scripts/aivis-manage.sh).
"$INSTALL_BASE/repo/scripts/aivis-manage.sh" site build \
    || error "The company site did not build (see above) -- stopping before nginx is configured."
"$INSTALL_BASE/repo/scripts/aivis-manage.sh" site publish \
    || error "The company site could not be published (see above) -- stopping before nginx is configured."
"$INSTALL_BASE/repo/scripts/aivis-manage.sh" nginx render api frontend

# ==============================================================================
# SSL (Let's Encrypt)
# ==============================================================================

section "SSL Certificates"

# --cert-name pins the lineage to the API host's name. A box installed before
# the cabinet moved from app.<domain> to /app/ holds a lineage of that name
# that also covers app.<domain>; with the
# name given, certbot REPLACES that domain list with this one instead of
# stopping on the mismatch (--non-interactive), so the old host leaves the
# certificate. A fresh box simply gets a lineage of that name.
certbot --nginx \
    --cert-name "$API_DOMAIN" \
    -d "$API_DOMAIN" \
    -d "$FRONTEND_DOMAIN" \
    $CERTBOT_STAGING_FLAG \
    --non-interactive \
    --agree-tos \
    --email "$CERTBOT_EMAIL" \
    --redirect || warn "SSL setup failed. Run manually: certbot --nginx"

# Auto-renewal cron
RENEWAL_JOB="0 3 * * * certbot renew --quiet && systemctl reload nginx"
CURRENT_CRON=$(crontab -l 2>/dev/null || true)
if ! echo "$CURRENT_CRON" | grep -qF "$RENEWAL_JOB"; then
    (echo "$CURRENT_CRON"; echo "$RENEWAL_JOB") | crontab - || true
fi
success "SSL auto-renewal cron set (3 AM daily)"

# ==============================================================================
# NO LOCAL MAIL TRANSFER AGENT ON THIS HOST
# ==============================================================================
#
# THIS IS A STATEMENT ABOUT THE DESIRED STATE OF THE MACHINE, NOT A
# MIGRATION STEP. The host is supposed to have no MTA of its own, and
# this section is where that is asserted -- read it that way in a year,
# not as a transitional crutch someone forgot to delete.
#
# WHY IT IS HERE AND NOT JUST "THE INSTALL LINES ARE GONE". This section
# used to install Postfix + OpenDKIM (send-only relay on port 25, DKIM
# milter over a unix socket, postfix added to the opendkim group, both
# units enabled), and the product's own email module used it as one of
# two delivery paths. Both the module and the second path are gone: mail
# leaves the product through the comms notification service, which talks
# to Mailgun's HTTP API and needs no local relay.
#
# Deleting install lines does not uninstall anything. There was no
# removing operation anywhere in scripts/ -- no apt-get remove, no
# systemctl disable, no ufw delete -- and this box is REINSTALLED rather
# than recreated: the existing-installation branch near the top of this
# script drops containers, volumes and the checkout, and touches no host
# package. Postfix would survive that and keep listening on 25.
#
# IDEMPOTENT, AND SILENT ON A CLEAN MACHINE. Every step below is guarded
# by "is this actually present", so a host that never had an MTA does
# nothing here and prints one line. Nothing in this section may abort
# the run: a machine that refuses to give up its mail packages is a
# problem to look at, not a reason to fail an install.

section "Local Mail Transfer Agent"

log "Asserting: this host runs no local MTA..."

MTA_CHANGED=0

# -- 1. Stop and disable the units, if they exist at all ---------------
# `list-unit-files` and not `is-active`: the unit may be installed but
# dead, in which case there is still something to disable.
for unit in postfix opendkim; do
    if systemctl list-unit-files "${unit}.service" 2>/dev/null | grep -q "^${unit}.service"; then
        systemctl stop "$unit" > /dev/null 2>&1 || warn "Could not stop ${unit} (continuing)."
        systemctl disable "$unit" > /dev/null 2>&1 || warn "Could not disable ${unit} (continuing)."
        success "  ${unit}: stopped and disabled"
        MTA_CHANGED=1
    fi
done

# -- 2. Remove the packages, if installed ------------------------------
# --purge, so the configuration this script used to write does not stay
# behind to describe a relay that no longer exists. dpkg-query decides
# what is installed; apt-get on an absent package is a no-op but a noisy
# one, and "remove nothing" should print nothing.
MTA_PACKAGES=""
for pkg in postfix opendkim opendkim-tools mailutils; do
    if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "install ok installed"; then
        MTA_PACKAGES="$MTA_PACKAGES $pkg"
    fi
done
if [ -n "$MTA_PACKAGES" ]; then
    # shellcheck disable=SC2086
    if DEBIAN_FRONTEND=noninteractive apt-get purge -y $MTA_PACKAGES > /dev/null 2>&1; then
        success "  packages purged:$MTA_PACKAGES"
    else
        warn "  could not purge:$MTA_PACKAGES -- check by hand (apt-get purge$MTA_PACKAGES)."
    fi
    DEBIAN_FRONTEND=noninteractive apt-get autoremove -y > /dev/null 2>&1 || true
    MTA_CHANGED=1
fi

# -- 3. Withdraw the firewall opening ----------------------------------
# The rule this deletes is the one the Docker-network section used to
# add ("Docker SMTP to Postfix"). `ufw delete` on an absent rule exits
# non-zero and says so, which is the normal state on a clean machine --
# hence the guard rather than `|| true`, so a real failure is still
# visible.
if command -v ufw &> /dev/null; then
    if ufw status 2>/dev/null | grep -q "Docker SMTP to Postfix"; then
        if ufw delete allow from 172.16.0.0/12 to any port 25 proto tcp > /dev/null 2>&1; then
            success "  firewall: port 25 opening removed"
        else
            warn "  could not remove the port 25 rule -- check: ufw status numbered"
        fi
        MTA_CHANGED=1
    fi
fi

if [ "$MTA_CHANGED" -eq 0 ]; then
    success "No local MTA on this host (nothing to remove)"
else
    success "Local MTA removed -- mail leaves this product through comms only"
    # The DKIM keys under /etc/opendkim and the selector's DNS TXT record
    # are now orphans. Neither is code and neither is removed here:
    # deleting key material and editing DNS are owner decisions, and a
    # dangling TXT record signs nothing.
    warn "Leftovers to clean by hand (not this script's business):"
    warn "  -- /etc/opendkim/keys/${MAIL_DOMAIN} (key material)"
    warn "  -- the aivis._domainkey.${MAIL_DOMAIN} TXT record in DNS"
fi

# ==============================================================================
# PUBLIC STORAGE SITE (files.<domain> -> RustFS S3 API, H32 P-121)
# ==============================================================================
#
# Browsers open the presigned links the backend signs for this host. The
# site proxies 127.0.0.1:9000 (the storage's S3 port, published on the
# loopback only) with the Host header unchanged, so the SigV4 signature
# verifies. There is no storage console and no basic-auth: the links carry
# their own signature.
#
# Rendered by scripts/aivis-manage.sh (`nginx render files`) -- the same
# code the operator uses later -- from STORAGE_PUBLIC_URL in backend/.env,
# which is written above. The storage itself starts in the Docker Stack
# section below; until then the site answers 502, which certbot does not
# care about (it answers the ACME challenge itself).
# ==============================================================================

section "Public storage site"

"$INSTALL_BASE/repo/scripts/aivis-manage.sh" nginx render files

certbot --nginx \
    -d "$FILES_DOMAIN" \
    $CERTBOT_STAGING_FLAG \
    --non-interactive \
    --agree-tos \
    --email "$CERTBOT_EMAIL" \
    --redirect || warn "SSL setup for $FILES_DOMAIN failed. Run manually: certbot --nginx -d $FILES_DOMAIN"

success "SSL configured for $FILES_DOMAIN"

# ==============================================================================
# START DOCKER STACK
# ==============================================================================

# ==============================================================================
# NARROW ENV PROJECTIONS
# ==============================================================================
# postgres/redis read backend/.env.db and storage/storage-init read
# backend/.env.storage instead of the full backend/.env, so a compromise
# there no longer exposes the application's payment, telegram, session and
# comms-service secrets. Runs BEFORE any `docker compose` invocation --
# compose fails outright on a missing env_file, and it parses the whole
# file, so every compose command from here on depends on both existing.

# shellcheck source=/dev/null
source "$INSTALL_BASE/repo/scripts/env-render.sh"

if ! write_db_env "$INSTALL_BASE/repo/backend/.env" "$INSTALL_BASE/repo/backend/.env.db"; then
    error "Could not write backend/.env.db -- postgres/redis would start without their credentials."
fi
success "backend/.env.db written (narrow db env for postgres/redis)"

if ! write_storage_env "$INSTALL_BASE/repo/backend/.env" "$INSTALL_BASE/repo/backend/.env.storage"; then
    error "Could not write backend/.env.storage -- object storage would start on empty root credentials."
fi
success "backend/.env.storage written (narrow env for storage/storage-init)"

# ==============================================================================
# SHARED DOCKER NETWORK
# ==============================================================================
# aivis and comms are separate stacks joined by ONE external network;
# compose requires it to EXIST before either `up`. Idempotent, and
# comms-deploy.sh carries the same guard on its side -- either may win the
# race, the result is identical. Runs before setup_comms AND before the
# product stack: both join it.

SHARED_NETWORK="aivis-shared"

ensure_shared_network() {
    if docker network inspect "$SHARED_NETWORK" > /dev/null 2>&1; then
        success "Docker network '$SHARED_NETWORK' already exists"
        return 0
    fi
    if ! docker network create "$SHARED_NETWORK" > /dev/null; then
        error "Failed to create docker network '$SHARED_NETWORK'"
    fi
    success "Docker network '$SHARED_NETWORK' created"
}

ensure_shared_network

# ==============================================================================
# COMMS STACK (orchestration only)
# ==============================================================================
section "Comms Stack"

# This installer does NOT deploy comms itself: it clones the comms repo
# and calls the deploy CLI that ships INSIDE it. comms/deploy/ is the
# single source of the comms deploy mechanics -- nothing of it is
# duplicated here, and the path and branch come from the registry rather
# than from constants in this file.
#
# TOKEN SEAM -- the documented two-pass flow from comms/deploy/INTEGRATION.md:
#   pass 1:  mints comms secrets, seeds its generic smoke profile and
#            brings the comms stack up (PRODUCT_ENV_PATH is empty on a
#            fresh install, so the COMMS_* block is only printed);
#   knob:    PRODUCT_ENV_PATH=<aivis backend .env> is written into
#            /opt/comms/.env. Per-product CONFIG, not deploy logic;
#   pass 2:  install re-runs (idempotent: secrets and profile are
#            guarded, `up -d --build` is a cached no-op) and the hand-over
#            upserts COMMS_SERVICE_TOKEN / COMMS_API_URL / COMMS_REDIS_URL
#            into backend/.env.
# PRODUCT_ENV_PATH can NOT be passed as a process variable: the CLI
# SOURCES /opt/comms/.env, which overrides the environment. Hence two passes.
#
# Placed immediately before the product stack on purpose: aivis then
# starts with COMMS_* already in its env_file -- no backend restart -- and
# a comms failure stops the install before anything product-side is up.

# Read one KEY's value out of an env file. `grep`, deliberately not
# `source`: these files carry secrets and operator input, and sourcing
# executes whatever a value happens to look like.
read_env_value() {
    local file="$1" key="$2"
    [ -f "$file" ] || return 1
    # `tail -n 1`, not `grep -m1`: an env file resolves a repeated key to
    # the LAST assignment, exactly as a shell would. First-match would
    # hand the caller a stale value nothing else on the box agrees with.
    grep -E "^${key}=" "$file" 2>/dev/null | tail -n 1 | cut -d= -f2-
}

# Idempotent KEY=VALUE write into an env file: update in place when the
# key exists, append when it does not.
upsert_env_var() {
    local file="$1" key="$2" value="$3"
    if grep -q "^${key}=" "$file"; then
        if ! sed -i "s|^${key}=.*|${key}=${value}|" "$file"; then
            error "Failed to update ${key} in ${file}"
        fi
    else
        if ! printf '%s=%s\n' "$key" "$value" >> "$file"; then
            error "Failed to append ${key} to ${file}"
        fi
    fi
}

# Gate on every value we push into ANOTHER stack's env file.
#
# WHITELIST, not blacklist: we deliver exactly four shapes -- a bot
# token, a hostname-bearing URL, an absolute path and a bare email
# address -- and this set covers them with room to spare, so the
# guarantee is structural instead of a list of characters someone
# remembered to ban.
#
# '@' is in the set for the sender address (EMAIL_FROM_ADDRESS). It is
# not a shell metacharacter and not the sed delimiter used below, so it
# adds no way out of either mechanism this guard protects. The
# DISPLAY-NAME form comms also accepts ("Name <addr>") is deliberately
# NOT admitted here: it needs a space and angle brackets, and this
# installer never produces one -- it delivers what its own .env
# generation wrote, which is a bare address.
#
# What it actually catches: a NEWLINE in an operator-supplied value. The
# comms CLI *sources* its env file, so one newline in a delivered value
# writes an extra KEY=VALUE line into a file that is then executed as
# shell assignments. `[[ =~ ]]` and not `grep -Eq '^...$'` for exactly
# that reason -- grep anchors PER LINE and would pass a multi-line value
# whose every line is clean. Bash anchors the whole string. The '|' in
# the rejected set matters too: it is the sed delimiter in upsert_env_var
# above.
validate_deliverable() {
    local key="$1" value="$2"
    if [ -z "$value" ]; then
        error "Refusing to deliver an empty value for $key."
    fi
    if ! [[ "$value" =~ $ENV_SAFE_RE ]]; then
        error "Refusing to deliver $key: value contains characters outside the allowed set [A-Za-z0-9:._@/-] (spaces, quotes, \$, backticks, '|' and newlines are rejected -- they would break the env file the comms CLI sources)."
    fi
}

# The product profile reaches comms by BIND, not by a copy: PROFILE_DIR
# points straight at comms-profile/ inside the checkout cloned above.
# Consequences, all wanted -- `aivis update` pulls the repo and the new
# dictionary is already on the path comms reads, with no second copy to
# keep in step.
#
# comms-deploy.sh needs no change for this: its own seed step only fills
# an EMPTY directory, and this one is never empty -- it carries the
# profile from git.
#
# NOTE, and this is where aivis differs from the donor: only types.yaml is
# required. The donor installer also demands a templates/ directory; that
# is the donor's rule, not the comms loader's. The loader treats a missing
# templates/ as an empty template set and starts normally -- verified in
# its body -- and aivis has no product notification types to write
# templates for until the emitters land.
deliver_comms_profile() {
    local comms_env="$1"
    local profile_dir="$INSTALL_BASE/repo/comms-profile"

    # Fail FAST and by name. Without this the failure still happens --
    # comms-app refuses to start without a valid profile -- but it arrives
    # as an opaque container health timeout minutes later, with the real
    # cause buried in another stack's logs.
    if [ ! -d "$profile_dir" ]; then
        error "Product profile not found at $profile_dir. The aivis checkout must carry comms-profile/types.yaml -- comms will not start without a valid profile."
    fi
    if [ ! -s "$profile_dir/types.yaml" ]; then
        error "Profile at $profile_dir has no (or an empty) types.yaml. comms validates the profile at startup and refuses to boot without the built-in chat types."
    fi

    validate_deliverable "PROFILE_DIR" "$profile_dir"
    upsert_env_var "$comms_env" "PROFILE_DIR" "$profile_dir"
    success "PROFILE_DIR=$profile_dir (bind: comms reads the profile from the aivis checkout)"
}

# The bot credentials reach comms from the ONE place they were ever
# entered: this installer's own prompt.
#
# NO CHANNEL MODE ANY MORE. comms decided a channel by CHANNELS_MODE
# once; since its 2.0.0 the verdict comes from the key set alone --
# empty means the channel does not exist on that deploy, full means it
# is live, PARTIAL refuses startup.
#
# Both values are read back OUT of backend/.env rather than taken from
# shell variables: byte-equality with what aivis itself uses becomes a
# property of the code rather than a coincidence of two formulas staying
# in step.
#
# NO "NOT DELIVERED" PATH. backend/.env is written only after the token
# was verified with Telegram and the URL derived from it (ask first,
# write once, in the Environment Configuration section), so both values
# are always there. validate_deliverable refuses an empty value with a
# hard stop -- if that ever fires, the writer above is broken, and a
# quiet "skipped" would hide it.
deliver_comms_telegram() {
    local comms_env="$1" aivis_env="$2"
    local token url

    token=$(read_env_value "$aivis_env" "TELEGRAM_BOT_TOKEN" || true)
    url=$(read_env_value "$aivis_env" "TELEGRAM_BOT_URL" || true)

    # Both or neither: the URL carries the username Telegram answered with
    # for THAT token, so moving one without the other is meaningless. And
    # comms validates BOTH at startup -- it refuses to boot on an empty
    # bot URL, because every deep-link button is built from it.
    validate_deliverable "TELEGRAM_BOT_TOKEN" "$token"
    validate_deliverable "TELEGRAM_BOT_URL" "$url"

    upsert_env_var "$comms_env" "TELEGRAM_BOT_TOKEN" "$token"
    upsert_env_var "$comms_env" "TELEGRAM_BOT_URL" "$url"
    success "Telegram credentials delivered to comms (channel: live)"
}

# The four Mailgun values reach comms the same way the bot token does:
# read back OUT of backend/.env and delivered all together.
#
# WHY ALL OR NOTHING, and why there is no "nothing" either. comms counts
# three DECIDING keys for this channel (API key, domain, sender). A
# PARTIAL set does not disable the channel -- it REFUSES STARTUP of the
# whole comms service. An EMPTY set does too, on this product: the
# profile (comms-profile/types.yaml) routes four types to email, and the
# comms profile loader refuses a route into a channel with no keys. So
# every path short of a full set is "no comms at all", and the only
# acceptable outcome here is a full delivery or a hard stop. The API key
# is a required prompt verified against Mailgun, the API URL is the region
# that prompt found, domain and sender derive from the apex asked for at
# the start (Deployment Addresses) -- all four
# are always in backend/.env.
#
# THE REGION IS DERIVED, NOT SPELLED OUT. It is already stated once, in
# MAILGUN_API_URL, which is what the product's .env carries. A literal
# "eu" here would be a SECOND place recording one fact, and the two would
# part company -- silently, because comms would then sign requests against
# the wrong provider base address. An
# unrecognised URL leaves the region empty, which validate_deliverable
# stops on, rather than a guess: comms treats an unknown region as a
# startup refusal, and its default (eu) is only correct by accident on a
# deploy that spelled out a US endpoint.
deliver_comms_email() {
    local comms_env="$1" aivis_env="$2"
    local api_key domain sender api_url region

    api_key=$(read_env_value "$aivis_env" "MAILGUN_API_KEY" || true)
    domain=$(read_env_value "$aivis_env" "MAILGUN_DOMAIN" || true)
    sender=$(read_env_value "$aivis_env" "SMTP_FROM_EMAIL" || true)
    api_url=$(read_env_value "$aivis_env" "MAILGUN_API_URL" || true)

    # Closed set, mirroring comms (EMAIL_REGIONS in its
    # app/core/channels.py). Matched on the HOST portion and not with a
    # loose substring: a path or query containing "eu." must not decide a
    # region.
    region=""
    case "${api_url:-}" in
        https://api.eu.mailgun.net|https://api.eu.mailgun.net/*) region="eu" ;;
        https://api.mailgun.net|https://api.mailgun.net/*)       region="us" ;;
    esac

    validate_deliverable "EMAIL_MAILGUN_API_KEY" "$api_key"
    validate_deliverable "EMAIL_MAILGUN_DOMAIN" "$domain"
    validate_deliverable "EMAIL_FROM_ADDRESS" "$sender"
    validate_deliverable "EMAIL_MAILGUN_REGION" "$region"

    upsert_env_var "$comms_env" "EMAIL_MAILGUN_API_KEY" "$api_key"
    upsert_env_var "$comms_env" "EMAIL_MAILGUN_DOMAIN" "$domain"
    upsert_env_var "$comms_env" "EMAIL_FROM_ADDRESS" "$sender"
    upsert_env_var "$comms_env" "EMAIL_MAILGUN_REGION" "$region"
    success "Mailgun credentials delivered to comms (channel: live, region: $region)"
}

# The model key reaches comms from the ONE place it was entered: this
# installer's prompt (prompt_llm). It is written as comms reads it --
# LLM_KEY_SETS, one JSON object -- in SINGLE quotes: the comms CLI
# `source`s its env file and compose reads it as an env_file, and both
# take a single-quoted value literally. validate_deliverable is not used
# for it: its whitelist exists for the shapes the other deliveries carry,
# and a JSON object is not one of them. The pieces of this one were
# whitelisted at the prompt instead, so the value holds no single quote,
# no newline, and no character the sed of upsert_env_var would read.
#
# Kept as it is when it was already there (prompt_llm, LLM_KEEP_EXISTING).
# The key is never printed.
deliver_comms_llm() {
    local comms_env="$1"

    if [ "$LLM_KEEP_EXISTING" = "1" ]; then
        success "LLM_KEY_SETS already in $comms_env -- kept"
        return 0
    fi
    if [ -z "$LLM_KEY_SETS_VAL" ]; then
        error "No model key to deliver -- prompt_llm did not run. comms would refuse to start on the product profile without LLM_KEY_SETS."
    fi
    case "$LLM_KEY_SETS_VAL" in
        *"'"*|*$'\n'*|*"&"*|*"|"*)
            error "Refusing to deliver LLM_KEY_SETS: the value carries a character the env file cannot hold."
            ;;
    esac
    upsert_env_var "$comms_env" "LLM_KEY_SETS" "'${LLM_KEY_SETS_VAL}'"
    success "Model key set llm.text delivered to comms (LLM_KEY_SETS)"
}

# comms closes a thread itself after THREAD_AUTO_CLOSE_DAYS of silence
# (comms default 30; deploy/INTEGRATION.md). aivis turns that OFF (H40):
# a support ticket's status is the product's (support_tickets, five
# statuses, of which comms knows only open/resolved), and comms' own
# close would move a thread behind the ticket's back -- with a notice to
# the person. And an operator's reopen writes no message, so with
# auto-close on, a ticket reopened after a quiet month would be closed
# again by comms' next pass. Product policy, so it is ours to deliver.
#
# Written on every install, the same value: there is no answer to keep.
deliver_comms_thread_policy() {
    local comms_env="$1"

    upsert_env_var "$comms_env" "THREAD_AUTO_CLOSE_DAYS" "0"
    success "THREAD_AUTO_CLOSE_DAYS=0 delivered to comms (support tickets own their status)"
}

setup_comms() {
    log "Setting up the comms stack (orchestrated)..."

    # Path, branch and repo slug all come from the registry -- the same
    # file `aivis update` reads, so the install and every later update can
    # never disagree about what this server tracks.
    local record comms_dir comms_branch comms_slug comms_lifecycle
    record=""
    local r
    for r in "${AIVIS_SERVICES[@]}"; do
        [ "$(svc_field "$r" 1)" = "comms" ] && record="$r" && break
    done
    if [ -z "$record" ]; then
        error "No 'comms' record in scripts/services.conf -- nothing to orchestrate."
    fi
    comms_slug=$(svc_field "$record" 2)
    comms_dir=$(svc_field "$record" 3)
    comms_branch=$(svc_branch "$(svc_field "$record" 4)" comms) || exit 1
    comms_lifecycle=$(svc_field "$record" 5)

    local comms_deploy="$comms_dir/$comms_lifecycle"
    local aivis_env="$INSTALL_BASE/repo/backend/.env"
    # A service's env sits NEXT TO its checkout, outside it, so that a
    # `git pull` in the checkout can never touch secrets. Derived from the
    # registry's path rather than written out again here -- the update
    # cycle derives it exactly the same way, and a second spelling of the
    # same location is a second thing to keep in step.
    local comms_env
    comms_env="$(dirname "$comms_dir")/.env"

    # -- 1. Clone the comms repo through its own read-only deploy key -----
    if [ -d "$comms_dir" ]; then
        warn "comms checkout already present at $comms_dir -- reusing it"
    else
        mkdir -p "$(dirname "$comms_dir")"
        if ! git clone -b "$comms_branch" "git@github.com-comms:${comms_slug}.git" "$comms_dir"; then
            error "Failed to clone $comms_slug (branch: $comms_branch)"
        fi
        success "comms cloned to $comms_dir (branch: $comms_branch)"
    fi

    if [ ! -f "$comms_deploy" ]; then
        error "comms deploy CLI not found at $comms_deploy -- does branch '$comms_branch' carry deploy/?"
    fi

    # -- 2. Pass 1: mint secrets, seed the smoke profile, bring the stack up
    # Every failure below is a HARD abort: a "successful" install that
    # brought up aivis without a linked comms would be hidden breakage.
    log "comms-deploy install, pass 1 (secrets + profile + bring-up)..."
    if ! bash "$comms_deploy" install; then
        error "comms-deploy.sh install (pass 1) FAILED. Logs: bash $comms_deploy logs"
    fi

    # -- 3. Point the token hand-over at the aivis backend .env -----------
    if [ ! -f "$comms_env" ]; then
        error "$comms_env not found after pass 1 -- the comms install did not mint its env, so there is nowhere to write the seam."
    fi
    validate_deliverable "PRODUCT_ENV_PATH" "$aivis_env"
    upsert_env_var "$comms_env" "PRODUCT_ENV_PATH" "$aivis_env"
    success "PRODUCT_ENV_PATH=$aivis_env written into $comms_env"

    # -- 3b. Deliver the product profile and the bot credentials ----------
    # Deliberately done from THIS side and not by teaching comms-deploy.sh
    # about products: comms is one deploy body for several products, and
    # everything product-specific -- which profile, which bot -- is ours to
    # supply. comms stays agnostic; this installer is the only artifact
    # that knows about aivis.
    deliver_comms_profile "$comms_env"
    deliver_comms_telegram "$comms_env" "$aivis_env"
    deliver_comms_email "$comms_env" "$aivis_env"
    # H39: before pass 2 starts comms on the product profile, which names
    # the key set -- without it comms does not start.
    deliver_comms_llm "$comms_env"
    # H40: comms must not close support threads on its own schedule.
    deliver_comms_thread_policy "$comms_env"

    # -- 4. Pass 2: idempotent re-run -- executes the hand-over -----------
    log "comms-deploy install, pass 2 (COMMS_* hand-over into backend/.env)..."
    if ! bash "$comms_deploy" install; then
        error "comms-deploy.sh install (pass 2) FAILED."
    fi

    # -- 5. Verify the seam actually closed -------------------------------
    # The hand-over deliberately degrades to PRINTING the block when its
    # target is unusable, and returns SUCCESS while doing so. Fine for a
    # manual flow; for orchestration that is a silent failure -- aivis
    # would start unlinked while this installer reports success. So: every
    # key present AND non-empty, or the install dies here. `.+` is the
    # whole point of the pattern; `^KEY=` alone would pass an empty value.
    local key
    for key in COMMS_SERVICE_TOKEN COMMS_API_URL COMMS_REDIS_URL; do
        if ! grep -Eq "^${key}=.+" "$aivis_env"; then
            error "$key missing (or empty) in $aivis_env after the hand-over. The token seam did not close -- aivis would start unlinked."
        fi
    done
    success "COMMS_* variables verified in $aivis_env"

    # Channel state is not re-checked here: both delivery functions above
    # either deliver a full key set or stop the install, and what can
    # actually be verified about a channel is its state in the channel
    # map of comms' own GET /health -- a question for `aivis
    # email-status` (scripts/aivis-manage.sh), not for a variable this
    # script wrote itself.
    success "comms stack is up and linked (profile: $INSTALL_BASE/repo/comms-profile)"
}

setup_comms

# ==============================================================================
# PAYMENTS -- the second orchestrated third-party stack
# ==============================================================================
#
# Same shape as setup_comms above, on purpose: registry record -> clone ->
# pass 1 -> deliver what only this side knows -> pass 2 -> verify the seam.
# Written out rather than folded together with setup_comms: the two differ in
# what they deliver and in what "pass 1 succeeded" means, and a single
# parameterised body would carry both sets of differences as flags.
#
# THREE DIFFERENCES FROM THE COMMS FLOW, all forced by the subject:
#
#   1. Pass 1 ASKS the operator for five values -- three wallet addresses and
#      two explorer API keys. They are external facts no script can invent, and
#      a placeholder in a wallet address is an address a human sends money to.
#      This is what makes the payments part of the install interactive.
#
#   2. Pass 1 does NOT bring the payments stack up, and that is success rather
#      than failure. The payments service treats its product webhook URL as
#      mandatory and refuses to boot without one; on pass 1 nobody knows it
#      yet. The stack comes up on pass 2, after the delivery below.
#
#   3. TWO values are delivered instead of one. comms needs only
#      PRODUCT_ENV_PATH; payments also needs the URL of OUR receiver, because
#      nothing in the payments repository is allowed to know an aivis path.
# ==============================================================================

# The path of our webhook receiver, on the shared docker network.
#
# CONTRACT WITH THE PRODUCT SIDE: the receiver lives at this exact path, on the
# existing payments router, and declares NO user authentication -- the caller
# is a service holding a shared secret, not a logged-in user. Change either and
# deliveries land on 404, which payments reports as a retry and then, hours
# later, as a permanently failed event with no automatic replay.
#
# Port 8000 is the port INSIDE the container, deliberately not $APP_PORT: that
# one is the host-side publication (127.0.0.1:8000:8000) and means nothing on
# aivis-shared.
PAYMENTS_WEBHOOK_PATH="/api/v1/payments/webhook"
PAYMENTS_PRODUCT_URL="http://aivis-app:8000${PAYMENTS_WEBHOOK_PATH}"

setup_payments() {
    log "Setting up the payments stack (orchestrated)..."

    local record payments_dir payments_branch payments_slug payments_lifecycle
    record=""
    local r
    for r in "${AIVIS_SERVICES[@]}"; do
        [ "$(svc_field "$r" 1)" = "payments" ] && record="$r" && break
    done
    if [ -z "$record" ]; then
        error "No 'payments' record in scripts/services.conf -- nothing to orchestrate."
    fi
    payments_slug=$(svc_field "$record" 2)
    payments_dir=$(svc_field "$record" 3)
    payments_branch=$(svc_branch "$(svc_field "$record" 4)" payments) || exit 1
    payments_lifecycle=$(svc_field "$record" 5)

    local payments_deploy="$payments_dir/$payments_lifecycle"
    local aivis_env="$INSTALL_BASE/repo/backend/.env"
    # Same derivation as comms: the env sits NEXT TO the checkout, outside it,
    # so a `git pull` there can never touch secrets.
    local payments_env
    payments_env="$(dirname "$payments_dir")/.env"

    # -- 1. Clone through its own read-only deploy key --------------------
    if [ -d "$payments_dir" ]; then
        warn "payments checkout already present at $payments_dir -- reusing it"
    else
        mkdir -p "$(dirname "$payments_dir")"
        if ! git clone -b "$payments_branch" "git@github.com-payments:${payments_slug}.git" "$payments_dir"; then
            error "Failed to clone $payments_slug (branch: $payments_branch)"
        fi
        success "payments cloned to $payments_dir (branch: $payments_branch)"
    fi

    if [ ! -f "$payments_deploy" ]; then
        error "payments deploy CLI not found at $payments_deploy -- does branch '$payments_branch' carry deploy/?"
    fi

    # -- 2. Pass 1: network, mint secrets, ASK for wallets and keys -------
    log "payments-deploy install, pass 1 (secrets + operator input)..."
    warn "payments will now ask for three wallet addresses and two explorer API keys."
    if ! bash "$payments_deploy" install; then
        error "payments-deploy.sh install (pass 1) FAILED. Logs: bash $payments_deploy logs"
    fi

    # -- 3. Deliver the two values only this side knows -------------------
    if [ ! -f "$payments_env" ]; then
        error "$payments_env not found after pass 1 -- the payments install did not mint its env, so there is nowhere to write the seam."
    fi
    validate_deliverable "PRODUCT_ENV_PATH" "$aivis_env"
    upsert_env_var "$payments_env" "PRODUCT_ENV_PATH" "$aivis_env"
    validate_deliverable "PRODUCT_WEBHOOK_URL" "$PAYMENTS_PRODUCT_URL"
    upsert_env_var "$payments_env" "PRODUCT_WEBHOOK_URL" "$PAYMENTS_PRODUCT_URL"
    success "PRODUCT_ENV_PATH and PRODUCT_WEBHOOK_URL written into $payments_env"

    # -- 4. Pass 2: hand-over, then the stack comes up --------------------
    log "payments-deploy install, pass 2 (PAYMENTS_* hand-over + bring-up)..."
    if ! bash "$payments_deploy" install; then
        error "payments-deploy.sh install (pass 2) FAILED."
    fi

    # -- 5. Verify the seam actually closed -------------------------------
    # Same reason as comms: the hand-over degrades to PRINTING its block when
    # the target is unusable and still returns success, which for orchestration
    # is silent failure. `.+` is the whole point -- `^KEY=` alone passes an
    # empty value.
    #
    # Here the consequence is sharper than "unlinked". The product config
    # refuses to start with PAYMENTS_API_URL set but PAYMENTS_SERVICE_TOKEN
    # missing, or the other way round, so a half-written seam is not a degraded
    # product -- it is a product that does not come up at all, discovered on
    # the next restart instead of here.
    local key
    for key in PAYMENTS_SERVICE_TOKEN PAYMENTS_API_URL PAYMENTS_WEBHOOK_SECRET; do
        if ! grep -Eq "^${key}=.+" "$aivis_env"; then
            error "$key missing (or empty) in $aivis_env after the hand-over. The payments seam did not close -- with a partial seam aivis does not start at all, because its config refuses the URL and the token separately."
        fi
    done
    success "PAYMENTS_* variables verified in $aivis_env"
    success "payments stack is up and linked (webhook receiver: $PAYMENTS_PRODUCT_URL)"
}

setup_payments

section "Docker Stack"

cd "$INSTALL_BASE/repo"

# THE SAME ORDER AS `aivis update` (scripts/aivis-manage.sh, update_product):
# backend image -> backend + infra up -> ... -> frontend types regenerated
# from the running backend -> frontend image built WITH those types -> up.
# The frontend is NOT built here. It used to be -- one `docker compose
# build` for every image, before any backend ran -- so it compiled against
# the generated.ts committed in the checkout, and any API type newer than
# that file broke the build (observed on a clean install of 6cf3578:
# types.ts imported AttachmentDownloadURLResponse, which only the running
# backend's schema had). `up -d` names its services for the same reason,
# and leaves storage-init to the blocking run below.
log "Building backend image (this may take a few minutes)..."
docker builder prune -f > /dev/null 2>&1 || true
docker compose build app 2>&1 || { error "Backend image build failed. Check output above."; }
docker compose up -d app postgres redis storage 2>&1 || { error "Docker compose up failed. Check output above."; }
log "Waiting for app to be healthy..."

HEALTH_URL="http://127.0.0.1:${APP_PORT}/ready"
for i in $(seq 1 24); do
    if curl -sf "$HEALTH_URL" > /dev/null 2>&1; then
        success "App is healthy"
        break
    fi
    if [ "$i" = "24" ]; then
        warn "App did not respond within 120s. Check: docker compose logs app"
    fi
    echo -n "."
    sleep 5
done
echo ""

# ------------------------------------------------------------------------------
# storage-init, BLOCKING, and its exit code checked -- the same step
# `aivis update` runs. `up -d` above started it detached, which tells us
# nothing; the buckets and the backend's key must exist before the
# template objects are uploaded below.
# ------------------------------------------------------------------------------
log "Ensuring storage buckets and service account (storage-init)..."
docker compose up storage-init 2>&1
STORAGE_INIT_CODE=$(docker inspect -f '{{.State.ExitCode}}' aivis-storage-init 2>/dev/null || echo "missing")
if [ "$STORAGE_INIT_CODE" != "0" ]; then
    error "storage-init did not complete (exit code: '$STORAGE_INIT_CODE'). Check: docker compose logs storage-init"
fi
success "Storage buckets and service account ready"

# Run Alembic migrations
log "Running database migrations..."
docker compose exec -T app python -m alembic upgrade head
success "Migrations applied"

# Seed Platform user
log "Seeding Platform user..."
docker compose exec -T app python scripts/seed_platform.py
success "Platform user seeded"

# Seed legal documents from frontend/public/legal/*.html (bind-mounted at /legal)
log "Seeding legal documents..."
docker compose exec -T app python scripts/seed_documents.py
success "Legal documents seeded"

# T-72: THE INSTALL NO LONGER SEEDS DEMO DATA. Two blocks stood here --
# the demo storefront and the four well-known test logins -- and both are
# gone along with the scripts behind them. An install now produces
# bootstrap and nothing else: the Platform user, the legal documents and
# (below) the platform default templates.
#
# Demo data is a deliberate act with its own command, `aivis seed`, which
# carries the contour guard that used to live inside one of the deleted
# scripts. See the NEXT STEPS at the end of this file.

# ------------------------------------------------------------------------------
# Refactor 2 iter 2.3: seed platform default templates (R2 §1.4 + §4.9).
#
# Two-step bootstrap:
#   1. scripts.platform_template_objects upload copies
#      backend/scripts/templates/_default/ -> _platform/templates/:
#      4 kinds x 4 languages = 16 folders (template.html + logo /
#      signature / stamp PNG placeholders) into the storage.
#   2. seed_platform_templates.py inserts one active row per (kind, language)
#      into company_document_templates with company_id IS NULL. Idempotent --
#      a re-install with previously-seeded rows is a no-op.
#
# Order matters: (1) puts files in the storage; (2) creates DB rows that point
# at those files. Reverse order would leave the DB pointing at empty
# storage and the renderer 500ing on the first render attempt.
#
# Runs after the Platform user is in the DB (seed_platform_templates.py
# needs it for system-actor audit attribution).
# ------------------------------------------------------------------------------

# THROUGH app, LIKE `aivis update`. The upload used to run mc on the host;
# with mc gone (H32: MinIO's client is no longer distributed) the app
# container -- which ships the same files in its image and holds the
# storage credentials -- is the one path, and the module it runs is the
# product's own upload_object.
log "Seeding platform default templates to storage..."
docker compose exec -T app python -m scripts.platform_template_objects upload \
    || error "Template upload to storage failed -- stopping before the DB rows are created"

# COUNT WHAT LANDED, BEFORE CREATING THE ROWS THAT POINT AT IT.
#
# An upload can exit 0 having copied the wrong NUMBER of files -- an empty
# or half-populated _default/, a source layout that moved -- and the seed
# below would then write sixteen rows pointing into empty storage. The
# check is the module's own (64 objects, 16 template.html), the same one
# `aivis update` runs: one copy, see the module's header.
log "Verifying template objects landed in storage..."
docker compose exec -T app python -m scripts.platform_template_objects check \
    || error "Template upload incomplete (counts above). Check: aivis logs storage, then re-run the install."

log "Seeding platform default templates to DB..."
docker compose exec -T app python -m scripts.seed_platform_templates
success "Platform default templates seeded"

# ------------------------------------------------------------------------------
# Frontend types, then the frontend -- through `aivis gen-types --commit`,
# the same two functions `aivis update` runs (generate_frontend_types +
# commit_generated_types in scripts/aivis-manage.sh). On drift the
# regenerated generated.ts is committed as aivis-bot and pushed, exactly as
# an update would: left uncommitted, it would make the first `aivis update`
# on this box stop and ask whether to discard local changes.
# ------------------------------------------------------------------------------
log "Regenerating frontend types from the running backend..."
"$INSTALL_BASE/repo/scripts/aivis-manage.sh" gen-types --commit \
    || error "Frontend type generation failed (see above) -- stopping before the frontend is built."

log "Building frontend image with the fresh types..."
# Through the management script, the one place that hands the image this
# server's addresses (build_frontend_image): API_DOMAIN from aivis.conf,
# STORAGE_PUBLIC_URL from backend/.env, both written above.
"$INSTALL_BASE/repo/scripts/aivis-manage.sh" frontend build 2>&1 || { error "Frontend image build failed. Check output above."; }
docker compose up -d frontend 2>&1 || { error "Frontend start failed. Check output above."; }
success "Frontend built and started"

# ------------------------------------------------------------------------------
# The bot's webhook, ONE setWebhook call: Telegram sends the bot's updates
# (the /start welcome) to the backend and echoes the secret_token in the
# X-Telegram-Bot-Api-Secret-Token header, which the backend checks. Only
# `message` updates are asked for. A failure is a warning, not a stop: the
# cabinet works without the welcome, and the call can be repeated by hand.
# ------------------------------------------------------------------------------
log "Registering the bot's webhook (setWebhook)..."
set_webhook=$(curl -s --max-time 15 -X POST \
    "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN_VAL}/setWebhook" \
    --data-urlencode "url=https://${API_DOMAIN}/api/v1/telegram/webhook" \
    --data-urlencode "secret_token=${TELEGRAM_WEBHOOK_SECRET_VAL}" \
    --data-urlencode 'allowed_updates=["message"]' || true)
if echo "$set_webhook" | grep -q '"ok":true'; then
    success "Bot webhook registered: https://${API_DOMAIN}/api/v1/telegram/webhook"
else
    warn "Telegram did not accept setWebhook: ${set_webhook:-<no answer>}"
    warn "The /start welcome will not arrive until it is set; the cabinet is unaffected."
fi

# ==============================================================================
# MANAGEMENT COMMAND
# ==============================================================================
#
# The management logic itself lives in scripts/aivis-manage.sh, tracked in
# the repo (chmod +x'd and configured right after the clone, above -- the
# Nginx Configuration section needed it runnable before we got here). What
# gets installed here is the entry point: a thin shim written once, and a
# symlink to it that is never rewritten again. Two files rather than one,
# so that /usr/local/bin/aivis itself never needs touching after this line
# -- a reinstall that fails partway through past this point still leaves a
# working command, because there is nothing left here to finish writing.

section "Management Command"

mkdir -p "$INSTALL_BASE/scripts"

cat > "$INSTALL_BASE/scripts/manage.sh" << SHIM_EOF
#!/bin/bash
# aivis management shim -- do not hand-edit the logic here.
# The real script is scripts/aivis-manage.sh, tracked in the repo; it
# updates with \`aivis update\` like any other file. This file only execs it.
exec "$INSTALL_BASE/repo/scripts/aivis-manage.sh" "\$@"
SHIM_EOF
chmod +x "$INSTALL_BASE/scripts/manage.sh"

ln -sf "$INSTALL_BASE/scripts/manage.sh" /usr/local/bin/aivis
success "Management command installed (use 'aivis' command)"

# ==============================================================================
# BACKUP CRON
# ==============================================================================

section "Backup Cron"

(crontab -l 2>/dev/null; echo "0 4 * * * /usr/local/bin/aivis backup >> /var/log/aivis-backup.log 2>&1") \
    | sort -u | crontab -
success "Backup cron: 4 AM daily, 7-day rotation"

# ==============================================================================
# DONE
# ==============================================================================

echo ""
echo -e "${GREEN}${BOLD}"
echo "╔══════════════════════════════════════════════════╗"
echo "║         AIVIS.ONE Installation Complete!         ║"
echo "╚══════════════════════════════════════════════════╝"
echo -e "${NC}"
echo -e "API:           ${CYAN}https://${API_DOMAIN}/health${NC}"
echo -e "Site:          ${CYAN}https://${FRONTEND_DOMAIN}/${NC}"
echo -e "Cabinet:       ${CYAN}https://${FRONTEND_DOMAIN}/app/${NC}  (/login redirects there)"
echo -e "Files:         ${CYAN}https://${FILES_DOMAIN}/health${NC}  (public storage site)"
echo ""
echo -e "Management: ${CYAN}aivis status | aivis logs | aivis update | aivis storage stats${NC}"
echo ""
echo -e "${YELLOW}NEXT STEPS:${NC}"
echo "1. Check the mail channel: aivis email-status"
echo "2. Make the first admin: register on the site, confirm the address,"
echo "   then: aivis bootstrap-admin <your email>"
echo "3. Demo data, if this is a stand and not a real box:"
echo "   -- aivis seed                          (needs the admin from step 2)"
echo "   -- aivis seed --list                    (available profiles)"
echo "   The install seeds NO demo data at all; this is the only way in."
echo ""
