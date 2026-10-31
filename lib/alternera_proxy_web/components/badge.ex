defmodule AlterneraProxyWeb.Components.Badge do
  @moduledoc """
  A small inline badge with a thin border and rounded corners, used for the
  "Pending" leaf in the search tree and the "WebSocket (upgraded)" and
  "bridge" tags of an exchange's protocol flow.

  The layout and the size live in the colocated `.alternera-badge` rules of
  `badge/1`; the border, the radius and the font weight are Tailwind
  utilities. A caller's `class` is appended last.
  """

  use Phoenix.Component

  @doc """
  Renders a badge.

  ## Examples

  ```heex
  <.badge variant="solid" class="text-xs">bridge</.badge>
  ```
  """
  @doc type: :component
  attr :variant, :string,
    required: true,
    doc:
      "Emitted unchanged as a class. No stylesheet targets the one value the app passes, `solid`."

  attr :class, :string, default: nil, doc: "Custom CSS class for additional styling"

  slot :inner_block, required: true, doc: "The badge's content"

  def badge(assigns) do
    ~H"""
    <style :type={AlterneraProxyWeb.ColocatedCSS} phx-no-format>/* Badge layout and size.
     *
     * These rules used to be Tailwind utilities built at runtime, which meant the
     * whole string travelled the wire on every badge of every row the monitor's
     * stream inserted — seven badges per row, twice per exchange, about a
     * kilobyte of identical bytes per arriving row. As rules they cost one class
     * name each. The monitor's own badges have since moved to `.alternera-tbadge`; these
     * rules serve the few `<.badge>` calls that remain.
     *
     * In @layer components so that Tailwind utilities — including a caller's
     * `class` override — still win over them.
     */
    @layer components {
      .alternera-badge {
        display: inline-flex;
        justify-content: center;
        align-items: center;
        gap: 0.375rem; /* gap-1.5 */
      }
      .alternera-badge-extra_small {
        padding: 1px 0.5rem;
        font-size: 12px;
      }
    }</style>
    <div
      role="status"
      class={[
        "alternera-badge alternera-badge-extra_small",
        @variant,
        "border rounded font-normal",
        @class
      ]}
    >
      <div class="leading-5">
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end
end
