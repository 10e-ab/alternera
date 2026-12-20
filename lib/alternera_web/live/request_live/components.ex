defmodule AlterneraWeb.RequestLive.Components do
  @moduledoc """
  What the Work list, the start screen and a request's page share (plan 072
  phase 3, `intake-page.html`): which fields go on which tab, what is
  missing, the status pill, people's names, the answer controls of the
  Technical details tab, and the picture of a request's systems.

  A request is an `Alternera.Intakes.Intake`. Its long answers are the
  prose of **The request** tab; every other answer is a row of
  **Technical details**; its systems, flows and data rows are **Systems
  and data**.
  """

  use Phoenix.Component

  alias Alternera.Intakes.Answers
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Form
  alias Alternera.Intakes.Submissions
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

  @doc "The long answers: the prose of The request tab."
  def prose_fields(intake), do: Enum.filter(shown(intake), &(&1["type"] == "long_text"))

  @doc "Every other answer: the rows of Technical details."
  def detail_fields(intake), do: Enum.reject(shown(intake), &(&1["type"] == "long_text"))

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

  @doc "The tab a field is on: `request` for long answers, `technical` otherwise."
  def tab_of(%{"type" => "long_text"}), do: "request"
  def tab_of(_field), do: "technical"

  @doc """
  A tab's mark: `:done` (a dot in sky) when nothing required on it is
  missing, `:missing` (orange) when something is, nil for a tab without
  questions.
  """
  def tab_mark(intake, "systems"),
    do: if(intake.systems == [], do: :missing, else: :done)

  def tab_mark(intake, tab) when tab in ["request", "technical"] do
    fields = Enum.filter(shown(intake), &(tab_of(&1) == tab))

    cond do
      fields == [] -> nil
      Enum.any?(missing(intake), &(tab_of(&1) == tab)) -> :missing
      true -> :done
    end
  end

  def tab_mark(_intake, _tab), do: nil

  @doc "The status pill's colour and words."
  def status_pill(status), do: {Flow.color(status), Flow.label(status)}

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

  @doc "Whether `user` may write the request's answers now."
  def can_edit?(intake, user, can_admin),
    do: Flow.editable?(intake.status) and (can_admin or requester?(intake, user))

  @doc """
  The last "needs information" note: `{who, when, note}` from the history,
  the builder's question, or nil.
  """
  def question(%{status: :needs_information, events: events}) when is_list(events) do
    events
    |> Enum.filter(&(&1.kind == :status and &1.to_status == :needs_information))
    |> Enum.max_by(& &1.inserted_at, DateTime, fn -> nil end)
    |> case do
      nil -> nil
      event -> {person_name(event.actor, "Someone"), event.inserted_at, event.note}
    end
  end

  def question(_intake), do: nil

  attr :id, :string, required: true
  attr :request, :map, required: true
  attr :can_admin, :boolean, default: false
  attr :missing, :integer, default: 0

  @doc """
  Says why the answers cannot be changed (they are locked once the request
  is submitted, `Flow.editable?/1`), and offers a tenant admin the way to
  open them again: sending the request back as "needs information".
  """
  def answers_locked(assigns) do
    ~H"""
    <AlterneraWeb.Components.Callout.callout id={@id} kind={:info} class="mb-4">
      <:title>The answers are locked</:title>
      <p>
        They are fixed once a request is submitted, and this one is {String.downcase(
          Flow.label(@request.status)
        )}.<span :if={@missing > 0}>{@missing} still {if @missing == 1, do: "needs", else: "need"} an answer.</span>
        <%= if @can_admin and :needs_information in Flow.next(@request.status) do %>
          Send it back as needing information, saying what is missing; then you or the requester fill them in and submit again.
        <% else %>
          The builder can send it back as needing information, and then they can be filled in.
        <% end %>
      </p>
      <form
        :if={@can_admin and :needs_information in Flow.next(@request.status)}
        id={"#{@id}-form"}
        phx-submit="move"
        class="mt-2"
      >
        <input type="hidden" name="to" value="needs_information" />
        <textarea
          id={"#{@id}-note"}
          name="note"
          rows="2"
          required
          class="alternera-input-sm w-full"
          aria-label="What is missing"
          placeholder="What is missing, for the requester: they see this on the request"
        ></textarea>
        <button
          type="submit"
          id={"#{@id}-reopen"}
          class="alternera-btn alternera-btn-secondary alternera-btn-sm mt-2"
        >
          Send it back to fill in
        </button>
      </form>
    </AlterneraWeb.Components.Callout.callout>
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
