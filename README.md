# TLS Cert Renewal Automation

Automates Let's Encrypt wildcard certificate issuance and renewal, deploys the certificate to pluggable targets — a cPanel host via UAPI, a Caddy-fronted VPS over SSH, or both — and provides visibility into public (Cloudflare edge) and origin TLS.

Stack: Certbot + Cloudflare DNS-01 + SSH + cPanel UAPI / Caddy + OpenSSL

---

## Overview

This project provides end-to-end automation for managing origin TLS certificates for sites using Cloudflare-managed DNS.

Features:

- Automated Let's Encrypt certificate issuance and renewal
- DNS-01 validation through Cloudflare (supports wildcards)
- Pluggable deploy targets, each optional:
  - **cPanel via UAPI** — installed per domain over SSH
  - **Caddy VPS** — cert files shipped over SSH with an automatic forced Caddy reload and post-deploy verification of the live certificate
- Public TLS verification using OpenSSL
- Origin SSL inventory via cPanel UAPI (when the cPanel target is configured)

When Cloudflare proxy is enabled:

- Visitors are served Cloudflare's edge certificate
- Cloudflare connects to the origin using the origin certificate

Hosts served directly by the origin (not proxied) present the origin certificate itself.

---

## Example Output

![SSL Status Output](assets/ssl-status.png)

---

## Architecture

    Browser
      ↓
    Cloudflare edge TLS certificate (proxied hosts)
      ↓
    Cloudflare proxy
      ↓
    Origin TLS certificate — cPanel vhost and/or Caddy on a VPS
      ↓
    Website / service

---

## Prerequisites

Install locally:

- certbot
- certbot-dns-cloudflare
- curl
- openssl
- ssh
- python3 (cPanel target only — parses UAPI responses)

Example (macOS):

    brew install certbot
    pip install certbot-dns-cloudflare

Additional requirements:

- Cloudflare managing DNS for target domains
- Cloudflare API token with DNS edit permissions
- SSH access to each configured target (host alias in ~/.ssh/config)
- cPanel target: `uapi` available on the remote
- VPS target: sudo and Docker on the remote

---

## Cloudflare API Token

Create an API token using the Edit zone DNS template.

Required permissions:

    Zone → DNS → Edit
    Zone → Zone → Read

Scope the token to the required zone(s) only.

---

## Setup

    cp config.env.example config.env
    chmod +x renew.sh

Edit config.env:

    CERTBOT_EMAIL="you@example.com"
    CERT_NAME="example-origin"

    CERTBOT_DOMAINS="example.com *.example.com"

    CLOUDFLARE_API_TOKEN="your_token_here"

    VERIFY_DOMAINS="example.com sub.example.com"

    # Deploy target: cPanel (optional — set both to enable)
    SSH_HOST="cpanel-host"
    CPANEL_DOMAINS="example.com sub.example.com"

    # Deploy target: Caddy VPS (optional — set VPS_HOST to enable)
    VPS_HOST="myserver"
    VPS_CERT_DIR="/opt/apps/caddy/certs"
    VPS_VERIFY_DOMAIN="health.example.com"

Configure at least one deploy target. Unconfigured targets are skipped cleanly — `check` reports each target's status.

### Severino HQ desired state

HQ can emit the complete non-secret certificate topology as a versioned JSON
contract:

    python manage.py infrastructure_controller export \
      --resource jseverino-wildcard > /path/to/jseverino-wildcard.json

Set `HQ_RESOURCE_FILE` to that file. The automation then derives the certificate
name, complete SAN inventory, verification names, and cPanel/Caddy/NPM consumer
configuration from HQ. Runtime credentials remain injected separately and are
never written to the contract or reported back to HQ.

---

## Configuration Notes

- Wildcards do NOT include apex domains
- *.example.com does not include example.com
- VERIFY_DOMAINS checks public TLS (Cloudflare edge if proxied)
- VPS_VERIFY_DOMAIN should be a host Caddy serves directly, so the deploy can confirm the new certificate is live
- Cloudflare credentials are generated at runtime and not stored

---

## Usage

    ./renew.sh check
    ./renew.sh plan
    sudo ./renew.sh dry-run
    ./renew.sh ssl-status
    sudo ./renew.sh run
    ./renew.sh verify

`run` and `dry-run` need sudo for certbot; `deploy` escalates only to read the cert files and runs SSH as the invoking user either way.

---

## Commands

check
Validates configuration, dependencies, Cloudflare token, and each configured deploy target (cPanel: SSH + UAPI; VPS: SSH, cert dir, Caddy container)

plan
Renders the derived non-secret issuance and consumer topology without calling
any provider or reading certificate files

dry-run
Runs full staging validation (no real certificate issued)

run
Issues or renews the certificate, deploys it to every configured target, and runs status verification

deploy
Pushes the already-issued certificate to every configured target — no reissue

verify
Checks public TLS using OpenSSL

ssl-status
Shows public edge TLS for each verify domain (subject, issuer, expiration, SANs, days remaining), plus the cPanel origin SSL inventory when that target is configured

---

## Renewal Strategy

Let's Encrypt certificates are valid for 90 days.

Renew around 60 days.

Use ssl-status to verify certificate timing.

### Optional: renewal-tracker hook

`LIFE_RENEWAL_SLUG` is an optional post-deploy hook into the operator's
personal renewal tracker (a private `life` CLI that derives Apple Reminders):
after a verified deploy, the current cycle's reminder is checked off and the
next act-by reminder is derived from the new expiry.

Leave it empty (the default) and the script is fully self-contained — the
hook is skipped, and even when set it is warn-only and can never fail a
deploy. The seam is generic: point it at any "renewal handled" command of
your own by adapting `close_life_cycle` in `renew.sh`.

---

## Notes

- Edge and origin certificates will not match on proxied hosts; this is expected
- Cloudflare always serves its own certificate to visitors of proxied hosts
- This script manages the origin certificate used by the configured targets
- If a domain fails verification, it is not reachable over HTTPS or not configured
