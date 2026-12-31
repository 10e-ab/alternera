defmodule AlterneraWeb.Components.ApiDocsPanel do
  @moduledoc """
  An API definition as browsable API docs (Swagger UI): the panel the
  definition's editor shows as its Docs sub-tab (`Workbench.ApiDefinitionItem`),
  the Docs tab of its own (`Workbench.ApiDocsItem`) and the Docs page
  (`PipelinesLive.ApiDocsLive`) all draw, for everyone who may read the
  definition.

    * **Version**: the saved definition, or a release of it
      (`Versions.index/1`), read again when `revision` changes (a save).
      The panel starts on `version`, and moves when it is given another. A
      host that keeps the pick gives a `keep_version`, which comes back as
      `{:api_docs_version, keep_version, version}` on each: a Workbench
      tab, which draws the panel again each time it is selected (its key),
      and the page, whose Open in Workbench opens the tab at it.
    * **The docs**: the `ApiDocs` hook (`assets/js/hooks/api_docs.js`) loads
      the separate bundle (`assets/js/api_docs.js`), asks for the document
      (`api_docs_document`) and draws it. The document is what a Serve API
      step serves (`ApiDefinitions.StepSettings.served/3`: registry schemas
      and examples written in), its Servers the definition's hosts
      (`OpenApi.with_hosts/2`).
    * **Try it out**, for the roles that may replay (`TestWriteAccess`):
      the hook pushes `api_docs_try` and the request is sent here
      (`Components.ApiDocsTry`, `Proxy.ReplayExecutor`), answered with an
      `api_docs_try_result` event. It runs in the environment picked
      above the docs (`ApiDocsTry.environments/2`, Live for none), which
      starts on the first that follows saves.
    * **operation**: `"METHOD /path"`, the operation the docs open at and
      scroll to; a change of it moves there without drawing the docs again.

  The panel's own DOM ids start with its `id`
  (`<id>-panel`, `<id>-version`); two panels on one page need two ids.
  """

  use AlterneraWeb, :live_component

  require Logger

  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.ApiDefinitions.OpenApi
  alias Alternera.Pipelines.ApiDefinitions.StepSettings
  alias Alternera.Pipelines.ApiDefinitions.Versions
  alias Alternera.Pipelines.Semver
  alias Alternera.Proxy.ReplayExecutor
  alias AlterneraWeb.Components.ApiDocsTry
  alias AlterneraWeb.PipelinesLive.ApiDefinitionForm
  alias AlterneraWeb.TestWriteAccess

  @log "[ApiDocsPanel]"

  @doc """
  `value` when it names an operation as the panel takes one
  (`"METHOD /path"`), else nil: what a page address or a Workbench key
  says is read through this.
  """
  @spec operation(term()) :: String.t() | nil
  def operation(value) when is_binary(value) do
    if Regex.match?(~r{\A[A-Za-z]+ /\S*\z}, value), do: value
  end

  def operation(_value), do: nil

  @impl true
  def mount(socket),
    do:
      {:ok,
       assign(socket,
         version: nil,
         given_version: nil,
         versions: [],
         read_for: nil,
         can_try?: false,
         environments: [],
         environment: nil
       )}

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(Map.take(assigns, [:id, :tenant_id, :definition_id, :revision, :current_user]))
      |> assign(:operation, Map.get(assigns, :operation))
      |> assign(:page_link, Map.get(assigns, :page_link))
      |> assign(:show_heading, Map.get(assigns, :show_heading, true))
      |> assign(:keep_version, Map.get(assigns, :keep_version))

    # The version the host kept, or was asked for since. Only a change of it:
    # drawn again before the host has heard of a pick, it still gives the old.
    given = Map.get(assigns, :version)

    socket =
      if given == socket.assigns.given_version,
        do: socket,
        else: assign(socket, version: given, given_version: given)

    # The releases and the role are read once per revision of the
    # definition: a save may have made a release.
    socket =
      if socket.assigns.read_for == {socket.assigns.definition_id, socket.assigns.revision} do
        # Still a release, or the saved definition.
        assign(socket, :version, release(socket.assigns.version, socket.assigns.versions))
      else
        versions = versions(socket.assigns.tenant_id, socket.assigns.definition_id)
        version = release(socket.assigns.version, versions)

        environments =
          ApiDocsTry.environments(socket.assigns.tenant_id, socket.assigns.current_user)

        environment =
          if Enum.any?(environments, &(&1.id == socket.assigns.environment)),
            do: socket.assigns.environment,
            else: ApiDocsTry.default_environment(environments)

        assign(socket,
          environments: environments,
          environment: environment,
          versions: versions,
          version: version,
          read_for: {socket.assigns.definition_id, socket.assigns.revision},
          can_try?:
            TestWriteAccess.granted?(
              TestWriteAccess.check(socket.assigns.current_user, socket.assigns.tenant_id)
            )
        )
      end

    {:ok, socket}
  end

  defp release(version, versions), do: if(version in versions, do: version)

  # The environment a Try runs in, when there were environments to pick.
  defp chosen_environment(%{environments: []}), do: nil
  defp chosen_environment(%{environment: id}), do: {:chosen, id}

  # ---- Events ----------------------------------------------------------------

  @impl true
  def handle_event("docs_version", %{"version" => version}, socket) when is_binary(version) do
    version = release(version, socket.assigns.versions)

    if key = socket.assigns.keep_version do
      send(self(), {:api_docs_version, key, version})
    end

    {:noreply, assign(socket, :version, version)}
  end

  # Only one of the environments the select lists; "" is Live.
  def handle_event("docs_environment", %{"environment" => id}, socket) do
    cond do
      id == "" ->
        {:noreply, assign(socket, :environment, nil)}

      Enum.any?(socket.assigns.environments, &(&1.id == id)) ->
        {:noreply, assign(socket, :environment, id)}

      true ->
        Logger.warning("#{@log} ignoring environment #{inspect(id)}: not one it lists")
        {:noreply, socket}
    end
  end

  # The hook asks for the document it draws. The definition is read again by
  # id first, so a rename made elsewhere does not send it to the old name.
  def handle_event("api_docs_document", %{"version" => version}, socket) do
    %{tenant_id: tenant_id, definition_id: id, current_user: user} = socket.assigns
    version = if is_binary(version) and version != "", do: version

    reply =
      with {:ok, definition} <- definition(id, tenant_id, user),
           {:ok, %{"document" => document}} <-
             StepSettings.served(tenant_id, definition.name, version),
           {:ok, hosts} <- hosts(definition) do
        %{document: OpenApi.with_hosts(document, hosts)}
      else
        {:error, reason} ->
          Logger.warning("#{@log} no docs of #{id} (#{version || "draft"}): #{reason}")
          %{error: "The document could not be read: #{reason}"}
      end

    {:reply, reply, socket}
  end

  # Try it out (`ApiDocsTry`): checked here, sent in a task, and answered
  # with an `api_docs_try_result` event the hook matches by `ref`. A
  # refusal answers at once.
  def handle_event("api_docs_try", %{"ref" => ref} = params, socket) when is_binary(ref) do
    %{tenant_id: tenant_id, definition_id: id, current_user: user} = socket.assigns
    access = TestWriteAccess.check(user, tenant_id)

    request =
      with :granted <- access,
           {:ok, definition} <- definition(id, tenant_id, user),
           {:ok, hosts} <- hosts(definition) do
        ApiDocsTry.request(params, hosts, tenant_id, chosen_environment(socket.assigns))
      else
        {:error, reason} ->
          {:error, reason}

        denied ->
          TestWriteAccess.log_refusal(@log, user, tenant_id, denied)
          {:error, TestWriteAccess.refusal_message(denied, "send requests")}
      end

    case request do
      {:ok, attrs} ->
        {:noreply,
         start_async(socket, {:api_docs_try, ref}, fn -> ReplayExecutor.replay(attrs) end)}

      {:error, message} ->
        Logger.warning("#{@log} Try it out on #{id} not sent: #{message}")

        {:noreply,
         push_event(socket, "api_docs_try_result", ApiDocsTry.reply(ref, {:error, message}))}
    end
  end

  # A Try it out's response, or why it failed, for the hook to hand Swagger UI.
  @impl true
  def handle_async({:api_docs_try, ref}, result, socket) do
    id = socket.assigns.definition_id

    result =
      case result do
        {:ok, {:ok, response}} ->
          {:ok, response}

        {:ok, {:error, message}} ->
          Logger.warning("#{@log} Try it out on #{id} failed: #{message}")
          {:error, message}

        {:exit, reason} ->
          Logger.error("#{@log} Try it out on #{id} crashed: #{inspect(reason, limit: 20)}")
          {:error, "the request could not be sent"}
      end

    {:noreply, push_event(socket, "api_docs_try_result", ApiDocsTry.reply(ref, result))}
  end

  defp definition(id, tenant_id, user) do
    case ApiDefinitionForm.get(id, tenant_id, user) do
      {:ok, definition} ->
        {:ok, definition}

      {:error, error} ->
        Logger.error(
          "#{@log} API definition #{id} of tenant #{tenant_id} not read for its docs: " <>
            inspect(error)
        )

        {:error, "the definition could not be read"}
    end
  end

  # The hosts the docs name their servers on. The served page names the
  # host the reader opened it on; here that would be the app's.
  defp hosts(definition) do
    case ApiDefinitions.hosts(definition) do
      {:ok, hosts} -> {:ok, hosts}
      :error -> {:error, "the definition's hosts could not be read"}
    end
  end

  defp versions(tenant_id, definition_id) do
    case Versions.index(tenant_id) do
      {:ok, entries} ->
        entries
        |> Enum.filter(&(to_string(&1.api_definition_id) == to_string(definition_id)))
        |> Enum.map(& &1.version)
        |> Semver.sort_desc()

      # Logged by `Versions.index/1`.
      :error ->
        []
    end
  end

  # ---- Render ----------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="space-y-3">
      <div class="flex flex-wrap items-center gap-3">
        <h3
          :if={@show_heading}
          class="flex items-center gap-2 text-sm font-medium text-gray-700 dark:text-gray-200"
        >
          Docs <.help_link topic={:api_definition_docs} />
        </h3>
        <form
          id={@id <> "-version-form"}
          phx-change="docs_version"
          phx-target={@myself}
          class="flex items-center gap-2"
        >
          <label for={@id <> "-version"} class="text-xs font-medium text-gray-700 dark:text-gray-300">
            Version
          </label>
          <select id={@id <> "-version"} name="version" class="alternera-input-sm w-56">
            <option value="" selected={is_nil(@version)}>Saved definition (draft)</option>
            <option :for={version <- @versions} value={version} selected={version == @version}>
              Release {version}
            </option>
          </select>
        </form>
        <p id={@id <> "-try-note"} class="text-xs text-gray-500 dark:text-gray-300">
          As a Serve API docs step shows it, examples included.
          <%= if @can_try? do %>
            Try it out sends through the proxy, recorded, to the definition's hosts only. {ApiDocsTry.runs_what(
              @tenant_id,
              @environments,
              @environment
            )}
          <% else %>
            Try it out is for the roles that may replay requests.
          <% end %>
        </p>
        <form
          :if={@can_try? and @environments != []}
          id={@id <> "-environment-form"}
          phx-change="docs_environment"
          phx-target={@myself}
          class="flex items-center gap-2"
        >
          <label
            for={@id <> "-environment"}
            class="text-xs font-medium text-gray-700 dark:text-gray-300"
          >
            Run in
          </label>
          <select id={@id <> "-environment"} name="environment" class="alternera-input-sm w-48">
            <option value="" selected={is_nil(@environment)}>Live</option>
            <option
              :for={environment <- @environments}
              value={environment.id}
              selected={environment.id == @environment}
            >
              {environment.name}
            </option>
          </select>
        </form>
        <.link
          :if={@page_link}
          id={@id <> "-page-link"}
          href={@page_link}
          target="_blank"
          class="ml-auto inline-flex items-center gap-1 text-xs text-blue-700 hover:underline dark:text-blue-300"
        >
          <.icon name="hero-arrow-top-right-on-square" class="h-3.5 w-3.5" /> Open as page
        </.link>
      </div>
      <div
        id={@id <> "-panel"}
        phx-hook="ApiDocs"
        phx-target={@myself}
        data-src={~p"/assets/js/api_docs.js"}
        data-css={~p"/assets/js/api_docs.css"}
        data-version={@version || ""}
        data-revision={@revision}
        data-operation={@operation || ""}
        data-try={to_string(@can_try?)}
        class="alternera-card overflow-hidden"
      >
        <div id={@id <> "-view"} phx-update="ignore">
          <p
            id={@id <> "-status"}
            data-api-docs-status
            class="px-4 py-3 text-sm text-gray-500 dark:text-gray-300"
          >
            Loading…
          </p>
          <div
            id={@id <> "-target"}
            data-api-docs-target
            class="bg-white text-gray-900 dark:bg-[#1c2022] dark:text-gray-100"
          >
          </div>
        </div>
      </div>
    </div>
    """
  end
end
