---
title: Members and clients
section: Tenant administration
order: 31
summary: Who may use the web application for a tenant, and how clients on the proxy port prove which client they are.
verified: "0.9.0"
---

A tenant has two kinds of identity. **Members** are user accounts that
sign in to the web application and hold a role in the tenant.
**Clients** are the programs and partners whose traffic goes through
Alternera: each proves which client it is on the proxy port or at a
reverse site, so that its traffic is recorded under the right tenant. A
client cannot sign in to the web application, and the account you sign
in with never authenticates proxy traffic.
Both are managed on the [tenant page](app:/tenants/{tenant}), which
opens for the tenant's admin (see
[the tenant page](tenant-settings.md#the-tenant-page)). This page
covers roles, members, clients and how they authenticate, access
certificates and version pinning.

## Roles

A role says what an account or an API key may do in one tenant. There
are three, each including the one before it:

| Role           | Label             | In short                                                        |
|----------------|-------------------|-----------------------------------------------------------------|
| `log_viewer`   | **Log Viewer**    | Reads recorded traffic, pipelines, tests and the lists; exports nothing |
| `developer`   | **Developer**    | Also exports, and writes tests, variables, pipelines and what belongs to them (releases, API definitions, schemas, triggers, stores), systems, and anyone's requests and tasks |
| `tenant_admin` | **Administrator** | Also the tenant page: settings, environments, members, clients, certificates; and people |

A role is held in two places. A **membership** gives a user account its
role in a tenant, and an **API key** carries a role of its own, which
can never exceed the role its creator holds in the key's tenant when the
key is made. On an installation without the `multi_user` gate the one
account is an Administrator, so roles matter there for API keys only: a
key made for a script or an assistant can be given less than its owner
has.

A fourth key role, **Super Admin**, is not a tenant role: it belongs to
a tenant-less key of a super admin and is described under
[API keys](api.md#creating-an-api-key).

### What each role may do

The three ways in do not ask the same question, so the table gives the
lowest role that is let through on each. "Any" is any of the three
roles; a dash means the surface does not offer it.

| Capability                                   | Web application | JSON:API       | MCP tools      |
|----------------------------------------------|-----------------|----------------|----------------|
| Read recorded traffic, search it             | Any             | Any            | Any            |
| See [masked](recording.md#masking) values as recorded | `tenant_admin`, or **May see masked values** | the same | the same |
| Replay an exchange                           | `developer`    | —              | —              |
| Read pipelines                               | Any             | Any            | Any            |
| Create, edit and delete pipelines            | `developer`    | `developer`   | `developer`   |
| Compile pipelines, choose the active version | `developer`    | `developer`   | `developer`   |
| Create, activate and delete pipeline releases | `developer`   | `developer`   | `developer`   |
| Switch release control                       | `tenant_admin`  | `tenant_admin` | `tenant_admin` |
| Create, edit and delete API definitions      | `developer`    | `developer`   | `developer`   |
| Write schemas, triggers and stores           | `developer`    | —              | `developer`   |
| Create, edit and delete systems              | `developer`    | —              | `developer`   |
| Change anyone's request or task, plan, assign | `developer`   | —              | `developer`   |
| Read tests and their executions              | Any             | Any            | Any            |
| Create, edit and delete tests                | `developer`    | `developer`   | `developer`   |
| Read variables                               | `tenant_admin`  | Any            | Any            |
| Create, edit and delete variables            | `tenant_admin`  | `developer`   | `developer`   |
| Create, edit, reorder and delete environments | `tenant_admin` | `tenant_admin` | —              |
| Read auth profiles                           | `tenant_admin`  | —              | Any            |
| Create, edit and delete auth profiles        | `tenant_admin`  | —              | `tenant_admin` |
| List clients: name and whether active    | `tenant_admin`  | `developer`   | Any            |
| Read the rest of a client                | `tenant_admin`  | `developer`   | `developer`   |
| Edit a client, regenerate its password   | `tenant_admin`  | `developer`   | `tenant_admin` |
| Create and delete clients                | `tenant_admin`  | —              | `tenant_admin` |
| Read tenant settings                         | `tenant_admin`  | Any            | Any            |
| Change tenant settings                       | `tenant_admin`  | `tenant_admin` | `tenant_admin` |
| List members: name and id                    | `tenant_admin`  | `tenant_admin`; anyone reads their own membership | Any |
| Read a member's address, role and state      | `tenant_admin`  | `tenant_admin`; anyone reads their own membership | `tenant_admin` |
| Add members, change a role, remove           | `tenant_admin`  | `tenant_admin` | `tenant_admin` |
| Create, activate and delete certificates     | `tenant_admin`  | `tenant_admin` | `tenant_admin` |
| Export anything                              | `developer`    | `developer`   | `developer`   |
| Apply an import                              | What each imported resource demands | What each imported resource demands | `developer`, then what each imported resource demands |
| Acknowledge a notification                   | Any             | Any            | `tenant_admin` |
| Trigger a data cleanup                       | `tenant_admin`  | —              | `tenant_admin` |

Everything on the [tenant page](app:/tenants/{tenant}) needs
`tenant_admin` in the web application because the page itself opens for
nobody else; that is why variables, auth profiles and clients are
stricter there than over the API. Gated capabilities need their
licensing feature on top of the role.

### Which role is asked

A signed-in user acts with the role of their membership. A disabled
membership counts as none.

An API key acts with the **lower of two roles**: the one the key
carries and the one its owner holds in the tenant at the moment of the
request. So a key can be given less than its owner has, and it never
keeps more than its owner still has:

- Lower a member's role and their keys are lowered with it, at once.
- Disable or remove a membership and the member's keys for that tenant
  stop working, on the JSON:API, the MCP tools, the export and import
  endpoints and the operational endpoints under `/api/system`.
- Restore the role or the membership and the keys work again as they
  were made; nothing has to be regenerated.

A **Super Admin** key counts as one only while its owner is a super
admin and the `super_admin_bypass` gate is on. Without the gate it acts
with its owner's membership in the tenant, like any other key.

Where the table says "Any" for the JSON:API, a key of any role is let
through; where it names a role, the key's effective role has to reach
it.

### What a Developer does not see

A Developer builds pipelines but reads recorded traffic as a Log Viewer
does: what the tenant [masks](recording.md#masking) is shown masked,
unless **May see masked values** below is given. The value of a
[secret variable](variables-and-auth-profiles.md#secrets) never reaches a step,
a preview or a recording, whoever wrote the pipeline (the routes
written in a Camel step are the exception: they connect with it), and
whether a
[store is secret](caching-and-store.md#secret-stores) is an
Administrator's to decide.

> **A Developer can get at every secret variable of the tenant.** A step
> sends a secret to the server the step names, and the Developer who
> writes the step picks that server. A malicious Developer can therefore
> send each secret to a server of their own and read it there. The dots
> on the Variables page and the reference in the recordings stop a secret
> from being seen by accident; they do not stop someone who sets out to
> read it. Give the role only to people you trust with all the tenant's
> secret variables, and change the secrets when such a person leaves.

Masking hides values from view. It does not keep them from a pipeline:
a step works on the real request, so someone who writes steps can copy
a masked value to a place that is not masked, or send it on. That holds
for the traffic a saved pipeline handles and what it records, for a
request sent again with [Replay](replay.md), for the token an Authorize
step fetched, and for a secret a route written in a Camel step connects
with, since the route's author chooses the server it connects to.
Give the Developer role to people the tenant trusts with the traffic their
pipelines handle. A Developer also makes
[releases](pipelines.md#releases) and puts them live, so release
control is not a second pair of eyes on what a Developer wrote.

### May see masked values [pro]

With the `masking_access` gate an Administrator can let a member or an
API key below that role see what the tenant
[masks](recording.md#masking). The checkbox **May see masked values**
is in the **Add Member** dialog and under the role select when a row's
role is edited ("Recorded values are shown unmasked to this member.
Administrators always may."), and in the **Generate API Key** and
**Edit API Key** dialogs ("Recorded values are shown unmasked to this
key. Administrator and Super Admin keys always may."). For the
Administrator role it is shown ticked and disabled, since the role
carries it. In the lists an eye after the role badge marks a member or
key that was given it; an Administrator has no mark.

Nobody grants what they do not have: the checkbox is offered on a key
only to a user who may see masked values in the key's tenant, and the
server refuses anyone else with "you may not grant unmasked viewing
beyond your own access". The member and the key qualify each on their
own, so a key needs the checkbox, or the Administrator role, even when
its owner has it. Regenerating a key keeps the checkbox if its owner may
still grant it and drops it otherwise, saying so.

Without the gate the checkbox and the marks are not shown, what was
stored is kept and ignored, and only Administrators see recorded
values. Over MCP, `add_tenant_member` and `update_member_role` take
`view_unmasked`, and unticking is never refused.

## Members and roles [pro]

Roles apply on every installation, but managing members needs the
`multi_tenant` gate: the tenant page's **Members** entry is shown only with it, and adding a member,
changing a role and enabling or disabling one are refused without it.
Removing a member is never gated at the API (the `remove_tenant_member`
MCP tool, a JSON:API `DELETE`), so a tenant can shrink back to a single
user after a licence lapse although the entry is gone. A direct link to
the page without the feature renders an empty page.

A membership joins one user to one tenant with a role. The tenant page's
[**Members**](app:/tenants/{tenant}?tenants_tab=members) section
lists them with **User**, **Role**, **Joined** (in your timezone) and
**Actions**, ten rows per page, in the order the members joined. The
email is struck through when the membership is disabled, and under it
the page marks a **Super Admin** account, a **Disabled** membership and
an **Unverified** account that has not yet followed the link in its
invitation or confirmation email (only while email is enabled). The
list labels the roles **Administrator**, **Developer** and **Log
Viewer**; what each may do is under [Roles](#roles). When the tenant
lets **Tenant admins and chosen members** use the assistant, an
**Assistant** column ticks who may (see
[the assistant's tenant settings](assistant.md#tenant-settings)).

### Adding or inviting a member

**Add Member** opens a dialog with **Email Address** and **Role**; the
role select lists **Log Viewer**, **Developer** and **Tenant Admin**
(the role the list calls Administrator) and opens on **Log Viewer**. The
button is **Add/Invite Member**:

- An address that belongs to an existing account is added at once, with
  no email. If that account never confirmed its address it shows as
  **Unverified**, and **Resend invitation email** sends it a link.
- When email is enabled (the Admin page's
  [**Email**](app:/admin?admin_tab=email) page), an unknown address
  creates the account with a random password and sends two emails: the
  ordinary **Confirm your email address** message that every new account
  gets, and **You've been invited to Alternera** with a **Set Up
  Your Account** link that is valid for three days. Following that link
  sets the password and confirms the address in one step. Creating an
  account is a super-admin action, so a tenant admin who is not a super
  admin can add existing users but not invite new addresses; the dialog
  answers "Failed to create user: You don't have permission to perform
  this action". Invitations need the `multi_user` feature and the
  `super_admin_bypass` gate (see
  [users and tenants](admin-users-and-tenants.md)).
- With email off an unknown address is refused and no account is
  created, because nobody could ever sign in to it: "No account with
  that address was found, and this installation does not send email, so
  nobody can be invited. A super admin must first create the account,
  with a password, under Admin → Users." The dialog says the same before
  you submit, the button reads **Add Member**, and the **Unverified**
  marker and **Resend invitation email** are not shown
  ([what turning email off changes](admin-users-and-tenants.md#what-turning-email-off-changes)).

"User is already a member of this tenant" is the one error the dialog
checks for before saving.

### Changing a role, disabling and removing a member

Each row's actions are **Resend invitation email** (unverified accounts
only, and only when email is enabled), **Edit role**, **Disable member**
/ **Enable member** and **Remove member**; only Remove asks for
confirmation. **Edit role** turns the badge into a select, opened on the
current role, with **Save** and **Cancel**. Your own row shows **Current
user** instead of actions, which is the only thing that stops you
removing or disabling yourself; there is no other guard, so an
administrator can demote or remove the only other administrator, and a
super admin can remove the last one.

Disabling keeps the row but revokes access to this tenant only: the
tenant disappears from the user's switcher, the tenant page and the MCP
session, and the user's other memberships are untouched. Removing
deletes the membership and nothing else; the account stays. The
**Members** count in the page header counts disabled memberships too.

The MCP tools `list_tenant_members`, `add_tenant_member` (a user id and
a role — it never creates an account or sends an invitation),
`update_member_role` (role and disabled flag) and `remove_tenant_member`
follow the same gate, except that listing is open to every role and
never gated. What the list says depends on who asks: a tenant admin gets
each member's address, role and whether they are disabled, and everyone
else the names and ids of the members who are not disabled.

Where a request, a task, an alert or a message names a member, it shows
their name. A member who has given none shows as **Member** and the last
four characters of their id; only a tenant admin sees the address
instead, in the lists that offer one. Naming a member by address, to give
them a task over MCP for instance, works for a tenant admin; anyone else
names them by id or name.

## Clients

A client is the party a connection on the proxy port, or a request at a
reverse site, is recognised as. It carries a **Display Name** (up to 100 characters, shown in logs
and on exchanges, and unique in the tenant: an export names a pipeline's
client by it, so a second client of the same name is refused; case
counts, so `Billing` and `billing` are two names), a generated username of
the form
`client_<16 hex digits>`, an **Active** flag, and the
[authentication methods](#authentication-methods) below. The tenant page's
[**Clients**](app:/tenants/{tenant}?tenants_tab=clients) section
(`?tenants_tab=clients`) lists them with **Name** (display name, username,
**Active** or **Inactive**), **Authentication**, **Usage** (**Requests
(24h)** and **Last used**) and **Actions**, by display name, ten rows
per page, and an **Environment** column names each client's environment
with its colour, or "—" for none. The page
itself needs no licence. A row's actions are **Edit**,
**Deactivate** or **Activate** (pause and play icons) and **Delete**.

An installation whose first-install seed was run (`bin/seed` on a
release, also part of the development setup) starts with one client
in its default tenant, **Localhost Client**. Its only method is
**IP address**, with `127.0.0.1` reserved (the development setup adds
`172.18.0.1`, a container bridge's host address; a release does not), so
a client on the proxy's own machine is served without a credential.
Delete the addresses, or deactivate the client, where that is not wanted.

The **Authentication** column shows one badge per method (**Password**,
**API key**, **Issuer token**, **IP**, **Cert**), an **any of** / **all of** badge when there is more
than one, the IP list or "None configured - proxy access disabled" for
the IP method, a count of registered certificates for the certificate
method — or the warning "No registered certificate — this client cannot
authenticate this way yet" when there is none — and "Can only connect
over TLS to the proxy port" for a client that requires a certificate under
**All**. The certificate count includes deactivated and expired
certificates, which the proxy refuses all the same.

### The client editor

**Edit** and **New Client** open the client in a
[Workbench](workbench.md) tab, beside whatever else is open there.
The top line holds the display name, the username with a copy button,
and an **Active** switch that applies at once. Below it the sections,
listed on the left for jumping to one:

- **Sign-in**: one switch per [method](#authentication-methods), each
  with what it holds under it: the password's **Regenerate**, the client's
  [API keys](#api-keys), [token subjects](#token-subjects), the
  certificate picker and the [IP addresses](#allowing-a-client-by-ip-address).
  **Any method** / **All methods** says how they combine.
- **Access**: **Only from**, **Reverse sites**, **Groups** and **Token
  scopes**.
- **Permissions**: **Pipelines may act as this client**, **Test-control
  headers** and **Relay client address**.
- **Environment**: the environment the client's requests run in, on both
  doors: [**Saved**](variables-and-auth-profiles.md#saved-and-live),
  which runs the pipelines as saved, before a release makes them live, or
  **None**, the site's environment or what is live. Where licensing
  covers [environments](variables-and-auth-profiles.md#environments) it
  offers every one of the tenant's but those on another installation. It
  wins over a reverse site's.
- **Overrides**, where there are compiled versions to pin or a pin to
  clear: the [version pins](#pinning-a-version-to-one-client).
- **Usage**: requests in the last 24 hours, the last request (in UTC),
  the [usage plan](usage-plans.md), and **Connections in Live**, which opens
  the monitor's [Connections](monitor-tabs.md#connections) tab filtered to this client.
  They are read when the tab opens; **Refresh** reads them again.
- **Delete**.

The switches, fields and selects are saved together by **Save** in the
footer; **Discard** puts them back. Credentials act at once: a new API
key, a token subject or an IP address is stored when it is added, and
deleted when its bin icon is confirmed. **Close** with unsaved changes
asks "Discard your unsaved changes?" first. A password or API key shown
once is gone when you switch to another tab.

### Creating a client

**New Client** asks for the display name and at least one sign-in
method; **Password** is on by default and the methods combine as **Any
method**. Turning on **Client certificate** reveals a picker
of the unassigned [access certificates](#access-certificates), with the
note that unticking one releases it rather than deleting it; without
any it says so and points at the section above the list. **Create
client** saves it, and the tab becomes the new client's. When
**Password** is among the methods the proxy mints a 16-byte random
password and shows it once, in a box reading "Copy the password now. It
won't be shown again." with the username and the masked password (eye
to reveal, button to copy). The dialog shows it in a credentials box
headed "Client created! Save these credentials - the password won't
be shown again.", with an **Authentication** summary such as "all of:
Password + Cert".
The hash is stored; the password is not, and there is no way to read it
back.

Three further switches, all off by default:

- **Test-control headers** lets requests that authenticate as this client
  create, update and delete the tenant's tests with the
  `ALTERNERA-TEST-CREATE`, `-UPDATE` and `-DELETE` headers
  ([creating tests with headers](tests.md#creating-tests-with-headers));
  without it those are ordinary request headers. The tenant's
  **Auto-mock headers** switches (on the
  [**Auto-mock and staleness**](app:/tenants/{tenant}?tenants_tab=automock)
  section) have to be on as well. Switch it on for
  the client a test suite or a recording session runs as, not for the
  clients that ordinary programs share: whoever holds the credential can then
  overwrite and delete mocks. Such a client shows a **Test control** badge
  in the list.
- **Relay client address** lets a connection that authenticates as this
  client over the companion relay's channel say which client it is
  carrying, and has that address recorded as the client's. Switch it on
  for the client the relay itself connects as. Without it the connection
  is served all the same and recorded with the address the proxy sees,
  the relay's: a client that could name any address would decide
  what the tenant's records say about where its traffic came from. The
  box is offered where licensing covers the companion relay; a client that
  holds the permission shows a **Relay client address** badge in the
  list.
- **Pipelines may act as this client** lets a pipeline's Request,
  [Anypoint MQ](plugin-anypoint_mq.md) or [Amazon SQS](plugin-sqs.md)
  step call
  the forward side as this client: the call is authenticated, matched and
  recorded as the client's own traffic, and the client's forward-side
  pipelines and allowed hosts apply to it, so a forward-side pipeline
  matched on this client can add the called service's credentials. Only a
  tenant admin can change it, over the web application, the API and the
  MCP tools alike; a developer edits the rest of the client but not this,
  and the box is shown to tenant admins only. A client that holds the
  grant shows a **Pipelines may act as** badge in the list, and the
  call's exchange links back to the exchange that made it ([calls a
  pipeline made](recording.md#calls-a-pipeline-made)). Grant it to a client
  made for the purpose rather than to one a person or a client uses,
  because whoever writes a pipeline can then send requests with that
  client's reach. Turning it off takes effect on the next call on the node
that made the change, and on the other nodes within five minutes.

### Groups

**Groups** puts the client in named groups, which a pipeline's
[Client Group](pipelines.md#conditions) condition matches: a pipeline
for `partners` applies to the requests of every client in `partners`,
without naming each client. Type the names separated by commas; they are
saved trimmed, in lower case and each once. A name takes lower-case
letters, digits, `.`, `_` and `-`, starts with a letter or digit and is
at most 64 characters, and a client takes at most 32; a name in another
form is refused with a message naming it, and nothing is saved. Leave
the field empty for no groups. A change applies to the client's next
request.

The list shows a client's groups under its badges.

### Which pipelines a client can run

**What it can call**, under a client's usage in the
[**Clients**](app:/tenants/{tenant}?tenants_tab=clients) list, opens
the tenant's APIs and enabled pipelines from that client's side:

- For each [API definition that checks
  access](api-definitions.md#who-may-call-each-operation): the
  operations it can call and the scope that lets it (and whether it holds
  the scope by name or through a group), those it can call only with a
  token that carries a scope its token endpoint grants, how many are
  open, and those it is refused. The API lets anyone through to an open
  operation, and any signed-in client to one that asks only for signing
  in; the access settings of the pipelines that serve those still
  apply. The pipelines such an API covers are left out of the lists
  below and counted.

- **Let in by an access block**: the pipelines whose
  [access settings](pipelines.md#who-may-run-a-pipeline), or those of a
  pipeline wrapping them, name the client or one of its groups, with the
  scopes its token needs. A scope the tenant's token endpoint does not
  grant the client is named: it can still carry it in a token from a
  trusted issuer. A pipeline a wrapper refuses for only some of its
  requests says so.
- **Refused**: the pipelines whose block, or a wrapper's, does not let it
  in.
- How many enabled pipelines have no access block, their own or a
  wrapper's, and so let in any client.

Whether a request reaches a pipeline at all is still its match's, and
a site the client may not use refuses it first.

### Signing in at reverse sites

A client can also be the caller of an API the tenant publishes on a
[reverse site](reverse-proxy.md#asking-clients-to-sign-in). It signs in there with an
[API key](#api-keys), a token the tenant's token endpoint minted from
one of its keys, a [token from a trusted issuer](#token-subjects) or
its [access certificate](#access-certificates), whichever the site
accepts, and only by the [methods](#authentication-methods) ticked in
its form: **API key** covers its keys and the tokens minted from them,
**Token from a trusted issuer** its token subjects. A key, token or
certificate of a client without that method is refused like a revoked
one. A client meant only for reverse sites ticks only those methods.

**Reverse sites**, in the same form, says where the client signs in this
way: **All reverse sites**, or the sites ticked in the list under it, at
most 100. None ticked means nowhere. A site still decides for itself
whether it asks clients to sign in, and how. The list row shows "API
keys: 2 · Sites: all" (or `none`, or the number of sites).

#### API keys

The editor lists the client's keys under **API key**, which also holds
the form for a new one. A new key takes a **Name**, what the key is for, and an
optional expiry date; a key with an expiry stops signing in at the end of that day
(UTC). The new key is shown once, under "Copy the key … now", with a
copy button: only a hash of it is stored, so it cannot be shown again.
**I have copied it** closes the box. A key is `alternera_ck_` followed
by 32 characters; the list shows its first characters, its state
(**Active**, **Off** or **Expired**), and when it was created and
expires. **Turn off** (the pause icon) stops a key and
**Turn on** brings it back; **Delete** removes it after asking. A
change applies to the next request on the node that made it, and on the
other nodes within 30 seconds. **What happened with the keys**, below the
form, lists who made, replaced, changed, ended or removed a key and when,
the newest 20 entries first.

Over the MCP tools the fields are
`all_reverse_sites` and `reverse_site_ids` on `create_client` and
`update_client` (with `api_key` or `jwt` among `auth_methods`), and
the keys have `list_client_api_keys`,
`create_client_api_key` (the reply carries the key, once),
`update_client_api_key` and `delete_client_api_key`.

A key is also the client's `client_secret` at the tenant's
[token endpoint](reverse-proxy.md#tokens-from-the-tenant), which trades
it for a short-lived access token. **Token scopes**, in the client's form,
lists the scopes such a token may carry, separated by spaces or commas:
at most 32, each at most 128 characters, without spaces, quotes or
backslashes. A token request
that names none gets them all, and one that names a scope not listed is
refused. A pipeline's
[access settings](pipelines.md#who-may-run-a-pipeline) read them as they
read a trusted issuer's scopes. Over the MCP tools the field is
`token_scopes`.

#### Existing client IDs and secrets

A client that moves here from another platform may keep the client ID and
secret it already sends. Under **API key** in its editor, **Add a client ID
and secret it already uses** takes a **Name**, the **Client ID**, the
**Client secret** (16 to 500 characters) and an optional expiry date. Only
a hash is stored, made with a key that is not in the database: the secret
is not shown again, not even once, and the list shows the client ID with the badge **Existing ID and secret**.

The pair signs in at sites that accept
[Existing client ID and secret](reverse-proxy.md#asking-clients-to-sign-in),
and otherwise works as a key does: the client needs **API key** ticked and
access to the site, and the pair can be turned off, deleted and followed
under **What happened with the keys**. It is not a secret for the tenant's
token endpoint. The same pair can be on one client of a tenant only. Only
an Administrator or a Developer adds one, and it cannot be replaced: to move
the client to a key made here, make the key, and delete the pair when the
client no longer sends it. Over the MCP tools it is `add_client_secret`.

#### Token subjects

A client that already has an identity provider signs in with the access
token the provider gives it, at a site that trusts that provider (a
[trusted issuer](reverse-proxy.md#trusted-issuers)). The token names its
client in a claim, its subject; mapping that subject to a client makes
the token sign in as the client, with the client's groups. **Token from a
trusted issuer** in the editor (in the dialog, **Token subjects**, below
the keys) lists the client's mappings,
each an issuer and a subject; **Add subject** takes the issuer and the
subject's value, and the bin icon removes one after asking. One subject of one issuer maps to one
client. A change applies as an API key's does.

Over the MCP tools:
`list_client_jwt_subjects`, `create_client_jwt_subject` and
`delete_client_jwt_subject`.

### Regenerating a lost password

**Regenerate**, beside **Password** in the editor, asks first, then mints a new password,
shown once as a new client's is, and retires the old one. It is the only
remedy for a lost password, since the stored hash cannot be read back.

### Editing, deactivating and deleting a client

**Edit** can rename the client and add or remove methods.
Removing **Password** retires the stored hash, so a forgotten or leaked
password cannot come back by re-ticking the box: adding **Password** to
a client that has none mints a fresh password and reveals it once after
saving. Removing **Client certificate**
releases every certificate bound to the client. Removing **IP address**
hides the address list but keeps it, so the same addresses are live
again if the method is re-ticked later. **Deactivate** (or the editor's **Active** switch) refuses the
client's connections on the next request. Any change to a client or
to one of its credentials (a key removed or switched off, an address
deleted) also closes what the client has open that signed in before the
change: its connections to the forward proxy, tunnels included, and its
WebSocket sessions. A client that may still sign in connects again.
Adding a credential closes nothing. A client that served a
request in the last 24 hours — the same window as **Requests (24h)** —
cannot be deleted: "Cannot delete client that served traffic in the
last 24 hours. Please disable it instead." Deactivate it, and it can be
deleted once a day has passed without traffic. Deleting a client deletes
its addresses; its access certificates survive as **Unassigned**. The
client's recorded exchanges are kept either way.

### Allowing a client by IP address

With **IP address** on, the editor lists under it the
source addresses that resolve to this client, each with an optional
description, its own **Active** toggle and its own usage. Single IPv4
or IPv6 addresses only, no ranges; at most 10 per client; and each address
may belong to one client in the whole installation ("This IP
address is already in use or is invalid. Each IP can only be assigned
once."). Adding one therefore claims it: every connection from it that
presents no credential is served as this client. So only a super admin
adds an address, unless the installation has a single tenant and no
`multi_tenant` licence; there the tenant's `tenant_admin`
members add addresses themselves. Otherwise a tenant's own
admins see the list, switch an address off and on and delete it, and
read "Only a super admin can add an IP address on an installation with
more than one tenant." where the input would be.

A reverse site that ticks **Client address** among its sign-in methods
signs a request in as the client that reserved its address, when the
request carries no `Authorization` header or key header at all; see
[asking clients to sign in](reverse-proxy.md#asking-clients-to-sign-in).

The MCP tools `list_clients`, `create_client`,
`update_client`, `regenerate_client` and `delete_client` do
the same; a minted password comes back once in the tool's response and
is never listed. `list_clients` gives a log viewer each client's name and
whether it is active, and nothing else.

### Limiting where a client may call from

**Only from**, first in the **Access** section of
[the client editor](#the-client-editor), lists the networks the
client may call from: IP addresses or CIDR blocks such as `203.0.113.0/24`
or `2001:db8::/32`, separated by commas or spaces, at most 32. Empty,
the default, means anywhere.

Set, the list is a second check after the client signed in, whatever the
method: a password or a reserved address on the forward proxy port, an
API key, a token or an access certificate at a reverse site, and an API
key at the tenant's token endpoint. A request from any other address is
refused:

| Where | The refusal |
|-------|-------------|
| A reverse site | `403 Forbidden` |
| The token endpoint | `403` with `access_denied` |
| The forward proxy port | The same `407` or refused handshake as any failed sign-in there |

The list shows such a client with an **Only from: 2** badge; hovering it
names the networks.

It is not a method: a method proves who the client is, **Only from**
restricts where a client that proved it may come from. Unlike a reserved
IP address, a network listed here never signs anyone in and claims
nothing, so any number of clients may name the same network and a tenant's
own admins set it. Each entry is stored in its canonical form
(`203.0.113.7/24` becomes `203.0.113.0/24`), and one that is not an
address or a block refuses the save.

Which address is checked depends on the door:

- At a reverse site it is the one the connection comes from, so behind a
  load balancer it is the balancer's.
- The forward proxy port reads the client's address from a PROXY
  protocol header when the installation turns that on.
- The token endpoint reads it from `X-Forwarded-For` sent by the proxies
  the installation trusts.

Over the MCP tools the field is `allowed_networks` on
`create_client` and `update_client`.

## Authentication methods

A client has one or more methods and a rule for how they combine.
The editor's **Sign-in** section has a switch per method and **Any
method** / **All methods**. The methods cover both doors: the
forward proxy port and [reverse sites](#signing-in-at-reverse-sites).
Each door checks the methods it can and passes over the others:

| Method                          | Evidence                                                                                   | Where |
|---------------------------------|--------------------------------------------------------------------------------------------|-------|
| **Password**                    | `Proxy-Authorization: Basic` with the username and minted password                         | Forward proxy port |
| **API key**                     | One of the client's [API keys](#api-keys) or [existing client IDs and secrets](#existing-client-ids-and-secrets), or a token the tenant's token endpoint minted from one | Reverse sites, token endpoint |
| **Token from a trusted issuer** | A trusted issuer's token for one of the client's [token subjects](#token-subjects)     | Reverse sites |
| **Client certificate**          | The TLS connection presents a registered access certificate                                | Forward proxy port, reverse sites |
| **IP address**                  | The connection's source address is one of the client's reserved addresses                    | Forward proxy port, reverse sites that accept **Client address** |

The rule decides how many of them a door asks for:

- **Any ticked method (OR)**, the default, signs the client in as soon as
  one method the door checks matches.
- **All ticked methods (AND)** asks for every ticked method that door
  checks, all naming the same client.

A client with **Password**, **API key** and **IP address** under **All**
therefore needs its password and address at the forward proxy port, and
a key and its address at a reverse site. Three things follow from
**All**:

- An API key and an issuer's token travel in the same header, so either
  one counts.
- With a certificate in the set, such a client can only connect over TLS,
  because a plain connection cannot present one.
- At a reverse site a method the site does not accept cannot be proved,
  so a client that needs it is refused there with `401`, not counted
  against the address.

### What the forward proxy port records

Each connection on the forward proxy port ends up with one value, the
**Auth Method** shown on the connection and on every exchange, or is
refused.

#### On a plain connection

A request that carries a `Proxy-Authorization` header is identified by
it: the credential names the client, and the source address only
counts when it is in that client's own list. A request with no header is
identified by its source address: only active clients with the IP method
are looked up.

| The request carries | Source address | Under **Any** | Under **All** |
|---------------------|----------------|---------------|---------------|
| A header that verifies | In that client's list | `ip` | `both` |
| A header that verifies | Any other address | `basic` | Refused, over password and IP |
| A header that does not verify | Any, even one in some client's list | Refused | Refused |
| No header | In a client's list | `ip` | Refused |
| No header | Any other address | Refused | Refused |

A client whose only method is **Password** or **IP address** has nothing
to combine, so it reads as under **Any**. A client that needs a
certificate under **All** is refused on every row: a plain connection
cannot present one.

The exception is HTTP/2 with prior knowledge, where a listed address
authenticates the connection before any request is read.

#### On a TLS connection

The certificate is matched at the handshake and recorded as `cert`, or
`cert+basic`, `cert+ip` and `cert+basic+ip` when **All** also demands
the other methods — the address is checked at the handshake, the
password on the first request.

#### When nothing is proved

A connection that proves nothing gets `407 Proxy Authentication
Required` and is closed. After 10 failed attempts from one address, a
refused certificate included, the proxy answers `429 Too Many Requests`
for a minute before looking at credentials at all.

```mermaid
flowchart TD
    A[Connection on the proxy port] --> T{TLS with a registered certificate?}
    T -- yes --> C[Authenticated: cert, plus basic/ip under All]
    T -- no --> H{Proxy-Authorization present?}
    H -- no --> B{Source IP in a client's list?}
    B -- yes, match Any --> I[Authenticated: ip]
    B -- yes, match All --> X[407 and close]
    B -- no --> X
    H -- yes --> F{Credential valid?}
    F -- no --> X
    F -- yes --> D{Source IP in that client's list?}
    D -- yes, match Any --> I
    D -- yes, match All --> E[Authenticated: both]
    D -- no, match Any --> G[Authenticated: basic]
    D -- no, match All with IP --> X
```

Verified credentials are cached for five minutes per node, and the
client's active flag, its password and whether it may sign in with one are
re-checked on every cached hit. TLS on the proxy
port, and the certificate method, are covered under
[TLS to the proxy](connecting-clients.md#tls-to-the-proxy).

## Access certificates

An access certificate is the public certificate a client presents when
it connects to the proxy port over TLS. The proxy identifies it by its
SHA-256 fingerprint, which must be unique across the whole
installation, and never validates the chain — the issuer is irrelevant,
so a self-signed certificate works. The **Access Certificates** section
sits above the list on the
[**Clients**](app:/tenants/{tenant}?tenants_tab=clients) section, because
certificates are registered first and assigned to a client
afterwards; an **Unassigned** certificate authenticates as nobody.

The same certificate also signs its client in at a
[reverse site](reverse-proxy.md#asking-clients-to-sign-in) that accepts
client certificates, where the client may sign in at reverse sites
([above](#signing-in-at-reverse-sites)); the client's forward methods do
not matter there.

### Registering or generating a certificate

There are two ways to get one, and both dialogs take a **Name**, a
**Description (optional)** and an optional **Client** (**Leave
unassigned for now** is the first choice):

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

The table lists **Name / Status**, **Client** (or **Unassigned**),
**Subject**, **Validity** with a badge (**Valid**, **Expires in N
days** under 30 days, **Expired**) and the first 16 characters of the
fingerprint with a copy button for the whole value, oldest first, ten
per page. **Deactivate** keeps the row but stops the certificate from
authenticating; **Delete** removes it.

A certificate belongs to one tenant, also after it is deleted. Whoever
holds its key goes on presenting it, so a certificate this tenant
deleted can be registered again here and nowhere else, and one that
another tenant registered, or deleted, is refused with "this certificate
cannot be registered in this tenant". The message is the same in both
cases and does not say which tenant. A certificate deleted before this
rule existed is not covered by it.

### Assigning a certificate to a client

A new certificate can be bound while it is created, through the **Proxy
User** select of the Register and Generate dialogs. A certificate that
already exists has no such select: open **Edit** on the
[**Clients**](app:/tenants/{tenant}?tenants_tab=clients) list and tick
it in the **Client certificate** picker, which lists the unassigned
certificates plus the ones already bound to that client. Unticking one
releases it back to **Unassigned**; it is not deleted.

### Revoking and rotating a certificate

Certificate material is immutable: to rotate, register or generate a
new certificate and delete the old one. A change takes effect at once
on the node that made it and within 30 seconds on the others; open
connections are never cut, so revoking a certificate refuses new
connections only. A presented certificate that is unknown, unassigned,
deactivated, expired, not yet valid, bound to an inactive client or to a
client without the certificate method is refused, never downgraded to
anonymous, and the refusal is listed on the monitor's
[SSL errors tab](monitor-tabs.md#ssl-errors). The server log names the
reason beside the fingerprint and the client address — `unknown`,
`unassigned`, `inactive`, `expired`, `not_yet_valid`, `user_inactive`,
`method_not_enabled`, or `ip_mismatch` when the client's **All** policy
also requires an address the connection did not come from.

Registering, generating and changing certificates needs the
`secure_ingress` feature, which the free tier includes; without it the
section is read-only and says so. The MCP tools are
`list_proxy_client_certs`, `create_proxy_client_cert`,
`generate_proxy_client_cert` (the private key comes back once as
`private_key_pem`), `activate_proxy_client_cert`,
`deactivate_proxy_client_cert` and `delete_proxy_client_cert`; unlike
the dialogs, the two creating tools require a `client_id`. The
[JSON:API](api.md) routes are under
`/api/json/tenants/:tenant_id/proxy-client-certificates`; a `POST` to
`…/generate` returns the private key once, as `private_key_pem` in the
response `meta`.

The client-side configuration — which flags to give `curl` — is on
[connecting clients](connecting-clients.md#tls-to-the-proxy).

## Pinning a version to one client [pro]

A tenant activates one compiled mock version and one spy version, and
every request uses them. A client can override either for its own
traffic, which lets one client try a new version while everyone else
stays on the current one — a canary, or a rollback for a single
integration.

Pipelines are not pinned per client: the client's **Environment**
decides which pipelines its requests run (see
[environments](variables-and-auth-profiles.md#environments)).

The **Overrides** section of a [client's](app:/tenants/{tenant}?tenants_tab=clients)
editor has a **Mock** and a **Spy** select, shown only for the types
that have compiled versions, and **Save** applies them. Each offers:

| Choice | Effect for this client |
|---|---|
| **Tenant default** | Whatever the tenant has active — the active version number is shown beside the label |
| **Interpreted** | Skip compiled matching entirely and evaluate conditions one by one |
| **v1**, **v2**, … | Pin that specific version, whether or not the tenant has it active |

The list of versions is capped by the tenant's **Compiled Versions to
Keep** setting; a pinned version older than that stays selectable on its
own row. A pin holds until you change it: a later tenant-wide activation
does not move a pinned client, so clear pins once a rollout is done.
**Tenant default** clears one.

Pinning is gated by the `compiled_clients` licensing feature, and
the selectors are not shown without it. A pin set earlier keeps applying
after a licence lapse, and clearing one is never gated: a notice appears
above the table while any client still holds a pin, and each pinned client's
**Overrides** (or row) keeps a reduced select per pin, showing the
pinned version and offering only the tenant default, which clears it. A client without a pin shows
nothing, and a new pin cannot be set. The JSON:API `PATCH` of the
client clears a pin too (set the version to null), and so does the MCP
tool `update_client` with `clear_version_pins`.
