---
title: Members and proxy users
section: Tenant administration
order: 31
summary: Who may use the web application for a tenant, and how clients on the proxy port prove which proxy user they are.
verified: "0.1.0"
---

**Proxy users** are the identities a client presents on the proxy port
so that its traffic is recorded under the right tenant. They are not
accounts: a proxy user cannot sign in to the web application, and the
account you sign in with never authenticates proxy traffic. Proxy users
live on the [tenant page](app:/tenants/{tenant}) (`/tenants/<id>`), which
opens for the tenant's admin; see
[the tenant page](tenant-settings.md#the-tenant-page).

## Members and roles [pro]

With the `multi_user` and `multi_tenant` gates a tenant also has
**members**: user accounts that sign in to the web application and hold
a role in the tenant. The roles below apply on every installation, but
managing members is gated: the tab is shown only with the `multi_tenant` feature, and adding
a member, changing a role and enabling or disabling one are refused
without it. Removing a member is never gated at the API (the
`remove_tenant_member` MCP tool, a JSON:API `DELETE`), so a tenant can
shrink back to a single user after a licence lapse although the tab is
gone. A direct link to the tab on an installation without the feature
renders an empty tab body.

A membership joins one user to one tenant with a role. The
[**Tenant Members**](app:/tenants/{tenant}?tenants_tab=members) tab
(`?tenants_tab=members`) lists them with **User**, **Role**, **Joined**
(in your timezone) and **Actions**, ten rows per page. The email is
struck through when the membership is disabled, and under it the tab
marks a **Super Admin** account, a **Disabled** membership and an
**Unverified** account that has not yet followed the link in its
invitation or confirmation email (only when email is enabled; with
email off nothing is confirmed and the marker is not shown). Rows are in the order the members
joined.

| Role           | Label in the list | May                                                                     |
|----------------|-------------------|-------------------------------------------------------------------------|
| `tenant_admin` | **Administrator** | Everything: the tenant page, settings, members, proxy users, certificates |
| `test_admin`   | **Test Admin**    | Manage tests, variables and proxy users; cannot open the tenant page |
| `log_viewer`   | **Log Viewer**    | Read recorded traffic and the lists; cannot manage tests or proxy users |

Routing rules are open to every member regardless of role. A
`test_admin` can create and edit proxy users through the JSON:API,
whose policy authorises both roles; the MCP proxy-user tools need a
tenant-admin key.

### Adding or inviting a member

**Add Member** opens a dialog with **Email Address** and **Role**; the
role select lists **Log Viewer**, **Test Admin** and **Tenant Admin**
(the same role the list calls Administrator) and opens on **Log
Viewer**. The button is **Add/Invite Member**:

- An address that belongs to an existing account is added at once, with
  no email. If that account never confirmed its address it shows as
  **Unverified**, and **Resend invitation email** is how to send it a
  link.
- When email is enabled (the Admin Panel's
  [**System**](app:/admin?admin_tab=system) tab), an unknown address
  creates the account with a random password and
  sends two emails: the ordinary **Confirm your email address** message
  that every new account gets, and **You've been invited to Reactive
  Proxy** with a **Set Up Your Account** link that is valid for three
  days. Following that link sets the password and confirms the address
  in one step. Creating an account is a super-admin action, so a tenant
  admin who is not a super admin can add existing users but not invite
  new addresses; the dialog answers "You don't have permission to
  perform this action". Invitations need the `multi_user` feature (and,
  being a super-admin action, the `super_admin_bypass` gate): without
  them no account is created from here and no password email is sent (see [admin users and tenants](admin-users-and-tenants.md)).
- With email off an unknown address is refused and no account is
  created, because nobody could ever sign in to it: "No account with
  that address was found, and this installation does not send email, so
  nobody can be invited. A super admin must first create the account,
  with a password, under Admin → Users." The dialog says the same before you
  submit, the button reads **Add Member**, and the **Unverified** marker
  and **Resend invitation email** are not shown
  ([what turning email off changes](admin-users-and-tenants.md#what-turning-email-off-changes)).

"User is already a member of this tenant" is the one error the dialog
checks for before saving.

### Changing a role, disabling and removing a member

Each row's actions are **Resend invitation email** (unverified accounts
only, and only when email is enabled), **Edit role**, **Disable member** / **Enable member** and
**Remove member**; only Remove asks for confirmation. Your own row shows
**Current user** instead of actions, which is the only thing that stops
you removing or disabling yourself; there is no other guard, so an
administrator can demote or remove the only other administrator, and a
super admin can remove the last one. **Edit role** turns the badge into
a select, opened on the current role, with **Save** and **Cancel**.

Disabling keeps the row but revokes access to this tenant only: the
tenant disappears from the user's switcher, the tenant page and the
MCP session, and the user's other memberships are untouched. Removing
deletes the membership and nothing else; the account stays. The
**Members** count in the page header counts disabled memberships too.

The MCP tools `list_tenant_members`, `add_tenant_member` (a user id
and a role — it never creates an account or sends an invitation),
`update_member_role` (role and disabled flag) and
`remove_tenant_member` follow the same gate, except that listing is
open to every role and never gated.

## Proxy users

A proxy user is the identity a connection on the proxy port resolves
to. It carries a **Display Name** (up to 100 characters, shown in logs
and on exchanges), a generated username of the form
`proxy_user_<16 hex digits>`, an **Active** flag, and the
authentication methods below. The
[**Proxy Users**](app:/tenants/{tenant}?tenants_tab=proxy) tab
(`?tenants_tab=proxy`) lists them with **Name** (display name,
username, **Active** or **Inactive**), **Authentication**, **Usage**
(**Requests (24h)** and **Last used**) and **Actions**, by display
name, ten rows per page. The tab itself needs no licence.

The **Authentication** column shows one badge per method (**Password**,
**IP**, **Cert**), an **any of** / **all of** badge when there is more
than one, the IP list or "None configured - proxy access disabled" for
the IP method, a count of registered certificates for the certificate
method — or the warning "No registered certificate — this user cannot
authenticate this way yet" when there is none — and "Can only connect
over TLS to the proxy port" for a user that requires a certificate under
**All**. The certificate count includes deactivated and expired
certificates, which the proxy refuses all the same.

### Creating a proxy user

**New Proxy User** asks for the display name and the methods;
**Password** is ticked by default and **Method Matching** is **Any
selected method (OR)**. Ticking **Client certificate** reveals a picker
of the unassigned [access certificates](#access-certificates), with the
note that unchecking one releases it rather than deleting it; without
any it says so and points at the section above the list. When
**Password** is among the methods the proxy mints a 16-byte random
password and shows it once, in a credentials box headed "Proxy user
created! Save these credentials - the password won't be shown again."
with the username, the masked password (eye to reveal, button to copy)
and an **Authentication** summary such as "all of: Password + Cert".
The hash is stored; the password is not, and there is no way to read it
back.

### Regenerating a lost password

**Regenerate password** in the row mints a new password, shown once in
the same credentials box, and retires the old one. It is the
only remedy for a lost password, since the stored hash cannot be read
back.

### Editing, deactivating and deleting a proxy user

**Edit proxy user** can rename the user and add or remove methods.
Removing **Password** retires the stored hash, so a forgotten or leaked
password cannot come back by re-ticking the box: adding **Password** to
a user that has none mints a fresh password and reveals it once after
saving, as the dialog's note says. Removing **Client certificate**
releases every certificate bound to the user. Removing **IP address**
hides the address list but keeps it, so the same addresses are live
again if the method is re-ticked later. **Deactivate** refuses the
user's connections on the next request. A proxy user that served a
request in the last 24 hours — the same window as **Requests (24h)** —
cannot be deleted: "Cannot delete proxy user that served traffic in the
last 24 hours. Please disable it instead." Deactivate it, and it can be
deleted once a day has passed without traffic. Deleting a user deletes
its addresses; its access certificates survive as **Unassigned**. The
user's recorded exchanges are kept either way.

### Allowing a client by IP address

With **IP address** ticked, **Manage IP addresses** opens the list of
source addresses that resolve to this user, each with an optional
description, its own **Active** toggle and its own usage. Single IPv4
or IPv6 addresses only, no ranges; at most 10 per user; and each address
may belong to one proxy user in the whole installation ("This IP
address is already in use or is invalid. Each IP can only be assigned
once.").

The MCP tools `list_proxy_users`, `create_proxy_user`,
`update_proxy_user`, `regenerate_proxy_user` and `delete_proxy_user`
do the same; a minted password comes back once in the tool's response
and is never listed.

## Authentication methods

A proxy user has one or more methods and a **Method Matching** rule:

| Method                 | Evidence                                                                          |
|------------------------|-----------------------------------------------------------------------------------|
| **Password**           | `Proxy-Authorization: Basic` with the username and minted password                |
| **IP address**         | The connection's source address is in the user's list                             |
| **Client certificate** | The connection is TLS to the proxy port and presents a registered access certificate |

**Any selected method (OR)** — the default — authenticates the
connection as soon as one method matches. **All selected methods
(AND)** requires every ticked method to pass and to resolve to the
same proxy user; with a certificate in the set, such a user can only
connect over TLS to the proxy port, because a plain connection cannot
present one.

On a plain connection the proxy first looks the source address up in
its IP cache; only active users with the IP method are in it. A hit
under **Any** authenticates as `ip`. A miss falls back to the
`Proxy-Authorization` header, authenticating as `basic`. Under **All**
over password and IP, both must hold and name the same user, recorded
as `both`. On a TLS connection the certificate is matched at the
handshake and recorded as `cert`, or `cert+basic`, `cert+ip` and
`cert+basic+ip` when **All** also demands the other methods — the
address is checked at the handshake, the password on the first request.
That value is the **Auth Method** shown on the connection and on every
exchange. A connection that proves nothing gets
`407 Proxy Authentication Required` and is closed. After 10 failed
attempts from one address, a refused certificate included, the proxy
answers `429 Too Many Requests` for a minute before looking at
credentials at all.

```mermaid
flowchart TD
    A[Connection on the proxy port] --> T{TLS with a registered certificate?}
    T -- yes --> C[Authenticated: cert, plus basic/ip under All]
    T -- no --> B{Source IP in a user's list?}
    B -- yes, match Any --> I[Authenticated: ip]
    B -- yes, match All --> D{Password names the same user?}
    D -- yes --> E[Authenticated: both]
    D -- no --> X[407 and close]
    B -- no --> F{Proxy-Authorization valid?}
    F -- yes --> G[Authenticated: basic]
    F -- no --> X
```

Verified credentials are cached for five minutes per node, and the
user's active flag is re-checked on every cached hit. TLS on the proxy
port, and the certificate method, are covered under
[TLS to the proxy](connecting-clients.md#tls-to-the-proxy).

## Access certificates

An access certificate is the public certificate a client presents when
it connects to the proxy port over TLS. The proxy identifies it by its
SHA-256 fingerprint, which must be unique across the whole
installation, and never validates the chain — the issuer is irrelevant,
so a self-signed certificate works. The **Access Certificates** section
sits above the list on the
[**Proxy Users**](app:/tenants/{tenant}?tenants_tab=proxy) tab, because
certificates are registered first and assigned to a proxy user
afterwards; an **Unassigned** certificate authenticates as nobody.

### Registering or generating a certificate

There are two ways to get one, and both dialogs take a **Name**, a
**Description** and an optional **Proxy User** (**Leave unassigned for
now** is the first choice):

- **Register Certificate** — the client generated its own key pair;
  paste the **Certificate (PEM)**, a single leaf certificate. No private
  key is uploaded. An already expired certificate is refused; one that
  is not yet valid is accepted and refused on the wire until its start
  date.
- **Generate Certificate** — the proxy mints an RSA-2048 self-signed
  certificate with the name as common name and the given **Validity
  (days)** (1–1095, default 365). The private key is shown exactly once,
  in the **Access Certificate Generated** dialog: the certificate and
  key as PEM with copy buttons and download links (`<name>-cert.pem`,
  `<name>-key.pem`), and a `<name>.p12` PKCS#12 bundle protected by the
  **PKCS#12 passphrase** you gave or one generated and shown with it.
  The bundle needs the `openssl` binary on the server; without it the
  dialog says so and offers PEM only. Nothing in that dialog can be
  retrieved later — closing it, or a reconnect of the page, ends the
  offer — so if the key is lost, delete the certificate and generate
  another.

The table lists **Name / Status**, **Proxy User** (or **Unassigned**),
**Subject**, **Validity** with a badge (**Valid**, **Expires in N
days** under 30 days, **Expired**) and the first 16 characters of the
fingerprint with a copy button for the whole value, oldest first, ten
per page. **Deactivate** keeps the row but stops the certificate from
authenticating; **Delete** removes it.

### Assigning a certificate to a proxy user

A new certificate can be bound while it is created, through the **Proxy
User** select of the Register and Generate dialogs. A certificate that
already exists has no such select: open **Edit proxy user** on the
[**Proxy Users**](app:/tenants/{tenant}?tenants_tab=proxy) list and tick
it in the **Client certificate** picker, which lists the unassigned
certificates plus the ones already bound to that user. Unticking one
releases it back to **Unassigned**; it is not deleted.

### Revoking and rotating a certificate

Certificate material is immutable: to rotate, register or generate a
new certificate and delete the old one. A change takes effect at once
on the node that made it and within 30 seconds on the others; open
connections are never cut, so revoking a certificate refuses new
connections only. A presented certificate that is unknown, unassigned,
deactivated, expired, not yet valid, bound to an inactive user or to a
user without the certificate method is refused, never downgraded to
anonymous, and the refusal is listed on the monitor's
[SSL errors tab](monitor-tabs.md#ssl-errors).

Registering, generating and changing certificates needs the
`secure_ingress` feature, which the free tier includes; without it the
section is read-only and says so. The MCP tools are
`list_proxy_client_certs`, `create_proxy_client_cert`,
`generate_proxy_client_cert` (the private key comes back once as
`private_key_pem`), `activate_proxy_client_cert`,
`deactivate_proxy_client_cert` and `delete_proxy_client_cert`; unlike
the dialogs, the two creating tools require a `proxy_user_id`.

The client-side configuration — which flags to give `curl` — is on
[connecting clients](connecting-clients.md#tls-to-the-proxy).

## Pinning a version to one proxy user [pro]

A tenant activates one compiled mock version, one spy version and one rule
version, and every request uses them. A proxy user can override any of the
three for its own traffic, which is what lets one client try a new version
while everyone else stays on the current one — a canary, or a rollback for
a single integration.

The row for each [proxy user](app:/tenants/{tenant}?tenants_tab=proxy)
carries a **Mock:**, **Spy:** and **Rule:** selector, shown only for the
types that actually have compiled versions. Each offers:

| Choice | Effect for this proxy user |
|---|---|
| **Tenant Default** | Whatever the tenant has active — the active version number is shown beside the label |
| **Interpreted** | Skip compiled matching entirely and evaluate conditions one by one |
| **v1**, **v2**, … | Pin that specific version, whether or not the tenant has it active |

The list of versions is capped by the tenant's **Compiled Versions to
Keep** setting; a pinned version older than that stays selectable on its
own row. A pin holds until you change it: a later tenant-wide activation
does not move a pinned user, so pins are worth clearing once a rollout
is done. **Tenant Default** clears one.

Pinning is gated by the `compiled_proxy_users` licensing feature, and the
selectors are not shown without it. A pin set earlier keeps applying
after a licence lapse, and clearing one is never gated: a notice appears
above the table while any user still holds a pin, and each pinned user's
row keeps a reduced selector per pin, showing the pinned version and
offering only **Tenant Default (clear pin)**. A user without a pin shows
nothing, and a new pin cannot be set. The JSON:API `PATCH` of the proxy
user clears a pin too (set the version to null), and so does the MCP
tool `update_proxy_user` with `clear_version_pins`.
