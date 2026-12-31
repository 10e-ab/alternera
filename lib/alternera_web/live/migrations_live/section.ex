defmodule AlterneraWeb.MigrationsLive.Section do
  @moduledoc """
  The **Migrations** part of a spec's or a request's page: the migrations that
  belong to it, those of its requests too for a spec, and **Start a migration**,
  which opens the dialog with it filled in. The page draws it only where the
  tenant has migrations (`MigrationsLive.Components.available?/1`).

  `belongs_to` is `{:spec | :request, id}`.
  """

  use AlterneraWeb, :live_component

  require Ash.Query

  import AlterneraWeb.Components.RecordPage, only: [card_head: 1]
  import AlterneraWeb.MigrationsLive.Components

  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Testing.MigrationState
  alias AlterneraWeb.MigrationsLive.FormDialog
  alias AlterneraWeb.PipelineWriteAccess

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    %{current_user: user, tenant_id: tenant_id, belongs_to: belongs_to} = socket.assigns

    {:ok,
     socket
     |> assign_new(:dialog, fn -> false end)
     |> assign_new(:can_write, fn ->
       PipelineWriteAccess.granted?(PipelineWriteAccess.check(user, tenant_id))
     end)
     |> assign(:rows, MigrationState.read(mine(belongs_to), actor: user, tenant: tenant_id))}
  end

  defp mine({:spec, id}),
    do: Ash.Query.filter(MigrationUnit, spec_id == ^id or request.spec_id == ^id)

  defp mine({:request, id}), do: Ash.Query.filter(MigrationUnit, request_id == ^id)

  @impl true
  def handle_event("new", _params, socket),
    do: {:noreply, assign(socket, :dialog, socket.assigns.can_write)}

  def handle_event("close", _params, socket), do: {:noreply, assign(socket, :dialog, false)}

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <div class="alternera-card overflow-x-auto">
        <.card_head title="Migrations" help={:migrations}>
          <:actions>
            <button
              :if={@can_write}
              type="button"
              id={"#{@id}-new"}
              class="alternera-btn alternera-btn-secondary alternera-btn-sm"
              phx-click="new"
              phx-target={@myself}
            >
              Start a migration
            </button>
          </:actions>
        </.card_head>
        <%= case @rows do %>
          <% {:ok, []} -> %>
            <p class="alternera-page-note p-4" id={"#{@id}-none"}>{none(@belongs_to)}</p>
          <% {:ok, rows} -> %>
            <.migrations_table
              id={"#{@id}-table"}
              rows={rows}
              tenant_query={@tenant_query}
              through={match?({:spec, _id}, @belongs_to)}
            />
          <% {:error, _logged} -> %>
            <div class="p-4">
              <.callout kind={:error} id={"#{@id}-error"}>The migrations could not be read.</.callout>
            </div>
        <% end %>
      </div>
      <.live_component
        :if={@dialog}
        module={FormDialog}
        id="migration-form-dialog"
        unit={nil}
        belongs_to={@belongs_to}
        tenant_id={@tenant_id}
        tenant_query={@tenant_query}
        current_user={@current_user}
        on_cancel="close"
        on_cancel_target={@myself}
      />
    </div>
    """
  end

  defp none({:spec, _id}),
    do: "No integration is being moved here from another platform for this spec."

  defp none({:request, _id}),
    do: "No integration is being moved here from another platform for this request."
end
