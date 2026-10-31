---
title: Getting started
section: Basics
order: 1
summary: Sign in, point a client at the proxy, watch the first exchange arrive, and find your way around the application.
verified: "0.1.0"
---

Alternera Proxy sits between your client and the services it talks to. It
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
attempts in front of Alternera Proxy can switch this off by starting the
server with `SIGN_IN_THROTTLE_ENABLED=false`. Changing your password
from [**Settings → Security**](app:/settings?settings_tab=security)
signs you out of every session, including the one you did it from.

### Resetting the admin password

The admin password can always be reset from the server console; the
sign-in page names the command:

```bash
# source checkout — safe while the server runs
mix alternera_proxy.reset_admin_password

# compiled release
bin/alternera_proxy rpc "AlterneraProxy.Admin.reset_admin_password()"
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
    participant P as Alternera Proxy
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

### The Workbench

The things you work on across pages open in the **Workbench**, a set of
tabs above whatever page you are on: a trace, an exchange, a test
execution, a pipeline's executions, a pipeline's flow, a pipeline's
version history, the test editor and the pipeline editor. Opening
one from the monitor, Search, the Tests or Pipelines page, or from
another tab adds a tab after the one you are on (or selects it, when it
is open already), and the page behind stays as it was, however many
pages you visit while the tabs are open.

- Click a tab's title to switch to it, × on a title to close it.
  **Close** and **Escape** close the tab on screen and select the one next
  to it; an editor with unsaved changes asks first (**Keep editing**,
  **Discard and close**, **Close and keep the draft**, **Save and close**),
  and switching to another tab never asks: the draft stays. A tab you
  come back to opens where you left it, its columns and code editors
  scrolled as they were.
- **Minimise** hides the Workbench behind a **Workbench · N** button in
  the bottom centre of the window, so you can use the page; the button brings it
  back with every tab as it was. **Close all** closes the tabs, stopping
  at the first editor with unsaved changes to ask.
- An exchange tab is titled with its method and path (hover the title
  for the whole URL) and shows the exchange's details as an expanded row
  does, masked values masked. It opens from a test execution's **View
  Exchange**, a trace member's **Open**, the **Show** beside an editor's
  **Connected Exchange** or a pipeline's executions' **Exchange ID**, and
  the pipeline preview's **View Exchange**. At its foot, **Show trace**
  (when the exchange is one of a trace) opens the trace as a tab,
  **Show in Search** moves the page behind to [Search](app:/search) on
  the exchange and minimises the Workbench, and **Replay** opens the
  Replay tab.
- A trace, an exchange, an execution, a pipeline's executions or a
  pipeline's flow on its own sits in the middle of the page. An editor, and anything opened beside another tab,
  keeps the top-left corner where the frame was, so switching between
  tabs of different sizes never moves it; a tall tab grows down to the
  bottom of the window.
- **Split right** and **Split down** (beside **Minimise**, when the
  pane you are working in has two tabs or more) move the tab on screen
  into a new pane beside or below that pane, so two tabs show at once: a
  test editor next to the pipeline it answers over, an exchange next to
  another. Split again in any pane, across or down, up to four panes, for
  example two by two. Each pane has its own tabs and its own **Close**
  and **Save**. Drag a tab's title along its row to reorder it, or onto
  another pane to move it there; drag a line between panes to share out
  the room, and double-click it for half and half. A new tab opens in
  the pane you last worked in, and **Close**, × and **Escape** act on
  that pane's tab. A tab is in one pane only: opening it again selects
  it where it is. When a pane's last tab closes or is dragged away, the
  pane goes and the pane beside it takes its room; **Merge panes** puts
  every tab back in one. Tabs of one kind show side by side too: two
  pipeline editors (a pipeline and the one it calls), two test editors,
  two traces, each working on its own, with its own draft, preview and
  **Save**. A pipeline's preview runs the unsaved draft of a pipeline it
  calls, or of a pipeline around it, that is open beside it, and says so ([Previewing against the
  recorded exchange](pipelines.md#previewing-against-the-recorded-exchange)).
- Links inside a tab to another page (a test's **Edit** link when the
  test belongs to another page's dialog) move the page behind and
  minimise the Workbench.
- The tabs belong to the browser tab: a reload brings them back, in
  their panes and with the lines between them where you left them, and
  opening a link or typing an address shows that page with the tabs
  minimised. Switching tenant or signing out closes them. **Back** goes to what you
  were looking at before you switched tabs or opened one: the tab you
  came from, or the page, with the Workbench minimised. **Forward**
  returns. Back to a page you visited earlier minimises the Workbench
  too, so you see that page. Neither opens or closes a tab, and a tab
  closed since is skipped over. A link such as `/monitor?trace=<id>` or
  `/tests/<id>/edit` opens its tab and leaves the page at its list.

### Dialogs opened from dialogs

A dialog that opens another outside the Workbench, such as the
certificate dialogs, stacks the new one on the first. A strip of titles
above the dialog then lists the stack, the open one highlighted: click a
title to switch to that dialog, × on a title to drop it, **Close all** to
go back to the page you started from. **Close** and **Escape** close the
top dialog and show the one beneath it. A dialog on its own sits in the
middle of the page; when a second one stacks on it, the frame keeps the
top-left corner the first one had. On a phone a dialog stays at the
bottom of the screen. Where an operator has switched the Workbench off
(`WORKBENCH_ENABLED=false`), its traces, executions and editors stack
this way too.

A test execution's **Show in Test** opens that run in the test editor's
**Executions** tab on the same [**Tests**](app:/tests) page, stacked on the
execution: closing the editor shows the execution again, without leaving the page.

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

**Cmd+Enter** (**Ctrl+Enter** on Windows and Linux) presses **Refresh** on
a list, and **Search** on [Search](app:/search), also from a filter field.
In a dialog it presses the dialog's own button, if it has one. It does
nothing in a multi-line field or a code editor.
