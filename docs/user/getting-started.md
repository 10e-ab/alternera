---
title: Getting started
section: Basics
order: 1
summary: Point a client at the proxy and watch the first exchange arrive in the monitor.
verified: "0.1.0"
---

Reactive Proxy sits between your client and the services it talks to. It
records every request and response, lets you inspect them live, and can
rewrite, mock or replay traffic with rules. This page gets one request
through the proxy and onto the monitor.

## What you need

- A running proxy. The forward proxy listens on port `8888`; the web
  application on port `4000`.
- A user account with access to at least one tenant. The tenant is the
  unit everything is recorded under.
- A client that honours proxy settings. `curl` is enough for this page.

## Send the first request

Point the client at the proxy and make a plain HTTP request:

```bash
curl -x http://localhost:8888 http://httpbin.org/get
```

The proxy forwards the request upstream, returns the response to `curl`,
and records both as one **exchange**. Open the [monitor](recording.md) and
the exchange is the top row.

```mermaid
sequenceDiagram
    participant C as Client
    participant P as Reactive Proxy
    participant U as Upstream
    C->>P: GET http://httpbin.org/get
    P->>U: GET /get
    U-->>P: 200 OK
    P-->>C: 200 OK
    Note over P: exchange recorded
```

## HTTPS traffic

For `https://` targets the client opens a `CONNECT` tunnel. The proxy
terminates TLS with a certificate minted under the tenant's own
certificate authority, so your client has to trust that CA once:

```bash
curl -x http://localhost:8888 --cacert tenant-ca.pem https://httpbin.org/get
```

Download the CA from the tenant's **Certificates** tab. Without it the
handshake fails and `curl` reports an unknown issuer.

## How the proxy knows the tenant

Every inbound connection is attributed to a tenant through one of the
methods enabled for a proxy user:

| Method        | What the proxy checks                        |
|---------------|----------------------------------------------|
| `ip`          | The client's source address                  |
| `password`    | `Proxy-Authorization: Basic …` on the request |
| `client_cert` | A pinned client certificate on the TLS leg   |

A user can require any one of them or all of them. See
[writing rules](writing-rules.md) for what happens once the tenant is known.

## Screenshots follow your theme

Images in this guide are captured in both themes and the one matching
your current theme is shown. Flip the toggle in the navigation bar and the
picture below changes with it.

![The theme toggle in the navigation bar](images/theme-toggle-light.png#gh-light-mode-only)
![The theme toggle in the navigation bar](images/theme-toggle-dark.png#gh-dark-mode-only)
