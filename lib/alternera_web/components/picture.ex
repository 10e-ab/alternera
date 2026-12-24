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
  the word "planned" in their label (a chip's `:planned_word` says it
  another way: a spec's flow without a pipeline is "not built"), so the difference never rests on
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
        <%!-- The title as every record-page card's label; the sentence on
             it behind an information icon, as in `RecordPage.card_head/1`. --%>
        <div :if={@title}>
          <h2 class="flex items-center gap-1.5">
            {@title}
            <span
              :if={@sub}
              class="alternera-card-head-info"
              tabindex="0"
              role="note"
              title={@sub}
              aria-label={@sub}
            >
              <AlterneraWeb.Components.Icon.icon name="hero-information-circle" class="h-3.5 w-3.5" />
            </span>
          </h2>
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
      <%!-- Zoom, pan and fullscreen are the PictureExport hook's, in the
           browser alone, as on the pipeline flow: the buttons (the
           percentage is Actual size), Ctrl/Cmd + wheel or a pinch,
           + - 0 f on the focused picture, and a drag to move a zoomed one. --%>
      <div class="alternera-picture-stage">
        <div
          class="alternera-picture-body"
          data-picture-viewport
          tabindex="0"
          aria-label="Picture: Ctrl or Cmd and the wheel zooms, drag to move"
        >
          {render_slot(@inner_block)}
        </div>
        <div class="alternera-picture-zoom" role="group" aria-label="Zoom">
          <button
            type="button"
            class="alternera-icon-btn"
            data-zoom="out"
            id={"#{@id}-zoom-out"}
            aria-label="Zoom out"
            title="Zoom out (-)"
          >
            <AlterneraWeb.Components.Icon.icon name="hero-minus" class="h-4 w-4" />
          </button>
          <button
            type="button"
            class="alternera-btn alternera-btn-outline alternera-btn-xs min-w-[3.5rem] tabular-nums"
            data-zoom="actual"
            data-picture-zoom-label
            id={"#{@id}-zoom-actual"}
            title="Actual size (0)"
          >
            100%
          </button>
          <button
            type="button"
            class="alternera-icon-btn"
            data-zoom="in"
            id={"#{@id}-zoom-in"}
            aria-label="Zoom in"
            title="Zoom in (+)"
          >
            <AlterneraWeb.Components.Icon.icon name="hero-plus" class="h-4 w-4" />
          </button>
          <button
            type="button"
            class="alternera-btn alternera-btn-secondary alternera-btn-xs ml-1"
            data-zoom="fit"
            id={"#{@id}-zoom-fit"}
            title="Fit to view (F)"
          >
            <AlterneraWeb.Components.Icon.icon name="hero-arrows-pointing-in" class="w-4 h-4 mr-1" />
            Fit
          </button>
          <%!-- As the pipeline flow's: the Fullscreen API on the card, Esc
               leaves, and the label says which way it goes. --%>
          <button
            type="button"
            class="alternera-btn alternera-btn-secondary alternera-btn-xs"
            data-zoom="fullscreen"
            id={"#{@id}-fullscreen"}
            title="Fullscreen"
          >
            <AlterneraWeb.Components.Icon.icon name="hero-arrows-pointing-out" class="w-4 h-4 mr-1" />
            <span data-picture-fullscreen-label>Fullscreen</span>
          </button>
        </div>
      </div>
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
      ><%= @mermaid %></pre>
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

  Systems the data passes on its way, such as a message queue, sit in
  columns of their own on either side of Alternera: `middle_in`, between
  the left side and Alternera, and `middle_out`, between Alternera and the
  right side. A chip with `:comes_through` (a `middle_in` node's id) is
  reached through that node: its senders' lines go into the node, one line
  per sender, and one straight line goes on from the node to the chip. A
  chip with `:goes_through` (a `middle_out` node's id) sends one straight
  line into that node, and the node one line to each of its receivers. A
  chip may use either, both or neither. The chips of one middle node sit
  together and the node spans their rows; the lines that go straight pass
  above or below it at their chip's height, never behind it. A system in
  both middle columns is drawn in each, and no line runs back across
  Alternera. A middle column is drawn only when a chip passes it; with
  none, the picture is laid out as it always was, and with one, the boxes
  and gaps are narrower.
  """
  attr :left, :list, required: true
  attr :right, :list, required: true
  attr :middle_in, :list, default: [], doc: "Nodes between the left side and Alternera."
  attr :middle_out, :list, default: [], doc: "Nodes between Alternera and the right side."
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

  @hub_w 190
  @chip_w 150

  def landscape(assigns) do
    in_ids = MapSet.new(assigns.middle_in, & &1.id)
    out_ids = MapSet.new(assigns.middle_out, & &1.id)

    chips =
      Enum.map(assigns.flows, fn flow ->
        Map.merge(flow, %{
          comes_through:
            if(MapSet.member?(in_ids, flow[:comes_through]), do: flow[:comes_through]),
          goes_through: if(MapSet.member?(out_ids, flow[:goes_through]), do: flow[:goes_through])
        })
      end)

    {left, flows, right} = untangle(assigns.left, chips, assigns.right)
    flows = group_through(flows)
    g = columns(Enum.any?(flows, & &1.comes_through), Enum.any?(flows, & &1.goes_through))
    g = Map.put(g, :chip_x, g.hub_x + 20)
    assigns = assign(assigns, left: left, flows: flows, right: right)

    rows = Enum.max([length(left), length(right), length(flows), 1])
    height = max(392, rows * 84 + 56)
    pitch = fn count -> (height - 60) / max(count, 1) end

    place = fn nodes, x, w ->
      step = pitch.(length(nodes))

      nodes
      |> Enum.with_index()
      |> Enum.map(fn {node, index} ->
        y = round(40 + step * index + (step - 60) / 2)
        Map.merge(node, %{x: x, y: y, w: w, h: 60, ty: y, cy: y + 30})
      end)
    end

    left = place.(left, g.left_x, g.left_w)
    right = place.(right, g.right_x, g.right_w)
    chip_step = pitch.(length(flows))

    flows =
      flows
      |> Enum.with_index()
      |> Enum.map(fn {flow, index} ->
        y = round(40 + chip_step * index + (chip_step - 32) / 2)
        Map.merge(flow, %{y: y, cy: y + 16})
      end)

    boxes_in = boxes(flows, :comes_through, assigns.middle_in, g[:in_x], g[:in_w])
    boxes_out = boxes(flows, :goes_through, assigns.middle_out, g[:out_x], g[:out_w])
    at_left = Map.new(left, &{&1.id, &1})
    at_right = Map.new(right, &{&1.id, &1})
    box_in = for box <- boxes_in, chip <- box.chips, into: %{}, do: {chip, box}
    box_out = for box <- boxes_out, chip <- box.chips, into: %{}, do: {chip, box}

    edges =
      Enum.flat_map(boxes_in, &into_box(&1, flows, at_left, g)) ++
        Enum.flat_map(flows, &flow_edges(&1, at_left, at_right, {box_in, box_out}, g)) ++
        Enum.flat_map(boxes_out, &out_of_box(&1, flows, at_right, g))

    lit =
      lit(assigns.selected, %{
        left: left,
        right: right,
        boxes: boxes_in ++ boxes_out,
        flows: flows
      })

    assigns =
      assign(assigns,
        height: height,
        nodes: left ++ right ++ boxes_in ++ boxes_out,
        chips: flows,
        edges: edges,
        lit: lit,
        hub_x: g.hub_x,
        hub_mid: g.hub_x + div(@hub_w, 2),
        chip_x: g.chip_x,
        hub_w: @hub_w,
        chip_w: @chip_w,
        empty?: assigns.left == [] and assigns.right == []
      )

    ~H"""
    <svg data-picture viewBox={"0 0 1000 #{@height}"} role="img" aria-label={@label}>
      <rect
        class="alternera-pic-hub"
        x={@hub_x}
        y="14"
        width={@hub_w}
        height={@height - 28}
        rx="18"
      />
      <text class="alternera-pic-hub-t" x={@hub_mid} y="40" text-anchor="middle">ALTERNERA</text>
      <text
        :if={@empty?}
        class="alternera-pic-hint"
        x={@hub_mid}
        y={div(@height, 2)}
        text-anchor="middle"
      >
        {@empty}
      </text>
      <%= for edge <- @edges do %>
        <path
          class="alternera-pic-edge"
          data-planned={edge.planned}
          data-made={edge.made}
          data-dim={dim_any?(@lit, edge.keys)}
          d={edge.d}
        />
        <path
          :if={edge.arrow}
          class="alternera-pic-arrow"
          data-planned={edge.planned}
          data-made={edge.made}
          data-dim={dim_any?(@lit, edge.keys)}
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
          select_event={@select_event}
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
            <title :if={chip[:title] || chip_clipped?(chip)}>{chip[:title] || chip.name}</title>
            <rect x={@chip_x} y={chip.y} width={@chip_w} height="32" rx="16" />
            <text x={@chip_x + div(@chip_w, 2)} y={chip.y + 21} text-anchor="middle">
              {chip_text(chip)}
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
            <title :if={node[:title] || clipped?(node)}>{node[:title] || node.name}</title>
            <rect class="box" x={node.x} y={node.y} width={node.w} height={node.h} rx="12" />
            <%= if node[:picture] do %>
              <.svg_avatar
                picture={node.picture}
                id={"land-#{node.x}-#{node.y}"}
                x={node.x + 12}
                y={node.ty + 14}
                size={32}
              />
            <% else %>
              <rect
                class="alternera-pic-badge"
                x={node.x + 12}
                y={node.ty + 14}
                width="32"
                height="32"
                rx="8"
              />
              <text
                class="alternera-pic-badge-t"
                x={node.x + 28}
                y={node.ty + 35}
                text-anchor="middle"
              >
                {node.badge}
              </text>
            <% end %>
            <% lines = name_lines(node.name, name_room(node)) %>
            <text
              :for={{line, i} <- Enum.with_index(lines)}
              class="alternera-pic-name"
              x={node.x + 56}
              y={name_y(@detailed, length(lines), node.ty) + 15 * i}
            >
              {line}
            </text>
            <text
              :for={{sub, i} <- Enum.with_index(sub_lines(@detailed, node, length(lines)))}
              class="alternera-pic-sub"
              x={node.x + 56}
              y={if(length(lines) == 1, do: node.ty + 44, else: node.ty + 52) + 13 * i}
            >
              {sub}
            </text>
            <circle
              :if={node[:warn]}
              class="alternera-pic-warn"
              cx={node.x + node.w - 14}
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
          right={node.x + node.w - 8}
          y={node.ty + 48}
          max={3}
        />
      <% end %>
    </svg>
    """
  end

  # How many characters of a box's name fit: it starts 56 in, after the
  # badge, keeps 12 clear of the right edge, and a character of the 14px
  # semibold name is about 7.5 wide.
  defp name_room(node), do: div((node.w - 56 - 12) * 2, 15)

  # How many characters of a box's second line (its kind and traffic) fit:
  # a character of the 11.5px line is about 5 wide (5.5 here, to keep
  # clear of the edge), and the owners' round pictures, at the bottom
  # right, take about nine of them.
  defp sub_room(node) do
    room = div((node.w - 56 - 12) * 2, 11)
    if node[:owners] in [nil, []], do: room, else: room - 9
  end

  # A box's second line, when the picture is detailed: on one line when it
  # fits; else, under a one-line name, broken between its " · " parts onto
  # two ("Internal service" over "no calls in 7 d"), and under a two-line
  # name, where there is no room for a second, cut with "…". Either way it
  # stays inside the box.
  defp sub_lines(false, _node, _name_lines), do: []

  defp sub_lines(true, node, name_lines) do
    sub = node[:sub] || ""
    room = sub_room(node)

    cond do
      sub == "" -> []
      String.length(sub) <= room -> [sub]
      name_lines > 1 -> [clip(sub, room)]
      true -> broken_sub(String.split(sub, " · "), room)
    end
  end

  defp broken_sub([only], room), do: name_lines(only, room)

  defp broken_sub(parts, room) do
    {first, rest} =
      Enum.reduce(parts, {[], []}, fn part, {first, rest} ->
        line = Enum.join(first ++ [part], " · ")

        if rest == [] and String.length(line) <= room,
          do: {first ++ [part], rest},
          else: {first, rest ++ [part]}
      end)

    case first do
      [] -> [clip(hd(parts), room), clip(Enum.join(tl(parts), " · "), room)]
      _ -> [Enum.join(first, " · "), clip(Enum.join(rest, " · "), room)]
    end
  end

  # A name that does not fit on one line also goes in the box's title,
  # whole, for the pointer and screen readers.
  defp clipped?(node), do: String.length(node.name || "") > name_room(node)

  # A box's name on one line when it fits, else broken at a word onto two,
  # the second cut if it is still too long; a first word that does not fit
  # is cut on one line.
  defp name_lines(name, room) do
    name = name || ""

    if String.length(name) <= room do
      [name]
    else
      {first, rest} =
        name
        |> String.split(" ", trim: true)
        |> Enum.reduce({[], []}, fn word, {first, rest} ->
          line = Enum.join(first ++ [word], " ")

          if rest == [] and String.length(line) <= room,
            do: {first ++ [word], rest},
            else: {first, rest ++ [word]}
        end)

      case first do
        [] -> [clip(name, room)]
        _ -> [Enum.join(first, " "), clip(Enum.join(rest, " "), room)]
      end
    end
  end

  # The first name line's baseline: one line where it always was, two a
  # little higher so the role (detailed) still fits under them.
  defp name_y(true, 1, ty), do: ty + 27
  defp name_y(false, 1, ty), do: ty + 35
  defp name_y(true, _two, ty), do: ty + 21
  defp name_y(false, _two, ty), do: ty + 28

  defp chip_clipped?(chip),
    do: String.length(chip[:short] || chip.name || "") > if(chip[:planned], do: 11, else: 20)

  defp chip_text(chip) do
    if chip[:planned],
      do: clip(chip[:short] || chip.name, 11) <> " · " <> (chip[:planned_word] || "planned"),
      else: clip(chip[:short] || chip.name, 20)
  end

  # The columns' x and width, by which middle columns are drawn. Without
  # one the picture is the one it always was; with one, boxes and gaps are
  # narrower to make room.
  defp columns(false, false),
    do: %{left_x: 30, left_w: 190, right_x: 780, right_w: 190, hub_x: 405}

  defp columns(true, false),
    do: %{left_x: 20, left_w: 160, in_x: 270, in_w: 150, hub_x: 450, right_x: 800, right_w: 170}

  defp columns(false, true),
    do: %{left_x: 30, left_w: 170, hub_x: 360, out_x: 580, out_w: 150, right_x: 820, right_w: 160}

  defp columns(true, true) do
    %{
      left_x: 10,
      left_w: 150,
      in_x: 230,
      in_w: 130,
      hub_x: 390,
      out_x: 610,
      out_w: 130,
      right_x: 830,
      right_w: 150
    }
  end

  # The chips of each middle node moved together: the chips that come
  # through one node make a block where the first of them is (every other
  # chip a block of its own), the blocks whose chips go out through one
  # node move to the first block that does, and in a block the chips are
  # sorted by the node they go out through. A chip with neither keeps its
  # order. When both sides cannot be kept together, `boxes/5` draws a node
  # once per run of its chips, so no line passes behind it.
  defp group_through(flows) do
    if Enum.all?(flows, &(is_nil(&1.comes_through) and is_nil(&1.goes_through))) do
      flows
    else
      keys =
        flows
        |> Enum.with_index()
        |> Enum.map(fn {flow, index} -> flow.comes_through || {:own, index} end)

      grouped = keys |> Enum.zip(flows) |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      blocks = keys |> Enum.uniq() |> Enum.map(&grouped[&1])

      first_out =
        blocks
        |> Enum.with_index()
        |> Enum.flat_map(fn {block, i} ->
          for f <- block, f.goes_through, do: {f.goes_through, i}
        end)
        |> Enum.reverse()
        |> Map.new()

      out_rank = fn flow ->
        if flow.goes_through, do: {0, first_out[flow.goes_through]}, else: {1, 0}
      end

      blocks
      |> Enum.with_index()
      |> Enum.sort_by(fn {block, i} ->
        outs = for f <- block, f.goes_through, do: first_out[f.goes_through]
        {if(outs == [], do: i, else: Enum.min(outs)), i}
      end)
      |> Enum.flat_map(fn {block, _i} -> Enum.sort_by(block, out_rank) end)
    end
  end

  # The boxes of a middle column: one per run of chips that pass the same
  # node (`key`), spanning their rows, 14 above and below; `chips` are
  # their ids.
  defp boxes(_flows, _key, _nodes, nil, _w), do: []

  defp boxes(flows, key, nodes, x, w) do
    by_id = Map.new(nodes, &{&1.id, &1})

    flows
    |> Enum.chunk_by(&Map.get(&1, key))
    |> Enum.filter(&Map.get(hd(&1), key))
    |> Enum.map(fn run ->
      top = hd(run).y - 14
      h = List.last(run).y + 32 + 14 - top

      Map.merge(by_id[Map.get(hd(run), key)], %{
        x: x,
        y: top,
        w: w,
        h: h,
        ty: top + div(h - 60, 2),
        cy: top + div(h, 2),
        chips: Enum.map(run, & &1.id)
      })
    end)
  end

  # The lines from the senders into a box on the way in: one per sender,
  # whatever the number of its chips behind it.
  defp into_box(box, flows, at_left, g) do
    chips = Enum.filter(flows, &(&1.id in box.chips))
    gap = g.left_x + g.left_w
    to = g.in_x - 10

    for node <- Enum.uniq(for chip <- chips, id <- chip[:from] || [], n = at_left[id], do: n) do
      joined = Enum.filter(chips, &(node.id in (&1[:from] || [])))

      %{
        edge(
          nil,
          "M#{gap} #{node.cy} C#{gap + 40} #{node.cy}, #{gap + 40} #{box.cy}, #{to} #{box.cy}",
          nil
        )
        | keys: Enum.map(joined, &{&1.id, node.id}),
          planned: Enum.all?(joined, & &1[:planned]),
          arrow: "M#{to} #{box.cy - 6} l10 6 l-10 6 z"
      }
    end
  end

  # The lines from a box on the way out to its receivers: one per receiver.
  defp out_of_box(box, flows, at_right, g) do
    chips = Enum.filter(flows, &(&1.id in box.chips))
    from = g.out_x + g.out_w
    tip = g.right_x - 8

    for node <- Enum.uniq(for chip <- chips, id <- chip[:to] || [], n = at_right[id], do: n) do
      joined = Enum.filter(chips, &(node.id in (&1[:to] || [])))

      %{
        edge(
          nil,
          "M#{from} #{box.cy} C#{from + 45} #{box.cy}, #{from + 45} #{node.cy}, #{tip} #{node.cy}",
          nil
        )
        | keys: Enum.map(joined, &{&1.id, node.id}),
          planned: Enum.all?(joined, & &1[:planned]),
          arrow: "M#{tip} #{node.cy - 6} l10 6 l-10 6 z"
      }
    end
  end

  defp flow_edges(flow, at_left, at_right, {box_in, box_out}, g),
    do:
      in_edges(flow, at_left, box_in[flow.id], g) ++
        out_edges(flow, at_right, box_out[flow.id], g)

  # The lines into a chip: one from its box, or one from each sender,
  # turning in the gap before the middle column when there is one. Each
  # ends in an arrowhead at the chip, as every line ends in one where it
  # arrives, so the picture says which way the data goes.
  defp in_edges(flow, _at_left, %{} = box, g) do
    tip = g.chip_x - 10

    [
      %{
        edge(flow, "M#{g.in_x + g.in_w} #{flow.cy} L#{tip} #{flow.cy}", box.id)
        | arrow: chip_arrow(flow, g)
      }
    ]
  end

  defp in_edges(flow, at_left, nil, g) do
    left_end = g.left_x + g.left_w
    tip = g.chip_x - 10

    for id <- flow[:from] || [], node <- List.wrap(at_left[id]) do
      {d, lx} =
        if Map.has_key?(g, :in_x),
          do:
            {"M#{left_end} #{node.cy} C#{left_end + 40} #{node.cy}, #{left_end + 40} #{flow.cy}, " <>
               "#{g.in_x - 10} #{flow.cy} L#{tip} #{flow.cy}", left_end + 45},
          else:
            {"M#{left_end} #{node.cy} C#{left_end + 90} #{node.cy}, #{left_end + 110} #{flow.cy}, #{tip} #{flow.cy}",
             left_end + 102}

      %{
        edge(flow, d, node.id)
        | lx: lx,
          ly: div(node.cy + flow.cy, 2) - 6,
          arrow: chip_arrow(flow, g)
      }
    end
  end

  # The arrowhead where a line arrives at a flow's chip.
  defp chip_arrow(flow, g), do: "M#{g.chip_x - 10} #{flow.cy - 6} l10 6 l-10 6 z"

  # The lines out of a chip: one into its box, or one to each receiver,
  # straight past the middle column when there is one and turning after it.
  defp out_edges(flow, _at_right, %{} = box, g) do
    chip_end = g.chip_x + @chip_w
    to = g.out_x - 10

    [
      %{
        edge(flow, "M#{chip_end} #{flow.cy} L#{to} #{flow.cy}", box.id)
        | arrow: "M#{to} #{flow.cy - 6} l10 6 l-10 6 z"
      }
    ]
  end

  defp out_edges(flow, at_right, nil, g) do
    chip_end = g.chip_x + @chip_w
    tip = g.right_x - 8

    for id <- flow[:to] || [], node <- List.wrap(at_right[id]) do
      {d, lx} =
        if Map.has_key?(g, :out_x) do
          turn = g.out_x + g.out_w + 10

          {"M#{chip_end} #{flow.cy} L#{turn} #{flow.cy} C#{turn + 40} #{flow.cy}, " <>
             "#{turn + 40} #{node.cy}, #{tip} #{node.cy}", turn + 36}
        else
          {"M#{chip_end} #{flow.cy} C#{chip_end + 95} #{flow.cy}, #{chip_end + 115} #{node.cy}, #{tip} #{node.cy}",
           chip_end + 103}
        end

      %{
        edge(flow, d, node.id)
        | lx: lx,
          ly: div(node.cy + flow.cy, 2) - 6,
          arrow: "M#{tip} #{node.cy - 6} l10 6 l-10 6 z"
      }
    end
  end

  # One line of `flow` to `node_id`; `flow` nil for a line several chips
  # share, whose keys and state the caller sets.
  defp edge(flow, d, node_id) do
    %{
      d: d,
      keys: if(flow, do: [{flow.id, node_id}], else: []),
      planned: flow && flow[:planned],
      made: flow && flow[:made],
      label: flow && flow[:labels] && flow.labels[node_id],
      lx: nil,
      ly: nil,
      arrow: nil
    }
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

  @doc """
  What a select event from `landscape/1` asks for: `:toggle` for a click
  or Enter or Space on a box or chip, `:clear` for Escape, `:ignore` for any
  other key.

  The keydown binding carries no `phx-key`, so the page gets every key
  pressed on a focused box: a focused element with a key binding of its own
  keeps the page's `phx-window-keydown` from seeing the key, so a box that
  bound Enter alone swallowed the Escape that should let go of it.
  """
  def select_intent(%{"key" => key}) when key in ["Enter", " "], do: :toggle
  def select_intent(%{"key" => "Escape"}), do: :clear
  def select_intent(%{"key" => _}), do: :ignore
  def select_intent(_click), do: :toggle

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
  # the selected one sends it again, and the page lets go of it. Keys go to
  # the page as they are; `select_intent/1` sorts them.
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
  # edges on its paths. A chip lights all its lines, its middle nodes
  # included. A node lights the chips it has a line to; through them, a
  # caller lights the systems they reach and a system the callers that
  # reach them, but not the chips' other lines on its own side (a chip's
  # calls are not split by caller and system, so those would claim more
  # than is known), and the middle nodes the chips pass. A middle node
  # lights its chips and both their ends. A node drawn in several columns
  # lights what each of them does.
  defp lit(nil, _columns), do: nil

  defp lit(id, %{left: left, right: right, boxes: boxes, flows: flows}) do
    in? = fn nodes -> Enum.any?(nodes, &(&1.id == id)) end

    cond do
      chip = Enum.find(flows, &(&1.id == id)) ->
        ends =
          ends(chip, :from) ++ ends(chip, :to) ++ through(chip)

        MapSet.new([id | ends] ++ Enum.map(ends, &{id, &1}))

      in?.(left) or in?.(right) or in?.(boxes) ->
        [
          in?.(left) && lit_node(id, Enum.filter(flows, &(id in ends(&1, :from))), [:to]),
          in?.(right) && lit_node(id, Enum.filter(flows, &(id in ends(&1, :to))), [:from]),
          in?.(boxes) && lit_node(id, Enum.filter(flows, &(id in through(&1))), [:from, :to])
        ]
        |> Enum.filter(& &1)
        |> Enum.reduce(&MapSet.union/2)

      true ->
        nil
    end
  end

  # A node's `chips`: them, its lines to them, and their lines and nodes on
  # the `far` sides and through their middle nodes.
  defp lit_node(id, chips, far_sides) do
    far =
      for chip <- chips,
          side <- far_sides,
          to <- ends(chip, side),
          do: {chip.id, to}

    via = for chip <- chips, node <- through(chip), node != id, do: {chip.id, node}
    near = Enum.map(chips, &{&1.id, id})
    others = Enum.map(far ++ via, &elem(&1, 1))

    MapSet.new([id] ++ Enum.map(chips, & &1.id) ++ near ++ far ++ via ++ others)
  end

  defp ends(chip, side), do: chip[side] || []

  defp through(chip), do: Enum.reject([chip[:comes_through], chip[:goes_through]], &is_nil/1)

  defp dim?(nil, _key), do: nil
  defp dim?(lit, key), do: not MapSet.member?(lit, key)

  # A line drawn for several chips (a sender's line into a middle node) is
  # lit when any of them is.
  defp dim_any?(nil, _keys), do: nil
  defp dim_any?(lit, keys), do: not Enum.any?(keys, &MapSet.member?(lit, &1))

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
  ids) and optionally `:comes_through` and `:goes_through`, the ids of
  the nodes the flow passes on its way in and out. The flows sit in an
  "Alternera" subgraph; planned edges are dotted.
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
        label =
          if flow[:planned],
            do: "#{flow.name} · #{flow[:planned_word] || "planned"}",
            else: flow.name

        "    f#{index + 1}([\"#{escape(label)}\"])"
      end)

    edge_lines =
      mermaid_through_lines(flows, ids) ++
        (flows
         |> Enum.with_index()
         |> Enum.flat_map(fn {flow, index} -> mermaid_edges(flow, "f#{index + 1}", ids) end))

    Enum.join(
      ["flowchart LR"] ++
        node_lines ++
        ["  subgraph Alternera"] ++ flow_lines ++ ["  end"] ++ edge_lines,
      "\n"
    )
  end

  # A flow's lines: from the node it comes through (or each sender) and to
  # the node it goes through (or each receiver).
  defp mermaid_edges(flow, f, ids) do
    arrow = if flow[:planned], do: "-.->", else: "-->"
    from = mermaid_side(flow[:comes_through], flow[:from], ids)
    to = mermaid_side(flow[:goes_through], flow[:to], ids)

    for(node <- from, do: "  #{node} #{arrow} #{f}") ++
      for(node <- to, do: "  #{f} #{arrow} #{node}")
  end

  # One side of a flow: the middle node it passes, else its systems.
  defp mermaid_side(through, systems, ids) do
    case through && ids[through] do
      nil -> for id <- systems || [], ids[id], do: ids[id]
      node -> [node]
    end
  end

  # The lines between the middle nodes and the systems: a sender's line
  # into the node a flow comes through, and the line from the node a flow
  # goes through to a receiver, each once whatever the flows behind it,
  # dotted only when every one of them is planned.
  defp mermaid_through_lines(flows, ids) do
    pairs =
      Enum.flat_map(flows, fn flow ->
        ins =
          if flow[:comes_through] && ids[flow.comes_through],
            do: for(id <- flow[:from] || [], ids[id], do: {{id, flow.comes_through}, flow}),
            else: []

        outs =
          if flow[:goes_through] && ids[flow.goes_through],
            do: for(id <- flow[:to] || [], ids[id], do: {{flow.goes_through, id}, flow}),
            else: []

        ins ++ outs
      end)

    pairs
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort_by(fn {{a, b}, _} -> {ids[a], ids[b]} end)
    |> Enum.map(fn {{a, b}, chips} ->
      arrow = if Enum.all?(chips, & &1[:planned]), do: "-.->", else: "-->"
      "  #{ids[a]} #{arrow} #{ids[b]}"
    end)
  end

  defp escape(text), do: String.replace(text, "\"", "'")

  @doc "Text cut to `max` characters, with an ellipsis when cut."
  @spec clip(String.t() | nil, pos_integer()) :: String.t()
  def clip(nil, _max), do: ""

  def clip(text, max) do
    if String.length(text) > max, do: String.slice(text, 0, max - 1) <> "…", else: text
  end
end
