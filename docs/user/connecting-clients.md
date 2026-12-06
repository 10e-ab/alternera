---
title: Connecting clients
section: Basics
order: 2
summary: Point a tool at the proxy, trust the tenant CA, and choose how the connection is authenticated.
verified: "0.9.0"
---

A client needs three things: the proxy address, trust in the tenant's CA
for intercepted HTTPS, and a way to identify itself so the proxy knows
which tenant to record under. This page covers each, then the optional
TLS connection to the proxy itself. The forward proxy listens on port
`8888` (`ALTERNERA_PROXY_PORT`). The examples use `localhost`; substitute
the proxy's host name for a shared installation.

## Configuring a client

Most tools take the proxy from the standard environment variables. The
proxy accepts plain `http://` proxy URLs, and `https://` ones when
[TLS to the proxy](#tls-to-the-proxy) is enabled. Set `no_proxy` for
hosts that must bypass it.

```bash
export http_proxy=http://localhost:8888
export https_proxy=http://localhost:8888
export HTTP_PROXY=http://localhost:8888
export HTTPS_PROXY=http://localhost:8888
export no_proxy=127.0.0.1,localhost
```

### curl

```bash
# plain proxy, trusting the tenant CA for the intercepted HTTPS leg
curl -x http://localhost:8888 --cacert Acme-CA.pem https://example.com/

# with proxy credentials
curl -x http://localhost:8888 --proxy-user 'proxy_user_0123456789abcdef:secret' \
  --cacert Acme-CA.pem https://example.com/
```

`--proxy-user` sends `Proxy-Authorization: Basic …`; `--cacert` trusts
the tenant CA for the certificates the proxy mints per host.

### A browser or the operating system

Set the system proxy to `localhost` port `8888` for both HTTP and HTTPS
(desktop API clients expose the same setting in their proxy
preferences), then install the tenant CA in the system trust store as
described under [trusting the tenant CA](#trusting-the-tenant-ca).
Firefox, and Chrome on Linux, keep their own certificate stores and need
the CA imported there.

### Java and Maven

Pass the proxy as system properties, or set them in code before the
first request:

```bash
java -Dhttp.proxyHost=localhost -Dhttp.proxyPort=8888 \
     -Dhttps.proxyHost=localhost -Dhttps.proxyPort=8888 -jar app.jar
```

The JVM does not use the OS trust store; import the CA into the JDK's
`cacerts` (or into a copy you point `-Djavax.net.ssl.trustStore` at):

```bash
keytool -importcert -trustcacerts -keystore "$JAVA_HOME/lib/security/cacerts" \
  -storepass changeit -alias Alternera-CA -file Acme-CA.pem -noprompt
```

Maven reads `~/.m2/settings.xml` instead of the system properties: add a
`<proxy>` entry with `<host>localhost</host>` and `<port>8888</port>`
(and `<username>` / `<password>` when the proxy user authenticates by
password). The trust-store import above covers Maven too.

### Python

`requests` and `httpx` honour `HTTPS_PROXY` / `HTTP_PROXY` but verify
certificates against their own bundle, not the OS store, so point them
at the CA:

```bash
export HTTPS_PROXY=http://localhost:8888
export REQUESTS_CA_BUNDLE=$PWD/Acme-CA.pem   # requests
export SSL_CERT_FILE=$PWD/Acme-CA.pem        # httpx and the ssl module
```

### Node.js

Node's built-in `http`, `https` and `fetch` do not read the proxy
variables; libraries such as `axios`, `got` and `node-fetch` (with a
proxy agent) do, and `npm` takes `npm config set proxy` /
`https-proxy`. Trust is added process-wide:

```bash
export HTTPS_PROXY=http://localhost:8888
export NODE_EXTRA_CA_CERTS=$PWD/Acme-CA.pem
```

### Go

`net/http`'s default transport honours `HTTPS_PROXY`, `HTTP_PROXY` and
`NO_PROXY` and verifies against the system trust store, so trusting the
CA at OS level is enough; on Linux `SSL_CERT_FILE` can name the PEM for
one process.

## Trusting the tenant CA

Every tenant has its own certificate authority. When the proxy
intercepts an HTTPS connection it mints a certificate for the target
host under that CA, so the client sees the tenant CA as the issuer of
every site. A client that does not trust it fails the handshake, and the
failure is listed on the monitor's
[**SSL Errors**](app:/monitor?monitor_tab=ssl_errors) tab with direction
**Client**.

Two places offer the download, both as PEM:

- [**Settings → Certificates to install**](app:/settings?settings_tab=certificates),
  open to every member, shows the tenant's active CA with its validity
  and fingerprint, a **Download CA** button (the file is
  `<name>-CA.pem`), install guides for macOS, Ubuntu/Debian,
  RHEL/Fedora, Windows, Java, Chrome (Linux), Firefox, Android and iOS,
  and proxy-configuration guides for common tools.
- The tenant's
  [**Domain**](app:/tenants/{tenant}?tenants_tab=certificates) certificates
  page, where tenant admins manage the CA itself; each certificate downloads as
  `<name>_ca.crt`. See [tenant CA](certificates.md#tenant-ca).

In brief, per platform:

| Platform      | How                                                                 |
|---------------|---------------------------------------------------------------------|
| macOS         | Import into Keychain Access and set **Trust → When using this certificate** to **Always Trust**; restart the browser |
| Ubuntu/Debian | Copy to `/usr/local/share/ca-certificates/` with a `.crt` extension and run `update-ca-certificates` |
| RHEL/Fedora   | Copy to `/etc/pki/ca-trust/source/anchors/` and run `update-ca-trust` |
| Windows       | Import into **Trusted Root Certification Authorities** for the local machine |
| Java          | `keytool -importcert` into `cacerts`, as above                      |
| Firefox       | **Settings → View Certificates → Authorities → Import**, ticking **Trust this CA to identify websites** |
| Android / iOS | Install as a CA certificate under the device's security settings; iOS also needs **Full Trust** enabled under **Certificate Trust Settings** |

The CA is one per tenant: switching tenants means trusting another CA.
The tenant's passthrough hosts are tunnelled without interception and
never see the CA, which is the way to handle a client that pins its
certificates; in **Record selected** mode the rule inverts and only the
recorded hosts are intercepted. A tenant with no active CA intercepts
nothing; see [tenant CA](certificates.md#tenant-ca).

## Authentication methods

A **proxy user** is what a connection authenticates as. It belongs to
one tenant, which is how the proxy attributes traffic. The forward proxy
port checks three of a proxy user's methods (API keys and tokens from a
trusted issuer sign in at [reverse sites](reverse-proxy.md) only):

| Method          | What the proxy checks                                                       |
|-----------------|-----------------------------------------------------------------------------|
| `password`      | `Proxy-Authorization: Basic` with the user's generated username (`proxy_user_` and sixteen hex digits) and password |
| `ip`            | The connection's source address against the addresses listed for the user  |
| `client_cert`   | A registered certificate presented on the [TLS leg](#tls-to-the-proxy)      |

With **Any method**, one matching method authenticates the
connection: a listed address needs no header, and a matched certificate
needs neither header nor address. A header that is sent is always
checked and decides which proxy user the request belongs to: a password
for one user sent from an address listed for another is the first user,
and a password that does not verify gets a 407 even from a listed
address. With **All methods**, every selected method must
pass and resolve to the same proxy user: the address is checked when the
connection opens, the certificate at the handshake, and the password on
the connection's first request. Selecting the certificate method under
**All** is how to require TLS to the proxy for a user.

A request no method admits gets `407 Proxy Authentication Required` with
`Proxy-Authenticate: Basic realm="Alternera"`, and the connection
is closed. After 10 failures from one address the proxy answers
`429 Too Many Requests` for 60 seconds before looking at credentials at
all (`ALTERNERA_FAILED_AUTH_MAX_ATTEMPTS`,
`ALTERNERA_FAILED_AUTH_BLOCK_DURATION_MS`); a refused certificate
counts as a failure. A request the proxy could not check, because its
database did not answer, gets the same 407 but does not count, so a
database outage does not block clients once it is over.

A proxy user given a [usage plan](usage-plans.md) is limited here
too: a request over the plan's rate or quota gets `429 Too Many Requests`
with `Retry-After` and never reaches the origin. Requests the proxy
decrypts inside a `CONNECT` tunnel count; a tunnel passed through
without decrypting is one connection, not requests, and is not counted.

HTTP/2 with prior knowledge has no request to answer with a 407. Without
a listed address (or, on the TLS leg, a client certificate), the proxy
reads the credentials from the connection's first request, and when
they are missing or wrong closes the connection with `GOAWAY`
(`HTTP_1_1_REQUIRED`), so the client retries over HTTP/1.1 and gets the
407 or 429 there. The first request's credentials cover the whole
connection.

Verified credentials are cached for five minutes per node, with the
user's active flag re-checked on every hit; a change to a proxy user or
its addresses drops the cache at once. A connection that authenticated
by certificate is refused, never downgraded to anonymous, when the
certificate is unknown, deactivated, expired, not yet valid or
unassigned.

The method that admitted a connection is recorded on it (**Client
Identity** in the expanded connection row) and on every exchange as
**Auth Method**: `basic`, `ip`, `both` for password and address together
under **All**, `cert`, `cert+basic`, `cert+ip` or `cert+basic+ip`, and
`internal` for the proxy's own replay and token requests.

A tenant admin manages proxy users, their addresses and passwords on the
tenant's [**Proxy users**](app:/tenants/{tenant}?tenants_tab=proxy) page;
see [proxy users](members-and-proxy-users.md#proxy-users).

## TLS to the proxy

The proxy port accepts TLS connections alongside plain ones. The first
byte of a new connection decides: a TLS ClientHello is terminated with
the installation's **endpoint certificate**, anything else is handled as
plain HTTP. Without TLS, proxy credentials travel in clear between the
client and the proxy; with it they do not, and a client can
authenticate with a certificate instead.

TLS is on whenever an endpoint certificate exists and the
`secure_ingress` feature is on, which the free tier includes. The
operator either provides one (`SECURE_INGRESS_CERTFILE` and
`SECURE_INGRESS_KEYFILE`, both needed) or lets the installation generate
a self-signed one on first boot for the host names in
`SECURE_INGRESS_HOSTNAMES` (`localhost` by default). Any signed-in user
can download a generated certificate from
`/api/certificates/endpoint/download` as `alternera-endpoint.pem`;
with an operator-supplied file there is nothing to download, so use the
file you configured. A generated certificate is valid for 365 days and
renews itself in its last 30 days with the same key pair: a client that
pins the public key (`curl --pinnedpubkey`) keeps working, while one
that trusts the certificate file, as below, has to download it again.

```bash
curl -x https://localhost:8888 --proxy-cacert alternera-endpoint.pem \
  --proxy-user 'proxy_user_0123456789abcdef:secret' \
  --cacert Acme-CA.pem https://example.com/
```

Note the two trust anchors: `--proxy-cacert` for the hop to the proxy,
`--cacert` for the intercepted site. A `CONNECT` inside the TLS leg is
intercepted exactly as on the plain port, so the tenant CA is still
needed. TLS to the proxy does not change how the proxy reaches the
upstream: `http://example.com/` asked for over a TLS connection is still
fetched over plain HTTP.

The TLS leg speaks HTTP/1.1 with the client, and so do the tunnels it
intercepts; on the plain port an intercepted tunnel may negotiate HTTP/2
and a client may open cleartext HTTP/2 with prior knowledge. With the
`secure_relay` feature the TLS leg also offers the companion relay's
channel (`rpsr/1`); without it a relay still connects, as an ordinary
HTTP/1.1 client, but loses its channel identity and real-client
attribution. The relay's client address is recorded as the client's only
when the proxy user the relay connects as has **Relay client address**
switched on ([proxy users](members-and-proxy-users.md#proxy-users));
otherwise the relay's own address is recorded.

An installation can refuse plain connections with
`SECURE_INGRESS_PLAINTEXT=deny`: a plain HTTP/1 connection then gets
`400 Bad Request` with "Plaintext proxy connections are disabled on this
endpoint. Use TLS.", and a cleartext HTTP/2 one is closed without a
reply. The default, `allow`, keeps both. Both settings are read at boot.

### Client certificates

Instead of credentials, a client can present a certificate during the
TLS handshake. A tenant admin registers **access certificates** (the
public certificate only) under the
[**Proxy users**](app:/tenants/{tenant}?tenants_tab=proxy) page. A
registration is matched by the certificate's SHA-256 fingerprint, so the
issuer does not matter and self-signed certificates work. A certificate
can be uploaded (the client keeps its own key) or generated by the
server, which shows the private key exactly once, as a PEM file and,
where `openssl` is available, as a passphrase-protected PKCS#12 for
Java, .NET and OS keystores. A certificate authenticates nobody until it
is attached to a proxy user with the client-certificate method enabled.
See [access certificates](members-and-proxy-users.md#access-certificates).

### Setting up certificate authentication end to end

1. On the tenant's
   [**Proxy users**](app:/tenants/{tenant}?tenants_tab=proxy) page press
   **Generate Certificate** under **Access Certificates** and save the
   certificate and key from the dialog; the key is shown only then
   ([registering or generating a certificate](members-and-proxy-users.md#registering-or-generating-a-certificate)).
   A client that made its own key pair uses **Register Certificate**
   instead.
2. Create the proxy user, or edit it: switch on **Client certificate**
   and pick the certificate. Choose **All methods** to require
   the certificate, in which case the user can only connect over TLS.
3. Download the endpoint certificate from
   `/api/certificates/endpoint/download` for `--proxy-cacert`.
4. Run the command below.
5. On the monitor's [**Connections**](app:/monitor?monitor_tab=connections)
   tab expand the connection: under **Client Identity**, **Auth Method**
   reads `CERT` (`CERT+BASIC` when a password is required as well). A
   refused certificate is listed on the
   [SSL errors tab](monitor-tabs.md#ssl-errors) as **Client Cert
   Rejected** (`proxy_client_cert_rejected`).

```bash
curl -x https://localhost:8888 --proxy-cacert alternera-endpoint.pem \
  --proxy-cert client.pem --proxy-key client.key \
  --cacert Acme-CA.pem https://example.com/
```

## What the proxy does to a request

Hop-by-hop headers (`Proxy-Connection`, `Proxy-Authorization`,
`Connection`, `Keep-Alive`, `Upgrade` and every header `Connection`
names) are stripped before a request goes upstream, so a client's
`Connection: close` closes only its own connection to the proxy, never
the proxy's pooled connection to the server. The monitor still shows
them as the client sent them. Nothing is added on the forward path. The
one header the proxy keeps to itself is `Alternera-Depth`, which
counts how deep a pipeline's Request and Call steps have nested; it is
read at the door and never reaches the upstream.

Limits on what a client may send:

- A request head of more than 100 header lines, with a header field
  over 8 KiB, or with header fields over 64 KiB in all is refused with
  `431 Request Header Fields Too Large`, a malformed head with
  `400 Bad Request`.
- A request body that trickles in below 500 bytes per second is cut off.
- Over HTTP/2 the proxy advertises a header list limit of 64 KiB
  (`SETTINGS_MAX_HEADER_LIST_SIZE`) and closes a connection that sends
  more with `GOAWAY` (`ENHANCE_YOUR_CALM`). It does the same to a
  connection that cancels more than 1,000 requests in a burst, or more
  than 33 a second after that.
- An HTTP/2 response that has waited 30 seconds for the client to open
  its flow-control window is cancelled with `RST_STREAM`; the connection
  stays open.
- Each client address may hold up to 1,000 connections and the node
  5,000, with at most 1,000 new connections not yet classified as TLS or
  plain; a burst beyond that is refused at accept time.

While the node drains for a restart, a kept-alive connection is closed
after its current request instead of taking the next one.
