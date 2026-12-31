---
title: Notifications
section: Tenant administration
order: 34
summary: What raises a tenant notification, where it shows, and what acknowledging one does.
verified: "0.9.0"
---

A notification is the proxy telling the people who use the tenant that
something needs a decision: a certificate about to expire, a CA that is no longer
active, an API key running out. Each one is a row with a severity and a
category, shown as a banner until someone acknowledges it and listed on
the tenant's **Notifications** tab afterwards. Toasts — the short
messages after a save or a failure — are a different thing: they live in
the browser for a few seconds and are never stored.

## Tenant notifications

Every notification carries a **severity** — `info`, `warning` or
`error` — and a **category**:

| Category             | Raised by                                                    |
|----------------------|--------------------------------------------------------------|
| `certificate_expiry` | The certificate expiry check: **Certificate Expiring** at 30 days (warning), 7 days (error), **Certificate Expired** afterwards |
| `security`           | The **No active CA — HTTPS is 100% passthrough** warning, **API key expiring** / **API key expired** for a key of this tenant, on the same 30 and 7 day thresholds (not for the assistant's own short-lived conversation keys, which renew themselves), **A masked body pattern cannot be kept out of search**, raised by the first search after a masked body pattern is found that search cannot apply the way the screen does (see [Masking](tenant-settings.md#masking)) and resolved when the list is saved, and, for a tenant that turns off roots Mozilla removed for itself, **A root Mozilla removed is still trusted** (error) or **A root Mozilla removed was turned off** (warning) |
| `system`             | For the tenant: a kind of stored data near or at its [storage limit](storage-and-retention.md#storage-limits), **Trigger failing** after a trigger's runs fail several times in a row, **Pipeline body over its limit** for a pipeline whose **Over the limit** is Warn, **Environment not compiled**, the git notices of an environment's releases (**Release not written to git**, **Release not written back to git**, **Release on git held**, **Release on git replaced edits**, **Release on git made elsewhere**), and **Traffic went unrecorded while the database was away** when the tenant's database outage policy shed recordings. Installation-level findings from the health check and the port monitor share the category; those have no tenant and are visible to super admins only |
| `license`            | The installation's licence key expiring, expired or rejected; it has no tenant either, but every super admin sees it, since the licence card is theirs to fix |

The certificate check covers the active tenant CA, every upstream CA,
active upstream client certificates, active access certificates and
server certificates; each
notification names the certificate type and links to the tab that holds
it with **View Certificates**. Both the certificate and the API-key
checks run every four hours; the certificate one keeps a twenty-hour
uniqueness window so the extra runs only fill in for a failed one. An
API-key notification links to the tenant's
[**Member API keys**](app:/tenants/{tenant}?tenants_tab=api) section and
says that an expired key's requests are being rejected. The no-CA
warning is raised when a tenant has no active CA — on a deactivation or
deletion, and re-checked on every certificate run — links to the
tenant's [**Domain**](app:/tenants/{tenant}?tenants_tab=certificates)
certificates page, and is recovered the moment a CA becomes active again. Test
staleness does not raise notifications; its findings live on the
[staleness page](staleness.md#findings).

A notification is identified by a reference — one row per certificate
or key, one `no_active_ca` row per tenant — and re-raising it updates
the row instead of adding another, so a warning that escalates to an
error changes severity and text in place. When the condition clears (the
certificate is renewed or deleted, the key rotated) the row is
**resolved**: it leaves the banner but stays in the list, marked
**Recovered**, as history. If the condition returns, the same row is
revived and any earlier acknowledgement is cleared. Acknowledged and
recovered rows are deleted by the hourly cleanup after 30 days; a live,
unacknowledged row is never swept.

The **banner** sits under the header on every page. It shows the
tenant's *pending* notifications — unacknowledged and not recovered —
worst first, three at a time with a line counting the rest, each with
its title, message and link, and an × (**Acknowledge notification**),
which acknowledges the row for everyone. Everyone who uses the tenant sees
its banner. With the `super_admin_bypass` gate a super admin also sees
the [installation-level rows](app:/admin?admin_tab=notifications);
without it only the `license` ones. It updates live: an acknowledgement in
one browser removes the banner in the others.

The [**Notifications**](app:/tenants/{tenant}?tenants_tab=notifications)
section of the tenant page, open to the same people as the page, lists
every notification of the tenant, acknowledged ones included — pending rows first, then the worst
severity, then the newest — ten per page and without filters, with
acknowledged and recovered rows shaded; the count beside the heading is
the pending ones. Each row shows the severity icon and badge (**Error**,
**Warning**, **Info**), the category badge (**Certificate Expiry**,
**Security**, **System**, **License**), a **Recovered** or
**Acknowledged** badge, the message, when it was created, recovered and
acknowledged, and by whom. The row's actions are **Acknowledge** and
**Delete**, which asks "Delete this notification?". The
`list_notifications` MCP tool returns the pending ones by default, up to
50 at a time, and everything with `include_acknowledged`; the JSON:API
lists and reads them under `/tenants/:tenant_id/notifications`.

## Acknowledging and deleting

Acknowledging records that a person has seen the notification and takes
it off the banner for everyone. It sets `acknowledged`, the time and the
acknowledging user; the row itself is kept. An acknowledged notification
is not touched by the next check — the check's upsert only touches
unacknowledged rows — so acknowledging a 30-day expiry warning also
silences the 7-day escalation of the same certificate. Only a return
after recovery revives it.

Any member of the tenant can acknowledge from the banner — only
notifications of the tenant they are switched to — and a tenant
administrator also from the
[page](app:/tenants/{tenant}?tenants_tab=notifications). Deleting a row
there removes it outright.

Through MCP, `acknowledge_notification` takes the `notification_id` and
needs a tenant-admin key; the JSON:API's `PATCH` on the notification
does the same. When the client is an API key rather than a signed-in
user the row is marked acknowledged with no user — the tab then shows
the time without a name — and the open browser sessions drop the banner
just the same.
