---
title: Users and tenants
section: Installation administration
order: 40
summary: Create and disable user accounts and tenants from the Admin Panel, and what a super admin can do.
verified: "0.1.0"
---

The [**Admin Panel**](app:/admin) (`/admin`, the **Admin** link in the
navigation bar, shortcut `G A`) manages the installation as a whole:
every user account, every tenant, the installation's own notifications
and the licence key, on four tabs (`?admin_tab=users`, `tenants`,
`notifications`, `license`). It opens only for a super admin on an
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
| Email Confirmed | **Confirmed**, or **Pending** until the confirmation email is used |
| Tenants         | How many tenant memberships the user holds                         |
| Created         | When the account was created                                       |
| Last Sign In    | Last successful password sign-in, or **Never**                     |

Click a row to open [the user's page](#a-users-page).

### Creating a user

Creating users needs the `multi_user` feature on top of the panel's own
gate; without it **New User** is not offered. **New User** opens a form with **Email Address**, **Name (Optional)**,
**Password** (at least 8 characters) and **Confirm Password**. The
account is created immediately and can sign in with that password; it
gets a **Confirm your email address** message and shows **Pending**
until the link is used. It belongs to no tenant yet: add it from a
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
emails a reset link with the `multi_user` feature. Without it the
button sends nothing and says so: "Email-based password
reset is off on this installation. Reset the admin password from the
server console instead". The public **Forgot your password?** form is
absent without `multi_user`, where the sign-in page names the console
command instead.

### Resetting a forgotten password

With the `multi_user` feature: on the sign-in page click **Forgot your
password?**, enter the account's email and press **Request reset
link**. The **Reset your password** email carries a link to a page
where you type the new password and press **Change password**; the
reset also confirms the address, and a disabled account is refused. A
super admin can send the same email for someone else with **Send
Password Reset** on [the user's page](#a-users-page). Without
`multi_user` there is no email reset: the sign-in page shows the console
command described next.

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
[licensing an installation](#licensing-an-installation)).

The password of the super admin can always be reset from the server
console, whether or not the web reset works:

```bash
# source checkout — safe while the server runs
mix reactive_proxy.reset_admin_password
mix reactive_proxy.reset_admin_password --email admin@example.com

# compiled release
bin/reactive_proxy rpc "ReactiveProxy.Admin.reset_admin_password()"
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

A tenant owns its own traffic, rules, tests, members and settings; traffic
recorded in one tenant is invisible from another. The seeds create one
tenant, **Default Organization**, with the bootstrap admin as its tenant
admin. Working in more than one tenant needs the `multi_tenant` feature:
without it members cannot be added or switched, and a user can only work
in the first tenant they belong to.

The [**Tenants**](app:/admin?admin_tab=tenants) tab lists tenants with
**Tenant** (sortable), **Status** (**Active** / **Disabled**),
**Members** and **Created** (sortable), newest first, 20 per page, with
a search box on the name; click a row to open the tenant's page. The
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
caches are refreshed immediately, not when they expire); nobody can
switch into the tenant while it is disabled. Its data is untouched, and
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
still enabled (disable it first); 3 environments, 1 routing rule remain
— remove them first":

- environments, variables, tests, rules, scenarios, saved searches,
  auth profiles, API keys (including keys whose default tenant is this
  one)
- every certificate kind: tenant CA, server, upstream CA, upstream client,
  access certificates
- reverse-proxy sites

Remove those by hand first. Deleting is never gated by licensing, so
rows of a feature the licence no longer covers — reverse sites, server
certificates, variables, environments, auth profiles — can still be
removed: their [tabs](tenant-settings.md#the-tenant-page) stay in a
delete-only form while rows remain, and the MCP delete tools and the
JSON:API `DELETE`s stay open, each for the role it always needed. What goes with the tenant when it is deleted:
its proxy users and their IP addresses, memberships, all recorded traffic
(its partitions are dropped), version history, notifications, rate-limit
state, compiled rule modules, scenario executions, stored body files and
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
- **Invite by email.** A super admin opens the tenant's **Tenant
  Members** tab, enters the unknown address under **Add Member** and
  picks the role. The person gets **You've been invited to Reactive
  Proxy**, follows **Set Up Your Account** within three days and
  chooses a password
  ([adding or inviting a member](members-and-proxy-users.md#adding-or-inviting-a-member)).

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
  **Make Admin** / **Remove Admin**, **Resend Confirmation Email** (only
  while the email is pending) and **Send Password Reset**.
- **Tenant Memberships** — one card per tenant the user belongs to,
  linking to the tenant, with the role (**Administrator**, **Test
  Admin** or **Log Viewer**) and whether the membership is **Active** or
  **Disabled**. **Disable** revokes the user's access to that one
  tenant without removing them from it; **Enable** restores it. A
  disabled membership grants nothing: it is skipped when signing in, when
  switching tenants and by API keys.

Roles are not changed here. A member's role is set on the tenant's
[**Tenant Members**](app:/tenants/{tenant}?tenants_tab=members) tab — see
[Members and roles](members-and-proxy-users.md#members-and-roles). API
keys are likewise per tenant, under the tenant's
[**API & Integration**](app:/tenants/{tenant}?tenants_tab=api) tab and
[the user's own settings](app:/settings?settings_tab=api); see
[The API](api.md#api-keys).

## The licence key

The [**License**](app:/admin?admin_tab=license) tab holds the
installation's key. Most of the proxy works without one — see
[Licensed features](reference-licensing.md) for what a key turns on —
and an installation with no key runs in free mode rather than in a
crippled one.

### Licensing an installation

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
   [changing your email](your-account.md#changing-your-email)): the
   address only moves once you click the link sent to the new one, and
   from then on `admin` is no longer accepted and the new address is the
   login. Do it promptly — until you do, a password reset is mailed to
   `admin@example.com`, which is nobody's mailbox.

### Installing, verifying and removing a key

Paste the key (they begin `RPL1-`) into **License key** and press
**Verify** to check it without saving — "This key verifies. It is not
saved until you click Save license." with the details below — or **Save
license** to install it. A key that does not verify is refused before
anything is stored, with one of "This key does not start with RPL1-",
"is not valid base64url", "is too short to hold a signature", "signature
does not match the ReactiveProxy signing key" or "payload is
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

### Licence states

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
