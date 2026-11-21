A wasm_module step runs a compiled WebAssembly module the user uploads
into the step in the editor; you cannot upload one. "module" is
{"digest": "sha256:<hex>", "name": "<file>.wasm"}, pinned by the upload:
keep it as it is. "source" is the module's configuration text, checked
by the module on save. "direction" is request or response. "bindings"
maps each name the module declares to a real one, by kind:
{"stores": {"name": "store"}, "pipelines": {...}, "variables": {...},
"secrets": {...}}; the step card lists what the module declares, and a
save refuses an unbound or undeclared name. Suggest Script or JavaScript
unless the user has a compiled module.
