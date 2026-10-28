# Internals guide

Developer-facing documentation of how AlterneraProxy is built. Written for
contributors and for operators who want to understand what the proxy does
underneath the UI, not just how to click through it.

Source of truth is `index.adoc` (AsciiDoc) plus the chapters it includes.
Diagrams are Mermaid blocks inline in the chapters, rendered at build time
by asciidoctor-diagram, so the diagram source lives next to the prose it
explains. The rendered SVGs under `chapters/images/` are committed because
GitHub does not run Mermaid for AsciiDoc; each block is wrapped so GitHub
shows the SVG (`ifdef::env-github[]`) and every other renderer runs the
block. The build regenerates the SVGs from the blocks, so a diagram is
edited in exactly one place.

## Build

```bash
scripts/build_internals_docs.sh
```

Output is `docs/internals/build/index.html` (gitignored, self-contained with
the diagrams inlined) and the regenerated SVGs under `chapters/images/`
(committed). Open `build/index.html` in a browser; commit a changed SVG
together with the chapter that changed it.

Requirements: `asciidoctor` with the `asciidoctor-diagram` gem, and the
Mermaid CLI (`mmdc`, from `@mermaid-js/mermaid-cli`). The script finds the
Homebrew gem binary on macOS when the asdf shim has no ruby version pinned.

## Conventions

- One chapter per file under `chapters/`, unnumbered file names; reading
  order is set by the include order in `index.adoc`.
- Every claim about behaviour points at the module that implements it, so a
  reader can verify the text against the code. When code and text disagree,
  the code wins and the text is the bug.
- The guide is self-contained. It never points at another file under
  `docs/`; a fact worth knowing is stated here, and the setup-oriented
  operator docs are separate by design.
- Diagrams show mechanism (which process owns what, which order things
  happen in), not decoration. If a diagram would only restate a list, use
  the list.
- Do not commit `build/`. Do commit `chapters/images/*.svg` after a diagram
  edit; they are what GitHub shows.
