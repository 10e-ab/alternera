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

- A running proxy ([Installing and starting](installing.md)). The forward
  proxy listens on port `8888`, the web application on port `4000`.
- A user account that is a member of at least one tenant. The tenant is
  the unit everything is recorded under; an installation without the
  `multi_tenant` gate has exactly one, which the admin account belongs
  to.
- A client that honours proxy settings. `curl` is enough for this page.

## Sign in

A fresh installation opens on **First-run setup** at `/setup` until
someone claims it: an optional **License key** (in an edition that
takes a licence), the login (the fixed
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

The proxy forwards the request upstream (the server the request is
for), returns the response to `curl`, and records both as one
**exchange**. Open the monitor with the
[**Live**](app:/monitor) link: the exchange is the top row.

Run it on the proxy's own machine the first time. An installation
whose first-install seed was run
([the first start](installing.md#the-first-start)) has one client,
**Localhost Client**, which admits connections from `127.0.0.1`
without credentials; from any other address the proxy
answers `407 Proxy Authentication Required` until a client admits
the client (see
[how the proxy knows the tenant](#how-the-proxy-knows-the-tenant)).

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

Every inbound connection is attributed to a tenant through a client
of that tenant, by the client's source address, a
`Proxy-Authorization` password or a client certificate.
[Authentication methods](connecting-clients.md#authentication-methods)
explains how to set one up.

## Finding your way

### The sidebar

The sidebar down the left side is on every page. From the top:

* One chip says where you are: the [tenant](#the-tenant-switcher) (with
  the `multi_tenant` gate) and, on the pages that have one, the
  environment
  ([Saved and Live](variables-and-auth-profiles.md#saved-and-live)),
  **Any** when the page shows every environment. Each half opens its own
  menu.
* **Search or jump to…** opens [the command
  palette](#the-command-palette).
* The sections, in groups. **Traffic:** [**Live**](app:/monitor) (the
  monitor) and [**Search**](app:/search). **Build:**
  [**Pipelines**](app:/pipelines), [**Tests**](app:/tests),
  [**Migrations**](app:/migrations) and **Resources** (with the
  `resources` gate and a resource package in the build).
  **Landscape:** [**Systems**](app:/systems) and
  [**Specs**](app:/specs), what everything does today with the requests
  and tasks beside it. **Operations:** [**Alerts**](app:/alerts) with the
  number of open alerts nobody has, and the Observatory when it is on. A
  section whose feature is off for the tenant is left out.
* At the foot, always in view: the **Workbench**
  ([the Workbench](#the-workbench)) with its number of tabs,
  [**Settings**](app:/settings), **Admin**, **Docs**, which opens this
  guide, and your name, which opens a menu with who is signed in, the
  theme (light, dark or following the system), the text width and **Sign
  out**.

**Fold sidebar**, the last row, narrows the sidebar to a strip of icons;
point at one to read its name. The tenant shows as its initials and the
environment by its colour and name. The same button unfolds it. The choice is
kept in this browser. The sidebar folds by itself in a window narrower
than 1100 pixels, or than 1440 while the assistant is open beside the
page.

In a section with tabs the sidebar lists those in place of the menu above:
**HTTP**, **WebSocket Sessions** and the rest in [**Live**](app:/monitor),
for example, which **G 1** to **G 9** open. A page with sections of its own,
such as [**Settings**](app:/settings), the tenant page, a system, a spec or
a request, lists them there too. **Main menu** at the top of the list shows
the menu again without leaving the page, and the menu's highlighted entry
brings the page's list back. Under that list many pages have quick filters,
such as **Failing** in [**Pipelines**](app:/pipelines) or **Open** in
[**Alerts**](app:/alerts), each with how many rows it leaves. The list's
heading folds it to the one you are in, which this browser remembers. A page that is one of a list
also has a row that leaves it for that list: **Back to Systems** on a
system's page, **Back to Users** on a user's.

A bar over the page names the section you are in and holds the
**Assistant** button, for a super admin while the assistant is available
([who sees it](assistant.md#who-sees-it)). On a phone the bar also has a
**Menu** button (three lines), which opens the sidebar over the page;
**Escape** or a tap beside it closes it.

**Admin** opens your current [tenant's page](app:/tenants/{tenant}) (its
pages need a tenant admin), or the [Admin page](app:/admin) for a super
admin on an installation with the `super_admin_bypass` gate; without a
current tenant it is not shown. The keyboard shortcuts and the command
palette reach every section and menu entry at any width. The links keep
the current page's query string, which is how a tenant chosen for one
browser tab follows you from page to page.

### The tenant switcher [pro]

With the `multi_tenant` gate on, the chip at the top of the sidebar names
the current tenant (**Select Tenant** when there is none) and lists every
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

**Command K** (**Control K** elsewhere), or **Search or jump to…** in
the sidebar, opens a palette that fuzzy-searches
everything visible on the current page and the sidebar's entries: links, buttons, fields,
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
and leaves out the page underneath it, apart from the sidebar.
**Switch Workbench: <name>** opens another of your
[named Workbenches](workbench.md#named-workbenches), or **Scratch**, from
anywhere.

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
pipeline, a test. There is nothing to switch on: opening one of these
from [**Live**](app:/monitor), [**Search**](app:/search),
[**Tests**](app:/tests) or [**Pipelines**](app:/pipelines) adds a tab,
and the page behind stays as it was. **Minimise** or **Escape** hides
the tabs without closing them, and the **Workbench** button in the
sidebar brings them back. The tabs can be split into panes and
kept under a name to come back to later;
[The Workbench](workbench.md) describes all of it.

### Keyboard shortcuts

Press **G**, then within one second a second key:

| Keys        | Goes to                                          |
|-------------|--------------------------------------------------|
| `G L`       | [Live](app:/monitor)                             |
| `G S`       | [Search](app:/search)                            |
| `G T`       | [Tests](app:/tests)                              |
| `G P`       | [Pipelines](app:/pipelines)                      |
| `G R`       | Resources, when the navigation shows it          |
| `G Y`       | [Systems](app:/systems)                          |
| `G W`       | [Specs](app:/specs): specs, requests and tasks   |
| `G E`       | [Alerts](app:/alerts)                            |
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
