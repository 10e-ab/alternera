The schema is draft 4, 6 or 7 JSON Schema, written as YAML under
"schema" (at most 256 KiB as JSON). The step's section gives it its side:
in before it checks the request body (a failure is status 400), in after
the response body (502, the upstream's fault). To answer the client with
the failure, add an on_error respond step with status ${error.status}
and body ${error.message}; without one the exchange fails closed with
502. "on_invalid": "continue" writes the outcome to the To rows
("targets": valid, errors) instead of failing, for a pipeline that logs
or tags rather than refuses.
