---
title: Users and tenants
section: Installation administration
order: 40
summary: Create and disable user accounts and tenants from the Admin Panel, and what a super admin can do.
verified: "0.1.0"
licensed: multi_user
---

The [**Admin Panel**](app:/admin) (`/admin`, the **Admin** link in the
navigation bar, shortcut `G A`) manages the installation as a whole:
every tenant, every user account, the installation's own notifications,
the licence key and, with the `multi_user` feature, outbound email, on
five tabs (`?admin_tab=tenants`, `users`, `notifications`, `license`,
`system`). It opens only for a super admin on an
installation where the `super_admin_bypass` feature is licensed; anyone
else is sent to the monitor with "You must be a super admin to access
this page" — see [Super admins](#super-admins). Everything a tenant
admin manages inside one tenant (members, proxy users, settings) lives on
[the tenant's own page](app:/tenants/{tenant}) instead; see
[Members and proxy users](members-and-proxy-users.md#members-and-roles).

## Users [pro]

The [**Users**](app:/admin?admin_tab=users) tab lists every account, 20
per page, newest first. The **User**, **Created** and **Last Sign In**
headers sort, the search box matches the email or the name as you type,
and the panel above the table counts **Showing n of m users**; search,
sort and page live in the URL. Each row shows:

| Column          | Meaning                                                            |
|-----------------|--------------------------------------------------------------------|
| User            | Email and name (**No name** when none is set)                      |
| Status          | **Active** or **Disabled**, plus a **Super Admin** badge           |
| Email Confirmed | **Confirmed**, or **Pending** until the confirmation email is used; the column is absent while [email is off](#what-turning-email-off-changes) |
| Tenants         | How many tenant memberships the user holds                         |
| Created         | When the account was created                                       |
| Last Sign In    | Last successful password sign-in, or **Never**                     |

Click a row to open [the user's page](#a-users-page).

### Creating a user

Creating users needs the `multi_user` feature on top of the panel's own
gate; without it **New User** is not offered. **New User** opens a form with **Email Address**, **Name (Optional)**,
**Password** (at least 8 characters) and **Confirm Password**. The
account is created immediately and can sign in with that password.
When [email is enabled](#system) it gets a **Confirm your email
address** message and shows **Pending** until the link is used; with
email off nothing is sent and the confirmation status is not shown. It
belongs to no tenant yet: add it from a
tenant page's
[**Tenant Members**](app:/tenants/{tenant}?tenants_tab=members) tab (see
[Members and proxy users](members-and-proxy-users.md)), or it signs in
to an empty application.

### Disabling a user

**Disable User** on the user's page keeps the account and its memberships
but refuses sign-in, password changes and password resets. Every session
of that user ends at once — an open page is sent to the sign-in screen —
and the tokens it held stay dead even after **Enable User**, which
otherwise reverses the disable. You cannot disable or delete your own
account; the page says **This is your account** instead of showing the
buttons.

### Deleting a user

**Delete User** removes the account after "Are you sure you want to
delete this user? This action cannot be undone." Cached API-key
authentications for that user are revoked at the same time.

## Signing in and passwords

This section applies to every installation; only emailed resets need a
feature, `multi_user`.

### Passwords

Users change their own password under
[**Settings → Security**](app:/settings?settings_tab=security) (see
[Your account](your-account.md#security)); the change signs them out of
every session, the one they used included. From the
[Admin Panel](app:/admin), **Send Password Reset** on a user's page
emails a reset link with the `multi_user` feature and
[email enabled](#system). Without the feature the button sends nothing
and says so: "Email-based password reset is off on this installation.
Reset the admin password from the server console instead"; with the
feature but email off the button is not offered at all. **Set
Password** on the same page needs no email: a super admin types a new
password for someone else (see [setting a user's password](#setting-a-users-password)).
The public **Forgot your password?** form is absent without `multi_user`, where
the sign-in page names the console command instead, and absent while
email is off.

### Resetting a forgotten password

With the `multi_user` feature and [email enabled](#system): on the
sign-in page click **Forgot your password?**, enter the account's email and press **Request reset
link**. The **Reset your password** email carries a link to a page
where you type the new password and press **Change password**; the
reset also confirms the address, and a disabled account is refused. An
address gets one reset email a minute; asking again sooner shows the same
confirmation and sends nothing. A
super admin can send the same email for someone else with **Send
Password Reset** on [the user's page](#a-users-page). Without
`multi_user` there is no email reset: the sign-in page shows the console
command described next. With `multi_user` but email off there is no
email reset either: the link is not shown and a reset request is
ignored without saying so. The way back in is then a super admin, who
sets a new password with **Set Password** on
[the user's page](#setting-a-users-password).

### The first sign-in and the console reset

A fresh installation has one account, a super admin, with no usable
password. Until someone sets one, the sign-in page redirects to
`/setup`, where the first visitor claims the installation: an optional
**License key**, verified as you paste it; with the `multi_user` feature
an **Email (your login)** field prefilled with the seeded
`admin@example.com` for you to replace, without it a read-only
**Username** of `admin`; and the **Administrator password** with its
confirmation, at least 8 characters. **Set password and finish setup**
stores the key, sets the password and returns to the sign-in page. Do
this before exposing the instance to a network: the claim is one-shot
and logged with the client's IP, but whoever gets there first owns the
installation. Without the `multi_user` feature the login is the
literal username `admin`, whatever the account's email says; with it,
the email — though `admin` keeps working until that email is changed
away from the seeded one, so licensing an installation set up without a
key does not move the login out from under you (see
[licensing an installation](admin-users-and-tenants.md#licensing-an-installation)).

The password of the super admin can always be reset from the server
console, whether or not the web reset works:

```bash
# source checkout — safe while the server runs
mix alternera_proxy.reset_admin_password
mix alternera_proxy.reset_admin_password --email admin@example.com

# compiled release
bin/alternera_proxy rpc "AlterneraProxy.Admin.reset_admin_password()"
```

The command prints a fresh random password once, revokes every existing
session of that user, and marks the password as temporary: the next
sign-in is forced through **Change password** before anything else is
reachable. With more than one enabled super admin the email is required;
the command lists the accounts, marks the one `admin` signs in as, and
changes nothing until one is named. If no
enabled super admin is left it re-enables the only disabled one before
resetting; a disabled account named by email is re-enabled only when no
enabled super admin remains, otherwise the command says to enable it
from the [Admin Panel](app:/admin) first. Shell access already owns the
installation, and a disabled sole admin must not be a permanent lockout.

## Tenants [pro]

A tenant owns its own traffic, pipelines, tests, members and settings; traffic
recorded in one tenant is invisible from another. The seeds create one
tenant, **Default Organization**, with the bootstrap admin as its tenant
admin. Working in more than one tenant needs the `multi_tenant` feature:
without it members cannot be added or switched, and a user can only work
in the first tenant they belong to.

The [**Tenants**](app:/admin?admin_tab=tenants) tab lists tenants with
**Tenant** (sortable), **Status** (**Active** / **Disabled**),
**Members** and **Created** (sortable), newest first, 20 per page, with
a search box on the name; search, sort and page live in the URL, as on
the Users tab. Click a row to open the tenant's page. The
member count leaves disabled memberships out, like the tenant page.
**New Tenant** is described next.

### Creating a tenant

On the [**Tenants**](app:/admin?admin_tab=tenants) tab click **New
Tenant**. The dialog asks for a **Tenant Name**, unique across the
installation ("has already been taken"), and, with the
`advanced_retention` feature, a **Partition Interval** — **Weekly
(default)**, **Daily (high-traffic tenants)** or **Monthly (low-traffic
tenants)** — which decides how the tenant's recorded traffic is
partitioned for [retention and cleanup](storage-and-retention.md#partitions).
Without the feature traffic is partitioned weekly and the dialog says
so. A successful save toasts "Tenant created successfully" and the
tenant appears at the top of the list. Creating a tenant is a
super-admin action and does not itself need `multi_tenant`; the
`create_tenant` MCP tool does the same with a super-admin key.

A new tenant gets its own interception CA at creation, generated in the
background, and the default settings. It has no members and no proxy
users, so nothing can reach it yet. To put it to use, click its row to
open the tenant's page and:

1. Add the people who will work in it on its **Tenant Members** tab
   ([members and roles](members-and-proxy-users.md#members-and-roles),
   gated by `multi_tenant`). The creator is not added automatically and
   reaches the tenant through the super-admin bypass.
2. Create at least one [proxy user](members-and-proxy-users.md#proxy-users):
   the credentials a client presents are what tell the proxy which
   tenant its traffic belongs to
   ([how the proxy knows the tenant](getting-started.md#how-the-proxy-knows-the-tenant)).
3. Hand clients the tenant's CA so intercepted HTTPS is trusted
   ([trusting the tenant CA](connecting-clients.md#trusting-the-tenant-ca)),
   and point them at the proxy
   ([configuring a client](connecting-clients.md#configuring-a-client)).
4. Review the [tenant settings](tenant-settings.md) — recording mode,
   masking and retention start at their defaults.

### Disabling a tenant

**Disable Tenant** on [the tenant's page](app:/tenants/{tenant}),
offered to super admins with the `super_admin_bypass` gate, asks for
confirmation and then refuses the
tenant's proxy traffic from the next request on (the authentication
caches are refreshed immediately, not when they expire). Connections
that are already open are closed too: keep-alive connections, `CONNECT`
tunnels and WebSocket connections are dropped, and an HTTP/2 connection
is told to go away and dropped a few seconds later, so a request in
progress at that moment can be cut short. On an installation with
several proxy instances, the instance that handled the disable closes
its connections at once and the others within about five minutes.
Nobody can switch into the tenant while it is disabled. Its data is untouched, and
so are its API keys and proxy users: each keeps its own enabled state,
but API requests for the tenant are refused until it is enabled again.
Users whose current tenant it was are moved to their first enabled
tenant the next time they open a page, and that move is saved, so
**Enable Tenant** restores the tenant but not their choice — the
confirmation says as much. Signed-in sessions are not ended.

### Deleting a tenant

**Delete Tenant** is deliberately hard but possible, and the same rules
apply in the UI, the MCP `delete_tenant` tool and the JSON:API. The
tenant must be disabled, must have no other members, and must hold none
of the content and credentials people authored — the error names each
kind still present, with a count, as "Tenant cannot be deleted: it is
still enabled (disable it first); 3 environments, 1 pipeline remain
— remove them first":

- environments, variables, tests, pipelines, saved searches,
  auth profiles, API keys (including keys whose default tenant is this
  one)
- every certificate kind: tenant CA, server, upstream CA, upstream client,
  access certificates
- reverse-proxy sites

Remove those by hand first. Deleting is never gated by licensing, so
rows of a feature the licence no longer covers — reverse sites, server
certificates, variables, environments, auth profiles — can still be
removed through the MCP delete tools and the JSON:API `DELETE`s, each
for the role it always needed. Their
[tabs](tenant-settings.md#the-tenant-page) are hidden without the
licence. What goes with the tenant when it is deleted:
its proxy users and their IP addresses, memberships, all recorded traffic
(its partitions are dropped), version history, notifications, rate-limit
state, compiled pipeline modules, stored body files and
leftover SSL files on disk, and pending background jobs. User accounts are
never touched.

## Super admins [pro]

The **Super Admin** flag on an account is installation-wide: a super admin
reaches every tenant without holding a membership there, opens the
[Admin Panel](app:/admin), creates and deletes tenants and users, sees
the installation's own notifications as a banner on every page (see
[System notifications](system-notifications.md#installation-notifications)).

All of that depends on the `super_admin_bypass` feature. Where it is not
licensed the flag grants nothing extra — the Admin link disappears and
the account is treated like any other member — with one exception: the
licence card stays editable for a super admin, so the seeded admin of a
free-mode installation can enter a key. One thing the bypass never
overrides: an API key bound to a tenant is confined to that tenant,
whatever its owner could otherwise reach.

**Make Admin** and **Remove Admin** on a user's page toggle the flag, as
does the MCP tool `update_user_admin_status`. You cannot change your own.

## Onboarding and offboarding a person [pro]

There are two ways to bring in someone who has no account, and both end
with a membership in a tenant:

- **Create the account, then add it.** A super admin creates the user
  with **New User** ([creating a user](#creating-a-user), `multi_user`)
  and sets the password; a tenant admin then adds the address with
  **Add Member** on the tenant's **Tenant Members** tab
  (`multi_tenant`). Use this when you hand the password over yourself.
- **Invite by email** (only while [email is enabled](#system)). A super admin opens the tenant's **Tenant
  Members** tab, enters the unknown address under **Add Member** and
  picks the role. The person gets **You've been invited to Alternera
  Proxy**, follows **Set Up Your Account** within three days and
  chooses a password
  ([adding or inviting a member](members-and-proxy-users.md#adding-or-inviting-a-member)).
  With email off an unknown address is refused instead, and the first
  way is the only one.

Either way the person then needs a way to send traffic — a
[proxy user](members-and-proxy-users.md#creating-a-proxy-user) of their
own or a shared one — and the tenant CA
([connecting clients](connecting-clients.md)).

To take access away, pick the narrowest tool that does it:

| Goal | Action |
|------|--------|
| Out of one tenant, account kept | **Remove member**, or **Disable member** to keep the row, on the tenant's **Tenant Members** tab; or **Disable** on the membership card of [the user's page](#a-users-page) |
| Out of the installation, history kept | [**Disable User**](#disabling-a-user): every session ends and every API key the user owns stops working at once |
| Gone for good | [**Delete User**](#deleting-a-user) |

A proxy user is not tied to a person: deactivate or re-key the ones the
person held credentials for
([regenerating a lost password](members-and-proxy-users.md#regenerating-a-lost-password)),
and revoke keys they created for shared use on the tenant's
[**API & Integration**](app:/tenants/{tenant}?tenants_tab=api) tab
([managing a tenant's keys](api.md#managing-a-tenants-keys)).

## A user's page [pro]

Clicking a user opens `/users/<id>`. The header shows the email, the
**Active** / **Disabled** state and a **Super Admin** badge, with
**Disable User** / **Enable User** and **Delete User** for any account but
your own, and **← Back to Users** above it. The page opens for the same
people as the Admin Panel; anyone else is sent to the monitor with "You
must be a super admin to access this page".

- **User Details** — name, email, timezone, **Auto Pause on Expand** (the
  monitor pauses its live stream when a row is expanded) and the user id.
  **Edit** changes the name, email, timezone and that preference on the
  user's behalf, and is offered on your own account as well. A new
  address takes effect the moment you save: nothing is mailed and
  nothing is confirmed, unlike
  [changing your own email](your-account.md#changing-your-email) from
  Settings. That is the point of it — on an installation with no mail
  server configured, a confirmation link can never arrive, and an
  installation with a single super admin has nobody else to make the
  change. Type carefully: on your own account the address you save is
  the one you sign in with next time. A blank address, one without `@`,
  one containing spaces or control characters, and one already used by
  another account are all refused.

  While the administrator is still on the seeded `admin@example.com`,
  the form says so: changing the address also stops the username
  `admin` being accepted (see
  [the first sign-in](#the-first-sign-in-and-the-console-reset)).
- **Account Status** — email confirmation, super-admin flag, account
  state, last sign-in and creation time, followed by the actions
  **Make Admin** / **Remove Admin**, **Set Password**
  ([below](#setting-a-users-password)), **Resend Confirmation Email**
  (only while the email is pending) and **Send Password Reset**. While
  [email is off](#what-turning-email-off-changes) the confirmation
  status and both email actions are absent; **Set Password** stays. A
  **Password** item reading **Must change at next sign-in** appears
  while the account holds a password someone else chose.
- **Tenant Memberships** — one card per tenant the user belongs to,
  linking to the tenant, with the role (**Administrator**, **Test
  Admin** or **Log Viewer**) and whether the membership is **Active** or
  **Disabled**. **Disable** revokes the user's access to that one
  tenant without removing them from it; **Enable** restores it. A
  disabled membership grants nothing: it is skipped when signing in, when
  switching tenants and by API keys.

### Setting a user's password

**Set Password** lets a super admin give another account a new password
without any email. It needs the `multi_user` feature and is offered
whether email is on or off; with email off it is the only way back in
for someone who forgot their password. The dialog asks for the **New
password** (at least 8 characters) and **Confirm password**, and refuses
a mismatch or a short password on the field concerned. On success it
toasts "Password set for … They must choose a new one at next sign-in."
and three things have happened:

- The account signs in with the new password, including a disabled
  account once it is enabled again.
- Every session of that user has ended; an open page is sent to the
  sign-in screen.
- The password is marked temporary, because you know it: the next
  sign-in is forced through **Change password** before anything else is
  reachable, and the user's page shows **Must change at next sign-in**
  until then.

Hand the password over out of band. The button is not offered on your
own page, and a request made anyway is refused: change your own password
under [**Settings → Security**](app:/settings?settings_tab=security),
which asks for the current one.

Roles are not changed here. A member's role is set on the tenant's
[**Tenant Members**](app:/tenants/{tenant}?tenants_tab=members) tab — see
[Members and roles](members-and-proxy-users.md#members-and-roles). API
keys are likewise per tenant, under the tenant's
[**API & Integration**](app:/tenants/{tenant}?tenants_tab=api) tab and
[the user's own settings](app:/settings?settings_tab=api); see
[The API](api.md#api-keys).

## The licence key

Whether an installation can hold a licence key at all is decided when
it is started. Started with `ALTERNERA_PROXY_PRO=true` it is licensable:
the Admin Panel has a **License** tab, the tenant's Configuration tab
carries a licence card, and this guide describes the gated features.
Started without the variable it is the Free edition: there is nowhere to
enter a key, a key already in the database is ignored, and this guide
leaves the gated pages and sections out. The variable licenses nothing
by itself; only a key does. Most of the proxy works without one — see
[Licensed features](reference-licensing.md) for what a key turns on —
and an installation with no key runs in free mode rather than in a
crippled one.

### Licensing an installation [pro]

1. Sign in as the installation's admin — on a fresh installation the
   setup page takes the key directly
   ([the first sign-in](#the-first-sign-in-and-the-console-reset)).
2. Paste the key on the [**License**](app:/admin?admin_tab=license) tab,
   or, where the Admin Panel is not reachable yet, on the licence card
   of the tenant's
   [Configuration](app:/tenants/{tenant}?tenants_tab=settings) tab;
   **Verify**, then **Save license**.
3. Features switch on at once on this instance and within a minute on
   the others. Reload the page: the navbar gains **Admin** and the
   tenant switcher, and the tenant page gains its gated tabs.
4. Restart once if the key is to turn on the reverse proxy or metrics
   collection, which start at boot.
5. With `multi_user` now on, sign-in is by email. An installation set up
   without a key never asked for one, so its admin account still carries
   the seeded address `admin@example.com`. Until that address is
   changed the username `admin` keeps working, with the same password,
   so licensing an installation never locks its administrator out.
   Replace it from
   [**Settings → Security**](app:/settings?settings_tab=security) (see
   [changing your email](your-account.md#changing-your-email)): with
   email off, as on a fresh installation, the address moves at once;
   with [email enabled](#system) it only moves once you click the link
   sent to the new one. From then on `admin` is no longer accepted and
   the new address is the login. Do it promptly — until you do, a
   password reset is mailed to `admin@example.com`, which is nobody's
   mailbox.

### Installing, verifying and removing a key [pro]

Paste the key (they begin `RPL1-`) into **License key** and press
**Verify** to check it without saving — "This key verifies. It is not
saved until you click Save license." with the details below — or **Save
license** to install it. A key that does not verify is refused before
anything is stored, with one of "This key does not start with RPL1-",
"is not valid base64url", "is too short to hold a signature", "signature
does not match the AlterneraProxy signing key" or "payload is
malformed: …", so a stored key is always one that verified when it was
saved. **Remove license** appears once a key is stored; it asks "Remove
the stored license key? Licensed features switch off at once on every
instance." and returns the installation to free mode. Only a super admin
sees those controls, on this tab and on the copy of the card on a
tenant's [Configuration](app:/tenants/{tenant}?tenants_tab=settings)
tab, where the tab is not reachable without the Admin Panel. Everyone
else sees the card read-only.

A saved key is stored in the database, applies at once on the instance
that saved it and within a minute on the others sharing the database.
The reverse proxy and metrics collection start at boot, so turning those
on with a key needs one restart. An installation can also be licensed
through its configuration rather than a key, in which case the badge
reads **Licensed by configuration** and the card says every feature is
on without one.

### Licence states [pro]

Once a key is installed the card shows its **Licensee**, **Key id**,
**Issued**, **Expires** (with the days left) and **Scope** — **All
features**, or the list of features a subset key grants — and one of
seven states:

| Badge | Meaning |
|---|---|
| **Free mode** | No key stored |
| **Licensed by configuration** | No key stored; the installation's configuration licenses every feature |
| **Licensed** | In force, more than 30 days left |
| **Expiring** | Within 30 days of the expiry date |
| **In grace period** | Past expiry, still fully licensed — a key keeps its features for 14 days afterwards; the card counts them down |
| **Expired** | Past the grace period; the installation runs in free mode until a renewed key is saved |
| **Key rejected** | The stored key no longer verifies; the card names the reason, and licensed features are off |

A subset key turns on the features it lists and nothing else. Email
sign-in, the setup page's email field and email password resets come
with `multi_user`, so a subset key that grants it behaves like a full
licence there. A worker checks the
key every four hours and keeps one installation notification in the
`license` category current: **License expiring** from 30 days out (an
error from 7), **License expired** through the grace period and after
it, **License key rejected** for a stored key that fails; see
[system notifications](system-notifications.md).

## System

The [**System**](app:/admin?admin_tab=system) tab holds settings that
belong to the installation rather than to a tenant. Every installation
has its **Assistant** card, for the [assistant](assistant.md).

Without the licensing that lets a super admin act in every tenant, the
top bar's **Admin** opens the current tenant's page instead of the Admin
Panel. With more than one user, its **System settings** button, shown to
super admins, opens the System tab, which is then the only tab of the
Admin Panel they see. On an installation with a single user there is no
such button: the installation's **Assistant** card is on the tenant's
Configuration tab instead, as its one Assistant card, with the tenant's
**What it may read of recorded traffic** in it.

### Email [pro]

The **Email** card is shown with the `multi_user` feature. Outbound email — address confirmations, password resets, invitations and
email-change confirmations — is off until it is configured here. The
settings live in the database: a save applies at once, on every instance
sharing that database, with no restart. There are no environment
variables for SMTP any more; values left over in an environment file are
ignored.

Nothing carries over from those variables, so an installation upgrading
from a release that used them sends no mail at all until the settings
are entered here and saved — every attempted send says so in the server
log. Re-enter the relay, port, TLS mode, credentials and sender address,
tick **Email enabled**, save, and confirm with **Send test email**.

**Email enabled** switches the whole feature. Ticking it reveals the
relay settings:

| Field | Meaning |
|---|---|
| **SMTP relay host** | Host name of the relay, required while email is enabled |
| **Port** | 1 to 65535, 587 by default |
| **Authentication** | **Username and password** or **OAuth2 (client credentials)**; see [authentication methods](#authentication-methods) |
| **Username** | With a password: leave empty for a relay that takes unauthenticated mail. With OAuth2 it reads **Username (mailbox to send as)** and is required |
| **Password** | Password method only. Write-only: stored encrypted and never shown again. Leave it empty to keep the stored one ("A password is stored"); tick **Remove stored password** to delete it |
| **TLS (STARTTLS)** | **Always**, **If available** or **Never** |
| **Implicit SSL (SMTPS, usually port 465)** | Connect over TLS from the first byte instead of upgrading with STARTTLS |
| **Sender name** | Display name of the From header, "Alternera Proxy" by default |
| **Sender address** | From address, required while email is enabled |

**Save** validates and stores the card; a rejected field is marked in
place ("is required when email is enabled", "must contain @", "must not
contain spaces or control characters"). Unticking **Email enabled** and
saving keeps the relay settings for later — including both stored
secrets, even if a **Remove stored …** box was ticked before unticking
it: pausing mail never deletes a secret, and the box unticks itself.

### Authentication methods [pro]

**Username and password** is plain SMTP AUTH, for a relay that still
takes it. An empty **Username** means the relay takes mail without
signing in and no password is sent. A username with no stored password
is refused before anything is sent — "Test email not sent: a username is
set but no SMTP password is stored" — rather than offering the relay an
empty password. A send that reaches delivery with no relay host at all —
settings written through the API before the field was required, say — is
refused the same way, with "Test email not sent: no SMTP server is
configured".

**OAuth2 (client credentials)** is for a relay that only takes tokens.
To send, the proxy gets an access token from the provider's token
endpoint with the client-credentials grant — the application signs in as
itself, no person and no browser involved — and presents it to the relay
as SMTP AUTH XOAUTH2. A token is cached on the instance that
fetched it, each instance keeping its own, and is fetched again a
minute before it expires. If the relay refuses a cached token the proxy
drops it and retries the send once with a fresh one. Choosing this
method replaces **Password** with:

| Field | Meaning |
|---|---|
| **Username (mailbox to send as)** | The mailbox the token sends as (the XOAUTH2 user), normally the same as **Sender address**. Required |
| **Token URL** | The provider's OAuth2 token endpoint; must be an `https://` URL |
| **Client ID** | The application's id at the provider |
| **Scope** | The scope to request, as the provider defines it |
| **Client secret** | Write-only, stored encrypted and never shown again. Leave it empty to keep the stored one ("A client secret is stored"); tick **Remove stored client secret** to delete it |

A missing token URL, client ID, scope or username is refused on its own
field ("is required for OAuth2 SMTP authentication", "must be an
https:// URL with a host"). A missing client secret is not: the card
saves and warns "No client secret is stored. The settings can be saved,
but sending will fail until one is saved."

Switching the method hides the other method's fields but keeps what
they held: the stored password, and the token URL, client ID, scope and
client secret, all survive a save under the other method, so you can
switch back.

#### The Microsoft 365 preset

In OAuth2 mode the card offers a **Microsoft 365 preset**. Enter the
**Directory (tenant) ID** of your Microsoft Entra tenant — the GUID, or
a verified domain — and press **Fill in**. It sets:

| Field | Value |
|---|---|
| **Token URL** | `https://login.microsoftonline.com/<tenant id>/oauth2/v2.0/token` |
| **Scope** | `https://outlook.office365.com/.default` |
| **SMTP relay host** | `smtp.office365.com` |
| **Port** | 587 |
| **TLS (STARTTLS)** | **Always**, with **Implicit SSL** off |
| **Username** | The **Sender address**, only when the username is empty |

The preset only fills the form; nothing is stored until **Save**, and
the ID itself is never stored. An ID with anything but letters, digits,
dots and hyphens is refused. You still enter the **Client ID** and the
**Client secret**. Any other provider works the same way without a
preset: type its token URL and scope.

Exchange Online no longer accepts basic username-and-password SMTP, so
for a Microsoft 365 mailbox OAuth2 is the only method that works. On the
provider side, before the first test mail:

1. Register an application in Microsoft Entra, give it the
   `SMTP.SendAsApp` *application* permission of Office 365 Exchange
   Online, and grant admin consent. Create a client secret; the
   application (client) ID and that secret go on the card.
2. Register the application's service principal in Exchange Online and
   grant it access to the sender mailbox.
3. Make sure SMTP AUTH is enabled for that mailbox.
4. Use that mailbox as **Username** and, normally, as **Sender
   address**.

**Send test email** sends a short message to your own address, the one
you are signed in with, and reports "Test email sent to …" or what
went wrong. With OAuth2 it tells three failures apart: "Test email not
sent: no OAuth2 client secret is stored"; "Could not get an access
token: …" with the token endpoint's HTTP status, when the provider
refused the client ID, secret, scope or tenant (the endpoint's own error
description is in the server log); and "Test email failed: …" when the
token was issued but the relay refused the message — for a refused
sign-in it adds that the application's permission to send as the
mailbox, SMTP AUTH on the mailbox and the **Username** are the usual
causes. It tests the *saved* settings, so it is offered only
while the saved settings have email enabled, and is disabled while the
card has unsaved changes — save first. The send runs in the background;
the button reads **Sending…** until the relay has answered or timed
out.

### What turning email off changes [pro]

With email off the application stops promising mail it cannot send:

- No confirmation mails. A new account can sign in at once, and the
  confirmation status disappears: the **Email Confirmed** column of the
  [**Users**](app:/admin?admin_tab=users) tab, the **Email Confirmed**
  item and **Resend Confirmation Email** on a user's page, and the
  **Unverified** marker and resend button on a tenant's **Tenant
  Members** tab.
- No emailed password reset. **Forgot your password?** is absent from
  the sign-in page, `/reset` returns to it, a reset request that arrives
  anyway is ignored, and **Send Password Reset** is absent from a user's
  page. A super admin sets the password when creating the account under
  [**Users**](app:/admin?admin_tab=users), and replaces a forgotten one
  with **Set Password** on the user's page
  ([setting a user's password](#setting-a-users-password)); a super
  admin's own password can always be reset from
  [the server console](#the-first-sign-in-and-the-console-reset).
- No invitations. **Add Member** on a tenant's **Tenant Members** tab
  adds existing accounts only; for an address with no account it
  answers that a super admin has to create the account, with a password,
  under Admin → Users first.
- Email changes apply immediately. Under
  [**Settings → Security**](app:/settings?settings_tab=security) the
  new address becomes the sign-in address as soon as the current
  password is accepted, with no confirmation link
  ([changing your email](your-account.md#changing-your-email)).

### Allowed upstream addresses [pro]

The **Allowed upstream addresses** card is shown with the `multi_user`
feature. The proxy refuses to connect to an address on its own host or on a
private network unless the host is allowed; see
[blocked upstream addresses](blocked-upstream-addresses.md) for why and
for which addresses. The **Allowed upstream addresses** card lists the
hosts that are allowed, from two places:

- **From the environment** are the hosts in the proxy's
  `SSRF_CONNECT_ALLOWLIST` environment variable or, when it is not set,
  the proxy's configuration. The card shows them and says which; they
  change only by editing that and restarting.
- **Added here** are the hosts entered on the card, one per line or
  separated by commas. **Save** applies them at once on every instance of
  the installation, without a restart, and they are kept with the
  installation's settings.

A host is written as requests and sites write it, because the proxy
compares the names before it looks anything up: `mule.local` does not
allow the address it resolves to, and `10.0.0.7` does not allow a name
that resolves there. An allowed name is trusted whatever it resolves to
when the proxy connects, after a DNS change too, so allow only names
whose DNS you control. An entry is a host name or an IP address, without
a scheme, port, path or brackets, and is saved in lowercase. A
link-local or cloud metadata address, such as `169.254.169.254`, is
refused: an allowed host on the forward proxy is connected to without
any check, so allowing one would open the metadata service.

The hosts added here count while the installation is licensed for
`multi_user`. Without it the card is absent and only the environment's
hosts are allowed; the added ones are kept and count again when the
licence does. The monitor's note on a refused exchange links here for a
super admin.

### Assistant

The **Assistant** card's switch, **Allow the assistant on this
installation** (**Turn on the assistant** on an installation with a single
user), turns the [assistant](assistant.md) sidebar off for the whole
installation; it is on by default, and the sidebar shows only while at
least one backend is ready. Each tenant also has its own switch, its rule
of who may use the assistant and its own API backends, on its
[Configuration](assistant.md#tenant-settings) tab. **Keep conversations for** sets how many days
an unused conversation is kept (30 by default) before the hourly cleanup
removes it with its messages.

Under **Backends** each of the three
[backends](assistant.md#backends) has its own switch and a line saying
whether it is ready or what it lacks. With more than one user, each
also has **Share with every tenant**: super admins may always use the
installation's backends, everyone else only the shared ones. A shared
coding agent runs on this machine signed in as whoever signed it in here,
and a shared API backend spends the installation's key.

- **Coding agent (local CLI)** says whether the program was found on the
  proxy's machine, with its path and version, or why not. It is on unless
  switched off, except when the proxy runs in a container (Docker or
  Podman) that has no coding agent: the program would start inside the
  container, not on the computer that hosts it, so it could reach neither
  the agent installed there nor its login and files. There it is off by
  default and the card says so. **Program path** names the program when it is not the one
  on the proxy's `PATH`: an absolute path, which is run with `--version`
  before it is saved and refused when that fails, since the proxy runs
  that program for every message. Empty searches the `PATH`. **Detect
  again** looks for the program again without restarting the proxy, after
  installing or signing in to it. When the proxy's configuration sets the
  path (`assistant_executable`), the field shows that path and cannot be
  changed here. **Works in** names a folder on this machine the agent may
  work in, and **Extra folders** more folders added to it, one absolute
  path per line; each must exist and be readable by the proxy's
  operating-system user, and the card names the one that is not. They give
  the agent file and command tools, every write and command waiting for an
  answer in the sidebar, and are used in super admins' conversations only.
  See [files and commands](assistant.md#files-and-commands).
- **Anthropic API** takes a model (`claude-opus-5-5` when blank), an
  default **Effort** (blank leaves the model's default) and an API key.
- **OpenAI-compatible API** takes a base URL (`https://api.openai.com/v1`
  when blank; `http://127.0.0.1:11434/v1` for a local Ollama, or
  `http://host.docker.internal:11434/v1` for an Ollama on the host when
  the proxy runs in a container), a model,
  which it needs, a default **Reasoning** level and an API key, which a
  server on the proxy's own machine does not need. **Reasoning** is sent as
  `reasoning_effort` only when set: **Off** (`none`) turns a thinking
  model's thinking off, which makes a local model answer far sooner
  (Ollama takes it; its own `think` option does not reach it through this
  API), and **The model's default** sends nothing, for a service that
  does not take the field. The proxy calls the base URL from its own
  machine and sends it the conversation, so it reaches whatever that
  machine reaches, internal hosts included; an address on the proxy's own
  machine also gets no key. Point it only at a model service you trust.

A key field is never filled in again after a save: the card says a key is
stored, and **Remove the stored key** removes it; leaving the field blank
keeps it. When `ASSISTANT_ANTHROPIC_API_KEY` or `ASSISTANT_OPENAI_API_KEY`
is set in the proxy's environment, the card says so and that key is used
instead. **Default backend** is what a new conversation runs on for a user
who has not picked one. **Models users may pick**, per backend, is a
comma-separated list (model names such as `opus` or `sonnet` for the
coding agent, model ids for the APIs) offered in the sidebar's model
picker next to the backend's default; empty means no picker. **Fetch
models** fills the field from the provider's own list, with the saved
settings (the coding agent takes the Anthropic API's list when an
Anthropic key is set, and otherwise its short names and the current model
ids the proxy knows); remove the ones not to offer, then **Save**. A model
removed from the list falls back to the default on the next message.
**Effort** and **Reasoning** are defaults too: each conversation can pick
its own level in the sidebar.
