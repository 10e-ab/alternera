---
title: Plugins
section: Installation administration
order: 43
summary: Turning the plugins built into the installation on and off, for every tenant or for one, configuring the packages that need installation settings, and building plugins of your own into an image.
verified: "0.9.0"
---

Every pipeline step is a plugin, and the plugins an installation has are
the ones built into it. This page covers what an administrator does with
them: turn one off where it should not be used, give the packages that
need them their installation settings, and add plugins to a build.

## The Plugins page

[**Admin → Plugins**](app:/admin?admin_tab=plugins) lists every plugin
built into the installation: its name and id, the package it comes from
(**Core** for the plugins of the proxy itself), how many pipelines use it
across all tenants, and whether it is on. The tenant page has the same
list for one tenant under
[**Plugins**](app:/tenants/{tenant}?tenants_tab=plugins), with the
tenant's own pipelines counted.

A plugin that is built in is on until someone turns it off. Every plugin
can be turned off, the core ones included.

## What turning a plugin off does

A plugin that is off for a tenant:

- is left out of the **Add step** picker and of the plugins the assistant
  is told about;
- refuses a save that adds one of its steps or changes one, from the
  editor, the API or the MCP tools, with the message that it is turned
  off;
- keeps the steps pipelines already hold, with their settings. They are
  drawn greyed out with the reason, and at run time they do not run: such
  a step fails the exchange (`step_unavailable`), so a check it makes is
  never passed by, unless its **on failure** is **go on**, when it is
  recorded as unavailable and the exchange carries on without it.
  A Throttle or Circuit breaker of a plugin that is off refuses every
  call inside it, as `throttled` or `circuit_open`.

Turning the plugin back on restores those steps with no edit. A release
imported into a tenant where one of its plugins is off is imported, and
its steps of that plugin show as unavailable and fail as above when they
would run.

A change reaches every node of the installation within a second where the
nodes form a cluster, and within a minute where they only share the
database. A tenant whose pipelines run as a compiled version goes back to
the interpreted pipelines until it is compiled again, so the change
reaches its traffic at once. A client pinned to a compiled version
keeps that version as it was built, plugin included, until the pin is
changed.

## Turning a plugin off for every tenant

On [**Admin → Plugins**](app:/admin?admin_tab=plugins), a super admin
turns a plugin off with the switch on its row. When enabled steps use
it, a dialog asks first. It lists each pipeline, with its tenant, and
each of its steps of the plugin, and its Throttle or Circuit breaker
containers when the plugin is one of those: **Fails requests** for one
that will fail the requests that reach it, **Caught** for one inside a
try whose catch takes that failure and goes on, **Skipped** for one whose
**on failure** is **go on**. Under each pipeline it names the pipelines that
call it, whose requests fail with it. A pipeline whose released revision
is older than the one stored counts that revision's steps too. Disabled
steps are left out: they do not run either way, and so are the tenants
that turned the plugin off for themselves already. With nothing to
list, the plugin is turned off without asking.

A tenant cannot turn on what the installation turned off: on the tenant
page its row says **Off for every tenant** and its switch is disabled.

## Turning a plugin off for a tenant

On the tenant page's **Plugins**, a tenant admin turns a plugin off for
that tenant alone. The dialog lists the tenant's pipelines and steps
that use it, each a link to the pipeline's flow. The other tenants keep
it.

The same check is open to the assistant and other MCP clients:
`find_pipeline_references` with kind `plugin` and the plugin's id
answers with `if_turned_off`: the steps that would fail, be caught or be
skipped, and the pipelines that call them.

## Plugins set by configuration

An installation managed from a repository can fix a plugin on or off in
its installation settings file, with `enabled: true` or `enabled: false` in
the section of the plugin's package:

```yaml
alternera_plugin_sqs:
  enabled: false
```

Such a plugin shows **Set by configuration** at both scopes, its switch is
disabled, and only the file changes it. Pinning is for installations that
keep their whole configuration in files; the switches are the usual way.

## Installation settings

Some packages need settings that belong to the installation rather than to
a pipeline: the hosts the Camel and Command steps run on, the WebAssembly
runtime's limits and cache, the upload limits of the WebAssembly module
step, the most memory a Script step may be given. They are set in one YAML file, named by the
`ALTERNERA_PLUGINS_CONFIG` environment variable and kept outside the
image. Each top-level key is a package name and holds that package's
settings:

```yaml
alternera_plugin_camel:
  hosts:
    - name: erp-routes
      tenant: acme
      pool: {min: 1, max: 4}
      root: /opt/camel/erp
      routes: ["file:/opt/camel/erp/routes/*.yaml"]
      protocol: http2

alternera_plugin_wasm_framework:
  port_min: 2
  port_max: 16
  cache_dir: /var/cache/alternera/wasm

alternera_plugin_script:
  max_memory_mib: 1024
```

Every section is optional, and most installations need no file. The node
reads the file when it starts and checks each section against what its
package declares. Anything wrong stops the start, with every problem in
one message, each with its place in the file (`alternera_plugin_camel.hosts[0].pool.max`):
a file that is not valid YAML, a section for a package that is not built
in or takes no settings, a value the package refuses.

A secret is never written into the file as it is. Write it as a reference
the node resolves when it reads the file: `${env:NAME}` takes an
environment variable, `${file:/run/secrets/name}` a file's content. A
field a package marks as a secret refuses a plain value outside
development, and its value shows as `********` on the page. A plugin
host's credentials go under `secret_env` beside its `env`, the names in
view and the values hidden:

```yaml
alternera_plugin_camel:
  hosts:
    - name: erp-routes
      tenant: acme
      env: {ERP_HOME: /opt/erp}
      secret_env: {ERP_PASSWORD: "${env:ERP_PASSWORD}"}
      inherit_env: [ERP_LICENSE]
```

A plugin host does not see the node's environment. It starts with a few
basic variables only (`PATH`, `HOME`, `USER`, `LOGNAME`, `SHELL`,
`TMPDIR`, `LANG`, `LC_ALL`, `LC_CTYPE`, `TZ`, `JAVA_HOME`), plus what its
`env` and `secret_env` set. The node's own secrets, and other hosts'
secrets taken with `${env:…}`, never reach it. A host that needs another
of the node's variables lists its name under `inherit_env`.

The `ALTERNERA_WASM_*` environment variables still work and are applied
over the file, so a variable set for one node wins over the shared file.

[**Admin → Plugins**](app:/admin?admin_tab=plugins) shows, under
**Installation settings**, what each package was given and where each
value came from (the file or a variable), with secrets masked. A package
that requires a setting the file does not give shows **Needs setup**; its
steps fail with that message until the file sets it and the node restarts.

## Adding plugins to a build

The plugins the installation ships are built in. A plugin of your own, or
one published by someone else, is added to a build of the proxy from its
source with `mix alternera.plugin`:

```bash
mix alternera.plugin add my_plugin
mix alternera.plugin add my_plugin --git https://example.com/my_plugin.git --tag v1.0.0
mix alternera.plugin add my_plugin --path ../my_plugin
mix alternera.plugin list
mix alternera.plugin remove my_plugin
```

`add` takes the package from the package registry at its newest release
(or the version given), from a repository at a tag, or from a directory;
fetches and compiles it; records it and the plugins it holds in
`config/plugins.exs`; and says which installation settings it takes.
`remove` takes it out again. When enabled steps in this environment's
database use its plugins, it first lists them, each marked as failing
requests, caught or skipped, with the pipelines that call them, and asks before removing anything; `--yes` removes
without asking. Once the new build runs, those steps fail as a turned-off
plugin's do. `list` shows every package of the build, where it comes from,
its plugins and its installation settings.

To ship a build with plugins of your own, build an image from a checkout
of the proxy after running `add`: the build reads `config/plugins.exs` and
compiles the packages it names into the image. Give the image its
installation settings file at run time with `ALTERNERA_PLUGINS_CONFIG`, as
above.
