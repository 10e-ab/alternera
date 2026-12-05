A throttle step stands in before, with an id, paired with a close step in
after whose configuration names it ({of: <the throttle step's id>}). Give
it "calls" with "per_ms" (a rate), "max_concurrent" (how many at once),
or both; "max_wait_ms" is how long a request waits for a turn, 0 to
refuse at once. "name" shares one throttle between pipelines: steps with
the same name in one tenant and environment count together. A refusal fails "throttled"
with status 429 and Retry-After; "on_refusal": "skip_to_after" answers
it and runs the after steps below the Close instead. A dry run, a
preview and a pipeline test take no turn.
