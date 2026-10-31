---
title: Your account
section: Basics
order: 6
summary: Personal preferences, your password, your API keys and the tenant CA download, all on the Settings page.
verified: "0.1.0"
---

The [**Settings**](app:/settings) page (`/settings`) holds what belongs
to you rather than to a tenant: display preferences, your password, the
API keys you own and the CA to install on your machines. It has four
tabs — [**Personal Settings**](app:/settings?settings_tab=user),
[**Security**](app:/settings?settings_tab=security),
[**API & Integration**](app:/settings?settings_tab=api) and
[**SSL Certificates**](app:/settings?settings_tab=certificates) — and
the active tab is part of the URL (`settings_tab`, ids `user`,
`security`, `api`, `certificates`), so a link can open a particular one.
You can change your own email address on the
[**Security**](app:/settings?settings_tab=security) tab — the new
address has to be confirmed from a link we email to it, and your
current address keeps working until you click that link. Your name is
not editable here: only an installation administrator changes it, from
[the user's page](admin-users-and-tenants.md#a-users-page). Tenant-wide
settings live on the tenant's own page; see
[tenant settings](tenant-settings.md).

## Personal settings

### Timezone and monitor pausing

The [**Personal Preferences**](app:/settings?settings_tab=user) card has
four settings saved together with **Save Preferences**:

| Setting | Effect |
|---|---|
| **Display Timezone** | Timestamps in tables — monitor rows, search results, connections, executions, your API keys' expiry — are shown in this timezone, and column headers name its abbreviation. The list is a fixed set of about eighty zones; dates on the SSL Certificates tab and a key's creation date stay in UTC. |
| **Default editor layout** | The layout pipelines and tests open in: **Horizontal**, **Vertical**, **Parallel** or **Text**. Not set by default: pipelines open on the canvas, in the orientation last used in this browser, and tests in Parallel. It applies when the address names no layout, so the layout you pick while working goes along with you as before; saving a new default clears that pick. A layout an item does not offer falls back: a new pipeline and an earlier revision open on the canvas, and a probe, which has no canvas, in Parallel. |
| **Auto-pause live updates when expanding rows** | Off by default. On the monitor, expanding a row pauses the live stream and collapsing the last expanded row resumes it, so the row you are reading does not scroll away. |
| **Pause live updates when window loses focus** | On by default. A hidden browser tab always pauses the monitor; this setting also pauses it when the window loses focus while it stays visible, as on a second monitor, and resumes when focus returns. |

Both pause preferences are described from the monitor's side under
[live updates and pausing](recording.md#live-updates-and-pausing).

### Light and dark theme

**Theme Preference** below the form offers **Light theme**, **Dark
theme** and **System theme (follows OS setting)**. The choice is stored
in the browser, not in your account, and this card is the only place to
change it.

### Assistant

A super admin also sees an **Assistant** card, for the
[assistant](assistant.md), on the
[**User**](app:/settings?settings_tab=user) tab. **Backend** is the
[backend](assistant.md#backends) your new conversations run on, among
those the installation has ready; **Installation default** follows the
default a super admin set. A conversation keeps the backend it started on.
**Assistant works in** is the folder on the proxy's machine the
assistant's coding agent may work in, and **Extra folders** lists more;
both are empty by default, which leaves the agent with the proxy's tools
only, and they apply only to the coding agent (local CLI): an API backend
has no file or command tools, and the card says so when one is chosen. A
folder must be an absolute path to a directory the proxy can read. With a
folder set, every write and command the agent wants waits for your answer
in the sidebar; see [files and commands](assistant.md#files-and-commands).
**Save** stores both.

## Security

### Changing your password

[**Change Password**](app:/settings?settings_tab=security) takes your
**Current Password**, a **New Password** of at least 8 characters and
its confirmation. A wrong current password answers "Current password is
incorrect". The change applies to the web application login only: proxy
users have their own passwords, managed by a tenant admin under the
tenant's [Proxy Users](app:/tenants/{tenant}?tenants_tab=proxy) tab, and
API keys are separate credentials. Saving signs you out of every
session, this one included, and lands you on the sign-in page with
"Password changed — sign in with your new password".

If you have forgotten the password, use **Forgot your password?** on the
sign-in page where the installation sends email. Where it does not, the
link is absent: ask a super admin to set a new password for you
([setting a user's password](admin-users-and-tenants.md#setting-a-users-password)).
You sign in with the one they give you and are asked to replace it at
once.

### Changing your email [pro]

Changing your email needs the `multi_user` gate: without it the
installation has one user, who signs in with the username `admin`, and
the card is not shown. Your email address is your login, so
[**Change Email Address**](app:/settings?settings_tab=security) asks for
the **New Email Address** and your **Current Password**; a wrong one
answers "Current password is incorrect".

What happens next depends on whether the installation sends email
(the **Email** card of the Admin Panel's
[**System**](app:/admin?admin_tab=system) tab, see
[what turning email off changes](admin-users-and-tenants.md#what-turning-email-off-changes)).

With email off there is no link to click, so the change applies
immediately: once the password is accepted the new address is your
login, the card toasts "Email address changed to …" and shows the new
address, and you stay signed in. The button reads **Change Email
Address**. Check the address before you submit; a typo becomes your
login, and only a super admin can correct it from your user page.

With email enabled nothing changes when you submit. A confirmation link is sent to the new
address, and only clicking it moves your login — until then you keep
signing in with the old address, so a typo costs you nothing and an
address you cannot read never becomes your login. The card says which
address the link went to.

With email enabled your current address is told as well, while the change can still be
stopped. Changing the address needs the account password, so a message
you did not ask for means someone else knows it: change your password
and tell an administrator.

Because this is the one place where what you type decides where the
application sends mail, requests are limited to one a minute; a second
one inside that window answers "Wait a minute before requesting another
email change". An address that is blank, or that has no `@`, is refused
outright.

This matters most on an installation that ran without a licence key
before it was licensed. Its admin still carries the seeded address
`admin@example.com`, which is nobody's mailbox: password reset has
nowhere to go until you replace it here. The username `admin` keeps
working until you do, and stops once the address has changed
(confirmed, when email is enabled) — see
[licensing an installation](admin-users-and-tenants.md#licensing-an-installation).

The confirmation link is only as reliable as the mail server the
installation was given. Where none was configured the link is never
delivered, and this card cannot finish the change. A super admin on a
licensed installation has a second route that needs no mail: **Edit**
under **User Details** on
[their own page in the Admin Panel](admin-users-and-tenants.md#a-users-page),
which writes the new address straight away without confirming it.

Certificates are not on this tab: the current tenant's CA is downloaded
from the [SSL Certificates](#ssl-certificates) tab.

## API keys and integrations

[**My API Keys**](app:/settings?settings_tab=api) lists every key you own,
across your tenants: **Name** with the creation date, **Client ID** (the
key's id, with a copy button), **Tenant** (with the `multi_tenant`
feature; a **Super Admin** badge for a tenant-less key), **Role**,
**Expires** and **Status** (**Valid**, **Expired** or **Disabled**), ten
per page. Each row can be edited (name, role and a super-admin key's
default tenant — never the tenant), regenerated, revoked or deleted; see
[the API](api.md#api-keys).

**Generate API Key** asks for:

- **Key Name (Optional)** — a label such as *CI pipeline*.
- **Tenant** — which of your tenants the key acts in. A super admin can
  leave it at **— No tenant (Super Admin key) —** for an installation-wide
  key, and then also pick a **Default Tenant (Optional)** where MCP
  sessions start. Both selects need the `multi_tenant` feature, and the
  tenant-less key the `super_admin_bypass` gate as well; without
  `multi_tenant` the key is bound to your current tenant.
- **Role** — what the key may do in that tenant: **Log Viewer**, **Test
  Admin** or **Administrator**, or **Super Admin** for a tenant-less key.
  The roles offered never exceed your own membership in the tenant.
- **Expires In** — 7, 30 (default), 90 or 180 days, or 1 year.

The key itself is displayed once, on the confirmation dialog, with a copy
button; only a hash is stored, so a lost key has to be regenerated:
**Regenerate** replaces the key with a new one — same name, role and
tenant, a new secret, expiry and Client ID — and deletes the old record.
**Revoke** disables a key without deleting its record. The rules, the
tenant page's view of the same keys and the API itself are on
[the API](api.md#api-keys).

An API key authenticates both programmatic surfaces: the JSON:API
described in [the API](api.md#api-keys), and the MCP server that lets an
AI assistant operate the proxy, described in [using MCP](mcp.md). The
same key works for either, with the role and tenant it was created with.

## SSL certificates

The [**SSL Certificates**](app:/settings?settings_tab=certificates) tab
is about trusting the current tenant's certificate authority on your own
devices. The proxy signs the certificate of every intercepted HTTPS host
with that CA, so a client that does not trust it cannot complete a
single intercepted handshake. Each tenant uses its own CA; there is no
shared application CA.

The tab shows the tenant's active CA with its **Valid Until** date, the
first 32 characters of its fingerprint, and a **Download CA** button that
serves it as a PEM file named `<name>-CA.pem`. If the tenant has no
active CA, an amber card says **No active CA — HTTPS interception
disabled** and links to the tenant's
[**Certificates**](app:/tenants/{tenant}?tenants_tab=certificates) tab,
where an administrator creates and activates one — see
[tenant CA](certificates.md#tenant-ca).

Below the download are two collapsed guides:

- **How to Install the Certificate**, one tab per platform: macOS,
  Ubuntu/Debian, RHEL/Fedora, Windows, Java, Chrome (Linux), Firefox,
  Android and iOS. Each is a numbered walk-through with the exact
  commands or dialogs, using the file name you just downloaded, and
  every command has a copy button. Windows wants the file renamed from
  `.pem` to `.crt` first; Chrome on Linux and Firefox use `certutil`;
  Android trusts a user-installed CA for browsers only; iOS needs
  **Full Trust** enabled after installing the profile. The steps name
  your CA and its download file.
- **Configure Your Tool to Use the Proxy**, for Postman, ReadyAPI,
  SoapUI, Insomnia, curl, a terminal (environment variables), Java,
  Node.js, npm, Maven, Gradle, IntelliJ and Chrome. The guides assume
  the proxy at `localhost:8888`; substitute your own host and port. For
  curl that is `--proxy http://localhost:8888 --cacert <file>`.

**Tenant Certificates** lists every CA the tenant has, active or not,
with its type, validity and fingerprint, a **Download CA** button each
and, for a CA that has already signed host certificates, a green
**Bundle (n)** button that downloads those as one
`domain-certificates-<id>.pem`. In **Record Selected** recording mode
with recorded hosts configured, a **Recorded Hosts Bundle** card offers
**Download Bundle** (`domain-certificates-bundle.pem`) holding only the
certificates of the hosts you record. Both bundles cover hosts already
accessed through the proxy and are counted when the tab opens, so
download again after visiting new hosts. The downloads follow the tenant
the page is showing, so they work on a Settings page opened for any
tenant you are a member of; one you cannot reach is refused and returns
you to the page. The condensed install and
tool guides are in [connecting clients](connecting-clients.md). The CA is
per tenant: after switching tenants, come back here for the other
tenant's CA.
