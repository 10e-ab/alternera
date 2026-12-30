defmodule AlterneraWeb.MigrationsLive.Show do
  @moduledoc """
  One migration, `/migrations/:id` (`Pipelines.MigrationUnit`): a card for each
  environment it is in, which says how far it has come there and who answers,
  with the button that switches it and the switch that compares; then what the
  new pipeline does differently (`Testing.MigrationComparison`), each difference
  to accept or ignore, the same in every environment, with the environments it
  comes from, one of which can be chosen; then the pipeline and what the migration
  belongs to.

  **Compare again** runs as a task of the page, which ends with it. The values
  of a difference are not stored: the newest request that had it is run again
  for the differences of the tab in front, for those who may run a pipeline.

  An accepted difference can be proposed for the spec
  (`Intakes.MigrationProposal`), where the migration belongs to one.

  Every member reads. Who may write pipelines (`PipelineWriteAccess`) changes,
  compares and decides. Nothing is broadcast, so another's decision shows on the
  next load.
  """

  use AlterneraWeb, :live_view

  require Ash.Query
  require Logger

  import AlterneraWeb.Components.EnabledSwitch, only: [switch_button: 1]
  import AlterneraWeb.Components.RecordPage, only: [page_crumbs: 1]
  import AlterneraWeb.Components.StageLine
  import AlterneraWeb.MigrationsLive.Components

  alias Alternera.ErrorMessage
  alias Alternera.Intakes.MigrationProposal
  alias Alternera.Pipelines.MigrationSite
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.TenantFeatures
  alias Alternera.Testing.MigrationComparison
  alias Alternera.Testing.MigrationFinding
  alias AlterneraWeb.MigrationsLive.FormDialog
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.Settings.Shared.TimezoneHelpers
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents
  alias AlterneraWeb.Workbench.FlowCompareItem

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @tabs ~w(open accepted ignored fixed)

  # The most differences shown with their values: each is a run.
  @shown 50

  @write_events ~w(ask_switch switch finish toggle_compare compare decide
    ask_propose propose edit ask_delete delete)

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id
    access = PipelineWriteAccess.check(user, tenant_id, socket.assigns[:mount_memberships])

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:page_title, "Migration")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(:timezone, TimezoneHelpers.user_timezone(user))
     |> assign(:can_write, PipelineWriteAccess.granted?(access))
     |> assign(row: nil, unit: nil, findings: [], recorded: %{})
     |> assign(tab: "open", only: nil, last: nil, dialog: nil, dialog_error: nil)
     |> assign(running: nil, refused: nil, examples: %{}, looking: false)}
  end

  @impl true
  def handle_params(%{"id" => id}, _uri, socket) do
    case load(socket, id) do
      {:ok, socket} ->
        {:noreply, socket |> count_recorded() |> look()}

      :error ->
        {:noreply,
         socket
         |> put_flash(:error, "There is no such migration in this tenant.")
         |> push_navigate(to: list_path(socket))}
    end
  end

  defp list_path(socket), do: SystemsComponents.href(socket.assigns.tenant_query, "/migrations")

  defp load(%{assigns: %{tenant_id: nil}}, _id), do: :error

  defp load(socket, id) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, [row]} <-
           MigrationUnit |> Ash.Query.filter(id == ^id) |> read(actor: user, tenant: tenant_id) do
      {:ok,
       assign(socket,
         row: row,
         unit: row.unit,
         page_title: row.unit.name,
         findings: row.findings
       )}
    else
      _none ->
        Logger.warning("Migration #{inspect(id)} of #{tenant_id} is not there or was not read")
        :error
    end
  end

  defp reload(socket) do
    case load(socket, socket.assigns.unit.id) do
      {:ok, socket} -> socket
      :error -> put_flash(socket, :error, "The migration could not be read again.")
    end
  end

  # What is recorded, where nothing was compared to say it.
  defp count_recorded(socket) do
    %{row: row, unit: unit, current_user: user} = socket.assigns
    ids = for %{site: %{compared_at: nil} = site} <- row.places, do: site.reverse_site_id

    if ids != [] and connected?(socket),
      do: start_async(socket, :recorded, fn -> Map.new(ids, &{&1, recorded(&1, unit, user)}) end),
      else: socket
  end

  # The values of the tab's differences that were not looked for yet.
  defp look(socket) do
    %{unit: unit, examples: examples, current_user: user} = socket.assigns

    wanted =
      socket.assigns
      |> shown()
      |> Enum.reject(&(is_map_key(examples, example_key(&1)) or &1.status == :fixed))

    if wanted != [] and unit.pipeline_id != nil and socket.assigns.can_write and
         not socket.assigns.looking and socket.assigns.running == nil and connected?(socket) do
      socket
      |> assign(:looking, true)
      |> start_async(:examples, fn ->
        {Enum.map(wanted, &example_key/1), MigrationComparison.examples(unit, wanted, user)}
      end)
    else
      socket
    end
  end

  # An example is one request's, which the chosen environment decides.
  defp example_key(finding), do: {finding.id, List.first(finding.exchange_ids)}

  defp shown(%{tab: tab} = assigns),
    do: assigns |> chosen() |> Enum.filter(&(to_string(&1.status) == tab)) |> Enum.take(@shown)

  # The differences of the chosen environment, each with its requests there.
  defp chosen(%{only: nil, findings: findings}), do: findings

  defp chosen(%{only: key, findings: findings, row: %{places: places}}) do
    for finding <- findings,
        %{ids: ids} <- seen_in(finding, Enum.filter(places, &(&1.key == key))),
        do: %{finding | exchange_ids: ids}
  end

  @impl true
  def handle_async(:recorded, {:ok, recorded}, socket),
    do: {:noreply, assign(socket, :recorded, recorded)}

  def handle_async(:examples, {:ok, {ids, {:ok, found}}}, socket) do
    looked_for = Map.new(ids, fn {id, _request} = key -> {key, Map.get(found, id, :gone)} end)

    {:noreply,
     socket |> assign(:looking, false) |> update(:examples, &Map.merge(&1, looked_for)) |> look()}
  end

  def handle_async(:examples, {:ok, {ids, {:error, reason}}}, socket) do
    Logger.warning("Migration #{socket.assigns.unit.id}: no examples: #{inspect(reason)}")
    {:noreply, no_examples(socket, ids)}
  end

  def handle_async(:compare, {:ok, {:ok, _unit}}, socket) do
    {:noreply,
     socket
     |> assign(running: nil, refused: nil, examples: %{}, last: nil)
     |> reload()
     |> look()}
  end

  def handle_async(:compare, {:ok, {:error, reason}}, socket) do
    Logger.warning("Migration #{socket.assigns.unit.id} was not compared: #{inspect(reason)}")
    {:noreply, assign(socket, running: nil, refused: refusal(reason))}
  end

  def handle_async(name, {:exit, reason}, socket) do
    Logger.error("Migration #{socket.assigns.unit.id}: #{name} stopped: #{inspect(reason)}")

    case name do
      :compare ->
        {:noreply, assign(socket, running: nil, refused: refusal(:crashed))}

      :recorded ->
        {:noreply,
         assign(
           socket,
           :recorded,
           Map.new(socket.assigns.row.places, &{&1.site.reverse_site_id, :error})
         )}

      :examples ->
        {:noreply, no_examples(socket, Enum.map(shown(socket.assigns), &example_key/1))}
    end
  end

  defp no_examples(socket, ids) do
    socket
    |> assign(:looking, false)
    |> update(:examples, &Map.merge(Map.new(ids, fn id -> {id, :gone} end), &1))
  end

  defp refusal(:not_allowed), do: "You don't have permission to compare."
  defp refusal(:not_comparing), do: "Turn on Compare in an environment first."
  defp refusal(reason), do: FlowCompareItem.refusal(reason)

  @impl true
  def handle_event(event, params, socket) when event in @write_events do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    # Asked again: the page may have been open since before a role changed.
    case PipelineWriteAccess.check(user, tenant_id) do
      :granted ->
        write_event(event, params, socket)

      access ->
        PipelineWriteAccess.log_refusal("MigrationsLive.Show #{event}", user, tenant_id, access)
        message = PipelineWriteAccess.refusal_message(access, "change this migration")
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_event("tab", %{"tab" => tab}, socket) when tab in @tabs,
    do: {:noreply, socket |> assign(tab: tab, last: nil) |> look()}

  def handle_event("show_in", %{"environment" => key} = params, socket) do
    only = if Enum.any?(socket.assigns.row.places, &(&1.key == key)), do: key
    tab = if params["tab"] in @tabs, do: params["tab"], else: socket.assigns.tab
    {:noreply, socket |> assign(only: only, tab: tab, last: nil) |> look()}
  end

  def handle_event("close_dialog", _params, socket),
    do: {:noreply, assign(socket, dialog: nil, dialog_error: nil)}

  defp write_event("edit", _params, socket), do: {:noreply, assign(socket, :dialog, :edit)}

  defp write_event("ask_delete", _params, socket),
    do: {:noreply, assign(socket, dialog: :delete, dialog_error: nil)}

  defp write_event("delete", _params, socket) do
    case Ash.destroy(socket.assigns.unit, opts(socket)) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, "The migration was deleted.")
         |> push_navigate(to: list_path(socket))}

      {:error, error} ->
        Logger.warning(
          "Migration #{socket.assigns.unit.id} was not deleted: #{ErrorMessage.detailed(error)}"
        )

        {:noreply, assign(socket, :dialog_error, ErrorMessage.human(error))}
    end
  end

  defp write_event("ask_switch", %{"id" => id}, socket) do
    case place(socket, id) do
      nil -> {:noreply, socket}
      place -> {:noreply, assign(socket, dialog: {:switch, place}, dialog_error: nil)}
    end
  end

  defp write_event("switch", _params, %{assigns: %{dialog: {:switch, place}}} = socket) do
    answers = if place.site.answers == :new, do: :old, else: :new

    case change(place, :answer, %{answers: answers}, socket) do
      {:ok, _site} ->
        {:noreply, socket |> assign(dialog: nil, dialog_error: nil, refused: nil) |> reload()}

      {:error, message} ->
        {:noreply, assign(socket, :dialog_error, message)}
    end
  end

  defp write_event("switch", _params, socket), do: {:noreply, socket}

  defp write_event("finish", %{"id" => id}, socket) do
    with %{site: site} = place <- place(socket, id),
         {:ok, _site} <- change(place, :finish, %{done: not site.done}, socket) do
      {:noreply, reload(socket)}
    else
      nil -> {:noreply, socket}
      {:error, message} -> {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp write_event("toggle_compare", %{"id" => id}, socket) do
    with %{site: site} = place <- place(socket, id),
         {:ok, site} <- change(place, :compare, %{compare: not site.compare}, socket) do
      socket = socket |> assign(:refused, nil) |> reload()

      if site.compare and site.compared_at == nil,
        do: {:noreply, compare(socket)},
        else: {:noreply, look(socket)}
    else
      nil -> {:noreply, socket}
      {:error, message} -> {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp write_event("compare", _params, socket), do: {:noreply, compare(socket)}

  # A failure is not decided in passing: the dialog says what it is first.
  defp write_event("decide", %{"id" => id, "status" => status} = params, socket) do
    failure =
      status in ~w(accepted ignored) and params["confirmed"] != "true" and
        Enum.find(socket.assigns.findings, &(&1.id == id and &1.outcome == :failed))

    if failure,
      do: {:noreply, assign(socket, dialog: {:failure, failure, status}, dialog_error: nil)},
      else: decide(id, status, assign(socket, :dialog, nil))
  end

  defp write_event("ask_propose", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.findings, &(&1.id == id)) do
      nil -> {:noreply, socket}
      finding -> {:noreply, assign(socket, dialog: {:propose, finding}, dialog_error: nil)}
    end
  end

  defp write_event(
         "propose",
         %{"text" => text},
         %{assigns: %{dialog: {:propose, finding}}} = socket
       ) do
    %{unit: unit, current_user: user} = socket.assigns

    case MigrationProposal.propose(unit, finding, String.trim(text), user) do
      {:ok, request} ->
        {:noreply,
         socket
         |> assign(dialog: nil, dialog_error: nil, last: nil)
         |> put_flash(:info, "Proposed in the request: #{request.title}")
         |> reload()}

      # Logged there. A request may have been started for it all the same.
      {:error, message} ->
        {:noreply, socket |> reload() |> assign(:dialog_error, message)}
    end
  end

  defp write_event("propose", _params, socket), do: {:noreply, socket}

  defp decide(id, status, socket) do
    %{unit: unit, current_user: user} = socket.assigns

    with %{} = finding <- Enum.find(socket.assigns.findings, &(&1.id == id)),
         :ok <- MigrationProposal.withdraw(unit, finding, user),
         {:ok, %MigrationFinding{} = finding} <-
           finding
           |> Ash.Changeset.for_update(:decide, %{status: status}, opts(socket))
           |> Ash.update() do
      last = if finding.status == :open, do: nil, else: finding
      {:noreply, socket |> assign(:last, last) |> reload() |> look()}
    else
      nil ->
        {:noreply, socket}

      {:error, message} when is_binary(message) ->
        {:noreply, put_flash(socket, :error, message)}

      {:error, error} ->
        Logger.warning("The difference #{id} was not decided: #{ErrorMessage.detailed(error)}")
        {:noreply, put_flash(socket, :error, ErrorMessage.human(error))}
    end
  end

  defp place(socket, id), do: Enum.find(socket.assigns.row.places, &(&1.site.id == id))

  defp change(place, action, attrs, socket) do
    place.site
    |> Ash.Changeset.for_update(action, attrs, opts(socket))
    |> Ash.update()
    |> case do
      {:ok, site} ->
        {:ok, site}

      {:error, error} ->
        Logger.warning(
          "Migration #{socket.assigns.unit.id} in #{place.name}: #{action} was refused: " <>
            ErrorMessage.detailed(error)
        )

        {:error, ErrorMessage.human(error)}
    end
  end

  defp compare(%{assigns: %{running: nil}} = socket) do
    %{unit: unit, current_user: user} = socket.assigns
    page = self()

    # A line that moves, not a message for each request.
    progress = fn done, total ->
      if done == total or rem(done, 5) == 0, do: send(page, {:compared, done, total})
    end

    socket
    |> assign(running: {0, nil}, refused: nil)
    |> start_async(:compare, fn ->
      MigrationComparison.run(unit, actor: user, progress: progress)
    end)
  end

  defp compare(socket), do: socket

  defp opts(socket), do: [actor: socket.assigns.current_user, tenant: socket.assigns.tenant_id]

  @impl true
  def handle_info({:compared, done, total}, %{assigns: %{running: {_, _}}} = socket),
    do: {:noreply, assign(socket, :running, {done, total})}

  def handle_info({:migration_saved, _unit}, socket) do
    {:noreply,
     socket
     |> assign(dialog: nil, examples: %{}, recorded: %{})
     |> reload()
     |> count_recorded()
     |> look()}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  # ---- Drawing -------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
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
      <div :if={@unit} id="migration-page" class="space-y-4">
        <div>
          <.page_crumbs items={[
            {"Migrations", SystemsComponents.href(@tenant_query, "/migrations")},
            {@unit.name, nil}
          ]} />
          <div class="flex flex-wrap items-start justify-between gap-3">
            <h1 class="min-w-0 break-words text-2xl font-bold text-gray-900 dark:text-white">
              {@unit.name} <.help_link topic={:migration_page} />
            </h1>
            <.actions_menu :if={@can_write} id="migration-actions" palette_scope="Migration">
              <:group>
                <button type="button" id="migration-edit" class="alternera-menu-item" phx-click="edit">
                  Edit
                </button>
              </:group>
              <:group>
                <button
                  type="button"
                  id="migration-delete"
                  class="alternera-menu-item alternera-menu-item-danger"
                  phx-click="ask_delete"
                >
                  Delete
                </button>
              </:group>
            </.actions_menu>
          </div>
          <p class="break-words text-sm text-gray-600 dark:text-gray-300">{requests_words(@unit)}</p>
        </div>

        <p id="migration-next" class="text-sm text-gray-900 dark:text-gray-100">
          <b>Next:</b> {todo(@row)}
        </p>

        <div class="grid gap-5 [grid-template-columns:repeat(auto-fit,minmax(min(100%,300px),1fr))]">
          <.environment
            :for={place <- @row.places}
            place={place}
            unit={@unit}
            recorded={@recorded[place.site.reverse_site_id]}
            can_write={@can_write}
            busy={@running != nil}
            show?={length(@row.places) > 1}
          />
        </div>

        <.callout :if={@refused} kind={:warning} id="migration-refused">
          <:title>Not compared</:title>
          {@refused}
        </.callout>
        <p :if={@running} id="migration-running" role="status" class="text-sm">
          {running(@running)}
        </p>

        <.differences
          :if={@unit.compared_at}
          row={@row}
          findings={chosen(assigns)}
          shown={shown(assigns)}
          tab={@tab}
          only={@only}
          last={@last}
          examples={@examples}
          running={@running}
          can_write={@can_write}
          timezone={@timezone}
        />

        <section id="migration-facts" class="alternera-card p-6">
          <.alternera_detail_list layout="rows">
            <:item label="New pipeline">
              <.link
                :if={@unit.pipeline}
                navigate={~p"/pipelines/#{@unit.pipeline.id}/flow"}
                class="text-blue-600 hover:underline dark:text-blue-400"
              >
                {@unit.pipeline.name}
              </.link>
              <span :if={!@unit.pipeline}>None yet</span>
            </:item>
            <:item :if={TenantFeatures.on?(@tenant_id, :requests)} label="Request">
              <.link
                :if={@unit.request}
                id="migration-request"
                navigate={SystemsComponents.href(@tenant_query, "/requests/#{@unit.request.id}")}
                class="text-blue-600 hover:underline dark:text-blue-400"
              >
                {@unit.request.title}
              </.link>
              <span :if={!@unit.request}>None</span>
            </:item>
            <:item :if={TenantFeatures.on?(@tenant_id, :specs)} label="Spec">
              <% spec = spec(@unit) %>
              <.link
                :if={spec}
                id="migration-spec"
                navigate={SystemsComponents.href(@tenant_query, "/specs/#{spec.id}")}
                class="text-blue-600 hover:underline dark:text-blue-400"
              >
                {spec.name}
              </.link>
              <span :if={!spec}>None</span>
            </:item>
          </.alternera_detail_list>
        </section>
      </div>

      <.live_component
        :if={@dialog == :edit}
        module={FormDialog}
        id="migration-form-dialog"
        unit={@unit}
        tenant_id={@tenant_id}
        tenant_query={@tenant_query}
        current_user={@current_user}
        on_cancel="close_dialog"
      />

      <.switch_dialog
        :if={match?({:switch, _place}, @dialog)}
        place={elem(@dialog, 1)}
        open={@row.open}
        error={@dialog_error}
      />

      <.failure_dialog
        :if={match?({:failure, _finding, _status}, @dialog)}
        finding={elem(@dialog, 1)}
        status={elem(@dialog, 2)}
        places={@row.places}
      />

      <.propose_dialog
        :if={match?({:propose, _finding}, @dialog)}
        finding={elem(@dialog, 1)}
        unit={@unit}
        error={@dialog_error}
      />

      <.alternera_modal
        :if={@dialog == :delete}
        id="migration-delete-dialog"
        show
        title={"Delete #{@unit.name}?"}
        on_cancel="close_dialog"
      >
        <:body>
          <.callout :if={@dialog_error} kind={:error} id="migration-delete-error" class="mb-4">
            {@dialog_error}
          </.callout>
          <p class="text-sm text-gray-700 dark:text-gray-200">
            Its differences and what was decided about them are deleted. The recorded requests and the pipeline stay, and
            the pipeline is no longer kept from clients.
          </p>
        </:body>
        <:actions>
          <.alternera_button variant="secondary" phx-click="close_dialog">Cancel</.alternera_button>
          <.alternera_button id="migration-delete-confirm" variant="danger" phx-click="delete">
            Delete
          </.alternera_button>
        </:actions>
      </.alternera_modal>
    </Layouts.app>
    """
  end

  defp spec(%{request: %{spec: %{} = spec}}), do: spec
  defp spec(%{spec: spec}), do: spec

  defp todo(%{unit: %{pipeline_id: nil}}), do: "Add the new pipeline."

  defp todo(%{places: places} = row) do
    case stopped(places) do
      nil -> next_step(row)
      %{name: name} -> "Turn the new pipeline on in #{name}, or release it there, or switch back."
    end
  end

  defp next_step(%{unit: unit, places: places, open: open}) do
    place = left(places)

    case place do
      nil ->
        "Nothing. This migration is done."

      %{site: %{answers: :new, compare: compare?}, name: name} when open == 0 or not compare? ->
        "Mark #{name} as done once you no longer need the old platform there."

      %{site: %{answers: :old}, compared: total, counts: %{not_compared: total}} when total > 0 ->
        "No request in #{place.name} could be compared, so nothing says yet " <>
          "whether the new pipeline is right."

      _place when open == 1 ->
        "Review the difference below."

      _place when open > 1 ->
        "Review the #{number(open)} differences below."

      %{name: name} when unit.compared_at == nil ->
        "Turn on Compare in #{name}."

      %{compared: 0} = place ->
        not_compared(place)

      _ready ->
        Enum.join(["Switch #{place.name} to the new pipeline." | before_switch(place)], " ")
    end
  end

  defp not_compared(%{site: %{compare: true}, name: name}),
    do: "Compare again once requests have come in in #{name}. None is recorded yet."

  defp not_compared(%{name: name}), do: "Turn on Compare in #{name}."

  attr :place, :map, required: true
  attr :unit, :map, required: true
  attr :recorded, :any, required: true
  attr :can_write, :boolean, required: true
  attr :busy, :boolean, required: true
  attr :show?, :boolean, required: true, doc: "whether its differences can be shown alone"

  defp environment(assigns) do
    %{place: %{site: site}, unit: unit} = assigns

    asks = MigrationSite.asks?(unit, site.reverse_site)
    comparable = if site.answers == :old, do: :ok, else: asks

    assigns =
      assign(assigns,
        new?: site.answers == :new,
        checks?: asks == :ok,
        comparable: comparable,
        comparing?: site.compare and comparable == :ok
      )

    ~H"""
    <section
      id={"migration-in-#{@place.key}"}
      aria-labelledby={"migration-in-#{@place.key}-name"}
      class="alternera-card divide-y divide-gray-200 !border-t-[5px] only:max-w-xl dark:divide-gray-700"
      style={"border-top-color: #{@place.color}"}
    >
      <div class="px-5 py-4">
        <h2
          id={"migration-in-#{@place.key}-name"}
          class="break-words text-2xl font-bold leading-tight text-gray-900 dark:text-white"
        >
          {@place.name}
        </h2>
        <p class="break-all text-xs text-gray-600 dark:text-gray-300">{@place.host}</p>
      </div>
      <div class="px-5 py-4">
        <.steps place={@place} checks?={@checks?} />
      </div>
      <div class="px-5 py-4">
        <p
          id={"migration-in-#{@place.key}-answers"}
          class="mb-3 text-lg font-semibold text-gray-900 dark:text-white"
        >
          {cond do
            @place.stopped? -> "The new pipeline does not run"
            @new? -> "The new pipeline answers"
            true -> "The old platform answers"
          end}
        </p>
        <.callout
          :if={@place.stopped?}
          kind={:warning}
          id={"migration-in-#{@place.key}-stopped"}
          class="mb-3"
        >
          {if @unit.pipeline_id,
            do:
              "It was switched to here, but it is turned off or not in the live release. Requests go on without it.",
            else: "It was switched to here and then deleted. Requests go on without it."}
        </.callout>
        <div :if={@can_write and @unit.pipeline_id != nil} class="flex flex-wrap gap-2">
          <.alternera_button
            :if={@new?}
            id={"migration-finish-#{@place.key}"}
            variant={if @place.site.done, do: "secondary", else: "primary"}
            phx-click="finish"
            phx-value-id={@place.site.id}
          >
            {if @place.site.done, do: "Not done yet", else: "Mark as done"}
          </.alternera_button>
          <.alternera_button
            id={"migration-switch-#{@place.key}"}
            variant={if @new?, do: "secondary", else: "primary"}
            phx-click="ask_switch"
            phx-value-id={@place.site.id}
            disabled={@busy}
          >
            {if @new?, do: "Switch back to the old platform", else: "Switch to the new pipeline"}
          </.alternera_button>
        </div>
        <.alternera_button
          :if={@can_write and @unit.pipeline_id == nil}
          id={"migration-add-pipeline-#{@place.key}"}
          variant="secondary"
          phx-click="edit"
        >
          Add the new pipeline
        </.alternera_button>
      </div>
      <div class="flex flex-wrap items-center justify-between gap-x-4 gap-y-2 px-5 py-4 text-sm">
        <span class="inline-flex items-center gap-2 font-medium text-gray-900 dark:text-gray-100">
          <.switch_button
            id={"migration-compare-#{@place.key}"}
            checked={@comparing?}
            phx-click="toggle_compare"
            phx-value-id={@place.site.id}
            aria-label={"Compare in #{@place.name}"}
            disabled={
              !@can_write or @busy or @unit.pipeline_id == nil or @comparable != :ok or
                @place.site.done
            }
          /> Compare
        </span>
        <%= cond do %>
          <% @comparable != :ok -> %>
            <span class="text-xs text-gray-600 dark:text-gray-300">{why_not(@comparable)}</span>
          <% @place.site.done -> %>
            <span class="text-xs text-gray-600 dark:text-gray-300">Off, because this is done</span>
          <% @place.site.compared_at -> %>
            <span class="inline-flex items-center gap-2">
              <.alternera_badge color={compared_colour(@place)}>
                {compared_words(@place)}
              </.alternera_badge>
              <a
                :if={@show? and @place.counts.different > 0}
                id={"migration-show-#{@place.key}"}
                href="#migration-differences"
                phx-click="show_in"
                phx-value-environment={@place.key}
                phx-value-tab="open"
                aria-label={"Show the differences in #{@place.name}"}
                class="text-xs text-blue-600 hover:underline dark:text-blue-400"
              >
                Show
              </a>
            </span>
          <% true -> %>
            <span class="text-xs text-gray-600 dark:text-gray-300">{recorded_words(@recorded)}</span>
        <% end %>
        <p
          :if={@new? and @comparable == :ok and not @place.site.done}
          class="basis-full text-xs text-gray-600 dark:text-gray-300"
        >
          Sends copies of the newest requests that only read to the old platform
        </p>
      </div>
    </section>
    """
  end

  defp why_not(:writes), do: "Not possible: the old platform would do each request twice"

  defp why_not(:sign_in),
    do: "Not possible: clients sign in here, and what they sign in with is not recorded"

  defp why_not(:no_upstream), do: "Not possible: the site has no old platform behind it"

  attr :place, :map, required: true
  attr :checks?, :boolean, required: true, doc: "whether comparing can go on after the switch"

  # Keep checking is there only where it can be done. Comparing switched off after
  # the switch is no step back: the pipeline answers all the same.
  defp steps(assigns) do
    names =
      ["Record", "Compare", "New pipeline answers"] ++
        if(assigns.checks?, do: ["Keep checking"], else: []) ++ ["Done"]

    at =
      case assigns.place.site do
        %{done: true} -> length(names) - 1
        %{answers: :new, compare: true} when assigns.checks? -> 3
        %{answers: :new} -> 2
        %{compare: true} -> 1
        _site -> 0
      end

    assigns = assign(assigns, at: at, names: names)

    ~H"""
    <.stage_line
      label={"Progress in #{@place.name}"}
      names={@names}
      at={@at}
      ticked={@at == length(@names) - 1}
    />
    """
  end

  attr :place, :map, required: true
  attr :open, :integer, required: true
  attr :error, :any, required: true

  defp switch_dialog(assigns) do
    assigns =
      assign(assigns,
        new?: assigns.place.site.answers == :new,
        facts: before_switch(assigns.place)
      )

    ~H"""
    <.alternera_modal
      id="migration-switch-dialog"
      show
      title={"Switch #{@place.name} #{if @new?, do: "back to the old platform", else: "to the new pipeline"}?"}
      on_cancel="close_dialog"
    >
      <:body>
        <.callout :if={@error} kind={:error} id="migration-switch-error" class="mb-4">
          {@error}
        </.callout>
        <.callout
          :if={!@new? and @facts != []}
          kind={:warning}
          id="migration-switch-facts"
          class="mb-4"
        >
          {Enum.join(@facts, " ")}
        </.callout>
        <p class="text-sm text-gray-700 dark:text-gray-200">
          <%= if @new? do %>
            From the next request on, the old platform answers in {@place.name}.
          <% else %>
            From the next request on, the new pipeline answers in {@place.name}.{cond do
              @open == 1 -> " 1 difference is still open."
              @open > 1 -> " #{number(@open)} differences are still open."
              true -> ""
            end} You can switch back at any time.
          <% end %>
        </p>
      </:body>
      <:actions>
        <.alternera_button variant="secondary" phx-click="close_dialog">Cancel</.alternera_button>
        <.alternera_button id="migration-switch-confirm" variant="primary" phx-click="switch">
          Switch
        </.alternera_button>
      </:actions>
    </.alternera_modal>
    """
  end

  attr :finding, :map, required: true
  attr :status, :string, required: true
  attr :places, :list, required: true

  defp failure_dialog(assigns) do
    assigns =
      assign(assigns,
        verb: if(assigns.status == "accepted", do: "Accept", else: "Ignore"),
        seen_in: seen_in(assigns.finding, assigns.places)
      )

    ~H"""
    <.alternera_modal
      id="migration-failure-dialog"
      show
      title={"#{@verb} that the new pipeline fails?"}
      on_cancel="close_dialog"
    >
      <:body>
        <p class="break-words text-sm font-semibold text-gray-900 dark:text-white">
          {title(@finding)}
        </p>
        <ul class="mb-4 text-sm text-gray-700 dark:text-gray-200">
          <li :for={%{place: place, ids: ids} <- @seen_in}>
            {place.name}: {number(length(ids))} of {requests(place.compared)}
          </li>
        </ul>
        <p class="text-sm text-gray-700 dark:text-gray-200">
          Do this only when clients are meant to get it. The migration goes on saying that the new pipeline fails on these
          requests.
        </p>
      </:body>
      <:actions>
        <.alternera_button variant="secondary" phx-click="close_dialog">Cancel</.alternera_button>
        <.alternera_button
          id="migration-failure-confirm"
          variant="danger"
          phx-click="decide"
          phx-value-id={@finding.id}
          phx-value-status={@status}
          phx-value-confirmed="true"
        >
          {@verb} the failure
        </.alternera_button>
      </:actions>
    </.alternera_modal>
    """
  end

  attr :finding, :map, required: true
  attr :unit, :map, required: true
  attr :error, :any, required: true

  defp propose_dialog(assigns) do
    ~H"""
    <.alternera_modal
      id="migration-propose-dialog"
      show
      title="Propose for the spec"
      on_cancel="close_dialog"
    >
      <:body>
        <.callout :if={@error} kind={:error} id="migration-propose-error" class="mb-4">
          {@error}
        </.callout>
        <p class="mb-4 text-sm text-gray-700 dark:text-gray-200">
          <%= if @unit.request do %>
            It goes to the request {@unit.request.title}.
          <% else %>
            A new request for the spec {@unit.spec && @unit.spec.name} is made for it.
          <% end %>
        </p>
        <form id="migration-propose-form" phx-submit="propose">
          <label
            for="migration-propose-text"
            class="text-sm font-semibold text-gray-900 dark:text-gray-100"
          >
            What the spec should say
          </label>
          <textarea
            id="migration-propose-text"
            name="text"
            rows="3"
            required
            class="alternera-input mt-1 w-full"
            aria-describedby="migration-propose-about"
          ></textarea>
          <p id="migration-propose-about" class="alternera-page-note mt-1 break-words">
            About: {title(@finding)}, {where(@finding)}. It gets the request's usual approval, and reaches the spec when the
            request is marked as built.
          </p>
        </form>
      </:body>
      <:actions>
        <.alternera_button variant="secondary" phx-click="close_dialog">Cancel</.alternera_button>
        <.alternera_button
          id="migration-propose-confirm"
          type="submit"
          variant="primary"
          form="migration-propose-form"
        >
          Propose
        </.alternera_button>
      </:actions>
    </.alternera_modal>
    """
  end

  defp running({_done, nil}), do: "Looking for the requests…"
  defp running({done, total}), do: "Compared #{done} of #{total} requests…"

  attr :row, :map, required: true
  attr :findings, :list, required: true
  attr :running, :any, required: true
  attr :shown, :list, required: true
  attr :tab, :string, required: true
  attr :only, :any, required: true, doc: "the key of the environment chosen, nil for all"
  attr :last, :any, required: true
  attr :examples, :map, required: true
  attr :can_write, :boolean, required: true
  attr :timezone, :string, required: true

  defp differences(assigns) do
    by_status = Enum.frequencies_by(assigns.findings, &to_string(&1.status))

    assigns =
      assign(assigns,
        unit: assigns.row.unit,
        chosen: Enum.find(assigns.row.places, &(&1.key == assigns.only)),
        propose?: assigns.can_write and MigrationProposal.possible?(assigns.row.unit),
        by_status: by_status,
        left: Map.get(by_status, assigns.tab, 0) - length(assigns.shown)
      )

    ~H"""
    <%!-- data-place-private: recorded traffic (assets/js/assistant_place.js). --%>
    <section id="migration-differences" class="alternera-card scroll-mt-20" data-place-private>
      <div class="flex flex-wrap items-center justify-between gap-3 px-6 py-4">
        <div class="min-w-0">
          <h2 class="text-base font-semibold text-gray-900 dark:text-white">
            What the new pipeline does differently
          </h2>
          <p class="text-xs text-gray-600 dark:text-gray-300">
            Compared {FormatHelpers.format_timestamp(@unit.compared_at, @timezone)}
          </p>
        </div>
        <div class="flex flex-wrap items-center gap-3">
          <form :if={length(@row.places) > 1} id="migration-show-in" phx-change="show_in">
            <label class="flex items-center gap-2 text-sm text-gray-700 dark:text-gray-200">
              Show
              <select name="environment" class="alternera-input-sm">
                <option value="" selected={@chosen == nil}>All environments</option>
                <option
                  :for={place <- @row.places}
                  value={place.key}
                  selected={@only == place.key}
                >
                  {place.name}
                </option>
              </select>
            </label>
          </form>
          <.alternera_button
            :if={@can_write}
            id="migration-compare"
            variant="secondary"
            phx-click="compare"
            disabled={@running != nil or not Enum.any?(@row.places, & &1.site.compare)}
          >
            <.icon name="hero-arrow-path" class="w-4 h-4 mr-1.5" /> Compare again
          </.alternera_button>
        </div>
      </div>
      <.alternera_tabs
        id="migration-tabs"
        active={@tab}
        on_change="tab"
        nav_label="Differences"
        class="!mb-0 px-4"
      >
        <:tab id="open" label="Open" count={@by_status["open"] || 0} />
        <:tab id="accepted" label="Accepted" count={@by_status["accepted"] || 0} />
        <:tab id="ignored" label="Ignored" count={@by_status["ignored"] || 0} />
        <:tab id="fixed" label="Fixed" count={@by_status["fixed"] || 0} />
      </.alternera_tabs>
      <div
        :if={@last}
        id="migration-last"
        role="status"
        class="flex flex-wrap items-center justify-between gap-3 border-b border-gray-200 px-6 py-3 text-sm dark:border-gray-700"
      >
        <span class="min-w-0 break-words">
          {String.capitalize(to_string(@last.status))}: {title(@last)}
        </span>
        <span class="flex flex-wrap gap-2">
          <button
            :if={@propose? and @last.status == :accepted}
            type="button"
            id="migration-propose-last"
            class="alternera-btn alternera-btn-secondary alternera-btn-sm"
            phx-click="ask_propose"
            phx-value-id={@last.id}
          >
            Propose for the spec
          </button>
          <button
            type="button"
            id="migration-undo"
            class="alternera-btn alternera-btn-secondary alternera-btn-sm"
            phx-click="decide"
            phx-value-id={@last.id}
            phx-value-status="open"
          >
            Undo
          </button>
        </span>
      </div>
      <p
        :if={@shown == []}
        id="migration-none"
        class="px-6 py-6 text-sm text-gray-600 dark:text-gray-300"
      >
        {if @chosen, do: "None in #{@chosen.name}.", else: none(@tab)}
      </p>
      <ul :if={@shown != []} class="divide-y divide-gray-200 dark:divide-gray-700">
        <.difference
          :for={finding <- @shown}
          finding={finding}
          unit={@unit}
          places={@row.places}
          only={@only}
          propose?={@propose?}
          example={@examples[example_key(finding)]}
          can_write={@can_write}
          timezone={@timezone}
        />
      </ul>
      <p :if={@left > 0} class="px-6 py-3 text-xs text-gray-600 dark:text-gray-300">
        And {number(@left)} more.
      </p>
    </section>
    """
  end

  defp none("open"), do: "Nothing left to review."
  defp none("accepted"), do: "Differences where the new way is right appear here."
  defp none("ignored"), do: "Differences that do not matter appear here."
  defp none("fixed"), do: "A difference moves here when a comparison no longer finds it."

  attr :finding, :map, required: true
  attr :unit, :map, required: true
  attr :places, :list, required: true
  attr :only, :any, required: true
  attr :propose?, :boolean, required: true
  attr :example, :any, required: true
  attr :can_write, :boolean, required: true
  attr :timezone, :string, required: true

  defp difference(assigns) do
    seen_in = seen_in(assigns.finding, assigns.places)
    newest = List.first(assigns.finding.exchange_ids)

    assigns =
      assign(assigns,
        seen_in: Enum.filter(seen_in, &(assigns.only in [nil, &1.place.key])),
        # The environment of the request the values are of.
        from: Enum.find_value(seen_in, &(newest in &1.ids && &1.place.name))
      )

    ~H"""
    <li id={"finding-#{@finding.id}"} class="px-6 py-4 text-sm" data-outcome={@finding.outcome}>
      <div class="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1">
        <span class="min-w-0 break-words font-semibold text-gray-900 dark:text-white">
          {title(@finding)}
        </span>
        <span class="flex flex-wrap items-center gap-x-4 gap-y-1 text-xs text-gray-600 dark:text-gray-300">
          <span
            :for={%{place: place, ids: ids, current?: current?} <- @seen_in}
            data-environment={place.key}
            class="inline-flex items-center gap-1.5"
          >
            <span
              class="h-2.5 w-2.5 shrink-0 rounded-full"
              style={"background-color: #{place.color}"}
              aria-hidden="true"
            />
            <span>
              <b class="font-semibold text-gray-900 dark:text-white">{place.name}</b><span :if={
                current?
              }>: {number(length(ids))} of {requests(place.compared)}</span>
            </span>
          </span>
          <span :if={not Enum.any?(@seen_in, & &1.current?)}>
            {seen(@finding, @unit, @timezone)}
          </span>
        </span>
      </div>
      <div class="mt-1 break-words text-gray-700 dark:text-gray-200">
        <span class={
          @finding.where not in ~w(answer order step copy recording) && "break-all font-mono text-xs"
        }>
          {where(@finding)}
        </span>
      </div>
      <.values
        :if={@finding.status != :fixed and @finding.where not in ~w(copy recording) and @can_write}
        example={@example}
      />
      <div class="mt-3 flex flex-wrap items-center gap-2">
        <%= if @can_write and @finding.status == :open do %>
          <button
            :if={@finding.where not in ~w(copy recording)}
            type="button"
            class="alternera-btn alternera-btn-secondary alternera-btn-sm"
            phx-click="decide"
            phx-value-id={@finding.id}
            phx-value-status="accepted"
          >
            {if @finding.outcome == :failed, do: "Accept the failure…", else: "Accept the new way"}
          </button>
          <button
            type="button"
            class="alternera-btn alternera-btn-secondary alternera-btn-sm"
            phx-click="decide"
            phx-value-id={@finding.id}
            phx-value-status="ignored"
          >
            {if @finding.outcome == :failed, do: "Ignore the failure…", else: "Ignore from now on"}
          </button>
          <span
            :if={length(@places) > 1}
            class="text-xs text-gray-600 dark:text-gray-300"
          >
            Counts in {Enum.map_join(@places, " and ", & &1.name)}
          </span>
        <% end %>
        <button
          :if={@can_write and @finding.status in [:accepted, :ignored]}
          type="button"
          class="alternera-btn alternera-btn-secondary alternera-btn-sm"
          phx-click="decide"
          phx-value-id={@finding.id}
          phx-value-status="open"
        >
          Open again
        </button>
        <button
          :if={@propose? and @finding.status == :accepted and @finding.proposed_row_id == nil}
          type="button"
          class="alternera-btn alternera-btn-secondary alternera-btn-sm"
          phx-click="ask_propose"
          phx-value-id={@finding.id}
        >
          Propose for the spec
        </button>
        <span
          :if={@finding.proposed_row_id}
          class="text-xs text-gray-600 dark:text-gray-300"
        >
          Proposed for the spec
        </span>
        <a
          :if={
            @can_write and @finding.exchange_ids != [] and @unit.pipeline_id != nil and
              @finding.where != "copy"
          }
          href={~p"/monitor?monitor_tab=http"}
          data-workbench-open={
            FlowCompareItem.workbench_key(hd(@finding.exchange_ids), @unit.pipeline_id)
          }
          class="text-blue-600 hover:underline dark:text-blue-400"
        >
          Open the newest request{if @from && length(@places) > 1, do: " in #{@from}"}
        </a>
        <span
          :if={@finding.status in [:accepted, :ignored] and @finding.decided_by_name}
          class="text-xs text-gray-600 dark:text-gray-300"
        >
          By {@finding.decided_by_name}, {FormatHelpers.format_timestamp(
            @finding.decided_at,
            @timezone
          )}
        </span>
      </div>
    </li>
    """
  end

  attr :example, :any, required: true

  defp values(%{example: nil} = assigns) do
    ~H"""
    <p class="mt-2 text-xs text-gray-600 dark:text-gray-300">Looking up an example…</p>
    """
  end

  defp values(%{example: :gone} = assigns) do
    ~H"""
    <p class="mt-2 text-xs text-gray-600 dark:text-gray-300">
      No example: the newest request no longer shows it, or is no longer stored.
    </p>
    """
  end

  defp values(assigns) do
    ~H"""
    <p :if={@example.note} class="mt-2 break-words text-gray-700 dark:text-gray-200">
      {@example.note}
    </p>
    <pre
      :if={@example.diff}
      class="mt-2 max-h-40 overflow-auto whitespace-pre-wrap break-all rounded border border-gray-200 p-2 font-mono text-xs dark:border-gray-700"
      phx-no-format
    >{@example.diff}</pre>
    <div
      :if={!@example.diff and (@example.old || @example.new)}
      class="mt-2 grid gap-2 sm:grid-cols-2"
    >
      <div
        :for={{side, value} <- [{"Old platform", @example.old}, {"New pipeline", @example.new}]}
        class="min-w-0 rounded border border-gray-200 px-3 py-2 dark:border-gray-700"
      >
        <div class="text-xs text-gray-600 dark:text-gray-300">{side}</div>
        <div class={["break-all", value && "font-mono text-xs"]}>{value || "Not there"}</div>
      </div>
    </div>
    """
  end

  defp title(%{where: "step", outcome: :failed, part: part}), do: "The step #{part} failed"
  defp title(%{where: "step", part: part}), do: "The step #{part} was not run"
  defp title(%{where: "copy"}), do: "The old platform could not be asked"
  defp title(%{where: "recording"}), do: "The recording has no backend calls"
  defp title(%{where: "answer", part: "Status", name: "" <> statuses}), do: "Status #{statuses}"
  defp title(%{where: "order"}), do: "The calls come in another order"
  defp title(%{part: "Call"}), do: "Only one side makes this call"
  defp title(%{part: part, name: nil}), do: "#{part} differs"
  defp title(%{part: part, name: name}), do: "#{part} #{name} differs"

  defp where(%{where: "answer"}), do: "Answer to the client"
  defp where(%{where: "order"}), do: "Backend calls"
  defp where(%{where: "copy", part: why}), do: why

  defp where(%{where: "recording"}),
    do:
      "The new pipeline calls a backend, and no call of the old platform is recorded to answer it from. " <>
        "This says nothing about whether the pipeline is right."

  defp where(%{where: "step"}), do: "New pipeline"
  defp where(%{where: where}), do: where

  # A difference the last comparison did not find keeps its requests from before.
  defp seen(%{last_seen_at: at, exchange_ids: [_one]}, %{compared_at: at}, _timezone),
    do: "in 1 request"

  defp seen(%{last_seen_at: at} = finding, %{compared_at: at}, _timezone),
    do: "in #{number(length(finding.exchange_ids))} requests"

  defp seen(finding, _unit, timezone),
    do: "last seen #{FormatHelpers.format_timestamp(finding.last_seen_at, timezone)}"
end
