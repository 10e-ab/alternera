# endpoint_tls_placeholder

An intentionally empty, **committed** directory that exists only to be the
default bind-mount source for `/run/secrets/endpoint-tls` in
`docker-compose.yml`.

Docker creates a missing bind-mount source itself, as `root`, before the
container starts. The default used to be `./priv/ssl/endpoint`, which is
gitignored and is only created at first boot by
`SSL.EndpointCertificateProvisioner` — so on a fresh checkout dockerd created
`priv/ssl` root-owned and the app (uid 1000) could then write neither its
endpoint certificate nor its root MITM CA, breaking HTTPS interception and the
secure ingress with `:eacces`.

This directory is committed, so it always exists and is owned by the checkout's
user. Nothing reads it: the mount is a no-op unless an operator points
`SECURE_INGRESS_CERT_DIR` at a real certificate directory. See
`docs/SECURE_INGRESS.md`, "Sharing the front's certificate".
