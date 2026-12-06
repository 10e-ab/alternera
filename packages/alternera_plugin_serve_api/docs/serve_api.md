---
title: Serve API definition
section: Pipeline plugins
order: 16
summary: Pipeline plugin that answers a request with an API definition's OpenAPI document.
verified: "0.9.0"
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
    format: yaml
```

**API definition** (`api_definition`) names a definition on the
[**APIs**](app:/pipelines?pipelines_tab=apis) tab. A save refuses a name
the tenant has no definition of, and a definition a stored step names
cannot be renamed or deleted; a name that is gone all the same when the
pipeline is prepared fails the step. The step reads
the definition when its pipeline is prepared, not on every request.

The step names the definition and, as a rule, no version: the version
is chosen on the definition, as its **Active** version (**Make active**
on its **Releases** tab). Traffic in an environment that follows saves and pipeline tests get the
draft, the definition as it is stored; saving the definition makes the
next request read it again. With release control on, a pipeline release
takes each definition's Active version and live traffic gets what the
active pipeline release took, so making a version active changes
nothing live until the next pipeline release. With release control off,
live traffic gets the Active version as soon as it is made active. Under
the definition's name the editor says which version that is, or that the
definition has no Active version yet: a pipeline release refuses a step
naming a definition without one.

**Own version (rare)** (`api_definition_version`) overrides that for
one step: a version range such as `^1.4` picks the highest release that
matches (see [Version ranges](api-definitions.md#version-ranges)), and
with release control on live traffic picks among the releases that
existed when the active pipeline release went live. `draft` serves the
definition as it is stored for every kind of traffic, and a pipeline
release refuses it. Leave it empty to follow the Active version.

**Format** (`format`) is `json`, the default, answered as
`application/json`, or `yaml`, answered as `application/yaml`.

## What it serves

The document is the version the step reads (the Active or Live
release, the release its own version picks, or the definition as stored
for traffic in an environment that follows saves, pipeline tests and `draft`), made to stand on its
own: every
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
