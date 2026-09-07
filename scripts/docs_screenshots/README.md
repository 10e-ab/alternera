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

# 2. Start the server against it (any free ports)
DB_NAME=reactive_proxy_docs PRO=True PORT=4009 REACTIVE_PROXY_PORT=8890 \
  REVERSE_PROXY_HTTP_PORT=18080 REVERSE_PROXY_TLS_PORT=18443 mix phx.server

# 3. Capture
cd scripts/docs_screenshots
npm ci && npx playwright install chromium
node capture.mjs --base http://localhost:4009            # report only
node capture.mjs --base http://localhost:4009 --accept   # write changed images
node capture.mjs --base http://localhost:4009 --only monitor-http-filters
```

`capture.mjs` reads `docs/user/screenshots.json`, logs in as the demo admin
(`DOCS_ADMIN_EMAIL` / `DOCS_ADMIN_PASSWORD`, defaults printed by
`mix docs.seed_demo`), and for every entry and theme sets the theme, runs
the entry's actions, masks the listed selectors, clips and captures. Each
capture is compared with the stored PNG using pixelmatch (threshold 0.1);
an entry counts as changed when more than 0.5% of its pixels differ. The
exit code is 0 when nothing changed and 2 when something did; without
`--accept` the stored images are never touched.

Names in the pictures come from the seed only: the tenant is "Acme" and
every host is under `example.com`. Look at every accepted image before
committing it.
