# Writing the user guide

The files in this directory are the in-app user guide. `mix compile`
renders them into `ReactiveProxyWeb.UserDocs` (see that module's docs for
the mechanics), the app serves them at `/docs`, and GitHub renders the same
files as they are. A broken page fails the build, naming the file and the
rule.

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

- `section` is one of: Basics, Traffic control, Testing, Tenant
  administration, Installation administration, Programmatic access,
  Reference. Pages sort by `order` inside a section.
- `verified` is the release (`version:` in `mix.exs`) the page was last
  read against. `mix docs.verify_report` lists pages that fall behind; run
  it before tagging a release and re-read what it names.
- `licensed` names a `ReactiveProxy.Licensing` feature and renders the
  badge in the page header. For a gated *section*, end its heading with
  ` [pro]` — the badge renders, the marker is dropped from the id. Prose
  says "gate", "gated" or "licensing"; only the badge says Pro.
- Headings get GitHub's ids (lowercase, punctuation dropped, spaces to
  hyphens, runs not collapsed). Link across pages with
  `[text](other-page.md#heading-id)`; both GitHub and the app resolve it.
- Code fences tagged `elixir`, `iex`, `json`, `bash`, `sh` or `shell` are
  highlighted; others render plain. At most one ```` ```mermaid ```` block per page, and only
  `sequenceDiagram`, `flowchart`, `graph`, `stateDiagram` or
  `stateDiagram-v2` — the browser bundle is budgeted for those
  (`scripts/check_docs_bundle_size.sh`).
- Never use customer or vendor names. The demo tenant is "Acme" and every
  host is under `example.com`.

## Help links

Every LiveView page, `<:tab>` and tenant settings group has a
`<.help_link topic={:…} />` in its heading. A topic is registered in
`lib/reactive_proxy_web/user_docs/help.ex` as `{slug, heading-id}` and is
checked at compile time; the surface is listed in
`lib/reactive_proxy_web/user_docs/coverage.ex`, and
`test/reactive_proxy_web/user_docs_coverage_test.exs` compares that list
with the router, the tab literals and `Tenant.settings_field_groups/0`.
Renaming a heading a topic points at fails the build — fix the topic.

To leave a surface out of the guide on purpose, add it to
`Coverage.undocumented/0` with a reason rather than quietly omitting it:
the coverage test subtracts that list before comparing, so the decision is
recorded, and a blacklisted surface that no longer exists fails the test
too. The Observatory (its page, run page, compare page and five tabs) and
the Scenarios and Probes tabs are blacklisted — all off by default and
aimed at whoever operates the proxy's own test infrastructure.

A blacklisted feature must also be disabled on the instance the screenshots
come from. Undocumented is not invisible: the Observatory adds a link to the
navbar of every page, Scenarios and Probes add tabs to the Tests page, and a
capture run with one of them on puts a surface the guide never explains into
dozens of images. Blacklisting something therefore costs a full re-capture —
see `scripts/docs_screenshots/README.md`.

## Generated pages

`reference-settings`, `reference-mcp-tools`, `reference-json-api` and
`reference-licensing` have no file: `lib/reactive_proxy_web/user_docs/generated/`
emits their Markdown from the tenant resource, the MCP domain, the JSON:API
routes and the licensing feature list. To change what they say, change the
attribute, tool or feature description at the source.

## Screenshots

Images live in `images/` and are referenced relatively, in both themes:

```markdown
![The filters panel](images/monitor-http-filters-light.png#gh-light-mode-only)
![The filters panel](images/monitor-http-filters-dark.png#gh-dark-mode-only)
```

GitHub shows the one matching its theme; the app shows the one matching
the toggle. Every image is an entry in `screenshots.json` (`used_by` lists
the pages that reference it) and is captured by
`scripts/docs_screenshots/capture.mjs` against a server seeded with
`mix docs.seed_demo` — see `scripts/docs_screenshots/README.md`. CI only
checks that the manifest, the files and the pages agree
(`test/reactive_proxy_web/user_docs_screenshots_test.exs`); it never
captures.

## Search and the palette

Every page and heading is a search entry; the box on `/docs` and
`/docs?q=term` search them. The command palette lists every page as
"Docs: <title>". Nothing to maintain: both are derived from the pages.
