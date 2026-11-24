The step answers the request with an HTML page that shows API definitions
from the APIs tab as browsable API docs, their examples included.
"api_definitions" lists the names of the definitions to show; none (the
default) shows every definition of the tenant, one added later included.
"api_definitions_version" picks each definition's version: none shows
its newest release (a definition with no release is left out), a range
such as "^1" the highest release it matches, "draft" the stored
definitions (a pipeline release refuses that while the tenant requires
released API definitions). "try_it_out" (default true) lets readers send
requests from the page; "title" names the page ("API docs" by default).
On a path under a definition's base path, on one of its hosts, the page
shows that one definition; on any other path it shows all of them with a
picker, and ?api=<name> picks the one shown first. The page loads its
script and style sheet from its own path with ?alternera-api-docs=<file>,
so give the pipeline a method condition GET and a path condition that
ignores the query ("starts with /docs" or "equals without query"), on
the API's hosts or a host of its own. Before only; it answers instead of
the upstream.
