# Integration tests

Most files in this directory run with the default `mix test`. They are
in-process: they create their own tenants, partitions and loopback listeners
inside the test's sandbox, and need nothing but the test database.

The files still tagged `@moduletag :integration` are excluded by default
(`test/test_helper.exs`) because they are the slow ones (about 50 s together,
almost all on the serial `async: false` tail), not because they need
anything external:

- `secure_ingress_*` — the TLS ingress listener end to end
- `reverse_proxy_{h1,h2,tls,ws,recording,gating}_test.exs` — the reverse-proxy
  listeners end to end
- `upstream_mtls_*`, `h2_alpn_negative_cache_test.exs`,
  `proxy_protocol_sniff_test.exs`

Run them with:

```bash
mix test --only integration
```

CI runs them as a separate step after the main suite.

`:network` is the tag for tests that reach the public internet
(`test/alternera_proxy/ssl/certificate_extractor_test.exs`); nothing runs
those by default, CI included.

End-to-end tests against a live proxy live in `system_test/`, not here — see
the `system-load-testing` skill or `./system_test/run_system_test.sh --help`.

## Adding a test here

Tag it `:integration` only if it is slow enough to be worth keeping off the
default run. A test that touches partitioned tables through
`Partition.Manager.create_tenant_partition/2` must be `async: false` (the DDL
takes an ACCESS EXCLUSIVE lock on the shared parent table for the rest of the
test's transaction).
