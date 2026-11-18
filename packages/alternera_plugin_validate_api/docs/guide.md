The step names an API definition from the APIs tab under "api_definition"
and checks its section's message against it: in before the request (the
operation its method and path reach under the base path, then its path,
query and header parameters and body; a mismatch is status 400, 404 for
a path the definition lacks, 405 for a method it lacks there), in after
the response (its status, declared headers and body; status 502). Each
check is on unless set to false: "path", "query", "headers", "body" on a
request, "status", "headers", "body" on a response. Prefer it over
Validate JSON when the tenant keeps an API definition: the schemas come
from the definition, so they are not repeated in the pipeline. Without
an on_error the client gets the failure's status; for your own answer,
add an on_error respond step with status ${error.status} and body
${error.message}. "on_invalid": "continue"
writes valid and errors to the To rows ("targets") instead of failing.
