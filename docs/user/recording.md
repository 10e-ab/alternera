---
title: Recording and the monitor
section: Basics
order: 2
summary: What an exchange contains, how long it is kept, and how to read the monitor.
---

Every request that passes through the proxy is recorded as an
**exchange**: the request head and body, the response head and body,
timing, and the connection it travelled on. The monitor shows them as
they arrive.

## The monitor

The monitor has one tab per kind of traffic:

- **HTTP** — exchanges, newest first. Click a row to expand headers and
  bodies.
- **WebSocket** — sessions and the messages inside them.
- **Connections** — inbound and outbound connections with TLS details.
- **SSL errors** — handshakes that failed and why.

Rows stream in live. Under heavy load they arrive in batches a few
hundred milliseconds apart rather than one at a time, so the page stays
responsive.

## Filtering exchanges

The **Filters** panel above the HTTP list narrows what is shown. Filters
combine: an exchange must satisfy every field you fill in.

| Field          | Matches                                                  |
|----------------|----------------------------------------------------------|
| Methods        | Any of the ticked HTTP methods                           |
| URL            | A substring of the full URL; several alternatives can be separated with a bar |
| Body           | Text in the request or response body                     |
| Headers        | Text in a header name or value                           |
| Query Params   | Text in the query string                                 |
| Status         | Exact codes, or a class such as `5xx`                    |
| Time Range     | Exchanges recorded within the last hour, day, or a range |

The badge on the collapsed panel shows how many filters are active.
**Clear** removes them all. Filters apply to the live stream too, so a
filtered view keeps filling with matching exchanges only.

## Bodies

Bodies are stored up to the tenant's body limit and shown with syntax
highlighting for JSON and XML. A body above the limit is truncated in the
record; the response the client received is never altered.

A JSON body looks like this once expanded:

```json
{
  "url": "http://httpbin.org/get",
  "headers": {
    "Host": "httpbin.org",
    "User-Agent": "curl/8.7.1"
  },
  "origin": "203.0.113.7"
}
```

## Retention

Recorded data is deleted after the tenant's retention period. Retention
is set per tenant under the tenant's **Storage** tab, separately for
exchanges, WebSocket messages and connection records. A cleanup job runs
on a schedule and removes whatever has expired.

## Masking

Header values and body fields that match the tenant's masking patterns
are hidden in the UI. Masking changes only what is displayed: the
exchange is stored in full, and anyone with access to the data can still
read the original values. Use it to keep tokens and personal data out of
screenshots and off shared screens.

## Redaction

Redaction removes data before the exchange is stored. A redacted value is
gone from the record and cannot be recovered; the upstream still receives
the original request. Configure it under the tenant's **Settings** tab,
separately from masking.

Continue with [writing rules](writing-rules.md).
