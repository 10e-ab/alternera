---
title: Your account
section: Basics
order: 8
summary: Your preferences, your sign-in and API keys, and the certificates to install, all on the Settings page.
verified: "0.9.0"
---

The [**Settings**](app:/settings) page holds what belongs to you rather
than to a tenant, and follows you across tenants. The sidebar
lists its pages in groups:

- **You:** [**Preferences**](app:/settings?settings_tab=preferences) and,
  when the assistant is offered to you,
  [**Assistant**](app:/settings?settings_tab=assistant).
- **Sign-in:** [**Email address**](app:/settings?settings_tab=email),
  [**Password**](app:/settings?settings_tab=password) and
  [**Your API keys**](app:/settings?settings_tab=api).
- **Your machines:**
  [**Certificates to install**](app:/settings?settings_tab=certificates).

The line under the page title shows your email address, how many API
keys you have and how many tenants you belong to; each opens where
those are. The tenant count opens the current tenant's page when you
administer it.

Your name is not editable here: an installation administrator changes
it on [the user's page](admin-users-and-tenants.md#a-users-page).
Tenant-wide settings are on the tenant's own page; see
[tenant settings](tenant-settings.md). A link to the page's old tabs
still works: **Personal Settings** opens Preferences and **Security**
opens Password.

## Preferences

[**Preferences**](app:/settings?settings_tab=preferences) has four
settings and the theme, under **Display** (timezone, editor layout and
theme) and **Live updates** (the two pauses). Each setting is saved the
moment you change it, and **Saved** shows in the card's header; there is
no Save button. A failed save says so in a message and leaves the stored
value as it was. Each setting has one line of help under it, and
**More** opens the rest where there is more to say.

| Setting | Effect |
|---|---|
| **Display timezone** | Timestamps in tables — monitor rows, search results, connections, executions, your API keys' expiry — are shown in this timezone, and column headers name its abbreviation. The list is a fixed set of about eighty zones. Dates on the Certificates to install page and a key's creation date stay in UTC. |
| **Default editor layout** | The layout pipelines and tests open in: **Horizontal**, **Vertical**, **Parallel** or **Text**. Not set by default: pipelines open on the canvas, in the orientation last used in this browser, and tests in Parallel. It applies when the address names no layout, so the layout you pick while working still goes with you; saving a new default clears that pick. Where an item does not offer the layout, as for a new pipeline or an earlier revision, it opens on the canvas. |
| **Pause live updates when expanding rows** | Off by default. On the monitor, expanding a row pauses the live stream and collapsing the last expanded row resumes it, so the row you are reading does not scroll away. |
| **Pause live updates when the window loses focus** | On by default. A hidden browser tab always pauses the monitor; this also pauses it when the window loses focus while it stays visible, as on a second monitor, and resumes when focus returns. On a multi-monitor setup, where the browser stays visible while another window has the focus, it may not catch every change of focus. |

Both pause preferences are described from the monitor's side under
[live updates and pausing](recording.md#live-updates-and-pausing).

### Light and dark theme

**Theme** under Display has three buttons: light, dark and
system (follows the OS setting). The menu under your name in the
sidebar has the same three. The choice is stored in the browser,
not in your account.

## Assistant

When the [assistant](assistant.md) is offered to you in your current
tenant, Settings also has an
[**Assistant**](app:/settings?settings_tab=assistant) page. **Backend** is
the [backend](assistant.md#backends) your new conversations run on, among those offered to you; a
conversation keeps the backend it started on. **Suggest in the Text
layouts of pipelines and tests** lets you turn off, for yourself, the
suggestions at the cursor that send the text around it to your API
backend; the tenant can turn them off for everyone. **Run without
asking** picks kinds of the assistant's actions that run without a
permission card in the sidebar, among those the tenant lets members
skip; where it lets them skip none, the page says so instead (see
[running them without asking](assistant.md#running-them-without-asking)).
Like the preferences, each change is saved at once and **Saved** shows
in the card's header. The folders the assistant's coding agent may work in are the
installation's, set on the Admin page's
[Assistant](admin-users-and-tenants.md#assistant) page; see
[files and commands](assistant.md#files-and-commands).

## Email address [pro]

Changing your email needs the `multi_user` gate: without it the
installation has one user, who signs in with the username `admin`, and
the page is not shown. Your email address is your login, so
[**Email address**](app:/settings?settings_tab=email) asks for
the **New Email Address** and your **Current Password** ("Current
password is incorrect" otherwise), and changes nothing until you press
its button. A blank address or one without `@`
is refused, and you can ask once a minute ("Wait a minute before
requesting another email change"), since what you type here decides
where the application sends mail. After five wrong passwords, here or
under **Password**, you wait before the next try, longer each time, up to
five minutes. When your address changes, links mailed to the old one
stop working.

What happens next depends on whether the installation sends email (the
Admin page's [**Email**](app:/admin?admin_tab=email) page; see
[what turning email off changes](admin-users-and-tenants.md#what-turning-email-off-changes)):

- **Email off.** Nobody can prove that they read a new address, so only a
  super admin changes their own; for everyone else the page says to ask
  one. For a super admin the button reads **Change Email Address** and the
  change applies at once: the new address is your login as soon as the
  password is accepted, the page toasts "Email address changed to …" and
  shows the new address, and you stay signed in. Check the address before
  you submit: a typo becomes your login, and only a super admin can
  correct it from your user page.
- **Email enabled.** The button reads **Send Confirmation Link** and
  nothing changes yet. A confirmation link goes to the new address, and
  only confirming it, in a browser signed in as you, moves your login;
  until then you sign in with the old address. Opened anywhere else, the
  link asks you to sign in first and then brings you back to confirm.
  Confirming signs nobody in, and lands on Settings. A typo sends the link
  to someone else, who cannot confirm it without your password; send a
  new change to the right address. The page says which address the link
  went to. Your current address gets a notice too: the change needs
  your password, so a notice you did not ask for means someone else
  knows it. Change your password and tell an administrator.

An installation licensed after running without a key still has the
seeded address `admin@example.com` on its admin, which is nobody's
mailbox, so replace it here. The username `admin` keeps working until
the address has changed (confirmed, when email is enabled); see
[licensing an installation](admin-users-and-tenants.md#licensing-an-installation).

Where the installation's mail server does not deliver, the link never
arrives and this page cannot finish the change. A super admin on a
licensed installation can instead use **Edit** under **User Details** on
[their own page under Admin](admin-users-and-tenants.md#a-users-page),
which writes the new address at once, unconfirmed.

## Password

[**Password**](app:/settings?settings_tab=password) takes your
**Current Password**, a **New Password** of at least 8 characters and
**Confirm New Password**. A wrong current password answers "Current
password is incorrect". The change applies to the web application login
only: clients have their own passwords, managed by a tenant admin on
the tenant's [**Clients**](app:/tenants/{tenant}?tenants_tab=clients) section.
Saving signs you out of every
session, this one included, and lands you on the sign-in page with
"Password changed — sign in with your new password". It also disables
every API key you hold, since a key can be had for a password: the
keys stay listed as disabled, and the
[command-line client](cli.md) has to `login` again. A reset by email or
by an administrator does the same.

If you have forgotten the password, use **Forgot your password?** on the
sign-in page where the installation sends email. Where it does not, the
link is absent: ask a super admin to set a new password for you
([setting a user's password](admin-users-and-tenants.md#setting-a-users-password)).
You sign in with the one they give you and are asked to replace it at
once.

## Your API keys

[**Your API keys**](app:/settings?settings_tab=api) lists every key you
own, across your tenants, with its **Tenant**, **Role**, **Expires** and
**Status**. **Generate API Key** creates one for a tenant and a role no
higher than your own there; the key is shown once. Each row can be
edited, regenerated (which also extends it), revoked or deleted.

One key authenticates both programmatic surfaces, the JSON:API and the
MCP server, with the role and tenant it was created with. The fields,
the rules and a recipe for a CI job are under
[API keys](api.md#api-keys); connecting an AI assistant is on
[using MCP](mcp.md).

## Certificates to install

The [**Certificates to install**](app:/settings?settings_tab=certificates) page
gives you the current tenant's certificate authority, which your clients
must trust for intercepted HTTPS; how to install it is under
[trusting the tenant CA](connecting-clients.md#trusting-the-tenant-ca).

The page shows the tenant's active CA with its **Valid Until** date, the
first 32 characters of its fingerprint, and a **Download CA** button that
serves it as `<name>-CA.pem`. If the tenant has no active CA, a card says
**No active CA — HTTPS interception disabled** and links to the tenant's
[**Domain**](app:/tenants/{tenant}?tenants_tab=certificates) certificates
page, where an administrator creates and activates one; see
[tenant CA](certificates.md#tenant-ca).

Below the download are two collapsed guides. **How to Install the
Certificate** has a tab per platform (macOS, Ubuntu/Debian, RHEL/Fedora,
Windows, Java, Chrome (Linux), Firefox, Android and iOS) with the exact
commands, using the downloaded file's name, each with a copy button.
**Configure Your Tool to Use the Proxy** covers common API clients,
curl, a terminal, Java, Node.js, npm, Maven, Gradle, IntelliJ and
Chrome, assuming the proxy at `localhost:8888`.

**Tenant Certificates** lists every CA the tenant has, active or not,
with its type, validity and fingerprint and a **Download CA** button.
A CA that has already signed host certificates also has a **Bundle (n)**
button that downloads them as one `domain-certificates-<id>.pem`. In
**Record Selected** recording mode with recorded hosts configured, the
**Domain Certificate Bundle** card's **Download Bundle**
(`domain-certificates-bundle.pem`) holds only the certificates of the
recorded hosts. Bundles cover hosts already reached through the proxy
and are counted when the page opens, so download again after visiting new
hosts. The downloads follow the tenant the page is showing, so they work
on a Settings page opened for any tenant you are a member of; one you
cannot reach is refused and returns you to the page.
