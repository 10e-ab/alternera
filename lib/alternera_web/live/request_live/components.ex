defmodule AlterneraWeb.RequestLive.Components do
  @moduledoc """
  What the Work list, the start screen and a request's page share (plan 072
  phase 3, `intake-page.html`): which fields go on which tab, what is
  missing, the status pill, people's names, the answer controls of the
  Technical details tab, and the picture of a request's systems.

  A request is an `Alternera.Intakes.Intake`. Each answer is on the tab
  its question's section names (`Intakes.Form.tab/1`): **The request**,
  **Landscape** (beside the systems, flows and data rows) or
  **Technical details**. On a tab, a long answer is prose and any other a
  row.
  """

  use Phoenix.Component

  import AlterneraWeb.Components.ItemLink, only: [item_link: 1]
  import AlterneraWeb.CoreComponents, only: [icon: 1]
  import Alternera.Plugin.Editor.SuggestInput, only: [suggest_input: 1]
  import AlterneraWeb.AlterneraButton, only: [alternera_button: 1]

  import AlterneraWeb.AlterneraCoreComponents,
    only: [alternera_badge: 1, alternera_modal: 1, alternera_detail_list: 1]

  import AlterneraWeb.Components.Avatar, only: [alternera_avatar: 1]
  import AlterneraWeb.Components.Callout, only: [callout: 1]
  import AlterneraWeb.Components.Disclosure, only: [disclosure_chevron: 1]
  import AlterneraWeb.Components.InputField, only: [input: 1]

  require Logger

  alias Alternera.Intakes.Answers
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.FlowPath
  alias Alternera.Intakes.FlowStates
  alias Alternera.Intakes.Form
  alias Alternera.Intakes.Markdown
  alias Alternera.Intakes.Submissions
  alias Alternera.Landscape.Avatar
  alias Alternera.Landscape.FlowPath, as: LandscapePath
  alias AlterneraWeb.Components.Picture
  alias AlterneraWeb.Components.RecordPage
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.RequestLive.SpecMarks
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents
  alias Phoenix.LiveView.JS

  @role_labels [
    {"sends", "Sends", "the data comes from it"},
    {"receives", "Receives", "the data goes to it"},
    {"sends_receives", "Sends and receives", "the data comes from it and goes back to it"},
    {"looked_up", "Looked up", "asked for something on the way"},
    {"between", FlowPath.between_label(), "the data passes through it on its way to Alternera"},
    {"other", "Takes part", "in the request some other way"}
  ]

  @doc "The roles a system can play in a request: `{value, label, hint}`."
  def role_options, do: @role_labels

  @doc "The same roles, the last one's hint naming what holds the systems (a spec)."
  def role_options(owner) do
    Enum.map(@role_labels, fn
      {"other", label, _hint} -> {"other", label, "in the #{owner} some other way"}
      role -> role
    end)
  end

  @doc "A role's label."
  def role_label(role) do
    case List.keyfind(@role_labels, role, 0) do
      {_value, label, _hint} -> label
      nil -> "Takes part"
    end
  end

  @doc """
  Whether a page's system (`RequestLive.Show.request_systems/3`, or a
  spec's) has been deleted since it was put there. A spec's link says so
  itself (`:exists?`), and that is believed whatever the registry holds:
  its record is also missing when the registry could not be read. A
  request's system has no such word, so a missing record (`:system`) says
  it.
  """
  def removed_system?(%{exists?: exists?}), do: not exists?
  def removed_system?(system), do: is_nil(system[:system])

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
  def tab_words("systems"), do: "Landscape"
  def tab_words("technical"), do: "Technical details"

  @doc """
  A tab's mark: `:missing` (a hollow orange ring) when something required
  on it is missing, else nil. A complete tab has no mark, so the menu stays
  quiet once a request is filled in and only a gap stands out.
  """
  def tab_mark(intake, "systems") do
    if intake.systems == [] or Enum.any?(missing(intake), &(tab_of(&1) == "systems")),
      do: :missing
  end

  def tab_mark(intake, tab) when tab in ["request", "technical"] do
    if Enum.any?(missing(intake), &(tab_of(&1) == tab)), do: :missing
  end

  def tab_mark(_intake, _tab), do: nil

  @doc "When a pipeline revision was saved, in the reader's time zone: \"23 Dec 12:37\"."
  def saved_words(at, zone) do
    local =
      case DateTime.shift_zone(at, zone) do
        {:ok, local} ->
          local

        {:error, error} ->
          Logger.warning("Requests: time zone #{inspect(zone)} not usable: #{inspect(error)}")
          at
      end

    Calendar.strftime(local, "%-d %b %H:%M")
  end

  @doc "The status pill's colour and words."
  def status_pill(status), do: {Flow.color(status), Flow.label(status)}

  attr :groups, :list, required: true, doc: "`Work.PipelineChanges.for_request/4`"
  attr :built, :boolean, required: true, doc: "whether the request was ever built"
  attr :zone, :string, required: true, doc: "the reader's time zone"

  @doc """
  The pipeline revisions saved for the request's tasks, grouped by the
  build they went into (newest first; those after the latest build on
  top): each pipeline's range, the task it was made for, and Compare,
  which opens the pipeline's History comparing the two revisions.
  """
  def pipeline_work(assigns) do
    ~H"""
    <div class="alternera-card" style="overflow-x:auto" id="request-pipeline-work">
      <AlterneraWeb.Components.RecordPage.card_head
        title="Pipeline changes"
        sub="The pipeline revisions saved for this request's tasks, by the version they went into."
      />
      <p :if={@groups == []} class="alternera-page-note p-4" id="request-pipeline-work-empty">
        None yet. A pipeline saved while one of the request's tasks is working is listed here.
      </p>
      <table :if={@groups != []} class="alternera-table" id="request-pipeline-work-table">
        <thead>
          <tr>
            <th>Pipeline</th><th>Revisions</th><th>Saved</th><th>For task</th><th></th>
          </tr>
        </thead>
        <%= for group <- @groups do %>
          <tbody id={"request-pipeline-work-#{group.build || "coming"}"}>
            <tr>
              <th colspan="5" class="alternera-pipeline-work-group">
                <%= cond do %>
                  <% group.build -> %>
                    Version {group.build}
                  <% @built -> %>
                    Since the last build
                  <% true -> %>
                    Not built yet
                <% end %>
              </th>
            </tr>
            <tr
              :for={range <- group.ranges}
              id={"request-pipeline-work-#{group.build || "coming"}-#{range.task_id}-#{range.pipeline_id}"}
            >
              <td>
                <.item_link
                  :if={range.pipeline}
                  class="alternera-open-link"
                  item={FlowComponents.workbench_key(range.pipeline_id)}
                  title="Open the pipeline as it is now"
                >{range.pipeline.name}</.item_link>
                <span :if={is_nil(range.pipeline)}>A pipeline you cannot see</span>
              </td>
              <td class="tabular-nums whitespace-nowrap">
                {if range.from == 0,
                  do: "Created · 1 → #{range.to}",
                  else: "#{range.from} → #{range.to}"}
              </td>
              <td
                class="tabular-nums whitespace-nowrap"
                title="When the newest of these revisions was saved"
              >
                {saved_words(range.saved_at, @zone)}
              </td>
              <td>
                <.link
                  :if={range.task}
                  class="alternera-row-link"
                  patch={"?tab=work&task=#{range.task_id}"}
                >{range.task.title}</.link>
              </td>
              <td class="text-right">
                <.item_link
                  :if={range.pipeline}
                  class="alternera-btn alternera-btn-secondary alternera-btn-xs"
                  item={
                    if range.from > 0,
                      do: "pipeline-flow:#{range.pipeline_id}?compare=#{range.from},#{range.to}",
                      else: FlowComponents.workbench_key(range.pipeline_id, nil, tab: :history)
                  }
                >
                  {if range.from > 0, do: "Compare", else: "Open"}
                </.item_link>
              </td>
            </tr>
          </tbody>
        <% end %>
      </table>
    </div>
    """
  end

  @doc "A request's status pill, built ones naming the version: `Built · version 4`."
  def status_pill(status, build_number),
    do: {Flow.color(status), Flow.label(status, build_number)}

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
  builder, a tenant admin or a developer (`can_build`), in any status (the
  answers are never locked;
  after the first submit each change is written at once and kept in its
  history).
  """
  def can_edit?(intake, user, can_build),
    do: can_build or requester?(intake, user) or builder_of?(intake, user)

  @doc "Whether `user` is the request's builder."
  def builder_of?(%{assignee_id: id}, %{id: id}) when is_binary(id), do: true
  def builder_of?(_intake, _user), do: false

  # ---- A request that keeps changing ---------------------------------------

  @doc """
  What changed each key of a request, for its marks: key =>
  `%{coming:, saved:}`: `coming` the first coming change naming the key,
  `saved` the newest change after the first submit that changed it.
  """
  def change_marks(versions) do
    saved_versions = Enum.filter(versions.saved, &((&1.number || 0) > 1))

    keys =
      Enum.uniq(
        Enum.flat_map(versions.coming, &Map.keys(&1.changes)) ++
          Enum.flat_map(saved_versions, &Map.keys(&1.changes))
      )

    Map.new(keys, fn key ->
      {key,
       %{
         coming: Enum.find(versions.coming, &Map.has_key?(&1.changes, key)),
         saved: Enum.find(saved_versions, &Map.has_key?(&1.changes, key))
       }}
    end)
  end

  @doc "A value of `key` as words: an answer as its field shows it, a part in plain words."
  def value_words("_estimate_wanted", value, _fields, _names),
    do: if(value == true, do: "Asked for", else: "Not asked for")

  def value_words(_key, value, _fields, _names) when value in [nil, "", []], do: "Nothing"

  def value_words("_systems", systems, _fields, names) when is_list(systems),
    do: Enum.map_join(systems, ", ", &Map.get(names, &1["id"], "a removed system"))

  def value_words("_flows", flows, _fields, names) when is_list(flows),
    do: Enum.map_join(flows, "; ", &flow_words(&1, names))

  def value_words("_scenario_changes", rows, _fields, _names) when is_list(rows),
    do: Enum.map_join(rows, "; ", &scenario_words/1)

  def value_words(key, value, fields, _names) do
    case Enum.find(fields, &(&1["key"] == key)) do
      nil -> Markdown.plain(value)
      field -> Answers.display(field, value)
    end
  end

  # A scenario change in a change's words: its kind, its sentence and the
  # feature it sits under.
  defp scenario_words(%{"kind" => kind, "text" => text} = row) do
    under = if row["feature"], do: " (under #{row["feature"]})", else: ""
    "#{String.capitalize(to_string(kind))}: #{text}#{under}"
  end

  defp scenario_words(other), do: Markdown.plain(other)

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

    state = if FlowPath.named?(flow), do: "pipeline named", else: nil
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
  The marks under one answer: a hollow dot for a coming change, and a
  filled one for the change that last changed it since the first submit,
  with "not built yet" when that came after the build.
  """
  def change_mark(assigns) do
    assigns = assign(assigns, :mark, Map.get(assigns.marks, assigns.key))

    ~H"""
    <%= if @mark do %>
      <span :if={@mark.coming} class="alternera-change-mark" data-mark="coming">
        <span class="alternera-change-dot" data-coming></span>Coming {day(@mark.coming.starts_on)}: <b>{value_words(@key, get_in(@mark.coming.changes, [@key, "to"]), @fields, @names)}</b>{if @mark.coming.author_name,
          do: " · #{@mark.coming.author_name}"}{source_words(@mark.coming.source)}
      </span>
      <span :if={@mark.saved} class="alternera-change-mark" data-mark="saved">
        <span class="alternera-change-dot"></span>Changed {day(
          @mark.saved.applied_at || @mark.saved.inserted_at
        )} · <b>{@mark.saved.author_name || "someone"}</b>{source_words(@mark.saved.source)}{if not_built?(
                                                                                                  @request,
                                                                                                  @mark.saved.number
                                                                                                ),
                                                                                                do:
                                                                                                  " · not built yet"}{if @yes_from !=
                                                                                                                           [] and
                                                                                                                           @mark.saved.decision_keys !=
                                                                                                                             [],
                                                                                                                         do:
                                                                                                                           " · asks #{Enum.join(@yes_from, " and ")} again"}
      </span>
    <% end %>
    """
  end

  defp source_words(%{"kind" => "message", "label" => label}) when is_binary(label),
    do: ", from #{label}"

  defp source_words(_source), do: ""

  @doc "Whether revision `number` came after what was built from the request."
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
  A flow that names a pipeline is drawn as running, any other planned; whether
  the pipeline works is the flow table's to say (`Intakes.FlowStates`).

  `systems` are `%{id:, name:, role:}` (and `:system`, the record).
  Returns the columns, `named` and `planned` (how many of each) and
  `label`, the words for the picture's `aria-label`.
  """
  def picture(systems, flows, href, label \\ "The systems and the flows between them") do
    node = fn side, system ->
      %{
        id: system.id,
        name: system.name,
        badge: RecordPage.initials(system.name),
        picture: system[:system] && Avatar.of(system.system),
        owners: Picture.owners_of(system[:system]),
        sub: side_label(system.role, side),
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

    left = Enum.filter(systems, &(FlowPath.sends?(&1.role) or MapSet.member?(from_ids, &1.id)))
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
              from: systems |> Enum.filter(&FlowPath.sends?(&1.role)) |> Enum.map(& &1.id),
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
              planned: not named?(flow),
              from: Enum.map(ends.from, & &1.id),
              to: Enum.map(ends.to, & &1.id),
              comes_through: ends.comes_through && ends.comes_through.id,
              goes_through: ends.goes_through && ends.goes_through.id
            }
          end)
      end

    named = Enum.count(flows, &named?/1)
    planned = length(flows) - named

    %{
      left: Enum.map(left, &node.(:left, &1)),
      middle_in: Enum.map(middle_in, &node.(:middle, &1)),
      middle_out: Enum.map(middle_out, &node.(:middle, &1)),
      right: Enum.map(right, &node.(:right, &1)),
      flows: chips,
      named: named,
      planned: planned,
      label: label <> ": " <> named_words(named, planned)
    }
  end

  @doc """
  A request's picture (`picture/4`) as Mermaid flowchart text, for the
  picture card's Mermaid button: every system once (one that sends and
  receives is drawn on both sides, but is one node), the systems in
  between with them, and the flows with their passages through them.
  """
  def picture_mermaid(picture) do
    nodes =
      (picture.left ++ picture.middle_in ++ picture.middle_out ++ picture.right)
      |> Enum.uniq_by(& &1.id)
      |> Enum.map(&{&1.id, &1.name})

    Picture.mermaid(nodes, picture.flows)
  end

  # A box's subtitle: its role, except that a system that sends and
  # receives is drawn on both sides and says on each the part it plays
  # there, Sends on the left and Receives on the right.
  defp side_label("sends_receives", :left), do: role_label("sends")
  defp side_label("sends_receives", :right), do: role_label("receives")
  defp side_label(role, _side), do: role_label(role)

  # A system on the right: one a flow goes to, else any that neither
  # sends alone nor is in between on some flow's way (one that sends and
  # receives is on both sides).
  defp right_side?(system, to_ids, passed) do
    cond do
      MapSet.member?(to_ids, system.id) -> true
      system.role == "sends" -> false
      system.role == "between" -> not MapSet.member?(passed, system.id)
      true -> true
    end
  end

  @doc """
  What a click on a request's picture selected, as the Systems map does:
  `nil` with nothing selected (or a selection no longer drawn), else
  `%{kind: :system, system:, flows:}` (the system and the flows that start
  at it, end at it or pass through it, each `{index, flow}`) or
  `%{kind: :flow, index:, flow:}`. A flow chip's id is `"flow-<index>"`,
  as `picture/4` gives it; a system's is its id.
  """
  def picture_selected(nil, _systems, _flows), do: nil

  def picture_selected("flow-" <> index, _systems, flows) do
    with {i, ""} <- Integer.parse(index), %{} = flow <- Enum.at(flows, i) do
      %{kind: :flow, index: i, flow: flow}
    else
      _ -> nil
    end
  end

  def picture_selected(id, systems, flows) do
    case Enum.find(systems, &(&1.id == id)) do
      nil ->
        nil

      system ->
        # Each flow with the parts the system plays in it: it starts there
        # (sends), ends there (receives) or passes through it.
        parts =
          for {flow, i} <- Enum.with_index(flows),
              ends = FlowPath.flow_ends(flow, systems),
              named = fn nodes -> Enum.any?(List.wrap(nodes), &(&1.id == id)) end,
              part =
                Enum.filter(
                  [
                    sends: named.(ends.from),
                    receives: named.(ends.to),
                    passes: named.(ends.comes_through) or named.(ends.goes_through)
                  ],
                  &elem(&1, 1)
                )
                |> Keyword.keys(),
              part != [],
              do: {{i, flow}, part}

        groups =
          for {key, label} <- [sends: "Sends", receives: "Receives", passes: "Passes through it"],
              in_group = for({entry, part} <- parts, key in part, do: entry),
              in_group != [],
              do: {key, label, in_group}

        %{kind: :system, system: system, flows: Enum.map(parts, &elem(&1, 0)), groups: groups}
    end
  end

  defp group_icon(:sends), do: "hero-arrow-up-right"
  defp group_icon(:receives), do: "hero-arrow-down-left"
  defp group_icon(:passes), do: "hero-arrows-right-left"

  @doc """
  The card in a request's rail for what a click on its picture selected
  (`picture_selected/3`), as the Systems map's panel: a system's part and its
  flows in the request, with a link to the system; a flow's path, when it
  starts and the pipeline that runs it. Its close button and Escape send
  `clear_event`; a second click on the selected box lets go too.

  A spec's page shows the same card: `owner` is the word its sentences
  say ("spec").
  A system that is gone (`removed_system?/1`: a spec's link whose
  `:exists?` is false, or a system without its registry record, as a
  request's "Removed system") gets no button to open it and a line that
  says so. A spec without flows draws its
  linked pipelines as chips, and one of those is a third kind of
  selection, `%{kind: :pipeline, pipeline: %{name:}, href:}` (`href` nil
  for a pipeline that no longer exists).
  """
  attr :id, :string, required: true
  attr :selection, :map, required: true
  attr :systems, :list, required: true
  attr :pipelines, :list, default: []
  attr :href, :any, required: true, doc: "a system id to the system's page"
  attr :owner, :string, default: "request", doc: "what holds the picture, as a sentence says it"
  attr :states, :map, default: %{}, doc: "`Intakes.FlowStates.read/3` of the flows"

  attr :link, :any,
    default: nil,
    doc: "a path to its link (the tenant added), for the pipeline; nil draws no link"

  attr :drafts, :map,
    default: %{},
    doc: "pipeline ids to the request whose draft of it a link opens"

  attr :clear_event, :string, required: true

  def picture_selection(assigns) do
    assigns = assign(assigns, :names, Map.new(assigns.pipelines))

    ~H"""
    <aside
      id={@id}
      class="alternera-card"
      aria-label={"Selected: #{selection_name(@selection)}"}
      phx-window-keydown={@clear_event}
      phx-key="Escape"
    >
      <div class="flex items-start gap-2 mb-2">
        <div class="min-w-0 flex-1">
          <p class="text-xs text-gray-500 dark:text-gray-400">
            {selection_kind(@selection, @states)}
          </p>
          <h3 class="font-semibold text-gray-900 dark:text-gray-100 break-words">
            {selection_name(@selection)}
          </h3>
        </div>
        <button
          type="button"
          id={"#{@id}-close"}
          class="alternera-icon-btn"
          aria-label="Let go of the selection"
          phx-click={@clear_event}
        >
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>
      </div>
      <%= if @selection.kind == :system do %>
        <p :if={@selection.flows == []} class="text-xs text-gray-500 dark:text-gray-300">
          No flow of this {@owner} names it yet.
        </p>
        <%!-- What it sends and what it receives apart, each under its own
             head, so a system that does both says which is which. --%>
        <section
          :for={{key, label, entries} <- @selection.groups}
          id={"#{@id}-#{key}"}
          class="alternera-selection-group"
        >
          <h4 class="alternera-selection-head">
            <.icon name={group_icon(key)} class="size-3.5" />
            {label} <span class="alternera-selection-count">{length(entries)}</span>
          </h4>
          <ul class="space-y-2 text-xs">
            <li :for={{i, flow} <- entries} id={"#{@id}-#{key}-flow-#{i}"}>
              <span class="font-medium text-gray-900 dark:text-gray-100">{flow["name"]}</span>
              <span class="block text-gray-500 dark:text-gray-300 break-words">
                {path_words(flow, @systems)}
              </span>
            </li>
          </ul>
        </section>
        <div :if={!removed_system?(@selection.system)} class="mt-4">
          <.link
            id={"#{@id}-open"}
            navigate={@href.(@selection.system.id)}
            class="alternera-btn alternera-btn-primary alternera-btn-sm"
          >
            Open {@selection.system.name}
          </.link>
        </div>
        <p
          :if={removed_system?(@selection.system)}
          class="mt-3 text-xs text-gray-500 dark:text-gray-300"
          id={"#{@id}-removed"}
        >
          The system has been removed since it was linked.
        </p>
      <% end %>
      <%= if @selection.kind == :pipeline do %>
        <p class="text-xs text-gray-500 dark:text-gray-300" id={"#{@id}-pipeline-note"}>
          Linked to this {@owner}. No flow says which systems it connects yet.
        </p>
        <div :if={@selection.href} class="mt-4">
          <.link
            id={"#{@id}-open"}
            navigate={@selection.href}
            class="alternera-btn alternera-btn-primary alternera-btn-sm"
          >
            Open {@selection.pipeline.name}
          </.link>
        </div>
        <p
          :if={is_nil(@selection.href)}
          class="mt-3 text-xs text-gray-500 dark:text-gray-300"
          id={"#{@id}-removed"}
        >
          The pipeline has been removed since it was linked.
        </p>
      <% end %>
      <%= if @selection.kind == :flow do %>
        <.alternera_detail_list layout="rows" size="xs">
          <:item :if={@selection.flow["starts_when"]} label="Starts when">
            {@selection.flow["starts_when"]}
          </:item>
          <:item label="Path">{path_words(@selection.flow, @systems)}</:item>
          <:item label="Pipeline">
            <.pipeline_link
              id={"#{@id}-pipeline"}
              flow={@selection.flow}
              names={@names}
              href={@link}
              drafts={@drafts}
            />
          </:item>
        </.alternera_detail_list>
        <p
          :if={@selection.flow["does"]}
          class="mt-3 text-xs text-gray-600 dark:text-gray-300 break-words"
        >
          {@selection.flow["does"]}
        </p>
      <% end %>
      <p class="mt-3 text-xs text-gray-500 dark:text-gray-400">
        Click it again or press Escape to let go.
      </p>
    </aside>
    """
  end

  defp selection_name(%{kind: :system, system: system}), do: system.name
  defp selection_name(%{kind: :flow, flow: flow}), do: flow["name"]
  defp selection_name(%{kind: :pipeline, pipeline: pipeline}), do: pipeline.name

  defp selection_kind(%{kind: :system, system: system}, _states),
    do: "System · " <> role_label(system.role)

  defp selection_kind(%{kind: :flow, flow: flow}, states),
    do: "Flow · " <> FlowStates.word(FlowStates.of(flow, states).state)

  defp selection_kind(%{kind: :pipeline}, _states), do: "Pipeline"

  @doc """
  The key of a request's picture: Planned while any flow (or the "To be
  built" chip) waits for its pipeline, Has a pipeline once any flow has one.
  `planned` is the word for a flow that waits: a spec says "Not built".
  """
  attr :picture, :map, required: true
  attr :planned, :string, default: "Planned"

  def picture_legend(assigns) do
    ~H"""
    <span :if={@picture.planned > 0 or @picture.named == 0}><i data-planned></i>{@planned}</span>
    <span :if={@picture.named > 0}><i></i>Has a pipeline</span>
    """
  end

  defp named_words(0, 0), do: "nothing written down yet, to be built"
  defp named_words(0, planned), do: "#{count(planned, "flow")} planned"
  defp named_words(named, 0), do: "#{count(named, "flow")} with a pipeline"
  defp named_words(named, planned), do: "#{named} with a pipeline, #{planned} planned"

  defp count(1, word), do: "1 #{word}"
  defp count(n, word), do: "#{n} #{word}s"

  defdelegate named?(flow), to: FlowPath
  defdelegate no_caller?(flow), to: FlowPath
  defdelegate flow_ends(flow, systems), to: FlowPath
  defdelegate path_words(flow, systems), to: FlowPath
  defp ids(ids), do: FlowPath.ids(ids)

  # ---- The flow table -----------------------------------------------------

  @doc """
  A request's flows as a table, one row per flow: when it starts, its name
  with how far it has come (`flow_state/1`) and what it does, its path in words (from, what it comes through, Alternera, what it
  goes through, to) and the pipeline that runs it.

  A flow's name opens its details in a row under it, a client-side toggle
  that survives the saves around it: each part of its path with the
  systems it names (linked when `href` is given, a function from a path to
  a link), and the pipeline that runs it.

  `editable` adds to each row a pencil that sends `open_edit` with kind
  `flow` and `at` (the row's index), which opens the flow modal
  (`add_flow_modal/1`) with the flow in it, and a remove button that sends
  `remove_event` with `index`.
  `systems` are the request's (`%{id:, name:, role:}`), `pipelines`
  `{id, name}`.
  """
  attr :id, :string, required: true
  attr :row_id, :string, required: true, doc: "each row's id, before its index"
  attr :flows, :list, required: true
  attr :systems, :list, required: true
  attr :pipelines, :list, required: true
  attr :editable, :boolean, default: true
  attr :remove_event, :string, required: true
  attr :empty, :string, default: "No flows yet."
  attr :href, :any, default: nil, doc: "a path to its link, for the systems and the pipeline"
  attr :owner, :string, default: "request", doc: "what holds the flows, as its sentences say it"
  attr :states, :map, default: %{}, doc: "`Intakes.FlowStates.read/3` of the flows"
  attr :request_id, :string, default: nil, doc: "the request whose page this is"

  attr :drafts, :map,
    default: %{},
    doc: "pipeline ids to the request whose draft of it a link opens"

  attr :confirm, :boolean,
    default: true,
    doc: "false when `remove_event` asks in a dialog of the page's own"

  attr :marks, :map,
    default: %{},
    doc: "a flow's id to `:added` or `:changed`: what a request changes in its spec"

  def flow_table(assigns) do
    assigns = assign(assigns, pipeline_names: Map.new(assigns.pipelines))

    ~H"""
    <div class="alternera-card" style="overflow-x:auto">
      <table class="alternera-table alternera-flow-table" id={@id}>
        <thead>
          <tr>
            <th>Starts when</th>
            <th>Flow</th>
            <th>Path</th>
            <th>Pipeline</th>
            <th :if={@editable}><span class="sr-only">Actions</span></th>
          </tr>
        </thead>
        <tbody :if={@flows == []}>
          <tr>
            <td colspan="5" class="alternera-page-note">{@empty}</td>
          </tr>
        </tbody>
        <%!-- One tbody per flow. --%>
        <tbody
          :for={{flow, index} <- Enum.with_index(@flows)}
          class="divide-y-0 border-t border-gray-200 dark:border-gray-700"
        >
          <% ends = LandscapePath.flow_ends(flow, @systems, @owner) %>
          <% details = "#{@row_id}-#{index}-details" %>
          <tr id={"#{@row_id}-#{index}"}>
            <td class="alternera-flow-starts">{flow["starts_when"]}</td>
            <td class="alternera-flow-name">
              <button
                type="button"
                id={"#{@row_id}-#{index}-toggle"}
                class="alternera-flow-toggle"
                aria-expanded="false"
                aria-controls={details}
                phx-click={toggle_details(details, "#{@row_id}-#{index}")}
              >
                <.disclosure_chevron
                  id={"#{@row_id}-#{index}-chevron"}
                  size={:sm}
                  spin={false}
                  class="mt-1 shrink-0"
                />
                <strong>{flow["name"]}</strong>
              </button>
              <% state = FlowStates.of(flow, @states) %>
              <.alternera_badge id={"#{@row_id}-#{index}-state"} color={state_color(state.state)}>
                {FlowStates.word(state.state)}
              </.alternera_badge>
              <SpecMarks.change_badge
                change={@marks[flow["id"]]}
                id={"#{@row_id}-#{index}-spec-change"}
              />
              <div :if={flow["does"]} class="alternera-page-note">{flow["does"]}</div>
              <.state_note
                id={"#{@row_id}-#{index}-state-note"}
                state={state}
                request_id={@request_id}
                href={@href}
              />
            </td>
            <td>
              <span id={"#{@row_id}-#{index}-words"} class="alternera-flow-path">
                <%= for {part, at} <- Enum.with_index(String.split(LandscapePath.path_words(flow, @systems, @owner), " → ")) do %>
                  <span :if={at > 0} aria-hidden="true">→</span>
                  <span class="whitespace-nowrap">{part}</span>
                <% end %>
              </span>
              <.flow_off id={"#{@row_id}-#{index}-off"} off={ends.off} />
            </td>
            <td class="min-w-[5.5rem]">
              <.pipeline_link
                id={"#{@row_id}-#{index}-pipeline"}
                flow={flow}
                names={@pipeline_names}
                href={@href}
                drafts={@drafts}
              />
            </td>
            <td :if={@editable} class="text-right whitespace-nowrap">
              <button
                type="button"
                id={"#{@row_id}-#{index}-edit"}
                class="alternera-icon-btn"
                aria-label={"Edit the flow #{flow["name"]}"}
                phx-click="open_edit"
                phx-value-kind="flow"
                phx-value-at={index}
              >
                <.icon name="hero-pencil-square" class="h-4 w-4" />
              </button>
              <button
                type="button"
                class="alternera-icon-btn"
                aria-label={"Remove the flow #{flow["name"]}"}
                title="Remove"
                id={"#{@row_id}-#{index}-remove"}
                phx-click={@remove_event}
                phx-value-index={index}
                data-confirm={@confirm && "Remove the flow #{flow["name"]}?"}
              >
                <.icon name="hero-trash" class="h-4 w-4" />
              </button>
            </td>
          </tr>
          <tr id={details} class="hidden">
            <td colspan="5" class="pt-0">
              <.flow_details
                id={"#{details}-list"}
                flow={flow}
                ends={ends}
                pipeline_names={@pipeline_names}
                href={@href}
                drafts={@drafts}
              />
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp state_color(:not_built), do: "blue"
  defp state_color(:named), do: "gray"
  defp state_color(:being_built), do: "amber"
  defp state_color(:built), do: "sky"

  attr :id, :string, required: true
  attr :state, :map, required: true
  attr :request_id, :string, default: nil
  attr :href, :any, default: nil

  # Under what the flow does: what its state rests on.
  defp state_note(%{state: %{state: :being_built}} = assigns) do
    ~H"""
    <div class="alternera-page-note mt-1" id={@id}>
      <%= cond do %>
        <% @state.request.id == @request_id -> %>
          Draft in this request.
        <% @href -> %>
          Draft in the request <.link
            navigate={@href.("/requests/#{@state.request.id}")}
            class="alternera-row-link"
          >{@state.request.title}</.link>.
        <% true -> %>
          Draft in the request {@state.request.title}.
      <% end %>
    </div>
    """
  end

  defp state_note(assigns) do
    ~H"""
    <div :if={FlowStates.proof(@state)} class="alternera-page-note mt-1" id={@id}>
      {FlowStates.proof(@state)}
    </div>
    """
  end

  # Opens or closes a flow's details, and says so on its name and chevron.
  defp toggle_details(details, row) do
    JS.toggle_class("hidden", to: "#" <> details)
    |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: "##{row}-toggle")
    |> JS.toggle_attribute({"data-open", "true"}, to: "##{row}-chevron")
  end

  # A flow's details: each part of its path, with the systems it names,
  # and the pipeline that runs it.
  attr :id, :string, required: true
  attr :flow, :map, required: true
  attr :ends, :map, required: true
  attr :pipeline_names, :map, required: true
  attr :href, :any, default: nil
  attr :drafts, :map, default: %{}

  defp flow_details(assigns) do
    ~H"""
    <div class="alternera-request-flow-details" id={@id}>
      <.alternera_detail_list layout="grid" cols={2} size="xs">
        <:item label="Starts when">{@flow["starts_when"] || "Not said"}</:item>
        <:item label="Starts at">
          <.flow_end
            systems={@ends.from}
            href={@href}
            all={not Map.has_key?(@flow, "from") and not no_caller?(@flow)}
            all_words="Every sender"
            empty={if(no_caller?(@flow), do: "No known caller", else: "Alternera itself")}
          />
        </:item>
        <:item label="Comes in through">
          <.flow_end systems={@ends.comes_through} href={@href} empty="Comes in straight" />
        </:item>
        <:item label="Goes out through">
          <.flow_end systems={@ends.goes_through} href={@href} empty="Goes out straight" />
        </:item>
        <:item label="Goes to">
          <.flow_end
            systems={@ends.to}
            href={@href}
            all={not Map.has_key?(@flow, "to")}
            all_words="Every system it reaches"
            empty="Ends in Alternera"
          />
        </:item>
        <:item label="Pipeline">
          <.pipeline_link
            id={"#{@id}-pipeline"}
            flow={@flow}
            names={@pipeline_names}
            href={@href}
            drafts={@drafts}
          />
        </:item>
      </.alternera_detail_list>
    </div>
    """
  end

  # One part of a flow's path: the systems it names, each linked to its
  # page; when the part is left out (`all`), what that means, then them.
  attr :systems, :any, default: nil, doc: "a list, one system, or nil for a part not passed"
  attr :href, :any, default: nil
  attr :all, :boolean, default: false
  attr :all_words, :string, default: nil
  attr :empty, :string, required: true

  defp flow_end(assigns) do
    # The systems in between are one system each, or nil for a part the
    # flow does not pass.
    assigns = assign(assigns, :systems, List.wrap(assigns.systems))

    ~H"""
    <span :if={@systems == []}>{@empty}</span>
    <span :if={@systems != []}>
      <span :if={@all}>{@all_words}:</span>
      <%= for {system, at} <- Enum.with_index(@systems) do %>
        <span :if={at > 0}>, </span>
        <%!-- A system deleted since has no page to open. --%>
        <% linked? = @href && not removed_system?(system) %>
        <.link
          :if={linked?}
          navigate={@href.("/systems/#{system.id}")}
          class="alternera-row-link"
        >{system.name}</.link>
        <span :if={!linked?}>{system.name}</span>
      <% end %>
    </span>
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

  attr :id, :string, required: true
  attr :flow, :map, required: true
  attr :names, :map, required: true, doc: "pipeline ids to names: the pipelines the user can see"
  attr :href, :any, default: nil, doc: "a path to its link (the tenant added); nil draws no link"
  attr :drafts, :map, default: %{}, doc: "pipeline ids to the request whose draft is opened"

  # The pipeline a flow names, by name, linked to it: a
  # Workbench tab (`item_link`, `Workbench.PipelineFlowItem`). From a request
  # that holds a draft of it, the link opens that draft.
  defp pipeline_link(assigns) do
    draft = assigns.drafts[assigns.flow["pipeline_id"]]
    assigns = assign(assigns, :version, if(draft, do: [request_draft: draft], else: []))

    ~H"""
    <%= cond do %>
      <% not named?(@flow) -> %>
        Not built yet
      <% (name = @names[@flow["pipeline_id"]]) && @href -> %>
        <.item_link
          id={@id}
          item={FlowComponents.workbench_key(@flow["pipeline_id"], nil, @version)}
          class="alternera-open-link"
          title={if @version == [], do: "Open the pipeline", else: "Open this request's draft of it"}
        >
          {name}
        </.item_link>
      <% name = @names[@flow["pipeline_id"]] -> %>
        {name}
      <% true -> %>
        A pipeline you cannot see
    <% end %>
    """
  end

  # A flow's end as one select value: "" left out (every system), "none"
  # an empty list (Alternera itself), else the ids joined by commas.
  defp ids_value([]), do: "none"
  defp ids_value(ids), do: Enum.join(ids(ids), ",")

  # The systems a flow can start at (`first` = "sends", which takes in
  # those that send and receive) or go to: every system but the ones in
  # between, those of the side's own part first.
  defp ends_options(systems, first) do
    {own, rest} =
      systems
      |> Enum.reject(&(&1.role == "between"))
      |> Enum.split_with(fn system ->
        if first, do: FlowPath.sends?(system.role), else: system.role != "sends"
      end)

    own ++ rest
  end

  # A field's hint, under its control: what to put in it, in a sentence.
  attr :id, :string, required: true
  slot :inner_block, required: true

  defp hint(assigns) do
    ~H"""
    <p id={@id} class="mt-1 text-xs text-gray-500 dark:text-gray-300">{render_slot(@inner_block)}</p>
    """
  end

  @doc """
  The modal that adds a flow: when it starts, its name, what it does,
  where it starts and goes (or Alternera itself), what it comes through
  and goes through (systems in between) and, when it is built already,
  its pipeline, found by typing its name. Each field has a hint under it.
  The form sends `event` with `flow`; `on_cancel` closes the modal, which
  closes on ×, Cancel and Escape only, so nothing typed is lost to a
  stray click.

  Given a `flow` and its `index`, the same modal edits it: it opens with
  the flow's values, is titled Edit flow, and sends `index` with the form,
  so the flow is saved in its place.
  """
  attr :id, :string, required: true
  attr :show, :boolean, required: true
  attr :event, :string, required: true
  attr :on_cancel, :string, default: "close_add"
  attr :error, :string, default: nil
  attr :systems, :list, required: true
  attr :pipelines, :list, required: true
  attr :flow, :map, default: nil, doc: "the flow edited, or nil to add one"
  attr :index, :any, default: nil
  attr :owner, :string, default: "request", doc: "what holds the flow, as a sentence says it"

  def add_flow_modal(assigns) do
    flow = assigns.flow || %{}
    names = Map.new(assigns.pipelines)
    starts = ends_options(assigns.systems, "sends")
    goes = ends_options(assigns.systems, nil)
    from = if(no_caller?(flow), do: "unknown", else: end_value(flow["from"]))
    to = end_value(flow["to"])

    assigns =
      assign(assigns,
        f: flow,
        starts: starts,
        between: Enum.filter(assigns.systems, &(&1.role == "between")),
        goes: goes,
        from: from,
        to: to,
        # Several systems named on one end (written by hand or by the
        # assistant) are one option, as they are, so a save keeps them.
        from_extra: extra_option(from, starts, assigns.systems, assigns.owner),
        to_extra: extra_option(to, goes, assigns.systems, assigns.owner),
        pipeline_name: names[flow["pipeline_id"]] || "",
        editing?: assigns.flow != nil
      )

    ~H"""
    <.alternera_modal
      id={@id}
      show={@show}
      title={if(@editing?, do: "Edit flow", else: "Add a flow")}
      on_cancel={@on_cancel}
      size="lg"
    >
      <:body>
        <form id={"#{@id}-form"} data-keep-typed phx-submit={@event} class="space-y-4">
          <input :if={@editing?} type="hidden" name="index" value={@index} />
          <.callout :if={@error} id={"#{@id}-error"} kind={:error}>{@error}</.callout>
          <div>
            <.input
              id={"#{@id}-starts-when"}
              name="flow[starts_when]"
              value={@f["starts_when"]}
              label="Starts when"
              placeholder="GET /customers"
              aria-describedby={"#{@id}-starts-when-hint"}
            />
            <.hint id={"#{@id}-starts-when-hint"}>
              What sets it off: a call such as <code>PUT /customers/{"{id}"}</code>, a message on a queue, or a time of day.
            </.hint>
          </div>
          <div>
            <.input
              id={"#{@id}-name"}
              name="flow[name]"
              value={@f["name"]}
              label="Name"
              placeholder="Save customer"
              required
              aria-describedby={"#{@id}-name-hint"}
            />
            <.hint id={"#{@id}-name-hint"}>
              A short name for it, as the table and the picture show it.
            </.hint>
          </div>
          <div>
            <.input
              id={"#{@id}-does"}
              name="flow[does]"
              value={@f["does"]}
              type="textarea"
              rows="2"
              label="What it does and calls"
              aria-describedby={"#{@id}-does-hint"}
            />
            <.hint id={"#{@id}-does-hint"}>
              In a sentence or two: what Alternera does with it and which systems it calls.
            </.hint>
          </div>
          <div class="grid grid-cols-1 sm:grid-cols-2 gap-4">
            <div>
              <.input
                id={"#{@id}-from"}
                name="flow[from]"
                value={@from}
                type="select"
                label="Starts at"
                options={
                  [
                    {"Every sender", ""},
                    {"Alternera itself", "none"},
                    {"No known caller", "unknown"}
                  ] ++
                    Enum.map(@starts, &{&1.name, &1.id}) ++ @from_extra
                }
                aria-describedby={"#{@id}-from-hint"}
              />
              <.hint id={"#{@id}-from-hint"}>
                The system that starts it. Alternera itself when nothing outside does, such as a timer; No known caller for an operation offered that nothing calls yet.
              </.hint>
            </div>
            <div>
              <.input
                id={"#{@id}-to"}
                name="flow[to]"
                value={@to}
                type="select"
                label="Goes to"
                options={
                  [{"Every system it reaches", ""}, {"Ends in Alternera", "none"}] ++
                    Enum.map(@goes, &{&1.name, &1.id}) ++ @to_extra
                }
                aria-describedby={"#{@id}-to-hint"}
              />
              <.hint id={"#{@id}-to-hint"}>
                The system it writes to or reads from. Ends in Alternera when it calls nothing.
              </.hint>
            </div>
            <div :if={@between != []}>
              <.input
                id={"#{@id}-comes"}
                name="flow[comes_through]"
                value={@f["comes_through"] || ""}
                type="select"
                label="Comes in through"
                options={[{"Comes in straight", ""}] ++ Enum.map(@between, &{&1.name, &1.id})}
                aria-describedby={"#{@id}-comes-hint"}
              />
              <.hint id={"#{@id}-comes-hint"}>
                A system in between, such as a message queue, that it passes on its way in to Alternera.
              </.hint>
            </div>
            <div :if={@between != []}>
              <.input
                id={"#{@id}-goes"}
                name="flow[goes_through]"
                value={@f["goes_through"] || ""}
                type="select"
                label="Goes out through"
                options={[{"Goes out straight", ""}] ++ Enum.map(@between, &{&1.name, &1.id})}
                aria-describedby={"#{@id}-goes-hint"}
              />
              <.hint id={"#{@id}-goes-hint"}>
                A system in between that it passes on its way out of Alternera.
              </.hint>
            </div>
          </div>
          <div>
            <label for={"#{@id}-pipeline"} class="block text-sm font-semibold leading-6">
              Pipeline
            </label>
            <.suggest_input
              id={"#{@id}-pipeline"}
              name="flow[pipeline_id]"
              value={@pipeline_name}
              suggestions={Enum.map(@pipelines, fn {_id, name} -> name end)}
              placeholder="Not built yet"
              class="alternera-input w-full"
              wrapper_class="mt-2"
              aria-describedby={"#{@id}-pipeline-hint"}
            />
            <.hint id={"#{@id}-pipeline-hint"}>
              The pipeline that runs it, when it is built already: type part of its name to find it. Leave it empty while it is still to be built.
            </.hint>
          </div>
        </form>
      </:body>
      <:actions>
        <.alternera_button variant="secondary" phx-click={@on_cancel}>Cancel</.alternera_button>
        <.alternera_button
          id={"#{@id}-save"}
          type="submit"
          variant="primary"
          form={"#{@id}-form"}
        >
          {if @editing?, do: "Save", else: "Add"}
        </.alternera_button>
      </:actions>
    </.alternera_modal>
    """
  end

  @doc "The row an edit modal holds: the one at `at` (an index), or nil to add one."
  def edited_row(_rows, nil), do: nil

  def edited_row(rows, at) do
    case Integer.parse(at) do
      {index, ""} -> Enum.at(rows, index)
      _ -> nil
    end
  end

  # A flow end as the modal's select value: "" left out (every system),
  # "none" Alternera itself, else the ids joined by commas.
  defp end_value(nil), do: ""
  defp end_value(ids), do: ids_value(ids)

  # The option for a value the select's own options lack (several systems,
  # or one no longer offered there), named as the systems are.
  defp extra_option(value, options, systems, owner) do
    if value in ["", "none", "unknown"] or Enum.any?(options, &(&1.id == value)) do
      []
    else
      names =
        value
        |> String.split(",", trim: true)
        |> Enum.map_join(", ", fn id ->
          case Enum.find(systems, &(&1.id == id)) do
            %{name: name} -> name
            nil -> "a system no longer in this #{owner}"
          end
        end)

      [{names, value}]
    end
  end

  @doc """
  The systems of a request (or of a spec) as cards, one per system: its
  picture and name (a link to its page when `href` is given and the
  system's record is there), the part it plays, its kind and lifecycle,
  the hosts it is reached at and who decides about it; with no system,
  `empty`.

  `systems` are `%{id:, name:, role:, system:, owner:}`: `system` the
  registry's record or nil, `owner` the person who decides or nil. The
  `mark` slot is drawn beside a system's name and gets the system (a
  request's change to its spec; a spec's "(removed)").

  `editable` puts two buttons at each card's top right: a pencil that
  sends `open_edit` with kind `system` and `at` (the system's id), which
  opens `add_system_modal/1` with the system in it, and a bin that sends
  `remove_event` with `id`. The bin asks first with the browser's own
  question unless `confirm` is false (the page then asks in a dialog of
  its own). A system whose `:exists?` is false has no pencil.
  """
  attr :id, :string, required: true
  attr :row_id, :string, required: true, doc: "each card's id, before the system's id"
  attr :role_id, :string, required: true, doc: "each part's id, before the system's id"
  attr :systems, :list, required: true
  attr :href, :any, default: nil, doc: "a system id to the system's page; nil draws no link"
  attr :editable, :boolean, default: false
  attr :remove_event, :string, default: "remove_system"
  attr :confirm, :boolean, default: true
  attr :owner, :string, default: "request", doc: "what holds the systems, as a sentence says it"
  attr :empty, :string, default: "No systems yet. Add the ones the data comes from and goes to."
  attr :empty_id, :string, default: nil
  slot :mark, doc: "beside a system's name; gets the system"

  def system_cards(assigns) do
    ~H"""
    <div class="alternera-system-cards" id={@id}>
      <div
        :for={system <- @systems}
        class="alternera-card alternera-system-card"
        id={"#{@row_id}-#{system.id}"}
      >
        <%!-- The name beside the avatar; every other line below them,
             from the card's left edge. --%>
        <div class="flex items-center gap-2 mb-2">
          <.alternera_avatar for={system.system} shape={:square} size="sm" />
          <div class="min-w-0 grow">
            <.link
              :if={system.system && @href}
              class="alternera-row-link"
              navigate={@href.(system.id)}
            >
              {system.name}
            </.link>
            <span :if={is_nil(system.system) or is_nil(@href)}>{system.name}</span>
            {render_slot(@mark, system)}
          </div>
          <%!-- Edit and remove at the card's top right. Remove takes
               the system off this request only. --%>
          <div :if={@editable} class="alternera-system-card-actions">
            <button
              :if={system[:exists?] != false}
              type="button"
              class="alternera-icon-btn"
              aria-label={"Edit #{system.name}"}
              title="Edit"
              phx-click="open_edit"
              phx-value-kind="system"
              phx-value-at={system.id}
              id={"edit-system-#{system.id}"}
            >
              <.icon name="hero-pencil-square" class="h-4 w-4" />
            </button>
            <button
              type="button"
              class="alternera-icon-btn"
              aria-label={"Remove #{system.name} from this #{@owner}"}
              title={"Remove from this #{@owner}"}
              phx-click={@remove_event}
              phx-value-id={system.id}
              data-confirm={@confirm && "Remove #{system.name} from this #{@owner}?"}
              id={"remove-system-#{system.id}"}
            >
              <.icon name="hero-trash" class="h-4 w-4" />
            </button>
          </div>
        </div>
        <div class="min-w-0">
          <%!-- The part is changed in the system's Edit modal. --%>
          <span id={"#{@role_id}-#{system.id}"} class="block text-sm text-gray-700 dark:text-gray-200">
            {role_label(system.role)}
          </span>
          <small :if={system.system} class="block alternera-page-note">
            {SystemsComponents.kind_label(system.system.kind)} · {SystemsComponents.lifecycle_label(
              system.system.lifecycle
            )}
          </small>
          <div class="mt-2">
            <p :if={system.system && system.system.endpoints != []} class="alternera-page-note">
              Reached at <code>{reached_at(system.system.endpoints)}</code>{more_hosts(
                system.system.endpoints
              )}
            </p>
            <p class="alternera-page-note">
              Owner {if system.owner, do: system.owner.name, else: "not set"}
            </p>
          </div>
        </div>
      </div>
      <p :if={@systems == []} class="alternera-page-note" id={@empty_id}>
        {@empty}
      </p>
    </div>
    """
  end

  # The first two hosts a system is reached at, and how many more it has.
  defp reached_at(endpoints),
    do: endpoints |> Enum.take(2) |> Enum.map_join(", ", & &1.host_pattern)

  defp more_hosts(endpoints) when length(endpoints) > 2,
    do: " and #{length(endpoints) - 2} more"

  defp more_hosts(_endpoints), do: nil

  @doc """
  The button under a list of the Landscape that adds to it: it sends
  `open_add` with `kind` (`system`, `flow` or `data`). `last` ends the
  section with the gap a heading has above it.
  """
  attr :id, :string, required: true
  attr :kind, :string, required: true
  attr :last, :boolean, default: false
  slot :inner_block, required: true

  def page_add(assigns) do
    ~H"""
    <div class={["alternera-page-add", @last && "alternera-page-add-end"]}>
      <.alternera_button
        id={@id}
        variant="secondary"
        size="sm"
        phx-click="open_add"
        phx-value-kind={@kind}
      >
        <.icon name="hero-plus" class="h-4 w-4" /> {render_slot(@inner_block)}
      </.alternera_button>
    </div>
    """
  end

  @doc """
  The id of the system typed in `add_system_modal/1`'s picker: the one of
  `free` (the systems not there yet, `%{id:, name:}`) with that name. The
  name is matched whole, trimmed, in any case, and one system spelled just
  as typed wins over others that differ in case; no match, or more than
  one (two spelled as typed, or several in other cases and none as typed),
  is an error the dialog shows.
  """
  @spec picked_system([%{id: term(), name: String.t()}], String.t() | nil) ::
          {:ok, String.t()} | {:error, String.t()}
  def picked_system(free, typed) do
    typed = String.trim(typed || "")
    folded = String.downcase(typed)

    exact = for %{name: ^typed, id: id} <- free, do: to_string(id)
    loose = for %{name: name, id: id} <- free, String.downcase(name) == folded, do: to_string(id)

    case {typed, exact, loose} do
      {"", _exact, _loose} -> {:error, "Pick a system: type part of its name and choose it."}
      {_typed, [id], _loose} -> {:ok, id}
      {_typed, [], [id]} -> {:ok, id}
      {_typed, [], []} -> {:error, "No system that can be added is named #{typed}."}
      {_typed, _exact, _several} -> {:error, "More than one system is named #{typed}."}
    end
  end

  @doc """
  The modal that adds a system to a request: one of the tenant's systems
  not in it yet (`free`, the registry's `%{id:, name:}`), and the part it
  plays, each part with what it means. A system that is not in the
  registry yet is added on the Systems page, which `systems_href` opens.

  Given a `system` of the request (`%{id:, name:, role:}`), it edits that
  system's part instead: the system is named, not picked, and the form
  sends its id as `index`.

  A spec's page adds its systems in the same modal, with `owner` "spec".

  The system is picked by its name, typed with suggestions: the form sends
  `system[name]`, and `picked_system/2` gives the id of the free system of
  that name.
  """
  attr :id, :string, required: true
  attr :show, :boolean, required: true
  attr :free, :list, required: true
  attr :systems_href, :string, required: true
  attr :error, :string, default: nil
  attr :on_cancel, :string, default: "close_add"
  attr :system, :map, default: nil, doc: "the system whose part is edited, or nil to add one"
  attr :owner, :string, default: "request", doc: "what holds the systems, as a sentence says it"

  def add_system_modal(assigns) do
    assigns =
      assign(assigns,
        editing?: assigns.system != nil,
        role: (assigns.system && assigns.system.role) || "sends"
      )

    ~H"""
    <.alternera_modal
      id={@id}
      show={@show}
      title={if(@editing?, do: "Edit #{@system.name}", else: "Add a system")}
      on_cancel={@on_cancel}
      size="md"
    >
      <:body>
        <form id={"#{@id}-form"} data-keep-typed phx-submit="add_system" class="space-y-4">
          <.callout :if={@error} id={"#{@id}-error"} kind={:error}>{@error}</.callout>
          <%= if @editing? do %>
            <input type="hidden" name="index" value={@system.id} />
            <input type="hidden" name="system[id]" value={@system.id} />
          <% else %>
            <div>
              <label for={"#{@id}-system"} class="block text-sm font-semibold leading-6">
                System
              </label>
              <.suggest_input
                id={"#{@id}-system"}
                name="system[name]"
                value=""
                suggestions={Enum.map(@free, & &1.name)}
                placeholder="Type part of its name"
                class="alternera-input w-full"
                wrapper_class="mt-2"
                aria-describedby={"#{@id}-system-hint"}
                data-modal-autofocus
              />
              <.hint id={"#{@id}-system-hint"}>
                One of the systems you already have. A system that is not there yet is added on <.link
                  navigate={@systems_href}
                  class="alternera-row-link"
                >Systems</.link>.
              </.hint>
            </div>
          <% end %>
          <fieldset>
            <legend class="block text-sm font-semibold leading-6">Its part</legend>
            <p id={"#{@id}-role-hint"} class="text-xs text-gray-500 dark:text-gray-300">
              The part decides where it sits in the picture.
            </p>
            <div class="mt-2 space-y-2" aria-describedby={"#{@id}-role-hint"}>
              <label
                :for={{value, label, hint} <- role_options(@owner)}
                class="flex items-start gap-2 text-sm"
              >
                <input
                  type="radio"
                  name="system[role]"
                  value={value}
                  checked={value == @role}
                  class="alternera-radio mt-1"
                />
                <span><strong>{label}</strong>: {hint}</span>
              </label>
            </div>
          </fieldset>
        </form>
      </:body>
      <:actions>
        <.alternera_button variant="secondary" phx-click={@on_cancel}>Cancel</.alternera_button>
        <.alternera_button
          id={"#{@id}-save"}
          type="submit"
          variant="primary"
          form={"#{@id}-form"}
        >
          {if @editing?, do: "Save", else: "Add"}
        </.alternera_button>
      </:actions>
    </.alternera_modal>
    """
  end

  @doc """
  The data that moves, as a table: what, from, to, sensitivity and a note.
  `editable` adds to each row a pencil that sends `open_edit` with kind
  `data` and `at` (the row's index), which opens `add_data_modal/1` with
  the row in it, and a remove button that sends `remove_data` with
  `index`; it asks first with the browser's own question unless `confirm`
  is false (the page then asks in a dialog of its own).
  """
  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :editable, :boolean, default: true
  attr :confirm, :boolean, default: true
  attr :marks, :map, default: %{}, doc: "a row's id to `:added` or `:changed`, as on a flow"

  def data_table(assigns) do
    ~H"""
    <div class="alternera-card" style="overflow:hidden">
      <table class="alternera-table" id={@id}>
        <thead>
          <tr>
            <th>What</th>
            <th>From</th>
            <th>To</th>
            <th>Sensitivity</th>
            <th>Note</th>
            <th :if={@editable}></th>
          </tr>
        </thead>
        <tbody>
          <tr :if={@rows == []}>
            <td colspan="6" class="alternera-page-note">Nothing listed yet.</td>
          </tr>
          <tr :for={{row, index} <- Enum.with_index(@rows)} id={"#{@id}-#{index}"}>
            <td>
              <strong>{row["what"]}</strong>
              <SpecMarks.change_badge change={@marks[row["id"]]} id={"#{@id}-#{index}-spec-change"} />
            </td>
            <td>{row["from"]}</td>
            <td>{row["to"]}</td>
            <td>{row["sensitivity"]}</td>
            <td>{row["note"]}</td>
            <td :if={@editable} class="text-right whitespace-nowrap">
              <button
                type="button"
                id={"#{@id}-#{index}-edit"}
                class="alternera-icon-btn"
                aria-label={"Edit the row #{row["what"]}"}
                phx-click="open_edit"
                phx-value-kind="data"
                phx-value-at={index}
              >
                <.icon name="hero-pencil-square" class="h-4 w-4" />
              </button>
              <button
                type="button"
                id={"#{@id}-#{index}-remove"}
                class="alternera-icon-btn"
                aria-label={"Remove the row #{row["what"]}"}
                title="Remove"
                phx-click="remove_data"
                phx-value-index={index}
                data-confirm={@confirm && "Remove the row #{row["what"]}?"}
              >
                <.icon name="hero-trash" class="h-4 w-4" />
              </button>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  @doc """
  The modal that adds a row of data that moves: what it is, where it comes
  from and goes to, how sensitive it is and a note, each with a hint.
  Given a `row` and its `index`, it edits that row in its place.
  """
  attr :id, :string, required: true
  attr :show, :boolean, required: true
  attr :error, :string, default: nil
  attr :on_cancel, :string, default: "close_add"
  attr :row, :map, default: nil, doc: "the row edited, or nil to add one"
  attr :index, :any, default: nil

  def add_data_modal(assigns) do
    assigns = assign(assigns, r: assigns.row || %{}, editing?: assigns.row != nil)

    ~H"""
    <.alternera_modal
      id={@id}
      show={@show}
      title={if(@editing?, do: "Edit data that moves", else: "Add data that moves")}
      on_cancel={@on_cancel}
      size="lg"
    >
      <:body>
        <form id={"#{@id}-form"} data-keep-typed phx-submit="add_data" class="space-y-4">
          <input :if={@editing?} type="hidden" name="index" value={@index} />
          <.callout :if={@error} id={"#{@id}-error"} kind={:error}>{@error}</.callout>
          <div>
            <.input
              id={"#{@id}-what"}
              name="data[what]"
              value={@r["what"]}
              label="What"
              placeholder="Customers"
              required
              aria-describedby={"#{@id}-what-hint"}
            />
            <.hint id={"#{@id}-what-hint"}>
              The kind of record or message that moves, such as customers or orders.
            </.hint>
          </div>
          <div class="grid grid-cols-1 sm:grid-cols-2 gap-4">
            <div>
              <.input
                id={"#{@id}-from"}
                name="data[from]"
                value={@r["from"]}
                label="From"
                aria-describedby={"#{@id}-from-hint"}
              />
              <.hint id={"#{@id}-from-hint"}>
                Where it comes from, and what it passes on the way when that matters.
              </.hint>
            </div>
            <div>
              <.input
                id={"#{@id}-to"}
                name="data[to]"
                value={@r["to"]}
                label="To"
                aria-describedby={"#{@id}-to-hint"}
              />
              <.hint id={"#{@id}-to-hint"}>Where it ends up.</.hint>
            </div>
          </div>
          <div>
            <.input
              id={"#{@id}-sensitivity"}
              name="data[sensitivity]"
              value={@r["sensitivity"] || "Business"}
              type="select"
              label="Sensitivity"
              options={
                ["Business", "Personal data", "Confidential", "Public"] ++
                  if(
                    @r["sensitivity"] in [
                      nil,
                      "",
                      "Business",
                      "Personal data",
                      "Confidential",
                      "Public"
                    ],
                    do: [],
                    else: [@r["sensitivity"]]
                  )
              }
              aria-describedby={"#{@id}-sensitivity-hint"}
            />
            <.hint id={"#{@id}-sensitivity-hint"}>
              Personal data when it says something about a person, such as a name, a mail address or a phone number.
            </.hint>
          </div>
          <div>
            <.input
              id={"#{@id}-note"}
              name="data[note]"
              value={@r["note"]}
              type="textarea"
              rows="2"
              label="Note"
              aria-describedby={"#{@id}-note-hint"}
            />
            <.hint id={"#{@id}-note-hint"}>
              Anything worth knowing: which fields, what is cut or changed on the way.
            </.hint>
          </div>
        </form>
      </:body>
      <:actions>
        <.alternera_button variant="secondary" phx-click={@on_cancel}>Cancel</.alternera_button>
        <.alternera_button
          id={"#{@id}-save"}
          type="submit"
          variant="primary"
          form={"#{@id}-form"}
        >
          {if @editing?, do: "Save", else: "Add"}
        </.alternera_button>
      </:actions>
    </.alternera_modal>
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
    <%!-- Empty, the note still sits in a card: a tab starts with one. --%>
    <div :if={@requests == []} class="alternera-card">
      <p class="alternera-page-note p-4" id={"#{@id}-empty"}>{@empty}</p>
    </div>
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
