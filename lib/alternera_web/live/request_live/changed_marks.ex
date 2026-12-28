defmodule AlterneraWeb.RequestLive.ChangedMarks do
  @moduledoc """
  What someone else just changed on an open request page: the pill at the
  part it changed ("The assistant changed"), as the pipeline editor marks a
  step (`PipelinesLive.EditingPresence`), and a mark at the part's entry in
  the menu while another section is open.

  The page keeps the marks as a map of part to mark. There is one per part,
  however often it changes, and the last who changed it is named. A mark
  counts down only while its part is on screen (`shown/2`): one on another
  section waits until that section is opened. `Show` holds the timers.

  Nothing is marked for the person who made the change by hand, on this page
  or another of theirs, nor for what no one did (a worker). What their
  assistant did is marked.
  """

  use Phoenix.Component

  alias Alternera.Intakes.Form
  alias AlterneraWeb.PipelinesLive.EditingPresence

  # How long a mark stays, as the pipeline editor's pulse; the pill fades
  # over the last of it (`.request-changed` in app.css).
  @shown_ms 15_000

  # Each part: its section (nil for what is drawn above them all) and what
  # it is called when it is read out.
  @parts %{
    analysis: {"plan", "the analysis"},
    plan: {"plan", "the plan"},
    estimate: {"plan", "the estimate"},
    checks: {"check", "the checks"},
    tasks: {"work", "the tasks"},
    drafts: {"draft", "the pipeline drafts"},
    scenarios: {"features", "the scenarios"},
    tests: {"features", "the tests"},
    systems: {"systems", "the systems"},
    flows: {"systems", "the flows"},
    data_rows: {"systems", "the data that moves"},
    links: {"result", "what was built"},
    messages: {"conversation", "the conversation"},
    documents: {"documents", "the documents"},
    status: {nil, "the status"},
    title: {nil, "the title"},
    people: {nil, "the people"},
    handover: {nil, "the message to the requester"}
  }

  @type mark :: %{
          by: String.t(),
          robot?: boolean(),
          tab: String.t() | nil,
          ref: reference() | nil
        }
  @type marks :: %{optional(term()) => mark()}

  @doc "How long a mark stays once its part is on screen, in ms."
  def shown_ms, do: @shown_ms

  @doc """
  `marks` with those of a change of `parts`, and the parts that got one.
  `reader` is the page's user, `fields` the request type's questions.
  """
  @spec put(marks(), [term()], Alternera.Changes.Meta.t(), map(), [map()]) :: {marks(), [term()]}
  def put(marks, parts, meta, reader, fields) do
    if own?(meta, reader) do
      {marks, []}
    else
      new =
        for part <- parts,
            {tab, _said} <- [place(part, fields)],
            into: %{},
            do:
              {part,
               %{by: by(meta), robot?: meta.via in [:assistant, :api_key], tab: tab, ref: nil}}

      {Map.merge(marks, new), Map.keys(new)}
    end
  end

  @doc """
  `marks` with a countdown begun for each one on screen while `tab` is open:
  the new marks and the `{part, ref}` to take away after `shown_ms/0`.
  """
  @spec shown(marks(), String.t()) :: {marks(), [{term(), reference()}]}
  def shown(marks, tab) do
    begun = for {part, %{ref: nil, tab: at}} <- marks, at in [nil, tab], do: {part, make_ref()}
    {Enum.reduce(begun, marks, fn {part, ref}, acc -> put_in(acc[part].ref, ref) end), begun}
  end

  @doc "`marks` without the one whose countdown `ref` is; a newer one of the part stays."
  @spec over(marks(), term(), reference()) :: marks()
  def over(marks, part, ref) do
    case marks do
      %{^part => %{ref: ^ref}} -> Map.delete(marks, part)
      _newer -> marks
    end
  end

  @doc """
  Who changed something on `tab`, not open now nor since the change, for its
  entry in the menu; else nil. A mark that counts down has been on screen.
  """
  @spec elsewhere(marks(), String.t(), String.t()) :: String.t() | nil
  def elsewhere(_marks, tab, tab), do: nil

  def elsewhere(marks, tab, _open) do
    case for {_part, %{tab: ^tab, ref: nil, by: by}} <- marks, uniq: true, do: by do
      [] -> nil
      names -> Enum.join(names, " and ")
    end
  end

  @doc "The sentence read out for `parts` that just changed; \"\" for none."
  @spec sentence(marks(), [term()], [map()]) :: String.t()
  def sentence(marks, parts, fields) do
    parts
    |> Enum.filter(&Map.has_key?(marks, &1))
    |> Enum.group_by(&marks[&1].by, &elem(place(&1, fields), 1))
    |> Enum.map_join(" ", fn {by, said} ->
      "#{by} changed #{said |> Enum.uniq() |> Enum.sort() |> listed()}."
    end)
  end

  defp listed([one]), do: one
  defp listed(many), do: Enum.join(Enum.drop(many, -1), ", ") <> " and " <> List.last(many)

  # The history follows every change and has no mark of its own.
  defp place({:answer, key}, fields) do
    case Enum.find(fields, &(&1["key"] == key)) do
      nil -> nil
      field -> {Form.tab(field), "“#{field["label"]}”"}
    end
  end

  defp place(part, _fields), do: Map.get(@parts, part)

  defp own?(%{via: :system}, _reader), do: true
  defp own?(%{via: :user, actor_id: id}, %{id: id}), do: true
  defp own?(_meta, _reader), do: false

  defp by(%{via: :assistant}), do: "The assistant"
  defp by(%{actor_name: name}), do: name || "Someone"

  attr :marks, :map, required: true
  attr :parts, :list, required: true, doc: "the parts drawn here"
  attr :id, :string, required: true
  attr :class, :any, default: nil
  slot :inner_block, required: true

  @doc """
  The place of `parts` on the page: while one of them has a mark, a glow
  around it and the pill over its top right corner. Neither takes room, so
  nothing moves when they come and go.
  """
  def changed_part(assigns) do
    assigns = assign(assigns, :mark, Enum.find_value(assigns.parts, &assigns.marks[&1]))

    ~H"""
    <div
      id={@id}
      class={["relative", @class, @mark && "editing-agent-pulse"]}
      data-changed-by={@mark && @mark.by}
    >
      {render_slot(@inner_block)}
      <.pill :if={@mark} id={"#{@id}-pill"} mark={@mark} class="absolute -top-4 right-4 z-10" />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :mark, :map, required: true
  attr :class, :any, default: nil

  @doc "The pill alone: who changed it. Read out by the page's own live region."
  def pill(assigns) do
    ~H"""
    <span
      id={"#{@id}-#{:erlang.phash2(@mark.ref)}"}
      data-changed-pill
      aria-hidden="true"
      title={"#{@mark.by} changed this"}
      class={[
        "request-changed pointer-events-none inline-flex h-5 max-w-full items-center gap-1 whitespace-nowrap rounded-full px-2 text-xs font-semibold leading-none text-white shadow-sm",
        EditingPresence.name_solid_color(@mark.by),
        @class
      ]}
    >
      <EditingPresence.robot :if={@mark.robot?} />
      <span class="min-w-0 max-w-[12rem] truncate">{@mark.by}</span>
      <span class="shrink-0 font-normal">changed</span>
    </span>
    """
  end
end
