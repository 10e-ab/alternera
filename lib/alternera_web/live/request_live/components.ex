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

  def value_words(key, value, fields, _names) do
    case Enum.find(fields, &(&1["key"] == key)) do
      nil -> Markdown.plain(value)
      field -> Answers.display(field, value)
    end
  end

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
  The request's picture for `Picture.landscape/1`: the systems that send
  on the left, the others on the right, and its flows (or one planned
  chip, "To be built") from the senders to the rest, all planned: nothing
  of a request runs yet. `systems` are `%{id:, name:, kind:, role:}`.
  """
  def picture(systems, flows, href) do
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

    {left, right} = Enum.split_with(systems, &(&1.role == "sends"))
    from = Enum.map(left, & &1.id)
    to = Enum.map(right, & &1.id)

    chips =
      case flows do
        [] ->
          [%{id: "new", name: "To be built", planned: true, from: from, to: to}]

        flows ->
          flows
          |> Enum.with_index()
          |> Enum.map(fn {flow, i} ->
            %{id: "flow-#{i}", name: flow["name"], planned: true, from: from, to: to}
          end)
      end

    %{left: Enum.map(left, node), right: Enum.map(right, node), flows: chips}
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
