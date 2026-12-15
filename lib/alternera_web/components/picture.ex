defmodule AlterneraWeb.Components.Picture do
  @moduledoc """
  Generated pictures of systems and flows: never drawn by hand, always laid
  out from facts (which systems call which flows, which flows call which
  systems, what a request plans). Two layouts:

    * `near/1`: what reaches one system. Callers on the left, the flows in
      Alternera in the middle, the system on the right.
    * `landscape/1`: every system. Systems that call in on the left, flows in
      the middle, systems called on the right.

  `picture_card/1` frames one with a title, a legend, a Simple / Detailed
  switch (Detailed adds the figures and edge labels) and the export: SVG
  and PNG through the `PictureExport` hook, Mermaid text shown in place.
  `mermaid/1` writes the same facts as Mermaid flowchart text.

  Planned things (from an open request) are drawn dashed and blue, with
  the word "planned" in their label, so the difference never rests on
  colour alone.
  """

  use Phoenix.Component

  alias Phoenix.LiveView.JS

  @doc """
  A card holding a picture. `toggle_event`, when given, makes the Simple /
  Detailed switch push that event with `detail` "simple" or "detailed".
  """
  attr :id, :string, required: true
  attr :name, :string, required: true, doc: "the file name of an export, without extension"
  attr :title, :string, default: nil
  attr :sub, :string, default: nil
  attr :detailed, :boolean, default: true
  attr :toggle_event, :string, default: nil
  attr :mermaid, :string, default: nil
  slot :inner_block, required: true
  slot :legend

  def picture_card(assigns) do
    ~H"""
    <div
      class="alternera-card alternera-picture"
      id={@id}
      phx-hook="PictureExport"
      data-name={@name}
    >
      <div :if={@title || @toggle_event} class="alternera-picture-head">
        <div :if={@title}>
          <h2>{@title}</h2>
          <p :if={@sub}>{@sub}</p>
        </div>
        <div
          :if={@toggle_event}
          class="alternera-segmented"
          role="group"
          aria-label="How much the picture shows"
        >
          <button
            type="button"
            class="alternera-segment px-3"
            aria-pressed={to_string(!@detailed)}
            phx-click={@toggle_event}
            phx-value-detail="simple"
          >
            Simple
          </button>
          <button
            type="button"
            class="alternera-segment px-3"
            aria-pressed={to_string(@detailed)}
            phx-click={@toggle_event}
            phx-value-detail="detailed"
          >
            Detailed
          </button>
        </div>
      </div>
      <div class="alternera-picture-body">{render_slot(@inner_block)}</div>
      <div class="alternera-picture-legend">
        {render_slot(@legend)}
        <span class="grow"></span>
        <button type="button" class="alternera-link-btn" data-export="svg">SVG</button>
        <button type="button" class="alternera-link-btn" data-export="png">PNG</button>
        <button
          :if={@mermaid}
          type="button"
          class="alternera-link-btn"
          phx-click={JS.toggle(to: "##{@id}-mermaid")}
          aria-controls={"#{@id}-mermaid"}
        >
          Mermaid
        </button>
      </div>
      <pre
        :if={@mermaid}
        id={"#{@id}-mermaid"}
        class="alternera-picture-mermaid hidden"
        phx-no-curly-interpolation
      >{@mermaid}</pre>
    </div>
    """
  end

  @doc """
  What reaches one system. `flows` are maps with `:from` (the caller's
  name), `:name`, `:sub` (a figure, shown when detailed), and optionally
  `:planned`, `:timed` (a schedule rather than a caller) and `:href`.
  `target` has `:name`, `:badge` and `:sub`.
  """
  attr :flows, :list, required: true
  attr :target, :map, required: true
  attr :detailed, :boolean, default: true
  attr :label, :string, required: true

  def near(assigns) do
    count = max(length(assigns.flows), 1)
    height = max(356, 52 + count * 72 + 20)
    hub_h = height - 28
    target_y = div(height, 2)

    flows =
      assigns.flows
      |> Enum.with_index()
      |> Enum.map(fn {flow, index} ->
        y = 52 + index * 72
        Map.merge(flow, %{y: y, cy: y + 26})
      end)

    assigns =
      assign(assigns,
        height: height,
        hub_h: hub_h,
        target_y: target_y,
        rows: flows,
        empty?: assigns.flows == []
      )

    ~H"""
    <svg data-picture viewBox={"0 0 1000 #{@height}"} role="img" aria-label={@label}>
      <rect class="alternera-pic-hub" x="290" y="14" width="330" height={@hub_h} rx="18" />
      <text class="alternera-pic-hub-t" x="455" y="38" text-anchor="middle">ALTERNERA</text>
      <text :if={@empty?} class="alternera-pic-hint" x="455" y={@target_y + 5} text-anchor="middle">
        Nothing calls it through Alternera yet
      </text>
      <%= for flow <- @rows do %>
        <path
          class="alternera-pic-edge"
          data-planned={flow[:planned]}
          d={"M210 #{flow.cy} L318 #{flow.cy}"}
        />
        <path
          class="alternera-pic-edge"
          data-planned={flow[:planned]}
          d={"M592 #{flow.cy} C690 #{flow.cy}, 680 #{@target_y}, 760 #{@target_y}"}
        />
        <g class="alternera-pic-node" data-ghost={flow[:timed]}>
          <rect class="box" x="30" y={flow.y} width="180" height="52" rx="12" />
          <text class="alternera-pic-name" x="46" y={flow.y + 31}>{clip(flow.from, 20)}</text>
        </g>
        <.maybe_link href={flow[:href]}>
          <g class="alternera-pic-chip" data-planned={flow[:planned]}>
            <rect x="318" y={flow.y} width="274" height="52" rx="12" />
            <text class="title" x="336" y={if(@detailed, do: flow.y + 23, else: flow.y + 31)}>
              {clip(flow.name, 30)}
            </text>
            <text :if={@detailed} x="336" y={flow.y + 40}>{flow[:sub]}</text>
          </g>
        </.maybe_link>
      <% end %>
      <path class="alternera-pic-arrow" d={"M758 #{@target_y - 7} l12 7 l-12 7 z"} />
      <g class="alternera-pic-node" data-self>
        <rect class="box" x="770" y={@target_y - 60} width="200" height="120" rx="14" />
        <rect class="alternera-pic-badge" x="788" y={@target_y - 40} width="40" height="40" rx="10" />
        <text class="alternera-pic-badge-t" x="808" y={@target_y - 15} text-anchor="middle">
          {@target.badge}
        </text>
        <text class="alternera-pic-name" x="840" y={@target_y - 23}>{clip(@target.name, 14)}</text>
        <text class="alternera-pic-sub" x="840" y={@target_y - 5}>this system</text>
        <text :if={@detailed && @target[:sub]} class="alternera-pic-sub" x="788" y={@target_y + 36}>
          {@target.sub}
        </text>
      </g>
    </svg>
    """
  end

  @doc """
  Every system and the flows between them. `left` and `right` are system
  nodes (`:id`, `:name`, `:badge`, `:sub`, `:href`, `:planned`; `:warn`
  draws an orange dot for something to look at, and `:open`, a group's
  key, makes the node a button that sends `open_event` with it); `flows` are
  chips (`:id`, `:name`, `:planned`, `:from` and `:to`, lists of node ids,
  and `:labels`, a map from a node id to an edge label).
  """
  attr :left, :list, required: true
  attr :right, :list, required: true
  attr :flows, :list, required: true
  attr :detailed, :boolean, default: true
  attr :label, :string, required: true
  attr :empty, :string, default: "No systems yet", doc: "Said when both sides are empty."

  attr :open_event, :string,
    default: "open_group",
    doc: "Sent with `group` by a node with `:open`."

  def landscape(assigns) do
    rows = Enum.max([length(assigns.left), length(assigns.right), length(assigns.flows), 1])
    height = max(392, rows * 84 + 56)
    pitch = fn count -> (height - 60) / max(count, 1) end

    place = fn nodes, x ->
      step = pitch.(length(nodes))

      nodes
      |> Enum.with_index()
      |> Enum.map(fn {node, index} ->
        y = round(40 + step * index + (step - 60) / 2)
        Map.merge(node, %{x: x, y: y, cy: y + 30})
      end)
    end

    left = place.(assigns.left, 30)
    right = place.(assigns.right, 780)
    chip_step = pitch.(length(assigns.flows))

    flows =
      assigns.flows
      |> Enum.with_index()
      |> Enum.map(fn {flow, index} ->
        y = round(40 + chip_step * index + (chip_step - 32) / 2)
        Map.merge(flow, %{y: y, cy: y + 16})
      end)

    at = Map.new(left ++ right, &{&1.id, &1})

    edges =
      Enum.flat_map(flows, fn flow ->
        ins =
          for id <- flow[:from] || [], node <- List.wrap(at[id]) do
            %{
              d: "M220 #{node.cy} C310 #{node.cy}, 330 #{flow.cy}, 425 #{flow.cy}",
              planned: flow[:planned],
              label: flow[:labels] && flow.labels[id],
              lx: 322,
              ly: div(node.cy + flow.cy, 2) - 6,
              arrow: nil
            }
          end

        outs =
          for id <- flow[:to] || [], node <- List.wrap(at[id]) do
            %{
              d: "M575 #{flow.cy} C670 #{flow.cy}, 690 #{node.cy}, 772 #{node.cy}",
              planned: flow[:planned],
              label: flow[:labels] && flow.labels[id],
              lx: 678,
              ly: div(node.cy + flow.cy, 2) - 6,
              arrow: "M772 #{node.cy - 6} l10 6 l-10 6 z"
            }
          end

        ins ++ outs
      end)

    assigns =
      assign(assigns,
        height: height,
        nodes: left ++ right,
        chips: flows,
        edges: edges,
        empty?: assigns.left == [] and assigns.right == []
      )

    ~H"""
    <svg data-picture viewBox={"0 0 1000 #{@height}"} role="img" aria-label={@label}>
      <rect class="alternera-pic-hub" x="405" y="14" width="190" height={@height - 28} rx="18" />
      <text class="alternera-pic-hub-t" x="500" y="40" text-anchor="middle">ALTERNERA</text>
      <text :if={@empty?} class="alternera-pic-hint" x="500" y={div(@height, 2)} text-anchor="middle">
        {@empty}
      </text>
      <%= for edge <- @edges do %>
        <path class="alternera-pic-edge" data-planned={edge.planned} d={edge.d} />
        <path :if={edge.arrow} class="alternera-pic-arrow" data-planned={edge.planned} d={edge.arrow} />
        <text
          :if={@detailed && edge.label}
          class="alternera-pic-label"
          data-planned={edge.planned}
          x={edge.lx}
          y={edge.ly}
          text-anchor="middle"
        >
          {edge.label}
        </text>
      <% end %>
      <%= for chip <- @chips do %>
        <g class="alternera-pic-chip" data-planned={chip[:planned]}>
          <rect x="425" y={chip.y} width="150" height="32" rx="16" />
          <text x="500" y={chip.y + 21} text-anchor="middle">
            {clip(chip.name, if(chip[:planned], do: 13, else: 20))}{if chip[:planned],
              do: " · planned"}
          </text>
        </g>
      <% end %>
      <%= for node <- @nodes do %>
        <.maybe_link href={node[:href]} open={node[:open]} open_event={@open_event} name={node.name}>
          <g
            class="alternera-pic-node"
            data-planned={node[:planned]}
            data-group={node[:open] && "true"}
          >
            <rect class="box" x={node.x} y={node.y} width="190" height="60" rx="12" />
            <rect
              class="alternera-pic-badge"
              x={node.x + 12}
              y={node.y + 14}
              width="32"
              height="32"
              rx="8"
            />
            <text class="alternera-pic-badge-t" x={node.x + 28} y={node.y + 35} text-anchor="middle">
              {node.badge}
            </text>
            <text
              class="alternera-pic-name"
              x={node.x + 56}
              y={if(@detailed, do: node.y + 27, else: node.y + 35)}
            >
              {clip(node.name, 17)}
            </text>
            <text :if={@detailed} class="alternera-pic-sub" x={node.x + 56} y={node.y + 44}>
              {node[:sub]}
            </text>
            <circle
              :if={node[:warn]}
              class="alternera-pic-warn"
              cx={node.x + 176}
              cy={node.y + 14}
              r="5"
            >
              <title>Something to look at</title>
            </circle>
          </g>
        </.maybe_link>
      <% end %>
    </svg>
    """
  end

  attr :href, :string, default: nil
  attr :open, :string, default: nil
  attr :open_event, :string, default: nil
  attr :name, :string, default: nil
  slot :inner_block, required: true

  defp maybe_link(%{open: open} = assigns) when is_binary(open) do
    ~H"""
    <g
      role="button"
      tabindex="0"
      aria-label={"Open #{@name}"}
      style="cursor:pointer"
      phx-click={@open_event}
      phx-value-group={@open}
      phx-keydown={@open_event}
      phx-key="Enter"
    >
      {render_slot(@inner_block)}
    </g>
    """
  end

  defp maybe_link(%{href: nil} = assigns), do: ~H"{render_slot(@inner_block)}"

  defp maybe_link(assigns) do
    ~H"""
    <.link navigate={@href}>{render_slot(@inner_block)}</.link>
    """
  end

  @doc """
  Mermaid flowchart text for nodes and flows: `nodes` are `{id, name}`,
  `flows` maps with `:id`, `:name`, `:planned`, `:from` and `:to` (node
  ids). The flows sit in an "Alternera" subgraph; planned edges are dotted.
  """
  @spec mermaid([{String.t(), String.t()}], [map()]) :: String.t()
  def mermaid(nodes, flows) do
    ids = nodes |> Enum.with_index() |> Map.new(fn {{id, _}, index} -> {id, "s#{index + 1}"} end)

    node_lines =
      Enum.map(nodes, fn {id, name} -> "  #{ids[id]}[\"#{escape(name)}\"]" end)

    flow_lines =
      flows
      |> Enum.with_index()
      |> Enum.map(fn {flow, index} ->
        label = if flow[:planned], do: "#{flow.name} · planned", else: flow.name
        "    f#{index + 1}([\"#{escape(label)}\"])"
      end)

    edge_lines =
      flows
      |> Enum.with_index()
      |> Enum.flat_map(fn {flow, index} ->
        arrow = if flow[:planned], do: "-.->", else: "-->"
        f = "f#{index + 1}"

        Enum.flat_map(flow[:from] || [], fn id ->
          if ids[id], do: ["  #{ids[id]} #{arrow} #{f}"], else: []
        end) ++
          Enum.flat_map(flow[:to] || [], fn id ->
            if ids[id], do: ["  #{f} #{arrow} #{ids[id]}"], else: []
          end)
      end)

    Enum.join(
      ["flowchart LR"] ++
        node_lines ++
        ["  subgraph Alternera"] ++ flow_lines ++ ["  end"] ++ edge_lines,
      "\n"
    )
  end

  defp escape(text), do: String.replace(text, "\"", "'")

  @doc "Text cut to `max` characters, with an ellipsis when cut."
  @spec clip(String.t() | nil, pos_integer()) :: String.t()
  def clip(nil, _max), do: ""

  def clip(text, max) do
    if String.length(text) > max, do: String.slice(text, 0, max - 1) <> "…", else: text
  end
end
