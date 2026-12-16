# Installation-specific Caddy drop-in configs

Files in this directory are git-ignored (except this README) and mounted
read-only into the caddy container at `/etc/caddy/caddy.d/`. The main
`deploy/Caddyfile` imports every `*.caddyfile` here; certificate/key files
placed here are reachable at the same mount path.

Typical use — serve the UI on a real domain with a provided certificate:

`mysite.caddyfile`:

    proxy.example.com {
        tls /etc/caddy/caddy.d/cert.pem /etc/caddy/caddy.d/key.pem
        reverse_proxy 127.0.0.1:4000
    }

with `cert.pem` (full chain) and `key.pem` (mode 0600) alongside it, and
`PHX_HOST=proxy.example.com` in `.env.prod`. Then restart:
`docker compose -f docker-compose.prod.yml up -d caddy app`

The IP/self-signed fallback in the main Caddyfile keeps working next to any
site added here. It issues a certificate only for a name the app allows
(`on_demand_tls { ask }` in the main Caddyfile): an IP address of this host,
`localhost`, and `PHX_HOST`. Any other name fails the TLS handshake until it
has a site of its own here (`other.example.com { tls internal ... }` for a
self-signed one).

The main Caddyfile opens with the global options block, so a `*.caddyfile`
here cannot contain one. Global options of your own (an ACME `email`, for
example) go in a `*.global` file in this directory, written without the
surrounding braces; it is imported into that block. Certificates in this directory are managed manually —
track their expiry yourself.

**Key file permissions:** keep `key.pem` at mode **0640**. The app container
runs as `nobody` and reads it through the deploy user's group (compose
`group_add`), so ownership doesn't matter but group-read does. When renewing,
remember `cp -p` preserves a 0600 source mode — run `chmod 640 key.pem`
after copying or the proxy's TLS leg starts refusing connections with
`{:keyfile, :eacces}`.
