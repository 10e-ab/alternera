---
title: Serve API definition
section: Pipeline plugins
order: 16
summary: Pipeline plugin that answers a request with an API definition's OpenAPI document.
verified: "0.1.0"
---

A **Serve API definition** step answers the request with one of the
tenant's [API definitions](api-definitions.md): its whole OpenAPI 3.1
document, as JSON or YAML. It runs in Before and answers instead of the
upstream. Add one to a pipeline from [**Pipelines**](app:/pipelines).

Give the step a pipeline of its own, on the API's hosts, with method GET
and an exact path such as `/openapi.json`. The document is then served
the way the pipeline serves everything else: its sign-in decides who may
read it, release control decides which revision live traffic gets, and
each request is recorded and counted like any other.

```yaml
- plugin: serve_api
  configuration:
    api_definition: Orders API
    api_definition_version: ^1.4
    format: yaml
```

**API definition** (`api_definition`) names a definition on the
[**APIs**](app:/pipelines?pipelines_tab=apis) tab. A save refuses a name
the tenant has no definition of; a definition renamed or deleted later
makes the step fail when its pipeline is next prepared. The step reads
the definition when its pipeline is prepared, not on every request.

**Version** (`api_definition_version`) says which release of the
definition the step serves: a version range such as `^1.4` picks the
highest release that matches (see
[Version ranges](api-definitions.md#version-ranges)). Picking a
definition fills in `^` and its newest release. With `draft`, or no
version, the step serves the definition as it is stored, and saving the
definition makes the next request read it again. A pipeline release
pins the stored definition such a step serves, or, with **Require
released API definitions** on, refuses it. A definition with no releases
yet says so under **Version**, with a link to the definition, whose
**Releases** tab makes one.

With release control on, live traffic picks among the releases that
existed when the active pipeline release went live; preview traffic and
pipeline tests use every release. A step on `draft` from an older
pipeline release serves the revision that release pinned.

**Format** (`format`) is `json`, the default, answered as
`application/json`, or `yaml`, answered as `application/yaml`.

## What it serves

The document is the release the version picks, or the definition as
stored on `draft`, made to stand on its own: every
registry schema it refers to is written under `components.schemas` (a
schema under the definition's namespace by its short name, any other by
its whole name with `/` as `.`), and its references point there. A
definition with a base path and no `servers` gets the base path as its
one server, so a client reading it knows where the paths start. The
definition's examples are written back under their keys, on the
parameters, request body and responses each names (a release's own on a
release). It is the
same document **Download** on the definition's Document tab writes,
without the comments of the text it was written from.

The answer is status 200. A definition that refers to a registry schema
the tenant does not have fails the step when its pipeline is prepared.
