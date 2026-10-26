---
title: Getting started
section: Basics
order: 1
summary: Sign in, point a client at the proxy, watch the first exchange arrive, and find your way around the application.
verified: "0.1.0"
---

Reactive Proxy sits between your client and the services it talks to. It
records every request and response, lets you inspect them live, and can
rewrite, mock or replay traffic with pipelines and tests. This page signs you in, gets
one request through the proxy and onto the monitor, and shows how the
application is laid out.

## What you need

- A running proxy. The forward proxy listens on port `8888`; the web
  application on port `4000`.
- A user account that is a member of at least one tenant. The tenant is
  the unit everything is recorded under; an installation without the
  `multi_tenant` gate has exactly one, which the admin account belongs
  to.
- A client that honours proxy settings. `curl` is enough for this page.

## Sign in

A fresh installation opens on **First-run setup** at `/setup` until
someone claims it. The form takes an optional **License key** (verified
as you type; a key that does not verify blocks the claim, and one that
does is saved when you finish), then the login it creates:

- Without the `multi_user` feature — no key, or a key that leaves it
  out — the **Username** is fixed to `admin` and cannot be changed.
- With `multi_user` you sign in by email. The **Email (your login)**
  field is pre-filled with a placeholder address to replace with your
  own.

Set the **Administrator password** (at least 8 characters), confirm it
and click **Set password and finish setup**. Do this before exposing the
instance to a network: the claim is one-shot and logged with the
client's IP, but whoever gets there first owns the installation.

After that, `/sign-in` asks for the username or email and the password,
and you land on your account's default tenant. Repeated wrong passwords
slow sign-in down: after 5 failures for one account each further attempt
waits longer, up to 5 minutes, and an address that fails 20 times in 15
minutes is refused for 15 minutes. The page then says "Too many sign-in
attempts" instead of checking the password. Resetting the admin password
from the console clears the wait. An installation that limits sign-in
attempts in front of Reactive Proxy can switch this off by starting the
server with `SIGN_IN_THROTTLE_ENABLED=false`. Changing your password
from [**Settings → Security**](app:/settings?settings_tab=security)
signs you out of every session, including the one you did it from.

### Resetting the admin password

The admin password can always be reset from the server console; the
sign-in page names the command:

```bash
# source checkout — safe while the server runs
mix reactive_proxy.reset_admin_password

# compiled release
bin/reactive_proxy rpc "ReactiveProxy.Admin.reset_admin_password()"
```

The command prints a fresh random password once, revokes every existing
session of the account, and marks the password as temporary: the next
sign-in goes to `/change-password`, and nothing else is reachable until
it is replaced.

### Signing in by email [pro]

With the `multi_user` feature, and once email is enabled on the Admin
Panel's [**System**](app:/admin?admin_tab=system) tab, **Forgot your
password?** emails a reset link; a fresh installation has email off and
does not show it, and a super admin sets a forgotten password from the
user's page instead
([setting a user's password](admin-users-and-tenants.md#setting-a-users-password)).
The key can also be pasted later on the tenant page; see
[Licensing](admin-users-and-tenants.md). A super admin who is not a
member of the tenant they want can reach it through the
[Admin Panel](app:/admin); see
[Users and tenants](admin-users-and-tenants.md).

## Send the first request

Point the client at the proxy and make a plain HTTP request:

```bash
curl -x http://localhost:8888 http://www.example.com/
```

The proxy forwards the request upstream, returns the response to `curl`,
and records both as one **exchange**. Open the [monitor](recording.md)
(the [**Live**](app:/monitor) link) and the exchange is the top row.

```mermaid
sequenceDiagram
    participant C as Client
    participant P as Reactive Proxy
    participant U as Upstream
    C->>P: GET http://www.example.com/
    P->>U: GET /
    U-->>P: 200 OK
    P-->>C: 200 OK
    Note over P: exchange recorded
```

The monitor shows the current tenant's traffic and nothing else. A
request the proxy attributed to another tenant, or to none, does not
appear there for you.

## HTTPS traffic

For `https://` targets the client opens a `CONNECT` tunnel. The proxy
terminates TLS with a certificate minted under the tenant's own
certificate authority, so your client has to trust that CA once:

```bash
curl -x http://localhost:8888 --cacert tenant-ca.pem https://www.example.com/
```

Any member downloads the CA from
[**Settings → SSL Certificates**](app:/settings?settings_tab=certificates)
(see [Your account](your-account.md#ssl-certificates)); a tenant admin
also finds it on the tenant's
[**Certificates**](app:/tenants/{tenant}?tenants_tab=certificates) tab.
Without it the handshake fails and `curl` reports an unknown issuer.
[Connecting clients](connecting-clients.md) covers browsers, language
runtimes and trusting the CA system-wide, and
[troubleshooting HTTPS](troubleshooting-https.md) what to check when a
host is not recorded or a handshake fails.

## How the proxy knows the tenant

Every inbound connection is attributed to a tenant through one of the
authentication methods enabled on a proxy user:

| Method        | What the proxy checks                        |
|---------------|----------------------------------------------|
| `ip`          | The client's source address                  |
| `password`    | `Proxy-Authorization: Basic …` on the request |
| `client_cert` | A pinned client certificate on the TLS leg   |

A proxy user can require any one of them or all of them; see
[Authentication methods](connecting-clients.md#authentication-methods).
See [pipelines](pipelines.md) for what happens once the tenant is
known.

## Finding your way

### The navigation bar

The bar at the top of every page carries [**Live**](app:/monitor) (the
monitor), [**Search**](app:/search), [**Tests**](app:/tests),
[**Pipelines**](app:/pipelines), [**Settings**](app:/settings), **Docs**
(this guide), **Admin** and **Sign Out**. On a narrow window the labels
collapse to icons; hover for the name. **Admin** opens your current
[tenant's page](app:/tenants/{tenant}) (its tabs need a tenant admin),
or the [Admin Panel](app:/admin) for a super admin on an installation
with the `super_admin_bypass` gate; without a current tenant the link is
not shown. The links keep
the current page's query string, which is how a tenant chosen for one
browser tab follows you from page to page.

### The tenant switcher [pro]

With the `multi_tenant` gate on, a button at the left of the links names
the current tenant (**Select Tenant** when there is none). It lists every
enabled membership with its role. Picking one reloads the current page
with `?tenant_id=` set, so the choice belongs to that browser tab: two
tabs can sit on two tenants, and your account's default tenant is
unchanged. The Live, Search, Tests, Pipelines and Settings pages accept
`?tenant_id=` for a tenant you are a member of; a tenant you cannot
access falls back to the default. The list is read when the page loads,
so a membership added meanwhile appears after a reload.

### Changing your default tenant [pro]

Your account also has a default tenant: the one you land in at sign-in,
and the one a link that names no tenant of its own uses. Picking a
tenant from the switcher does not change it — that choice belongs to the
browser tab.

To change it, switch to the tenant you want and open the switcher again:
below the list it reads **Make this my default**. The page reloads, the
default is saved against your account, and the footer becomes **Your
default tenant**. The tab stays where it was, so nothing you were
looking at moves. The action needs the `multi_tenant` feature and an
enabled membership in an enabled tenant — the super-admin bypass is not
enough — so a disabled tenant you are parked on does not get it. A
default that is disabled or revoked is replaced by your next enabled
membership at the next page load.

### The command palette

**Command K** (**Control K** elsewhere), or the search button in the
middle of the navigation bar, opens a palette that fuzzy-searches
everything visible on the current page: links, buttons, fields,
checkboxes and table rows. Results are grouped by the part of the page
they come from: **Navigation**, **Actions** and **Filters** first, then
the page's own regions, such as a table, a settings group or **Docs**.
Type to filter, move with the arrow keys, **Enter** activates, and
**Escape** or the shortcut again closes. A prefix narrows the list; the
palette's footer lists them too:

| Prefix | Shows                                                     |
|--------|-----------------------------------------------------------|
| `/`    | Navigation only                                           |
| `>`    | Actions only; **Tab** switches this on and off            |
| `,`    | Filters only; a collapsed filter panel is expanded first  |
| `.`    | Table rows and pagination only                            |

Every page of this guide is listed as **Docs: <title>**, so the palette
is the quickest way into the documentation from anywhere.

### Dialogs opened from dialogs

A dialog that opens another, such as a pipeline's executions opening the
pipeline's editor, or a Call step's **Edit** opening the pipeline it
calls, stacks the new one on the first. A strip of titles above the
dialog then lists the stack, the open one highlighted: click a title to
switch to that dialog, × on a title to drop it, **Close all** to go back
to the page you started from. **Close** and **Escape** close the top
dialog and show the one beneath it. A dialog on its own sits in the
middle of the page; when a second one stacks on it, the frame keeps the
top-left corner the first one had, and a taller dialog grows down from
there to the bottom of the window instead of moving up. While two or
more are stacked each takes the size of the biggest, so the strip and the
frame's corner stay where they are as you switch and as you close down to
one, until the stack ends. On a phone a dialog stays at the bottom of the
screen. Only the open dialog is live:
switching opens the other one again, so an editor comes back with its
unsaved changes from its draft and its preview runs again. The stack
belongs to the browser tab; opening a dialog from a page, rather than
from another dialog, starts a new one. The pipeline and test editors,
pipeline executions, a trace, a test execution and the certificate
dialogs stack this way.

A pipeline's executions opened on [**HTTP**](app:/monitor?monitor_tab=http)
or on Search move to the [**Pipelines**](app:/pipelines) page when you
open an editor from them, so the executions, the editor and the
pipelines it calls switch without leaving that page. Closing the
executions there takes you back to the page you started from.

### Keyboard shortcuts

Press **G**, then within one second a second key:

| Keys      | Goes to                                          |
|-----------|--------------------------------------------------|
| `G L`     | [Live](app:/monitor)                             |
| `G S`     | [Search](app:/search)                            |
| `G T`     | [Tests](app:/tests)                              |
| `G P`     | [Pipelines](app:/pipelines)                      |
| `G A`     | Admin (the same target as the link)              |
| `G ,`     | [Settings](app:/settings)                        |
| `G D`     | Docs (this guide)                                |
| `G 1`–`G 9` | The first to ninth tab of the current page     |

Tab buttons show their `G N` hint. Shortcuts do nothing while a field
has focus or a modifier key is held, so typing `g` into a filter is safe.
