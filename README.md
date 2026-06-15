# imageproxy — self-hosted image transformation for Nuxt

A small image-transformation service for Nuxt apps. It takes a source image URL
plus transform parameters, resizes/converts it on the fly, caches the result to
disk, and serves it from its own host over HTTPS.

It is composed of two pieces:

| Layer      | Role                                                    |
| ---------- | ------------------------------------------------------- |
| host nginx | Public entrypoint: TLS termination + on-disk result cache |
| imgproxy   | Transform engine (Go + libvips), container, loopback only |

```
clients ──► host nginx (:443 TLS + disk cache) ──► imgproxy (libvips) ──► allowed source images
                     │
              /var/cache/nginx/img
```

imgproxy is published on `127.0.0.1` only — the host nginx is the sole thing in
front of it. imgproxy does not cache processed images (requires pro), so the host
nginx's `proxy_cache` provides the on-disk cache.

A CDN is optional and goes *in front of* the host nginx (origin TLS, not plain
HTTP) — see [Putting a CDN in front](#putting-a-cdn-in-front).

## Features

- Resize (`width` / `height` / `fit`), format conversion (webp / avif / jpeg / png),
  and quality control.
- Source domain allowlist (`IMGPROXY_ALLOWED_SOURCES`).
- Persistent on-disk cache with LRU eviction and `X-Cache-Status` visibility.
  Correct under format auto-detection (the cache key folds in a normalized `Accept`).
- Resource caps (megapixel / file-size / worker / queue limits).
- HTTPS via Let's Encrypt, wired up automatically by `deploy.sh`.

URL signing is optional and disabled by default — see [URL signing](#url-signing).

## Files

```
deploy.sh                   one-shot deployer (Docker, nginx, certbot, .env, TLS)
docker-compose.yml          imgproxy container, published on 127.0.0.1 only
nginx/imageproxy.conf       host nginx site: TLS + disk cache + proxy to imgproxy
.env.example                copy to .env and edit
nuxt/providers/imgproxy.ts  custom @nuxt/image provider (copy into a Nuxt app)
nuxt/nuxt.config.snippet.ts how to register the provider
```

## Quick start (recommended)

On a fresh Linux server (Ubuntu/Debian/RHEL) with a domain pointed at it:

```bash
git clone https://github.com/devarinb/imageproxy.git
cd imageproxy
sudo bash deploy.sh
```

`deploy.sh` installs Docker + the Compose plugin, host nginx, and certbot; creates
`.env` (prompting for the values you must set); starts imgproxy on `127.0.0.1`;
installs the host nginx site (TLS + cache) for your domain; and obtains a Let's
Encrypt certificate. It is interactive, idempotent, and safe to re-run.

Unattended:

```bash
sudo bash deploy.sh \
  --domain img.example.com \
  --email you@example.com \
  --allowed-sources https://cdn.example.com/,https://assets.example.com/ \
  --enable-signing --yes
```

Run `bash deploy.sh --help` for all flags (`--port`, `--staging`, `--no-tls`).

## Manual setup

If you'd rather wire it up yourself, the script just automates these steps:

1. Install Docker Engine + the Compose plugin and enable it on boot:
   `sudo systemctl enable --now docker`.
2. Configure and start imgproxy (binds `127.0.0.1:IMGPROXY_UPSTREAM_PORT`):
   ```bash
   cp .env.example .env
   # Edit .env — at minimum set IMGPROXY_ALLOWED_SOURCES.
   docker compose up -d
   docker compose ps        # imgproxy should be healthy
   ```
3. Install host nginx + certbot, then install the site config:
   ```bash
   sudo apt-get install -y nginx certbot python3-certbot-nginx
   sudo mkdir -p /var/cache/nginx/img && sudo chown www-data /var/cache/nginx/img
   # Render nginx/imageproxy.conf: replace __DOMAIN__ and __UPSTREAM_PORT__.
   sed -e 's/__DOMAIN__/img.example.com/g' -e 's/__UPSTREAM_PORT__/8080/g' \
     nginx/imageproxy.conf | sudo tee /etc/nginx/conf.d/imageproxy.conf >/dev/null
   sudo nginx -t && sudo systemctl reload nginx
   ```
4. Obtain TLS (adds the `:443` listener + HTTP→HTTPS redirect):
   ```bash
   sudo certbot --nginx -d img.example.com --agree-tos -m you@example.com --redirect
   ```

On Debian/Ubuntu the site lives in `sites-available/` + a `sites-enabled/` symlink;
on RHEL use `/etc/nginx/conf.d/`. imgproxy and the host nginx both restart on
reboot (`restart: unless-stopped` / the systemd unit).

## Deployment notes

### Putting a CDN in front

A CDN is optional and sits in front of the host nginx, using it as a **TLS origin**
(e.g. Cloudflare "Full (strict)"), never plain HTTP. The CDN provides edge caching
and a WAF; the host nginx's on-disk cache becomes a second tier. Point the CDN at
`https://<your-domain>`. Behind a CDN, add `real_ip` handling to
`nginx/imageproxy.conf` (see the note there) so rate limiting sees real client IPs
rather than CDN edge IPs.

### Local development

`docker compose up -d` alone runs imgproxy on `127.0.0.1:8080` with **no cache and
no rate limiting** (those live in the host nginx). That's fine for poking at
imgproxy directly; for the full caching path locally, also run a host nginx with
`nginx/imageproxy.conf`.

### Updates

The imgproxy image is pinned by digest. To move to a newer build, set
`IMGPROXY_IMAGE` to the new `repo@sha256:…` digest in `.env`, then:

```bash
docker compose pull && docker compose up -d
```

Transformed images are a cache, not source data: `/var/cache/nginx/img` can be
cleared or lost without consequence — it repopulates on demand.

## URL format

imgproxy URLs are path-based:

```
https://<host>/<signature>/<processing_options>/<base64url_source>.<ext>
                └ "insecure" when signing is off
```

Example — resize-to-fill 800×600, quality 80, output webp:

```
/insecure/rt:fill/w:800/h:600/q:80/<base64url of https://cdn.example.com/a.jpg>.webp
```

These are generated by the Nuxt provider rather than written by hand.

## Nuxt integration

Requires @nuxt/image v2 (the provider uses the `defineProvider` default export).
On v1, change the provider to a bare `export const getImage` — see the
[v2 migration guide](https://image.nuxt.com/get-started/migration).

1. Copy `nuxt/providers/imgproxy.ts` into a Nuxt app at `~/providers/imgproxy.ts`.
2. Merge `nuxt/nuxt.config.snippet.ts` into `nuxt.config.ts`. Do not set imgproxy
   as the global default provider — it would route local `/public` images through
   it; opt in per image with `provider="imgproxy"`.
3. Set `NUXT_IMG_BASE_URL` to the host (e.g. `https://img.example.com`).
4. Use it:

```vue
<NuxtImg
  provider="imgproxy"
  src="https://cdn.example.com/photos/a.jpg"
  width="800" height="600" fit="cover" format="webp" quality="80"
/>
```

`src` must start with an allowed prefix (`IMGPROXY_ALLOWED_SOURCES`).

## Verify

Against the deployed host (signing off). Requests go through the host nginx, so
`X-Cache-Status` is populated:

```bash
HOST="https://img.example.com"
SRC="https://cdn.example.com/photos/a.jpg"
B64=$(printf '%s' "$SRC" | base64 | tr '+/' '-_' | tr -d '=')
URL="$HOST/insecure/rt:fit/w:300/q:80/${B64}.webp"

# Request 1 -> MISS, file is a WebP image
curl -s -D - "$URL" -o out.webp | grep -i x-cache-status
file out.webp

# proxy_cache_min_uses=2 stores an entry on its second request:
#   request 2 -> MISS (now stored), request 3 -> HIT
curl -s -D - "$URL" -o /dev/null | grep -i x-cache-status   # MISS
curl -s -D - "$URL" -o /dev/null | grep -i x-cache-status   # HIT

# Cached files on disk (on the host, not in the container)
sudo ls -R /var/cache/nginx/img | head

# A non-allowed source is rejected (404) and not cached
curl -s -o /dev/null -w '%{http_code}\n' \
  "$HOST/insecure/rt:fit/w:300/$(printf '%s' https://evil.example/x.jpg | base64 | tr '+/' '-_' | tr -d '=').webp"
```

On Windows PowerShell, generate the base64url with:

```powershell
$src = 'https://cdn.example.com/photos/a.jpg'
$b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($src)).TrimEnd('=').Replace('+','-').Replace('/','_')
"https://img.example.com/insecure/rt:fit/w:300/q:80/$b64.webp"
```

## Operations

- Cache size / eviction: `max_size` and `inactive` in the deployed
  `/etc/nginx/conf.d/imageproxy.conf` (sourced from `nginx/imageproxy.conf`).
  Purge: `sudo rm -rf /var/cache/nginx/img/* && sudo systemctl reload nginx`.
- Resource tuning: `IMGPROXY_WORKERS`, `IMGPROXY_MAX_CLIENTS`,
  `IMGPROXY_REQUESTS_QUEUE_SIZE`, `IMGPROXY_MAX_SRC_RESOLUTION`,
  `IMGPROXY_MAX_SRC_FILE_SIZE` in `.env`, then `docker compose up -d`.
- Upgrading imgproxy: the image is pinned by digest in `docker-compose.yml`.
  Pull a newer tag, test, then set `IMGPROXY_IMAGE` to its `repo@sha256:…` digest.
- `proxy_cache_min_uses 2` means the first request of any variant is not cached.
- Logs: host nginx → `/var/log/nginx/imageproxy.access.log` (shows
  `cache=HIT|MISS` per request); imgproxy → `docker compose logs -f`.

## Security

- The origin speaks **HTTPS** (Let's Encrypt) and imgproxy is bound to `127.0.0.1`
  only, so it is never directly reachable from off-host.
- SSRF protection has two layers: the allowlist (`IMGPROXY_ALLOWED_SOURCES`)
  restricts which source URLs can be fetched, and
  `IMGPROXY_ALLOW_PRIVATE_SOURCE_ADDRESSES=false` blocks fetches that resolve to
  private IPs — so an allowed hostname pointing at an internal address still can't
  reach private networks. Loopback and link-local are denied by imgproxy defaults.
- Without URL signing, any reachable client can request arbitrary transform
  variants of allowed images. Rate limiting (`limit_req`) and the resource caps
  bound this; a CDN/WAF in front adds another layer for public deployments.

## URL signing

Disabled by default. To enable:

1. Generate secrets: `openssl rand -hex 32` (run twice) → set `IMGPROXY_KEY` and
   `IMGPROXY_SALT` in `.env`, then `docker compose up -d`. (`deploy.sh --enable-signing`
   does this for you.)
2. In `~/providers/imgproxy.ts`, set `SIGNED = true` and implement
   `signImgproxyPath()`.

Signing must be server-only: @nuxt/image providers can run in the browser, so
signing there would leak the key/salt. Keep secrets in server-only `runtimeConfig`
(never `runtimeConfig.public`); the provider's signer is guarded with
`import.meta.server`. Generate signed URLs during SSR/build.

## References

- [imgproxy docs](https://docs.imgproxy.net/)
- [Signing a URL](https://docs.imgproxy.net/usage/signing_url)
- [@nuxt/image custom providers](https://image.nuxt.com/advanced/custom-provider)
