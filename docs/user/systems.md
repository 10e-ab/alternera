---
title: Systems
section: Tenant administration
order: 37
summary: Name the systems your integrations talk to, by their hosts, and see the configuration and traffic that belong to each.
verified: "0.9.0"
---

A **system** is something outside the proxy that your integrations call or
are called by: a payment provider, an ERP, a partner's API, a database, an
internal service. You describe each one once, with a name, a key and the
hosts it answers on, and the proxy then shows you, for each system, which of
your configuration points at it and how much traffic went to it.

A system is defined by its **endpoints**, never by a list of objects you
keep up to date by hand. Sites, pipelines, API definitions, auth profiles and
certificates name hosts already; the proxy finds the ones that match a
system's endpoints each time you open the system. Add an endpoint and the
configuration and traffic for that host join the system; remove it and they
leave.

The [**Systems**](app:/systems) page in the top navigation lists them.

## Endpoints

An endpoint is a host in one of two forms, with an optional port:

- an exact host, `api.example.com` or `api.example.com:8443`, which matches
  that host only;
- `*.` and a domain, `*.example.com`, which matches every host under the
  domain (`a.example.com`, `b.a.example.com`) but not `example.com` itself.

Globs elsewhere in the name and regular expressions are refused, and so is
an endpoint that would match every host: a system names its own hosts. An
endpoint without a port matches the host on any port.

An endpoint can be limited to one **environment** (see
[Environments](app:/tenants/{tenant}?tenants_tab=environments)), so that the
test and production instances of a system can have different hosts, or the
same host can belong to a different system in each environment. Without an
environment it holds in every environment.

### Which system a host belongs to

A host belongs to one system. When several endpoints match it, the most
specific one wins:

1. an exact host before a `*.` domain;
2. a longer domain before a shorter one, so `*.eu.example.com` wins over
   `*.example.com`;
3. an endpoint with a port before one without.

This lets one system own `*.example.com` while another owns
`payments.example.com`. Two endpoints that are equally specific and could
match the same host in the same environment would leave the answer to
chance, so saving the second one is refused, naming the system that has the
first. An endpoint for every environment overlaps each environment's
endpoints.

## The Systems page

The window above the page, **24 hours**, **7 days** or **30 days**, sets the
period the traffic figures cover.

**Systems** lists each system with its kind, lifecycle, criticality and
endpoints, and the hosts, connections and bytes the proxy saw for it in the
window. Traffic counts the proxy's outbound connections, passthrough
connections and WebSocket sessions, per host and port, and gives each host
to the system whose endpoint matches it as described above. Open a system
to see its page.

**Unassigned hosts** lists the hosts that carried traffic in the window and
that no system claims, largest first. Tick one or several and:

- **Create system** opens the new-system form with those hosts as its
  endpoints;
- **Add to system** adds them as exact endpoints of a system you choose; if
  one of them cannot be added, none is;
- **Dismiss** takes them off the list, for hosts that are not systems of
  their own (a CDN, a time server). **Dismissed hosts** below the list shows
  them, and **Restore** puts them back.

The traffic is read when the page opens. If it cannot be read, the page
says so and shows no figures rather than zeros.

## A system's page

A system's page shows its details, its endpoints and two derived parts.

**Configuration** lists, by kind, the objects whose hosts match the
system's endpoints: sites (by their upstream), pipelines (by their host
pattern), API definitions (by their hosts), auth profiles, upstream client
certificates and CA certificates pinned to a host. Each name opens the
screen where the object is edited. **Full match** means the object's hosts
lie entirely within this system; **Partial match** means they overlap it
but also reach further, for example a pipeline for `*.example.com` on a
system that owns only `api.example.com`. An object that names a host
another system owns is listed under that system, not this one.

**Traffic** lists the system's hosts with their ports, protocols,
connections and bytes sent and received in the window, and the total.

## Who can do what

Every member who can read the tenant's pipelines can read its systems.
Creating, changing and deleting systems and endpoints, and dismissing and
restoring hosts, needs the `tenant_admin` role. The same rules hold over
[MCP](mcp.md), whose system tools do what this page does. Systems, their
endpoints and the dismissed hosts are part of a tenant's
[export and import](import-export.md).
