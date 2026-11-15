The schema is JSON Schema 2020-12 or draft 7 (also 2019-09, 6 and 4, named
by "$schema"; none means draft 7), written as YAML under
"schema" (at most 256 KiB as JSON). The step's section gives it its side:
in before it checks the request body (a failure is status 400), in after
the response body (502, the upstream's fault). To answer the client with
the failure, add an on_error respond step with status ${error.status}
and body ${error.message}; without one the exchange fails closed with
502. "on_invalid": "continue" writes the outcome to the To rows
("targets": valid, errors) instead of failing, for a pipeline that logs
or tags rather than refuses. In after, "schemas" may replace "schema":
{"200": {...}, "4XX": {...}, "default": {...}}, a schema per status; the
exact status wins over its class, a class over default, and a status none
covers is not checked.
