---
title: Getting started
section: Basics
order: 1
summary: Sign in, point a client at the proxy, watch the first exchange arrive, and find your way around the application.
verified: "0.9.0"
---

Alternera is an API and integration platform built around a proxy that sits
between your client and the services it talks to. It records every request
and response, lets you inspect them live, and can rewrite, mock or replay
traffic with pipelines and tests. This page signs you in, gets one request
through the proxy and onto the monitor, shows how the application is laid
out, and ends with the pages to read next.

## What you need

- A running proxy. The forward proxy listens on port `8888`, the web
  application on port `4000`.
- A user account that is a member of at least one tenant. The tenant is
  the unit everything is recorded under; an installation without the
  `multi_tenant` gate has exactly one, which the admin account belongs
  to.
- A client that honours proxy settings. `curl` is enough for this page.

## Sign in

A fresh installation opens on **First-run setup** at `/setup` until
someone claims it: an optional **License key**, the login (the fixed
**Username** `admin`, or with the `multi_user` gate **Email (your
login)**), and an **Administrator password** of at least 8 characters.
**Set password and finish setup** claims the installation. Do this before
exposing the instance to a network: the claim is one-shot and logged with
the client's IP, but whoever gets there first owns the installation. The
form is described in full under
[the first sign-in](admin-users-and-tenants.md#the-first-sign-in-and-the-console-reset).

After that, `/sign-in` asks for the username or email and the password,
and you land on your account's default tenant. Changing your password
from [**Settings → Password**](app:/settings?settings_tab=password)
signs you out of every session, including the current one. With the
`multi_user` gate and email enabled, **Forgot your password?** emails a
reset link ([resetting a forgotten password](admin-users-and-tenants.md#resetting-a-forgotten-password)).

Repeated wrong passwords slow sign-in down. After 5 failures for one
account each further attempt waits longer, doubling up to 5 minutes; an
address that fails 20 times in 15 minutes is refused for 15 minutes. The
page then says "Too many sign-in attempts" without checking the password.
Resetting the admin password from the console clears the wait. An
installation that limits sign-in attempts in front of Alternera can
switch this off with `SIGN_IN_THROTTLE_ENABLED=false`.

### Resetting the admin password

The admin password can always be reset from the server console; the
sign-in page names the command:

```bash
# source checkout — safe while the server runs
mix alternera.reset_admin_password

# compiled release
bin/alternera_server rpc "Alternera.Admin.reset_admin_password()"
```

It prints a fresh random password once, ends every session of the
account, and makes the next sign-in replace the password before anything
else is reachable. With several super admins it needs an email; see
[the console reset](admin-users-and-tenants.md#the-first-sign-in-and-the-console-reset).

## Send the first request

Point the client at the proxy and make a plain HTTP request:

```bash
curl -x http://localhost:8888 http://www.example.com/
```

The proxy forwards the request upstream, returns the response to `curl`,
and records both as one **exchange**. Open the monitor with the
[**Live**](app:/monitor) link: the exchange is the top row.

```mermaid
sequenceDiagram
    participant C as Client
    participant P as Alternera
    participant U as Upstream
    C->>P: GET http://www.example.com/
    P->>U: GET /
    U-->>P: 200 OK
    P-->>C: 200 OK
    Note over P: exchange recorded
```

The monitor shows the current tenant's traffic and nothing else; a
request the proxy attributed to another tenant, or to none, does not
appear there for you.

## HTTPS traffic

For an `https://` target the client opens a `CONNECT` tunnel and the
proxy terminates TLS with a certificate minted under the tenant's own
certificate authority, so the client has to trust that CA:

```bash
curl -x http://localhost:8888 --cacert tenant-ca.pem https://www.example.com/
```

Download `tenant-ca.pem` from
[**Settings → Certificates to install**](app:/settings?settings_tab=certificates).
Without it the handshake fails and `curl` reports an unknown issuer.
[Connecting clients](connecting-clients.md#trusting-the-tenant-ca)
covers trusting the CA in browsers, runtimes and the system store.

## How the proxy knows the tenant

Every inbound connection is attributed to a tenant through a proxy user
of that tenant, by the client's source address, a
`Proxy-Authorization` password or a client certificate.
[Authentication methods](connecting-clients.md#authentication-methods)
explains how to set one up.

## Finding your way

### The navigation bar

The bar at the top of every page carries, from left to right, the
command palette button, the **Assistant** button for a super admin while
the assistant is available ([who sees it](assistant.md#who-sees-it)),
and the links [**Live**](app:/monitor) (the monitor),
[**Search**](app:/search), [**Tests**](app:/tests),
[**Pipelines**](app:/pipelines), **Resources** (with the `resources`
gate and a resource package in the build),
[**Settings**](app:/settings), **Admin**, **Docs** (this guide) and
**Sign Out**. Below a wide window (1536 pixels) **Resources**,
**Settings**, **Docs** and **Sign Out** show as icons, and
on a narrower window the other labels collapse to icons too; hover for
the name. Below 1024 pixels, on a tablet or a phone, the links fold into
a menu button (three lines) at the right end of the bar, which lists
each of them with its name; **Escape** or a click beside the menu closes
it. The keyboard shortcuts and the command palette reach the links
either way.

**Admin** opens your current [tenant's page](app:/tenants/{tenant}) (its
pages need a tenant admin), or the [Admin page](app:/admin) for a super
admin on an installation with the `super_admin_bypass` gate; without a
current tenant the link is not shown. The links keep the current page's
query string, which is how a tenant chosen for one browser tab follows
you from page to page.

### The tenant switcher [pro]

With the `multi_tenant` gate on, a button left of the links names the
current tenant (**Select Tenant** when there is none) and lists every
enabled membership with its role. Picking one reloads the page with
`?tenant_id=` set, so the choice belongs to that browser tab: two tabs
can sit on two tenants. The Live, Search, Tests, Pipelines and Settings
pages accept `?tenant_id=` for a tenant you are a member of; any other
falls back to your default tenant. The list is read when the page loads,
so a membership added meanwhile appears after a reload.

### Changing your default tenant [pro]

Your default tenant is the one you land in at sign-in and the one a link
that names no tenant uses. The switcher does not change it. To change
it, switch to the tenant you want, open the switcher again and click
**Make this my default** below the list. The default is saved against
your account, the footer becomes **Your default tenant**, and the page
stays where it was.

This needs an enabled membership in an enabled tenant; the super-admin
bypass is not enough, so a disabled tenant you are parked on does not
offer it. A default that is disabled or revoked is replaced by your next
enabled membership at the next page load.

### The command palette

**Command K** (**Control K** elsewhere), or the search button in the
middle of the navigation bar, opens a palette that fuzzy-searches
everything visible on the current page: links, buttons, fields,
checkboxes and table rows. Results are grouped by where they come from:
**Navigation**, **Actions** and **Filters** first, then the page's own
regions, such as a table, a settings group or **Docs**. Type to filter,
move with the arrow keys, **Enter** activates, and **Escape** or the
shortcut again closes. A prefix, listed in the palette's footer, narrows
the list:

| Prefix | Shows                                                     |
|--------|-----------------------------------------------------------|
| `/`    | Navigation only                                           |
| `>`    | Actions only; **Tab** switches this on and off            |
| `,`    | Filters only; a collapsed filter panel is expanded first  |
| `.`    | Table rows and pagination only                            |

While a dialog is open, such as the Workbench or a page's own dialog,
the palette lists what that dialog holds first, under its own sections
(a Workbench tab's heading, a split pane's heading before its sections),
and leaves out the page underneath it, apart from the navigation bar.
**Switch Workbench: <name>** opens another of your named Workbenches, or
**Scratch**, from anywhere.

Entries with the same label that act on different things carry the name
of what they act on, such as **Remove header — Accept** in a test's
header rows or **Add step — route, branch 2** for a branch of the Choice
step `route`. Where the nearest name is shared, the names around it are
added (a step's field, then the step), and where two things have the
same name, such as two trusted roots called GlobalSign, the entries are
numbered as well: **— GlobalSign (1)** and **— GlobalSign (2)**.
Controls that do the same thing, such as a button shown both in a toolbar
and in a menu, appear only once.

Every page of this guide is listed as **Docs: <title>**, and as
**Docs: <title> (<section>)** when two pages have the same title, so the
palette is the quickest way into the documentation from anywhere. A
page's help links are listed under **Docs** too, and a setting's **More
about <setting>** button under its settings group. On a page of the
guide, its headings are listed under **On this page** and the guide's
contents under **Guide: <section>**.

### The Workbench

What you work on across pages opens in the **Workbench**, a set of tabs
above the page you are on: a trace, an exchange, a test execution, a
pipeline's executions, flow or version history, and the test editor.
Opening one from the monitor, Search, Tests, Pipelines
or another tab adds a tab after the current one (or selects it, when it
is open already); the page behind stays as it was.

- Click a tab's title to switch to it, × to close it. **Close** closes
  the tab on screen and selects its neighbour. An editor
  with unsaved changes asks first (**Keep editing**, **Discard and
  close**, **Close and keep the draft**, **Save and close**); switching
  tabs never asks, and the draft stays. A tab you come back to opens
  where you left it, scrolled as it was.
- An editor's **Save** and **Discard** stay in place, greyed out while
  there is nothing to save; **Discard** asks first. While a tab has unsaved
  changes, reloading or closing the browser tab asks first; moving to
  another page does not, since the Workbench and its tabs stay open.
- **Minimise**, **Escape** or the × at the frame's top right hides the
  Workbench and keeps every tab; a click beside the frame does nothing.
  The **Workbench** button in the header shows the Workbench's name and
  how many tabs it has, and its list brings them back (below). **Close
  all** closes the tabs, stopping to ask at the first editor with unsaved
  changes.
- An exchange tab is titled with its method and path (hover for the
  whole URL) and shows the exchange as an expanded monitor row does,
  masked values masked. It opens from a test execution's **View
  Exchange**, a trace member's **Open**, the **Show** beside an editor's
  **Connected Exchange**, a pipeline execution's **Exchange ID** and the
  pipeline preview's **View Exchange**. At its foot, **Show trace** (when
  the exchange belongs to a trace) opens the trace as a tab, **Show in
  Search** moves the page behind to [Search](app:/search) on the exchange
  and minimises the Workbench, and **Replay** opens the
  [Replay](replay.md) tab.
- A trace, exchange, execution, executions list or flow on its own sits
  in the middle of the page. An editor, and anything opened beside
  another tab, keeps the frame's top-left corner, so switching tabs of
  different sizes never moves it; a tall tab grows down to the bottom of
  the window.
- **Split right** and **Split down** (beside **Minimise**, when the pane
  has two tabs or more) move the tab on screen into a new pane beside or
  below, up to four panes, for example two by two: a test editor next to
  the pipeline it answers over, or two pipeline editors (a pipeline and
  the one it calls), each with its own draft, preview and **Save**. Each
  pane has its own tabs, **Close** and **Save**. Drag a title along its
  row to reorder it or onto another pane to move it; drag the line
  between panes to share the room, and double-click it for half and
  half. A new tab opens in the pane you last worked in, and **Close** and
  × act there. A tab lives in one pane: opening it again
  selects it where it is. A pane whose last tab goes is removed and its
  neighbour takes the room; **Merge panes** puts every tab back in one. A
  pipeline's preview runs the unsaved draft of a pipeline it calls, or
  of one around it, that is open beside it
  ([previewing against the recorded exchange](pipelines.md#previewing-against-the-recorded-exchange)).
- A link inside a tab to another page (a test's **Edit** link when the
  test belongs to another page's dialog) moves the page behind and
  minimises the Workbench.
- The tabs belong to the browser tab. A reload brings them back in their
  panes; following a link or typing an address shows that page with the
  tabs minimised; signing out closes them, and so does switching tenant,
  unless the Workbench has a name (below). **Back**
  goes to what you were looking at before you switched or opened a tab:
  the previous tab, or the page with the Workbench minimised. Back to a
  page shows it as you left it: minimised there, the Workbench stays
  minimised. **Forward** returns. Neither opens or closes a tab, and a tab closed since is
  skipped. A link such as `/monitor?trace=<id>` or `/tests/<id>/edit`
  opens its tab and leaves the page at its list.

### Named Workbenches

Give the Workbench a name, such as `erp` or `google`, to keep its tabs
and come back to them later, much as you keep a terminal session for each
thing you work on. The **Workbench** button in the header, and the name
button at the left of the Workbench's own tab row, open the list of your
Workbenches in the tenant you are in.

- Unnamed, the Workbench is **Scratch**: as described above, its tabs
  last as long as the browser tab. **Save these tabs as…** names it (or
  **New Workbench…**, with no tab open), and from then on every change
  is kept: the tabs, the panes and how they are split. Nothing in a tab
  is kept with it but what it shows: a tab opens again from the
  pipeline, test or exchange it shows, and an editor's unsaved changes
  stay its draft.
- Click a Workbench in the list to open it, the one you are on too when
  it is minimised. Its tabs replace the ones on screen, without asking:
  an editor with unsaved changes keeps them as its draft. One with no
  tab opens empty, ready for the next thing you open.
- The ring at the left of a row makes that Workbench the active one
  without opening it: minimised, it stays minimised, and the next
  pipeline, test or exchange you open goes into it. The active one has a
  check. Scratch's tabs are kept aside while a named
  Workbench shows, so switching back to **Scratch** brings them back.
  A tab that no longer opens (its pipeline deleted, its exchange past
  the retention) is left out, and you are told how many were.
- With a named Workbench on screen, the list also offers **Rename**,
  **New Workbench…**, which starts another with no tab, and **Delete**,
  which deletes the name but leaves its tabs open, in Scratch.
- A named Workbench is on screen in one browser tab at a time. Choosing
  in a second browser tab one that the list marks **other tab** moves it
  there, with every change made in the first: the first keeps its tabs,
  in Scratch, and says so. Reloading a browser tab, or duplicating one,
  never takes a Workbench from another tab; the copy keeps its tabs in
  Scratch.
- A new browser tab, or a new sign-in, shows your latest named Workbench
  that no other browser tab shows, minimised. Switching tenant keeps the
  named Workbench on screen and does the same in the other tenant;
  switching back brings the first one back.
- Your named Workbenches are your own: no other member sees them.

### Dialogs opened from dialogs

A dialog that opens another outside the Workbench, such as the
certificate dialogs, stacks the new one on the first. A strip of titles
above the dialog lists the stack with the open one highlighted: click a
title to switch to it, × to drop it, **Close all** to go back to the page.
**Close** and **Escape** close the top dialog and show the one beneath. A
second dialog keeps the top-left corner of the first; on a phone a dialog
stays at the bottom of the screen. Where an operator has switched the
Workbench off (`WORKBENCH_ENABLED=false`), traces, executions and editors
stack this way too.

A test execution's **Show in Test** opens that run in the test editor's
**Executions** tab on the same [**Tests**](app:/tests) page, stacked on
the execution: closing the editor shows the execution again.

### Keyboard shortcuts

Press **G**, then within one second a second key:

| Keys        | Goes to                                          |
|-------------|--------------------------------------------------|
| `G L`       | [Live](app:/monitor)                             |
| `G S`       | [Search](app:/search)                            |
| `G T`       | [Tests](app:/tests)                              |
| `G P`       | [Pipelines](app:/pipelines)                      |
| `G R`       | Resources, when the navigation shows it          |
| `G A`       | Admin (the same target as the link)              |
| `G ,`       | [Settings](app:/settings)                        |
| `G D`       | Docs (this guide)                                |
| `G ?`       | Opens or closes the assistant, when its button shows |
| `G 1`–`G 9` | The first to ninth tab of the current page       |

Tab buttons show their `G N` hint. While a dialog or the Workbench is
open, `G 1`–`G 9` switch its own tabs (a Workbench tab's sub-tabs), and
the page's tabs underneath it lose their hints until it closes. Shortcuts do nothing while a field
has focus or a modifier key is held, so typing `g` into a filter is safe.

**Cmd+Enter** (**Ctrl+Enter** on Windows and Linux) presses **Refresh**
on a list and **Search** on [Search](app:/search), also from a filter
field. In a dialog it presses the dialog's own button, if it has one. It
does nothing in a multi-line field or a code editor.

## Where to go next

Read the Basics pages in this order:

1. [Connecting clients](connecting-clients.md): setting up a tool,
   trusting the tenant CA, and choosing how connections authenticate.
2. [Recording and the monitor](recording.md): what an exchange contains
   and how to read the HTTP tab.
3. [The other monitor tabs](monitor-tabs.md): WebSocket, connections,
   passthrough hosts, SSL errors and metrics.
4. [Searching recorded traffic](search.md): finding exchanges across the
   whole history.
5. [Troubleshooting HTTPS](troubleshooting-https.md): why an HTTPS host
   is not recorded, or fails.
