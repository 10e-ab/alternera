# Writing the user guide

The files in this directory are the in-app user guide. `mix compile`
renders them into `AlterneraWeb.UserDocs` (see that module's docs for
the mechanics), the app serves them at `/docs`, and GitHub renders the same
files as they are. A broken page fails the build, naming the file and the
rule.

## A pipeline plugin's page

A pipeline plugin brings its own page, next to its code, declared with
`use Alternera.Plugin, docs: "script/docs/user.md"` (relative to the
plugin's file). The Markdown is embedded in the plugin's module, so a plugin
from another Mix project reaches the guide the same way. It is a page like
those below, with `section: Pipeline plugins`, served as `plugin-<id>`. A plugin
carries no licensing gate, so its page does not name `licensed`.

## A resource package's page

A resource package brings its page the same way, declared on its domain
with `use Alternera.Resource.Domain, id: "finance", docs: "…/user.md"`
(relative to the domain's file), with `section: Resource packages`, served
as `resource-<package id>` and gated by the resources licence, so it does
not name `licensed` either. The guide appends a reference generated from
the package's resources (fields, limits, keys, references, routes, MCP
actions), so the written page explains what the data means and leaves the
fields to it. A package without a page gets the reference alone.

## A page

```markdown
---
title: Storage and retention
section: Tenant administration
order: 33
summary: What the storage tab shows and how retention keeps it bounded.
verified: "0.1.0"
licensed: advanced_retention      # only when the whole page is gated
---

Intro paragraph: what the reader can do after this page.

## The storage tab

Task-oriented prose. **Bold** UI labels exactly as printed. Present tense,
mechanism and reasons, no marketing.
```

- `section` is one of: Basics, Traffic control, Pipeline plugins, Testing, Tenant
  administration, Installation administration, Programmatic access,
  Reference. Pages sort by `order` inside a section.
- `verified` is the release (`version:` in `mix.exs`) the page was last
  read against. `mix docs.verify_report` lists pages that fall behind; run
  it before tagging a release and re-read what it names. A page a package
  outside this repository brings (a plugin or resource package from Hex)
  follows that package's releases instead: it is re-read in the package's
  own repository, and the report only names it.
- `licensed` names a `Alternera.Licensing` feature and renders the
  badge in the page header. For a gated *section*, end its heading with
  ` [pro]` — the badge renders, the marker is dropped from the id, and an
  `###` under a marked `##` is gated with it. Prose says "gate", "gated"
  or "licensing"; only the badge says Pro. The Free edition
  (`ALTERNERA_PRO` not `true`) leaves gated content out: a `licensed`
  page is not listed or served, a gated section is dropped from its page,
  and a link into either from free prose is shown as plain text. Write
  the sentence around such a link so it still reads without it.
- Headings get GitHub's ids (lowercase, punctuation dropped, spaces to
  hyphens, runs not collapsed; a repeated heading gets `-1`, `-2`). Link
  across pages with `[text](other-page.md#heading-id)`; both GitHub and the
  app resolve it. Write a link to another page or to a heading inline,
  without a title, angle brackets or a reference-style definition: the
  Free edition's copy for the MCP tools unlinks only that form, so the
  build refuses the others.
- Write every `h2`/`h3` as a `## Text` line at the start of the line. The
  MCP tools cut each page at those lines, and the build fails when a line
  and the heading EarmarkParser reads there disagree.
- Link to the screen the prose describes with an `app:` link; see
  [Links into the application](#links-into-the-application). No images:
  the builder refuses an `![…]`.
- Code fences tagged `elixir`, `iex`, `json`, `yaml`, `yml`, `bash`, `sh` or
  `shell` are highlighted; others render plain. A pipeline, a step or a part
  of one is shown as YAML, as the Text layout and an export write it: a step's
  settings are its `configuration`. JSON is for what travels as JSON, such as
  a body or an API response. At most one ```` ```mermaid ```` block per page, and only
  `sequenceDiagram`, `flowchart`, `graph`, `stateDiagram` or
  `stateDiagram-v2` — the browser bundle is budgeted for those
  (`scripts/check_docs_bundle_size.sh`).
- Never use customer or vendor names. The demo tenant is "Acme" and every
  host is under `example.com`. The one exception is the assistant's
  backends, which name the API they call: **Anthropic API** and
  **OpenAI-compatible API**.

## Help links

Every LiveView page, `<:tab>` and tenant settings group has a
`<.help_link topic={:…} />` in its heading. A topic is registered in
`lib/alternera_web/user_docs/help.ex` as `{slug, heading-id}` and is
checked at compile time; the surface is listed in
`lib/alternera_web/user_docs/coverage.ex`, and
`test/alternera_web/user_docs_coverage_test.exs` compares that list
with the router, the tab literals and `Tenant.settings_field_groups/0`.
Renaming a heading a topic points at fails the build — fix the topic.

To leave a surface out of the guide on purpose, add it to
`Coverage.undocumented/0` with a reason rather than quietly omitting it:
the coverage test subtracts that list before comparing, so the decision is
recorded, and a blacklisted surface that no longer exists fails the test
too. The Observatory (its page, run page, compare page and five tabs) and
the Scenarios and Probes tabs are blacklisted — all off by default and
aimed at whoever operates the proxy's own test infrastructure.

A blacklisted surface must not be linked from the guide either: the
app-link test below refuses a link to it.

## Generated pages

`reference-settings`, `reference-mcp-tools`, `reference-json-api`,
`reference-licensing` and `reference-plugins` have no file:
`lib/alternera_web/user_docs/generated/` emits their Markdown from the
tenant resource, the MCP domain, the JSON:API routes, the licensing feature
list and the plugin registry (`Pipelines.PluginRegistry`). To change what they
say, change the attribute, tool, feature or plugin description, or a
plugin's `settings_schema/0`, at the source. An MCP tool, a
JSON:API resource or a licensing feature the guide must not mention is
listed, with its reason, in `AlterneraWeb.UserDocs.Omitted`; the
generators skip it, and a whole MCP tools module or JSON:API domain can
be listed at once. The scenario tools and routes, the two scheduled
features and the Observatory's tools and domain are there for the same
reason as the Scenarios, Probes and Observatory pages above.

## Links into the application

The reader of `/docs` is signed in, so where the prose names a screen, a
tab or a panel it links there, and the link is always current. The guide
carries no screenshots: they went stale with every UI change and sat in a
gallery at the bottom of the page rather than next to the text.

```markdown
Open the [**HTTP**](app:/monitor?monitor_tab=http) tab of the monitor.
Proxy users are managed on the tenant's
[**Proxy users**](app:/tenants/{tenant}?tenants_tab=proxy) page.
```

- `app:/path?tab_param=id` becomes `/path?tab_param=id`, navigated live
  (`data-phx-link`), so the target page opens without a reload, and it is
  drawn with an "opens in the application" arrow after the text so the
  reader can tell it from a link to another page of the guide. On GitHub
  the `app:` scheme is unknown and the link renders as text.
- `{tenant}` stands for the reader's current tenant: `DocsLive` fills it
  in when it shows the page, or renders the link as plain text for a
  reader with no tenant. It fills `/tenants/{tenant}` in code too, so an
  API path written `/api/json/tenants/{tenant}/…` reads with the reader's
  tenant id (a resource package's generated reference does this); with
  no tenant the placeholder stays. A tenant chosen for the browser tab
  (`?tenant_id=`) is added to every app link, as the navbar does.
- Link where it helps the reader get there: the first mention of a screen
  in a section, and every "open the X tab". Not every noun.
- Only LiveView pages, with their own tab parameter: `/monitor`
  (`monitor_tab`), `/search` (`search_tab` for the mode, `search_type`
  for the traffic type), `/tests` (`tests_tab`),
  `/pipelines` (`pipelines_tab`), `/settings` (`settings_tab`), `/admin`
  (`admin_tab`), `/tenants/{tenant}` (`tenants_tab`), plus `/tests/new`,
  `/pipelines/new/flow` and `/import`; a surface in
  `Coverage.undocumented/0` (sign-in, setup, change-password, the
  Observatory, Probes, Scenarios) is refused. A gated or
  admin-only target is linked all the same; the prose says who can open
  it, and the page itself refuses everyone else.
- `test/alternera_web/user_docs_app_links_test.exs` resolves every
  app link in every compiled page against the router and checks its tab
  id against the `<:tab id="…">` literals of the target's template (or
  `SettingsLive.tabs/0`), refuses a blacklisted surface, and requires
  every written page to carry at least one. A renamed route or tab
  therefore fails CI, the way a renamed heading fails `UserDocs.Help`.

## Search and the palette

Every page and heading is a search entry; the box on `/docs` and
`/docs?q=term` search them. The command palette lists every page as
"Docs: <title>", or "Docs: <title> (<section>)" when two pages share a title. Nothing to maintain: both are derived from the pages.
