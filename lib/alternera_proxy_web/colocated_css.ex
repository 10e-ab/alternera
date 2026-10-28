defmodule AlterneraProxyWeb.ColocatedCSS do
  @moduledoc """
  Extracts `<style :type={AlterneraProxyWeb.ColocatedCSS}>` blocks at compile time
  so a component's rules can live next to the markup that emits them.

  The transform is **global**: the CSS is extracted verbatim, with no `@scope`
  wrapper. Scoping would break the rules we colocate:

    * the rules are deliberately written inside `@layer components` so Tailwind
      utilities — including a caller's `class` override — still win over them.
      `@scope` raises specificity and would silently reverse that;
    * `@scope` bounds a rule to the template that declares it, but a badge's
      classes are emitted through helper functions and land on markup the
      component's own template never sees.

  Each extracted block is written to
  `_build/<env>/phoenix-colocated/alternera_proxy/<Module>/<line>_<hash>.css`
  and imported by the generated `colocated.css` manifest, which `assets/css/app.css`
  pulls in. The `<style>` tag itself is dropped from the rendered output, so
  colocating costs nothing on the wire.

  Because extraction happens at compile time, a block is bundled whether or not
  the component that declares it ever renders.
  """

  use Phoenix.LiveView.ColocatedCSS

  @impl true
  def transform("style", _attrs, css, _meta), do: {:ok, css, []}
end
