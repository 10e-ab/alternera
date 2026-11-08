A response_cache step stands in before, with an id, and its close step
in after names it (configuration: {of: <the cache step's id>}); the
editor adds the Close with the step, so write both. A hit answers from
the cache and skips to after below the Close; a miss runs the
implementation and the Close keeps what reached it. Put body steps below
the Close (a stored body is the one the implementation answered). Put
the cache step before a throttle or circuit_breaker step, so a hit
neither waits nor is refused. "ttl" is seconds; "response": {"status_header":
true} marks each answer hit, miss or bypass in X-Cache-Status, which a
test can assert (the first request in a test is a miss).
