---
title: Quantum readiness
section: Tenant administration
order: 39
summary: See which systems and hosts still agree a classical key exchange, from the connections the proxy recorded, and export the list as your crypto inventory.
verified: "0.9.0"
---

**Quantum readiness** is the third view under
[**Systems**](app:/quantum-readiness), beside Systems and People. It is
your crypto inventory: for every host your traffic reached over TLS in the
last 7 days, whether the connections agreed a post-quantum key exchange or
a classical one that a future quantum computer could break. Traffic
recorded today can be decrypted later once such a computer exists, so the
key exchange is the part to move first. The figures come from the key
exchange the proxy records on every connection (see
[Key exchange](monitor-tabs.md#key-exchange) in the Monitor).

To act on what you find, a tenant admin can make the proxy require a
post-quantum key exchange, with exceptions by host, on the tenant's
[**Key exchange**](certificates.md#post-quantum-key-exchange) page. To
act on it in a pipeline instead (add a header, answer with a notice),
use a [Key Exchange condition](pipelines.md#key-exchange-conditions).

## The figures

- **Connections post-quantum**: the share of TLS connections whose key
  exchange was post-quantum, out of those whose key exchange was recorded,
  with a bar split into post-quantum, classical and TLS 1.2. Connections
  recorded before the proxy recorded the key exchange are counted apart.
- **Upstream hosts, classical**: the hosts the proxy calls that agreed a
  classical key exchange at least once, and how many of them still used
  TLS 1.2, which has no post-quantum key exchange at all.
- **Clients, classical only**: the clients whose hello offered no
  post-quantum group. The proxy reads a client's offer only where it reads
  the hello first, on reverse sites and on passthrough tunnels; a client is
  its client identity when the proxy knows one, else its address.

## The list

One row per system and direction: the hosts of a
[system](systems.md) the proxy calls are one **Upstream** row, the hosts of
it that clients call through the proxy one **Inbound** row. A host no
system claims has a row of its own, marked **Not named yet**; name it on
the Systems page and it joins its system here. The weakest rows come
first.

- **Key exchange**: **Post-quantum** when every recorded connection was,
  **Mixed** with the share that was, **Classical** when none was, **TLS
  1.2** when every one used TLS 1.2, and **Not recorded** when none of its
  connections recorded the key exchange.
- **Best seen**: the strongest group agreed, a post-quantum one first.
  Hover it for every group seen.
- **TLS**: the versions used.
- **Connections**: the TLS connections alive during the 7 days.
- **Last classical**: when a connection last agreed a classical key
  exchange, or **never**.

Upstream rows count the connections the proxy opened to the host, and the
passthrough tunnels to it, whose key exchange the client agreed with the
host itself. Inbound rows count the connections clients opened to the
proxy, by the host they asked for.

The filters narrow the list by a text in a system's name or a host, by
**Direction**, by **Key exchange** (**Classical** takes TLS 1.2 in too, as
in the Monitor) and by whether the host belongs to a **System** yet. A
system's own page shows its key exchange beside its other facts; clicking
it opens this list with the system's name in the search.

## Export

**Export inventory** saves the rows the filters keep, one line per host, as
CSV or JSON: the system, host, ports, direction, key exchange, the
connections of each kind, the groups and TLS versions seen, and when a
classical key exchange was last agreed.

## Who can do what

Everyone who can open Systems can read this view and export it.
