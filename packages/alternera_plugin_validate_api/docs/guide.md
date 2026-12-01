The step names an API definition from the APIs tab under "api_definition"
and checks its section's message against it: in before the request (the
operation its method and path reach under the base path, then its path,
query, header and cookie parameters and body; a mismatch is status 400, 404 for
a path the definition lacks, 405 for a method it lacks there), in after
the response (its status, declared headers and body; status 502). Each
check is on unless set to false: "path", "query", "headers", "cookies",
"body" on a request, "status", "headers", "body" on a response. Prefer it over
Validate JSON when the tenant keeps an API definition: the schemas come
from the definition, so they are not repeated in the pipeline. Without
an on_error the client gets the failure's status; for your own answer,
add an on_error respond step with status ${error.status} and body
${error.message}. "on_invalid": "continue"
writes valid and errors to the To rows ("targets") instead of failing. A step that checks the body also checks the head where it stands:
in before it refuses a bad path, query or header before the head steps
after it (a lookup Request, a Set) run, and checks the body once it is
in. A configuration step's plugins.validate_api.request_check (or
response_check) "skip_head" or "skip_body" turns off only the head's or
only the body's checks for the requests it matches (the Content-Type is
the head's, so skip_body still refuses a type the definition does not
list), and the execution summary then says checked, left_out and
left_out_by; "skip" turns the step off. Set no "api_definition_version" as a rule:
the step checks against the definition's draft for traffic in an environment that follows saves and
pipeline tests and its Active version for live traffic (the one the
active pipeline release took under release control); a range there is a
rare override, and "draft" is refused by a pipeline release.
