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

## Setup

The build needs three tools:

- Ruby with the `asciidoctor` and `asciidoctor-diagram` gems.
- The Mermaid CLI, `mmdc` (`@mermaid-js/mermaid-cli`), which needs Node.

With asdf:

```bash
asdf install ruby 3.4.3
asdf set --home ruby 3.4.3        # writes ~/.tool-versions
gem install asciidoctor asciidoctor-diagram
npm install -g @mermaid-js/mermaid-cli@12.2.0
asdf reshim
```

Mermaid is pinned. The build re-renders every diagram, and a different
Mermaid version changes the look and layout of all of them, so every
committed SVG would show up as changed. `scripts/build_internals_docs.sh`
refuses to run unless `mmdc --version` is 12.2.0 and the `mermaid` package
it uses is 12.3.0. The CLI accepts any `mermaid` 12.x, so pinning the CLI
alone is not enough.

If `npm` resolves a different `mermaid` under the CLI, pin it inside the
CLI's own directory:

```bash
cd "$(npm root -g)/@mermaid-js/mermaid-cli" && npm install mermaid@12.3.0
```

To move to a newer Mermaid, change `MMDC_VERSION` and `MERMAID_VERSION` in
the script and this section together, re-render, and commit all the SVGs in
a separate commit that changes nothing else.

Ruby is set in `~/.tool-versions`, not in the project's `.tool-versions`,
because only the docs build needs it. Without a Ruby version for the
directory, the asdf shim stops with `No version is set for command
asciidoctor`. Either set one as above or prefix single commands with
`ASDF_RUBY_VERSION=3.4.3`.

The script picks an `asciidoctor` binary in this order:

1. `$ASCIIDOCTOR`, when it is set.
2. The newest Homebrew gem binary under `/opt/homebrew/lib/ruby/gems/`.
3. The first `asciidoctor` on the `PATH`, which is the asdf shim.

## Build

```bash
scripts/build_internals_docs.sh
```

Output:

- `build/index.html` and `build/plugins.html`, each self-contained with the
  diagrams inlined. `build/` is gitignored.
- Regenerated SVGs under `chapters/images/`. These are committed.

The build fails on any asciidoctor warning (`--failure-level WARN`).

To render the guide without the diagrams and without writing files:

```bash
asciidoctor -o /dev/null --failure-level=WARN docs/internals/index.adoc
```

A warning about the `rouge` gem is expected and can be ignored. Anything
else needs a fix. Do not add `-r asciidoctor-diagram` to this command: it
then writes `chapters/` and `.asciidoctor/` into the current directory.

### After a diagram edit

With the pinned versions the output is byte-identical from run to run, so
only the SVGs whose Mermaid block changed show up in `git status`. If others
change too, the installed Mermaid is not the one the committed SVGs were
made with.

asciidoctor-diagram caches by diagram source under `build/.asciidoctor/`
and skips a diagram whose source it has seen, even when its SVG on disk
has changed since. To force a full re-render, delete the cache:

```bash
rm -rf docs/internals/build/.asciidoctor
scripts/build_internals_docs.sh
```

Commit each changed SVG together with the chapter that changed it.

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
