defmodule AlterneraWeb.RequestLive.Components do
  @moduledoc """
  What the Work list, the start screen and a request's page share (plan 072
  phase 3, `intake-page.html`): which fields go on which tab, what is
  missing, the status pill, people's names, the answer controls of the
  Technical details tab, and the picture of a request's systems.

  A request is an `Alternera.Intakes.Intake`. Each answer is on the tab
  its question's section names (`Intakes.Form.tab/1`): **The request**,
  **Systems and data** (beside the systems, flows and data rows) or
  **Technical details**. On a tab, a long answer is prose and any other a
  row.
  """

  use Phoenix.Component

  import AlterneraWeb.CoreComponents, only: [icon: 1]

  alias Alternera.Intakes.Answers
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.FlowPath
  alias Alternera.Intakes.Form
  alias Alternera.Intakes.Markdown
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Versions
  alias Alternera.Landscape.Avatar
  alias AlterneraWeb.Components.Picture
  alias AlterneraWeb.Components.RecordPage

  @role_labels [
    {"sends", "Sends", "the data comes from it"},
    {"receives", "Receives", "the data goes to it"},
    {"looked_up", "Looked up", "asked for something on the way"},
    {"between", FlowPath.between_label(), "the data passes through it on its way to Alternera"},
    {"other", "Takes part", "in the request some other way"}
  ]

  @doc "The roles a system can play in a request: `{value, label, hint}`."
  def role_options, do: @role_labels

  @doc "A role's label."
  def role_label(role) do
    case List.keyfind(@role_labels, role, 0) do
      {_value, label, _hint} -> label
      nil -> "Takes part"
    end
  end

  @doc "The fields shown now, in the version's order."
  def shown(intake), do: Enum.filter(fields(intake), &Form.visible?(&1, intake.answers))

  @doc "The fields of the request's version."
  def fields(%{intake_type_version: %{fields: fields}}) when is_list(fields), do: fields
  def fields(_intake), do: []

  @doc "The long answers shown now, on every tab."
  def prose_fields(intake), do: Enum.filter(shown(intake), &prose?/1)

  @doc "The long answers on `tab`: its prose."
  def prose_fields(intake, tab), do: Enum.filter(tab_fields(intake, tab), &prose?/1)

  @doc "The other answers on `tab`: its rows."
  def detail_fields(intake, tab), do: Enum.reject(tab_fields(intake, tab), &prose?/1)

  @doc "The answers on `tab`, shown now, in the version's order."
  def tab_fields(intake, tab), do: Enum.filter(shown(intake), &(tab_of(&1) == tab))

  defp prose?(field), do: field["type"] == "long_text"

  @doc "The required fields shown now and not answered, in order."
  def missing(intake) do
    for field <- shown(intake),
        field["required"],
        Map.get(intake.answers, field["key"]) in [nil, "", []],
        do: field
  end

  @doc "`{answered, of}` over the fields shown now."
  def answered(intake) do
    shown = shown(intake)
    done = Enum.count(shown, &(Map.get(intake.answers, &1["key"]) not in [nil, "", []]))
    {done, length(shown)}
  end

  @doc "The tab a field is on: `request`, `systems` or `technical` (`Form.tab/1`)."
  def tab_of(field), do: Form.tab(field)

  @doc "A tab of answers as the page's menu names it."
  def tab_words("request"), do: "What is asked"
  def tab_words("systems"), do: "Systems and data"
  def tab_words("technical"), do: "Technical details"

  @doc """
  The sections holding an answer of `draft` (your draft change, or nil):
  their menu entries carry the draft's pencil. The title and the one-line
  description sit above every section and mark none.
  """
  def drafted_tabs(_intake, draft) when not is_map(draft), do: []

  def drafted_tabs(intake, draft) do
    by_key = Map.new(fields(intake), &{&1["key"], tab_of(&1)})

    draft.values
    |> Map.keys()
    |> Enum.map(fn
      key when key in ["_systems", "_flows", "_data_rows"] -> "systems"
      key when key in ["_title", "_description"] -> nil
      key -> Map.get(by_key, key, "technical")
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @doc """
  A tab's mark: `:done` (a dot in sky) when nothing required on it is
  missing, `:missing` (orange) when something is, nil for a tab without
  questions.
  """
  def tab_mark(intake, "systems") do
    if intake.systems == [] or Enum.any?(missing(intake), &(tab_of(&1) == "systems")),
      do: :missing,
      else: :done
  end

  def tab_mark(intake, tab) when tab in ["request", "technical"] do
    cond do
      tab_fields(intake, tab) == [] -> nil
      Enum.any?(missing(intake), &(tab_of(&1) == tab)) -> :missing
      true -> :done
    end
  end

  def tab_mark(_intake, _tab), do: nil

  @doc "The status pill's colour and words."
  def status_pill(status), do: {Flow.color(status), Flow.label(status)}

  @doc "A request's status pill, built ones naming the version: `Built · version 4`."
  def status_pill(status, built_version),
    do: {Flow.color(status), Flow.label(status, built_version)}

  @doc "A user's name, or the words for nobody."
  def person_name(nil, nobody), do: nobody
  def person_name(user, _nobody), do: Submissions.user_name(user)

  @doc "An answer as text, or nil."
  def answer_text(intake, key) do
    field = Enum.find(fields(intake), &(&1["key"] == key))

    case field && Map.get(intake.answers, key) do
      nil -> nil
      "" -> nil
      value -> Answers.display(field, value)
    end
  end

  @doc "The day of a timestamp, `9 Dec`."
  def day(nil), do: nil
  def day(%DateTime{} = at), do: Calendar.strftime(at, "%-d %b")
  def day(%NaiveDateTime{} = at), do: Calendar.strftime(at, "%-d %b")
  def day(%Date{} = date), do: Calendar.strftime(date, "%-d %b")

  def day(text) when is_binary(text) do
    case Date.from_iso8601(text) do
      {:ok, date} ->
        Calendar.strftime(date, "%-d %b %Y")

      _ ->
        case DateTime.from_iso8601(text) do
          {:ok, at, _offset} -> day(at)
          _ -> text
        end
    end
  end

  @doc "Whether `user` is the request's requester."
  def requester?(%{requester_id: id}, %{id: id}) when is_binary(id), do: true
  def requester?(_intake, _user), do: false

  @doc """
  Whether `user` may change the request's answers: its requester, its
  builder or a tenant admin, in any status (the answers are never locked;
  after the first submit a change goes into the draft change).
  """
  def can_edit?(intake, user, can_admin),
    do: can_admin or requester?(intake, user) or builder_of?(intake, user)

  @doc "Whether `user` is the request's builder."
  def builder_of?(%{assignee_id: id}, %{id: id}) when is_binary(id), do: true
  def builder_of?(_intake, _user), do: false

  # ---- A request that keeps changing ---------------------------------------

  @doc """
  What changed each key of a request, for its marks: key =>
  `%{draft:, in_draft:, was:, coming:, saved:}`. `draft` is the draft
  change's mark on the key (`%{"by", "at"}`) when the reader sees the
  draft, `in_draft` that a draft they do not see touches it, `was` the
  saved value a drafted key had, `coming` the first coming change naming
  the key, `saved` the newest version after the first that changed it.
  """
  def change_marks(request, draft, drafting, versions) do
    saved_versions = Enum.filter(versions.saved, &((&1.number || 0) > 1))

    keys =
      Enum.uniq(
        Map.keys((draft && draft.values) || %{}) ++
          Enum.flat_map(versions.coming, &Map.keys(&1.changes)) ++
          Enum.flat_map(saved_versions, &Map.keys(&1.changes))
      )

    Map.new(keys, fn key ->
      in_draft = draft != nil and Map.has_key?(draft.values, key)

      {key,
       %{
         draft: if(drafting and in_draft, do: Map.get(draft.marks, key, %{})),
         in_draft: in_draft and not drafting,
         was: if(drafting and in_draft, do: Versions.value(request, key)),
         coming: Enum.find(versions.coming, &Map.has_key?(&1.changes, key)),
         saved: Enum.find(saved_versions, &Map.has_key?(&1.changes, key))
       }}
    end)
  end

  @doc "A value of `key` as words: an answer as its field shows it, a part in plain words."
  def value_words(_key, value, _fields, _names) when value in [nil, "", []], do: "Nothing"

  def value_words("_systems", systems, _fields, names) when is_list(systems),
    do: Enum.map_join(systems, ", ", &Map.get(names, &1["id"], "a removed system"))

  def value_words("_flows", flows, _fields, names) when is_list(flows),
    do: Enum.map_join(flows, "; ", &flow_words(&1, names))

  def value_words(key, value, fields, _names) do
    case Enum.find(fields, &(&1["key"] == key)) do
      nil -> Markdown.plain(value)
      field -> Answers.display(field, value)
    end
  end

  # A flow in a change's words: its name, the systems it names in order and
  # whether it is built. Rows of a change carry no roles, so the ends are
  # named as written.
  defp flow_words(flow, names) when is_map(flow) do
    name = fn id -> Map.get(names, id, "a removed system") end

    path =
      [flow["from"], flow["comes_through"], :alternera, flow["goes_through"], flow["to"]]
      |> Enum.map(fn
        :alternera -> "Alternera"
        ids -> ids |> FlowPath.ids() |> Enum.map_join(", ", name)
      end)
      |> Enum.reject(&(&1 == ""))
      |> then(&if(&1 == ["Alternera"], do: "", else: Enum.join(&1, " → ")))

    state = if FlowPath.built?(flow), do: "built", else: nil
    details = Enum.reject([path, state], &(&1 in [nil, ""]))

    if details == [],
      do: flow["name"] || "A flow",
      else: "#{flow["name"] || "A flow"} (#{Enum.join(details, "; ")})"
  end

  defp flow_words(other, _names), do: Markdown.plain(other)

  attr :key, :string, required: true
  attr :marks, :map, required: true
  attr :request, :map, required: true
  attr :fields, :list, default: []
  attr :names, :map, default: %{}
  attr :yes_from, :list, default: [], doc: "the deciders a change to this key asks again"

  @doc """
  The marks under one answer: the saved value struck out and a pencil while
  it sits in the reader's draft change, "In the draft: changed" while it
  sits in someone else's, a hollow dot for a coming change and a filled one
  for the version that last changed it.
  """
  def change_mark(assigns) do
    assigns = assign(assigns, :mark, Map.get(assigns.marks, assigns.key))

    ~H"""
    <%= if @mark do %>
      <span :if={@mark.draft} class="alternera-was">{value_words(@key, @mark.was, @fields, @names)}</span>
      <span :if={@mark.draft} class="alternera-change-mark" data-mark="draft">
        <.icon name="hero-pencil-square-mini" class="alternera-draft-mark" />In the draft · <b>{@mark.draft["by"] || "someone"}</b>{if @mark.draft[
                                                                                                                                         "at"
                                                                                                                                       ],
                                                                                                                                       do:
                                                                                                                                         ", " <>
                                                                                                                                           day(
                                                                                                                                             @mark.draft[
                                                                                                                                               "at"
                                                                                                                                             ]
                                                                                                                                           )}{if @yes_from !=
                                                                                                                                                   [],
                                                                                                                                                 do:
                                                                                                                                                   " · will need #{Enum.join(@yes_from, " and ")}'s yes"}
      </span>
      <span :if={@mark.in_draft} class="alternera-change-mark" data-mark="in-draft">In the draft: changed</span>
      <span :if={@mark.coming} class="alternera-change-mark" data-mark="coming">
        <span class="alternera-change-dot" data-coming></span>Coming {day(@mark.coming.starts_on)}: <b>{value_words(@key, get_in(@mark.coming.changes, [@key, "to"]), @fields, @names)}</b>{if @mark.coming.author_name,
          do: " · #{@mark.coming.author_name}"}{source_words(@mark.coming.source)}
      </span>
      <span :if={@mark.saved && is_nil(@mark.draft)} class="alternera-change-mark" data-mark="saved">
        <span class="alternera-change-dot"></span>Version {@mark.saved.number} · {day(
          @mark.saved.inserted_at
        )} · <b>{@mark.saved.author_name || "someone"}</b>{source_words(@mark.saved.source)}{if not_built?(
                                                                                                  @request,
                                                                                                  @mark.saved.number
                                                                                                ),
                                                                                                do:
                                                                                                  " · not built yet"}
      </span>
    <% end %>
    """
  end

  defp source_words(%{"kind" => "message", "label" => label}) when is_binary(label),
    do: ", from #{label}"

  defp source_words(_source), do: ""

  @doc "Whether version `number` came after what was built from the request."
  def not_built?(%{built_version: built}, number) when is_integer(built), do: number > built
  def not_built?(_request, _number), do: false

  attr :names, :list, required: true
  attr :waits, :list, default: []

  @doc "The pill beside a part the deciders said yes to: who did, and who it waits for."
  def decides_pill(assigns) do
    ~H"""
    <span :for={name <- @names} class="alternera-decides">{name} said yes to this</span>
    <span :for={name <- @waits} class="alternera-decides" data-waits>waits for {name}'s yes</span>
    """
  end

  # ---- Technical details: one control per answer ----------------------------

  attr :field, :map, required: true
  attr :value, :any, default: nil
  attr :options, :list, default: []
  attr :editable, :boolean, default: false

  @doc """
  An answer's control inside the answers form: named `answers[key]`, the
  form saving on change. Read-only, the answer as text (or "Not answered").
  """
  def answer_control(%{editable: false} = assigns) do
    ~H"""
    <span :if={@value not in [nil, "", []]}>{Answers.display(@field, @value)}</span>
    <span :if={@value in [nil, "", []]} class="alternera-page-note">Not answered</span>
    """
  end

  def answer_control(%{field: %{"type" => "yes_no"}} = assigns) do
    ~H"""
    <select
      name={"answers[#{@field["key"]}]"}
      class="alternera-input-sm w-40"
      aria-label={@field["label"]}
    >
      <option value="">Choose</option>
      <option value="true" selected={@value == true}>Yes</option>
      <option value="false" selected={@value == false}>No</option>
    </select>
    """
  end

  def answer_control(%{field: %{"type" => "single_choice"}} = assigns) do
    ~H"""
    <select
      name={"answers[#{@field["key"]}]"}
      class="alternera-input-sm w-56"
      aria-label={@field["label"]}
    >
      <option value="">Choose</option>
      <option :for={option <- @field["options"] || []} value={option} selected={@value == option}>
        {option}
      </option>
    </select>
    """
  end

  def answer_control(%{field: %{"type" => "multiple_choice"}} = assigns) do
    ~H"""
    <span class="flex flex-wrap gap-x-4 gap-y-1">
      <input type="hidden" name={"answers[#{@field["key"]}][]"} value="" />
      <label :for={option <- @field["options"] || []} class="inline-flex items-center gap-1.5">
        <input
          type="checkbox"
          class="alternera-check"
          name={"answers[#{@field["key"]}][]"}
          value={option}
          checked={option in List.wrap(@value)}
        />
        {option}
      </label>
    </span>
    """
  end

  def answer_control(%{field: %{"type" => type}} = assigns)
      when type in ~w(system environment pipeline api_definition) do
    ~H"""
    <select
      name={"answers[#{@field["key"]}]"}
      class="alternera-input-sm w-56"
      aria-label={@field["label"]}
    >
      <option value="">Choose</option>
      <option
        :for={{name, id} <- @options}
        value={id}
        selected={match?(%{"id" => ^id}, @value)}
      >
        {name}
      </option>
    </select>
    """
  end

  def answer_control(assigns) do
    assigns =
      assign(
        assigns,
        :input_type,
        Map.get(
          %{"number" => "number", "date" => "date", "url" => "url"},
          assigns.field["type"],
          "text"
        )
      )

    ~H"""
    <input
      type={@input_type}
      name={"answers[#{@field["key"]}]"}
      value={@value}
      class="alternera-input-sm w-full max-w-md"
      aria-label={@field["label"]}
      phx-debounce="blur"
    />
    """
  end

  # ---- The picture --------------------------------------------------------

  @doc """
  The request's picture for `Picture.landscape/1`, from its systems and
  flows (`Intakes.FlowPath`): on the left the systems that send and any a
  flow names as where it starts, on the right the others and any a flow
  names as where it goes (a system on both sides is drawn on both), and
  the systems in between in a column left of Alternera for the flows that
  come through them and one right of it for the flows that go through
  them. A system in between no flow passes is drawn on the right. With no
  flows, one planned chip, "To be built", from every sender to the rest.
  A flow linked to a pipeline is built, any other planned.

  `systems` are `%{id:, name:, role:}` (and `:system`, the record).
  Returns the columns, `built` and `planned` (how many of each) and
  `label`, the words for the picture's `aria-label`.
  """
  def picture(systems, flows, href, label \\ "The systems and the flows between them") do
    node = fn system ->
      %{
        id: system.id,
        name: system.name,
        badge: RecordPage.initials(system.name),
        picture: system[:system] && Avatar.of(system.system),
        owners: Picture.owners_of(system[:system]),
        sub: role_label(system.role),
        href: href.(system.id),
        planned: true
      }
    end

    ends = Enum.map(flows, &FlowPath.flow_ends(&1, systems))
    named = fn key -> ends |> Enum.flat_map(&List.wrap(Map.get(&1, key))) |> Enum.map(& &1.id) end
    from_ids = MapSet.new(named.(:from))
    to_ids = MapSet.new(named.(:to))
    in_ids = MapSet.new(named.(:comes_through))
    out_ids = MapSet.new(named.(:goes_through))

    left = Enum.filter(systems, &(&1.role == "sends" or MapSet.member?(from_ids, &1.id)))
    middle_in = Enum.filter(systems, &MapSet.member?(in_ids, &1.id))
    middle_out = Enum.filter(systems, &MapSet.member?(out_ids, &1.id))

    passed = MapSet.union(in_ids, out_ids)
    right = Enum.filter(systems, &right_side?(&1, to_ids, passed))

    chips =
      case flows do
        [] ->
          [
            %{
              id: "new",
              name: "To be built",
              planned: true,
              from: systems |> Enum.filter(&(&1.role == "sends")) |> Enum.map(& &1.id),
              to: systems |> Enum.reject(&(&1.role in ["sends", "between"])) |> Enum.map(& &1.id)
            }
          ]

        flows ->
          flows
          |> Enum.zip(ends)
          |> Enum.with_index()
          |> Enum.map(fn {{flow, ends}, i} ->
            %{
              id: "flow-#{i}",
              name: flow["name"],
              planned: not built?(flow),
              from: Enum.map(ends.from, & &1.id),
              to: Enum.map(ends.to, & &1.id),
              comes_through: ends.comes_through && ends.comes_through.id,
              goes_through: ends.goes_through && ends.goes_through.id
            }
          end)
      end

    built = Enum.count(flows, &built?/1)
    planned = length(flows) - built

    %{
      left: Enum.map(left, node),
      middle_in: Enum.map(middle_in, node),
      middle_out: Enum.map(middle_out, node),
      right: Enum.map(right, node),
      flows: chips,
      built: built,
      planned: planned,
      label: label <> ": " <> built_words(built, planned)
    }
  end

  # A system on the right: one a flow goes to, else any that neither
  # sends nor is in between on some flow's way.
  defp right_side?(system, to_ids, passed) do
    cond do
      MapSet.member?(to_ids, system.id) -> true
      system.role == "sends" -> false
      system.role == "between" -> not MapSet.member?(passed, system.id)
      true -> true
    end
  end

  @doc """
  The key of a request's picture: Planned while any flow (or the "To be
  built" chip) waits for its pipeline, Built once any flow has one.
  """
  attr :picture, :map, required: true

  def picture_legend(assigns) do
    ~H"""
    <span :if={@picture.planned > 0 or @picture.built == 0}><i data-planned></i>Planned</span>
    <span :if={@picture.built > 0}><i></i>Built: runs in a pipeline</span>
    """
  end

  defp built_words(0, 0), do: "nothing written down yet, to be built"
  defp built_words(0, planned), do: "#{count(planned, "flow")} planned"
  defp built_words(built, 0), do: "#{count(built, "flow")} built"
  defp built_words(built, planned), do: "#{built} built, #{planned} planned"

  defp count(1, word), do: "1 #{word}"
  defp count(n, word), do: "#{n} #{word}s"

  defdelegate built?(flow), to: FlowPath
  defdelegate flow_ends(flow, systems), to: FlowPath
  defdelegate path_words(flow, systems), to: FlowPath
  defp ids(ids), do: FlowPath.ids(ids)

  # ---- The flow table -----------------------------------------------------

  @doc """
  A request's flows as a table: when each starts, its name with New (not
  built yet) or Built (linked to a pipeline), its path (from, what it
  comes through, Alternera, what it goes through, to) and the pipeline
  that runs it. `editable` makes
  the path and the pipeline selects that send `pick_event` with `field`
  ("<index>:<key>") and `value`, and adds a remove button sending
  `remove_event` with `index`. `systems` are the request's
  (`%{id:, name:, role:}`), `pipelines` `{id, name}`.
  """
  attr :id, :string, required: true
  attr :row_id, :string, required: true, doc: "each row's id, before its index"
  attr :flows, :list, required: true
  attr :systems, :list, required: true
  attr :pipelines, :list, required: true
  attr :editable, :boolean, default: true
  attr :pick_event, :string, required: true
  attr :remove_event, :string, required: true
  attr :empty, :string, default: "No flows yet."

  def flow_table(assigns) do
    assigns =
      assign(assigns,
        starts: ends_options(assigns.systems, "sends"),
        between: Enum.filter(assigns.systems, &(&1.role == "between")),
        goes: ends_options(assigns.systems, nil),
        pipeline_names: Map.new(assigns.pipelines)
      )

    ~H"""
    <div class="alternera-card" style="overflow-x:auto">
      <table class="alternera-table" id={@id}>
        <thead>
          <tr>
            <th>Starts when</th><th>Flow</th><th>What it does and calls</th><th :if={!@editable}>
              Pipeline
            </th><th :if={@editable}></th>
          </tr>
        </thead>
        <tbody :if={@flows == []}>
          <tr>
            <td colspan="5" class="alternera-page-note">{@empty}</td>
          </tr>
        </tbody>
        <%!-- One tbody per flow: its row, then (when editable) its path
             across the whole width, so the selects wrap on one or two
             lines instead of a stack in the Flow column. --%>
        <tbody
          :for={{flow, index} <- Enum.with_index(@flows)}
          class="divide-y-0 border-t border-gray-200 dark:border-gray-700"
        >
          <% ends = flow_ends(flow, @systems) %>
          <tr id={"#{@row_id}-#{index}"}>
            <td>{flow["starts_when"]}</td>
            <td>
              <strong>{flow["name"]}</strong>
              <span :if={!built?(flow)} class="alternera-pill alternera-pill-blue">New</span>
              <span :if={built?(flow)} class="alternera-pill alternera-pill-sky">Built</span>
              <div :if={!@editable} class="alternera-page-note" id={"#{@row_id}-#{index}-path"}>
                {path_words(flow, @systems)}
              </div>
              <.flow_off :if={!@editable} id={"#{@row_id}-#{index}-off"} off={ends.off} />
            </td>
            <td>{flow["does"]}</td>
            <td :if={!@editable}>{pipeline_words(flow, @pipeline_names)}</td>
            <td :if={@editable} class="text-right">
              <button
                type="button"
                class="alternera-icon-btn"
                aria-label={"Remove the flow #{flow["name"]}"}
                phx-click={@remove_event}
                phx-value-index={index}
              >
                <.icon name="hero-x-mark" class="h-4 w-4" />
              </button>
            </td>
          </tr>
          <tr :if={@editable} id={"#{@row_id}-#{index}-route"}>
            <td colspan="4" class="pt-0">
              <div class="flex flex-wrap items-center gap-1" id={"#{@row_id}-#{index}-path"}>
                <.flow_pick
                  id={"#{@row_id}-#{index}-from"}
                  event={@pick_event}
                  field={"#{index}:from"}
                  label={"Where #{flow["name"]} starts"}
                  value={ids_value(flow["from"])}
                  none="Every sender"
                  options={@starts}
                />
                <%= if @between != [] or ends.comes_through do %>
                  <span aria-hidden="true">→</span>
                  <.flow_pick
                    id={"#{@row_id}-#{index}-comes"}
                    event={@pick_event}
                    field={"#{index}:comes_through"}
                    label={"What #{flow["name"]} comes through on its way in"}
                    value={ids_value(flow["comes_through"])}
                    none="Comes in straight"
                    options={@between}
                    alternera={false}
                  />
                <% end %>
                <span aria-hidden="true">→ Alternera →</span>
                <%= if @between != [] or ends.goes_through do %>
                  <.flow_pick
                    id={"#{@row_id}-#{index}-goes"}
                    event={@pick_event}
                    field={"#{index}:goes_through"}
                    label={"What #{flow["name"]} goes through on its way out"}
                    value={ids_value(flow["goes_through"])}
                    none="Goes out straight"
                    options={@between}
                    alternera={false}
                  />
                  <span aria-hidden="true">→</span>
                <% end %>
                <.flow_pick
                  id={"#{@row_id}-#{index}-to"}
                  event={@pick_event}
                  field={"#{index}:to"}
                  label={"Where #{flow["name"]} goes"}
                  value={ids_value(flow["to"])}
                  none="Every system it reaches"
                  options={@goes}
                />
              </div>
              <.flow_off id={"#{@row_id}-#{index}-off"} off={ends.off} />
              <div class="flex flex-wrap items-center gap-2 mt-1">
                <span class="alternera-page-note">Pipeline</span>
                <form
                  id={"#{@row_id}-#{index}-pipeline"}
                  phx-change={@pick_event}
                >
                  <input type="hidden" name="field" value={"#{index}:pipeline_id"} />
                  <select
                    name="value"
                    class="alternera-input-xs max-w-48"
                    aria-label={"The pipeline that runs #{flow["name"]}"}
                  >
                    <option value="">Not built yet</option>
                    <option
                      :if={built?(flow) and not Map.has_key?(@pipeline_names, flow["pipeline_id"])}
                      value={flow["pipeline_id"]}
                      selected
                    >
                      A pipeline you cannot see
                    </option>
                    <option
                      :for={{id, name} <- @pipelines}
                      value={id}
                      selected={id == flow["pipeline_id"]}
                    >
                      {name}
                    </option>
                  </select>
                </form>
              </div>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  # Why a flow's lines are not drawn, one sentence each.
  attr :id, :string, required: true
  attr :off, :list, required: true

  defp flow_off(assigns) do
    ~H"""
    <div :if={@off != []} id={@id}>
      <p :for={off <- @off} class="alternera-page-note">
        <.icon name="hero-exclamation-triangle" class="h-3.5 w-3.5 text-orange-600" />
        Not drawn: it {off}.
      </p>
    </div>
    """
  end

  defp pipeline_words(flow, names) do
    cond do
      not built?(flow) -> "Not built yet"
      name = names[flow["pipeline_id"]] -> name
      true -> "A pipeline you cannot see"
    end
  end

  # A flow's end as one select value: "" left out (every system), "none"
  # an empty list (Alternera itself), else the ids joined by commas.
  defp ids_value([]), do: "none"
  defp ids_value(ids), do: Enum.join(ids(ids), ",")

  # The systems a flow can start at (`first` = "sends") or go to: every
  # system but the ones in between, those of the side's own part first.
  defp ends_options(systems, first) do
    {own, rest} =
      systems
      |> Enum.reject(&(&1.role == "between"))
      |> Enum.split_with(fn system ->
        if first, do: system.role == first, else: system.role != "sends"
      end)

    own ++ rest
  end

  # One part of a flow's path as a select: `none` (the key left out),
  # Alternera itself (an empty list, for `from` and `to`), the systems that
  # fit, and, when the flow names others (several, or ones that do not
  # fit), them as they are, so the select shows what is stored.
  attr :id, :string, required: true
  attr :event, :string, required: true
  attr :field, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :none, :string, required: true
  attr :options, :list, required: true
  attr :alternera, :boolean, default: true, doc: "offers Alternera itself"

  defp flow_pick(assigns) do
    assigns =
      assign(assigns,
        stored?:
          assigns.value not in ["", "none"] and
            not Enum.any?(assigns.options, &(&1.id == assigns.value))
      )

    ~H"""
    <form id={@id} phx-change={@event} class="inline">
      <input type="hidden" name="field" value={@field} />
      <select name="value" class="alternera-input-xs max-w-44" aria-label={@label}>
        <option value="">{@none}</option>
        <option :if={@alternera} value="none" selected={@value == "none"}>Alternera itself</option>
        <option :if={@stored?} value={@value} selected>
          {stored_words(@value, @options)}
        </option>
        <option :for={system <- @options} value={system.id} selected={system.id == @value}>
          {system.name}
        </option>
      </select>
    </form>
    """
  end

  defp stored_words(value, options) do
    names = Map.new(options, &{&1.id, &1.name})
    ids = String.split(value, ",")

    case Enum.map(ids, &names[&1]) |> Enum.reject(&is_nil/1) do
      [] -> "As written (#{length(ids)})"
      found when length(found) == length(ids) -> Enum.join(found, ", ")
      found -> Enum.join(found, ", ") <> " and #{length(ids) - length(found)} more"
    end
  end

  @doc """
  The form that adds a flow: when it starts, its name, what it does, where
  it starts and goes (or Alternera itself), what it comes through and goes
  through (systems in between) and, when it is built already, its
  pipeline.
  """
  attr :id, :string, required: true
  attr :event, :string, required: true
  attr :button_id, :string, required: true
  attr :systems, :list, required: true
  attr :pipelines, :list, required: true

  def add_flow_form(assigns) do
    assigns =
      assign(assigns,
        starts: ends_options(assigns.systems, "sends"),
        between: Enum.filter(assigns.systems, &(&1.role == "between")),
        goes: ends_options(assigns.systems, nil)
      )

    ~H"""
    <form id={@id} phx-submit={@event} class="alternera-page-add flex flex-wrap items-center gap-2">
      <input
        name="flow[starts_when]"
        class="alternera-input-sm w-56"
        placeholder="Starts when…"
        aria-label="Starts when"
      />
      <input
        name="flow[name]"
        class="alternera-input-sm w-40"
        placeholder="Flow name"
        aria-label="Flow name"
      />
      <input
        name="flow[does]"
        class="alternera-input-sm grow"
        placeholder="What it does and calls"
        aria-label="What it does"
      />
      <div class="flex flex-wrap items-center gap-2 w-full">
        <select name="flow[from]" class="alternera-input-sm w-44" aria-label="Where it starts">
          <option value="">From every sender</option>
          <option value="none">From Alternera itself</option>
          <option :for={system <- @starts} value={system.id}>From {system.name}</option>
        </select>
        <select
          :if={@between != []}
          name="flow[comes_through]"
          class="alternera-input-sm w-48"
          aria-label="What it comes through on its way in"
        >
          <option value="">Comes in straight</option>
          <option :for={system <- @between} value={system.id}>In through {system.name}</option>
        </select>
        <select
          :if={@between != []}
          name="flow[goes_through]"
          class="alternera-input-sm w-48"
          aria-label="What it goes through on its way out"
        >
          <option value="">Goes out straight</option>
          <option :for={system <- @between} value={system.id}>Out through {system.name}</option>
        </select>
        <select name="flow[to]" class="alternera-input-sm w-44" aria-label="Where it goes">
          <option value="">To every system it reaches</option>
          <option value="none">Ends in Alternera</option>
          <option :for={system <- @goes} value={system.id}>To {system.name}</option>
        </select>
        <select
          name="flow[pipeline_id]"
          class="alternera-input-sm w-48"
          aria-label="The pipeline that runs it"
        >
          <option value="">Not built yet</option>
          <option :for={{id, name} <- @pipelines} value={id}>Built: {name}</option>
        </select>
        <button
          type="submit"
          id={@button_id}
          class="alternera-btn alternera-btn-secondary alternera-btn-sm"
        >
          Add a flow
        </button>
      </div>
    </form>
    """
  end

  @doc """
  A list of requests for another record's page (a system's, a person's):
  title and type, status, who asked, when.
  """
  attr :id, :string, required: true
  attr :requests, :list, required: true
  attr :tenant_query, :map, required: true
  attr :empty, :string, default: "No requests yet."

  def requests_table(assigns) do
    ~H"""
    <p :if={@requests == []} class="alternera-page-note" id={"#{@id}-empty"}>{@empty}</p>
    <div :if={@requests != []} class="alternera-card" style="overflow-x:auto">
      <table class="alternera-table" id={@id}>
        <thead>
          <tr>
            <th>Request</th><th>Status</th><th>Requested by</th><th>Started</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={request <- @requests} id={"#{@id}-#{request.id}"}>
            <td>
              <.link
                class="alternera-row-link"
                navigate={
                  AlterneraWeb.SystemsLive.Components.href(@tenant_query, "/requests/#{request.id}")
                }
              >
                {request.title}
              </.link>
              <small class="block alternera-page-note">{request.intake_type.name}</small>
            </td>
            <td>
              <% {colour, words} = status_pill(request.status) %>
              <span class={"alternera-pill alternera-pill-#{colour}"}>{words}</span>
            </td>
            <td>{person_name(request.requester, "Unknown")}</td>
            <td>{day(request.inserted_at)}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end
end
