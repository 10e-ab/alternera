---
title: WebAssembly module
section: Pipeline plugins
order: 22
summary: Run a compiled WebAssembly module, uploaded into the step, on the request or response body.
verified: "0.1.0"
---

A **WebAssembly module** step runs a module you compiled yourself,
from Rust, C or any language that builds WebAssembly, on the request or
response body. You upload the compiled `.wasm` file into the step; the
step keeps the file's digest, so a pipeline revision always runs the
same module. Add one to a pipeline from [**Pipelines**](app:/pipelines).

```yaml
- plugin: wasm_module
  configuration:
    direction: response
    module:
      digest: "sha256:9f2c…"
      name: json_fields.wasm
    source: |
      {"customerId": "id", "customerName": "name"}
```

## Uploading a module

Drop the `.wasm` file on the step, or choose **Pick a module** and pick
it. The step says **Checking…** while the proxy checks it, and refuses
it with the reason when:

- uploads are turned off on this node, or the file is larger than the
  node allows (8 MB unless changed);
- the file is not a WebAssembly module, or is a component rather than a
  core module;
- it imports anything but the proxy's own functions and those of WASI
  preview 1, which run with no files, network, clock or environment
  granted;
- it has a start function: build it as a reactor instead, initialised
  through `_initialize`;
- it defines more than one memory, a shared or 64-bit memory, or a
  memory that starts larger than the node's ceiling;
- it does not export the guest interface (`alternera_abi`,
  `alternera_alloc`, `alternera_run`, `alternera_check` and `memory`);
- its `alternera.uses` section is not well formed;
- the tenant compiled more new modules in the last minute than the node
  allows (10 unless changed), or its modules would hold more than the
  tenant's share (256 MB unless changed) even after the modules nothing
  uses are removed (see [Removing unused modules](#removing-unused-modules));
- it does not compile, or does not report interface version 0 within
  5 s.

A file the tenant stored before is taken again at once. Once taken, the
step's card shows the module's name, size and digest (with a button that
copies the whole digest), who uploaded it and when, and **Replace**,
which picks another file; dropping a file on the card replaces the
module too. Replacing keeps the bindings of the names the new module
still declares. The Text layout and compare show the module's name and
digest, never its bytes.

## Using a module stored before

**Use a stored module** lists the modules the tenant has stored, newest
first: each one's name, size, digest, what it declares, who uploaded it
and when, and the pipelines whose steps use it now (or that none does).
Pick one and the step takes it at once, as if you had uploaded the same
file again: nothing is checked or compiled, since it was when it was
first stored. The name shown is the one the file was first stored
under; each step may call it as it likes.

## Export and import

An export carries each step's module with the pipeline, named by its
digest, and an import checks it and stores it as an upload into the step
would, with the same limits. A release carries the modules its pipelines
pin. See [Import and export](import-export.md) for where the modules sit
in the files and what the preview shows.

## Removing unused modules

A stored module is removed when nothing refers to it: no pipeline, no
earlier revision of one (so no release), no unsaved edit and no recipe
uses its digest, and it was stored more than a day ago. That runs with
the tenant's hourly cleanup (the [**Storage**](app:/tenants/{tenant}?tenants_tab=storage)
tab's **Run Cleanup Now** too), and at once when a new module does not
fit the tenant's share. Since every revision of a pipeline is kept, a
module stays as long as any revision that used it does; what goes in
practice is a module uploaded and replaced before the pipeline was
saved, or one whose pipelines were deleted and their history pruned.

## The configuration

The step's text is the module's configuration: JSON, a list of fields,
whatever the module reads. The proxy hands it to the module's
`alternera_check` when you save, and a refusal refuses the save with
the module's own words. On every run the module reads it again beside
the body.

## What a module may use

A module reaches nothing outside the body and its configuration unless
it declares it. Its `alternera.uses` section names the stores (with the
operations it performs on each), pipelines, variables and secrets it
uses, by names of its own. The step then binds each name to a real
store, pipeline, variable or secret of the tenant:

```yaml
    bindings:
      stores:
        sessions: checkout-sessions
      pipelines:
        enrich: enrich-order
      variables:
        region: REGION
      secrets:
        api_key: API_KEY
```

Under the module's card, **What it uses** lists each declared name
with a picker of the tenant's stores, pipelines, variables or secrets
(a text field while the tenant has none of that kind yet).

A save is refused while a declared name is unbound, or when a binding
names something the module does not declare. At run time a call to a
name or an operation the module did not declare fails with
`not_declared`. Writing to the log is always allowed. A module with no
section may only log; if you expected it to use more, a build step that
strips custom sections may have removed it.

The guest interface comes as a Rust crate and a C header; both write the
section for you.

## Limits

Each run starts the module fresh, with the step's memory and time
limits, as a JavaScript step does. Compiling a module the node has not
seen yet counts against the step's time; if the module is not ready
before the step's time runs out, and at most within 30 s, the step fails
with `module_not_ready` and a later request runs it once it is ready. A step whose module the tenant has not stored fails
with `module_not_found`.

## Errors

| Error | When |
| --- | --- |
| `module_not_found` | The tenant has not stored the step's module. |
| `module_not_ready` | The module could not be compiled within 30 s. |
| `not_declared` | The module called a name or an operation its section does not declare. |
| `not_bound` | The module called a declared name the step does not bind. |
| `memory_limit` | The module needed more memory than the step allows. |
| `invalid_body` | The example module was given a body that is not JSON. |

Any other error type is the module's own.
