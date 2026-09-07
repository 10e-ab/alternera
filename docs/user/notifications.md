---
title: Notifications
section: Tenant administration
order: 34
summary: What raises a tenant notification, where it shows, and what acknowledging one does.
verified: "0.1.0"
---

A notification is the proxy telling the tenant's members that something
needs a decision: a certificate about to expire, a CA that is no longer
active, an API key running out. Each one is a row with a severity and a
category, shown as a banner until someone acknowledges it and listed on
the tenant's **Notifications** tab afterwards.

## Tenant notifications

Every notification carries a **severity** — `info`, `warning` or
`error` — and a **category**:

| Category             | Raised by                                                    |
|----------------------|--------------------------------------------------------------|
| `certificate_expiry` | The certificate expiry check: **Certificate Expiring** at 30 days (warning), 7 days (error), **Certificate Expired** afterwards |
| `security`           | The **No active CA — HTTPS is 100% passthrough** warning, and **API key expiring** / **API key expired** for a key of this tenant |
| `system`             | Installation-level findings; they have no tenant and are visible to super admins only |

The certificate check covers the active tenant CA, every upstream CA,
active upstream client certificates, active access certificates and
server certificates; each notification names the certificate type and
links to the tab that holds it with **View Certificates**. The check
runs every four hours with a once-a-day uniqueness window. The no-CA
warning is raised when a tenant's last active CA is deactivated or
deleted and removed the moment a CA becomes active again. Test
staleness does not raise notifications; its findings live on the
[staleness page](staleness.md#findings).

A notification is identified by a reference — one row per certificate,
one `no_active_ca` row per tenant — and re-raising it updates the row
instead of adding another. When the condition clears (the certificate
is renewed, the key rotated) the row is **resolved**: it leaves the
banner but stays in the list, marked **Recovered**, as history. If the
condition returns, the same row is revived and any earlier
acknowledgement is cleared. Acknowledged and recovered rows are deleted
by the hourly cleanup after 30 days; a live, unacknowledged row is never
swept.

The **banner** sits under the header on every page. It shows the
tenant's *pending* notifications — unacknowledged and not recovered —
worst first, each with its title, message and link, and a dismiss
button. Every member of the current tenant sees it; a super admin also
sees the installation-level rows. It updates live: an acknowledgement
in one browser removes the banner in the others.

The **Notifications** tab on the tenant page lists all notifications
for the tenant, "including dismissed ones", newest first, ten per page,
with acknowledged and recovered rows shaded. Each row shows the
severity icon and badge (**Error**, **Warning**, **Info**), the category
badge (**Certificate Expiry**, **Security**, **System**), a
**Recovered** or **Acknowledged** badge, the message, when it was
created, recovered and acknowledged, and by whom. The row's actions are
**Acknowledge** and **Delete**. The `list_notifications` MCP tool returns
the pending ones by default and everything with `include_acknowledged`.

## Acknowledging

Acknowledging records that a person has seen the notification and takes
it off the banner. It sets `acknowledged`, the time and the
acknowledging user; the row itself is kept. An acknowledged notification
is not re-raised by the next check — the check's upsert only touches
unacknowledged rows — so acknowledging a 30-day expiry warning also
silences the 7-day escalation of the same certificate. Only a return
after recovery revives it.

Any member of the tenant can acknowledge from the banner — only
notifications of the current tenant — and a tenant administrator also
from the tab, which is part of the tenant page. Deleting a row on the
tab removes it outright.

Through MCP, `acknowledge_notification` takes the `notification_id`.
When the caller is an API key rather than a signed-in user the row is
marked acknowledged with no user — the tab then shows the time without
a name — and the open browser sessions drop the banner just the same.

## Screenshots

![Tenant notifications](images/tenant-notifications-light.png#gh-light-mode-only)
![Tenant notifications](images/tenant-notifications-dark.png#gh-dark-mode-only)
