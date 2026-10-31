defmodule AlterneraProxyWeb.PipelinesLive.TestSchedule do
  @moduledoc """
  A pipeline test schedule in the UI (spec 067 S8, FR-034, FR-055): the
  editor's Tests panel sets one on its pipeline, and the Pipelines page on
  a node of its labels tree. Both use the reads, writes and form here.

  A schedule is a `Testing.PipelineTestSchedule`: a cron expression, an
  enabled flag and when it last ran, on one pipeline (`pipeline_id`) or a
  tree node (`labels`, the node's grouping pairs from the tree's root,
  `[[key, value], …]`, a nil value for "(no key)"). A node's schedule
  names the node alone, not the page's label filters, so it shows and
  runs whatever the filters say.

  Setting a schedule is free; `Workers.PipelineTestScheduler` runs it only
  while `scheduled_pipeline_tests` is licensed. Without it the form stays
  and says so (`licence_note/1`). Writing needs `tenant_admin` or
  `test_admin` (`TestWriteAccess`); every member reads.

  The form is a plain map form (`as: :schedule`, `cron_schedule` and
  `enabled`): a change parses the cron at once and shows its error; a
  save shows the resource's errors on the field they name. The Enabled
  switch is a `switch_button` (its own event) with a hidden field the
  form posts.
  """

  use Phoenix.Component

  require Ash.Query
  require Logger

  import AlterneraProxyWeb.Components.Callout, only: [callout: 1]
  import AlterneraProxyWeb.Components.EnabledSwitch, only: [switch_button: 1]
  import AlterneraProxyWeb.Components.InputField, only: [input: 1]

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Testing.PipelineTestSchedule
  alias AlterneraProxyWeb.NotificationHelpers
  alias Crontab.CronExpression.Parser

  @feature :scheduled_pipeline_tests

  @doc "Whether scheduled runs are licensed (`scheduled_pipeline_tests`)."
  @spec licensed?() :: boolean()
  def licensed?, do: Licensing.feature_enabled?(@feature)

  # ── reads ──────────────────────────────────────────────────────────────

  @doc "The schedule of pipeline `pipeline_id`, or nil (a failed read is logged)."
  @spec for_pipeline(String.t() | nil, String.t() | nil, term()) ::
          PipelineTestSchedule.t() | nil
  def for_pipeline(nil, _tenant_id, _user), do: nil
  def for_pipeline(_pipeline_id, nil, _user), do: nil

  def for_pipeline(pipeline_id, tenant_id, user) do
    PipelineTestSchedule
    |> Ash.Query.filter(pipeline_id == ^pipeline_id)
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, [schedule | _]} ->
        schedule

      {:ok, []} ->
        nil

      {:error, error} ->
        Logger.error(
          "PipelinesLive.TestSchedule: could not read the schedule of pipeline " <>
            "#{pipeline_id}: #{inspect(error)}"
        )

        nil
    end
  end

  @doc """
  The tenant's tree-node schedules, by their labels (`labels_key/1`); a
  failed read is logged and reads as none.
  """
  @spec by_labels(String.t() | nil, term()) :: %{list() => PipelineTestSchedule.t()}
  def by_labels(nil, _user), do: %{}

  def by_labels(tenant_id, user) do
    PipelineTestSchedule
    |> Ash.Query.filter(not is_nil(labels))
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, schedules} ->
        Map.new(schedules, &{&1.labels, &1})

      {:error, error} ->
        Logger.error(
          "PipelinesLive.TestSchedule: could not read the node schedules of #{tenant_id}: " <>
            inspect(error)
        )

        %{}
    end
  end

  @doc "A node's pairs (`TestStatus.node_pairs/2`) as a schedule stores them."
  @spec labels_key([{String.t(), String.t() | nil}]) :: [[String.t() | nil]]
  def labels_key(pairs), do: Enum.map(pairs, fn {key, value} -> [key, value] end)

  @doc """
  The node schedules of `by_labels` (`by_labels/2`) placed on the groups of
  the labels tree `nodes`, by tree path: `%{path => %{cron: …, enabled: …}}`,
  plain values for the tree's node state. A group's pairs run from the
  root as `TestStatus.node_pairs/2` builds them.
  """
  @spec by_path([tuple()], map()) :: %{String.t() => map()}
  def by_path(_nodes, by_labels) when by_labels == %{}, do: %{}
  def by_path(nodes, by_labels), do: walk(nodes, [], by_labels, %{})

  defp walk(nodes, above, by_labels, acc) do
    Enum.reduce(nodes, acc, fn
      {:group, group}, acc ->
        key = above ++ [[group.key, if(group[:missing?], do: nil, else: group.value)]]

        acc =
          case by_labels[key] do
            nil ->
              acc

            schedule ->
              Map.put(acc, group.path, %{cron: schedule.cron_schedule, enabled: schedule.enabled})
          end

        walk(group.children, key, by_labels, acc)

      _leaf, acc ->
        acc
    end)
  end

  # ── writes ─────────────────────────────────────────────────────────────

  @doc """
  Creates the schedule of `target` (`{:pipeline, id}` or `{:labels, pairs}`)
  or updates `existing`, from the form's params. `{:error, form}` carries
  the errors to show; every failure is logged.
  """
  @spec save(PipelineTestSchedule.t() | nil, tuple(), map(), term(), String.t()) ::
          {:ok, PipelineTestSchedule.t()} | {:error, Phoenix.HTML.Form.t()}
  def save(existing, target, params, user, tenant_id) do
    attrs = %{
      cron_schedule: String.trim(params["cron_schedule"] || ""),
      enabled: params["enabled"] != "false"
    }

    result =
      case existing do
        nil ->
          PipelineTestSchedule.create(Map.merge(attrs, target_attrs(target)),
            actor: user,
            tenant: tenant_id
          )

        schedule ->
          PipelineTestSchedule.update(schedule, attrs, actor: user, tenant: tenant_id)
      end

    case result do
      {:ok, schedule} ->
        {:ok, schedule}

      {:error, error} ->
        Logger.error(
          "PipelinesLive.TestSchedule: could not save the schedule of #{inspect(target)}: " <>
            inspect(error)
        )

        {:error, form(params, field_errors(error))}
    end
  end

  defp target_attrs({:pipeline, id}), do: %{pipeline_id: id}
  defp target_attrs({:labels, pairs}), do: %{labels: labels_key(pairs)}

  @doc "Removes `schedule`; a failure is logged."
  @spec remove(PipelineTestSchedule.t(), term(), String.t()) :: :ok | {:error, term()}
  def remove(schedule, user, tenant_id) do
    case PipelineTestSchedule.destroy(schedule, actor: user, tenant: tenant_id) do
      :ok ->
        :ok

      {:ok, _destroyed} ->
        :ok

      {:error, error} ->
        Logger.error(
          "PipelinesLive.TestSchedule: could not remove schedule #{schedule.id}: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  # The resource's errors on the fields the form shows; any other goes on
  # the cron field, worded as the notification would word it, so a save
  # never fails without saying why.
  defp field_errors(error) do
    errors =
      for %{field: field} = e <- List.wrap(Ash.Error.to_error_class(error).errors),
          field in [:cron_schedule, :enabled],
          do: {field, {Map.get(e, :message) || "is invalid", []}}

    case errors do
      [] -> [cron_schedule: {NotificationHelpers.format_ash_error(error), []}]
      errors -> errors
    end
  end

  # ── the form ───────────────────────────────────────────────────────────

  @doc "The form for `schedule` (nil for a new one: hourly, enabled)."
  @spec new_form(PipelineTestSchedule.t() | nil) :: Phoenix.HTML.Form.t()
  def new_form(nil), do: form(%{"cron_schedule" => "0 * * * *", "enabled" => "true"}, [])

  def new_form(schedule),
    do:
      form(
        %{"cron_schedule" => schedule.cron_schedule, "enabled" => to_string(schedule.enabled)},
        []
      )

  @doc "A change to the form: the cron is parsed at once and its error shown."
  @spec validate(map()) :: Phoenix.HTML.Form.t()
  def validate(params) do
    errors =
      case Parser.parse(String.trim(params["cron_schedule"] || "")) do
        {:ok, _cron} -> []
        {:error, reason} -> [cron_schedule: {"is not a cron expression: #{reason}", []}]
      end

    form(params, errors)
  end

  @doc "The form with its Enabled switch flipped."
  @spec toggle_enabled(Phoenix.HTML.Form.t()) :: Phoenix.HTML.Form.t()
  def toggle_enabled(form) do
    enabled = if form.params["enabled"] == "false", do: "true", else: "false"
    form(Map.put(form.params, "enabled", enabled), form.errors)
  end

  defp form(params, errors),
    do:
      to_form(params,
        as: :schedule,
        errors: errors,
        action: if(errors == [], do: nil, else: :validate)
      )

  # ── rendering ──────────────────────────────────────────────────────────

  @doc """
  The schedule in words, read-only: the cron, enabled or paused, and when
  it last ran. "No schedule" without one.
  """
  attr :id, :string, required: true
  attr :schedule, :any, default: nil
  attr :timezone, :string, default: "UTC"

  def summary(assigns) do
    ~H"""
    <p id={@id} class="text-xs text-gray-700 dark:text-gray-300">
      <%= if @schedule do %>
        Runs on
        <code class="font-mono" data-cron={@schedule.cron_schedule}>{@schedule.cron_schedule}</code>
        (UTC) ·
        <span data-enabled={to_string(@schedule.enabled)}>
          {if @schedule.enabled, do: "enabled", else: "paused"}
        </span>
        · {last_run(@schedule, @timezone)}
      <% else %>
        No schedule.
      <% end %>
    </p>
    """
  end

  defp last_run(%{last_run_at: nil}, _timezone), do: "not run yet"

  defp last_run(%{last_run_at: at}, timezone) do
    local =
      case DateTime.shift_zone(at, timezone) do
        {:ok, local} -> local
        {:error, _reason} -> at
      end

    "last run #{Calendar.strftime(local, "%Y-%m-%d %H:%M:%S")}"
  end

  @doc """
  The licensing note, shown beside the schedule controls while
  `scheduled_pipeline_tests` is not licensed.
  """
  attr :id, :string, required: true
  attr :class, :string, default: nil

  def licence_note(assigns) do
    ~H"""
    <.callout id={@id} kind={:info} size={:sm} class={@class}>
      <:title>Scheduled runs are not covered by the current licence</:title>
      <p>
        A schedule can still be set and is kept, but it runs only once licensing covers scheduled pipeline tests. Running tests by hand stays free.
      </p>
    </.callout>
    """
  end

  @doc """
  The schedule form: the cron with a hint, the Enabled switch, Save and
  Cancel. `on_change`, `on_submit`, `on_toggle` and `on_cancel` are the
  events; `target` the LiveComponent, if any.
  """
  attr :id, :string, required: true
  attr :form, :any, required: true
  attr :on_change, :string, required: true
  attr :on_submit, :string, required: true
  attr :on_toggle, :string, required: true
  attr :on_cancel, :string, default: nil
  attr :target, :any, default: nil

  def schedule_form(assigns) do
    assigns = assign(assigns, :enabled, assigns.form.params["enabled"] != "false")

    ~H"""
    <.form
      for={@form}
      id={@id}
      phx-change={@on_change}
      phx-submit={@on_submit}
      phx-target={@target}
      class="space-y-2"
    >
      <div class="flex flex-wrap items-start gap-3">
        <div class="w-48">
          <.input
            field={@form[:cron_schedule]}
            id={"#{@id}-cron"}
            label="Cron (UTC)"
            control_size="sm"
            class="mt-1 block w-full font-mono"
            phx-debounce="300"
            autocomplete="off"
          />
        </div>
        <div class="flex items-center gap-1.5 pt-7">
          <input type="hidden" name={@form[:enabled].name} value={to_string(@enabled)} />
          <.switch_button
            id={"#{@id}-enabled"}
            checked={@enabled}
            phx-click={@on_toggle}
            phx-target={@target}
            aria-label="Schedule enabled"
          />
          <label
            for={"#{@id}-enabled"}
            class="text-xs font-medium text-gray-700 dark:text-gray-200 cursor-pointer"
          >
            {if @enabled, do: "Enabled", else: "Paused"}
          </label>
        </div>
      </div>
      <p class="text-xs text-gray-500 dark:text-gray-300">
        Minute, hour, day of month, month, day of week, in UTC:
        <code class="font-mono">0 * * * *</code>
        runs hourly, <code class="font-mono">*/15 * * * *</code>
        every 15 minutes, <code class="font-mono">0 6 * * 1-5</code>
        at 06:00 on weekdays.
      </p>
      <div class="flex items-center gap-2">
        <button
          type="submit"
          id={"#{@id}-save"}
          class="alternera-btn alternera-btn-primary alternera-btn-xs"
        >
          Save schedule
        </button>
        <button
          :if={@on_cancel}
          type="button"
          id={"#{@id}-cancel"}
          phx-click={@on_cancel}
          phx-target={@target}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          Cancel
        </button>
      </div>
    </.form>
    """
  end
end
