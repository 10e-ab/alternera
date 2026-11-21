A javascript step runs "source", a JavaScript function body (at most
64 KiB), on its side's body or head; "direction" is request or response
as for script. `return` gives the result: a string for a body, header or
query target (JSON.stringify for JSON), `{ body, contentType }` to set
the content type too, any JSON value for a variable target; nothing,
undefined or null leaves the target as it was. "targets" and "outputs"
rows work as script's; the script sets `outputs.name = value`.

Globals: req, res, vars, steps, input, context, err, outputs; functions
store.get/put/update/delete/list (put and update answer false for a
failed condition, list answers { entries, more }), tenant.var,
tenant.secret, pipeline.call(name, inputs), fail(type, message, status),
log(...). Everything is synchronous: no import, await, timers or
network. There is no xml, uuid, now or seeded random.

"reads_body" (default true) holds the body; false runs on the head and
req.body/res.body are null. "memory_limit" is {"mode": "flat", "mib":
4} (the default, a JSON body up to about 300 KB) or {"mode": "body",
"factor": 12} for larger or varying bodies. A syntax error refuses the
save with its line. Prefer script unless the user asks for
JavaScript: it streams large arrays and costs less per call.
