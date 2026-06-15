#!/usr/bin/env bash
#
# deploy.sh — one-shot deployer for the self-hosted imageproxy stack.
#
# It brings up a fresh Linux server end to end:
#   1. Installs Docker Engine + the Compose plugin (if missing).
#   2. Installs host nginx + certbot (if missing).
#   3. Creates .env (prompting for the bits you must set).
#   4. Starts imgproxy (container) bound to 127.0.0.1 only.
#   5. Installs the host nginx site (TLS + disk cache) for your domain.
#   6. Obtains a Let's Encrypt certificate and switches the site to HTTPS.
#
# Architecture after a successful run:
#
#   internet ──► host nginx (:443 TLS + disk cache) ──► 127.0.0.1:<upstream port>
#                                                        └ imgproxy (container, libvips)
#
# Safe to re-run: every step checks current state before acting (idempotent).
#
# Usage:
#   sudo bash deploy.sh                       # interactive
#   sudo bash deploy.sh --domain img.example.com --email you@example.com \
#                       --allowed-sources https://cdn.example.com/ --yes
#
# Flags (all optional; missing required values are prompted for unless --yes):
#   --domain <fqdn>             Public hostname the host nginx will serve.
#   --email <addr>             Contact email for Let's Encrypt (renewal notices).
#   --allowed-sources <list>    Comma-separated URL prefixes imgproxy may fetch.
#   --port <n>                  Loopback port imgproxy is published on (default 8080).
#   --enable-signing            Generate IMGPROXY_KEY/SALT and turn on URL signing.
#   --staging                   Use Let's Encrypt staging (untrusted test certs).
#   --no-tls                    Skip certbot; leave the site on plain HTTP.
#   --yes, -y                   Non-interactive; fail instead of prompting.
#   --help, -h                  Show this help.

set -euo pipefail

# ---- pretty output -----------------------------------------------------------
if [ -t 1 ]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_RED=$'\033[31m'
  C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'
else
  C_RESET=""; C_BOLD=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""
fi
info() { printf '%s==>%s %s\n' "$C_BLUE$C_BOLD" "$C_RESET" "$*"; }
ok()   { printf '%s  ✓%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s  ! %s%s\n' "$C_YELLOW" "$*" "$C_RESET"; }
die()  { printf '%s  ✗ %s%s\n' "$C_RED" "$*" "$C_RESET" >&2; exit 1; }

trap 'die "Failed at line $LINENO. The script is idempotent — fix the issue above and re-run."' ERR

# ---- defaults / args ---------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOMAIN="${DOMAIN:-}"
EMAIL="${EMAIL:-}"
ALLOWED_SOURCES="${ALLOWED_SOURCES:-}"
UPSTREAM_PORT="${UPSTREAM_PORT:-8080}"
ENABLE_SIGNING=0
LE_STAGING=0
NO_TLS=0
ASSUME_YES=0

usage() { sed -n '2,35p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0; }

while [ $# -gt 0 ]; do
  case "$1" in
    --domain)          DOMAIN="${2:-}"; shift 2 ;;
    --email)           EMAIL="${2:-}"; shift 2 ;;
    --allowed-sources) ALLOWED_SOURCES="${2:-}"; shift 2 ;;
    --port)            UPSTREAM_PORT="${2:-}"; shift 2 ;;
    --enable-signing)  ENABLE_SIGNING=1; shift ;;
    --staging)         LE_STAGING=1; shift ;;
    --no-tls)          NO_TLS=1; shift ;;
    -y|--yes)          ASSUME_YES=1; shift ;;
    -h|--help)         usage ;;
    *) die "Unknown argument: $1 (try --help)" ;;
  esac
done

# ---- input helpers (read from the terminal even if piped) --------------------
prompt() { # prompt VAR "question" "default"
  local __var="$1" __q="$2" __def="${3:-}" __ans=""
  local __cur="${!__var}"
  [ -n "$__cur" ] && { printf -v "$__var" '%s' "$__cur"; return; }
  if [ "$ASSUME_YES" = 1 ]; then
    [ -n "$__def" ] && { printf -v "$__var" '%s' "$__def"; return; }
    die "--yes set but '$__var' has no value (pass the matching flag)."
  fi
  if [ -n "$__def" ]; then
    read -r -p "$__q [$__def]: " __ans < /dev/tty || true
    __ans="${__ans:-$__def}"
  else
    read -r -p "$__q: " __ans < /dev/tty || true
  fi
  printf -v "$__var" '%s' "$__ans"
}
confirm() { # confirm "question" -> returns 0 for yes
  local __q="$1" __ans=""
  [ "$ASSUME_YES" = 1 ] && return 0
  read -r -p "$__q [y/N]: " __ans < /dev/tty || true
  case "$__ans" in [yY]|[yY][eE][sS]) return 0 ;; *) return 1 ;; esac
}

# ---- privilege / OS detection ------------------------------------------------
require_root() {
  [ "$(id -u)" -eq 0 ] && return 0
  command -v sudo >/dev/null 2>&1 || die "Run as root (sudo not found)."
  info "Re-running with sudo…"
  # Rebuild argv so the elevated run sees the same choices (no reliance on env).
  local args=(--port "$UPSTREAM_PORT")
  [ -n "$DOMAIN" ]          && args+=(--domain "$DOMAIN")
  [ -n "$EMAIL" ]           && args+=(--email "$EMAIL")
  [ -n "$ALLOWED_SOURCES" ] && args+=(--allowed-sources "$ALLOWED_SOURCES")
  [ "$ENABLE_SIGNING" = 1 ] && args+=(--enable-signing)
  [ "$LE_STAGING" = 1 ]     && args+=(--staging)
  [ "$NO_TLS" = 1 ]         && args+=(--no-tls)
  [ "$ASSUME_YES" = 1 ]     && args+=(--yes)
  exec sudo bash "${BASH_SOURCE[0]}" "${args[@]}"
}

PKG=""           # apt | dnf | yum
detect_os() {
  [ -r /etc/os-release ] || die "Unsupported OS (no /etc/os-release). This script targets Linux."
  . /etc/os-release
  if   command -v apt-get >/dev/null 2>&1; then PKG=apt
  elif command -v dnf     >/dev/null 2>&1; then PKG=dnf
  elif command -v yum     >/dev/null 2>&1; then PKG=yum
  else die "No supported package manager (apt/dnf/yum) found."; fi
  ok "Detected ${PRETTY_NAME:-$ID} (package manager: $PKG)"
}

pkg_update_done=0
pkg_install() { # pkg_install pkg...
  case "$PKG" in
    apt)
      [ "$pkg_update_done" = 0 ] && { DEBIAN_FRONTEND=noninteractive apt-get update -qq; pkg_update_done=1; }
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" ;;
    dnf) dnf install -y -q "$@" ;;
    yum) yum install -y -q "$@" ;;
  esac
}

# ---- step 1: base tooling ----------------------------------------------------
install_prereqs() {
  info "Ensuring base tooling (curl, ca-certificates)…"
  local need=()
  command -v curl >/dev/null 2>&1 || need+=(curl)
  [ -e /etc/ssl/certs/ca-certificates.crt ] || [ -d /etc/pki/tls ] || need+=(ca-certificates)
  if [ "${#need[@]}" -gt 0 ]; then pkg_install "${need[@]}"; fi
  ok "Base tooling present."
}

# ---- step 2: docker ----------------------------------------------------------
install_docker() {
  if command -v docker >/dev/null 2>&1; then
    ok "Docker already installed ($(docker --version | cut -d, -f1))."
  else
    info "Installing Docker Engine via get.docker.com…"
    curl -fsSL https://get.docker.com -o /tmp/get-docker.sh
    sh /tmp/get-docker.sh
    rm -f /tmp/get-docker.sh
    ok "Docker installed."
  fi
  # Enable + start the daemon (systemd hosts).
  if command -v systemctl >/dev/null 2>&1; then
    systemctl enable --now docker >/dev/null 2>&1 || warn "Could not enable docker via systemd; start it manually."
  fi
  if ! docker compose version >/dev/null 2>&1; then
    info "Installing the Docker Compose plugin…"
    pkg_install docker-compose-plugin || die "Compose plugin missing and could not be installed."
  fi
  ok "Docker Compose available ($(docker compose version --short 2>/dev/null || echo plugin))."
}

# ---- step 3: host nginx + certbot -------------------------------------------
install_nginx_certbot() {
  if command -v nginx >/dev/null 2>&1; then
    ok "Host nginx already installed."
  else
    info "Installing host nginx…"
    pkg_install nginx
  fi
  if [ "$NO_TLS" = 1 ]; then return; fi
  if command -v certbot >/dev/null 2>&1; then
    ok "certbot already installed."
  else
    info "Installing certbot + nginx plugin…"
    case "$PKG" in
      apt) pkg_install certbot python3-certbot-nginx ;;
      dnf|yum) pkg_install certbot python3-certbot-nginx || pkg_install certbot ;;
    esac
  fi
  if command -v systemctl >/dev/null 2>&1; then
    systemctl enable --now nginx >/dev/null 2>&1 || true
  fi
}

# ---- step 4: .env ------------------------------------------------------------
set_env() { # set_env KEY VALUE FILE  (replace first KEY= line or append)
  local key="$1" val="$2" file="$3"
  if grep -qE "^${key}=" "$file"; then
    awk -v k="$key" -v v="$val" '
      $0 ~ "^"k"=" && !done {print k"="v; done=1; next} {print}
    ' "$file" > "$file.tmp" && mv "$file.tmp" "$file"
  else
    printf '%s=%s\n' "$key" "$val" >> "$file"
  fi
}

configure_env() {
  local env_file="$SCRIPT_DIR/.env"
  if [ -f "$env_file" ]; then
    ok ".env already exists — leaving it untouched."
    # Pick up the configured upstream port for the nginx site below.
    UPSTREAM_PORT="$(awk -F= '/^IMGPROXY_UPSTREAM_PORT=/{print $2; exit}' "$env_file" | tr -d '[:space:]')"
    UPSTREAM_PORT="${UPSTREAM_PORT:-8080}"
    return
  fi

  info "Creating .env from .env.example…"
  [ -f "$SCRIPT_DIR/.env.example" ] || die ".env.example not found in $SCRIPT_DIR — run this from the repo root."
  cp "$SCRIPT_DIR/.env.example" "$env_file"

  # Required: the source allowlist (security boundary).
  while :; do
    prompt ALLOWED_SOURCES "Comma-separated allowed source URL prefixes (e.g. https://cdn.example.com/)"
    case "$ALLOWED_SOURCES" in
      ""|*example.com*) warn "Set this to your real image domain(s) — 'example.com' is a placeholder."
        [ "$ASSUME_YES" = 1 ] && die "Provide --allowed-sources."
        confirm "Use it anyway?" && break || { ALLOWED_SOURCES=""; continue; } ;;
      *) break ;;
    esac
  done

  set_env IMGPROXY_ALLOWED_SOURCES "$ALLOWED_SOURCES" "$env_file"
  set_env IMGPROXY_UPSTREAM_PORT "$UPSTREAM_PORT" "$env_file"

  # Optional: URL signing.
  if [ "$ENABLE_SIGNING" = 1 ] || { [ "$ASSUME_YES" != 1 ] && confirm "Enable imgproxy URL signing (recommended for public deployments)?"; }; then
    command -v openssl >/dev/null 2>&1 || pkg_install openssl
    set_env IMGPROXY_KEY  "$(openssl rand -hex 32)" "$env_file"
    set_env IMGPROXY_SALT "$(openssl rand -hex 32)" "$env_file"
    ENABLE_SIGNING=1
    ok "Generated IMGPROXY_KEY and IMGPROXY_SALT."
    warn "Set SIGNED = true in nuxt/providers/imgproxy.ts to actually sign URLs."
  fi
  ok ".env created."
}

# ---- step 5: bring up the stack ---------------------------------------------
start_stack() {
  info "Starting imgproxy (container)…"
  ( cd "$SCRIPT_DIR" && docker compose up -d )
  info "Waiting for imgproxy to become healthy…"
  local tries=0
  while [ "$tries" -lt 30 ]; do
    if ( cd "$SCRIPT_DIR" && docker compose ps --format '{{.Health}}' 2>/dev/null ) | grep -q healthy \
       && ! ( cd "$SCRIPT_DIR" && docker compose ps --format '{{.Health}}' 2>/dev/null ) | grep -qE 'starting|unhealthy'; then
      ok "imgproxy healthy."; return
    fi
    tries=$((tries+1)); sleep 2
  done
  warn "Containers did not report healthy in time. Check: docker compose logs -f"
}

# ---- step 6: host nginx site (TLS terminator + disk cache) ------------------
NGINX_SITE_PATH=""
write_nginx_site() {
  info "Installing host nginx site for $DOMAIN…"
  local template="$SCRIPT_DIR/nginx/imageproxy.conf"
  [ -f "$template" ] || die "$template not found — run this from the repo root."

  # On-disk result cache. nginx creates the levels subdirs itself, but pre-create
  # the base owned by the worker user so it is writable on first request.
  local nginx_user
  nginx_user="$(grep -RhoE '^[[:space:]]*user[[:space:]]+[^;]+' /etc/nginx/nginx.conf 2>/dev/null | awk '{print $2}' | head -1)"
  nginx_user="${nginx_user:-www-data}"
  mkdir -p /var/cache/nginx/img
  chown -R "$nginx_user" /var/cache/nginx/img 2>/dev/null || true

  # Render the template (domain + upstream port) into the right include dir.
  if [ -d /etc/nginx/sites-available ]; then
    NGINX_SITE_PATH=/etc/nginx/sites-available/imageproxy.conf
    sed -e "s/__DOMAIN__/$DOMAIN/g" -e "s/__UPSTREAM_PORT__/$UPSTREAM_PORT/g" "$template" > "$NGINX_SITE_PATH"
    ln -sf "$NGINX_SITE_PATH" /etc/nginx/sites-enabled/imageproxy.conf
  else
    NGINX_SITE_PATH=/etc/nginx/conf.d/imageproxy.conf
    sed -e "s/__DOMAIN__/$DOMAIN/g" -e "s/__UPSTREAM_PORT__/$UPSTREAM_PORT/g" "$template" > "$NGINX_SITE_PATH"
  fi

  nginx -t || die "nginx config test failed for $NGINX_SITE_PATH"
  systemctl reload nginx 2>/dev/null || nginx -s reload
  ok "Host nginx serving $DOMAIN on :80 → 127.0.0.1:$UPSTREAM_PORT (disk cache enabled)"
}

# ---- step 7: firewall (best effort) -----------------------------------------
configure_firewall() {
  command -v ufw >/dev/null 2>&1 || return 0
  ufw status 2>/dev/null | grep -q "Status: active" || return 0
  info "ufw is active — opening HTTP/HTTPS…"
  ufw allow 'Nginx Full' >/dev/null 2>&1 || { ufw allow 80/tcp >/dev/null 2>&1; ufw allow 443/tcp >/dev/null 2>&1; }
  ufw allow OpenSSH >/dev/null 2>&1 || true   # don't lock yourself out
  ok "Firewall rules added (80, 443)."
}

# ---- step 8: TLS via Let's Encrypt ------------------------------------------
obtain_cert() {
  if [ "$NO_TLS" = 1 ]; then
    warn "TLS skipped (--no-tls). Site is plain HTTP on port 80."
    return
  fi
  # Soft DNS check: warn if the domain doesn't resolve to this host's public IP.
  local pub_ip res_ip
  pub_ip="$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)"
  res_ip="$(getent ahostsv4 "$DOMAIN" 2>/dev/null | awk 'NR==1{print $1}')"
  if [ -n "$pub_ip" ] && [ -n "$res_ip" ] && [ "$pub_ip" != "$res_ip" ]; then
    warn "$DOMAIN resolves to $res_ip but this host's public IP is $pub_ip."
    warn "Let's Encrypt (HTTP-01) will fail until DNS points here."
    confirm "Continue anyway?" || die "Point $DOMAIN at $pub_ip, then re-run."
  fi

  info "Requesting a Let's Encrypt certificate for $DOMAIN…"
  local args=(--nginx -d "$DOMAIN" --non-interactive --agree-tos --redirect --keep-until-expiring)
  if [ -n "$EMAIL" ]; then args+=(-m "$EMAIL"); else args+=(--register-unsafely-without-email); fi
  [ "$LE_STAGING" = 1 ] && args+=(--staging)
  certbot "${args[@]}"
  ok "HTTPS enabled for https://$DOMAIN (auto-renew via certbot timer)."
}

# ---- summary -----------------------------------------------------------------
print_summary() {
  local scheme="https"; [ "$NO_TLS" = 1 ] && scheme="http"
  echo
  printf '%s%s Deployment complete.%s\n' "$C_GREEN$C_BOLD" "✓" "$C_RESET"
  echo "  Public URL : $scheme://$DOMAIN"
  echo "  Backend    : host nginx (TLS + disk cache) → imgproxy on 127.0.0.1:$UPSTREAM_PORT"
  echo "  Config     : $SCRIPT_DIR/.env   |   host nginx: $NGINX_SITE_PATH"
  echo
  if [ "$ENABLE_SIGNING" = 1 ]; then
    echo "Verify: URL signing is ON — generate signed paths from your Nuxt app"
    echo "        (provider with SIGNED=true). The /insecure/ path is rejected."
  else
    echo "Verify (replace the source with one of your allowed prefixes):"
    echo "  SRC=\"${ALLOWED_SOURCES%%,*}your-image.jpg\""
    echo "  B64=\$(printf '%s' \"\$SRC\" | base64 | tr '+/' '-_' | tr -d '=')"
    echo "  curl -sI \"$scheme://$DOMAIN/insecure/rt:fit/w:300/q:80/\${B64}.webp\" | grep -i x-cache-status"
  fi
  echo
  echo "Logs:    host nginx -> /var/log/nginx/imageproxy.access.log   |   imgproxy -> docker compose logs -f"
  echo "Status:  cd $SCRIPT_DIR && docker compose ps   (imgproxy)   |   systemctl status nginx   (host nginx)"
  [ "$ENABLE_SIGNING" = 1 ] && warn "URL signing is on — set SIGNED=true in the Nuxt provider and sign URLs server-side."
}

# ---- main --------------------------------------------------------------------
main() {
  require_root
  detect_os
  info "imageproxy deployer — target domain: ${DOMAIN:-<will prompt>}"

  prompt DOMAIN "Public domain for the service (e.g. img.example.com)"
  [ -n "$DOMAIN" ] || die "A domain is required."
  if [ "$NO_TLS" != 1 ] && [ -z "$EMAIL" ] && [ "$ASSUME_YES" != 1 ]; then
    read -r -p "Email for Let's Encrypt renewal notices (blank = none): " EMAIL < /dev/tty || true
  fi
  EMAIL="$(printf '%s' "$EMAIL" | tr -d '[:space:]')"

  install_prereqs
  install_docker
  install_nginx_certbot
  configure_env
  start_stack
  write_nginx_site
  configure_firewall
  obtain_cert
  print_summary
}

main "$@"
