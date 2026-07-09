#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$SCRIPT_DIR/config.env"
CF_INI=""

USAGE="Usage: $(basename "$0") [check | dry-run | verify | ssl-status | deploy | run]

  check       — test config, local dependencies, Cloudflare token, and edge VPS access
  dry-run     — full certbot dry run against staging; no real cert issued (needs sudo)
  verify      — check the public/edge TLS cert on each configured verify domain
  ssl-status  — show public/edge TLS status for the configured domains
  deploy      — push the already-issued cert to the edge VPS (Caddy) and reload
  run         — issue/renew cert, then deploy to the edge VPS; default (needs sudo)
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
# the edge host alias and keys live in the user's ~/.ssh/config, not root's.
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
    sudo cat "$src" > "$dest"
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

  : "${CERTBOT_EMAIL:?Set CERTBOT_EMAIL in config.env}"
  : "${CERT_NAME:?Set CERT_NAME in config.env}"
  : "${CERTBOT_DOMAINS:?Set CERTBOT_DOMAINS in config.env}"
  : "${CLOUDFLARE_API_TOKEN:?Set CLOUDFLARE_API_TOKEN in config.env}"
  : "${VPS_HOST:?Set VPS_HOST in config.env}"
  : "${VPS_CERT_DIR:?Set VPS_CERT_DIR in config.env}"
  : "${VERIFY_DOMAINS:?Set VERIFY_DOMAINS in config.env}"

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

# ── Shared certificate helpers ────────────────────────────────────────────────

parse_cert_expiry_epoch() {
  local expiry="$1"

  date -j -f "%b %d %T %Y %Z" "$expiry" +%s 2>/dev/null \
    || date -d "$expiry" +%s 2>/dev/null
}

print_public_tls_status() {
  local heading="${1:---- Public edge TLS status ---}"

  echo "$heading"
  echo "    Note: if a domain is proxied through Cloudflare, this shows the Cloudflare edge certificate."
  echo "          Hosts served directly by Caddy on the VPS show the Let's Encrypt origin cert."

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

# ── VPS deploy (Caddy on the edge) ────────────────────────────────────────────

deploy_cert() {
  echo "==> Deploying cert to VPS ($VPS_HOST) ..."

  local tmpdir
  tmpdir="$(mktemp -d)"

  read_cert_file "$CERT_LIVE/fullchain.pem" "$tmpdir/fullchain.pem"
  read_cert_file "$CERT_LIVE/privkey.pem" "$tmpdir/privkey.pem"
  chmod 644 "$tmpdir/fullchain.pem"
  chmod 600 "$tmpdir/privkey.pem"

  local deployed_expiry
  deployed_expiry="$(openssl x509 -in "$tmpdir/fullchain.pem" -noout -enddate | cut -d= -f2)"

  as_user scp "$tmpdir/fullchain.pem" "$tmpdir/privkey.pem" "$VPS_HOST:/tmp/"
  rm -rf "$tmpdir"

  # --force: a plain reload no-ops when the Caddyfile text is unchanged and
  # never re-reads cert files that changed underneath it.
  as_user ssh "$VPS_HOST" "
    sudo mv /tmp/fullchain.pem /tmp/privkey.pem ${VPS_CERT_DIR}/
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

  close_life_cycle "$deployed_expiry"
}

# Close the renewal cycle in the Life system: the Apple Reminder for this
# cycle is checked off and the next one is derived from the new expiry.
# Warn-only — the cert deploy already succeeded.
close_life_cycle() {
  [[ -n "${LIFE_RENEWAL_SLUG:-}" ]] || return 0

  local expiry="$1" epoch next_renews life_bin
  epoch="$(parse_cert_expiry_epoch "$expiry" || true)"
  [[ -n "$epoch" ]] || { warn "could not parse cert expiry for the Life renewal"; return 0; }
  next_renews="$(date -j -r "$epoch" +%Y-%m-%d 2>/dev/null || date -d "@$epoch" +%Y-%m-%d)"

  echo ""
  echo "==> Closing the Life renewal cycle ($LIFE_RENEWAL_SLUG → renews $next_renews) ..."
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
  for cmd in certbot curl ssh openssl; do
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

  echo ""
  echo "--- Edge VPS ($VPS_HOST) ---"
  local remote_identity

  if remote_identity="$(as_user ssh -o ConnectTimeout=10 -o BatchMode=yes "$VPS_HOST" 'printf "%s %s\n" "$(whoami)" "$(hostname)"' 2>/dev/null)"; then
    ok "connected as $remote_identity"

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

  echo ""
  if $pass; then
    echo "✓ All checks passed. Next: sudo $(basename "$0") dry-run"
  else
    echo "✗ Fix the issues above before continuing."
    exit 1
  fi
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
}

# ── deploy ────────────────────────────────────────────────────────────────────

cmd_deploy() {
  load_config
  deploy_cert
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
  deploy_cert

  echo ""
  echo "==> Verifying SSL status ..."
  cmd_ssl_status
}

# ── Dispatch ──────────────────────────────────────────────────────────────────

case "$CMD" in
  check)        cmd_check ;;
  dry-run)      cmd_dry_run ;;
  verify)       cmd_verify ;;
  ssl-status)   cmd_ssl_status ;;
  deploy)       cmd_deploy ;;
  run)          cmd_run ;;
  -h|--help)    echo "$USAGE" ;;
  *)            echo "Unknown command: $CMD"; echo "$USAGE"; exit 1 ;;
esac
