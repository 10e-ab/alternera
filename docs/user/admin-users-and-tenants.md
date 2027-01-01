---
title: Users and tenants
section: Installation administration
order: 40
summary: Sign-in and passwords, the licence key, trusted roots and the assistant's settings, and the users and tenants of the Admin page.
verified: "0.9.0"
---

This page covers what belongs to the whole installation rather than to
one tenant. Every installation has
[sign-in and passwords](#signing-in-and-passwords),
[trusted roots](#trusted-roots) and the
[assistant's settings](#assistant). User accounts, tenants, super
admins, the Admin page that holds them, and the installation's email
and upstream-address settings are gated; [the licence key](#the-licence-key)
says how an installation comes to have them.

What a tenant admin manages inside one tenant (members, clients,
settings) is on [the tenant's own page](app:/tenants/{tenant}); see
[Members and clients](members-and-clients.md#members-and-roles).
Without the `super_admin_bypass` feature that page is also where the
sidebar's **Admin** link leads.

## The Admin page [pro]

The [**Admin**](app:/admin) page (the **Admin** link in the sidebar,
shortcut `G A`) holds the settings of the whole installation; each
tenant has its own page. The sidebar lists its pages in groups:

- **People:** [**Tenants**](app:/admin?admin_tab=tenants) and
  [**Users**](app:/admin?admin_tab=users).
- **Security:** [**Trusted roots**](app:/admin?admin_tab=trusted_roots)
  and [**Allowed addresses**](app:/admin?admin_tab=allowed_addresses).
- **Services:** [**Email**](app:/admin?admin_tab=email) and
  [**Assistant**](app:/admin?admin_tab=assistant).
- **Installation:**
  [**Notifications**](app:/admin?admin_tab=notifications), with the
  number of pending ones beside it,
  [**Offline mode**](app:/admin?admin_tab=offline_mode)
  ([recordings on disk while the database is away](database-offline-mode.md)),
  [**Resource packages**](app:/admin?admin_tab=resource_packages)
  ([packages that left the build](resources.md#packages-that-left-the-build))
  and [**License**](app:/admin?admin_tab=license).

Allowed addresses and Email need the `multi_user` feature, Assistant the
assistant's, and License exists only in an installation that can hold a
licence key. The line under the page title counts the tenants, the users
and the pending installation notifications and names the licence state;
each opens its page. A link to the old **System** tab opens Email, or
the first of Allowed addresses, Assistant and Offline mode the
installation has.

The page opens only for a super admin on an installation with the
`super_admin_bypass` feature; anyone else is sent to the monitor with
"You must be a super admin to access this page" (see
[Super admins](#super-admins), and
[installation services](#email-allowed-addresses-and-the-assistant) for
the one exception).

## Users [pro]

The [**Users**](app:/admin?admin_tab=users) page lists every account, 20
per page, newest first. The **User**, **Created** and **Last Sign In**
headers sort, and the search box matches the email or the name as you
type; search, sort and page live in the URL. Each row shows:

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

**New user**, in the page's title bar, needs the `multi_user` feature. It asks for **Email
Address**, **Name (Optional)**, **Password** (at least 8 characters) and
**Confirm Password**, and the account can sign in with that password at
once. When [email is enabled](#email) it also gets a **Confirm your
email address** message and shows **Pending** until the link is used.
The account belongs to no tenant yet: add it on a tenant's
[**Members**](app:/tenants/{tenant}?tenants_tab=members) section (see
[Members and clients](members-and-clients.md)), or it signs in
to an empty application.

### Disabling a user

**Disable User** on the user's page keeps the account and its memberships
but refuses sign-in, password changes and password resets. Every session
of that user ends at once (an open page goes to the sign-in screen), and
those sessions stay dead after **Enable User**. You cannot disable or
delete your own account; your page shows **This is your account**
instead of the buttons.

### Deleting a user

**Delete User** removes the account after "Are you sure you want to
delete this user? This action cannot be undone." Cached API-key
authentications for that user are revoked at the same time, and every
session of the user ends: an open page goes to the sign-in screen.

## Signing in and passwords

This section applies to every installation; only emailed resets need the
`multi_user` feature.

### Passwords

Users change their own password under
[**Settings → Password**](app:/settings?settings_tab=password) (see
[Your account](your-account.md#password)); the change signs them out of
every session, the current one included. On an installation with more
than one account, a super admin has two buttons for someone else's
password on [the user's page](#a-users-page): **Send Password Reset**
emails the reset link described below, and **Set Password** types a new
password with no email at all, as
[setting a user's password](#setting-a-users-password) describes.

### Resetting a forgotten password

With the `multi_user` feature and [email](#email) enabled: on the
sign-in page type the address, press **Use a password**, click **Forgot your
password?**, enter the account's email
and press **Request reset link**. The **Reset your password** email
links to a page where you type the new password and press **Change
password**; the reset also confirms the address, and a disabled account
is refused. An address gets one reset email a minute; asking again
sooner shows the same confirmation and sends nothing.

Without email reset the way back in is different:

- Without `multi_user`, the sign-in page has no **Forgot your
  password?** link and names the console command below instead. **Send
  Password Reset** sends nothing and says so: "Email-based password
  reset is off on this installation. Reset the admin password from the
  server console instead".
- With `multi_user` but email off, the link and **Send Password Reset**
  are absent, and a reset request is ignored without saying so. A super
  admin sets a new password with **Set Password**.

### The first sign-in and the console reset

A fresh installation has one account, a super admin, with no usable
password. Until someone sets one, the sign-in page redirects to
`/setup`, where the first visitor claims the installation:

- in an installation that can hold a licence key, an optional
  **License key**, verified as you paste it;
- with the `multi_user` feature, **Email (your login)**, prefilled with
  the seeded `admin@example.com` for you to replace; without it, a
  read-only **Username** of `admin`;
- **Administrator password** and **Confirm password**, at least 8
  characters.

**Set password and finish setup** stores the key, if one was entered,
sets the password and
returns to the sign-in page. Do this before exposing the instance to a
network: the claim is one-shot and logged with the client's IP, but
whoever gets there first owns the installation.

Without `multi_user` the login is the username `admin`, whatever the
account's email says. With it the login is the email, but `admin` keeps
working until the email is changed away from the seeded one, so
[licensing an installation](#licensing-an-installation) later does not
lock you out.

A super admin's password can always be reset from the server console,
whether or not the web reset works:

```bash
# source checkout — safe while the server runs
mix alternera.reset_admin_password
mix alternera.reset_admin_password --email admin@example.com

# compiled release
bin/alternera_server rpc "Alternera.Admin.reset_admin_password()"
```

The command prints a fresh random password once, ends every session of
that user, and marks the password temporary: the next sign-in is forced
through **Change password** first. With more than one enabled super
admin the email is required; the command lists the accounts, marks the
one `admin` signs in as, and changes nothing until one is named. When no
enabled super admin is left it re-enables the disabled one before
resetting (several disabled ones must be named by email). A disabled
account named while another super admin is enabled is refused, with a
pointer to the [Admin page](app:/admin): shell access already owns the
installation, so the console only rescues a lockout.

## Tenants [pro]

A tenant owns its own traffic, pipelines, tests, members and settings; traffic
recorded in one tenant is invisible from another. The seeds create one
tenant, **Default Organization**, with the bootstrap admin as its tenant
admin. Working in more than one tenant needs the `multi_tenant` feature:
without it members cannot be added or switched, and a user can only work
in the first tenant they belong to.

The [**Tenants**](app:/admin?admin_tab=tenants) page lists tenants with
**Tenant** (sortable), **Status** (**Active** / **Disabled**),
**Members** (disabled memberships left out) and **Created** (sortable),
newest first, 20 per page, with a search box on the name; search, sort
and page live in the URL. Click a row to open the tenant's page.

### Creating a tenant

On the [**Tenants**](app:/admin?admin_tab=tenants) page click **New
Tenant**. The dialog asks for a **Tenant Name**, unique across the
installation ("has already been taken"), and, with the
`advanced_retention` feature, a **Partition Interval** — **Weekly
(default)**, **Hourly (very high-traffic tenants)**, **Daily
(high-traffic tenants)** or **Monthly (low-traffic
tenants)** — which decides how the tenant's recorded traffic is
partitioned for [retention and cleanup](storage-and-retention.md#partitions).
Without the feature traffic is partitioned weekly and the dialog says
so. A successful save toasts "Tenant created successfully". Creating a
tenant is a super-admin action and does not itself need `multi_tenant`;
the `create_tenant` MCP tool does the same with a super-admin key.

A new tenant gets its own interception CA and the default settings. It
has no members and no clients, so nothing can reach it yet. To put
it to use, open its page and:

1. Add the people who will work in it on its **Members** page
   ([members and roles](members-and-clients.md#members-and-roles),
   gated by `multi_tenant`). The creator is not added automatically and
   reaches the tenant through the super-admin bypass.
2. Create at least one [client](members-and-clients.md#clients):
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

**Disable tenant** in the **Actions** menu of
[the tenant's page](app:/tenants/{tenant}), offered to super admins with the `super_admin_bypass` gate, asks for
confirmation and then refuses the tenant's proxy traffic from the next
request on (the authentication caches are refreshed at once, not when
they expire). Open connections are closed too: keep-alive connections,
`CONNECT` tunnels and WebSocket connections are dropped, and an HTTP/2
connection is told to go away and dropped five seconds later, so a
request in progress can be cut short. With several proxy instances, the
one that handled the disable closes its connections at once and the
others within about five minutes.

Nobody can switch into a disabled tenant, and API requests for it are
refused. Its data, API keys and clients are untouched and keep their
own enabled state. Signed-in sessions are not ended, but members' open
pages reload. A member whose current tenant it was is moved to another
tenant they hold an enabled membership in, and that move is saved:
**Enable tenant** does not move them back, as the confirmation says. A
member with no other enabled tenant is not moved; they work in no tenant
until it is enabled again.

### Deleting a tenant

**Delete tenant**, in the same **Actions** menu, is deliberately hard, with the same rules in the UI,
the MCP `delete_tenant` tool and the JSON:API. The tenant must be
disabled, have no other members, and hold none of the content and
credentials people authored; the error names each kind still present,
with a count, as in "Tenant cannot be deleted: it is still enabled
(disable it first); 3 environments, 1 pipeline remain — remove them
first":

- environments (the built-in Saved one aside, which goes with the
  tenant), variables, tests, pipelines, saved searches,
  auth profiles, API keys (including keys whose default tenant is this
  one)
- every certificate kind: tenant CA, server, upstream CA, upstream client,
  access certificates
- reverse-proxy sites

Remove those first. Deleting the
tenant also removes its clients and their IP addresses,
memberships, all recorded traffic (its partitions are dropped), version
history, call counts, notifications, rate-limit state, compiled pipeline modules,
stored body files, leftover SSL files on disk and pending background
jobs. User accounts are never touched.

## Super admins [pro]

The **Super Admin** flag on an account is installation-wide: a super admin
reaches every tenant without holding a membership there, opens the
[Admin page](app:/admin), creates and deletes tenants and users, and sees
the installation's own notifications as a banner on every page (see
[System notifications](system-notifications.md#installation-notifications)).

All of that depends on the `super_admin_bypass` feature. Without it the
flag grants nothing extra (the **Admin** link opens the tenant's page
and the account is treated like any other member) except that the
licence card stays editable for a super admin, so the seeded admin of a
free-mode installation can enter a key, and the
[Email, Allowed addresses and Assistant](#email-allowed-addresses-and-the-assistant)
pages stay reachable with `multi_user`. The bypass never overrides one thing: an API key bound
to a tenant is confined to that tenant, whatever its owner could
otherwise reach.

**Make Admin** and **Remove Admin** on a user's page toggle the flag, as
does the MCP tool `update_user_admin_status`. You cannot change your own.

## Onboarding and offboarding a person [pro]

There are two ways to bring in someone who has no account, and both end
with a membership in a tenant:

- **Create the account, then add it.** A super admin creates the user
  with **New user** ([creating a user](#creating-a-user), `multi_user`)
  and sets the password; a tenant admin then adds the address with
  **Add Member** on the tenant's **Members** page
  (`multi_tenant`). Use this when you hand the password over yourself.
- **Invite by email** (only while [email is enabled](#email)). A super admin opens the tenant's
  **Members** page, enters the unknown address under **Add Member** and
  picks the role. The person gets **You've been invited to
  Alternera**, follows **Set Up Your Account** within three days and
  chooses a password
  ([adding or inviting a member](members-and-clients.md#adding-or-inviting-a-member)).
  With email off an unknown address is refused instead, and the first
  way is the only one.

Either way the person then needs a way to send traffic — a
[client](members-and-clients.md#creating-a-client) of their
own or a shared one — and the tenant CA
([connecting clients](connecting-clients.md)).

To take access away, pick the narrowest tool that does it:

| Goal | Action |
|------|--------|
| Out of one tenant, account kept | **Remove member**, or **Disable member** to keep the row, on the tenant's **Members** page; or **Disable** on the membership card of [the user's page](#a-users-page) |
| Out of the installation, history kept | [**Disable User**](#disabling-a-user): every session ends and every API key the user owns stops working at once |
| Gone for good | [**Delete User**](#deleting-a-user) |

A client is not tied to a person: deactivate or re-key the ones the
person held credentials for
([regenerating a lost password](members-and-clients.md#regenerating-a-lost-password)),
and revoke keys they created for shared use on the tenant's
[**Member API keys**](app:/tenants/{tenant}?tenants_tab=api) section
([managing a tenant's keys](api.md#managing-a-tenants-keys)).

## A user's page [pro]

Clicking a user opens `/users/<id>`. The header shows the email, the
**Active** / **Disabled** state and a **Super Admin** badge, with
**Disable User** / **Enable User** and **Delete User** for any account but
your own, and **← Back to Users** above it. The page opens for the same
people as the Admin page; anyone else is sent to the monitor with "You
must be a super admin to access this page".

- **User Details** — name, email, timezone, **Auto Pause on Expand** (the
  monitor pauses its live stream when a row is expanded) and the user id.
  **Edit** changes the name, email, timezone and that preference, on
  your own account too. A new address takes effect the moment you save,
  with nothing mailed or confirmed, unlike
  [changing your own email](your-account.md#email-address) in
  Settings: that is how an installation without working mail, or with a
  single super admin, changes an address. On your own account the
  address you save is the one you sign in with next time. A blank
  address, one without `@`, one with spaces or control characters, and
  one another account uses are refused. While the account still has the
  seeded `admin@example.com`, the form warns that changing it also stops
  the username `admin` being accepted (see
  [the first sign-in](#the-first-sign-in-and-the-console-reset)).
- **Account Status** — email confirmation, super-admin flag, account
  state, last sign-in and creation time, and, on another user's page,
  the actions **Make Admin** / **Remove Admin**, **Resend Confirmation
  Email** (only while the email is pending), **Set Password**
  ([below](#setting-a-users-password)) and **Send Password Reset**.
  While [email is off](#what-turning-email-off-changes) the
  confirmation status and both email actions are absent. A **Password**
  item reading **Must change at next sign-in** appears while the account
  holds a password someone else chose.
- **Tenant Memberships** — one card per tenant the user belongs to,
  linking to the tenant, with the role (**Administrator**,
  **Developer** or **Log Viewer**) and whether the membership is **Active** or
  **Disabled**. **Disable** revokes the user's access to that one
  tenant without removing them from it; **Enable** restores it. A
  disabled membership grants nothing: it is skipped when signing in, when
  switching tenants and by API keys.

### Setting a user's password

**Set Password** gives another account a new password without any
email. It needs the `multi_user` feature and is offered whether email is
on or off; with email off it is the only way back in for someone who
forgot their password. The dialog asks for the **New password** (at
least 8 characters) and **Confirm password**, and marks a mismatch or a
short password on its field. On success it toasts "Password set for …
They must choose a new one at next sign-in." Then:

- the account signs in with the new password (a disabled account once it
  is enabled again);
- every session of that user has ended, and an open page goes to the
  sign-in screen;
- every API key of that user is disabled;
- the password is temporary, because you know it: the next sign-in is
  forced through **Change password** first, and the user's page shows
  **Must change at next sign-in** until then.

Hand the password over out of band. The button is not on your own page;
change your own password under
[**Settings → Password**](app:/settings?settings_tab=password), which
asks for the current one.

Roles are not changed here. A member's role is set on the tenant's
[**Members**](app:/tenants/{tenant}?tenants_tab=members) section — see
[Members and roles](members-and-clients.md#members-and-roles). API
keys are likewise per tenant, under the tenant's
[**Member API keys**](app:/tenants/{tenant}?tenants_tab=api) section and
[the user's own settings](app:/settings?settings_tab=api); see
[The API](api.md#api-keys).

## The licence key

Whether an installation can hold a licence key is decided when it
starts. Started with `ALTERNERA_PRO=true` it is licensable: the
Admin page has a **License** page, the tenant page's **Overview**
carries a licence card, and this guide describes the gated features.
Started without it, it is the Free edition: there is nowhere to enter a
key, a key already in the database is ignored, and this guide leaves
the gated pages and sections out. The variable licenses nothing by
itself; only a key does. Without a key the installation runs in free
mode; [Licensed features](reference-licensing.md) lists what a key
turns on.

### Licensing an installation [pro]

1. Sign in as the installation's admin — on a fresh installation the
   setup page takes the key directly
   ([the first sign-in](#the-first-sign-in-and-the-console-reset)).
2. Paste the key on the [**License**](app:/admin?admin_tab=license) page,
   or, where the Admin page is not reachable yet, on the licence card
   of the tenant page's
   [**Overview**](app:/tenants/{tenant}?tenants_tab=overview);
   **Verify**, then **Save license**.
3. Features switch on at once on this instance and within a minute on
   the others. Reload the page: the sidebar gains **Admin** and the
   tenant switcher, and the tenant page gains its gated entries.
4. Restart once if the key is to turn on metrics collection, resources
   or the companion relay (`secure_relay`), which start at boot.
5. With `multi_user` now on, sign-in is by email. An installation set up
   without a key still has the seeded address `admin@example.com` on its
   admin account; until that address changes, the username `admin`
   keeps working with the same password. Replace it promptly under
   [**Settings → Email address**](app:/settings?settings_tab=email) (see
   [changing your email](your-account.md#email-address)), since a
   password reset would go to `admin@example.com`, which is nobody's
   mailbox. With email off the address moves at once; with
   [email enabled](#email) it moves when you click the link sent to the
   new one. From then on the new address is the login and `admin` is
   refused.

### Installing, verifying and removing a key [pro]

Paste the key (they begin `RPL1-`) into **License key** and press
**Verify** to check it without saving ("This key verifies. It is not
saved until you click Save license.", with the key's details), or
**Save license** to install it. A key that does not verify is refused
before anything is stored: it "does not start with RPL1-", "is not valid
base64url", "is too short to hold a signature", its "signature does not
match the Alternera signing key", or its "payload is malformed: …".
**Remove license** appears once a key is stored; it asks "Remove the
stored license key? Licensed features switch off at once on every
instance." and returns the installation to free mode. Only a super admin
sees those controls, here and on the copy of the card on a tenant's
[**Overview**](app:/tenants/{tenant}?tenants_tab=overview);
everyone else sees the card read-only.

A saved key is stored in the database and applies at once on the
instance that saved it and within a minute on the others. An
installation can also be licensed through its configuration rather than
a key; the badge then reads **Licensed by configuration** and the card
says every feature is on without one.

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

## Trusted roots

The [**Trusted roots**](app:/admin?admin_tab=trusted_roots) page holds
the certificate authorities the proxy trusts when it connects to an
upstream over HTTPS, for every tenant whose
[verification mode](certificates.md#ssl-verification) is **Verify with
trusted roots**, and a blocklist that holds in every mode that verifies.
Without `super_admin_bypass` the Admin page is out of reach, so a super
admin finds the same cards at the top of a tenant's
[**Verification**](app:/tenants/{tenant}?tenants_tab=ssl_verification)
section instead.

The roots are those of the store on the host the proxy runs on: the
operating system's, or the file the proxy was pointed at. Each instance
reads its own host's store, so instances on different hosts can list
different roots; what you turn off or block applies on every instance.

Mozilla's list of the roots it removed from its root store is read
beside them. It adds no root, and a root Mozilla adds is never reported:
what matters is a root your host still carries that Mozilla no longer
trusts. Such a root is marked **Removed by Mozilla**, with the Firefox
release and the bug that removed it, and is flagged or turned off as you
choose below. Until the list is first checked the page says so; **Check
for update** loads it.

Every change applies at once on every instance of the installation, and
to connections already open: the proxy closes the upstream connections
that were verified under trust that has just been taken away, requests
in flight finish on them, and the next request dials again.

### Turning a root off

Each root in **Roots** has a switch. Switched off, no tenant trusts it,
and a server whose chain ends at it fails verification with
`unknown_ca`; switched back on, it is trusted again. **Turned off**
lists the roots switched off. Search matches the root's name,
organization or fingerprint; **Removed by Mozilla** shows the roots
Mozilla removed. **Changed** shows who last turned a root off
or on, and when. A root stays off through every update of Mozilla's
list.

### Blocking a certificate

**Blocked certificates** refuses a certificate wherever it appears in an
upstream's chain: a root, an intermediate CA or the server's own
certificate. Paste the certificate in PEM form, or its SHA-256
fingerprint (any case, with or without colons) when the certificate is
not to hand, with an optional name and the reason. The block holds for
every tenant, in **Verify with trusted roots** and **Verify with Custom
CA Certificates** alike, including a tenant's own uploaded CAs. It does
not reach a tenant set to **No Verification**, or a host on a tenant's
skip list: those dial without verifying anything.

Use the blocklist for an intermediate CA that has been compromised: its
root stays trusted for every other chain. **Unblock** removes the entry.
A blocked root is marked **Blocked** in the list, its switch off, until
it is unblocked.

### When Mozilla removes a root

When Mozilla's list names a root your host's store holds, **When Mozilla
removes a root in this store** decides what happens:

- **Flag it** (the default): the root stays trusted. A red notice at the
  top of the page counts the flagged roots, and a
  [system notification](system-notifications.md) names them while they
  are still trusted. Review them as described below; a root turned off,
  blocked or kept no longer counts. A root removed later raises it again.
- **Turn it off**: the root stops being trusted when the list is applied,
  marked as changed by "Mozilla's list", and a warning notification says
  which roots went. You can switch one back on, and it stays on. Choosing
  **Turn it off** also turns off the removed roots trusted now.

Each tenant also gets its own notice, for the removed roots it still
trusts, and can turn them off for itself on its
[**Verification**](certificates.md#trusted-roots-for-a-tenant) page.

### Reviewing removed roots

**Review** on the red notice opens **Removed by Mozilla** with the
flagged roots selected. Each row there has a checkbox: **Turn off** stops
every tenant trusting the selected roots, and **Keep trusted** keeps
trusting them on purpose, so they are no longer flagged and the row says
who kept them. Decide root by root: select only the ones a decision is
for. A kept root that Mozilla's list stops naming loses its mark and its
keep together.

### Updating from Mozilla

**Check for update** downloads Mozilla's list of removed roots from the
CCADB, the database the browser root programs share, and marks the roots
it names at once: the table opens on **Removed by Mozilla**. A mark
neither adds nor takes away trust; what happens next is the setting
above, so under **Flag it** nothing is turned off until you review.
The list has no published checksum; it is fetched over HTTPS. An
installation without internet access can point
`:trusted_roots_removed_url` at a mirror that serves the same CSV report.

### Checking on a schedule [pro]

**Check automatically** downloads Mozilla's list daily, weekly or
monthly, with the `scheduled_trust_updates` feature, and applies it when
it names a root not marked yet, so a root Mozilla removes is flagged or
turned off as set above without anyone pressing **Check for update**. **Last checked**
shows the time and the outcome of the last check, a failed download
included.

### From a program [pro]

The same roots are on the [JSON:API](api.md#trusted-roots) under
`/trusted-roots` and on [MCP](mcp.md#tools): `list_trusted_roots`,
`set_trusted_root_status`, `set_trusted_roots_options`,
`list_blocked_certificates`, `block_certificate`, `unblock_certificate`,
`review_removed_roots`, `check_trusted_roots_update` and
`apply_trusted_roots_update`. They
need a super admin and an installation with the Admin page; a key needs
the `super_admin` role. An update is applied only with the SHA-256 the
check answered, so a program applies the list it reviewed, not a newer
one published in between.

## Email, allowed addresses and the assistant

These settings belong to the installation rather than to a tenant. The
[assistant](assistant.md)'s exist on every installation; outbound email
and the allowed upstream addresses need the `multi_user` feature. On the
Admin page they are [**Email**](app:/admin?admin_tab=email),
[**Allowed addresses**](app:/admin?admin_tab=allowed_addresses) and
[**Assistant**](app:/admin?admin_tab=assistant).

Each edits in place, as a tenant's settings pages do. A field you change
says **edited** and has a blue edge until it is saved, and while anything
is unsaved a bar at the bottom of the window counts the changes, with
**Discard** and **Save**. Picking another
page in the list then asks **Discard your unsaved changes and open …?**,
with **Keep editing** and **Discard and leave**, and the browser asks
before the page is reloaded or left. **More** under a field opens the
longer explanation.

Without `super_admin_bypass`, the sidebar's **Admin** opens the current
tenant's page instead of the Admin page. With `multi_user`, that page
shows super admins **System settings** in its **Actions** menu, which
opens these three pages, the only ones of the Admin page they then see.
Without `multi_user` there is no such item: the installation's
**Assistant** card is on the tenant's
[**Assistant**](app:/tenants/{tenant}?tenants_tab=assistant) section instead,
as its one Assistant card, with the tenant's **What it may read of
recorded traffic** in it, and it keeps its **Edit**, **Cancel** and
**Save** buttons there.

### Email [pro]

The [**Email**](app:/admin?admin_tab=email) page is shown with the
`multi_user` feature. Outbound
email (address confirmations, password resets, invitations and
email-change confirmations) is off until it is configured here. The
settings live in the database: a save applies at once on every
instance, with no restart. There are no SMTP environment variables;
values left over in an environment file from an older release are
ignored, and such an installation sends no mail (each attempt says so in
the server log) until you re-enter the relay, port, TLS mode,
credentials and sender address here, tick **Email enabled**, save, and
confirm with **Send test email**.

**Email enabled** switches the whole feature. Ticking it reveals the
relay settings, under **Relay** and **Sign-in**:

| Field | Meaning |
|---|---|
| **SMTP relay host** | Host name of the relay, required while email is enabled |
| **Port** | 1 to 65535, 587 by default |
| **Authentication** | **Username and password** or **OAuth2 (client credentials)**; see [authentication methods](#authentication-methods) |
| **Username** | With a password: leave empty for a relay that takes unauthenticated mail. With OAuth2 it reads **Username (mailbox to send as)** and is required |
| **Password** | Password method only. Write-only: stored encrypted and never shown again. Leave it empty to keep the stored one ("A password is stored"); tick **Remove stored password** to delete it |
| **TLS (STARTTLS)** | **Always**, **If available** or **Never** |
| **Implicit SSL (SMTPS, usually port 465)** | Connect over TLS from the first byte instead of upgrading with STARTTLS |
| **Sender name** | Display name of the From header, "Alternera" by default |
| **Sender address** | From address, required while email is enabled |

**Save** in the bar validates and stores the page; a rejected field is marked in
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
https:// URL with a host"). A missing client secret is not: the page
saves and warns "No client secret is stored. The settings can be saved,
but sending will fail until one is saved."

Switching the method hides the other method's fields but keeps what
they held: the stored password, and the token URL, client ID, scope and
client secret, all survive a save under the other method, so you can
switch back.

#### The Microsoft 365 preset

In OAuth2 mode the page offers a **Microsoft 365 preset**. Enter the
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
   application (client) ID and that secret go on the page.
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
page has unsaved changes — save first. The send runs in the background;
the button reads **Sending…** until the relay has answered or timed
out.

### What turning email off changes [pro]

With email off the application stops promising mail it cannot send:

- No confirmation mails. A new account can sign in at once, and the
  confirmation status disappears: the **Email Confirmed** column of the
  [**Users**](app:/admin?admin_tab=users) page, the **Email Confirmed**
  item and **Resend Confirmation Email** on a user's page, and the
  **Unverified** marker and resend button on a tenant's **Members**
  page.
- No emailed password reset. **Forgot your password?** is absent from
  the sign-in page, `/reset` returns to it, a reset request that arrives
  anyway is ignored, and **Send Password Reset** is absent from a user's
  page. A super admin sets the password when creating the account under
  [**Users**](app:/admin?admin_tab=users), and replaces a forgotten one
  with **Set Password** on the user's page
  ([setting a user's password](#setting-a-users-password)); a super
  admin's own password can always be reset from
  [the server console](#the-first-sign-in-and-the-console-reset).
- No invitations. **Add Member** on a tenant's **Members** page
  adds existing accounts only; for an address with no account it
  answers that a super admin has to create the account, with a password,
  under Admin → Users first.
- Only a super admin changes an email address, their own or, on a user's
  page, someone else's, and it applies immediately. Under
  [**Settings → Email address**](app:/settings?settings_tab=email) the
  new address becomes the sign-in address as soon as the current
  password is accepted, with no confirmation link
  ([changing your email](your-account.md#email-address)).

### Allowed upstream addresses [pro]

The proxy refuses to connect to an address on its own host or on a
private network unless the host is allowed; see
[blocked upstream addresses](blocked-upstream-addresses.md) for why and
for which addresses. The
[**Allowed addresses**](app:/admin?admin_tab=allowed_addresses) page,
shown with the `multi_user` feature, lists the allowed entries from two
places:

- **From the environment** are the entries in the proxy's
  `SSRF_CONNECT_ALLOWLIST` environment variable or, when it is not set,
  the proxy's configuration. The page shows them and says which; they
  change only by editing that and restarting.
- **Added here** are the entries typed into **Entries** on the page, one
  per line or separated by commas. **Save** in the bar applies them at once on every instance of
  the installation, without a restart, and they are kept with the
  installation's settings.

A host is written as requests and sites write it, because the proxy
compares the names before it looks anything up: `mule.local` does not
allow the address it resolves to, and `10.0.0.7` does not allow a name
that resolves there. An allowed name is trusted whatever it resolves to
when the proxy connects, after a DNS change too, so allow only names
whose DNS you control.

An entry is a host name or an IP address, optionally with a port and
with which way the traffic flows, without a scheme or path, and is saved
in lowercase:

- A host alone, such as `mule.local`, allows it as a reverse site's
  upstream on any port. It does not allow it as a forward-proxy target.
- `:port` limits the entry to one port: `mule.local:8081`.
- `@forward` allows the host as a forward-proxy or `CONNECT` target
  instead, which every client of every tenant can then reach:
  `10.0.0.7:5432@forward`. Name the port where one is enough.
- `@both` allows both: `localhost@both`. `@reverse` is the same as
  naming neither.
- The proxy connects to IPv4 addresses only, so an entry for an IPv6
  address allows nothing.

The field lists each entry it refuses with the reason, and nothing is
saved while one is listed. A link-local or cloud metadata address, such
as `169.254.169.254`, is refused, and an allowed name that resolves to
one is refused when the proxy connects: no entry can allow such an
address. [Allowing a host](blocked-upstream-addresses.md#allowing-a-host)
has the full table.

The entries added here count only while `multi_user` is licensed. Without
it the page is absent and only the environment's hosts are allowed; the
added ones are kept for when the licence returns. The monitor's note on
a refused exchange links here for a super admin.

### Assistant

The [**Assistant**](app:/admin?admin_tab=assistant) page, or without
`multi_user` the Assistant card on the tenant's
[**Assistant**](app:/tenants/{tenant}?tenants_tab=assistant) section, holds
the installation's assistant settings. Its switch, **Allow the assistant on this
installation** (**Turn on the assistant** without `multi_user`), turns
the [assistant](assistant.md) sidebar off for the whole installation; it
is on by default, and the sidebar shows only while at least one backend
is ready. Each tenant also has its own switch, its rule of who may use
the assistant and its own API backends
([tenant settings](assistant.md#tenant-settings)). **Default backend**
sits under the switch, and **Keep conversations for (days)** sets how
many days an unused conversation is kept (30 by default) before the
hourly cleanup removes it with its messages. Each field has one line of
help; **More** beside it opens the rest.

Each of the three [backends](assistant.md#backends) has a section of its
own: its name, a badge saying whether it is ready or what it lacks, one
line on what it is, and **Use this backend**. A backend switched off
shows only that; its fields come back, as they were, when it is switched
on. The settings most installations leave alone (**Tools**, **Prompt
caching**, **Context window**, the coding agent's **Program path**) sit
under **Advanced**, which starts open when one of them is set. With `multi_user`, each also has
**Share with every tenant**: super admins may always use the
installation's backends, everyone else only the shared ones. A shared
coding agent runs on this machine signed in as whoever signed it in
here, and a shared API backend spends the installation's key. Each also
has **Suggest what to say next**, on by default: after each answer in a
conversation on that backend, one more request (on the coding agent, a
short run of its own) writes a
[suggested reply](assistant.md#a-suggested-reply) under the message
box. A tenant's own backends have the same switch.

- **Coding agent (local CLI)** says whether the program was found on the
  proxy's machine, with its path and version, or why not. It is on
  unless switched off, except in a container (Docker or Podman) that has
  no coding agent: there the program would start inside the container,
  out of reach of the agent, login and files on the host, so it is off
  by default and the card says so. **Program path** names the program
  when it is not the one on the proxy's `PATH` (empty searches the
  `PATH`): an absolute path, run with `--version` before it is saved and
  refused when that fails. When the proxy's configuration sets the path
  (`assistant_executable`), the field shows it and cannot be changed.
  **Detect again** looks for the program again without a restart, after
  installing or signing in to it. **Works in** names a folder on this
  machine the agent may work in, and **Extra folders** more folders, one
  absolute path per line; each must exist and be readable by the proxy's
  operating-system user. They give the agent file and command tools, in
  super admins' conversations only; see
  [files and commands](assistant.md#files-and-commands).
- **Anthropic API** takes a **Model** (a built-in default when blank), a
  default **Effort** (blank leaves the model's default) and an API key.
  **Prompt caching**, on by default, marks what every step of a task
  re-sends (the instructions, the tools, the conversation so far) for the
  provider's cache, which reads it again at a fraction of the price and
  sooner. Turn it off only for a gateway in front of the API that refuses
  the cache fields. A tenant's own backend has the same switch.
- **OpenAI-compatible API** takes a **Base URL**
  (OpenAI's own service when blank; `http://127.0.0.1:11434/v1`
  for a model server on the proxy's machine, or
  `http://host.docker.internal:11434/v1` for one on the host of a
  containerised proxy), a **Model**, which it needs, a default
  **Reasoning** level and an API key, which a server on the proxy's own
  machine does not need. **Reasoning** is sent as
  `reasoning_effort` only when set: **Off** (`none`) turns a thinking
  model's thinking off, which makes a local model answer far sooner, and
  **The model's default** sends nothing, for a service that does not
  take the field. The proxy calls the base URL from its own machine and
  sends it the conversation, so it reaches whatever that machine
  reaches, internal hosts included. Point it only at a model service you
  trust.
- **Tools**, on both API backends, picks the tool list the model is
  offered: **All tools**, or **Compact**, the tools most tasks need, with
  the rest found on demand. Compact makes the prompt about a fifth of the
  size, which a model on the proxy's own machine answers far sooner.
  **Default** picks Compact when the address is on the proxy's machine or
  a private network (a loopback, private, shared or link-local address,
  `localhost`, `host.docker.internal`, or a name ending in `.local`,
  `.localhost`, `.internal` or `.lan`), and All tools otherwise. The
  Anthropic API backend also lists **Deferred**: Compact's tools up
  front, the rest sent unread and found by the API's own tool search.
- **Context window**, on the OpenAI-compatible backend, is the model's
  context in tokens, as its server runs it (the proxy cannot ask it).
  When set, old tool results are cleared once what the assistant sends
  passes 60% of it, one tool result is cut at a sixteenth of it (at
  least 16 KB), and a conversation's **Context** shows a percentage.
  Empty keeps the defaults: clearing at about 40,000 tokens and results
  up to 100 KB. A tenant's own backend has the same field.

A key field is never filled in again after a save: the card says a key is
stored, and **Remove the stored key** removes it; leaving the field blank
keeps it. A key in the proxy's environment replaces the stored one, and
the card says so: `ASSISTANT_PROVIDER_API_KEY` for the **Anthropic
API**, `ASSISTANT_CHAT_API_KEY` for the **OpenAI-compatible API**.
A tenant that switched on an API backend of its own, with its own key,
runs on that key and not on this one; the card names each such tenant
under the key field and links to its Assistant settings, where its key
is changed. **Default backend** is what a new conversation runs on for a user
who has not picked one. **Models users may pick**, per backend, is a
comma-separated list (the coding agent's short model names for the
coding agent, model ids for the APIs) offered in the sidebar's model
picker next to the backend's default; empty means no picker. **Fetch
models** fills the field from the provider's own list, with the key and
address as entered, before **Save** (the coding agent takes the
Anthropic API's list when its key is entered, and otherwise its short names and the current model
ids the proxy knows); remove the ones not to offer, then **Save**. A model
removed from the list falls back to the default on the next message.
**Models that read images** and **Models that read PDFs**, per backend,
say which models a message may carry such files to: model ids,
comma-separated, where `*` matches anything (`claude-*`, or `*` for every
model). They apply to the backend's default model as to the ones in the
picker. Left as they come, the coding agent and the Anthropic API read
both (`*`) and an OpenAI-compatible model neither, since only its server
knows whether it reads pictures; empty means none. Text files go into the
message as text, so every model reads them.
**Effort** and **Reasoning** are defaults too: each conversation can pick
its own level in the sidebar.

**Record the assistant's model calls**, with **Tenant to record**, sends
each model call of the two API backends, for a conversation in that
tenant, through the proxy itself, which records it as one of that
tenant's exchanges. A conversation in any other tenant is not recorded,
and neither is the coding agent. See
[recording the assistant's model calls](assistant.md#recording-the-assistants-model-calls).

