defmodule AlterneraWeb.MigrationsLive do
  @moduledoc """
  Migrations, `/migrations`: the integrations being moved here from another
  platform (`Pipelines.MigrationUnit`), each with who answers in every
  environment it is in, how the last comparison there counts, and what is next.

  Every member reads. **New migration** is for who may write pipelines
  (`PipelineWriteAccess`), since a migration keeps its pipeline from clients.
  """

  use AlterneraWeb, :live_view

  import AlterneraWeb.AlterneraEmptyState
  import AlterneraWeb.MigrationsLive.Components

  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Testing.MigrationState
  alias AlterneraWeb.MigrationsLive.FormDialog
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id
    access = PipelineWriteAccess.check(user, tenant_id, socket.assigns[:mount_memberships])

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:page_title, "Migrations")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(:can_write, PipelineWriteAccess.granted?(access))
     |> assign(:dialog, false)
     |> load()}
  end

  @impl true
  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  defp load(%{assigns: %{tenant_id: nil}} = socket), do: assign(socket, rows: [], error: nil)

  defp load(socket) do
    case MigrationState.read(MigrationUnit,
           actor: socket.assigns.current_user,
           tenant: socket.assigns.tenant_id
         ) do
      {:ok, rows} -> assign(socket, rows: rows, error: nil)
      # Logged by the read.
      {:error, _error} -> assign(socket, rows: [], error: "The migrations could not be read.")
    end
  end

  @impl true
  def handle_event("new", _params, %{assigns: %{can_write: true}} = socket),
    do: {:noreply, assign(socket, :dialog, true)}

  def handle_event("new", _params, socket) do
    PipelineWriteAccess.log_refusal(
      "MigrationsLive new",
      socket.assigns.current_user,
      socket.assigns.tenant_id,
      :denied
    )

    {:noreply, socket}
  end

  def handle_event("close_dialog", _params, socket),
    do: {:noreply, assign(socket, :dialog, false)}

  @impl true
  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      page={:list}
      flash={@flash}
      current_scope={@current_scope}
      current_user={@current_user}
      user_tenants={@user_tenants}
      environment_picker={assigns[:environment_picker]}
      default_tenant_id={@default_tenant_id}
      static_changed?={@static_changed?}
      alerts_count={assigns[:alerts_count]}
      current_uri={SystemsComponents.href(@tenant_query, "/migrations")}
      active_section={:migrations}
    >
      <:heading>
        <.page_heading title="Migrations"><.help_link topic={:migrations} /></.page_heading>
      </:heading>
      <:lede>
        <p>Integrations you're moving here from another platform.</p>
      </:lede>
      <:actions :if={@can_write and @rows != []}>
        <button
          type="button"
          id="new-migration"
          phx-click="new"
          title="New migration"
          data-palette-action
          class="alternera-btn alternera-btn-primary alternera-btn-sm"
        >
          <.icon name="hero-plus" class="w-3.5 h-3.5" />
          <span class="alternera-bar-label ml-1">New migration</span>
        </button>
      </:actions>
      <div id="migrations-page">
        <.callout :if={@error} kind={:error} id="migrations-error" class="mb-4">{@error}</.callout>

        <.alternera_empty_state
          :if={@rows == [] and !@error}
          variant="card"
          icon="hero-arrows-right-left"
          message="No migrations yet"
          description={
            "A migration follows one integration on its way here: the old platform goes on answering " <>
              "while the new pipeline is compared with it on the recorded requests, and is then " <>
              "switched to one environment at a time." <>
              if(@can_write, do: "", else: " A tenant admin or a developer starts one.")
          }
          description_id="migrations-empty"
        >
          <:action :if={@can_write}>
            <.alternera_button id="new-migration" variant="primary" phx-click="new">
              New migration
            </.alternera_button>
          </:action>
        </.alternera_empty_state>

        <.list_line
          :if={@rows != []}
          id="migrations-line"
          displayed_count={length(@rows)}
          item_type={if length(@rows) == 1, do: "migration", else: "migrations"}
        />
        <div :if={@rows != []} class="alternera-card overflow-x-auto">
          <.migrations_table id="migrations-table" rows={@rows} tenant_query={@tenant_query} />
        </div>
      </div>

      <.live_component
        :if={@dialog}
        module={FormDialog}
        id="migration-form-dialog"
        unit={nil}
        tenant_id={@tenant_id}
        tenant_query={@tenant_query}
        current_user={@current_user}
        on_cancel="close_dialog"
      />
    </Layouts.app>
    """
  end
end
