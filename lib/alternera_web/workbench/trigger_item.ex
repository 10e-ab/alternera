defmodule AlterneraWeb.Workbench.TriggerItem do
  @moduledoc """
  A pipeline trigger's editor as a Workbench item
  (`AlterneraWeb.Workbench.Item`), opened from the Pipelines page's
  Triggers tab (`PipelinesLive.TriggersTab`).

  ## Keys

    * `"pipeline-trigger:<tenant id>:<trigger id>"`: a saved trigger;
    * `"pipeline-trigger:<tenant id>:new-schedule"` and
      `"pipeline-trigger:<tenant id>:new-source"`: a schedule or a source
      trigger not created yet, which takes the saved trigger's key when it
      is created (`{:rekey, key}`);
    * the same followed by `:<pipeline id>`: with that pipeline already
      picked (the flow's Triggers sheet).

  A trigger is of one kind for good (`Trigger.kind/1`): a schedule's tab
  offers the schedule modes (cron, interval, continuous), a source
  trigger's has no mode to pick.

  The tenant is in the key, as in `Workbench.ReverseSiteItem`, and the tab
  opens with `tenant: :key`; `load/2` reads the trigger, the tenant's
  pipelines and its clients granted to pipelines as the signed-in user,
  so the resource policies decide what it may see.

  ## The tab

  One form of strings (`trigger_form[...]`), merged on every change, so a
  field the current mode hides keeps its value. A schedule's mode, the
  overlap and the placement are segmented controls (`set_choice`). The inputs are one
  text row per declared call input of the selected pipeline
  (`Declarations.input_parameters/1`), redrawn when the pipeline changes;
  Save stores the non-blank ones as the `inputs` map, so a required input
  left blank is refused by `Triggers.Validate`. Seconds in the form are
  milliseconds in the resource (`interval_ms`, `timeout_ms`).

  A source trigger's Polling section has the long poll's wait
  (`poll_wait_ms`, in seconds, blank for the source's longest) and a
  Source section picks a message source
  (`Triggers.Source.available/0`) and draws its settings from the
  source's schema (`Triggers.Source.schema/1`), one field per entry, with
  the message retry delays (`retry_base_ms`, `retry_max_ms`) and which of
  the source's own calls are recorded (`record_source_calls`, a segmented
  control, sent as off in any other mode), and Limits
  gets "Messages per poll" (`batch_size`, blank for the free slots) beside
  "Messages at once"; the failed-run
  backoff is labelled the poll pause there. Save stores the non-blank
  settings the schema names, each of its type; in any other mode it clears
  the source and its settings.

  Save creates or updates the trigger as the user; a refusal shows each
  field's message under its field (`errors`) and any other in the error
  callout. Close with unsaved changes asks first.
  """

  use AlterneraWeb, :live_component

  @behaviour AlterneraWeb.Workbench.Item

  require Logger
  require Ash.Query

  import AlterneraWeb.Components.EnabledSwitch, only: [enabled_switch: 1]
  import Alternera.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias Alternera.Accounts.Client
  alias Alternera.ErrorMessage
  alias Alternera.Pipelines.BodySteps
  alias Alternera.Pipelines.CallTargets
  alias Alternera.Pipelines.Declarations
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Trigger
  alias Alternera.Pipelines.Triggers.Consumer
  alias Alternera.Pipelines.Triggers.Source
  alias Alternera.Pipelines.Triggers.Timing
  alias Alternera.Pipelines.Triggers.Validate
  alias Alternera.Settings
  alias AlterneraWeb.Components.EnvironmentTag
  alias AlterneraWeb.PipelinesLive.Plugins.ConfigurationEditor.PluginSettingsGroup
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.Settings.Shared.TimezoneHelpers
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.EditorActions

  @log "[Workbench.TriggerItem]"

  # The modes a schedule's tab offers; a source trigger has the one.
  @schedule_modes [
    {"cron", "Cron"},
    {"interval", "Interval"},
    {"continuous", "Continuous"}
  ]
  @kinds %{"schedule" => :schedule, "source" => :source}
  @overlaps [{"skip", "Skip"}, {"coalesce", "Run after"}, {"allow", "Allow"}]
  @placements [{"one_node", "One instance"}, {"spread", "Spread"}]
  @source_recordings [
    {"off", "Off"},
    {"messages", "Polls with messages"},
    {"all", "Every call"}
  ]

  # The posted strings each choice accepts, mapped to their atoms here so
  # user input never reaches `String.to_atom/1`.
  @choices %{
    "mode" => %{
      "cron" => :cron,
      "interval" => :interval,
      "continuous" => :continuous,
      "source" => :source
    },
    "overlap" => %{"skip" => :skip, "coalesce" => :coalesce, "allow" => :allow},
    "placement" => %{"one_node" => :one_node, "spread" => :spread},
    "record_source_calls" => %{"off" => :off, "messages" => :messages, "all" => :all}
  }

  # Resource fields shown under another form field.
  @form_field %{interval_ms: "interval_s", timeout_ms: "timeout_s", poll_wait_ms: "poll_wait_s"}

  @defaults %{
    "name" => "",
    "description" => "",
    "pipeline_id" => "",
    "pipeline_name" => "",
    "as_client_id" => "",
    "as_client_name" => "",
    "enabled" => "false",
    "mode" => "interval",
    "cron" => "",
    "timezone" => "Etc/UTC",
    "interval_s" => "60",
    "max_parallel" => "1",
    "overlap" => "skip",
    "placement" => "one_node",
    "timeout_s" => "60",
    "inputs" => %{},
    "record_runs" => "true",
    "runs_in_live" => "true",
    "environment_ids" => [],
    "idle_delay_ms" => "0",
    "backoff_base_ms" => "1000",
    "backoff_max_ms" => "300000",
    "notify_after_failures" => "5",
    "source" => "",
    "source_settings" => %{},
    "retry_base_ms" => "5000",
    "retry_max_ms" => "900000",
    "batch_size" => "",
    "poll_wait_s" => "",
    "record_source_calls" => "off"
  }

  # ---- Keys ------------------------------------------------------------------

  @doc """
  The key of `trigger_id`'s tab in `tenant_id`; `{:new, kind}` for a
  trigger of that kind (`:schedule` or `:source`) not created yet, and
  `{:new, kind, pipeline_id}` for one with that pipeline picked.
  """
  @spec key(
          String.t(),
          String.t() | {:new, :schedule | :source} | {:new, :schedule | :source, String.t()}
        ) :: String.t()
  def key(tenant_id, {:new, kind}) when kind in [:schedule, :source],
    do: "pipeline-trigger:#{tenant_id}:new-#{kind}"

  def key(tenant_id, {:new, kind, pipeline_id}) when kind in [:schedule, :source],
    do: "pipeline-trigger:#{tenant_id}:new-#{kind}:#{pipeline_id}"

  def key(tenant_id, trigger_id), do: "pipeline-trigger:#{tenant_id}:#{trigger_id}"

  # ---- Item ------------------------------------------------------------------

  @impl Workbench.Item
  def type, do: "pipeline-trigger"

  @impl Workbench.Item
  def pins_frame?, do: true

  @impl Workbench.Item
  def valid_id?(id), do: parse_id(id) != :error

  defp parse_id(id) do
    case String.split(id, ":") do
      [tenant_id, "new-" <> kind] when is_map_key(@kinds, kind) ->
        if uuid?(tenant_id), do: {tenant_id, {:new, @kinds[kind], nil}}, else: :error

      [tenant_id, "new-" <> kind, pipeline_id] when is_map_key(@kinds, kind) ->
        if uuid?(tenant_id) and uuid?(pipeline_id),
          do: {tenant_id, {:new, @kinds[kind], pipeline_id}},
          else: :error

      [tenant_id, trigger_id] ->
        if uuid?(tenant_id) and uuid?(trigger_id), do: {tenant_id, trigger_id}, else: :error

      _other ->
        :error
    end
  end

  defp uuid?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl Workbench.Item
  def path(id) do
    case parse_id(id) do
      {tenant_id, {:new, kind, pipeline_id}} ->
        {"/pipelines/triggers/new",
         kind: to_string(kind), pipeline: pipeline_id, tenant_id: tenant_id}

      {tenant_id, trigger_id} ->
        {"/pipelines/triggers/#{trigger_id}", tenant_id: tenant_id}
    end
  end

  @impl Workbench.Item
  def load(id, %{current_user: current_user}) do
    {tenant_id, trigger_id} = parse_id(id)

    case read_trigger(trigger_id, tenant_id, current_user) do
      {:ok, trigger} ->
        {:ok, new_state(tenant_id, trigger, current_user, new_spec(trigger_id))}

      {:error, :not_found} ->
        {:error, "trigger #{trigger_id} not found in tenant #{tenant_id}"}

      {:error, error} ->
        {:error, "trigger #{trigger_id} not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  defp read_trigger({:new, _kind, _pipeline_id}, _tenant_id, _current_user), do: {:ok, nil}

  defp read_trigger(trigger_id, tenant_id, current_user) do
    Trigger
    |> Ash.Query.filter(id == ^trigger_id and tenant_id == ^tenant_id)
    |> Ash.read_one(actor: current_user, tenant: tenant_id)
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, trigger} -> {:ok, trigger}
      {:error, error} -> {:error, error}
    end
  end

  defp follow_stored(%{trigger: trigger} = state, current_user) do
    case read_trigger(trigger.id, state.tenant_id, current_user) do
      {:ok, stored} ->
        follow_enabled(state, stored.enabled)

      # Deleted elsewhere: a Save says so.
      {:error, :not_found} ->
        state

      {:error, error} ->
        Logger.error(
          "#{@log} Could not read trigger #{trigger.id} again in tenant #{state.tenant_id}: " <>
            inspect(error)
        )

        state
    end
  end

  defp follow_enabled(%{saved_form: saved, form: form, trigger: trigger} = state, enabled) do
    stored = to_string(enabled)

    form =
      if form["enabled"] == saved["enabled"], do: Map.put(form, "enabled", stored), else: form

    %{
      state
      | trigger: %{trigger | enabled: enabled},
        saved_form: Map.put(saved, "enabled", stored),
        form: form
    }
  end

  @impl Workbench.Item
  def key(%{tenant_id: tenant_id, trigger: nil, kind: kind, for_pipeline: nil}),
    do: key(tenant_id, {:new, kind})

  def key(%{tenant_id: tenant_id, trigger: nil, kind: kind, for_pipeline: pipeline_id}),
    do: key(tenant_id, {:new, kind, pipeline_id})

  def key(%{tenant_id: tenant_id, trigger: trigger}), do: key(tenant_id, trigger.id)

  @impl Workbench.Item
  def title(%{trigger: nil, kind: kind}), do: new_title(kind)
  def title(%{trigger: trigger}), do: trigger.name

  @impl Workbench.Item
  def heading(%{trigger: nil, kind: kind}), do: new_title(kind)
  def heading(%{trigger: trigger, kind: kind}), do: kind_label(kind) <> " · " <> trigger.name

  defp new_title(:schedule), do: "New schedule"
  defp new_title(:source), do: "New source trigger"

  @doc "A kind's label: Schedule or Source."
  @spec kind_label(:schedule | :source) :: String.t()
  def kind_label(:schedule), do: "Schedule"
  def kind_label(:source), do: "Source"

  @impl Workbench.Item
  def request_close(%{state: state}) do
    if dirty?(state), do: {:ask, %{state | close_warning: true}}, else: :close
  end

  @impl Workbench.Item
  def closing?(state), do: state.close_warning

  @impl Workbench.Item
  def deactivate(%{state: state}), do: %{state | close_warning: false}

  @impl Workbench.Item
  def handle_info({:trigger_item, key, state, effects}, %{key: key}, _ctx),
    do: {:ok, state, effects}

  # The tenant's triggers changed (switched on or off on the Triggers tab,
  # saved by an agent): a saved trigger's tab reads its Enabled again, so
  # the switch follows one made elsewhere, unless it was changed here.
  def handle_info({:triggers_changed, tenant_id}, %{state: %{trigger: %Trigger{}} = state}, ctx) do
    if to_string(tenant_id) == to_string(state.tenant_id) do
      {:ok, follow_stored(state, ctx.current_user), []}
    else
      :unhandled
    end
  end

  def handle_info(_message, _tab, _ctx), do: :unhandled

  @doc """
  The footer: Save (with Discard while there are unsaved changes), or the
  question Close asks while the tab has unsaved changes.
  """
  attr :state, :map, required: true
  attr :target, :string, required: true
  attr :pane, :any, required: true, doc: "the pane it is in (`Workbench.pane_id/2`)"

  @impl Workbench.Item
  def actions(assigns) do
    assigns =
      Map.merge(assigns, %{
        id_prefix: Workbench.pane_id("wb-trigger", assigns.pane),
        dirty?: dirty?(assigns.state)
      })

    ~H"""
    <div
      :if={@state.close_warning}
      id={@id_prefix <> "-close-warning"}
      role="alertdialog"
      class="flex flex-wrap items-center gap-2"
    >
      <span class="text-sm text-gray-700 dark:text-gray-300">
        Discard your unsaved changes?
      </span>
      <button
        type="button"
        id={@id_prefix <> "-keep-editing"}
        phx-click="keep_editing"
        phx-target={@target}
        class="alternera-btn alternera-btn-secondary w-full sm:w-auto"
      >
        Keep editing
      </button>
      <button
        type="button"
        id={@id_prefix <> "-discard-close"}
        phx-click="discard_and_close"
        phx-target={@target}
        class="alternera-btn alternera-btn-danger w-full sm:w-auto"
      >
        Discard and close
      </button>
    </div>
    <EditorActions.editor_actions
      :if={not @state.close_warning}
      id_prefix={@id_prefix}
      target={@target}
      dirty?={@dirty?}
      saved?={@state.trigger != nil}
      can_save?={true}
      save_label={if(@state.trigger, do: "Save", else: "Create trigger")}
    >
    </EditorActions.editor_actions>
    """
  end

  # ---- State -----------------------------------------------------------------

  # What a new trigger's tab starts from: its kind and the pipeline
  # picked, or nil for a saved trigger's.
  defp new_spec({:new, kind, pipeline_id}), do: {kind, pipeline_id}
  defp new_spec(_id), do: nil

  defp new_state(tenant_id, trigger, current_user, new_spec) do
    pipelines = load_pipelines(tenant_id, current_user)
    clients = load_clients(tenant_id, current_user, trigger)

    {kind, for_pipeline} =
      case {trigger, new_spec} do
        {%Trigger{mode: mode}, _spec} -> {Trigger.kind(mode), nil}
        {nil, {kind, pipeline_id}} -> {kind, pipeline_id}
      end

    defaults = defaults_for(current_user, kind)

    saved_form =
      cond do
        trigger -> form_for(trigger, pipelines, clients)
        for_pipeline -> new_form_for(for_pipeline, pipelines, defaults)
        true -> defaults
      end

    %{
      tenant_id: tenant_id,
      trigger: trigger,
      kind: kind,
      form: saved_form,
      saved_form: saved_form,
      errors: %{},
      error: nil,
      close_warning: false,
      # A remote environment runs its triggers on its own installation.
      environments:
        tenant_id
        |> EnvironmentTag.load_if_licensed(current_user)
        |> EnvironmentTag.placeable(List.wrap(trigger && trigger.environment_ids)),
      sources: Source.available(),
      source_view: nil,
      for_pipeline: for_pipeline,
      pipelines: pipelines,
      clients: clients,
      pipeline_served: nil,
      pipeline_body: nil
    }
    |> refresh_source()
    |> refresh_served()
  end

  # Whether the picked pipeline is one a run finds (`CallTargets.served?/2`):
  # `{pipeline_id, served?}`. A disabled pipeline, or under releases one
  # never released, is not, and every run would fail. Read on every change
  # and on the preview tick, not cached per pick: the pipeline may be
  # enabled, released or disabled while the form is open, and the read is
  # of the engine's in-memory cache.
  defp refresh_served(%{form: form, tenant_id: tenant_id} = state) do
    id = form["pipeline_id"]

    served =
      if id in [nil, ""], do: {id, true}, else: {id, CallTargets.served?(tenant_id, id)}

    state
    |> Map.put(:pipeline_served, served)
    |> Map.put(:pipeline_body, body_effect(state, id))
  end

  # What a source trigger's runs make of each message's body when the
  # tenant has body transformations off (`BodySteps.affected/2`): `:refuse`
  # fails every message `body_unavailable`, retried until the setting is
  # on; `:bypass` skips the pipeline's body steps. Nil while the setting is
  # on, for a schedule (its run has no body), or for a pipeline without a
  # body step. Read with the served flag, on every change and every tick,
  # the pipeline only while the setting is off.
  defp body_effect(%{kind: :source, tenant_id: tenant_id} = state, id)
       when id not in [nil, ""] do
    if Settings.body_transformations_enabled?(tenant_id),
      do: nil,
      else: read_body_effect(state, id)
  end

  defp body_effect(_state, _id), do: nil

  defp read_body_effect(%{tenant_id: tenant_id}, id) do
    case Ash.get(Pipeline, id, tenant: tenant_id, authorize?: false) do
      {:ok, pipeline} ->
        BodySteps.affected(tenant_id, [pipeline])[to_string(pipeline.id)]

      {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{} | _]}} ->
        nil

      {:error, error} ->
        Logger.error(
          "#{@log} Could not read pipeline #{id} of tenant #{tenant_id} for its body steps: " <>
            inspect(error)
        )

        nil
    end
  end

  # The picked source's settings and standing, read again only when the
  # picked source changes rather than on every render: `:none` (none
  # picked), `:ok` or `:missing` (no installed plugin offers it).
  defp refresh_source(%{source_view: %{id: id}, form: %{"source" => id}} = state), do: state

  defp refresh_source(%{form: form} = state) do
    id = form["source"]
    %{state | source_view: source_view(id)}
  end

  defp source_view(id) when id in [nil, ""],
    do: %{id: id, name: nil, fields: [], status: :none}

  defp source_view(id) do
    case Source.schema(id) do
      {:ok, fields} ->
        %{id: id, name: Source.name(id), fields: fields, status: :ok}

      {:error, _message} ->
        %{id: id, name: Source.name(id), fields: [], status: :missing}
    end
  end

  # A new trigger's cron times are in the user's own time zone; a source
  # trigger's one mode is set from the start.
  defp defaults_for(current_user, kind) do
    defaults = %{@defaults | "timezone" => TimezoneHelpers.user_timezone(current_user)}
    if kind == :source, do: %{defaults | "mode" => "source"}, else: defaults
  end

  # A new trigger's form with `pipeline_id` picked, when it is one of the
  # tenant's pipelines the user may read.
  defp new_form_for(pipeline_id, pipelines, defaults) do
    case name_of(pipelines, pipeline_id) do
      "" -> defaults
      name -> %{defaults | "pipeline_id" => pipeline_id, "pipeline_name" => name}
    end
  end

  defp form_for(trigger, pipelines, clients) do
    %{
      "name" => trigger.name,
      "description" => trigger.description || "",
      "pipeline_id" => trigger.pipeline_id,
      "pipeline_name" => name_of(pipelines, trigger.pipeline_id),
      "as_client_id" => trigger.as_client_id,
      "as_client_name" => name_of(clients, trigger.as_client_id),
      "enabled" => to_string(trigger.enabled),
      "mode" => to_string(trigger.mode),
      "cron" => trigger.cron || "",
      "timezone" => trigger.timezone,
      "interval_s" => seconds_text(trigger.interval_ms, @defaults["interval_s"]),
      "max_parallel" => to_string(trigger.max_parallel),
      "overlap" => to_string(trigger.overlap),
      "placement" => to_string(trigger.placement),
      "timeout_s" => seconds_text(trigger.timeout_ms, @defaults["timeout_s"]),
      "inputs" => Map.new(trigger.inputs || %{}, fn {k, v} -> {to_string(k), to_string(v)} end),
      "record_runs" => to_string(trigger.record_runs),
      "runs_in_live" => to_string(trigger.runs_in_live),
      "environment_ids" =>
        trigger.environment_ids |> List.wrap() |> Enum.map(&to_string/1) |> Enum.sort(),
      "idle_delay_ms" => to_string(trigger.idle_delay_ms),
      "backoff_base_ms" => to_string(trigger.backoff_base_ms),
      "backoff_max_ms" => to_string(trigger.backoff_max_ms),
      "notify_after_failures" => to_string(trigger.notify_after_failures),
      "source" => trigger.source || "",
      "source_settings" => shown_settings(trigger.source, trigger.source_settings),
      "retry_base_ms" => to_string(trigger.retry_base_ms),
      "retry_max_ms" => to_string(trigger.retry_max_ms),
      "batch_size" => if(trigger.batch_size, do: to_string(trigger.batch_size), else: ""),
      "poll_wait_s" => seconds_text(trigger.poll_wait_ms, ""),
      "record_source_calls" => to_string(trigger.record_source_calls)
    }
  end

  # A source's stored settings as its fields show them: each value as text,
  # by its field's type when the source still describes it.
  defp shown_settings(source, settings) do
    fields = source_fields(source)

    Map.new(settings || %{}, fn {key, value} ->
      key = to_string(key)
      {key, PluginSettingsGroup.shown_value(Enum.find(fields, &(&1.key == key)), value)}
    end)
  end

  # The settings the source `plugin_id` takes, or none when no installed
  # plugin offers it.
  defp source_fields(plugin_id) when plugin_id in [nil, ""], do: []

  defp source_fields(plugin_id) do
    case Source.schema(plugin_id) do
      {:ok, fields} -> fields
      {:error, _message} -> []
    end
  end

  defp seconds_text(nil, default), do: default
  defp seconds_text(ms, _default) when rem(ms, 1000) == 0, do: to_string(div(ms, 1000))
  defp seconds_text(ms, _default), do: to_string(ms / 1000)

  defp load_pipelines(tenant_id, current_user) do
    Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.select([:id, :name, :parameters, :private, :host_pattern])
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: current_user, tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        pipelines

      {:error, error} ->
        Logger.error(
          "#{@log} Could not read the pipelines of tenant #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  # The clients a run may be made as: active and granted to pipelines.
  # The trigger's own, if it has lost that since, stays listed so the
  # form shows it.
  defp load_clients(tenant_id, current_user, trigger) do
    tenant_id
    |> clients_query(trigger)
    |> Ash.Query.select([:id, :username, :display_name, :active, :pipelines_may_act_as])
    |> Ash.read(actor: current_user, tenant: tenant_id)
    |> case do
      {:ok, users} ->
        users
        |> Enum.map(fn user ->
          %{
            id: user.id,
            name: user.username,
            display_name: user.display_name,
            granted?: user.active and user.pipelines_may_act_as
          }
        end)
        |> Enum.sort_by(&String.downcase(&1.name))

      {:error, error} ->
        Logger.error(
          "#{@log} Could not read the clients of tenant #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  defp clients_query(tenant_id, nil) do
    Ash.Query.filter(
      Client,
      tenant_id == ^tenant_id and active == true and pipelines_may_act_as == true
    )
  end

  defp clients_query(tenant_id, %{as_client_id: own_id}) do
    Ash.Query.filter(
      Client,
      tenant_id == ^tenant_id and
        ((active == true and pipelines_may_act_as == true) or id == ^own_id)
    )
  end

  defp dirty?(state), do: state.form != state.saved_form

  # The declared call inputs of the form's pipeline.
  # A consumer's message arrives as the input `message`, which the
  # trigger's inputs cannot hold, so the form does not offer it.
  defp declared_inputs(state) do
    case Enum.find(state.pipelines, &(&1.id == state.form["pipeline_id"])) do
      nil ->
        []

      pipeline ->
        inputs = Declarations.input_parameters(pipeline.parameters)

        if form_mode(state) == :source,
          do: Enum.reject(inputs, &(param(&1, "name") == "message")),
          else: inputs
    end
  end

  # ---- Component -------------------------------------------------------------

  # The cron's next runs are read again this often, so an editor left open
  # never lists a run that has passed.
  @preview_refresh_ms 30_000

  @impl Phoenix.LiveComponent
  def update(%{refresh_preview: true}, socket) do
    {:ok,
     socket
     |> assign(:now, DateTime.utc_now())
     |> tick_served()
     |> trigger_preview_refresh()}
  end

  def update(assigns, socket) do
    %{tab: tab, current_user: current_user} = assigns

    socket =
      socket
      |> assign(:key, tab.key)
      |> assign(:pane, assigns[:pane] || 0)
      |> assign(:state, tab.state)
      |> assign(:current_user, current_user)
      |> assign(:now, DateTime.utc_now())
      |> assign(:dom_prefix, Workbench.dom_prefix(assigns[:pane] || 0) <> "trigger-")

    socket =
      if connected?(socket) and not Map.get(socket.assigns, :preview_ticking, false),
        do: socket |> assign(:preview_ticking, true) |> trigger_preview_refresh(),
        else: socket

    {:ok, socket}
  end

  # The tick reads the served flag again (`refresh_served/1`) and hands a
  # change to the Workbench, which keeps the tab's state.
  defp tick_served(%{assigns: %{state: state, key: key}} = socket) do
    case refresh_served(state) do
      ^state ->
        socket

      state ->
        send(self(), {:trigger_item, key, state, []})
        assign(socket, :state, state)
    end
  end

  # A `send_update_after/3` to the component's own cid, so a closed tab
  # stops it.
  defp trigger_preview_refresh(socket) do
    send_update_after(socket.assigns.myself, %{refresh_preview: true}, @preview_refresh_ms)
    socket
  end

  @impl Phoenix.LiveComponent
  def handle_event("change", %{"trigger_form" => params}, socket) do
    state = socket.assigns.state

    form =
      state.form
      |> merge_form(own_kind(params, state.kind))
      |> pick_by_name(params, "pipeline", state.pipelines)
      |> pick_by_name(params, "as_client", state.clients)

    push_state(socket, %{state | form: form, error: nil})
  end

  def handle_event("set_choice", %{"field" => field, "choice" => choice}, socket) do
    state = socket.assigns.state

    case @choices do
      %{^field => %{^choice => atom}} when field != "mode" or atom != :source ->
        if field == "mode" and state.kind == :source do
          Logger.warning("#{@log} Ignored mode #{inspect(choice)}: a source trigger has no other")
          {:noreply, socket}
        else
          push_state(socket, %{state | form: Map.put(state.form, field, choice)})
        end

      _other ->
        Logger.warning("#{@log} Ignored choice #{inspect(field)}=#{inspect(choice)}")
        {:noreply, socket}
    end
  end

  def handle_event("save", _params, socket), do: save(socket)

  def handle_event("discard", _params, socket) do
    state = socket.assigns.state
    push_state(socket, %{state | form: state.saved_form, errors: %{}, error: nil})
  end

  def handle_event("keep_editing", _params, socket),
    do: push_state(socket, %{socket.assigns.state | close_warning: false})

  def handle_event("discard_and_close", _params, socket),
    do: push_state(socket, socket.assigns.state, [:close])

  def handle_event(event, params, socket) do
    Logger.warning(
      "#{@log} Ignoring #{inspect(event)} (#{inspect(Map.keys(params))}): the trigger tab does not offer it"
    )

    {:noreply, socket}
  end

  # A posted mode of the other kind is no change: the tab's kind is fixed
  # (`Trigger.kind/1`), and keeping it out of the form keeps the form clean.
  defp own_kind(%{"mode" => mode} = params, kind) do
    case @choices["mode"][mode] do
      nil -> params
      atom -> if Trigger.kind(atom) == kind, do: params, else: Map.delete(params, "mode")
    end
  end

  defp own_kind(params, _kind), do: params

  # A posted form merged into the one the state holds: the known fields
  # only, LiveView's `_unused_` markers out, and the inputs merged by name.
  defp merge_form(form, params) do
    Enum.reduce(params, form, fn
      {map_field, posted}, acc
      when map_field in ["inputs", "source_settings"] and is_map(posted) ->
        posted = Map.new(posted, fn {k, v} -> {k, to_string(v)} end)
        Map.update(acc, map_field, posted, &Map.merge(&1, posted))

      # A choice takes only a value it offers (`set_choice` is how one is
      # picked; a posted one is held to the same list).
      # The environments it runs in: checkboxes after a blank hidden one,
      # so clearing every box still posts the list.
      {"environment_ids", posted}, acc when is_list(posted) ->
        # Sorted as `form_for/3` keeps them, so the order the boxes post
        # in is no change.
        Map.put(acc, "environment_ids", posted |> Enum.reject(&(&1 == "")) |> Enum.sort())

      {name, value}, acc when is_map_key(@choices, name) and is_binary(value) ->
        if Map.has_key?(@choices[name], value), do: Map.put(acc, name, value), else: acc

      {name, value}, acc when is_binary(value) ->
        if Map.has_key?(@defaults, name), do: Map.put(acc, name, value), else: acc

      _other, acc ->
        acc
    end)
  end

  # The Pipeline and Run as fields are typed or picked by name: the id
  # follows the pipeline (client) of exactly that name, and is blank
  # while the name matches none.
  defp pick_by_name(form, params, field, records) do
    key = field <> "_name"

    case params do
      %{^key => name} when is_binary(name) ->
        id =
          case Enum.find(records, &(&1.name == String.trim(name))) do
            nil -> ""
            record -> record.id
          end

        Map.put(form, field <> "_id", id)

      _other ->
        form
    end
  end

  defp name_of(records, id) do
    case Enum.find(records, &(&1.id == id)) do
      nil -> ""
      record -> record.name
    end
  end

  defp pipeline_suggestions(pipelines) do
    Enum.map(pipelines, fn pipeline ->
      %{
        value: pipeline.name,
        description: if(pipeline.private, do: "private", else: pipeline.host_pattern)
      }
    end)
  end

  defp client_suggestions(users) do
    Enum.map(users, fn user ->
      notes = [user.display_name, if(not user.granted?, do: "not granted to pipelines")]

      %{
        value: user.name,
        description: notes |> Enum.reject(&is_nil/1) |> Enum.join(" · "),
        # Found by the display name too: the name is often generated.
        search: user.display_name
      }
    end)
  end

  # The error a save left under a by-name field, naming the typed name when
  # it matches nothing. Not shown while typing: a name half typed matches
  # nothing either; gone once the name matches.
  defp name_error(form, errors, field, noun) do
    error = first_error(errors, field <> "_id")
    name = String.trim(form[field <> "_name"] || "")

    cond do
      is_nil(error) -> nil
      form[field <> "_id"] not in [nil, ""] -> nil
      name != "" -> "No #{noun} is named #{name}."
      true -> error
    end
  end

  defp push_state(socket, state, effects \\ []) do
    state = state |> refresh_source() |> refresh_served()
    send(self(), {:trigger_item, socket.assigns.key, state, effects})
    {:noreply, assign(socket, :state, state)}
  end

  # ---- Save ----

  defp save(socket) do
    %{state: state, current_user: current_user} = socket.assigns

    case attrs(state) do
      {:ok, attrs} ->
        case write(state, attrs, current_user) do
          {:ok, trigger} ->
            saved(socket, state, trigger, current_user)

          {:error, error} ->
            Logger.error(
              "#{@log} Could not save trigger #{inspect(state.trigger && state.trigger.id)} " <>
                "in tenant #{state.tenant_id}: #{inspect(error)}"
            )

            {errors, rest} = field_errors(error)
            push_state(socket, %{state | errors: errors, error: rest})
        end

      {:error, errors} ->
        Logger.warning(
          "#{@log} Trigger form refused in tenant #{state.tenant_id}: #{inspect(errors)}"
        )

        push_state(socket, %{state | errors: errors, error: "Some fields need a fix."})
    end
  end

  defp write(%{trigger: nil, tenant_id: tenant_id}, attrs, user),
    do: Trigger.create(Map.put(attrs, :tenant_id, tenant_id), actor: user, tenant: tenant_id)

  defp write(%{trigger: trigger, tenant_id: tenant_id}, attrs, user),
    do: Trigger.update(trigger, attrs, actor: user, tenant: tenant_id)

  defp saved(socket, state, trigger, current_user) do
    new? = is_nil(state.trigger)
    fresh = new_state(state.tenant_id, trigger, current_user, nil)

    effects =
      [{:notify, :success, if(new?, do: "Trigger created", else: "Trigger saved")}] ++
        if(new?, do: [{:rekey, key(fresh)}], else: [])

    push_state(socket, fresh, effects)
  end

  # The form as the resource's attributes, or the form's own field errors
  # (a number that is not one).
  defp attrs(state) do
    form = state.form
    mode = form_mode(state)

    placement = form_placement(form, mode)
    inputs = form_inputs(state, form)
    {parsed, errors} = form_numbers(form, mode)

    if errors == %{} do
      {:ok,
       Map.merge(parsed, %{
         name: String.trim(form["name"] || ""),
         description: blank_nil(form["description"]),
         pipeline_id: blank_nil(form["pipeline_id"]),
         as_client_id: blank_nil(form["as_client_id"]),
         enabled: form["enabled"] == "true",
         mode: mode,
         cron: blank_nil(form["cron"]),
         timezone: blank_nil(form["timezone"]) || "Etc/UTC",
         overlap: @choices["overlap"][form["overlap"]] || :skip,
         placement: placement,
         record_runs: form["record_runs"] == "true",
         inputs: inputs
       })
       |> Map.merge(places_attrs(state))
       |> Map.merge(source_attrs(state, mode))
       # Always sent, so a blanked field (or another mode) clears it.
       |> Map.put(:batch_size, Map.get(parsed, :batch_size))
       |> Map.put(:poll_wait_ms, Map.get(parsed, :poll_wait_ms))}
    else
      {:error, errors}
    end
  end

  # Where it runs, sent only while the environments licence shows the
  # field, so a save without it keeps the trigger's own places.
  defp places_attrs(%{environments: [_ | _]} = state) do
    known = MapSet.new(state.environments, &to_string(&1.id))

    %{
      runs_in_live: state.form["runs_in_live"] == "true",
      environment_ids:
        Enum.filter(state.form["environment_ids"] || [], &MapSet.member?(known, &1))
    }
  end

  defp places_attrs(_state), do: %{}

  # The mode a save sends: a source trigger's one; a schedule's from the
  # form, interval when it names no schedule mode.
  defp form_mode(%{kind: :source}), do: :source

  defp form_mode(%{form: form}) do
    case @choices["mode"][form["mode"]] do
      mode when mode in [:cron, :interval, :continuous] -> mode
      _other -> :interval
    end
  end

  # The source a source trigger reads and its settings; none for a
  # schedule.
  defp source_attrs(state, :source) do
    source = blank_nil(state.form["source"])

    %{
      source: source,
      source_settings: form_settings(state, source),
      record_source_calls:
        @choices["record_source_calls"][state.form["record_source_calls"]] || :off
    }
  end

  defp source_attrs(_state, _mode),
    do: %{source: nil, source_settings: %{}, record_source_calls: :off}

  # The form's settings for `source` as the source stores them: the fields
  # its schema names, the blank ones left out, each value as typed or of its
  # field's type (`PluginSettingsGroup.stored_value/2`; one that does not read stays
  # as typed, and the save check names it). A source no plugin offers any
  # more keeps the settings it was saved with.
  defp form_settings(_state, nil), do: %{}

  defp form_settings(state, source) do
    case Source.schema(source) do
      {:ok, fields} ->
        posted = state.form["source_settings"] || %{}

        for field <- fields,
            raw = Map.get(posted, field.key, ""),
            String.trim(raw) != "",
            into: %{},
            do: {field.key, PluginSettingsGroup.stored_value(field, raw)}

      {:error, _message} ->
        saved_settings(state.trigger, source)
    end
  end

  defp saved_settings(%{source: source, source_settings: settings}, source), do: settings || %{}
  defp saved_settings(_trigger, _source), do: %{}

  defp form_placement(form, mode) when mode in [:continuous, :source],
    do: @choices["placement"][form["placement"]] || :one_node

  defp form_placement(_form, _mode), do: :one_node

  defp form_inputs(state, form) do
    declared = state |> declared_inputs() |> Enum.map(&param(&1, "name"))

    for {name, value} <- form["inputs"] || %{},
        name in declared,
        String.trim(value) != "",
        into: %{},
        do: {name, value}
  end

  # The form's numbers as attributes, and the field errors of those that
  # are not one (or are missing where one is needed).
  defp form_numbers(form, mode) do
    # Blank, a poll receives as many as there are free slots, and waits the
    # source's longest.
    polls =
      if mode == :source,
        do: [
          {:batch_size, "batch_size", :integer, false},
          {:poll_wait_ms, "poll_wait_s", :seconds, false}
        ],
        else: []

    numbers = [
      {:interval_ms, "interval_s", :seconds, mode == :interval},
      {:max_parallel, "max_parallel", :integer, true},
      {:timeout_ms, "timeout_s", :seconds, true},
      {:idle_delay_ms, "idle_delay_ms", :integer, true},
      {:backoff_base_ms, "backoff_base_ms", :integer, true},
      {:backoff_max_ms, "backoff_max_ms", :integer, true},
      {:notify_after_failures, "notify_after_failures", :integer, true},
      {:retry_base_ms, "retry_base_ms", :integer, mode == :source},
      {:retry_max_ms, "retry_max_ms", :integer, mode == :source}
      | polls
    ]

    Enum.reduce(numbers, {%{}, %{}}, fn {attr, field, kind, required?}, {acc, errs} ->
      case parse_number(form[field], kind) do
        {:ok, nil} when required? -> {acc, Map.put(errs, field, ["needs a value"])}
        {:ok, nil} -> {acc, errs}
        {:ok, number} -> {Map.put(acc, attr, number), errs}
        :error -> {acc, Map.put(errs, field, ["must be a number"])}
      end
    end)
  end

  defp blank_nil(nil), do: nil

  defp blank_nil(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp parse_number(value, kind) do
    case blank_nil(value) do
      nil ->
        {:ok, nil}

      text ->
        case {kind, Integer.parse(text), Float.parse(text)} do
          {:integer, {n, ""}, _float} -> {:ok, n}
          {:seconds, {n, ""}, _float} -> {:ok, n * 1000}
          {:seconds, _int, {f, ""}} -> {:ok, round(f * 1000)}
          _other -> :error
        end
    end
  end

  # An Ash error as messages under their form fields, and the rest as one
  # sentence (nil when every message found its field).
  defp field_errors(%Ash.Error.Invalid{errors: errors}) do
    {by_field, rest} =
      Enum.reduce(errors, {%{}, []}, fn error, {acc, rest} ->
        case error_field(error) do
          nil ->
            {acc, [ErrorMessage.human(error) | rest]}

          field ->
            message = ErrorMessage.field_message(in_form_units(error))
            {Map.update(acc, field, [message], &(&1 ++ [message])), rest}
        end
      end)

    general =
      case rest do
        [] -> if by_field == %{}, do: "The trigger could not be saved.", else: nil
        messages -> messages |> Enum.reverse() |> Enum.join("; ")
      end

    {by_field, general}
  end

  defp field_errors(error), do: {%{}, ErrorMessage.human(error)}

  # An error on a field stored in ms but typed in seconds (`@form_field`)
  # names its limits in seconds, as the field reads: "less than or equal to
  # 900", not 900000.
  defp in_form_units(%{field: field, vars: vars} = error)
       when is_map_key(@form_field, field) and is_list(vars) do
    %{error | vars: Enum.map(vars, fn {key, value} -> {key, ms_as_seconds(value)} end)}
  end

  defp in_form_units(error), do: error

  defp ms_as_seconds(ms) when is_integer(ms) and rem(ms, 1000) == 0, do: div(ms, 1000)
  defp ms_as_seconds(ms) when is_integer(ms), do: ms / 1000
  defp ms_as_seconds(value), do: value

  defp error_field(%{field: field}) when is_atom(field) and not is_nil(field) do
    Map.get(@form_field, field, to_string(field))
  end

  defp error_field(%{fields: [field | _]}) when is_atom(field),
    do: Map.get(@form_field, field, to_string(field))

  defp error_field(_error), do: nil

  # The same zones as the user settings, with a saved zone that is not
  # among them (`Etc/UTC`, the resource's default, or one set over the API)
  # kept first, so opening a trigger never changes its zone.
  defp timezone_options(current) do
    options = TimezoneHelpers.get_timezone_options()

    if current in [nil, ""] or List.keymember?(options, current, 0),
      do: options,
      else: [{current, current} | options]
  end

  attr :id, :string, required: true
  attr :cron, :string, default: nil
  attr :timezone, :string, default: nil
  attr :viewer_timezone, :string, required: true
  attr :now, DateTime, required: true

  # The cron's next runs as the user reads times: in their own zone, the
  # trigger's zone named when its clock reads those times differently.
  # A cron still being typed shows why it has none; Save refuses it with
  # the same message under the field.
  defp next_runs(assigns) do
    {times, problem} = preview(assigns.cron, assigns.timezone, assigns.now)

    assigns =
      assign(assigns,
        times: times,
        problem: problem,
        other_clock: other_clock?(times, assigns.timezone, assigns.viewer_timezone)
      )

    ~H"""
    <p :if={@problem} id={@id} class="text-xs text-gray-600 dark:text-gray-300">{@problem}</p>
    <div :if={@times != []} id={@id} class="text-xs text-gray-600 dark:text-gray-300">
      <p>
        Next runs, in your time zone ({@viewer_timezone})<span :if={@other_clock}>; the cron reads its times in {@timezone}</span>:
      </p>
      <ul class="mt-1 font-mono space-y-0.5">
        <li :for={at <- @times}>{FormatHelpers.format_timestamp(at, @viewer_timezone)}</li>
      </ul>
    </div>
    """
  end

  # The cron's next three runs, or why it has none.
  defp preview(cron, timezone, now) do
    if blank?(cron) do
      {[], nil}
    else
      case Timing.next_crons(cron, timezone, 3, now) do
        {:ok, []} ->
          {[], "This cron never fires."}

        {:ok, times} ->
          {times, nil}

        {:error, reason} ->
          Logger.debug("#{@log} No next runs for the cron being edited: #{reason}")
          {[], "No next runs: #{reason}."}
      end
    end
  end

  defp other_clock?(times, timezone, viewer_timezone),
    do: Enum.any?(times, &(wall_clock(&1, timezone) != wall_clock(&1, viewer_timezone)))

  defp blank?(value), do: value in [nil, ""] or String.trim(value) == ""

  # Two zone names for one clock (`UTC` and `Etc/UTC`) read a time alike.
  defp wall_clock(at, zone), do: FormatHelpers.format_timestamp(at, zone)

  # ---- Render ----------------------------------------------------------------

  # A consumer's hold from the form as typed (`Consumer.hold_ms/3`), worked
  # out: "10 min 30 s (60 s × 10 runs, and 30 s to settle)"; nil in another
  # mode or while a number does not read.
  defp hold_text(%{form: form} = state) do
    with :source <- form_mode(state),
         {:ok, timeout} when is_integer(timeout) and timeout > 0 <-
           parse_number(form["timeout_s"], :seconds),
         {:ok, parallel} when is_integer(parallel) and parallel > 0 <-
           parse_number(form["max_parallel"], :integer),
         {:ok, batch} when is_nil(batch) or (is_integer(batch) and batch > 0) <-
           parse_number(form["batch_size"], :integer) do
      waves = Consumer.waves(batch, parallel)
      runs = if waves == 1, do: "1 run", else: "#{waves} runs"

      "#{hold_duration(Consumer.hold_ms(timeout, batch, parallel))} " <>
        "(#{hold_duration(timeout)} × #{runs}, and " <>
        "#{hold_duration(Validate.settle_margin_ms())} to settle)"
    else
      _other -> nil
    end
  end

  defp hold_duration(ms) do
    total = div(ms + 500, 1000)
    {h, m, s} = {div(total, 3600), div(rem(total, 3600), 60), rem(total, 60)}

    [{h, "h"}, {m, "min"}, {s, "s"}]
    |> Enum.reject(fn {n, _unit} -> n == 0 end)
    |> case do
      [] -> "0 s"
      parts -> Enum.map_join(parts, " ", fn {n, unit} -> "#{n} #{unit}" end)
    end
  end

  defp max_parallel_label("continuous"), do: "Loops"
  defp max_parallel_label("source"), do: "Messages at once"
  defp max_parallel_label(_mode), do: "Parallel runs"

  @impl Phoenix.LiveComponent
  def render(assigns) do
    state = assigns.state

    assigns =
      assign(assigns,
        form: state.form,
        errors: state.errors,
        mode: to_string(form_mode(state)),
        source_fields: state.source_view.fields,
        source_view: state.source_view,
        source_options: source_options(state),
        source_problem: source_problem(state),
        hold: hold_text(state),
        inputs: declared_inputs(state),
        pipeline_suggestions: pipeline_suggestions(state.pipelines),
        pipeline_error: name_error(state.form, state.errors, "pipeline", "pipeline"),
        pipeline_unserved?: match?({_id, false}, state.pipeline_served),
        pipeline_body: Map.get(state, :pipeline_body),
        client_suggestions: client_suggestions(state.clients),
        client_error: name_error(state.form, state.errors, "as_client", "client"),
        modes: @schedule_modes,
        kind: state.kind,
        overlaps: @overlaps,
        placements: @placements,
        source_recordings: @source_recordings,
        timezone_options: timezone_options(state.form["timezone"]),
        viewer_timezone: TimezoneHelpers.user_timezone(assigns.current_user)
      )

    ~H"""
    <div id={Workbench.item_dom_id(@key, @pane)} data-workbench-item={@key} class="text-sm">
      <form id={@dom_prefix <> "form"} phx-change="change" phx-submit="save" phx-target={@myself}>
        <div class="flex flex-wrap items-center gap-x-4 gap-y-2 pb-4 border-b border-gray-200 dark:border-gray-700">
          <div class="flex-1 min-w-[14rem]">
            <.alternera_input
              id={@dom_prefix <> "name"}
              label="Name"
              name="trigger_form[name]"
              value={@form["name"]}
              placeholder={if(@kind == :source, do: "orders-consumer", else: "nightly-report")}
              autocomplete="off"
              phx-debounce="300"
              class="font-mono"
              error={first_error(@errors, "name")}
              help="Letters, digits, underscore, dot and hyphen. Runs are recorded under http://triggers.alternera/<name>."
            />
          </div>
          <.help_link topic={:pipeline_trigger_editor} />
        </div>

        <.callout :if={@state.error} id={@dom_prefix <> "error"} kind={:error} size={:sm} class="mt-4">
          {@state.error}
        </.callout>

        <div class="divide-y divide-gray-200 dark:divide-gray-700">
          <section id={@dom_prefix <> "what"} class="py-5 space-y-4">
            <.alternera_input
              id={@dom_prefix <> "description"}
              label="Description"
              type="textarea"
              rows={2}
              name="trigger_form[description]"
              value={@form["description"]}
              phx-debounce="300"
              error={first_error(@errors, "description")}
            />
            <div class="grid grid-cols-1 sm:grid-cols-2 gap-4">
              <div>
                <label
                  for={@dom_prefix <> "pipeline"}
                  class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                >
                  Pipeline
                </label>
                <.suggest_input
                  id={@dom_prefix <> "pipeline"}
                  name="trigger_form[pipeline_name]"
                  value={@form["pipeline_name"]}
                  suggestions={@pipeline_suggestions}
                  placeholder="Type to find a pipeline"
                  phx-debounce="200"
                  class={[
                    "alternera-input w-full font-mono",
                    @pipeline_error && "alternera-input-error"
                  ]}
                />
                <p class="text-xs text-gray-500 dark:text-gray-300 mt-1">
                  A run has no incoming request to forward, so it runs the pipeline's steps and stops there. To reach a server, call it from a step (Request, Call, SQS…).
                </p>
                <p :if={@pipeline_error} class="text-sm text-red-600 dark:text-red-400 mt-1">
                  {@pipeline_error}
                </p>
                <.callout
                  :if={@pipeline_unserved? and is_nil(@pipeline_error)}
                  id={@dom_prefix <> "pipeline-unserved"}
                  kind={:warning}
                  size={:sm}
                  class="mt-2"
                >
                  <:title>The proxy does not serve this pipeline</:title>
                  It is disabled, or, where the tenant uses releases, not in an active release yet. Every run fails until it is.
                </.callout>
                <.callout
                  :if={@pipeline_body && is_nil(@pipeline_error)}
                  id={@dom_prefix <> "pipeline-body"}
                  kind={:warning}
                  size={:sm}
                  class="mt-2"
                >
                  <:title>Body transformations are off for this tenant</:title>
                  <span :if={@pipeline_body == :refuse}>
                    This pipeline has body steps, which fail with body_unavailable: every message's run fails and the message is retried until the tenant's Allow body transformations is on.
                  </span>
                  <span :if={@pipeline_body == :bypass}>
                    This pipeline's body steps are skipped (Over the limit: Bypass): its runs never see a message's body until the tenant's Allow body transformations is on.
                  </span>
                </.callout>
              </div>
              <div>
                <label
                  for={@dom_prefix <> "client"}
                  class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                >
                  Run as
                </label>
                <.suggest_input
                  id={@dom_prefix <> "client"}
                  name="trigger_form[as_client_name]"
                  value={@form["as_client_name"]}
                  suggestions={@client_suggestions}
                  placeholder="Type to find a client"
                  phx-debounce="200"
                  class={[
                    "alternera-input w-full font-mono",
                    @client_error && "alternera-input-error"
                  ]}
                />
                <p class="text-xs text-gray-500 dark:text-gray-300 mt-1">
                  An active client that pipelines may act as.
                </p>
                <p :if={@client_error} class="text-sm text-red-600 dark:text-red-400 mt-1">
                  {@client_error}
                </p>
              </div>
            </div>
            <div class="flex flex-wrap gap-6">
              <.enabled_switch
                id={@dom_prefix <> "enabled"}
                name="trigger_form[enabled]"
                checked={@form["enabled"] == "true"}
              >
                Enabled
              </.enabled_switch>
              <.enabled_switch
                id={@dom_prefix <> "record-runs"}
                name="trigger_form[record_runs]"
                checked={@form["record_runs"] == "true"}
              >
                Record runs
              </.enabled_switch>
            </div>
            <fieldset
              :if={@state.environments != []}
              id={@dom_prefix <> "runs-in"}
              class="space-y-1"
            >
              <legend class="block text-sm font-medium text-gray-700 dark:text-gray-200 mb-1">
                Runs in
              </legend>
              <input type="hidden" name="trigger_form[runs_in_live]" value="false" />
              <input type="hidden" name="trigger_form[environment_ids][]" value="" />
              <div class="flex flex-wrap gap-x-5 gap-y-1">
                <label class="flex items-center gap-2 text-sm text-gray-700 dark:text-gray-300">
                  <input
                    type="checkbox"
                    id={@dom_prefix <> "runs-in-live"}
                    name="trigger_form[runs_in_live]"
                    value="true"
                    checked={@form["runs_in_live"] == "true"}
                    class="alternera-check"
                  />
                  <span class="font-medium">Live</span>
                </label>
                <label
                  :for={environment <- @state.environments}
                  class="flex items-center gap-2 text-sm text-gray-700 dark:text-gray-300"
                >
                  <input
                    type="checkbox"
                    id={@dom_prefix <> "runs-in-" <> to_string(environment.id)}
                    name="trigger_form[environment_ids][]"
                    value={environment.id}
                    checked={to_string(environment.id) in List.wrap(@form["environment_ids"])}
                    class="alternera-check"
                  />
                  <span class="font-medium">{environment.name}</span>
                  <span
                    :if={environment.location == :remote}
                    class="text-xs text-gray-500 dark:text-gray-300"
                  >
                    (on another installation)
                  </span>
                </label>
              </div>
              <p class="text-xs text-gray-500 dark:text-gray-300">
                Each place runs the trigger on its own, with its own counters, failures and limits, and calls the pipeline that place serves.
              </p>
              <p
                :if={first_error(@errors, "environment_ids")}
                class="text-sm text-red-600 dark:text-red-400"
              >
                {first_error(@errors, "environment_ids")}
              </p>
            </fieldset>
          </section>

          <section id={@dom_prefix <> "inputs"} class="py-5 space-y-3">
            <div>
              <h3 class="text-sm font-medium text-gray-900 dark:text-white">Inputs</h3>
              <p class="text-xs text-gray-500 dark:text-gray-300 mt-0.5">
                A value for each of the pipeline's call inputs. Values may hold tenant variables and secrets, filled in at each run.
              </p>
            </div>
            <p
              :if={@inputs == []}
              id={@dom_prefix <> "inputs-none"}
              class="text-xs text-gray-500 dark:text-gray-300"
            >
              {cond do
                @form["pipeline_id"] in [nil, ""] ->
                  "Pick a pipeline to fill its inputs."

                @mode == "source" ->
                  "The pipeline declares no call inputs besides message, which each message fills."

                true ->
                  "The pipeline declares no call inputs."
              end}
            </p>
            <.alternera_input
              :for={input <- @inputs}
              id={@dom_prefix <> "input-" <> param(input, "name")}
              label={param(input, "name")}
              name={"trigger_form[inputs][#{param(input, "name")}]"}
              value={Map.get(@form["inputs"] || %{}, param(input, "name"), "")}
              required={param(input, "required") == true}
              placeholder={default_text(input)}
              phx-debounce="300"
              class="font-mono"
              help={param(input, "description")}
            />
            <p
              :if={first_error(@errors, "inputs")}
              id={@dom_prefix <> "inputs-error"}
              class="text-sm text-red-600 dark:text-red-400"
            >
              {first_error(@errors, "inputs")}
            </p>
          </section>

          <section id={@dom_prefix <> "timing"} class="py-5 space-y-4">
            <h3 class="text-sm font-medium text-gray-900 dark:text-white">
              {if @kind == :source, do: "Polling", else: "Timing"}
            </h3>
            <.segmented
              :if={@kind == :schedule}
              id={@dom_prefix <> "mode"}
              label="Mode"
              field="mode"
              value={@mode}
              options={@modes}
              myself={@myself}
            />

            <div :if={@mode == "cron"} class="grid grid-cols-1 sm:grid-cols-2 gap-4">
              <.alternera_input
                id={@dom_prefix <> "cron"}
                label="Cron"
                name="trigger_form[cron]"
                value={@form["cron"]}
                placeholder="0 6 * * 1-5"
                phx-debounce="300"
                class="font-mono"
                error={first_error(@errors, "cron")}
                help="Five fields (minute hour day month weekday), or six with seconds first."
              />
              <.alternera_select
                id={@dom_prefix <> "timezone"}
                label="Time zone"
                name="trigger_form[timezone]"
                value={@form["timezone"]}
                options={@timezone_options}
                error={first_error(@errors, "timezone")}
              />
            </div>

            <.next_runs
              :if={@mode == "cron"}
              id={@dom_prefix <> "next-runs"}
              cron={@form["cron"]}
              timezone={@form["timezone"]}
              viewer_timezone={@viewer_timezone}
              now={@now}
            />

            <.alternera_input
              :if={@mode == "interval"}
              id={@dom_prefix <> "interval"}
              label="Every (seconds)"
              type="number"
              name="trigger_form[interval_s]"
              value={@form["interval_s"]}
              min="1"
              step="any"
              phx-debounce="300"
              error={first_error(@errors, "interval_s")}
              help="From one run's start to the next; 1 to 86400."
            />

            <div :if={@mode in ["continuous", "source"]} class="space-y-4">
              <.segmented
                id={@dom_prefix <> "placement"}
                label="Placement"
                field="placement"
                value={@form["placement"]}
                options={@placements}
                myself={@myself}
                error={first_error(@errors, "placement")}
              />
              <.alternera_input
                id={@dom_prefix <> "idle-delay"}
                label={
                  if @mode == "source",
                    do: "Wait after an empty poll (ms)",
                    else: "Wait after an empty run (ms)"
                }
                type="number"
                name="trigger_form[idle_delay_ms]"
                value={@form["idle_delay_ms"]}
                min="0"
                phx-debounce="300"
                error={first_error(@errors, "idle_delay_ms")}
                help={
                  if @mode == "source",
                    do: "Added to the poll's own wait for a first message.",
                    else: nil
                }
              />
              <.alternera_input
                :if={@mode == "source"}
                id={@dom_prefix <> "poll-wait"}
                label="Long poll wait (seconds)"
                type="number"
                name="trigger_form[poll_wait_s]"
                value={@form["poll_wait_s"]}
                min="1"
                max="60"
                placeholder="the source's longest"
                phx-debounce="300"
                error={first_error(@errors, "poll_wait_s")}
                help="How long one poll waits for a first message, at most the source's own longest (20 seconds for each source the proxy ships; Save refuses a longer one). Blank waits that longest; shorter answers an empty poll sooner, so an idle trigger polls more often."
              />
            </div>

            <.segmented
              :if={@mode in ["cron", "interval"]}
              id={@dom_prefix <> "overlap"}
              label="When a run falls due while one is in flight"
              field="overlap"
              value={@form["overlap"]}
              options={@overlaps}
              myself={@myself}
              error={first_error(@errors, "overlap")}
            />
          </section>

          <section
            :if={@mode == "source"}
            id={@dom_prefix <> "source-section"}
            class="py-5 space-y-4"
          >
            <div>
              <h3 class="flex items-center gap-1 text-sm font-medium text-gray-900 dark:text-white">
                Source <.help_link topic={:pipeline_trigger_source} />
              </h3>
              <p class="text-xs text-gray-500 dark:text-gray-300 mt-0.5">
                The queue the trigger reads. Its pipeline runs once per message: the body arrives as the run's request body and the rest as the call input message; the run's status settles it.
              </p>
            </div>
            <.alternera_select
              id={@dom_prefix <> "source"}
              label="Source"
              name="trigger_form[source]"
              value={@form["source"]}
              options={@source_options}
              prompt="Pick a source"
              error={first_error(@errors, "source")}
            />
            <.callout
              :if={@source_problem == :missing}
              id={@dom_prefix <> "source-missing"}
              kind={:warning}
              size={:sm}
            >
              No installed plugin offers the source {@form["source"]}. Its settings are kept as they were saved.
            </.callout>
            <p
              :if={@source_options == []}
              id={@dom_prefix <> "source-none"}
              class="text-xs text-gray-500 dark:text-gray-300"
            >
              No installed plugin offers a message source.
            </p>
            <div
              :if={@source_fields != []}
              id={@dom_prefix <> "source-settings"}
              class="grid grid-cols-1 sm:grid-cols-2 gap-4"
            >
              <.source_field
                :for={field <- @source_fields}
                id={@dom_prefix <> "source-setting-" <> field.key}
                field={field}
                value={Map.get(@form["source_settings"] || %{}, field.key, "")}
              />
            </div>
            <p
              :if={first_error(@errors, "source_settings")}
              id={@dom_prefix <> "source-settings-error"}
              class="text-sm text-red-600 dark:text-red-400"
            >
              {first_error(@errors, "source_settings")}
            </p>
            <div>
              <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">Message retry</h4>
              <p class="text-xs text-gray-500 dark:text-gray-300 mt-0.5">
                How long a message whose run failed waits before it comes back. A rejected message waits the same, and the queue's redrive policy moves it on.
              </p>
            </div>
            <div class="grid grid-cols-1 sm:grid-cols-2 gap-4">
              <.alternera_input
                id={@dom_prefix <> "retry-base"}
                label="Retry base (ms)"
                type="number"
                name="trigger_form[retry_base_ms]"
                value={@form["retry_base_ms"]}
                min="0"
                phx-debounce="300"
                error={first_error(@errors, "retry_base_ms")}
                help="Doubled for each earlier delivery, unless the run answered a Retry-After."
              />
              <.alternera_input
                id={@dom_prefix <> "retry-max"}
                label="Retry cap (ms)"
                type="number"
                name="trigger_form[retry_max_ms]"
                value={@form["retry_max_ms"]}
                min="0"
                phx-debounce="300"
                error={first_error(@errors, "retry_max_ms")}
                help="The longest a message waits; at most the source's longest hold."
              />
            </div>
            <div id={@dom_prefix <> "source-recording"}>
              <.segmented
                id={@dom_prefix <> "record-source-calls"}
                label="Record the source's calls"
                field="record_source_calls"
                value={@form["record_source_calls"]}
                options={@source_recordings}
                myself={@myself}
                error={first_error(@errors, "record_source_calls")}
              />
              <p
                id={@dom_prefix <> "record-source-calls-help"}
                class="text-xs text-gray-500 dark:text-gray-300 mt-1"
              >
                The trigger's own calls to the queue (polls, deletes, retries), recorded as exchanges in the trigger's trace; Record runs covers the runs.
                <strong>Polls with messages</strong>
                writes nothing while the queue is empty: a row for each poll that brings messages and for each settle call.
                <strong>Every call</strong>
                adds the empty polls: one per long poll while idle, which for Amazon SQS and Anypoint MQ (20 s) is about 4,320 rows a day.
              </p>
            </div>
          </section>

          <section id={@dom_prefix <> "limits"} class="py-5 space-y-4">
            <div>
              <h3 class="flex items-center gap-1 text-sm font-medium text-gray-900 dark:text-white">
                Limits and failures
                <.help_link :if={@mode == "source"} topic={:pipeline_trigger_source_limits} />
              </h3>
              <div
                :if={@mode == "source"}
                id={@dom_prefix <> "message-limits"}
                class="text-xs text-gray-500 dark:text-gray-300 mt-0.5 space-y-1"
              >
                <p>
                  Messages at once is how many run together; Messages per poll is how many one poll fetches. Those that cannot start at once wait here, hidden from other consumers, so a larger batch holds every message longer, and an instance that dies keeps them hidden that long. The Timeout bounds one run and is part of that hold.
                </p>
                <p>
                  Message retry decides when a failed message comes back; the poll pause stops polling after failures in a row; the wait after an empty poll follows a poll that brought nothing.
                </p>
                <p :if={@hold} id={@dom_prefix <> "hold"} class="text-gray-700 dark:text-gray-200">
                  Each message is hidden for up to {@hold}.
                </p>
              </div>
            </div>
            <div class="grid grid-cols-1 sm:grid-cols-2 gap-4">
              <.alternera_input
                id={@dom_prefix <> "max-parallel"}
                label={max_parallel_label(@mode)}
                type="number"
                name="trigger_form[max_parallel]"
                value={@form["max_parallel"]}
                min="1"
                max="100"
                phx-debounce="300"
                error={first_error(@errors, "max_parallel")}
                help={
                  if @mode == "source",
                    do: "The most messages whose runs are in flight at once.",
                    else: nil
                }
              />
              <.alternera_input
                :if={@mode == "source"}
                id={@dom_prefix <> "batch-size"}
                label="Messages per poll"
                type="number"
                name="trigger_form[batch_size]"
                value={@form["batch_size"]}
                min="1"
                max="100"
                placeholder="As many as are free"
                phx-debounce="300"
                error={first_error(@errors, "batch_size")}
                help="At most the source's batch; blank asks for as many as are free. The next poll waits until all have started."
              />
              <.alternera_input
                id={@dom_prefix <> "timeout"}
                label="Timeout (seconds)"
                type="number"
                name="trigger_form[timeout_s]"
                value={@form["timeout_s"]}
                min="1"
                max="900"
                step="any"
                phx-debounce="300"
                error={first_error(@errors, "timeout_s")}
                help={
                  if @mode == "source",
                    do:
                      "One message's run. The hold counts it once for each run a message may wait behind.",
                    else: nil
                }
              />
              <.alternera_input
                id={@dom_prefix <> "backoff-base"}
                label={if @mode == "source", do: "Poll pause base (ms)", else: "Backoff base (ms)"}
                type="number"
                name="trigger_form[backoff_base_ms]"
                value={@form["backoff_base_ms"]}
                min="100"
                phx-debounce="300"
                error={first_error(@errors, "backoff_base_ms")}
                help={
                  if @mode == "source",
                    do:
                      "After a failed poll, or too many retried messages in a row, polling pauses this long, doubling each time.",
                    else: nil
                }
              />
              <.alternera_input
                id={@dom_prefix <> "backoff-max"}
                label={if @mode == "source", do: "Poll pause cap (ms)", else: "Backoff cap (ms)"}
                type="number"
                name="trigger_form[backoff_max_ms]"
                value={@form["backoff_max_ms"]}
                min="100"
                phx-debounce="300"
                error={first_error(@errors, "backoff_max_ms")}
              />
              <.alternera_input
                id={@dom_prefix <> "notify-after"}
                label={
                  if @mode == "source",
                    do: "Notify after this many failed polls or retried messages in a row",
                    else: "Notify after this many failures in a row"
                }
                type="number"
                name="trigger_form[notify_after_failures]"
                value={@form["notify_after_failures"]}
                min="1"
                phx-debounce="300"
                error={first_error(@errors, "notify_after_failures")}
              />
            </div>
          </section>
        </div>
      </form>
    </div>
    """
  end

  # The sources the picker offers; a saved one it would not offer (no
  # longer installed) stays listed under its name, so the
  # form shows it.
  defp source_options(%{sources: sources, source_view: view}) do
    if view.status in [:none, :ok],
      do: sources,
      else: sources ++ [{view.id, view.name}]
  end

  # What is wrong with the picked source, in Source mode: nil or `:missing`
  # (`refresh_source/1`).
  defp source_problem(state) do
    if form_mode(state) == :source and state.source_view.status == :missing,
      do: :missing
  end

  attr :id, :string, required: true
  attr :field, :map, required: true
  attr :value, :string, required: true

  # One of a source's settings, drawn from its schema entry by the
  # Configuration step's own input (`PluginSettingsGroup.setting_input/1`):
  # its label (`Plugin.field_label/1`; the key, in mono, when it has none),
  # the description under it.
  defp source_field(assigns) do
    assigns =
      assign(assigns,
        name: "trigger_form[source_settings][#{assigns.field.key}]",
        label: Alternera.Plugin.field_label(assigns.field),
        mono?: Map.get(assigns.field, :label) in [nil, ""]
      )

    ~H"""
    <div id={@id <> "-row"}>
      <label for={@id} class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
        <span class={@mono? && "font-mono"}>{@label}</span>
        <span :if={@field.required} class="text-red-600 dark:text-red-300">*</span>
      </label>
      <PluginSettingsGroup.setting_input
        id={@id}
        name={@name}
        field={@field}
        value={@value}
        class="alternera-input w-full"
      />
      <PluginSettingsGroup.help_text id={@id <> "-help"} text={@field.description} />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :field, :string, required: true
  attr :value, :string, default: nil
  attr :options, :list, required: true
  attr :myself, :any, required: true
  attr :error, :string, default: nil

  defp segmented(assigns) do
    ~H"""
    <div>
      <div
        id={@id <> "-label"}
        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
      >
        {@label}
      </div>
      <div id={@id} role="radiogroup" aria-labelledby={@id <> "-label"} class="alternera-segmented">
        <button
          :for={{choice, text} <- @options}
          type="button"
          id={@id <> "-" <> choice}
          role="radio"
          aria-checked={to_string(@value == choice)}
          phx-click="set_choice"
          phx-value-field={@field}
          phx-value-choice={choice}
          phx-target={@myself}
          class="alternera-segment px-3"
        >
          {text}
        </button>
      </div>
      <p :if={@error} class="text-sm text-red-600 dark:text-red-400 mt-1">{@error}</p>
    </div>
    """
  end

  defp first_error(errors, field) do
    case Map.get(errors, field) do
      [message | _] -> message
      _none -> nil
    end
  end

  # A declared parameter's key, written with string or atom keys.
  defp param(entry, key) do
    value =
      case Map.fetch(entry, key) do
        {:ok, value} -> value
        :error -> Map.get(entry, String.to_existing_atom(key))
      end

    if key == "name" and is_binary(value), do: String.trim(value), else: value
  end

  defp default_text(input) do
    case param(input, "default") do
      nil -> nil
      default -> "Default: #{default}"
    end
  end
end
