defmodule AlterneraWeb.RequestLive.New do
  @moduledoc """
  The start of a request, `/requests/new` (`intake-page.html`, state 1):
  "What do you need?", a box for a paragraph or a pasted mail, the request
  types as a segmented choice, and two ways on.

    * **Draft the request** starts a draft that keeps the text
      (`Intake.source_text`) and opens it with the assistant asked to
      draft it: the question lands in the assistant's box for the user to
      send, and the assistant fills the draft in with `update_request`,
      every field it writes marked as drafted until a person changes it.
      Where the assistant is not available, the draft opens with the text
      kept for the person to write from.
    * **Start with an empty page** starts a draft with nothing but a title,
      and what was typed kept as its first message.

  `?system=<id or key>` (a system page's "New request about the …") names
  that system on the request it starts.

  **Changes the spec** (shown when the tenant has specs; `?spec=<id>`
  fills it in) names the spec the request changes, picked by name: the
  request then starts with that spec's systems, flows and data rows, and
  its changes to them are written to the spec when it is built
  (`Alternera.Intakes.Changes.CopyFromSpec`, `LandInSpec`). Left empty,
  the request changes no spec. A name that is no spec's is refused.

  Any member of the tenant starts their own requests.
  """

  use AlterneraWeb, :live_view

  import Alternera.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  require Logger

  alias Alternera.Conversations.Threads
  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.Systems
  alias Alternera.Specs.Library, as: Specs
  alias AlterneraWeb.Components.RecordPage
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @example """
  Hi, could you help us get rid of the manual order entry? Today two of us type the web shop orders into the ERP every morning, about 400 a day and many more in November. We would like every paid order to show up in the ERP as a sales order within a minute. The ERP needs our customer number, which is in the CRM. We would like this running by 15 January. Thanks, Anna
  """

  @impl true
  def mount(params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    types = list_types(tenant_id, user)
    specs = list_specs(tenant_id, user)

    {:ok,
     socket
     |> assign(:page_title, "New request")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(:types, types)
     |> assign(:type_id, first_type(types, specs, params["spec"]))
     |> assign(:text, "")
     |> assign(:specs, specs)
     |> assign(:spec_name, spec_named(specs, params["spec"]))
     |> assign(:system, named_system(tenant_id, user, params["system"]))
     |> assign(:error, nil)}
  end

  defp named_system(nil, _user, _id), do: nil
  defp named_system(_tenant_id, _user, nil), do: nil

  defp named_system(tenant_id, user, id) when is_binary(id) do
    case Systems.get(tenant_id, user, id) do
      {:ok, system} ->
        system

      {:error, error} ->
        Logger.error(
          "Requests: failed to read the system #{inspect(id)} to name: #{inspect(error)}"
        )

        nil
    end
  end

  defp named_system(_tenant_id, _user, _id), do: nil

  # The system the page was opened from, named on the new request.
  defp name_system(request, _user, nil), do: request

  # A request that starts from a spec has that spec's systems already.
  defp name_system(request, user, system) do
    systems =
      if Enum.any?(request.systems, &(&1["id"] == system.id)),
        do: request.systems,
        else: request.systems ++ [%{"id" => system.id, "role" => "other"}]

    case Submissions.save(request, user, %{systems: systems}) do
      {:ok, request} ->
        request

      {:error, error} ->
        Logger.error(
          "Requests: failed to name the system #{system.id} on #{request.id}: #{inspect(error)}"
        )

        request
    end
  end

  # The type picked at the start. A spec (`?spec=`) that pipelines carry
  # out already is changed; anything else starts as the first type.
  defp first_type(types, specs, spec_id) do
    built? = Enum.any?(specs, fn {id, _name, pipelines?} -> id == spec_id and pipelines? end)
    change = if built?, do: Enum.find(types, &(&1.default_key == "flow_change"))
    type = change || List.first(types)
    type && type.id
  end

  # The tenant's specs a request may change, as `{id, name, whether a
  # pipeline carries it out}` by name.
  defp list_specs(nil, _user), do: []

  defp list_specs(tenant_id, user) do
    case Specs.list(tenant_id, user) do
      {:ok, specs} ->
        Enum.map(specs, &{&1.spec.id, &1.spec.name, &1.pipelines != []})

      {:error, error} ->
        Logger.error("Requests: failed to list the specs of #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  # The name of the spec `?spec=` names by id, to start the picker with.
  defp spec_named(specs, id) when is_binary(id),
    do: Enum.find_value(specs, "", fn {spec_id, name, _} -> spec_id == id && name end)

  defp spec_named(_specs, _id), do: ""

  # The spec the picker names: none when it is empty, else the one of
  # that name, whatever its case.
  defp picked_spec(specs, name) do
    wanted = name |> to_string() |> String.trim() |> String.downcase()

    cond do
      wanted == "" ->
        {:ok, nil}

      found = Enum.find(specs, fn {_id, name, _} -> String.downcase(name) == wanted end) ->
        {:ok, elem(found, 0)}

      true ->
        {:error,
         "There is no spec named #{String.trim(name)}. Pick one of the list, or leave it empty."}
    end
  end

  defp list_types(nil, _user), do: []

  defp list_types(tenant_id, user) do
    case Types.list(tenant_id, user) do
      {:ok, types} ->
        order = ~w(new_integration new_api_consumer flow_change)

        types
        |> Enum.filter(&(is_nil(&1.archived_at) and &1.current_version > 0))
        |> Enum.sort_by(
          &{Enum.find_index(order, fn key -> key == &1.default_key end) || 99, &1.name}
        )

      {:error, error} ->
        Logger.error(
          "Requests: failed to list the request types of #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  @impl true
  def handle_event("type", %{"type" => id}, socket), do: {:noreply, assign(socket, :type_id, id)}

  def handle_event("change", %{"text" => text} = params, socket),
    do:
      {:noreply,
       assign(socket, text: text, spec_name: Map.get(params, "spec", socket.assigns.spec_name))}

  # The editor keeps its own text (phx-update="ignore"): the example is
  # put into it with "prose-reset".
  def handle_event("example", _params, socket) do
    text = String.trim(@example)

    {:noreply,
     socket
     |> assign(:text, text)
     |> push_event("prose-reset", %{id: "request-text", value: text})}
  end

  def handle_event("draft", %{"text" => text} = params, socket) do
    text = String.trim(text)
    socket = assign(socket, :spec_name, Map.get(params, "spec", socket.assigns.spec_name))

    if text == "" do
      {:noreply, assign(socket, text: text, error: "Write what you need, or paste the mail.")}
    else
      # `draft`: the request opens with the assistant asked to draft it.
      start(socket, title_from(text), text, %{"draft" => "1"})
    end
  end

  def handle_event("empty", _params, socket) do
    case String.trim(socket.assigns.text) do
      "" -> start(socket, "New request", nil, %{})
      text -> start(socket, title_from(text), text, %{})
    end
  end

  defp start(%{assigns: %{type_id: nil}} = socket, _title, _text, _params),
    do:
      {:noreply,
       assign(
         socket,
         :error,
         "There is no request type to start from. A tenant admin or a developer adds one."
       )}

  defp start(socket, title, text, params) do
    case picked_spec(socket.assigns.specs, socket.assigns.spec_name) do
      {:ok, spec_id} -> start(socket, title, text, spec_id, params)
      {:error, sentence} -> {:noreply, assign(socket, :error, sentence)}
    end
  end

  defp start(socket, title, text, spec_id, params) do
    %{tenant_id: tenant_id, current_user: user, type_id: type_id} = socket.assigns

    result =
      Submissions.start(tenant_id, user, type_id, title, %{},
        source_text: text,
        spec_id: spec_id
      )

    case result do
      {:ok, request} ->
        request = name_system(request, user, socket.assigns.system)

        case Threads.record_source(request, user) do
          {:ok, _message} ->
            :ok

          {:error, error} ->
            Logger.error(
              "Requests: failed to keep the text of #{request.id} as its first message: #{inspect(error)}"
            )
        end

        {:noreply,
         push_navigate(socket,
           to:
             SystemsComponents.href(
               socket.assigns.tenant_query,
               "/requests/#{request.id}",
               params
             )
         )}

      {:error, error} ->
        Logger.error("Requests: failed to start a request in #{tenant_id}: #{inspect(error)}")

        {:noreply,
         assign(socket, :error, "The request was not started: " <> ErrorMessage.human(error))}
    end
  end

  # The first line, cut at a word, as a working title the draft replaces.
  defp title_from(text) do
    # The first line as it reads: a heading's `#` or a bold's `**` is not
    # part of the title.
    line = text |> String.split("\n", parts: 2) |> hd() |> AlterneraWeb.Markdown.plain_line()

    if String.length(line) <= 80,
      do: line,
      else: line |> String.slice(0, 80) |> String.replace(~r/\s+\S*$/, "") |> Kernel.<>("…")
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      page={:record}
      flash={@flash}
      current_scope={@current_scope}
      current_user={@current_user}
      user_tenants={@user_tenants}
      environment_picker={assigns[:environment_picker]}
      default_tenant_id={@default_tenant_id}
      static_changed?={@static_changed?}
      alerts_count={assigns[:alerts_count]}
      current_uri={SystemsComponents.href(@tenant_query, "/requests/new")}
      active_section={:specs}
    >
      <:heading
        :let={crumbs}
        crumbs={[
          {"Specs", SystemsComponents.href(@tenant_query, "/specs")},
          {"Requests", SystemsComponents.href(@tenant_query, "/work")}
        ]}
      >
        <.page_heading
          title="What do you need?"
          crumbs={crumbs}
        >
          <.help_link topic={:requests} />
        </.page_heading>
      </:heading>
      <:lede>
        <p>
          Describe it in your own words, or paste the mail or chat where it was asked for. The assistant turns it into a request you can check and complete.
        </p>
      </:lede>
      <div class="alternera-page alternera-request-start" id="request-start">
        <p :if={@system} class="alternera-page-note mb-3" id="request-system">
          About the system <strong>{@system.name}</strong>: the request names it.
        </p>

        <.callout :if={@error} kind={:error} id="request-start-error" class="mb-3">{@error}</.callout>

        <form id="request-start-form" phx-change="change" phx-submit="draft">
          <%!-- Markdown, as the request's first message is shown; the
               editor's textarea is the form's text. --%>
          <RecordPage.prose_field
            id="request-text"
            name="text"
            value={@text}
            label="What you need"
            empty="For example: we want orders from the web shop to end up in the ERP by themselves …"
            composer
            send="drafts the request"
            debounce="300"
          />

          <div class="flex flex-wrap items-center gap-3 mt-3">
            <div
              :if={@types != []}
              class="alternera-segmented"
              role="radiogroup"
              aria-label="Type of request"
            >
              <button
                :for={type <- @types}
                type="button"
                id={"request-type-#{type.key}"}
                class="alternera-segment px-3"
                role="radio"
                aria-checked={to_string(@type_id == type.id)}
                phx-click="type"
                phx-value-type={type.id}
              >
                {type.name}
              </button>
            </div>
            <span class="grow"></span>
            <button type="button" id="request-example" class="alternera-link-btn" phx-click="example">
              Paste an example mail
            </button>
          </div>

          <div :if={@specs != []} class="mt-4 max-w-md" id="request-spec">
            <label for="request-spec-name" class="block text-sm font-semibold leading-6">
              Changes the spec
            </label>
            <.suggest_input
              id="request-spec-name"
              name="spec"
              value={@spec_name}
              suggestions={Enum.map(@specs, &elem(&1, 1))}
              placeholder="None: type part of a spec's name to pick one"
              class="alternera-input w-full"
              wrapper_class="mt-1"
            />
            <p class="alternera-page-note mt-1">
              The request starts with that spec's systems, flows and data. What you change there is written to the spec when the request is built.
            </p>
          </div>

          <div class="flex gap-2 mt-4">
            <button type="submit" id="request-draft" class="alternera-btn alternera-btn-primary">
              Draft the request
            </button>
            <button
              type="button"
              id="request-empty"
              class="alternera-btn alternera-btn-secondary"
              phx-click="empty"
            >
              Start with an empty page
            </button>
          </div>
        </form>

        <ol class="alternera-request-steps" aria-label="How a request goes">
          <li>
            <b>You describe the need</b><span>A paragraph or a pasted mail is enough to start.</span>
          </li>
          <li>
            <b>You check the draft</b><span>Edit anything by clicking it. Answer what is missing.</span>
          </li>
          <li>
            <b>The team takes it from there</b><span>They ask if something is unclear, then build it.</span>
          </li>
        </ol>
      </div>
    </Layouts.app>
    """
  end
end
