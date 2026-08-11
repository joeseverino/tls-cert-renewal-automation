#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$SCRIPT_DIR/config.env"
CF_INI=""

USAGE="Usage: $(basename "$0") [plan | check | dry-run | verify | ssl-status | deploy | run]

  plan        — render the derived non-secret issuance and consumer topology
  check       — test config, local dependencies, Cloudflare token, and each configured deploy target
  dry-run     — full certbot dry run against staging; no real cert issued (needs sudo)
  verify      — check the public/edge TLS cert on each configured verify domain
  ssl-status  — show public/edge TLS status, plus the cPanel origin inventory when configured
  deploy      — push the already-issued cert to the configured targets, no reissue
  run         — issue/renew cert, then deploy to the configured targets; default (needs sudo)

Deploy targets (configure either or both in config.env):
  cPanel/UAPI — set SSH_HOST + CPANEL_DOMAINS
  Caddy VPS   — set VPS_HOST (+ VPS_CERT_DIR, VPS_VERIFY_DOMAIN)
  NPM API     — set NPM_URL + NPM_CERTIFICATE_ID + NPM credentials
"

CMD="${1:-run}"

# ── Helpers ───────────────────────────────────────────────────────────────────

ok()   { echo "  ✓ $*"; }
fail() { echo "  ✗ $*"; }
warn() { echo "  ! $*"; }

cleanup() {
  [[ -n "${CF_INI:-}" && -f "$CF_INI" ]] && rm -f "$CF_INI"
}

# ssh/scp must run as the real user even when the script runs under sudo —
# host aliases and keys live in the user's ~/.ssh/config, not root's.
as_user() {
  if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" ]]; then
    sudo -u "$SUDO_USER" "$@"
  else
    "$@"
  fi
}

# Read a root-owned cert file whether or not the script was invoked with sudo.
read_cert_file() {
  local src="$1" dest="$2"

  if [[ -r "$src" ]]; then
    cat "$src" > "$dest"
  else
    sudo cat "$src" | tee "$dest" >/dev/null
  fi
}

require_root() {
  [[ $EUID -eq 0 ]] || {
    echo "ERROR: certbot needs root — rerun with: sudo $(basename "$0") $CMD" >&2
    exit 1
  }
}

# ── Config ────────────────────────────────────────────────────────────────────

load_config() {
  [[ -f "$CONFIG_FILE" ]] || {
    echo "ERROR: $CONFIG_FILE not found. Copy config.env.example → config.env." >&2
    exit 1
  }

  # shellcheck source=config.env
  source "$CONFIG_FILE"

  if [[ -n "${HQ_RESOURCE_FILE:-}" ]]; then
    load_hq_resource "$HQ_RESOURCE_FILE"
  fi

  : "${CERTBOT_EMAIL:?Set CERTBOT_EMAIL in config.env}"
  : "${CERT_NAME:?Set CERT_NAME in config.env}"
  : "${CERTBOT_DOMAINS:?Set CERTBOT_DOMAINS in config.env}"
  : "${CLOUDFLARE_API_TOKEN:?Set CLOUDFLARE_API_TOKEN in config.env}"
  : "${VERIFY_DOMAINS:?Set VERIFY_DOMAINS in config.env}"

  # Deploy targets are pluggable — any combination may be configured.
  CPANEL_ENABLED=false
  [[ -n "${SSH_HOST:-}" && -n "${CPANEL_DOMAINS:-}" ]] && CPANEL_ENABLED=true

  VPS_ENABLED=false
  [[ -n "${VPS_HOST:-}" ]] && VPS_ENABLED=true
  VPS_CERT_DIR="${VPS_CERT_DIR:-/opt/apps/caddy/certs}"

  NPM_ENABLED=false
  if [[ -n "${NPM_URL:-}" || -n "${NPM_CERTIFICATE_ID:-}" ]]; then
    if [[ "$CMD" == "check" || "$CMD" == "deploy" || "$CMD" == "run" ]]; then
      : "${NPM_URL:?Set NPM_URL when enabling the NPM target}"
      : "${NPM_CERTIFICATE_ID:?Set NPM_CERTIFICATE_ID when enabling the NPM target}"
      : "${NPM_EMAIL:?Inject NPM_EMAIL when enabling the NPM target}"
      : "${NPM_PASSWORD:?Inject NPM_PASSWORD when enabling the NPM target}"
    fi
    NPM_URL="${NPM_URL%/}"
    [[ "$NPM_URL" == */api ]] || NPM_URL="$NPM_URL/api"
    NPM_ENABLED=true
  fi

  CERT_LIVE="/etc/letsencrypt/live/$CERT_NAME"

  CERTBOT_FLAGS=()
  for domain in $CERTBOT_DOMAINS; do
    CERTBOT_FLAGS+=(-d "$domain")
  done

  CF_INI="$(mktemp /tmp/cloudflare-XXXXXX.ini)"
  chmod 600 "$CF_INI"
  printf 'dns_cloudflare_api_token = %s\n' "$CLOUDFLARE_API_TOKEN" > "$CF_INI"

  trap cleanup EXIT
}

load_hq_resource() {
  local manifest="$1"
  command -v jq >/dev/null || {
    echo "ERROR: jq is required when HQ_RESOURCE_FILE is configured." >&2
    exit 1
  }
  [[ -r "$manifest" ]] || {
    echo "ERROR: HQ resource contract is not readable: $manifest" >&2
    exit 1
  }
  [[ "$(jq -r '.schema_version' "$manifest")" == "1" ]] || {
    echo "ERROR: unsupported HQ resource schema version." >&2
    exit 1
  }
  [[ "$(jq -r '.resource.kind' "$manifest")" == "tls.certificate" ]] || {
    echo "ERROR: HQ resource must be kind tls.certificate." >&2
    exit 1
  }
  [[ "$(jq -r '.resource.enabled' "$manifest")" == "true" ]] || {
    echo "ERROR: HQ certificate resource is disabled." >&2
    exit 1
  }

  CERT_NAME="$(jq -r '.resource.spec.certificate_name' "$manifest")"
  CERTBOT_DOMAINS="$(jq -r '.resource.spec.domains | join(" ")' "$manifest")"
  VERIFY_DOMAINS="$(
    jq -r '[.resource.spec.consumers[].verify_domains[]] | unique | join(" ")' "$manifest"
  )"

  SSH_HOST="$(
    jq -r '[.resource.spec.consumers[] | select(.kind == "cpanel")][0].connection_ref // ""' "$manifest"
  )"
  CPANEL_DOMAINS="$(
    jq -r '[.resource.spec.consumers[] | select(.kind == "cpanel")][0].install_domains // [] | join(" ")' "$manifest"
  )"
  VPS_HOST="$(
    jq -r '[.resource.spec.consumers[] | select(.kind == "caddy")][0].connection_ref // ""' "$manifest"
  )"
  VPS_CERT_DIR="$(
    jq -r '[.resource.spec.consumers[] | select(.kind == "caddy")][0].certificate_directory // ""' "$manifest"
  )"
  VPS_VERIFY_DOMAIN="$(
    jq -r '[.resource.spec.consumers[] | select(.kind == "caddy")][0].verify_domains[0] // ""' "$manifest"
  )"
  NPM_CERTIFICATE_ID="$(
    jq -r '[.resource.spec.consumers[] | select(.kind == "npm")][0].certificate_id // ""' "$manifest"
  )"
  NPM_CONNECTION_REF="$(
    jq -r '[.resource.spec.consumers[] | select(.kind == "npm")][0].connection_ref // ""' "$manifest"
  )"
  NPM_VERIFY_DOMAINS="$(
    jq -r '[.resource.spec.consumers[] | select(.kind == "npm")][0].verify_domains // [] | join(" ")' "$manifest"
  )"
}

# ── Shared certificate helpers ────────────────────────────────────────────────

parse_cert_expiry_epoch() {
  local expiry="$1"

  date -j -f "%b %d %T %Y %Z" "$expiry" +%s 2>/dev/null \
    || date -d "$expiry" +%s 2>/dev/null
}

local_cert_expiry() {
  local tmp expiry
  tmp="$(mktemp)"
  read_cert_file "$CERT_LIVE/fullchain.pem" "$tmp"
  expiry="$(openssl x509 -in "$tmp" -noout -enddate | cut -d= -f2)"
  rm -f "$tmp"
  echo "$expiry"
}

print_public_tls_status() {
  local heading="${1:---- Public edge TLS status ---}"

  echo "$heading"
  echo "    Note: if a domain is proxied through Cloudflare, this shows the Cloudflare edge certificate."
  echo "          Hosts served directly by the origin show the Let's Encrypt origin cert."

  local domain pem cert_pem subject issuer expiry expiry_epoch now_epoch days_left sans status_label

  for domain in $VERIFY_DOMAINS; do
    echo ""
    echo "  $domain:"

    if ! pem="$(echo | openssl s_client -connect "$domain:443" -servername "$domain" -showcerts 2>/dev/null)"; then
      fail "could not connect to $domain:443"
      continue
    fi

    cert_pem="$(
      echo "$pem" | awk '
        /-----BEGIN CERTIFICATE-----/ { in_cert=1 }
        in_cert { print }
        /-----END CERTIFICATE-----/ { exit }
      '
    )"

    if [[ -z "$cert_pem" ]]; then
      fail "could not extract leaf certificate"
      continue
    fi

    subject="$(echo "$cert_pem" | openssl x509 -noout -subject 2>/dev/null | sed 's/^subject=//')"
    issuer="$(echo "$cert_pem" | openssl x509 -noout -issuer 2>/dev/null | sed 's/^issuer=//')"
    expiry="$(echo "$cert_pem" | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)"
    sans="$(
      echo "$cert_pem" | openssl x509 -noout -text 2>/dev/null \
        | grep -A1 'Subject Alternative Name' \
        | tail -1 \
        | xargs
    )"

    if [[ -z "$expiry" ]]; then
      fail "could not read certificate expiry"
      continue
    fi

    expiry_epoch="$(parse_cert_expiry_epoch "$expiry" || true)"

    if [[ -z "$expiry_epoch" ]]; then
      fail "could not parse expiry date: $expiry"
      continue
    fi

    now_epoch="$(date +%s)"
    days_left=$(( (expiry_epoch - now_epoch) / 86400 ))

    if (( days_left < 0 )); then
      status_label="✗ EXPIRED"
    elif (( days_left < 15 )); then
      status_label="! EXPIRING SOON"
    else
      status_label="✓ VALID"
    fi

    echo "    Status:     $status_label"
    echo "    Days left:  $days_left"
    echo "    Expires:    $expiry"
    echo "    Subject:    $subject"
    echo "    Issuer:     $issuer"
    echo "    SANs:       ${sans:-unknown}"
  done
}

# ── Deploy target: cPanel via UAPI ────────────────────────────────────────────

cpanel_install_cert() {
  local domain="$1"
  echo "  Installing $domain ..."

  local tmpdir cert_public_key key_public_key result
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "$tmpdir"; cleanup' EXIT
  read_cert_file "$CERT_LIVE/cert.pem" "$tmpdir/cert.pem"
  read_cert_file "$CERT_LIVE/privkey.pem" "$tmpdir/privkey.pem"
  read_cert_file "$CERT_LIVE/chain.pem" "$tmpdir/chain.pem"

  cert_public_key="$(
    openssl x509 -in "$tmpdir/cert.pem" -pubkey -noout \
      | openssl pkey -pubin -outform DER 2>/dev/null \
      | openssl dgst -sha256
  )"
  key_public_key="$(
    openssl pkey -in "$tmpdir/privkey.pem" -pubout -outform DER 2>/dev/null \
      | openssl dgst -sha256
  )"
  if [[ -z "$cert_public_key" || "$cert_public_key" != "$key_public_key" ]]; then
    rm -rf "$tmpdir"
    trap cleanup EXIT
    fail "$domain — local certificate and private key do not match"
    return 1
  fi

  result="$(
    jq -n \
      --arg domain "$domain" \
      --rawfile cert "$tmpdir/cert.pem" \
      --rawfile key "$tmpdir/privkey.pem" \
      --rawfile cabundle "$tmpdir/chain.pem" \
      '{domain:$domain,cert:$cert,key:$key,cabundle:$cabundle}' \
      | as_user ssh "$SSH_HOST" \
          'uapi --input=json --output=json SSL install_ssl'
  )"
  rm -rf "$tmpdir"
  trap cleanup EXIT

  python3 - "$domain" "$result" <<'PY'
import json
import sys

domain = sys.argv[1]
raw = sys.argv[2].strip()

try:
    payload = json.loads(raw)
except json.JSONDecodeError:
    print(f"  ✗ {domain} — could not parse UAPI install response")
    print(raw)
    sys.exit(1)

result = payload.get("result", payload)

if result.get("status") == 1:
    print(f"  ✓ {domain} — installed")
    sys.exit(0)

print(f"  ✗ {domain} — cPanel UAPI error")

for key in ("errors", "messages", "warnings", "metadata"):
    value = result.get(key)
    if value:
        print(f"    {key}: {value}")

sys.exit(1)
PY
}

print_cpanel_inventory() {
  echo ""
  echo "--- cPanel origin SSL inventory ---"

  if ! as_user ssh "$SSH_HOST" 'command -v uapi' &>/dev/null; then
    fail "uapi not found on remote"
    return 1
  fi

  echo ""
  echo "  Installed SSL hosts:"

  local installed_hosts_json
  installed_hosts_json="$(as_user ssh "$SSH_HOST" 'uapi --output=json SSL installed_hosts 2>/dev/null' || true)"

  python3 - "$installed_hosts_json" <<'PY'
import json
import sys

raw = sys.argv[1].strip()

if not raw:
    print("    No output from UAPI installed_hosts.")
    sys.exit(0)

try:
    payload = json.loads(raw)
except json.JSONDecodeError:
    print("    Could not parse installed_hosts JSON output.")
    print(raw)
    sys.exit(0)

result = payload.get("result", payload)

if result.get("status") != 1:
    print("    UAPI installed_hosts returned an error.")
    for key in ("errors", "messages", "warnings", "metadata"):
        value = result.get(key)
        if value:
            print(f"    {key}: {value}")
    sys.exit(0)

data = result.get("data", [])

if not data:
    print("    No installed SSL hosts returned.")
    sys.exit(0)

for item in data:
    domain = (
        item.get("domain")
        or item.get("servername")
        or item.get("host")
        or item.get("vhost_name")
        or "unknown-domain"
    )
    print(f"    - {domain}")
PY

  echo ""
  echo "  Stored SSL certificates:"

  local certs_json
  certs_json="$(as_user ssh "$SSH_HOST" 'uapi --output=json SSL list_certs 2>/dev/null' || true)"

  python3 - "$certs_json" <<'PY'
import json
import sys
from datetime import datetime, timezone

raw = sys.argv[1].strip()

if not raw:
    print("    No output from UAPI list_certs.")
    sys.exit(0)

try:
    payload = json.loads(raw)
except json.JSONDecodeError:
    print("    Could not parse list_certs JSON output.")
    print(raw)
    sys.exit(0)

result = payload.get("result", payload)

if result.get("status") != 1:
    print("    UAPI list_certs returned an error.")
    for key in ("errors", "messages", "warnings", "metadata"):
        value = result.get(key)
        if value:
            print(f"    {key}: {value}")
    sys.exit(0)

data = result.get("data", [])

if not data:
    print("    No stored SSL certificates returned.")
    sys.exit(0)

def fmt_epoch(value):
    if value in (None, "", "unknown"):
        return "unknown", None

    try:
        epoch = int(value)
        dt = datetime.fromtimestamp(epoch, tz=timezone.utc)
        days_left = (dt - datetime.now(timezone.utc)).days
        return dt.strftime("%Y-%m-%d %H:%M:%S UTC"), days_left
    except (TypeError, ValueError, OSError):
        return str(value), None

for cert in data:
    common_name = cert.get("subject.commonName", "unknown CN")
    issuer_org = cert.get("issuer.organizationName", "")
    issuer_cn = cert.get("issuer.commonName", "")
    issuer = " ".join(part for part in (issuer_org, issuer_cn) if part) or "unknown issuer"

    not_after, days_left = fmt_epoch(cert.get("not_after"))
    not_before, _ = fmt_epoch(cert.get("not_before"))

    domains = cert.get("domains", [])
    friendly_name = cert.get("friendly_name", "")

    validation_type = cert.get("validation_type", "unknown")
    key_algorithm = cert.get("key_algorithm", "unknown")
    signature_algorithm = cert.get("signature_algorithm", "unknown")

    if days_left is None:
        status = "UNKNOWN"
    elif days_left < 0:
        status = "EXPIRED"
    elif days_left < 15:
        status = "EXPIRING SOON"
    else:
        status = "VALID"

    print(f"    - {common_name}")
    print(f"      status:      {status}")
    if days_left is not None:
        print(f"      days left:   {days_left}")
    print(f"      issuer:      {issuer}")
    print(f"      valid from:  {not_before}")
    print(f"      expires:     {not_after}")
    print(f"      validation:  {validation_type}")
    print(f"      key:         {key_algorithm}")
    print(f"      signature:   {signature_algorithm}")

    if domains:
        print("      domains:")
        for domain in domains:
            print(f"        - {domain}")
    elif friendly_name:
        print(f"      domains:     {friendly_name}")
PY
}

# ── Deploy target: Caddy VPS ──────────────────────────────────────────────────

deploy_vps() {
  local deployed_expiry="$1"

  echo "==> Deploying cert to VPS ($VPS_HOST) ..."

  # The script runs as root to read Certbot's lineage, while SSH must run as
  # the real operator for host aliases and keys. Stream across that boundary;
  # a root-owned mktemp directory is intentionally not traversable by the
  # downgraded SSH process.
  read_cert_file "$CERT_LIVE/fullchain.pem" /dev/stdout \
    | as_user ssh "$VPS_HOST" \
        'umask 077; cat > /tmp/severino-hq-fullchain.pem'
  read_cert_file "$CERT_LIVE/privkey.pem" /dev/stdout \
    | as_user ssh "$VPS_HOST" \
        'umask 077; cat > /tmp/severino-hq-privkey.pem'

  # --force: a plain reload no-ops when the Caddyfile text is unchanged and
  # never re-reads cert files that changed underneath it.
  as_user ssh "$VPS_HOST" "
    sudo mv /tmp/severino-hq-fullchain.pem ${VPS_CERT_DIR}/fullchain.pem
    sudo mv /tmp/severino-hq-privkey.pem ${VPS_CERT_DIR}/privkey.pem
    sudo chmod 644 ${VPS_CERT_DIR}/fullchain.pem
    sudo chmod 600 ${VPS_CERT_DIR}/privkey.pem
    sudo docker exec caddy caddy reload --config /etc/caddy/Caddyfile --force
  "

  ok "cert deployed and Caddy reloaded"

  if [[ -n "${VPS_VERIFY_DOMAIN:-}" ]]; then
    echo ""
    echo "==> Verifying $VPS_VERIFY_DOMAIN serves the renewed cert ..."

    local live_expiry
    live_expiry="$(
      echo | openssl s_client -connect "$VPS_VERIFY_DOMAIN:443" -servername "$VPS_VERIFY_DOMAIN" 2>/dev/null \
        | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2
    )"

    if [[ -z "$live_expiry" ]]; then
      fail "could not read live cert from $VPS_VERIFY_DOMAIN"
      return 1
    fi

    if [[ "$live_expiry" == "$deployed_expiry" ]]; then
      ok "$VPS_VERIFY_DOMAIN now serving the deployed cert (expires: $live_expiry)"
    else
      fail "$VPS_VERIFY_DOMAIN still serving a different cert (live: $live_expiry, deployed: $deployed_expiry)"
      return 1
    fi
  fi
}

# ── Deploy target: Nginx Proxy Manager API ───────────────────────────────────

npm_token() {
  jq -nc --arg identity "$NPM_EMAIL" --arg secret "$NPM_PASSWORD" \
    '{identity:$identity,secret:$secret}' \
    | curl -fsS "${NPM_URL%/}/tokens" \
        -H "Content-Type: application/json" \
        -H "Accept: application/json" \
        --data @- \
    | jq -er '.token'
}

live_cert_fingerprint() {
  local domain="$1"
  echo | openssl s_client \
    -connect "$domain:443" \
    -servername "$domain" 2>/dev/null \
    | openssl x509 -noout -fingerprint -sha256 2>/dev/null \
    | cut -d= -f2
}

deploy_npm() {
  local token tmpdir expected_fingerprint domain live_fingerprint
  echo "==> Deploying cert to Nginx Proxy Manager ..."

  token="$(npm_token)"
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "$tmpdir"; cleanup' EXIT
  read_cert_file "$CERT_LIVE/fullchain.pem" "$tmpdir/fullchain.pem"
  read_cert_file "$CERT_LIVE/privkey.pem" "$tmpdir/privkey.pem"

  jq -n \
    --rawfile certificate "$tmpdir/fullchain.pem" \
    --rawfile certificate_key "$tmpdir/privkey.pem" \
    '{certificate:$certificate,certificate_key:$certificate_key}' \
    | curl -fsS \
        "${NPM_URL%/}/nginx/certificates/validate" \
        -H "Authorization: Bearer ${token}" \
        -H "Content-Type: application/json" \
        --data-binary @- >/dev/null
  ok "NPM accepted the certificate and private-key pair"

  jq -n \
    --rawfile certificate "$tmpdir/fullchain.pem" \
    --rawfile certificate_key "$tmpdir/privkey.pem" \
    '{certificate:$certificate,certificate_key:$certificate_key}' \
    | curl -fsS \
        "${NPM_URL%/}/nginx/certificates/${NPM_CERTIFICATE_ID}/upload" \
        -H "Authorization: Bearer ${token}" \
        -H "Content-Type: application/json" \
        --data-binary @- >/dev/null
  rm -rf "$tmpdir"
  trap cleanup EXIT
  ok "NPM custom certificate ${NPM_CERTIFICATE_ID} updated"

  expected_fingerprint="$(
    read_cert_file "$CERT_LIVE/fullchain.pem" /dev/stdout \
      | openssl x509 -noout -fingerprint -sha256 \
      | cut -d= -f2
  )"
  for domain in ${NPM_VERIFY_DOMAINS:-}; do
    live_fingerprint="$(live_cert_fingerprint "$domain")"
    if [[ -n "$live_fingerprint" && "$live_fingerprint" == "$expected_fingerprint" ]]; then
      ok "$domain serves the deployed NPM certificate"
    else
      fail "$domain is not serving the deployed NPM certificate"
      return 1
    fi
  done
}

# ── Deploy dispatch ───────────────────────────────────────────────────────────

deploy_targets() {
  if ! $CPANEL_ENABLED && ! $VPS_ENABLED && ! $NPM_ENABLED; then
    echo "ERROR: no deploy target configured — enable cPanel, Caddy VPS, and/or NPM." >&2
    exit 1
  fi

  local expiry
  expiry="$(local_cert_expiry)"

  if $CPANEL_ENABLED; then
    echo "==> Installing via cPanel UAPI ($SSH_HOST) ..."
    local domain
    for domain in $CPANEL_DOMAINS; do
      cpanel_install_cert "$domain"
    done
    echo ""
  fi

  if $VPS_ENABLED; then
    deploy_vps "$expiry"
  fi

  if $NPM_ENABLED; then
    echo ""
    deploy_npm
  fi

  close_life_cycle "$expiry"
}

# Close the renewal cycle in the operator's renewal tracker: the Apple
# Reminder for this cycle is checked off and the next one is derived from the
# new expiry. Optional and warn-only — the cert deploy already succeeded.
close_life_cycle() {
  [[ -n "${LIFE_RENEWAL_SLUG:-}" ]] || return 0

  local expiry="$1" epoch next_renews life_bin
  epoch="$(parse_cert_expiry_epoch "$expiry" || true)"
  [[ -n "$epoch" ]] || { warn "could not parse cert expiry for the renewal tracker"; return 0; }
  next_renews="$(date -j -r "$epoch" +%Y-%m-%d 2>/dev/null || date -d "@$epoch" +%Y-%m-%d)"

  echo ""
  echo "==> Closing the renewal cycle ($LIFE_RENEWAL_SLUG → renews $next_renews) ..."
  # Login shell so the user's PATH resolves even when `run` executes under sudo.
  life_bin="$(as_user sh -lc 'command -v life' 2>/dev/null || true)"
  if [[ -z "$life_bin" ]]; then
    warn "life CLI not found — run manually: life renew $LIFE_RENEWAL_SLUG --renews $next_renews"
    return 0
  fi

  if as_user "$life_bin" renew "$LIFE_RENEWAL_SLUG" --renews "$next_renews"; then
    ok "Reminders cycled — this cycle checked off, next act-by derived"
  else
    warn "life renew failed — run manually: life renew $LIFE_RENEWAL_SLUG --renews $next_renews"
  fi
}

# ── check ─────────────────────────────────────────────────────────────────────

cmd_check() {
  load_config
  local pass=true

  echo "--- Config file ---"
  [[ -f "$CONFIG_FILE" ]] && ok "config.env found" || { fail "config.env missing"; pass=false; }

  echo ""
  echo "--- Local dependencies ---"
  local deps=(certbot curl ssh openssl)
  $CPANEL_ENABLED && deps+=(python3)
  for cmd in "${deps[@]}"; do
    command -v "$cmd" >/dev/null \
      && ok "$cmd found" \
      || { fail "$cmd not found"; pass=false; }
  done

  if command -v certbot >/dev/null; then
    certbot plugins 2>/dev/null | grep -q 'dns-cloudflare' \
      && ok "certbot dns-cloudflare plugin found" \
      || { fail "certbot dns-cloudflare plugin missing"; pass=false; }
  fi

  echo ""
  echo "--- Config values ---"
  [[ "$CLOUDFLARE_API_TOKEN" != "your_token_here" ]] \
    && ok "Cloudflare token value is set" \
    || { fail "Cloudflare token is still placeholder"; pass=false; }

  [[ -n "$CERTBOT_DOMAINS" ]] && ok "CERTBOT_DOMAINS set: $CERTBOT_DOMAINS" || { fail "CERTBOT_DOMAINS empty"; pass=false; }
  [[ -n "$VERIFY_DOMAINS" ]] && ok "VERIFY_DOMAINS set: $VERIFY_DOMAINS" || { fail "VERIFY_DOMAINS empty"; pass=false; }

  echo ""
  echo "--- Deploy targets ---"
  $CPANEL_ENABLED \
    && ok "cPanel: $SSH_HOST ($CPANEL_DOMAINS)" \
    || warn "cPanel target not configured (SSH_HOST + CPANEL_DOMAINS) — skipped"
  $VPS_ENABLED \
    && ok "VPS: $VPS_HOST → $VPS_CERT_DIR" \
    || warn "VPS target not configured (VPS_HOST) — skipped"
  $NPM_ENABLED \
    && ok "NPM: $NPM_URL certificate $NPM_CERTIFICATE_ID" \
    || warn "NPM target not configured (NPM_URL + NPM_CERTIFICATE_ID) — skipped"
  if ! $CPANEL_ENABLED && ! $VPS_ENABLED && ! $NPM_ENABLED; then
    fail "no deploy target configured"
    pass=false
  fi

  echo ""
  echo "--- Cloudflare token ---"
  local cf_status
  cf_status="$(
    curl -s -o /dev/null -w '%{http_code}' \
      -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
      "https://api.cloudflare.com/client/v4/user/tokens/verify"
  )"

  [[ "$cf_status" == "200" ]] \
    && ok "token valid" \
    || { fail "HTTP $cf_status — check token permissions; Certbot DNS challenge needs DNS edit access"; pass=false; }

  if $CPANEL_ENABLED; then
    echo ""
    echo "--- cPanel target ($SSH_HOST) ---"
    local remote_identity
    if remote_identity="$(as_user ssh -o ConnectTimeout=10 -o BatchMode=yes "$SSH_HOST" 'printf "%s %s\n" "$(whoami)" "$(hostname)"' 2>/dev/null)"; then
      ok "connected as $remote_identity"

      as_user ssh "$SSH_HOST" 'command -v uapi' &>/dev/null \
        && ok "uapi found" \
        || { fail "uapi not found on remote"; pass=false; }

      if as_user ssh "$SSH_HOST" 'uapi --output=json SSL list_certs >/dev/null 2>&1'; then
        ok "SSL list_certs callable"
      else
        fail "SSL list_certs failed"
        pass=false
      fi
    else
      fail "SSH failed"
      pass=false
    fi
  fi

  if $VPS_ENABLED; then
    echo ""
    echo "--- VPS target ($VPS_HOST) ---"
    local vps_identity
    if vps_identity="$(as_user ssh -o ConnectTimeout=10 -o BatchMode=yes "$VPS_HOST" 'printf "%s %s\n" "$(whoami)" "$(hostname)"' 2>/dev/null)"; then
      ok "connected as $vps_identity"

      as_user ssh "$VPS_HOST" "test -d ${VPS_CERT_DIR}" &>/dev/null \
        && ok "cert dir present: $VPS_CERT_DIR" \
        || { fail "cert dir missing: $VPS_CERT_DIR"; pass=false; }

      as_user ssh "$VPS_HOST" 'sudo docker ps --format "{{.Names}}"' 2>/dev/null | grep -qx 'caddy' \
        && ok "caddy container running" \
        || { fail "caddy container not running"; pass=false; }
    else
      fail "SSH failed"
      pass=false
    fi
  fi

  if $NPM_ENABLED; then
    echo ""
    echo "--- Nginx Proxy Manager target ---"
    if npm_token >/dev/null; then
      ok "NPM API authentication succeeded"
    else
      fail "NPM API authentication failed"
      pass=false
    fi
  fi

  echo ""
  if $pass; then
    echo "✓ All checks passed. Next: sudo $(basename "$0") dry-run"
  else
    echo "✗ Fix the issues above before continuing."
    exit 1
  fi
}

# ── plan ──────────────────────────────────────────────────────────────────────

cmd_plan() {
  load_config
  echo "Certificate: $CERT_NAME"
  echo "Issue names: $CERTBOT_DOMAINS"
  echo "Verify names: $VERIFY_DOMAINS"
  echo "Consumers:"
  $CPANEL_ENABLED \
    && echo "  - cPanel: $SSH_HOST ($CPANEL_DOMAINS)" \
    || echo "  - cPanel: disabled"
  $VPS_ENABLED \
    && echo "  - Caddy: $VPS_HOST → $VPS_CERT_DIR (${VPS_VERIFY_DOMAIN:-no live verification name})" \
    || echo "  - Caddy: disabled"
  $NPM_ENABLED \
    && echo "  - NPM: ${NPM_CONNECTION_REF:-runtime connection} certificate $NPM_CERTIFICATE_ID (${NPM_VERIFY_DOMAINS:-no live verification names})" \
    || echo "  - NPM: disabled"
}

# ── dry-run ───────────────────────────────────────────────────────────────────

cmd_dry_run() {
  require_root
  load_config

  echo "==> Certbot dry-run using Cloudflare DNS challenge ..."
  certbot certonly \
    --dry-run \
    --non-interactive \
    --agree-tos \
    --email "$CERTBOT_EMAIL" \
    --dns-cloudflare \
    --dns-cloudflare-credentials "$CF_INI" \
    --dns-cloudflare-propagation-seconds 30 \
    --cert-name "$CERT_NAME" \
    "${CERTBOT_FLAGS[@]}"

  echo ""
  echo "✓ Dry-run passed. Run the real thing with: sudo $(basename "$0") run"
}

# ── verify ────────────────────────────────────────────────────────────────────

cmd_verify() {
  load_config
  print_public_tls_status "--- Public/edge TLS certificate check ---"
}

# ── ssl-status ────────────────────────────────────────────────────────────────

cmd_ssl_status() {
  load_config
  print_public_tls_status "--- Public edge TLS status ---"
  $CPANEL_ENABLED && print_cpanel_inventory
  return 0
}

# ── deploy ────────────────────────────────────────────────────────────────────

cmd_deploy() {
  load_config
  deploy_targets
}

# ── run ───────────────────────────────────────────────────────────────────────

cmd_run() {
  require_root
  load_config

  echo "==> Issuing/renewing certificate via Cloudflare DNS challenge ..."
  certbot certonly \
    --non-interactive \
    --agree-tos \
    --email "$CERTBOT_EMAIL" \
    --dns-cloudflare \
    --dns-cloudflare-credentials "$CF_INI" \
    --dns-cloudflare-propagation-seconds 30 \
    --cert-name "$CERT_NAME" \
    "${CERTBOT_FLAGS[@]}"

  echo ""
  echo "==> Checking local certificate files ..."
  for file in fullchain.pem privkey.pem cert.pem chain.pem; do
    [[ -s "$CERT_LIVE/$file" ]] || {
      echo "ERROR: $CERT_LIVE/$file missing or empty after certbot." >&2
      exit 1
    }
    ok "$file present"
  done

  echo ""
  echo "==> Certificate:"
  openssl x509 -in "$CERT_LIVE/fullchain.pem" -noout -subject -issuer -dates

  echo ""
  deploy_targets

  echo ""
  echo "==> Verifying SSL status ..."
  cmd_ssl_status
}

# ── Dispatch ──────────────────────────────────────────────────────────────────

case "$CMD" in
  plan)         cmd_plan ;;
  check)        cmd_check ;;
  dry-run)      cmd_dry_run ;;
  verify)       cmd_verify ;;
  ssl-status)   cmd_ssl_status ;;
  deploy)       cmd_deploy ;;
  run)          cmd_run ;;
  -h|--help)    echo "$USAGE" ;;
  *)            echo "Unknown command: $CMD"; echo "$USAGE"; exit 1 ;;
esac
