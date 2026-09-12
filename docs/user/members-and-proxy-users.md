---
title: Members and proxy users
section: Tenant administration
order: 31
summary: Who may use the web application for a tenant, and how clients on the proxy port prove which proxy user they are.
verified: "0.1.0"
---

A tenant has two kinds of identities. **Members** are user accounts
that sign in to the web application and hold a role in the tenant.
**Proxy users** are the identities a client presents on the proxy port
so that its traffic is recorded under the right tenant. A member never
authenticates proxy traffic, and a proxy user cannot sign in.

## Members and roles

A membership joins one user to one tenant with a role. The **Tenant
Members** tab on the tenant page lists them with **User**, **Role**,
**Joined** and **Actions**; under the email it marks a **Super Admin**,
a **Disabled** membership, and an **Unverified** account that has not
confirmed its email yet.

| Role         | Label in the list | May                                                                 |
|--------------|-------------------|---------------------------------------------------------------------|
| `tenant_admin` | **Administrator** | Everything: the tenant page, settings, members, proxy users, certificates |
| `test_admin`   | **Test Admin**    | Manage tests, scenarios, variables and proxy users; cannot open the tenant page |
| `log_viewer`   | **Log Viewer**    | Read recorded traffic and the lists; cannot manage tests or proxy users |

Routing rules are open to every member regardless of role.

The tenant page itself — every tab described on this and the following
pages — opens only for a `tenant_admin` (or a super admin whose
installation has `super_admin_bypass`); anyone else is redirected with
"You don't have permission to access this tenant page". A `test_admin`
can still create and edit proxy users through the API and MCP tools,
since those resources authorise both roles.

**Add Member** takes an **Email Address** and a **Role**; the role
defaults to **Log Viewer**, the least privileged one. An address
that belongs to an existing user is added at once; an unknown address
creates the account and sends an invitation email with a link to set a
password. Each row's actions are **Edit role** (an inline select with
**Save** and **Cancel**), **Disable member** / **Enable member**, and
**Remove member**; an unverified member also gets **Resend invitation
email**. Your own row shows **Current user** instead of actions — you
cannot remove or disable yourself. There is no other guard: an
administrator can demote or remove the only other administrator.

Disabling keeps the row but revokes access to this tenant only; the
user's other memberships are untouched. Removing deletes the membership.

Adding a member, changing a role and enabling or disabling one require
the `multi_tenant` feature — managing memberships is what that feature
is — and the tab is not shown without it. Removing a member is never
gated, so a tenant can shrink back to a single user after a licence
lapse. The `add_tenant_member`, `update_member_role` and
`remove_tenant_member` MCP tools follow the same rule.

## Proxy users

A proxy user is the identity a connection on port 8888 resolves to. It
carries a **Display Name** (shown in logs and on exchanges), a generated
username of the form `proxy_user_<16 hex digits>`, an **Active** flag,
and the authentication methods below. The **Proxy Users** tab lists
them with **Name**, **Authentication**, **Usage** (requests in the
last 24 hours and the last use) and **Actions**.

**New Proxy User** asks for the display name and the methods. When
**Password** is among them the proxy mints a 16-byte random password
and shows it once, in a credentials box headed "Proxy user created!
Save these credentials - the password won't be shown again." The hash
is stored; the password is not, and there is no way to read it back.
**Regenerate password** in the row mints a new one, again shown once.

Editing a user can add or remove methods. Removing **Password** retires
the stored hash, so a forgotten or leaked password cannot come back by
re-ticking the box: adding **Password** to a user that has none mints a
fresh password and reveals it once after saving. Deactivating a user
refuses its connections on the next request. A proxy user that has
ever served a request cannot be deleted — the row is the audit trail
for its exchanges — so **Deactivate** is the way to retire one.

With **IP address** ticked, **Manage IP addresses** opens the list of
source addresses that resolve to this user: single addresses only, no
ranges, at most 10 per user, and each address may belong to one proxy
user in the whole installation. A user with the IP method and no
address is marked "None configured - proxy access disabled".

The MCP tools `create_proxy_user`, `update_proxy_user`,
`regenerate_proxy_user` and `delete_proxy_user` do the same; a minted
password comes back once in the tool's response.

## Authentication methods

A proxy user has one or more methods and a **Method Matching** rule:

| Method              | Evidence                                              |
|---------------------|-------------------------------------------------------|
| **Password**        | `Proxy-Authorization: Basic` with the username and minted password |
| **IP address**      | The connection's source address is in the user's list |
| **Client certificate** | The connection is TLS to the proxy port and presents a registered access certificate |

**Any selected method (OR)** — the default — authenticates the
connection as soon as one method matches. **All selected methods
(AND)** requires every ticked method to pass and to resolve to the
same proxy user; with a certificate in the set, such a user can only
connect over TLS to the proxy port, and the tab says so.

On a plain connection the proxy first looks the source address up in
its IP cache; only users with the IP method are in it. A hit with
**Any** authenticates as `ip`. A miss falls back to the
`Proxy-Authorization` header, authenticating as `basic`. Under **All**
over password and IP, both must hold and name the same user, recorded
as `both`. A connection that proves nothing gets
`407 Proxy Authentication Required` and is closed. After 10 failed
attempts from one address the proxy answers `429 Too Many Requests`
for a minute before looking at credentials at all.

```mermaid
flowchart TD
    A[Connection on port 8888] --> B{Source IP in a user's list?}
    B -- yes, match Any --> C[Authenticated: ip]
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
SHA-256 fingerprint, which is unique across the whole installation, and
never validates the chain — the issuer is irrelevant, so a self-signed
certificate works. The **Access Certificates** section sits above the
list on the **Proxy Users** tab, because certificates are registered
first and assigned to a proxy user afterwards; an **Unassigned**
certificate authenticates as nobody.

There are two ways to get one:

- **Register Certificate** — the client generated its own key pair;
  paste the **Certificate (PEM)**. No private key is uploaded.
- **Generate Certificate** — the proxy mints an RSA-2048 self-signed
  certificate with the given **Validity (days)** (1–1095, default 365).
  The private key is shown exactly once, in the **Access Certificate
  Generated** dialog, as PEM and as a PKCS#12 bundle protected by the
  passphrase you gave or one generated for you. Nothing in that dialog
  can be retrieved later; if the key is lost, delete the certificate
  and generate another.

The table shows **Name / Status**, **Proxy User**, **Subject**,
**Validity** with an expiry badge (**Expires in N days** under 30 days,
**Expired** after), and the fingerprint. **Deactivate** keeps the row
but stops the certificate from authenticating; delete removes it. A
proxy user binds a certificate through the **Client certificate**
method's picker in its own create or edit dialog, which lists the
unassigned certificates plus the ones already bound to that user.

Certificate material is immutable: to rotate, register or generate a
new certificate and delete the old one. A change takes effect at once
on the node that made it and within 30 seconds on the others; open
connections are never cut, so revoking a certificate refuses new
connections only. Registering, generating and changing certificates
needs the `secure_ingress` feature, which the free tier includes; the
MCP tools are `create_proxy_client_cert`, `generate_proxy_client_cert`
(the private key comes back once as `private_key_pem`),
`activate_proxy_client_cert`, `deactivate_proxy_client_cert` and
`delete_proxy_client_cert`.

The client-side configuration — which flags to give `curl` — is on
[connecting clients](connecting-clients.md#tls-to-the-proxy).

## Pinning a version to one proxy user [pro]

A tenant activates one compiled mock version, one spy version and one rule
version, and every request uses them. A proxy user can override any of the
three for its own traffic, which is what lets one client try a new version
while everyone else stays on the current one — a canary, or a rollback for
a single integration.

The row for each proxy user carries a **Mock:**, **Spy:** and **Rule:**
selector, shown only for the types that actually have compiled versions.
Each offers:

| Choice | Effect for this proxy user |
|---|---|
| **Tenant Default** | Whatever the tenant has active — the active version number is shown beside the label |
| **Interpreted** | Skip compiled matching entirely and evaluate conditions one by one |
| **v1**, **v2**, … | Pin that specific version, whether or not the tenant has it active |

A pin holds until you change it: a later tenant-wide activation does not
move a pinned user, so pins are worth clearing once a rollout is done.
**Tenant Default** clears one.

Pinning is gated by the `compiled_proxy_users` licensing feature. Clearing
a pin back to **Tenant Default** is deliberately left ungated, so an
installation that loses the licence can still unpin its users.

## Screenshots

![Tenant members](images/tenant-members-light.png#gh-light-mode-only)
![Tenant members](images/tenant-members-dark.png#gh-dark-mode-only)

![Proxy users](images/proxy-users-light.png#gh-light-mode-only)
![Proxy users](images/proxy-users-dark.png#gh-dark-mode-only)
