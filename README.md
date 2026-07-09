# TLS Cert Renewal Automation

Automates Let's Encrypt wildcard certificate issuance and renewal, deploys the certificate to a Caddy-fronted VPS over SSH, and provides visibility into public (Cloudflare edge) and origin TLS.

Stack: Certbot + Cloudflare DNS-01 + SSH + Caddy + OpenSSL

---

## Overview

This project provides end-to-end automation for managing the origin TLS certificate for sites using Cloudflare-managed DNS, with the certificate consumed by a Caddy container on a VPS.

Features:

- Automated Let's Encrypt certificate issuance and renewal
- DNS-01 validation through Cloudflare (supports wildcards)
- Deployment to the VPS over SSH with an automatic Caddy reload
- Post-deploy verification of the live certificate
- Public TLS verification using OpenSSL

When Cloudflare proxy is enabled:

- Visitors are served Cloudflare's edge certificate
- Cloudflare connects to the origin using the origin certificate

Hosts served directly by Caddy (not proxied) present the origin certificate itself.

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
    Caddy on the VPS — origin TLS certificate
      ↓
    Service

---

## Prerequisites

Install locally:

- certbot
- certbot-dns-cloudflare
- curl
- openssl
- ssh

Example (macOS):

    brew install certbot
    pip install certbot-dns-cloudflare

Additional requirements:

- Cloudflare managing DNS for target domains
- Cloudflare API token with DNS edit permissions
- SSH access to the VPS (alias in ~/.ssh/config), with sudo and Docker on the remote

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

    VPS_HOST="myserver"
    VPS_CERT_DIR="/opt/apps/caddy/certs"
    VPS_VERIFY_DOMAIN="health.example.com"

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
    sudo ./renew.sh dry-run
    ./renew.sh ssl-status
    sudo ./renew.sh run
    ./renew.sh verify

`run` and `dry-run` need sudo for certbot; `deploy` escalates only to read the cert files and runs SSH as the invoking user either way.

---

## Commands

check
Validates configuration, dependencies, Cloudflare token, and edge VPS access (SSH, cert dir, Caddy container)

dry-run
Runs full staging validation (no real certificate issued)

run
Issues or renews the certificate, deploys it to the VPS, and runs status verification

deploy
Pushes the already-issued certificate to the VPS and reloads Caddy — no reissue

verify
Checks public TLS using OpenSSL

ssl-status
Shows public edge TLS for each verify domain:

- subject
- issuer (Google Trust Services when proxied, Let's Encrypt when served by Caddy)
- expiration
- SANs
- days remaining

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
- This script manages the origin certificate used by Caddy on the VPS
- If a domain fails verification, it is not reachable over HTTPS or not configured

---

## History

Earlier versions also installed the certificate on a cPanel origin via UAPI over SSH. That host was retired; the cPanel install path was removed 2026-07-08.
