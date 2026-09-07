---
title: Your account
section: Basics
order: 6
summary: Personal preferences, your password, your API keys and the tenant CA download, all on the Settings page.
verified: "0.1.0"
---

The **Settings** page holds what belongs to you rather than to a tenant:
display preferences, your password, the API keys you own and the CA to
install on your machines. It has four tabs — **Personal Settings**,
**Security**, **API & Integration** and **SSL Certificates** — and the
active tab is part of the URL (`settings_tab`), so a link can open a
particular one. Tenant-wide settings live on the tenant's own page; see
[tenant settings](tenant-settings.md).

## Personal settings

The **Personal Preferences** card has three settings saved together with
**Save Preferences**:

| Setting | Effect |
|---|---|
| **Display Timezone** | Every timestamp in the application — monitor rows, search results, connection details, executions — is shown in this timezone; column headers name its abbreviation. |
| **Auto-pause live updates when expanding rows** | Off by default. On the monitor, expanding a row pauses the live stream and collapsing the last expanded row resumes it, so the row you are reading does not scroll away. |
| **Pause live updates when window loses focus** | On by default. The monitor pauses while the browser tab is hidden and resumes when it returns. The browser only reports hidden tabs, so on a second monitor where the window stays visible nothing pauses. |

Both pause preferences are described from the monitor's side under
[live updates and pausing](recording.md#live-updates-and-pausing).

**Theme Preference** below the form is the same light / dark / system
toggle as in the navigation bar; the system option follows the operating
system's setting. The choice is stored in the browser, not in your
account.

## Security

**Change Password** takes your **Current Password**, a **New Password**
of at least 8 characters and its confirmation. The change applies to the
web application login only: proxy users have their own passwords,
managed under the tenant's Proxy Users tab, and API keys are separate
credentials.

The **SSL Certificate** card on this tab offers a **Download
Certificate** link for the proxy's root certificate. The
[SSL Certificates](#ssl-certificates) tab is the fuller surface for the
same download and is the one to use.

## API keys and integrations

**My API Keys** lists the keys you own across your tenants: **Name**,
**Client ID** (the key's id, shown for support and audit purposes),
**Tenant**, **Role**, **Expires** and **Status**. Each row can be edited,
regenerated, revoked or deleted.

**Generate API Key** asks for:

- **Key Name (Optional)** — a label such as *CI pipeline*.
- **Tenant** — which of your tenants the key acts in. A super admin can
  leave it at **— No tenant (Super Admin key) —** for an installation-wide
  key.
- **Role** — what the key may do in that tenant: **Log Viewer**, **Test
  Admin** or **Administrator**. The roles offered never exceed your own
  membership in the tenant.
- **Expires In** — 7, 30 (default), 90 or 180 days, or 1 year.

The key itself is displayed once, on the confirmation dialog, with a copy
button; only a hash is stored, so a lost key has to be regenerated: **Regenerate**
disables the old key and creates a new one with a fresh secret, expiry
and Client ID. **Revoke** disables a key without deleting its record.

An API key authenticates both programmatic surfaces: the JSON:API and
GraphQL endpoints described in [the API](api.md#api-keys), and the MCP
server that lets an AI assistant operate the proxy, described in
[using MCP](mcp.md). The same key works for either, with the role and
tenant it was created with.

## SSL certificates

The **SSL Certificates** tab is about trusting the current tenant's
certificate authority on your own devices. The proxy signs the
certificate of every intercepted HTTPS host with that CA, so a client
that does not trust it cannot complete a single intercepted handshake.

The tab shows the tenant's active CA with its **Valid Until** date and
fingerprint, and a **Download CA** button that serves it as a PEM file
named after the certificate. If the tenant has no active CA, the tab
says so and points to the tenant's **Certificates** tab, where an
administrator creates and activates one — see
[tenant CA](certificates.md#tenant-ca).

Below the download are two sets of guides:

- **Installing the CA**, one tab per platform: macOS, Ubuntu/Debian,
  RHEL/Fedora, Windows, Java, Chrome on Linux, Firefox, Android and iOS.
  Each is a numbered walk-through with the exact commands or dialogs,
  using the file name you just downloaded.
- **Configuring a tool** to use the proxy on port 8888: Postman,
  ReadyAPI, SoapUI, Insomnia, curl, a terminal (environment variables),
  Java, Node.js, npm, Maven, Gradle, IntelliJ and Chrome.

The condensed versions of both are in
[connecting clients](connecting-clients.md). The CA is per tenant:
after switching tenants, come back here for the other tenant's CA.

## Screenshots

![Your account](images/your-account-light.png#gh-light-mode-only)
![Your account](images/your-account-dark.png#gh-dark-mode-only)
