defmodule ReactiveProxyWeb.PipelinesLive.EditingPresence do
  @moduledoc """
  Who else is in the pipeline editor's editing session
  (`ReactiveProxy.Editing.Session`), as the editor shows it: the header of
  everyone in the session (`header/1`), on a node's card the others in it
  (`node_chips/1`, with `node_accent/2` for the card's bar and ring), on
  a subsection's heading the others in its fields (`in_fields/3` with
  `chips/1`), and on a field the others in it and who is typing in it
  (`in_field/1`). None of it takes room in the page's flow or changes a
  box's size: presence that comes and goes never moves what the user is
  looking at. Nothing is held: every field stays enabled for
  everyone, and the last change wins.

  The functions take `collab`, a map the editor builds once per render:
  `me` (this editor's client id) and `clients` (the session's client
  list: `focus` the node a client is in, `field` the field in it or nil,
  `typing` `%{node, field}` while it is typing there).

  A client of another instance (`remote: true`) shows like a local one,
  with "on another instance" in its chip's title; the session knows its
  node only, never its field or typing.
  """

  use Phoenix.Component

  import ReactiveProxyWeb.Components.Icon, only: [icon: 1]

  # One colour per client, from a hash of its id: a dot on a neutral chip,
  # a solid chip on a card, a card's left bar (an inset shadow, so the
  # card's box never changes size) and ring. Literal class strings, as
  # Tailwind needs.
  @palette [
    {"bg-sky-500", "bg-sky-600", "shadow-[inset_4px_0_0_0_var(--color-sky-500)]",
     "ring-sky-500/60"},
    {"bg-emerald-500", "bg-emerald-600", "shadow-[inset_4px_0_0_0_var(--color-emerald-500)]",
     "ring-emerald-500/60"},
    {"bg-amber-500", "bg-amber-600", "shadow-[inset_4px_0_0_0_var(--color-amber-500)]",
     "ring-amber-500/60"},
    {"bg-rose-500", "bg-rose-600", "shadow-[inset_4px_0_0_0_var(--color-rose-500)]",
     "ring-rose-500/60"},
    {"bg-violet-500", "bg-violet-600", "shadow-[inset_4px_0_0_0_var(--color-violet-500)]",
     "ring-violet-500/60"},
    {"bg-teal-500", "bg-teal-600", "shadow-[inset_4px_0_0_0_var(--color-teal-500)]",
     "ring-teal-500/60"},
    {"bg-fuchsia-500", "bg-fuchsia-600", "shadow-[inset_4px_0_0_0_var(--color-fuchsia-500)]",
     "ring-fuchsia-500/60"},
    {"bg-lime-600", "bg-lime-700", "shadow-[inset_4px_0_0_0_var(--color-lime-600)]",
     "ring-lime-600/60"},
    {"bg-orange-500", "bg-orange-600", "shadow-[inset_4px_0_0_0_var(--color-orange-500)]",
     "ring-orange-500/60"},
    {"bg-indigo-500", "bg-indigo-600", "shadow-[inset_4px_0_0_0_var(--color-indigo-500)]",
     "ring-indigo-500/60"}
  ]

  # A field's chip: a line of small text, as high as a label's line.
  @field_chip "inline-flex h-4 shrink-0 items-center gap-1 whitespace-nowrap px-1.5 rounded-full text-[11px] leading-none font-medium bg-white border border-gray-200 text-gray-700 shadow-sm dark:bg-gray-800 dark:border-gray-600 dark:text-gray-200"

  @chip "inline-flex items-center gap-1 px-1.5 py-0.5 rounded-full text-xs font-medium bg-white border border-gray-200 text-gray-700 dark:bg-gray-800 dark:border-gray-600 dark:text-gray-200"

  @doc "The dot colour of a client, stable for its id."
  @spec color(String.t() | nil) :: String.t()
  def color(nil), do: "bg-gray-400"
  def color(id), do: id |> colors() |> elem(0)

  @doc """
  The solid chip colour of a client (a background class), stable for its
  id: its name chip on a card, and its pointer and caret over the form.
  """
  @spec solid_color(String.t() | nil) :: String.t()
  def solid_color(nil), do: "bg-gray-500"
  def solid_color(id), do: solid(id)

  # The solid chip's background, and the card's border and ring.
  defp solid(id), do: id |> colors() |> elem(1)
  defp accent(id), do: {id |> colors() |> elem(2), id |> colors() |> elem(3)}

  defp colors(id), do: Enum.at(@palette, :erlang.phash2(id, length(@palette)))

  @doc "A field's key as a DOM id part: `<node>-<field>`, anything but a slug character as `_`."
  @spec dom_key(String.t(), String.t()) :: String.t()
  def dom_key(node, field), do: safe(node) <> "-" <> safe(field)

  @doc "A client id as a DOM id part."
  @spec safe(String.t()) :: String.t()
  def safe(text), do: String.replace(to_string(text), ~r/[^A-Za-z0-9_-]/, "_")

  @doc """
  The dot colour of a person known by name: that of the client of that
  name when one is in `clients` (so a line matches its author's chip),
  else one stable for the name.
  """
  @spec name_color(String.t() | nil, [map()]) :: String.t()
  def name_color(name, clients \\ [])
  def name_color(nil, _clients), do: color(nil)

  def name_color(name, clients) do
    case Enum.find(clients, &(&1.name == name)) do
      %{id: id} -> color(id)
      nil -> color(name)
    end
  end

  @doc "The solid colour of a person known by name (`name_color/2`'s solid twin)."
  @spec name_solid_color(String.t() | nil, [map()]) :: String.t()
  def name_solid_color(name, clients \\ [])
  def name_solid_color(nil, _clients), do: solid_color(nil)

  def name_solid_color(name, clients) do
    case Enum.find(clients, &(&1.name == name)) do
      %{id: id} -> solid(id)
      nil -> solid(name)
    end
  end

  @doc """
  Everyone in the session, one chip each. One row that never wraps: a
  join or a leave must not push the editor under it down.
  """
  attr :clients, :list, required: true
  attr :me, :string, default: nil

  def header(assigns) do
    assigns = assign(assigns, :chip_class, @chip)

    ~H"""
    <div
      id="editing-presence"
      class="flex h-6 min-w-0 flex-nowrap items-center gap-1.5 overflow-hidden"
      aria-label="In this pipeline now"
    >
      <span
        :for={client <- @clients}
        id={"editing-client-" <> safe(client.id)}
        data-editing-client={client.id}
        data-editing-mode={client.mode}
        data-editing-remote={client[:remote] && "true"}
        title={chip_title(client, @me)}
        class={[
          @chip_class,
          "shrink-0 whitespace-nowrap",
          to_string(client.mode) == "watch" && "opacity-60"
        ]}
      >
        <span class={["inline-block w-2 h-2 rounded-full", color(client.id)]} aria-hidden="true"></span>
        <.icon
          :if={to_string(client.client_kind) == "agent"}
          name="hero-cpu-chip"
          class="w-3 h-3"
        />
        {client.name}<span :if={client.id == @me} class="text-gray-500 dark:text-gray-400">(you)</span>
      </span>
    </div>
    """
  end

  @doc """
  The others in `node` (its id in the document), on its card header: one
  solid chip in each one's colour, "<name>" or "<name> is typing…". Anyone
  whose focus is on the node counts, in one of its fields or not.
  """
  attr :id, :string, required: true
  attr :node, :string, default: nil
  attr :collab, :map, default: nil

  def node_chips(assigns) do
    assigns = assign(assigns, :clients, in_node(assigns.collab, assigns.node))

    ~H"""
    <.chips id={@id} clients={@clients} node={@node} where="in this step" />
    """
  end

  @doc """
  Solid chips for `clients`, in one row of a fixed height that never
  wraps: a header that shows them keeps its height whoever comes and
  goes. The first client gets a chip in its colour, its name cut at
  `max-w-[8rem]`; the others are one "+N" (`<id>-more`), and the row's
  title names everyone. The row takes the width its header has left
  (`flex-[0_1000_auto]`, `min-w-0`): beside a title it gives way first,
  so the title stays readable however narrow the header is.

  `node`, when given, adds "is typing…" for a client typing in it (with
  `fields`, in one of them) and puts a typing client first. `size: :sm`
  is a 1rem row, for a subsection's heading line.
  """
  attr :id, :string, required: true
  attr :clients, :list, required: true
  attr :node, :string, default: nil
  attr :fields, :list, default: nil
  attr :where, :string, default: "in this step"
  attr :size, :atom, default: :md, values: [:md, :sm]

  def chips(assigns) do
    %{clients: clients, node: node, fields: fields} = assigns
    typing? = fn client -> node != nil and typing_in_node?(client, node, fields) end
    clients = Enum.sort_by(clients, &if(typing?.(&1), do: 0, else: 1))

    assigns =
      assign(assigns,
        first: List.first(clients),
        first_typing?: clients != [] and typing?.(hd(clients)),
        more: length(clients) - 1,
        title:
          Enum.map_join(clients, "; ", fn client ->
            chip_title(client, nil) <> if(typing?.(client), do: ", typing", else: "")
          end) <> " — " <> assigns.where
      )

    ~H"""
    <span
      :if={@first}
      id={@id}
      title={@title}
      data-editing-count={@more + 1}
      class={[
        "flex min-w-0 flex-[0_1000_auto] flex-nowrap items-center gap-1 overflow-hidden",
        if(@size == :sm, do: "h-4", else: "h-5")
      ]}
    >
      <span
        data-editing-client={@first.id}
        data-editing-mode={@first.mode}
        data-editing-typing={@first_typing? && "true"}
        class={[
          "inline-flex min-w-0 max-w-[8rem] items-center gap-1 whitespace-nowrap rounded-full leading-none font-semibold text-white shadow-sm",
          if(@size == :sm, do: "h-4 px-1.5 text-[11px]", else: "h-5 px-2 text-xs"),
          solid(@first.id),
          to_string(@first.mode) == "watch" && "opacity-70"
        ]}
      >
        <.icon name="hero-user" class="w-3 h-3 shrink-0" />
        <span class="truncate">
          {@first.name}<span :if={@first_typing?} class="font-normal">{" is typing…"}</span>
        </span>
      </span>
      <span
        :if={@more > 0}
        id={@id <> "-more"}
        data-editing-more={@more}
        class={[
          "inline-flex shrink-0 items-center whitespace-nowrap rounded-full leading-none font-semibold bg-gray-200 text-gray-700 dark:bg-gray-700 dark:text-gray-200",
          if(@size == :sm, do: "h-4 px-1 text-[11px]", else: "h-5 px-1.5 text-xs")
        ]}
      >
        +{@more}
      </span>
    </span>
    """
  end

  @doc """
  The others in any of `fields` of `node`, or typing in one of them: who
  a subsection holding those fields (an Id & description, an Advanced, a
  plugin's Configuration) shows on its heading line.
  """
  @spec in_fields(map() | nil, String.t() | nil, [String.t()]) :: [map()]
  def in_fields(%{} = collab, node, fields) when is_binary(node) do
    collab.clients
    |> Enum.reject(&(&1.id == collab.me))
    |> Enum.filter(fn client ->
      (client.focus == node and client[:field] in fields) or
        typing_in_node?(client, node, fields)
    end)
  end

  def in_fields(_collab, _node, _fields), do: []

  @doc """
  The card classes for a node others are in: a left bar and (unless
  `ring: false`) a ring in the colour of the first of them; nil when
  nobody else is in it. Both are box shadows: the card's box, and so the
  page around it, keeps its size.
  """
  @spec node_accent(map() | nil, String.t() | nil, keyword()) :: String.t() | nil
  def node_accent(collab, node, opts \\ []) do
    case in_node(collab, node) do
      [client | _] ->
        {bar, ring} = accent(client.id)

        if Keyword.get(opts, :ring, true),
          do: "#{bar} ring-2 #{ring}",
          else: bar

      [] ->
        nil
    end
  end

  @doc """
  On a field: the others in it, a chip each in their colour, and "<name>
  is typing…" for one whose last change to it is under the session's
  `typing_ms` old. Drawn over the page, never in its flow (`class` places
  it in the field's wrapper, which is `relative`; by default at the right
  of the label row), so a chip that comes or goes moves nothing. With
  `overlay`, over content of its own, it lets clicks through. The field
  stays enabled for everyone; the last change wins.
  """
  attr :node, :string, default: nil
  attr :field, :string, required: true
  attr :collab, :map, default: nil
  attr :class, :string, default: "right-0 top-0"
  attr :overlay, :boolean, default: false

  def in_field(assigns) do
    assigns =
      assign(assigns,
        clients: in_field_clients(assigns.collab, assigns.node, assigns.field),
        chip_class: @field_chip
      )

    ~H"""
    <div
      :if={@clients != []}
      id={"editing-in-" <> dom_key(@node, @field)}
      class={[
        "absolute z-10 flex max-w-[70%] flex-nowrap items-center justify-end gap-1 overflow-hidden",
        @overlay && "pointer-events-none",
        @class
      ]}
    >
      <span
        :for={{client, typing?} <- @clients}
        data-editing-client={client.id}
        data-editing-typing={typing? && "true"}
        title={chip_title(client, nil) <> ", in this field"}
        class={@chip_class}
      >
        <span class={["inline-block w-1.5 h-1.5 rounded-full", color(client.id)]} aria-hidden="true"></span>
        {client.name}<span :if={typing?} class="text-gray-500 dark:text-gray-400 italic">{" is typing…"}</span>
      </span>
    </div>
    """
  end

  # The others whose focus is on `node`.
  defp in_node(%{} = collab, node) when is_binary(node),
    do: Enum.filter(collab.clients, &(&1.focus == node and &1.id != collab.me))

  defp in_node(_collab, _node), do: []

  # The others in `{node, field}`, or typing in it, each with whether it
  # is typing there.
  defp in_field_clients(%{} = collab, node, field) when is_binary(node) do
    collab.clients
    |> Enum.reject(&(&1.id == collab.me))
    |> Enum.map(&{&1, typing_in?(&1, node, field)})
    |> Enum.filter(fn {client, typing?} ->
      typing? or (client.focus == node and client[:field] == field)
    end)
  end

  defp in_field_clients(_collab, _node, _field), do: []

  defp typing_in?(client, node, field),
    do: match?(%{node: ^node, field: ^field}, client[:typing])

  # Typing in `node`, in one of `fields` when they are given.
  defp typing_in_node?(client, node, fields) do
    case client[:typing] do
      %{node: ^node, field: field} -> is_nil(fields) or field in fields
      %{node: ^node} -> is_nil(fields)
      _other -> false
    end
  end

  defp chip_title(client, me) do
    who = if client.id == me, do: "You", else: client.name
    kind = if to_string(client.client_kind) == "agent", do: " (an agent)", else: ""
    mode = if to_string(client.mode) == "watch", do: "watching", else: "editing"
    where = if client[:remote], do: ", on another instance", else: ""
    "#{who}#{kind}, #{mode}#{where}"
  end
end
