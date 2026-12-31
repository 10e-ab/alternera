defmodule AlterneraWeb.MigrationsLive.FormDialog do
  @moduledoc """
  The dialog that makes a migration, or changes the one in `unit`. A new one is
  opened once it is made; a changed one is told to the page as
  `{:migration_saved, unit}`. `on_cancel` (to `on_cancel_target`) closes it, and
  `belongs_to`, `{:spec | :request, id}`, fills in what a new one is for.

  Which requests belong to it is said with the match conditions of pipelines and
  tests (`Components.ConditionEditor`), held beside the form as a map of key to
  condition. Only the types a recorded request can answer are offered
  (`Testing.FlowRun.split_matching/2` has no client, address or key exchange).
  """

  use AlterneraWeb, :live_component

  require Logger

  alias Alternera.Intakes.Intake
  alias Alternera.Pipelines.MigrationSite
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Private
  alias Alternera.Proxy.ReverseSite
  alias Alternera.Specs.Spec
  alias Alternera.TenantFeatures
  alias Alternera.Testing.MigrationState
  alias AlterneraWeb.Components.ConditionEditor
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  @condition_types Enum.reject(
                     ConditionEditor.match_types(
                       client_group: false,
                       client_scope: false,
                       key_exchange: false
                     ),
                     fn {_label, type} -> type in ~w(client client_ip) end
                   )

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign_new(:belongs_to, fn -> nil end)
      |> assign_new(:on_cancel_target, fn -> nil end)

    {:ok, if(socket.assigns[:form], do: socket, else: open(socket))}
  end

  defp open(socket) do
    %{unit: unit, tenant_id: tenant_id, current_user: user} = socket.assigns

    socket
    |> assign(
      sites: sites(tenant_id, user),
      belongs: tenant_id |> belongs(user) |> with_present(unit),
      pipelines: Pipeline |> options(tenant_id, user) |> with_present_pipeline(unit),
      conditions: keyed(if(unit, do: unit.conditions, else: [])),
      condition_types: @condition_types,
      error: nil
    )
    |> assign_form(%{
      "name" => unit && unit.name,
      "site_ids" => if(unit, do: Enum.map(unit.sites, & &1.reverse_site_id), else: []),
      "belongs_to" => belongs_value(unit, socket.assigns.belongs_to),
      "pipeline_id" => unit && unit.pipeline_id
    })
  end

  # The editor's rows, by key. A pattern may be stored as a value, which the
  # matcher reads too and the editor's field does not.
  defp keyed(conditions) do
    conditions
    |> Enum.with_index()
    |> Map.new(fn {condition, index} -> {to_string(index), patterned(condition)} end)
  end

  defp patterned(%{"type" => type, "value" => value} = condition)
       when type in ~w(path url host) and not is_map_key(condition, "pattern"),
       do: condition |> Map.delete("value") |> Map.put("pattern", value)

  defp patterned(condition), do: condition

  # Each site with the environment its requests run in.
  defp sites(tenant_id, user) do
    environments =
      case MigrationSite.environments(tenant_id) do
        {:ok, environments} -> environments
        # Logged by the read.
        :error -> %{}
      end

    for site <- options(ReverseSite, tenant_id, user) do
      environment = MigrationSite.environment(site, environments)
      {site.name, site.id, if(environment, do: environment.name, else: "Live (default)")}
    end
  end

  # What it can belong to, of the features the tenant has.
  defp belongs(tenant_id, user) do
    for {feature, label, resource, field, kind} <- [
          {:requests, "Requests", Intake, :title, "request"},
          {:specs, "Specs", Spec, :name, "spec"}
        ],
        TenantFeatures.on?(tenant_id, feature),
        records = titled(resource, field, tenant_id, user),
        records != [] do
      {label, Enum.map(records, &{Map.fetch!(&1, field), "#{kind}:#{&1.id}"})}
    end
  end

  # What it belongs to, and its pipeline, are offered when nothing else says
  # them (a feature that is off, a pipeline made private): saved without, they
  # would be taken from it.
  defp with_present(groups, unit) do
    value = belongs_value(unit, nil)
    offered = for {_label, options} <- groups, {_name, option} <- options, do: option

    if value == "" or value in offered,
      do: groups,
      else: groups ++ [{"Now", [{present_name(unit), value}]}]
  end

  defp present_name(%{request: %{title: title}}) when is_binary(title), do: title
  defp present_name(%{spec: %{name: name}}) when is_binary(name), do: name
  defp present_name(_unit), do: "What it belongs to now"

  defp with_present_pipeline(pipelines, %{pipeline_id: id, pipeline: %{id: id} = pipeline}) do
    if Enum.any?(pipelines, &(&1.id == id)), do: pipelines, else: [pipeline | pipelines]
  end

  defp with_present_pipeline(pipelines, _unit), do: pipelines

  defp titled(resource, field, tenant_id, user) do
    resource
    |> Ash.Query.select([field])
    |> Ash.Query.sort([{field, :asc}])
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, records} ->
        records

      {:error, error} ->
        Logger.error("Migrations: #{inspect(resource)} was not read: #{inspect(error)}")
        []
    end
  end

  defp belongs_value(%{request_id: id}, _given) when id != nil, do: "request:#{id}"
  defp belongs_value(%{spec_id: id}, _given) when id != nil, do: "spec:#{id}"
  defp belongs_value(nil, {kind, id}), do: "#{kind}:#{id}"
  defp belongs_value(_unit, _given), do: ""

  defp options(resource, tenant_id, user) do
    case Ash.read(resource, actor: user, tenant: tenant_id) do
      {:ok, records} ->
        records
        |> Enum.reject(&(resource == Pipeline and Private.private?(&1)))
        |> Enum.sort_by(&String.downcase(&1.name || ""))

      {:error, error} ->
        Logger.error("Migrations: #{inspect(resource)} was not read: #{inspect(error)}")
        []
    end
  end

  defp assign_form(socket, params), do: assign(socket, :form, to_form(params, as: :migration))

  @impl true
  def handle_event("change", %{"migration" => params}, socket),
    do: {:noreply, assign_form(socket, params)}

  def handle_event("change", _params, socket), do: {:noreply, socket}

  def handle_event("add_condition", %{"condition_type" => type}, socket) when type != "" do
    key = socket.assigns.conditions |> Map.keys() |> Enum.map(&ConditionEditor.key_number/1)
    key = to_string(Enum.max(key, fn -> -1 end) + 1)
    condition = ConditionEditor.default_condition(type)
    {:noreply, update(socket, :conditions, &Map.put(&1, key, condition))}
  end

  def handle_event("add_condition", _no_pick, socket), do: {:noreply, socket}

  def handle_event("remove_condition", %{"key" => key}, socket),
    do: {:noreply, update(socket, :conditions, &Map.delete(&1, key))}

  def handle_event(
        "update_condition",
        %{"key" => key, "field" => field, "value" => value},
        socket
      ),
      do: {:noreply, put_condition(socket, key, field, value)}

  def handle_event("update_condition_operator", params, socket) do
    case Enum.find(params, fn {name, _value} -> String.starts_with?(name, "operator_") end) do
      {"operator_" <> key, value} -> {:noreply, put_condition(socket, key, "operator", value)}
      nil -> {:noreply, socket}
    end
  end

  # The fields of a type that is not offered: it is kept or removed.
  def handle_event("update_condition" <> _field, _params, socket), do: {:noreply, socket}

  def handle_event("save", %{"migration" => params}, socket) do
    socket = assign_form(socket, params)

    with :ok <- complete(socket.assigns.conditions),
         {:ok, unit} <- save(params, listed(socket.assigns.conditions), socket.assigns) do
      if socket.assigns.unit do
        send(self(), {:migration_saved, unit})
        {:noreply, socket}
      else
        path = SystemsComponents.href(socket.assigns.tenant_query, "/migrations/#{unit.id}")
        {:noreply, push_navigate(socket, to: path)}
      end
    else
      {:error, message} when is_binary(message) ->
        {:noreply, assign(socket, :error, message)}

      {:error, error} ->
        Logger.warning("Migrations: not saved: #{inspect(error)}")
        {:noreply, assign(socket, :error, MigrationState.refusal(error))}
    end
  end

  defp put_condition(socket, key, field, value) do
    update(socket, :conditions, fn
      %{^key => condition} = conditions ->
        Map.put(conditions, key, Map.put(condition, field, value))

      conditions ->
        conditions
    end)
  end

  defp listed(conditions) do
    conditions
    |> Enum.sort_by(fn {key, _condition} -> ConditionEditor.key_number(key) end)
    |> Enum.map(&elem(&1, 1))
  end

  # An empty path would leave a migration without a request, and not say why.
  defp complete(conditions) do
    conditions
    |> listed()
    |> Enum.find(
      &(&1["type"] in ~w(path url) and String.trim(to_string(&1["pattern"] || "")) == "")
    )
    |> case do
      nil ->
        :ok

      %{"type" => type} ->
        {:error, "Fill in the #{ConditionEditor.type_label(type)}, or remove it"}
    end
  end

  defp save(params, conditions, %{unit: unit, tenant_id: tenant_id, current_user: user}) do
    attrs =
      Map.merge(
        %{
          name: params["name"],
          site_ids: params["site_ids"] |> List.wrap() |> Enum.reject(&(&1 == "")),
          pipeline_id: presence(params["pipeline_id"]),
          conditions: conditions
        },
        belongs_attrs(params["belongs_to"])
      )

    opts = [actor: user, tenant: tenant_id]

    if unit do
      unit |> Ash.Changeset.for_update(:update, attrs, opts) |> Ash.update()
    else
      MigrationUnit |> Ash.Changeset.for_create(:create, attrs, opts) |> Ash.create()
    end
  end

  # Not shown (the features are off): as it was.
  defp belongs_attrs(nil), do: %{}
  defp belongs_attrs("request:" <> id), do: %{request_id: id, spec_id: nil}
  defp belongs_attrs("spec:" <> id), do: %{request_id: nil, spec_id: id}
  defp belongs_attrs(_nothing), do: %{request_id: nil, spec_id: nil}

  defp presence(value) when value in [nil, ""], do: nil
  defp presence(value), do: value

  # The chosen pipeline, when choosing it takes it from the clients it serves.
  defp serving(%{form: form, pipelines: pipelines, unit: unit}) do
    id = form[:pipeline_id].value
    old = unit && unit.pipeline_id
    if id != old, do: Enum.find(pipelines, &(&1.id == id and &1.enabled))
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :serving, serving(assigns))

    ~H"""
    <div>
      <.alternera_modal
        id="migration-dialog"
        show
        title={if @unit, do: "Edit migration", else: "New migration"}
        on_cancel={@on_cancel}
        on_cancel_target={@on_cancel_target}
      >
        <:body>
          <.form
            for={@form}
            id="migration-form"
            phx-change="change"
            phx-submit="save"
            phx-target={@myself}
            class="space-y-4"
          >
            <.callout :if={@error} kind={:error} id="migration-form-error">{@error}</.callout>
            <p :if={!@unit} class="text-sm text-gray-600 dark:text-gray-300">
              One integration you're moving here from another platform. You can start before there is a pipeline.
            </p>
            <.input field={@form[:name]} label="Name" placeholder="Create order" phx-debounce="300" />
            <fieldset id="migration-sites">
              <legend class="text-sm font-semibold leading-6 text-gray-900 dark:text-gray-100">
                Sites its requests come in through
              </legend>
              <p :if={@sites == []} id="migration-no-sites" class="alternera-page-note mt-1">
                There is no reverse site yet. The old platform's requests have to come in through one to be recorded.
              </p>
              <p :if={@sites != []} class="alternera-page-note mt-1">
                One for each environment. More can be added later.
              </p>
              <input type="hidden" name="migration[site_ids][]" value="" />
              <div :if={@sites != []} class="mt-2 max-h-48 space-y-2 overflow-y-auto">
                <label
                  :for={{name, id, environment} <- @sites}
                  class="flex items-center gap-2 text-sm text-gray-900 dark:text-gray-100"
                >
                  <input
                    type="checkbox"
                    class="alternera-check"
                    id={"migration-site-#{id}"}
                    name="migration[site_ids][]"
                    value={id}
                    checked={id in List.wrap(@form[:site_ids].value)}
                  />
                  <span class="min-w-0 break-words">{name}</span>
                  <.alternera_badge color="gray">{environment}</.alternera_badge>
                </label>
              </div>
            </fieldset>
            <fieldset id="migration-conditions">
              <legend class="text-sm font-semibold leading-6 text-gray-900 dark:text-gray-100">
                Which requests belong to it
              </legend>
              <p class="alternera-page-note mt-1">
                {if @conditions == %{},
                  do: "No conditions: every request of the sites.",
                  else: "Those that every condition matches."}
              </p>
              <ConditionEditor.rows
                id_prefix="migration-condition-"
                class="mt-2 space-y-2"
                conditions={@conditions}
                target={@myself}
                text_event="keyup"
                numbered_labels
              />
              <div class="mt-2">
                <ConditionEditor.picker
                  id="migration-add-condition"
                  types={@condition_types}
                  target={@myself}
                  hook="ResetPicker"
                  aria_label="Add a condition on the requests"
                />
              </div>
            </fieldset>
            <.input
              field={@form[:pipeline_id]}
              type="select"
              label="New pipeline (can be added later)"
              options={[{"None yet", ""} | Enum.map(@pipelines, &{&1.name, &1.id})]}
            />
            <.input
              :if={@belongs != []}
              field={@form[:belongs_to]}
              type="select"
              label="Belongs to (optional)"
              options={[{"Nothing yet", ""} | @belongs]}
            />
            <.callout :if={@serving} kind={:warning} id="migration-serving">
              <:title>{@serving.name} is enabled</:title>
              In a migration it reaches no client until you switch an environment to it. If it answers clients today, it stops when you save.
            </.callout>
          </.form>
        </:body>
        <:actions>
          <.alternera_button
            variant="secondary"
            phx-click={@on_cancel}
            phx-target={@on_cancel_target}
          >
            Cancel
          </.alternera_button>
          <.alternera_button
            id="migration-save"
            type="submit"
            variant="primary"
            form="migration-form"
            phx-disable-with="Saving…"
          >
            {if @unit, do: "Save", else: "Create"}
          </.alternera_button>
        </:actions>
      </.alternera_modal>
    </div>
    """
  end
end
