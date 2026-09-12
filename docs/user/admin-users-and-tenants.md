---
title: Users and tenants
section: Installation administration
order: 40
summary: Create and disable user accounts and tenants from the Admin Panel, and what a super admin can do.
verified: "0.1.0"
---

The **Admin Panel** (the **Admin** link in the navigation bar) manages the
installation as a whole: every user account, every tenant, and the
installation's own notifications. It is reachable only by a super admin on
an installation where the `super_admin_bypass` feature is licensed — see
[Super admins](#super-admins). Everything a tenant admin manages inside one
tenant (members, proxy users, settings) lives on the tenant's own page
instead; see [Members and proxy users](members-and-proxy-users.md#members-and-roles).

## Users

The **Users** tab lists every account, 20 per page, newest first. The
search box matches the email or the name. Each row shows:

| Column          | Meaning                                                            |
|-----------------|--------------------------------------------------------------------|
| User            | Email and name (**No name** when none is set)                      |
| Status          | **Active** or **Disabled**, plus a **Super Admin** badge           |
| Email Confirmed | **Confirmed**, or **Pending** until the confirmation email is used |
| Tenants         | How many tenant memberships the user holds                         |
| Created         | When the account was created                                       |
| Last Sign In    | Last successful sign-in, if any                                    |

Click a row to open [the user's page](#a-users-page).

### Creating a user

**New User** opens a form with **Email Address**, **Name (Optional)**,
**Password** (at least 8 characters) and **Confirm Password**. The account
is created immediately and can sign in with that password; its email starts
as **Pending**. It belongs to no tenant yet: add it from a tenant page's
**Members** tab (see [Members and proxy users](members-and-proxy-users.md)),
or it signs in to an empty application. Creating users needs the
`multi_user` feature: without it the installation is a single-user one, and
the only account is the seeded admin.

### Disabling a user

**Disable User** on the user's page keeps the account and its memberships but
refuses sign-in, password changes and password resets. A sign-in token minted
just before the account was disabled is rejected too. **Enable User** reverses
it. You cannot disable or delete your own account; the page says
**This is your account** instead of showing the buttons.

### Deleting a user

**Delete User** removes the account after a confirmation. Cached API-key
authentications for that user are revoked at the same time.

### Passwords

Users change their own password under **Settings → Security** (see
[Your account](your-account.md#security)). From the Admin Panel, **Send
Password Reset** on a user's page emails a reset link to the user. On an
unlicensed installation the button sends nothing and says so; there the
console command below is the only reset.

### The first sign-in and the console reset

A fresh installation has one account, a super admin, with no usable
password. Until someone sets one, the sign-in page redirects to `/setup`,
where the first visitor claims the installation by choosing the
administrator password. Do this before exposing the instance to a network:
the claim is one-shot and logged with the client's IP, but whoever gets
there first owns the installation. On a single-user installation the login
is the literal username `admin`; on a multi-user one it is the account's
email.

The password of the oldest enabled super admin can always be reset from the
server console, whether or not the web reset works:

```bash
# source checkout — safe while the server runs
mix reactive_proxy.reset_admin_password
mix reactive_proxy.reset_admin_password --email admin@example.com

# compiled release
bin/reactive_proxy rpc "ReactiveProxy.Admin.reset_admin_password()"
```

The command prints a fresh random password once, revokes every existing
session of that user, and marks the password as temporary: the next sign-in
is forced through **Change password** before anything else is reachable. With
more than one super admin the email is required; the command lists the
accounts and changes nothing until one is named. If no enabled super admin is
left, it re-enables the oldest disabled one before resetting — shell access
already owns the installation, and a disabled sole admin must not be a
permanent lockout.

## Tenants

A tenant owns its own traffic, rules, tests, members and settings; traffic
recorded in one tenant is invisible from another. The seeds create one
tenant, **Default Organization**, with the bootstrap admin as its tenant
admin. Running more than one tenant needs the `multi_tenant` feature: without
it a user can only work in the first tenant they belong to, and switching
tenants is refused.

The **Tenants** tab lists tenants by name with their **Status**
(**Active** / **Disabled**), member count and creation time; click a row to
open the tenant's page. **New Tenant** asks for a **Tenant Name** and a
**Partition Interval** — **Weekly (default)**, **Daily** for high-traffic
tenants or **Monthly** for low-traffic ones — which decides how the tenant's
recorded traffic is partitioned for retention and cleanup and can be changed
later in the tenant's settings. A new tenant gets its own interception CA at
creation. Only super admins create tenants.

### Disabling a tenant

**Disable Tenant** on the tenant's page refuses the tenant's proxy traffic
from the next request on (the authentication caches are refreshed
immediately, not when they expire), and nobody can switch into the tenant
while it is disabled. Its data is untouched, and so are its API keys and
proxy users: each keeps its own enabled state, so **Enable Tenant** restores
exactly what was there before.

### Deleting a tenant

**Delete Tenant** is deliberately hard but possible, and the same rules apply
in the UI, the MCP `delete_tenant` tool and the JSON:API. The tenant must be
disabled, must have no other members, and must hold none of the content and
credentials people authored — the error names each kind still present, with
a count:

- environments, variables, tests, rules, scenarios, saved searches,
  auth profiles, API keys
- every certificate kind: tenant CA, server, upstream CA, upstream client,
  access certificates
- reverse-proxy sites

Remove those by hand first. What goes with the tenant when it is deleted:
its proxy users and their IP addresses, memberships, all recorded traffic
(its partitions are dropped), version history, notifications, rate-limit
state, compiled rule modules, scenario executions, stored body files and
leftover SSL files on disk, and pending background jobs. User accounts are
never touched.

## Super admins [pro]

The **Super Admin** flag on an account is installation-wide: a super admin
reaches every tenant without holding a membership there, opens the Admin
Panel, creates and deletes tenants and users, sees the installation's own
notifications as a banner on every page (see
[System notifications](system-notifications.md#installation-notifications)).

All of that depends on the `super_admin_bypass` feature. Where it is not
licensed the flag grants nothing extra: the account is treated like any
other member and only reaches the tenants it belongs to. One thing the
bypass never overrides: an API key bound to a tenant is confined to that
tenant, whatever its owner could otherwise reach.

**Make Admin** and **Remove Admin** on a user's page toggle the flag. You
cannot change your own.

## A user's page

Clicking a user opens `/users/<id>`. The header shows the email, the
**Active** / **Disabled** state and a **Super Admin** badge, with
**Disable User** / **Enable User** and **Delete User** for any account but
your own.

- **User Details** — name, email, timezone, **Auto Pause on Expand** (the
  monitor pauses its live stream when a row is expanded) and the user id.
  **Edit** changes them on the user's behalf.
- **Account Status** — email confirmation, super-admin flag, account state,
  last sign-in and creation time, followed by the actions **Make Admin** /
  **Remove Admin**, **Resend Confirmation Email** (only while the email is
  pending) and **Send Password Reset**.
- **Tenant Memberships** — one card per tenant the user belongs to, linking
  to the tenant, with the role and whether the membership is **Active** or
  **Disabled**. **Disable** revokes the user's access to that one tenant
  without removing them from it; **Enable** restores it. A disabled
  membership grants nothing: it is skipped when signing in, when switching
  tenants and by API keys.

Roles are not changed here. A member's role (tenant admin, test admin, log
viewer and so on) is set on the tenant's **Members** tab — see
[Members and roles](members-and-proxy-users.md#members-and-roles). API keys
are likewise per tenant, under the tenant's **API** tab and the user's own
settings; see [The API](api.md#api-keys).

## The licence key

The **License** tab holds the installation's key. Most of the proxy works
without one — see [Licensed features](reference-licensing.md) for what a key
turns on — and an installation with no key runs in free mode rather than in
a crippled one.

Paste the key (they begin `RPL1-`) and press **Verify** to check it without
saving, or **Save license** to install it. A key that does not verify is
refused before anything is stored, so a stored key is always one that
verified when it was saved. **Remove** appears once a key is stored and
returns the installation to free mode. Only a super admin sees those
controls; everyone else sees the card read-only.

A saved key applies at once on the instance that saved it and within a
minute on the others sharing the database. The reverse proxy and metrics
collection start at boot, so turning those on with a key needs one restart.

An installation can also be licensed through its configuration rather than a
key, in which case the card says so and every feature is on without one.

Once a key is installed the card shows its **Licensee**, **Scope**,
**Issued**, **Expires** and **Key id**, and one of five states:

| State | Meaning |
|---|---|
| Valid | In force |
| Expiring | Within 30 days of the expiry date |
| Grace | Past expiry, still licensed — a key keeps its features for 14 days afterwards |
| Expired | Past the grace period; the licensed features are off |
| Invalid | The stored key no longer verifies, and the installation runs in free mode |

The same card appears on a tenant's Configuration tab, because that is where
an admin of a free-mode installation lands and where the expiry notification
links to. It is the installation's licence in both places, not the tenant's.

## Screenshots

![The License tab](images/admin-license-light.png#gh-light-mode-only)
![The License tab](images/admin-license-dark.png#gh-dark-mode-only)

![Admin users](images/admin-users-light.png#gh-light-mode-only)
![Admin users](images/admin-users-dark.png#gh-dark-mode-only)

![Admin tenants](images/admin-tenants-light.png#gh-light-mode-only)
![Admin tenants](images/admin-tenants-dark.png#gh-dark-mode-only)
