A lua54 step runs "source", a Lua 5.4 chunk (at most 64 KiB), on its
side's body or head; "direction" is request or response as for script.
`return` gives the result: a string for a body, header or query target
(json.encode for JSON), a second value to set the content type
(`return body, "text/csv"`), any JSON value for a variable target;
nothing or nil leaves the target as it was. "targets" and "outputs" rows
work as script's; the script sets `outputs.name = value`.

The API is script's: req, res, vars, steps, input, context, err,
outputs; json.decode/encode, json.null, obj, arr, blank, omit_blank,
map, merge; store.get/put/update/delete/list, tenant.var,
tenant.secret, pipeline.call(name, inputs), fail(type, message,
status), now, time.add, uuid, random.int/string/pick, and log(...).
Numbers print as Lua 5.4 prints them (tostring(1e15) is "1e+15");
json.encode writes them as script does. pcall catches fail and store
errors, as a table with type and message. There is no os (os.date,
os.time), random.seed, xml, json.encode options, or record mode (each,
stream).

"reads_body" (default true) holds the body; false runs on the head and
req.body/res.body are nil. "memory_limit" is {"mode": "flat", "mib": 4}
(the default, a JSON body up to about 250 KB) or {"mode": "body",
"factor": 12} for larger or varying bodies. A syntax error refuses the
save with its line. Prefer script unless the user asks for Lua 5.4 or
needs goto or Lua 5.4's number text: script streams large arrays, has
xml and dates, and costs less per call.
