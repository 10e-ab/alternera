defmodule AlterneraWeb.PipelinesLive.ApiDocsLive do
  @moduledoc """
  An API definition's docs as a page of their own, at
  `/pipelines/apis/:id/docs`: the docs panel (`Components.ApiDocsPanel`:
  version picker, Swagger UI, Try it out for the roles that may replay)
  for everyone who may read the definition, without its editor.

  `?tenant_id=` names the tenant the definition is in (a link from a tab of
  another tenant's); without it the user's current tenant. `?operation=`
  (`"METHOD /path"`) opens the docs at that operation; a patch of it moves
  there. The page reads the definition again on every write in the tenant
  (`ApiDefinitions.topic/1`), so a save shows the new revision, and sends
  the reader back to the APIs tab when the definition is gone. The page keeps
  the version picked in the panel, for its Open in Workbench. A
  click on a link here opens `Workbench.ApiDocsItem` instead.
  """

  use AlterneraWeb, :live_view

  require Logger

  alias Alternera.Pipelines.ApiDefinitions
  alias AlterneraWeb.Components.ApiDocsPanel
  alias AlterneraWeb.Components.ItemLink
  alias AlterneraWeb.PipelinesLive.ApiDefinitionForm
  alias AlterneraWeb.Workbench.ApiDocsItem

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @apis_path "/pipelines?pipelines_tab=apis"

  @doc """
  The Docs page of definition `id` in `tenant_id` (nil: the user's current
  tenant), at `operation` (`"METHOD /path"`, nil for none).
  """
  @spec path(String.t(), String.t() | nil, String.t() | nil) :: String.t()
  def path(id, tenant_id \\ nil, operation \\ nil) do
    query =
      [tenant_id: tenant_id, operation: operation]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)

    "/pipelines/apis/#{id}/docs" <> if(query == [], do: "", else: "?" <> URI.encode_query(query))
  end

  @impl true
  def mount(%{"id" => id} = params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = tenant_param(params) || user.current_tenant_id

    case read(id, tenant_id, user) do
      {:ok, definition} ->
        if connected?(socket) do
          Phoenix.PubSub.subscribe(Alternera.PubSub, ApiDefinitions.topic(tenant_id))
        end

        {:ok,
         socket
         |> assign(:current_scope, user)
         |> assign(:current_uri, path(id))
         |> assign(:tenant_id, tenant_id)
         |> assign(:definition, definition)
         |> assign(:version, nil)
         |> assign(:page_title, "API docs: #{definition.name}")}

      {:error, message} ->
        {:ok,
         socket
         |> put_flash(:error, message)
         |> push_navigate(to: @apis_path)}
    end
  end

  @impl true
  def handle_params(params, _uri, socket),
    do: {:noreply, assign(socket, :operation, operation_param(params))}

  # A write in the tenant: the definition again, for its revision and
  # name; gone, back to the list.
  @impl true
  def handle_info(
        {:api_definitions_changed, tenant_id},
        %{assigns: %{tenant_id: tenant_id}} = socket
      ) do
    %{definition: definition, current_user: user} = socket.assigns

    case read(to_string(definition.id), tenant_id, user) do
      {:ok, definition} ->
        {:noreply,
         socket
         |> assign(:definition, definition)
         |> assign(:page_title, "API docs: #{definition.name}")}

      {:error, message} ->
        {:noreply, socket |> put_flash(:error, message) |> push_navigate(to: @apis_path)}
    end
  end

  def handle_info({:api_docs_version, :page, version}, socket),
    do: {:noreply, assign(socket, :version, version)}

  def handle_info(_message, socket), do: {:noreply, socket}

  defp read(id, tenant_id, user) do
    with {:ok, id} <- cast(id),
         {:ok, tenant_id} <- cast(tenant_id),
         {:ok, definition} <- ApiDefinitionForm.get(id, tenant_id, user) do
      {:ok, definition}
    else
      :error ->
        Logger.warning("[ApiDocsLive] no API definition #{inspect(id)} in #{inspect(tenant_id)}")
        {:error, "No such API definition."}

      {:error, :not_found} ->
        Logger.warning("[ApiDocsLive] API definition #{id} not found in tenant #{tenant_id}")
        {:error, "The API definition was not found."}

      {:error, error} ->
        Logger.error(
          "[ApiDocsLive] API definition #{id} of tenant #{tenant_id} not read: #{inspect(error)}"
        )

        {:error, "The API definition could not be read."}
    end
  end

  defp cast(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> :error
    end
  end

  defp cast(_id), do: :error

  defp tenant_param(%{"tenant_id" => id}) do
    case cast(id) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp tenant_param(_params), do: nil

  # `"METHOD /path"`: anything else opens the docs at the top.
  defp operation_param(params), do: ApiDocsPanel.operation(params["operation"])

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
      current_uri={@current_uri}
      active_section={:pipelines}
      persistent_notifications={@persistent_notifications}
    >
      <:heading
        :let={crumbs}
        crumbs={[{"Pipelines", ~p"/pipelines"}, {"APIs", ~p"/pipelines?pipelines_tab=apis"}]}
      >
        <.page_heading
          id="api-docs-page"
          title={@definition.name}
          crumbs={crumbs}
        >
          <.help_link topic={:api_docs_page} />
        </.page_heading>
      </:heading>
      <:actions>
        <ItemLink.open_in_workbench
          id="api-docs-page-open-in-workbench"
          item={ApiDocsItem.key(@tenant_id, to_string(@definition.id), @operation, version: @version)}
        />
      </:actions>
      <.live_component
        module={ApiDocsPanel}
        id="api-docs-page"
        tenant_id={@tenant_id}
        definition_id={to_string(@definition.id)}
        revision={@definition.revision}
        operation={@operation}
        version={@version}
        keep_version={:page}
        current_user={@current_user}
        show_heading={false}
      />
    </Layouts.app>
    """
  end
end
