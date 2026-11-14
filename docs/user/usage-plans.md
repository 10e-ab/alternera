---
title: Usage plans
section: Tenant administration
order: 36
summary: Give each caller a rate and a daily or monthly quota, and answer 429 to one over it.
verified: "0.1.0"
licensed: client_auth
---

A **usage plan** says how often one caller may call a site: a **rate**, a
number of requests per period of up to an hour with a **burst** that may
arrive at once (the rate's number by default), a **quota**, a number of
requests per calendar day or month in UTC, or both. Plans are listed on the tenant page's
[**Usage plans**](app:/tenants/{tenant}?tenants_tab=usage_plans) page, under
**Reverse proxy**.

## Giving callers a plan

A plan does nothing until it is given to callers, in four places:

- a proxy user's **Usage plan**, which follows it to every site and to the
  forward proxy port;
- a trusted issuer's **Plan for unmapped callers**, for the token callers
  it signs in that map to no proxy user;
- a site's **Plan for signed-in callers**, for those of its callers that
  signed in and have no plan of their own;
- a site's **Plan for anonymous callers**, for those that did not sign in,
  offered only where sign-in is optional.

The first that applies is the caller's plan. A site whose sign-in is Open
limits no one, and the forward proxy port reads only a proxy user's plan;
there a `CONNECT` tunnel passed through without decrypting is not counted.
Each caller is counted on its own under its
[caller key](reverse-proxy.md#asking-callers-to-sign-in), and at each site on its own: a
caller on a plan of 100 requests a day may make 100 at each site it
reaches. Anonymous callers are counted by address, so behind a load
balancer they share one count. Replays from the proxy itself are never
counted.

## What a caller over its plan gets

A caller over its rate or quota gets `429 Too Many Requests` before any
pipeline, mock or test sees the request, with `Retry-After` saying in
seconds when it may try again: the next request the rate lets through, or
the start of the next day or month. It is recorded as **Proxy refused**
with the reason `rate_limited` or `quota_exceeded`. A request the rate
refuses takes nothing of the quota, and one the quota refuses nothing of
the rate.

## Telling callers their limits

With **Send RateLimit fields** on, a site tells each caller on a plan where
it stands on every response, in place of any the upstream sent, and a
`429` always does:

```
RateLimit-Policy: "rate";q=20;w=1, "quota";q=1000;w=86400
RateLimit: "rate";r=19;t=1, "quota";r=999;t=41230
```

`q` is the burst or the quota, `w` the period or the day's or month's
length in seconds, `r` what is left, and `t` the seconds until a full
burst again or until the day or month ends.

## Across nodes

In an installation of several nodes, each caller's rate is counted on one
of them, whichever node its request reaches, so the installation as a
whole lets the caller through at the plan's rate. When that node does not
answer within 50 milliseconds, the others count the caller on their own
for five seconds, which logs a warning: meanwhile a caller that reaches
several nodes can get the rate on each. When a node joins or leaves, the
callers it counted start again with a full burst.

The quota is shared through the database: each node adds its counts every
five seconds, so across nodes a caller can pass it by what the others let
through in those seconds. Counts are kept for 90 days. A change to a plan
or to who has one applies within seconds.

## Changing and deleting a plan

A plan that is given to anyone cannot be deleted; the error says where it
is used. Creating a plan, raising a limit, removing one and giving a plan
to anyone need the licence. Without it, a stored plan keeps limiting its
callers, and it can still be lowered, renamed, taken away and deleted. Plans
are not part of an export. Over the MCP tools they are `list_usage_plans`,
`create_usage_plan`, `update_usage_plan` and `delete_usage_plan`, and the
fields `usage_plan_id` on the proxy user tools, `unmapped_usage_plan_id` on
the trusted issuer tools, and `default_usage_plan_id`,
`anonymous_usage_plan_id` and `rate_limit_fields` on the site tools.

## Seeing and resetting a caller's usage

On the tenant page, three screens show where callers stand:

- [**Proxy users**](app:/tenants/{tenant}?tenants_tab=proxy): a user on a
  plan has a **Plan usage** link in its **Usage** column. It shows the
  plan, what the user has used of the current day's or month's quota at
  each site and at the forward proxy port, what is left, when the window
  ends, and how many of its requests were refused today. The numbers are
  read when the panel opens; **Refresh** reads them again. The same panel
  is in the Workbench's proxy user editor, under **Usage plan**, where the
  **Refresh** beside the **Usage** heading reads the whole section again.
- [**Caller sign-in**](app:/tenants/{tenant}?tenants_tab=caller_sign_in):
  a trusted issuer whose unmapped callers have a plan has a **Usage** link
  listing the subjects that used most of it, with their refusals today.
- [**Sites**](app:/tenants/{tenant}?tenants_tab=reverse_sites): each site's
  **Refused callers** button lists the callers a plan refused most there
  in the last hour.

**Reset usage** (a proxy user's) and **Reset** (an issuer's subject) start
the caller again everywhere, after you confirm: a full burst on every node,
nothing used of today's or this month's quota, and no refusals today. It
changes no plan, and needs no licence. The used numbers include every
node's counts up to the last few seconds; refusals are counted on each node
since it started, so a node that restarts forgets its own.

Over the MCP tools, `get_caller_usage` shows the same usage for one
caller, named by `proxy_user_id` or by its caller key, and
`reset_caller_usage` resets it.

Each recorded exchange keeps the caller and the plan it was counted
against, refused ones included, so [Search](app:/search) shows a
caller's traffic over any time range: the **Caller** filter, and the
**caller** and **plan** levels of the tree (see [per-caller
usage](search.md#per-caller-usage)).
