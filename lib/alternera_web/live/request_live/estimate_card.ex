defmodule AlterneraWeb.RequestLive.EstimateCard do
  @moduledoc """
  The builder's estimate on a request's page (`Alternera.Intakes.Estimate`):
  its card on the builder's Plan tab, and the chip beside the status
  that says it to everyone once it is given.

  An estimate is optional: nothing asks for it and nothing waits for it.
  The card (`card/1`) goes by `mode/2`:

    * `:give`: no estimate yet: a form of its three lengths.
    * `:edit`: the same form with Save and Cancel, opened by Change
      estimate.
    * `:shown`: who estimated it and when, and the three values, with
      Change estimate until the request is built.
    * `:none`: a built or declined request that never had one.

  A requester can ask for an estimate before the build
  (`Intake.estimate_wanted`) and then accepts the one given
  (`Submissions.estimate_accepted/1`); `asked/2` says where that stands,
  and `next/1` is its part of the Next step card. None of it applies when
  the requester builds the request themselves.

  Who and when come from the request's history: every write of the
  estimate is an entry there (`:estimated`, `:estimate_changed`). Those
  who do not build the request have no Plan tab: they read the estimate
  in the chip and, through it, in the history.
  """

  use AlterneraWeb, :html

  import AlterneraWeb.RequestLive.Components, only: [person_name: 2, day: 1]

  alias Alternera.Intakes.Estimate
  alias Alternera.Intakes.Submissions
  alias AlterneraWeb.RequestLive.Builder

  # The statuses in which the builder gives or changes the estimate.
  @open [:submitted, :approved, :in_progress]

  @fields [
    {"until", "In production in", "5 working days"},
    {"agent", "Agent time", "4 hours"},
    {"people", "Your time", "3 hours"}
  ]

  @doc "What the card shows: `:give`, `:edit`, `:shown` or `:none`."
  @spec mode(map(), boolean()) :: :give | :edit | :shown | :none
  def mode(request, editing) do
    given = Estimate.given?(request.estimate)
    open = request.status in @open

    cond do
      open and not given -> :give
      open and editing -> :edit
      given -> :shown
      true -> :none
    end
  end

  @doc """
  Where an estimate the requester asked for stands, while the request is
  submitted, approved or in progress: `:missing` (none given yet),
  `:given` (to accept), `:changed` (accepted, and changed since) or
  `{:accepted, word}`. Nil when none was asked for, when the same person
  asks and builds (`same_person`), and outside those statuses.
  """
  @spec asked(map(), boolean()) :: :missing | :given | :changed | {:accepted, map()} | nil
  def asked(%{estimate_wanted: true, status: status} = request, false) when status in @open do
    accepted = Submissions.estimate_accepted(request)

    cond do
      accepted -> {:accepted, accepted}
      not Estimate.given?(request.estimate) -> :missing
      is_map(request.estimate_accepted) -> :changed
      true -> :given
    end
  end

  def asked(_request, _same_person), do: nil

  @doc "The request's estimate entries in its history, oldest first."
  @spec events(map()) :: [map()]
  def events(request) do
    request.events
    |> List.wrap()
    |> Enum.filter(&(&1.kind in [:estimated, :estimate_changed]))
    |> Enum.sort_by(& &1.inserted_at, DateTime)
  end

  @doc """
  The chip beside the status, `%{colour:, words:, title:}`. Once an
  estimate is given: how long until it runs in production, with the day
  it was last changed once it has been and "accepted" once the requester
  accepted it as it stands; `title` says the whole estimate, for those
  who have no Plan tab. Before that, only when the requester asked for
  one (`asked/2` is `:missing`): a gray chip that says so. Else nil.
  """
  @spec chip(map(), boolean()) ::
          %{colour: String.t(), words: String.t(), title: String.t()} | nil
  def chip(request, same_person) do
    asked = asked(request, same_person)

    cond do
      Estimate.given?(request.estimate) ->
        words =
          case Estimate.words(request.estimate, "until") do
            nil -> "Estimated"
            until -> "In production in #{until}"
          end

        changed =
          case request
               |> events()
               |> Enum.filter(&(&1.kind == :estimate_changed))
               |> List.last() do
            nil -> ""
            event -> " · changed #{day(event.inserted_at)}"
          end

        accepted = if match?({:accepted, _}, asked), do: " · accepted", else: ""

        %{
          colour: "sky",
          words: words <> changed <> accepted,
          title:
            "The estimate: #{Estimate.said(request.estimate)}. Click for it and each change of it in the history."
        }

      asked == :missing ->
        %{
          colour: "gray",
          words: "Estimate asked for",
          title:
            "#{person_name(request.requester, "The requester")} asked for an estimate before the build. None is given yet."
        }

      true ->
        nil
    end
  end

  @doc "Where the chip leads on Result and history: the newest estimate entry, else the history."
  @spec history_target(map()) :: String.t()
  def history_target(request) do
    case request |> events() |> List.last() do
      nil -> "request-history"
      event -> "request-event-#{event.id}"
    end
  end

  attr :request, :map, required: true
  attr :mode, :atom, required: true, doc: "`mode/2`"
  attr :errors, :map, default: %{}, doc: "field to `{message, the refused text}`"
  attr :from, :list, default: [], doc: "`Tasks.suggest_estimate/3`"
  attr :asked, :any, default: nil, doc: "`asked/2`"

  @doc "The Estimate card of the Plan tab."
  def card(assigns) do
    events = events(assigns.request)

    assigns =
      assign(assigns,
        estimate: assigns.request.estimate || %{},
        fields: @fields,
        first: List.first(events),
        last: if(length(events) > 1, do: List.last(events)),
        changeable: assigns.request.status in @open,
        requester: person_name(assigns.request.requester, "The requester")
      )

    ~H"""
    <div class="alternera-card alternera-check-card" id="request-estimate">
      <form :if={@mode in [:give, :edit]} id="estimate-form" phx-submit="save_estimate">
        <p class="alternera-card-lede" id="estimate-lede">
          <%= cond do %>
            <% @mode == :give and @asked -> %>
              {@requester} asked for an estimate before the build.
            <% @mode == :give -> %>
              Optional. Give it when you can; the requester sees it beside the status.
            <% @asked -> %>
              {@requester} sees the change beside the status and is asked to accept it again. It is kept in the history.
            <% true -> %>
              The requester sees the change beside the status, and it is kept in the history. Nobody is asked to approve again.
          <% end %>
        </p>
        <div class="alternera-estimate-fields">
          <.field
            :for={{field, label, placeholder} <- @fields}
            field={field}
            label={label}
            placeholder={placeholder}
            estimate={@estimate}
            error={@errors[field]}
          />
        </div>
        <p :if={@errors["_all"]} class="alternera-estimate-error" id="estimate-error">
          {elem(@errors["_all"], 0)}
        </p>
        <div class="flex items-center gap-2 mt-3">
          <button
            type="submit"
            id={if @mode == :give, do: "estimate-give", else: "estimate-save"}
            class="alternera-btn alternera-btn-primary alternera-btn-sm"
          >
            {if @mode == :give, do: "Save estimate", else: "Save"}
          </button>
          <button
            :if={@mode == :edit}
            type="button"
            id="estimate-cancel"
            class="alternera-btn alternera-btn-secondary alternera-btn-sm"
            phx-click="close_estimate"
          >
            Cancel
          </button>
        </div>
        <div :if={@from != []} class="alternera-card-foot" id="estimate-from">
          <span>{Builder.suggestion_line(@from)}</span>
        </div>
      </form>
      <div :if={@mode == :shown} id="request-estimate-shown">
        <p :if={@first} class="text-sm" id="request-estimate-by">
          {person_name(@first.actor, "The system")} estimated it on {day(@first.inserted_at)}.
          <span :if={@last} id="request-estimate-changed">
            Changed {day(@last.inserted_at)} by {person_name(@last.actor, "the system")}.
          </span>
        </p>
        <div id="request-estimate-values" class="mt-2">
          <.alternera_detail_list layout="grid" cols={3}>
            <:item :if={Estimate.words(@estimate, "until")} label="In production in">
              {Estimate.words(@estimate, "until")}
            </:item>
            <:item :if={Estimate.words(@estimate, "agent")} label="Agent time">
              {Estimate.words(@estimate, "agent")}
            </:item>
            <:item :if={Estimate.words(@estimate, "people")} label="People's time">
              {Estimate.words(@estimate, "people")}
            </:item>
          </.alternera_detail_list>
        </div>
        <button
          :if={@changeable}
          type="button"
          id="estimate-change"
          class="alternera-link-btn text-sm mt-3"
          phx-click="open_estimate"
        >
          Change estimate
        </button>
      </div>
      <.standing
        :if={@asked not in [nil, :missing]}
        asked={@asked}
        requester={@requester}
        id="plan-estimate"
      />
      <p :if={@mode == :none} class="alternera-page-note" id="request-estimate-none">
        No estimate was given.
      </p>
    </div>
    """
  end

  attr :request, :map, required: true
  attr :asked, :any, required: true, doc: "`asked/2`, not nil"
  attr :builder, :boolean, required: true, doc: "whether the reader builds the request"
  attr :can_accept, :boolean, required: true, doc: "`Submissions.may_accept_estimate?/2`"

  attr :is_requester, :boolean,
    default: false,
    doc: "whether the reader asked for the request: they accept it even when they can build"

  @doc """
  The part of the Next step card for an estimate the requester asked
  for: the builder is sent to the Plan tab to give one, the requester (or
  a tenant admin who does not build it) accepts the one given, and
  everyone reads who waits for whom.
  """
  def next(assigns) do
    assigns =
      assign(assigns,
        estimate: assigns.request.estimate || %{},
        requester: person_name(assigns.request.requester, "The requester"),
        maker: person_name(assigns.request.assignee, "the builder"),
        accepts: assigns.can_accept and (assigns.is_requester or not assigns.builder)
      )

    ~H"""
    <div class="mb-3" id="request-estimate-step">
      <%= cond do %>
        <% @asked == :missing and @builder -> %>
          <p class="text-sm font-semibold text-gray-900 dark:text-white" id="estimate-title">
            Give an estimate
          </p>
          <p class="text-sm">{@requester} asked for one before the build.</p>
          <button
            type="button"
            id="estimate-open-plan"
            class="alternera-btn alternera-btn-primary alternera-btn-sm mt-2"
            phx-click="go_to_check"
            phx-value-tab="plan"
            phx-value-to="estimate-until"
          >
            Open the plan
          </button>
        <% @asked == :missing -> %>
          <p class="alternera-page-note" id="estimate-waiting-builder">
            Waiting for {@maker} to give an estimate.
          </p>
        <% @asked in [:given, :changed] and @accepts -> %>
          <p class="text-sm font-semibold text-gray-900 dark:text-white" id="estimate-title">
            Accept the estimate
          </p>
          <p :if={@asked == :changed} class="text-sm" id="estimate-changed-since">
            It changed since you accepted it.
          </p>
          <div id="estimate-to-accept" class="mt-1">
            <.alternera_detail_list layout="rows" size="xs">
              <:item :if={Estimate.words(@estimate, "until")} label="In production in">
                {Estimate.words(@estimate, "until")}
              </:item>
              <:item :if={Estimate.words(@estimate, "agent")} label="Agent time">
                {Estimate.words(@estimate, "agent")}
              </:item>
              <:item :if={Estimate.words(@estimate, "people")} label="People's time">
                {Estimate.words(@estimate, "people")}
              </:item>
            </.alternera_detail_list>
          </div>
          <button
            type="button"
            id="estimate-accept"
            class="alternera-btn alternera-btn-primary alternera-btn-sm mt-2"
            phx-click="accept_estimate"
          >
            Accept estimate
          </button>
        <% true -> %>
          <.standing asked={@asked} requester={@requester} id="estimate" />
      <% end %>
    </div>
    """
  end

  # Who accepted the estimate, or who is waited for.
  attr :asked, :any, required: true
  attr :requester, :string, required: true
  attr :id, :string, required: true, doc: "the line's id is this and `-accepted` or `-waiting`"

  defp standing(%{asked: {:accepted, word}} = assigns) do
    assigns = assign(assigns, :word, word)

    ~H"""
    <p class="alternera-page-note" id={"#{@id}-accepted"}>
      {@word["name"] || @requester} accepted the estimate on {day(@word["at"])}.
    </p>
    """
  end

  defp standing(assigns) do
    ~H"""
    <p class="alternera-page-note" id={"#{@id}-waiting"}>
      Waiting for {@requester} to accept the estimate{if @asked == :changed,
        do: " again: it changed since they accepted it"}.
    </p>
    """
  end

  # One of the estimate's lengths, typed (`"1 week"`), with the usual ones
  # offered as the text is written.
  attr :field, :string, required: true
  attr :label, :string, required: true
  attr :placeholder, :string, required: true
  attr :estimate, :map, required: true
  attr :error, :any, default: nil, doc: "`{message, the refused text}`"

  defp field(assigns) do
    {error, text} =
      case assigns.error do
        {message, refused} -> {message, refused}
        nil -> {nil, Builder.estimate_text(assigns.estimate, assigns.field)}
      end

    assigns =
      assign(assigns,
        error: error,
        text: text,
        counted: Builder.counted_as(assigns.estimate, assigns.field),
        choices: choices(assigns.field)
      )

    ~H"""
    <div class="alternera-estimate-field" data-field={@field}>
      <label for={"estimate-#{@field}"}>{@label}</label>
      <input
        type="text"
        id={"estimate-#{@field}"}
        name={"estimate[#{@field}]"}
        value={@text}
        placeholder={@placeholder}
        list={"estimate-#{@field}-choices"}
        autocomplete="off"
        aria-invalid={@error && "true"}
        aria-describedby={"estimate-#{@field}-note"}
        class={["alternera-input-sm w-full", @error && "alternera-input-error"]}
      />
      <datalist id={"estimate-#{@field}-choices"}>
        <option :for={choice <- @choices} value={choice} />
      </datalist>
      <small :if={@error} id={"estimate-#{@field}-note"} class="alternera-estimate-error">
        {@error}
      </small>
      <small :if={!@error} id={"estimate-#{@field}-note"} class="alternera-estimate-note">
        {@counted}
      </small>
    </div>
    """
  end

  defp choices("until"), do: Builder.until_choices()
  defp choices("agent"), do: Builder.agent_choices()
  defp choices("people"), do: Builder.people_choices()
end
