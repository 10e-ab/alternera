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

  A system is drawn with its picture (`:picture`, `Landscape.Avatar.of/1`;
  `AlterneraWeb.Components.Avatar.svg_avatar/1`), or grey initials
  (`:badge`) for a node that is no system. In Detailed, a node's `:owners`
  (maps with `:name`, `:role`, `:href` and `:picture`) sit round on its
  lower edge, three and then "+N", each with a title of name and role and
  a link to the person; `near/1` shows all of the system's owners on its
  own box. Simple leaves owners out, as it leaves out the figures.
  """

  use Phoenix.Component

  import AlterneraWeb.Components.Avatar, only: [svg_avatar: 1]

  alias Phoenix.LiveView.JS

  @doc """
  A card holding a picture. `toggle_event`, when given, makes the Simple /
  Detailed switch push that event with `detail` "simple" or "detailed".
  `actions` are controls on the picture itself (Group them again), drawn in
  the head to the left of that switch.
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
  slot :actions

  def picture_card(assigns) do
    ~H"""
    <div
      class="alternera-card alternera-picture"
      id={@id}
      phx-hook="PictureExport"
      data-name={@name}
    >
      <div :if={@title || @toggle_event || @actions != []} class="alternera-picture-head">
        <div :if={@title}>
          <h2>{@title}</h2>
          <p :if={@sub}>{@sub}</p>
        </div>
        <div class="ml-auto flex items-center gap-2">
          {render_slot(@actions)}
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
  `:planned`, `:timed` (a schedule rather than a caller), `:href` and
  `:from_picture` (the caller's picture). `target` has `:name`, `:badge`
  or `:picture`, `:sub` and `:owners`.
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
        owners: assigns.target[:owners] || [],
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
          <%= if flow[:from_picture] do %>
            <.svg_avatar
              picture={flow.from_picture}
              id={"near-from-#{flow.y}"}
              x={42}
              y={flow.y + 12}
              size={28}
            />
            <text class="alternera-pic-name" x="80" y={flow.y + 31}>{clip(flow.from, 16)}</text>
          <% else %>
            <text class="alternera-pic-name" x="46" y={flow.y + 31}>{clip(flow.from, 20)}</text>
          <% end %>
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
        <rect class="box" x="770" y={@target_y - 70} width="200" height="140" rx="14" />
        <%= if @target[:picture] do %>
          <.svg_avatar
            picture={@target.picture}
            id="near-self"
            x={788}
            y={@target_y - 52}
            size={44}
          />
        <% else %>
          <rect class="alternera-pic-badge" x="788" y={@target_y - 52} width="44" height="44" rx="11" />
          <text class="alternera-pic-badge-t" x="810" y={@target_y - 26} text-anchor="middle">
            {@target.badge}
          </text>
        <% end %>
        <text class="alternera-pic-name" x="844" y={@target_y - 33}>{clip(@target.name, 14)}</text>
        <text class="alternera-pic-sub" x="844" y={@target_y - 15}>this system</text>
        <text :if={@detailed && @target[:sub]} class="alternera-pic-sub" x="788" y={@target_y + 12}>
          {@target.sub}
        </text>
        <text :if={@owners != []} class="alternera-pic-sub" x="788" y={@target_y + 32}>Owners</text>
      </g>
      <.owners id="near-owner" owners={@owners} x={788} y={@target_y + 40} max={7} />
    </svg>
    """
  end

  @doc """
  Every system and the flows between them. `left` and `right` are system
  nodes (`:id`, `:name`, `:picture` or `:badge`, `:sub`, `:href`,
  `:planned`, `:owners`; `:warn`
  draws an orange dot for something to look at, and `:open`, a group's
  key, makes the node a button that sends `open_event` with it); `flows` are
  chips (`:id`, `:name`, `:planned`, `:from` and `:to`, lists of node ids,
  and `:labels`, a map from a node id to an edge label). A chip shows
  `:short` when given (else `:name`) and draws its lines as a pipeline's own
  calls with `:made`; a chip with `:open` (a folded group of pipelines) is a
  button that sends `open_event` with it, as a node is. Any node or chip with `:title` shows it on hover: the
  whole text a box cuts short, one fact per line.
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

  attr :select_event, :string,
    default: nil,
    doc: """
    When set, a click on a node or chip (other than a group) sends it with
    `id` in place of following the node's `:href`: the page shows the
    selection and its link. Unset, nodes link as before.
    """

  attr :selected, :string,
    default: nil,
    doc: "The id of the node or chip selected: what it connects to is lit, the rest dimmed."

  def landscape(assigns) do
    {left, flows, right} = untangle(assigns.left, assigns.flows, assigns.right)
    assigns = assign(assigns, left: left, flows: flows, right: right)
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
              flow: flow.id,
              node: node.id,
              planned: flow[:planned],
              made: flow[:made],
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
              flow: flow.id,
              node: node.id,
              planned: flow[:planned],
              made: flow[:made],
              label: flow[:labels] && flow.labels[id],
              lx: 678,
              ly: div(node.cy + flow.cy, 2) - 6,
              arrow: "M772 #{node.cy - 6} l10 6 l-10 6 z"
            }
          end

        ins ++ outs
      end)

    lit = lit(assigns.selected, left, right, flows)

    assigns =
      assign(assigns,
        height: height,
        nodes: left ++ right,
        chips: flows,
        edges: edges,
        lit: lit,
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
        <path
          class="alternera-pic-edge"
          data-planned={edge.planned}
          data-made={edge.made}
          data-dim={dim?(@lit, {edge.flow, edge.node})}
          d={edge.d}
        />
        <path
          :if={edge.arrow}
          class="alternera-pic-arrow"
          data-planned={edge.planned}
          data-made={edge.made}
          data-dim={dim?(@lit, {edge.flow, edge.node})}
          d={edge.arrow}
        />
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
        <.maybe_link
          open={chip[:open]}
          open_event={@open_event}
          select_event={chip[:id] != "more" && @select_event}
          id={chip.id}
          selected={@selected}
          name={chip.name}
        >
          <g
            class="alternera-pic-chip"
            data-planned={chip[:planned]}
            data-made={chip[:made]}
            data-group={chip[:open] && "true"}
            data-dim={dim?(@lit, chip.id)}
            data-selected={@selected == chip.id}
          >
            <title :if={chip[:title]}>{chip.title}</title>
            <rect x="425" y={chip.y} width="150" height="32" rx="16" />
            <text x="500" y={chip.y + 21} text-anchor="middle">
              {clip(chip[:short] || chip.name, if(chip[:planned], do: 13, else: 20))}{if chip[
                                                                                           :planned
                                                                                         ],
                                                                                         do:
                                                                                           " · planned"}
            </text>
          </g>
        </.maybe_link>
      <% end %>
      <%= for node <- @nodes do %>
        <.maybe_link
          href={node[:href]}
          open={node[:open]}
          open_event={@open_event}
          select_event={@select_event}
          id={node.id}
          selected={@selected}
          name={node.name}
        >
          <g
            class="alternera-pic-node"
            data-planned={node[:planned]}
            data-group={node[:open] && "true"}
            data-dim={dim?(@lit, node.id)}
            data-selected={@selected == node.id}
          >
            <title :if={node[:title]}>{node.title}</title>
            <rect class="box" x={node.x} y={node.y} width="190" height="60" rx="12" />
            <%= if node[:picture] do %>
              <.svg_avatar
                picture={node.picture}
                id={"land-#{node.x}-#{node.y}"}
                x={node.x + 12}
                y={node.y + 14}
                size={32}
              />
            <% else %>
              <rect
                class="alternera-pic-badge"
                x={node.x + 12}
                y={node.y + 14}
                width="32"
                height="32"
                rx="8"
              />
              <text
                class="alternera-pic-badge-t"
                x={node.x + 28}
                y={node.y + 35}
                text-anchor="middle"
              >
                {node.badge}
              </text>
            <% end %>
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
        <.owners
          :if={@detailed && node[:owners] not in [nil, []]}
          id={"land-owner-#{node.x}-#{node.y}"}
          owners={node.owners}
          right={node.x + 182}
          y={node.y + 48}
          max={3}
        />
      <% end %>
    </svg>
    """
  end

  # A system's owners as overlapping round pictures, up to `max` and then
  # "+N": from `x` rightwards, or ending at `right`. Each links to the
  # person and names them and their part in a title.
  attr :id, :string, required: true
  attr :owners, :list, required: true
  attr :x, :integer, default: nil
  attr :right, :integer, default: nil
  attr :y, :integer, required: true
  attr :max, :integer, required: true

  defp owners(assigns) do
    size = 24
    step = 18
    shown = Enum.take(assigns.owners, assigns.max)
    more = length(assigns.owners) - length(shown)
    width = size + step * (length(shown) - 1 + if(more > 0, do: 1, else: 0))
    x = assigns.x || assigns.right - width

    assigns =
      assign(assigns,
        size: size,
        shown: shown |> Enum.with_index() |> Enum.map(fn {o, i} -> {o, x + i * step, i} end),
        more: more,
        more_x: x + length(shown) * step
      )

    ~H"""
    <%= for {owner, x, index} <- @shown do %>
      <.maybe_link href={owner[:href]}>
        <g>
          <title>{owner.name}{if owner[:role], do: " · #{owner.role}"}</title>
          <circle class="alternera-pic-owner" cx={x + @size / 2} cy={@y + @size / 2} r={@size / 2} />
          <.svg_avatar picture={owner.picture} id={"#{@id}-#{index}"} x={x} y={@y} size={@size} />
          <circle
            class="alternera-pic-owner-ring"
            cx={x + @size / 2}
            cy={@y + @size / 2}
            r={@size / 2}
          />
        </g>
      </.maybe_link>
    <% end %>
    <g :if={@more > 0}>
      <title>{@more} more</title>
      <circle class="alternera-pic-more" cx={@more_x + @size / 2} cy={@y + @size / 2} r={@size / 2} />
      <text
        class="alternera-pic-more-t"
        x={@more_x + @size / 2}
        y={@y + @size / 2 + 4}
        text-anchor="middle"
      >
        +{@more}
      </text>
    </g>
    """
  end

  attr :href, :string, default: nil
  attr :open, :string, default: nil
  attr :open_event, :string, default: nil
  attr :select_event, :any, default: nil
  attr :id, :string, default: nil
  attr :selected, :string, default: nil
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

  # With a select event, a click selects the node or chip; a second click on
  # the selected one sends it again, and the page lets go of it.
  defp maybe_link(%{select_event: event} = assigns) when is_binary(event) do
    ~H"""
    <g
      role="button"
      tabindex="0"
      aria-label={"Select #{@name}"}
      aria-pressed={to_string(@selected == @id)}
      style="cursor:pointer"
      phx-click={@select_event}
      phx-value-id={@id}
      phx-keydown={@select_event}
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

  # The columns' order, with fewer lines crossing: the barycenter method for
  # layered drawings. The order given (busiest first) is the start and breaks
  # ties. Each sweep sorts the chips by the mean height of the nodes they
  # join, then each side by the mean height of its chips; heights are a
  # column's fraction (columns differ in length). The order with the fewest
  # crossings of all the sweeps wins, the start if none beats it. A node or
  # chip with no line (a quiet system, "+N more") keeps its place at the
  # bottom.
  @untangle_sweeps 4

  defp untangle(left, flows, right) do
    start = {left, flows, right}

    start
    |> Stream.iterate(&sweep/1)
    |> Enum.take(@untangle_sweeps + 1)
    |> Enum.min_by(&crossings/1)
  end

  defp sweep({left, flows, right}) do
    at_left = heights(left)
    at_right = heights(right)

    flows =
      reorder(flows, fn flow ->
        Enum.flat_map(flow[:from] || [], &List.wrap(at_left[&1])) ++
          Enum.flat_map(flow[:to] || [], &List.wrap(at_right[&1]))
      end)

    at_flow = heights(flows)
    left = reorder(left, &chip_heights(flows, at_flow, :from, &1.id))
    right = reorder(right, &chip_heights(flows, at_flow, :to, &1.id))
    {left, flows, right}
  end

  defp chip_heights(flows, at_flow, side, id),
    do: for(flow <- flows, id in (flow[side] || []), do: at_flow[flow.id])

  # Sort by the mean of `neighbours`, the present order breaking ties; the
  # items with no neighbour keep their order after the rest.
  defp reorder(items, neighbours) do
    {joined, alone} =
      items
      |> Enum.with_index()
      |> Enum.map(fn {item, index} -> {item, index, neighbours.(item)} end)
      |> Enum.split_with(fn {_item, _index, heights} -> heights != [] end)

    (Enum.sort_by(joined, fn {_item, index, heights} ->
       {Enum.sum(heights) / length(heights), index}
     end) ++ alone)
    |> Enum.map(&elem(&1, 0))
  end

  defp heights(items) do
    count = max(length(items), 1)

    items
    |> Enum.with_index()
    |> Map.new(fn {item, index} -> {item.id, (index + 0.5) / count} end)
  end

  defp crossings({left, flows, right}) do
    at_left = heights(left)
    at_right = heights(right)
    at_flow = heights(flows)

    ins = for f <- flows, id <- f[:from] || [], at_left[id], do: {at_left[id], at_flow[f.id]}
    outs = for f <- flows, id <- f[:to] || [], at_right[id], do: {at_flow[f.id], at_right[id]}
    crossed(ins) + crossed(outs)
  end

  defp crossed(edges) do
    edges = List.to_tuple(edges)
    n = tuple_size(edges)

    for i <- 0..(n - 2)//1,
        j <- (i + 1)..(n - 1)//1,
        {a1, b1} = elem(edges, i),
        {a2, b2} = elem(edges, j),
        (a1 - a2) * (b1 - b2) < 0,
        reduce: 0 do
      count -> count + 1
    end
  end

  # What a selection lights: `nil` with nothing selected (or a selection no
  # longer drawn), else the set of node ids, chip ids and `{chip, node}`
  # edges on its paths. A chip lights all its lines. A node lights the chips
  # it has a line to; through them, a caller lights the systems they reach
  # and a system the callers that reach them, but not the chips' other
  # lines on its own side (a chip's calls are not split by caller and
  # system, so those would claim more than is known).
  defp lit(nil, _left, _right, _flows), do: nil

  defp lit(id, left, right, flows) do
    left_ids = MapSet.new(left, & &1.id)
    right_ids = MapSet.new(right, & &1.id)

    cond do
      chip = Enum.find(flows, &(&1.id == id)) ->
        ends = ends(chip, :from) ++ ends(chip, :to)
        MapSet.new([id | ends] ++ Enum.map(ends, &{id, &1}))

      MapSet.member?(left_ids, id) ->
        lit_node(id, flows, :from, :to)

      MapSet.member?(right_ids, id) ->
        lit_node(id, flows, :to, :from)

      true ->
        nil
    end
  end

  # A node on the `near` side of its chips: the chips, its lines to them,
  # and their lines and nodes on the `far` side.
  defp lit_node(id, flows, near, far) do
    chips = Enum.filter(flows, &(id in ends(&1, near)))
    far = Enum.flat_map(chips, fn chip -> for to <- ends(chip, far), do: {chip.id, to} end)
    near = Enum.map(chips, &{&1.id, id})

    MapSet.new([id] ++ Enum.map(chips, & &1.id) ++ near ++ far ++ Enum.map(far, &elem(&1, 1)))
  end

  defp ends(chip, side), do: chip[side] || []

  defp dim?(nil, _key), do: nil
  defp dim?(lit, key), do: not MapSet.member?(lit, key)

  @doc """
  The owners of a system with its roles loaded (`roles: [person: …]`), for
  a node's `:owners`: who decides about it, then who looks after it.
  """
  @spec owners_of(map()) :: [map()]
  def owners_of(%{roles: roles}) when is_list(roles) do
    roles
    |> Enum.filter(&(&1.part in [:decides, :looks_after] and is_map(&1.person)))
    |> Enum.sort_by(&{if(&1.part == :decides, do: 0, else: 1), &1.person.name})
    |> Enum.map(fn role ->
      %{
        name: role.person.name,
        role: if(role.part == :decides, do: "decides", else: "looks after"),
        href: "/people/#{role.person.id}",
        picture: Alternera.Landscape.Avatar.of(role.person)
      }
    end)
  end

  def owners_of(_system), do: []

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
