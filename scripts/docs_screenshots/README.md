# User-guide screenshots

Captures the images referenced by `docs/user/*.md`, in both themes, from a
running server seeded with demo data. This is a maintainer job: CI only
checks that every image the manifest names exists
(`test/reactive_proxy_web/user_docs_screenshots_test.exs`).

## Recipe

```bash
# 1. A database for the demo data (its name must contain "docs")
DB_NAME=reactive_proxy_docs mix ecto.create
DB_NAME=reactive_proxy_docs mix ash.migrate
DB_NAME=reactive_proxy_docs mix docs.seed_demo      # prints the credentials

# 2. Start the server against it (any free ports; the ssl_docs paths keep
#    this instance's CA and endpoint certificate out of a dev instance's
#    priv/ssl). Enable exactly the features the guide documents and NOTHING
#    ELSE — see "Feature flags" below.
DB_NAME=reactive_proxy_docs REACTIVE_PROXY_PRO=true PORT=4009 \
  REVERSE_PROXY_ENABLED=true REACTIVE_PROXY_PORT=8890 \
  REVERSE_PROXY_HTTP_PORT=18080 REVERSE_PROXY_TLS_PORT=18443 \
  SSL_CERTS_DIR=priv/ssl_docs/certs CA_CERT_FILE=priv/ssl_docs/ca-cert.pem \
  CA_SERIAL_FILE=priv/ssl_docs/ca-cert.srl \
  CA_SERIAL_BACKUP_FILE=priv/ssl_docs/ca-cert.srl.backup \
  BODY_STORAGE_DIR=priv/body_storage_docs mix phx.server

# 3. Capture (package-lock.json is not committed, so `npm install`, not `npm ci`)
cd scripts/docs_screenshots
npm install && npx playwright install chromium
node capture.mjs --base http://localhost:4009            # report only
node capture.mjs --base http://localhost:4009 --accept   # write changed images
node capture.mjs --base http://localhost:4009 --only monitor-http-filters
```

`capture.mjs` reads `docs/user/screenshots.json`, logs in as the demo admin
(`DOCS_ADMIN_EMAIL` / `DOCS_ADMIN_PASSWORD`, defaults printed by
`mix docs.seed_demo`), resolves the `:name` placeholders the routes use
(`defaults.placeholders` in the manifest — the seed lets the database mint
its uuids, so no literal id would survive a re-seeded database), and for
every entry and theme sets the theme, hides the `hide` selectors, runs
the entry's actions, masks the listed selectors, clips (a selector,
`"viewport"` or the whole `"page"`) and captures. Each
capture is compared with the stored PNG using pixelmatch (threshold 0.1);
an entry counts as changed when more than 0.5% of its pixels differ. The
exit code is 0 when nothing changed and 2 when something did; without
`--accept` the stored images are never touched.

## Feature flags

A capture must show the product the guide describes, so the server runs with
exactly the features the guide documents enabled — no more. Anything in
`ReactiveProxyWeb.UserDocs.Coverage.undocumented/0` must be **off**, because
an undocumented feature is not invisible: the Observatory puts a link in the
navbar of *every* page, and Scenarios and Probes add tabs to the Tests page.
Capture with one of them on and dozens of images show a surface the guide
never explains.

So: leave `OBSERVATORY_ENABLED`, `SCENARIOS_ENABLED` and `PROBES_ENABLED`
unset (they default to off), and keep `REVERSE_PROXY_ENABLED=true` and
`REACTIVE_PROXY_PRO=true` because the guide documents reverse sites and the
gated features. When you blacklist a feature, re-capture everything: a
navbar or tab-bar change touches every screenshot, not just its own.

The Observatory entries carry an explicit `time_range=custom` window: the
seed dates its rows `2026-03-01`, which is outside every relative range the
Observatory offers, so the default view is empty.

Names in the pictures come from the seed only: the tenant is "Acme" and
every host is under `example.com`. Look at every accepted image before
committing it.
