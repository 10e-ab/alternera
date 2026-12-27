defmodule AlterneraWeb.RequestLive.DraftTokens do
  @moduledoc """
  "Call it from outside" on a request's Pipeline drafts tab: the draft tokens
  (`Pipelines.DraftTokens`) a tool such as an API client sends in the
  `Alternera-Draft` header to run the request's drafts.

  A new token is shown once, as the whole header line, and is gone when it is
  dismissed or the tab is left. The component holds it in its own assigns
  alone. With release control on, a token may instead stand for the last saved
  version of every pipeline.

  Without a draft there is nothing to make a token for, and the section shows
  only while a token still works, so that it can be ended.

  It is a tenant admin's and a developer's: `RequestLive.Show` draws it for
  them, and the token's own policies decide each read and write.
  """

  use AlterneraWeb, :live_component

  import AlterneraWeb.RequestLive.Components, only: [day: 1]

  alias Alternera.ErrorMessage
  alias Alternera.Pipelines.DraftToken
  alias Alternera.Pipelines.DraftTokens
  alias Alternera.Pipelines.Releases

  @days [1, 7, 14, 30]

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:new_token, fn -> nil end)
     |> assign_new(:error, fn -> nil end)
     |> assign_new(:form, &blank_form/0)
     |> assign(:release_control?, Releases.control?(assigns.tenant_id))
     |> assign(:sites, DraftTokens.accepting_sites(assigns.tenant_id, assigns.current_user))
     |> load()
     |> show()}
  end

  # Once shown it stays: ending the last token leaves its row to be read.
  defp show(socket) do
    %{drafts?: drafts?, rows: rows, error: error} = socket.assigns
    needed? = drafts? or error != nil or Enum.any?(rows, &(&1.state == :working))
    assign(socket, :shown?, Map.get(socket.assigns, :shown?, false) or needed?)
  end

  defp blank_form,
    do: %{"name" => "", "days" => to_string(DraftToken.default_days()), "kind" => "request"}

  defp load(socket) do
    %{tenant_id: tenant_id, request_id: request_id, current_user: user} = socket.assigns

    case DraftTokens.for_request(tenant_id, request_id, user) do
      {:ok, rows} ->
        assign(socket, :rows, rows)

      # Logged where it was read.
      {:error, _error} ->
        assign(socket, rows: [], error: "The tokens could not be read. Open the tab again.")
    end
  end

  @impl true
  def handle_event("token_form", %{"token" => params}, socket),
    do: {:noreply, assign(socket, form: Map.merge(socket.assigns.form, params), error: nil)}

  def handle_event("make_token", %{"token" => params}, socket) do
    %{tenant_id: tenant_id, request_id: request_id, current_user: user} = socket.assigns
    kind = if params["kind"] == "saved", do: :saved, else: :request

    attrs = %{
      kind: kind,
      intake_id: if(kind == :request, do: request_id),
      name: params["name"],
      days: params["days"]
    }

    case DraftTokens.make(tenant_id, attrs, user) do
      {:ok, record, token} ->
        {:noreply,
         socket
         |> assign(new_token: %{id: record.id, name: record.name, token: token}, error: nil)
         |> assign(:form, blank_form())
         |> load()}

      # Logged where it was refused.
      {:error, error} ->
        {:noreply,
         assign(socket,
           form: Map.merge(socket.assigns.form, params),
           error: "No token was made: " <> ErrorMessage.human(error)
         )}
    end
  end

  def handle_event("dismiss_token", _params, socket),
    do: {:noreply, assign(socket, :new_token, nil)}

  def handle_event("end_token", %{"id" => id}, socket) do
    case DraftTokens.end_now(socket.assigns.tenant_id, id, socket.assigns.current_user) do
      :ok ->
        shown = socket.assigns.new_token
        shown = if shown && shown.id == id, do: nil, else: shown
        {:noreply, socket |> assign(new_token: shown, error: nil) |> load()}

      {:error, error} ->
        {:noreply,
         socket
         |> assign(:error, "The token was not ended: " <> ErrorMessage.human(error))
         |> load()}
    end
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, days: @days, can_make?: assigns.open and assigns.drafts?)

    ~H"""
    <section id={@id} class={["mt-8", !@shown? && "hidden"]}>
      <h2 class="alternera-page-h2 flex items-center gap-1.5">
        Call it from outside <.help_link topic={:draft_tokens} />
      </h2>
      <p class="alternera-page-note mb-3">
        Run this request's drafts from your own API client: send its calls with a token in the
        Alternera-Draft header, beside the client's own key or other sign-in. A token does not work
        alone. Calls without it run what is live.
      </p>

      <div class="alternera-card px-5 py-4 space-y-4">
        <p id={"#{@id}-where"} class="text-sm">
          <%= if @sites == [] do %>
            No reverse site accepts draft calls. A tenant admin switches on <b>Accept draft calls</b>
            on a site. Calls through the forward proxy need no switch.
          <% else %>
            Reverse sites that accept draft calls: <b>{Enum.join(@sites, ", ")}</b>. Calls through
            the forward proxy need no switch.
          <% end %>
        </p>

        <div :if={@new_token} id={"#{@id}-new"} class="space-y-2">
          <.callout kind={:warning} size={:sm}>
            <:title>Copy the header for "{@new_token.name}" now</:title>
            It won't be shown again. Whoever has it runs this draft as you allow it, and the
            draft's steps call the real systems.
          </.callout>
          <.code_block
            id={"#{@id}-new-value"}
            title="Copy the header"
            label="Header"
            phx-no-format
          >Alternera-Draft: {@new_token.token}</.code_block>
          <button
            type="button"
            id={"#{@id}-dismiss"}
            phx-click="dismiss_token"
            phx-target={@myself}
            class="alternera-btn alternera-btn-secondary alternera-btn-xs"
          >
            I have copied it
          </button>
        </div>

        <ul :if={@rows != []} id={"#{@id}-list"} class="space-y-2">
          <li
            :for={row <- @rows}
            id={"#{@id}-row-#{row.token.id}"}
            class="flex flex-wrap items-center gap-x-2 gap-y-1"
          >
            <span class="text-sm text-gray-900 dark:text-white break-all">{row.token.name}</span>
            <code class="font-mono text-xs text-gray-500 dark:text-gray-300">
              {row.token.token_hint}…
            </code>
            <.alternera_badge color={state_colour(row, @drafts?)} variant="pill">
              {state_word(row, @drafts?)}
            </.alternera_badge>
            <span class="text-xs text-gray-500 dark:text-gray-300">{about(row)}</span>
            <.alternera_button
              :if={row.state == :working and (row.mine? or @can_admin)}
              id={"#{@id}-end-#{row.token.id}"}
              variant="danger-outline"
              size="xs"
              class="ml-auto"
              phx-click="end_token"
              phx-value-id={row.token.id}
              phx-target={@myself}
              data-confirm={"End the token #{row.token.name}? Calls that send it are refused from then on."}
            >
              End
            </.alternera_button>
          </li>
        </ul>

        <form
          :if={@can_make?}
          id={"#{@id}-form"}
          phx-change="token_form"
          phx-submit="make_token"
          phx-target={@myself}
          class="flex flex-wrap items-center gap-2"
        >
          <input
            type="text"
            id={"#{@id}-name"}
            name="token[name]"
            value={@form["name"]}
            required
            maxlength="100"
            autocomplete="off"
            placeholder="What it is for"
            aria-label="What the token is for"
            class={["alternera-input-sm flex-1 min-w-[10rem]", @error && "alternera-input-error"]}
          />
          <select
            :if={@release_control?}
            id={"#{@id}-kind"}
            name="token[kind]"
            aria-label="What the token runs"
            class="alternera-input-sm"
          >
            <option value="request" selected={@form["kind"] == "request"}>
              This request's drafts
            </option>
            <option value="saved" selected={@form["kind"] == "saved"}>
              Last saved version
            </option>
          </select>
          <select
            id={"#{@id}-days"}
            name="token[days]"
            aria-label="How long the token works"
            class="alternera-input-sm"
          >
            <option :for={n <- @days} value={n} selected={@form["days"] == to_string(n)}>
              {if n == 1, do: "1 day", else: "#{n} days"}
            </option>
          </select>
          <button
            type="submit"
            id={"#{@id}-make"}
            class="alternera-btn alternera-btn-secondary alternera-btn-sm"
          >
            Make a token
          </button>
        </form>
        <p :if={@can_make? and has_one?(@rows, @form["kind"])} class="alternera-page-note">
          You have a token for this. A new one ends it.
        </p>
        <p :if={!@open} class="alternera-page-note">
          The request is closed, so its tokens have ended and no new one can be made.
        </p>
        <p :if={@open and !@drafts?} id={"#{@id}-no-draft"} class="alternera-page-note">
          The request holds no draft, so a token for it runs nothing, and no new one can be made.
        </p>
        <p
          :if={@error}
          id={"#{@id}-error"}
          role="alert"
          class="text-xs text-red-700 dark:text-red-300"
        >
          {@error}
        </p>
      </div>
    </section>
    """
  end

  defp has_one?(rows, kind),
    do: Enum.any?(rows, &(&1.mine? and &1.state == :working and to_string(&1.token.kind) == kind))

  defp state_colour(row, drafts?),
    do: if(state_word(row, drafts?) == "Works", do: "sky", else: "gray")

  defp state_word(%{state: :working, token: %{kind: :request}}, false), do: "Runs nothing"
  defp state_word(%{state: :working}, _drafts?), do: "Works"
  defp state_word(%{state: :expired}, _drafts?), do: "Expired"
  defp state_word(%{state: :ended}, _drafts?), do: "Ended"

  defp about(%{token: token, state: state} = row) do
    [
      if(token.kind == :saved, do: "last saved version"),
      if(!row.mine?, do: row.owner),
      when_words(state, token),
      if(token.first_used_at, do: "first used #{day(token.first_used_at)}", else: "not used yet")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp when_words(:working, token), do: "until #{day(token.expires_at)}"
  defp when_words(:expired, token), do: "expired #{day(token.expires_at)}"
  defp when_words(:ended, token), do: "ended #{day(token.ended_at)}#{why(token.ended_reason)}"

  defp why(:replaced), do: ", a new one took its place"
  defp why(:request_closed), do: ", the request was closed"
  defp why(_by_person), do: ""
end
