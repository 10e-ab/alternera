"""HTTP Garden driver for the AlterneraProxy HTTP Garden conformance suites.

Runs INSIDE a container joined to the garden's compose network (the REPL
addresses transducers by their bridge IP, which a macOS host cannot route
to), with the docker socket mounted so `targets.py` can enumerate them.

It does only what needs the garden's own code: send each corpus payload
through every transducer, read back what each one EMITTED (the garden's
echo answers with the raw received bytes), classify that, and record
upstream's `diff.categorize_discrepancy` for every pair. The verdict is
computed in Elixir by `AlterneraProxy.Conformance.HttpGardenReport`, where
it is pure and unit-tested.

Usage:
    python3 driver.py --corpus /work/corpus.json --out /work/results.json \
        --us alternera_proxy --refs haproxy,nginx_proxy,pound

Results are rewritten after EVERY case: a container that dies mid-run must
not take the finished cases with it (the lesson from autobahn-client, which
used to discard a whole run when its testee died).
"""

import argparse
import base64
import json
import sys
import traceback

sys.path.insert(0, "/garden/tools")

from diff import categorize_discrepancy  # noqa: E402
from http1 import HTTPRequest, parse_request_stream  # noqa: E402
from targets import TRANSDUCER_DICT  # noqa: E402
import probe_quirks as pq  # noqa: E402

# Cap on the emitted bytes carried into the report per server per case.
# Enough to see a request line, its headers and the start of a body.
RAW_CAP = 2048


def log(msg):
    print(msg, flush=True)


def probe(server, degraded):
    """Probe the acceptable-quirks set for one transducer.

    `quirks.yml` upstream has NO transducer entries at all, so without this
    every comparison is polluted by benign differences (X-Forwarded-*,
    duplicate-header joining, Host rewriting). The garden's own helpers
    RAISE on an unexpected response count -- pound answers nothing to the
    DELETE probe in `get_added_headers` -- so each one is wrapped and
    degrades to a default rather than aborting the run.
    """

    def safe(label, fn, default):
        try:
            return fn()
        except Exception as e:
            degraded.setdefault(server.name, []).append(f"{label}: {type(e).__name__}: {e}")
            log(f"    ! {server.name}: {label} probe degraded ({type(e).__name__}) -- using default")
            return default

    server.requires_specific_host_header = False
    server.allows_missing_host_header = safe(
        "allows-missing-host-header", lambda: pq.allows_missing_host_header(server), False
    )
    server.header_name_translation = safe(
        "header-name-translation", lambda: pq.get_header_name_translation(server), {}
    )
    server.added_headers = safe(
        "added-headers",
        lambda: pq.get_added_headers(server, None, server.allows_missing_host_header),
        [],
    )
    server.removed_headers = safe(
        "removed-headers",
        lambda: pq.get_removed_headers(server, server.header_name_translation),
        [],
    )
    server.trashed_headers = safe(
        "trashed-headers",
        lambda: pq.get_trashed_headers(server, server.header_name_translation),
        [],
    )
    server.joins_duplicate_headers = safe(
        "joins-duplicate-headers", lambda: pq.joins_duplicate_headers(server), False
    )
    if server.joins_duplicate_headers:
        server.duplicate_header_joiner = safe(
            "duplicate-header-joiner", lambda: pq.get_duplicate_header_joiner(server), b", "
        )

    return {
        "allows-missing-host-header": server.allows_missing_host_header,
        "header-name-translation": {
            k.decode("latin1"): v.decode("latin1") for k, v in server.header_name_translation.items()
        },
        "added-headers": sorted(h.decode("latin1") for h in server.added_headers),
        "removed-headers": sorted(h.decode("latin1") for h in server.removed_headers),
        "trashed-headers": sorted(h.decode("latin1") for h in server.trashed_headers),
        "joins-duplicate-headers": server.joins_duplicate_headers,
        "duplicate-header-joiner": server.duplicate_header_joiner.decode("latin1"),
    }


def classify(server, payload):
    """Classify one transducer's response to one payload.

    The classification comes from the RAW EMITTED BYTES, not from the
    parsed list, because `parsed_roundtrip` returns [] both when a proxy
    REFUSED (its 4xx does not parse as a request stream) and when it
    FORWARDED something unparseable -- and `categorize_discrepancy([], [])`
    calls those two equal.
    """
    try:
        raw = b"".join(server.unparsed_roundtrip(payload))
    except Exception as e:
        return {"kind": "error", "error": f"{type(e).__name__}: {e}", "raw": None,
                "parsed_count": 0, "valid": True}, []

    # Parse the bytes we ALREADY have rather than calling
    # `server.parsed_roundtrip`, which would round-trip the payload a second
    # time: that doubles the traffic and, worse, would have us classify one
    # connection's bytes while comparing another's.
    try:
        parsed, _leftovers = parse_request_stream(raw)
        parsed = list(parsed)
    except Exception:
        parsed = []

    if not raw:
        kind = "silent"
    elif raw.startswith(b"HTTP/"):
        # `unparsed_roundtrip` hands back the ECHO's 200 bodies (i.e. what
        # the proxy emitted) but appends a non-200 response verbatim -- so
        # bytes starting with a status line mean the proxy answered itself.
        kind = "refused"
        parsed = []
    else:
        kind = "forwarded" if parsed else "unparseable"

    valid = all(r.is_valid() for r in parsed if isinstance(r, HTTPRequest))

    return {
        "kind": kind,
        "error": None,
        "raw": base64.b64encode(raw[:RAW_CAP]).decode("ascii"),
        "raw_bytes": len(raw),
        "parsed_count": sum(1 for r in parsed if isinstance(r, HTTPRequest)),
        "valid": valid,
    }, parsed


def canary_ok(server, canary):
    """Exactly one parsed request back, or the previous case broke something."""
    try:
        pts = server.parsed_roundtrip(canary)
    except Exception:
        return False
    return len(pts) == 1 and isinstance(pts[0], HTTPRequest)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--corpus", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--us", default="alternera_proxy")
    ap.add_argument("--refs", required=True)
    ap.add_argument("--garden-sha", default=None)
    ap.add_argument("--skip-quirks", action="store_true")
    args = ap.parse_args()

    with open(args.corpus, encoding="utf-8") as f:
        corpus = json.load(f)

    refs = [r for r in args.refs.split(",") if r]
    names = [args.us] + refs

    missing = [n for n in names if n not in TRANSDUCER_DICT]
    if missing:
        log(f"ERROR: transducer(s) not registered: {', '.join(missing)}")
        log(f"       known: {', '.join(sorted(TRANSDUCER_DICT))}")
        return 2

    servers = {n: TRANSDUCER_DICT[n] for n in names}
    for n, s in servers.items():
        log(f"  {n} -> {s.address}:{s.port} (timeout {s.timeout}s)")

    quirks, degraded = {}, {}
    if args.skip_quirks:
        log("=== quirk probing skipped (--skip-quirks)")
    else:
        log("=== probing quirks (upstream ships none for transducers)")
        for n, s in servers.items():
            quirks[n] = probe(s, degraded)
            log(f"  {n}: {json.dumps(quirks[n], sort_keys=True)}")

    canary = [base64.b64decode(p) for p in corpus["canary"]]
    results = {
        "schema": 1,
        "garden_sha": args.garden_sha,
        "us": args.us,
        "refs": refs,
        "quirks": quirks,
        "quirks_degraded": degraded,
        "cases": [],
    }

    def flush():
        # Rewritten after every case, so a container killed mid-run still
        # leaves everything it finished.
        with open(args.out, "w", encoding="utf-8") as f:
            json.dump(results, f)

    flush()
    total = len(corpus["cases"])
    log(f"=== {total} cases")

    for index, kase in enumerate(corpus["cases"], start=1):
        payload = [base64.b64decode(p) for p in kase["payload"]]
        entries, parsed = {}, {}
        for n in names:
            entries[n], parsed[n] = classify(servers[n], payload)

        pairwise = {}
        for i, a in enumerate(names):
            for b in names[i + 1:]:
                try:
                    verdict = categorize_discrepancy(
                        parsed[a], parsed[b], servers[a], servers[b]
                    ).name
                except Exception as e:
                    verdict = f"ERROR:{type(e).__name__}"
                pairwise[f"{a}|{b}"] = verdict

        canaries = {n: canary_ok(servers[n], canary) for n in names}

        results["cases"].append({
            "id": kase["id"],
            "group": kase.get("group"),
            "title": kase.get("title"),
            "risk": kase.get("risk"),
            "servers": entries,
            "pairwise": pairwise,
            "canary": canaries,
        })
        flush()

        kinds = " ".join(f"{n}={entries[n]['kind']}" for n in names)
        broken = [n for n, ok in canaries.items() if not ok]
        suffix = f"  CANARY FAILED: {','.join(broken)}" if broken else ""
        log(f"[{index}/{total}] {kase['id']}: {kinds}{suffix}")

    log(f"=== done, {len(results['cases'])}/{total} cases written to {args.out}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:
        traceback.print_exc()
        sys.exit(2)
