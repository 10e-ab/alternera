A circuit_breaker step stands in before, with an id, paired with a close
step in after whose configuration names it ({of: <the breaker step's
id>}). "failures" is how many failures in a row open the circuit,
"open_ms" how long it stays open, "trial_calls" how many requests are
let through half-open to test the upstream; "on" names what counts as a
failure (5xx statuses and errors by default). "name" shares one breaker
between pipelines: steps with the same name in one tenant and
environment count together. A refusal while open fails "circuit_open" with status 503;
"on_refusal": "skip_to_after" answers it and runs the after steps below
the Close instead. A dry run, a preview and a pipeline test count nothing.
