defmodule ReactiveProxy.Pipelines.Changes.ValidateSteps do
  @moduledoc """
  Checks a pipeline's `steps` on every write (UI, JSON:API, MCP, import).

  Each step must name an installed plugin, and that plugin's `init/1` must
  accept its settings; an error names the step's position (1-based) and
  carries the plugin's own message. Steps are stored in their normalized
  form (`Pipelines.Step.normalize/1`).

  A step whose plugin is licence-gated is refused when the feature is not
  enabled, unless an identical step is already stored on the pipeline. That
  keeps a pipeline editable after a licence lapses: its stored gated steps
  can stay, or be removed, but not be added or changed. The runner never
  applies them while the feature is off.

  A step naming a plugin this installation does not have gets the same
  exemption, for a pipeline stored while the plugin was installed: an
  identical stored step can stay, be moved or be removed. An import keeps
  such a step as well (`import_context/0`), so a pipeline exported from an
  installation with more plugins lands whole. Either way the step is
  logged, shown unavailable and never run (`Pipelines.Runner`). A new or
  changed step naming an unknown plugin is refused.

  A stored step whose settings its plugin now refuses (an entry stored
  before a check existed) gets the same exemption: left as it was it does
  not block other edits, and traffic loads it leniently, skipping only the
  entries the plugin cannot use (`ReactiveProxy.Plugin`'s `load/1`). A new
  or changed step is checked in full.

  Only a write that changes `steps` is checked, so a pipeline holding a step
  its plugin no longer accepts stays editable and can be disabled.

  Every step has a step id (`id`, `Pipelines.Step`; the plugin id is
  `plugin`). A given step id must be a slug of at most 64 characters and
  unique within the pipeline, or the write is refused at that step ("step
  2: id …"). A step without one gets an id once the steps are accepted
  (`Step.assign_ids/2`, in step order): the stored id of an identical
  stored step that no other step has, else its default (`<plugin>-<n>`).
  So a step id is assigned when its step is created and kept after, also
  by a client that sends the steps back without ids. A step may carry a
  `description`: free text of at most 500 characters without control
  characters but the line break ("step 2: description …" otherwise). The
  exemptions above compare steps without their ids and descriptions
  (`Step.definition/1`), so changing either on a stored step does not
  count as changing it.

  A step may carry `enabled`, a boolean ("step 2: enabled must be true or
  false" otherwise); a disabled step is stored as `"enabled" => false`,
  an enabled one without the key. A disabled step is checked like any
  other, so it can be enabled later without surprises, and the exemptions
  ignore `enabled` as well: disabling or enabling a stored gated or
  unknown-plugin step leaves it unchanged. A pipeline whose steps are all
  disabled is valid.
  """
  use Ash.Resource.Change

  require Logger

  alias ReactiveProxy.Pipelines.Step
  alias ReactiveProxy.Plugins

  @import_key :pipeline_import

  @doc """
  The changeset context an import writes a pipeline with
  (`Ash.Changeset.for_create/4`, `for_update/4` `:context`), so a step
  naming a plugin that is not installed is kept rather than refused.
  """
  @spec import_context() :: map()
  def import_context, do: %{@import_key => true}

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.fetch_change(changeset, :steps) do
      {:ok, steps} -> validate(changeset, steps || [])
      :error -> changeset
    end
  end

  defp validate(changeset, steps) when is_list(steps) do
    stored = stored_steps(changeset)
    import? = Map.get(changeset.context, @import_key) == true

    {normalized, errors} =
      steps
      |> Enum.with_index(1)
      |> Enum.reduce({[], []}, fn {step, position}, {kept, errors} ->
        case check(step, stored, import?) do
          {:ok, normalized} -> {[normalized | kept], errors}
          {:error, message} -> {kept, ["step #{position}: #{message}" | errors]}
        end
      end)

    normalized = Enum.reverse(normalized)
    errors = Enum.reverse(errors) ++ identity_errors(steps)

    case errors do
      [] ->
        with_ids = Step.assign_ids(normalized, stored_full_steps(changeset))
        Ash.Changeset.force_change_attribute(changeset, :steps, with_ids)

      errors ->
        Logger.warning("Pipeline steps refused: #{Enum.join(errors, "; ")}")

        Enum.reduce(errors, changeset, fn message, acc ->
          Ash.Changeset.add_error(acc, field: :steps, message: message)
        end)
    end
  end

  defp validate(changeset, _steps),
    do: Ash.Changeset.add_error(changeset, field: :steps, message: "steps must be a list")

  # The given step ids and descriptions: each id valid (`Step.id_error/1`)
  # and not used by an earlier step, each description valid
  # (`Step.description_error/1`). A step that cannot be read has its own
  # error (`check/3`).
  defp identity_errors(steps) do
    {errors, _seen} =
      steps
      |> Enum.with_index(1)
      |> Enum.reduce({[], %{}}, fn {step, position}, {errors, seen} ->
        case Step.normalize(step) do
          {:ok, normalized} ->
            {id_errors, seen} = id_errors(normalized, position, seen)
            # Reversed at the end: the id's error first, then the description's.
            {enabled_errors(normalized, position) ++
               description_errors(normalized, position) ++ id_errors ++ errors, seen}

          :error ->
            {errors, seen}
        end
      end)

    Enum.reverse(errors)
  end

  defp id_errors(%{"id" => id}, position, seen) do
    cond do
      message = Step.id_error(id) ->
        {["step #{position}: #{message}"], seen}

      earlier = Map.get(seen, id) ->
        {["step #{position}: id #{inspect(id)} is already used by step #{earlier}"], seen}

      true ->
        {[], Map.put(seen, id, position)}
    end
  end

  defp id_errors(_step_without_id, _position, seen), do: {[], seen}

  defp description_errors(%{"description" => description}, position) do
    case Step.description_error(description) do
      nil -> []
      message -> ["step #{position}: #{message}"]
    end
  end

  defp description_errors(_step_without_description, _position), do: []

  defp enabled_errors(%{"enabled" => enabled}, position) do
    case Step.enabled_error(enabled) do
      nil -> []
      message -> ["step #{position}: #{message}"]
    end
  end

  defp enabled_errors(_enabled_step, _position), do: []

  defp check(step, stored, import?) do
    with {:ok, step} <- normalize(step) do
      case fetch_plugin(step) do
        {:ok, plugin} ->
          with :ok <- init(plugin, step, stored),
               :ok <- licensed(plugin, step, stored) do
            {:ok, step}
          end

        {:error, message} ->
          keep_unknown(step, message, stored, import?)
      end
    end
  end

  defp normalize(step) do
    case Step.normalize(step) do
      {:ok, step} ->
        {:ok, step}

      :error ->
        {:error,
         ~s(must be an object with a "plugin", optional "settings", "id", "description" and "enabled")}
    end
  end

  defp fetch_plugin(%{"plugin" => id}) do
    case Plugins.fetch(id) do
      {:ok, plugin} -> {:ok, plugin}
      :error -> {:error, "plugin #{inspect(id)} is not installed"}
    end
  end

  # Its settings cannot be checked without the plugin; they are kept as
  # they came.
  defp keep_unknown(%{"plugin" => id} = step, message, stored, import?) do
    cond do
      import? ->
        Logger.warning(
          "Pipeline import keeps a step of plugin #{inspect(id)}, which is not installed; " <>
            "it will not run"
        )

        {:ok, step}

      stored?(step, stored) ->
        {:ok, step}

      true ->
        {:error, message}
    end
  end

  # Whether an identical step is stored: plugin and settings, whatever its
  # step id and description (`stored_steps/1` holds them without).
  defp stored?(step, stored), do: Step.definition(step) in stored

  # A stored step its plugin now refuses (an entry stored before a check
  # existed) may stay as it is: traffic loads it leniently, skipping that
  # entry (`Pipelines.Runner`). Changing it means fixing it.
  defp init(plugin, %{"settings" => settings} = step, stored) do
    case plugin.init(settings) do
      {:ok, _opts} ->
        :ok

      {:error, messages} ->
        message = Enum.join(messages, "; ")

        if stored?(step, stored) do
          Logger.warning(
            "Pipeline write keeps a stored #{plugin.__plugin__().id} step as it was, " <>
              "although its plugin refuses it now: #{message}"
          )

          :ok
        else
          {:error, message}
        end
    end
  end

  defp licensed(plugin, step, stored) do
    meta = plugin.__plugin__()

    cond do
      Plugins.licensed?(plugin) -> :ok
      stored?(step, stored) -> :ok
      true -> {:error, "the #{meta.name} plugin needs the #{meta.feature} licence feature"}
    end
  end

  # The stored steps without their ids and descriptions, for the
  # exemptions above.
  defp stored_steps(changeset),
    do: changeset |> stored_full_steps() |> Enum.map(&Step.definition/1)

  defp stored_full_steps(%{data: %{steps: steps}}) when is_list(steps) do
    Enum.flat_map(steps, fn step ->
      case Step.normalize(step) do
        {:ok, step} -> [step]
        :error -> []
      end
    end)
  end

  defp stored_full_steps(_changeset), do: []
end
