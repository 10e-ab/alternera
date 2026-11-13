defmodule AlterneraProxy.Pipelines.Schedules.Validate do
  @moduledoc """
  Refuses a `Pipelines.Schedule` write that could not run:

  - the timing its mode needs: a cron expression that parses (five fields,
    or six with seconds first) in a time zone that exists, or an interval;
  - `spread`, which only a continuous schedule may use;
  - a backoff cap below its base;
  - a pipeline that is not the tenant's;
  - a proxy user that is not the tenant's, active and granted to pipelines;
  - a required call input of the pipeline that `inputs` leaves out;
  - for an enabled schedule, a sum of `max_parallel` over the tenant's
    enabled schedules past the tenant's `max_scheduled_runs`.

  The pipeline, proxy user and input checks run when the write changes
  them or enables the schedule, so a schedule whose proxy user lost its
  grant can still be disabled or deleted.
  """

  use Ash.Resource.Validation

  require Ash.Query
  require Logger

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.Pipelines.Declarations
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Schedule
  alias AlterneraProxy.Pipelines.Schedules.Timing
  alias AlterneraProxy.SystemActor

  @impl true
  def validate(changeset, _opts, _context) do
    with :ok <- timing(changeset),
         :ok <- placement(changeset),
         :ok <- backoff(changeset),
         :ok <- pipeline_and_inputs(changeset),
         :ok <- proxy_user(changeset) do
      tenant_cap(changeset)
    end
  end

  defp timing(changeset) do
    case value(changeset, :mode) do
      :cron ->
        with {:error, message} <-
               Timing.check_cron(value(changeset, :cron), value(changeset, :timezone)) do
          {:error, field: :cron, message: message}
        end

      :interval ->
        if is_integer(value(changeset, :interval_ms)),
          do: :ok,
          else: {:error, field: :interval_ms, message: "an interval schedule needs interval_ms"}

      :continuous ->
        :ok
    end
  end

  defp placement(changeset) do
    if value(changeset, :placement) == :spread and value(changeset, :mode) != :continuous do
      {:error,
       field: :placement,
       message: "only a continuous schedule can spread; cron and interval run on one node"}
    else
      :ok
    end
  end

  defp backoff(changeset) do
    if value(changeset, :backoff_max_ms) < value(changeset, :backoff_base_ms) do
      {:error, field: :backoff_max_ms, message: "the backoff cap is below its base"}
    else
      :ok
    end
  end

  defp pipeline_and_inputs(changeset) do
    if checking?(changeset, [:pipeline_id, :inputs]) do
      tenant_id = value(changeset, :tenant_id)

      case read_pipeline(tenant_id, value(changeset, :pipeline_id)) do
        {:ok, pipeline} -> required_inputs(pipeline, value(changeset, :inputs) || %{})
        :not_found -> {:error, field: :pipeline_id, message: "no such pipeline in the tenant"}
      end
    else
      :ok
    end
  end

  defp required_inputs(pipeline, inputs) do
    missing =
      pipeline.parameters
      |> Declarations.input_parameters()
      |> Declarations.required()
      |> Enum.reject(&Map.has_key?(inputs, &1))

    case missing do
      [] ->
        :ok

      names ->
        {:error,
         field: :inputs,
         message: "the pipeline's required inputs have no value: #{Enum.join(names, ", ")}"}
    end
  end

  defp read_pipeline(tenant_id, pipeline_id) when is_binary(pipeline_id) do
    Pipeline
    |> Ash.Query.filter(id == ^pipeline_id and tenant_id == ^tenant_id)
    |> Ash.Query.select([:id, :parameters])
    |> Ash.read_one(actor: SystemActor.new(), authorize?: false, tenant: tenant_id)
    |> case do
      {:ok, %Pipeline{} = pipeline} ->
        {:ok, pipeline}

      {:ok, nil} ->
        :not_found

      {:error, error} ->
        Logger.error(
          "[Schedules.Validate] Could not read pipeline #{pipeline_id}: #{inspect(error)}"
        )

        :not_found
    end
  end

  defp read_pipeline(_tenant_id, _pipeline_id), do: :not_found

  defp proxy_user(changeset) do
    if checking?(changeset, [:proxy_user_id]) do
      case ProxyUser.fetch_granted_proxy_user(
             value(changeset, :tenant_id),
             value(changeset, :proxy_user_id)
           ) do
        {:ok, _user} ->
          :ok

        {:error, :not_found} ->
          {:error,
           field: :proxy_user_id,
           message: "the proxy user must be the tenant's, active and granted to pipelines"}
      end
    else
      :ok
    end
  end

  # Only an enabled schedule counts, and only a write that enables it or
  # raises its parallelism can take the sum past the cap.
  defp tenant_cap(changeset) do
    if value(changeset, :enabled) == true and checking?(changeset, [:max_parallel]) do
      tenant_id = value(changeset, :tenant_id)
      own = value(changeset, :max_parallel)

      with {:ok, cap} <- max_scheduled_runs(tenant_id),
           {:ok, others} <- others_parallel(tenant_id, changeset.data.id) do
        if others + own > cap do
          {:error,
           field: :max_parallel,
           message:
             "the tenant's enabled schedules would run #{others + own} at once; " <>
               "max_scheduled_runs is #{cap}"}
        else
          :ok
        end
      else
        # Refused rather than let an unread sum pass the cap (logged by the read).
        :error ->
          {:error, field: :max_parallel, message: "could not check the tenant's schedule cap"}
      end
    else
      :ok
    end
  end

  defp others_parallel(tenant_id, own_id) do
    Schedule
    |> Ash.Query.filter(tenant_id == ^tenant_id and enabled == true)
    |> Ash.Query.select([:id, :max_parallel])
    |> Ash.read(actor: SystemActor.new(), authorize?: false)
    |> case do
      {:ok, schedules} ->
        {:ok,
         schedules
         |> Enum.reject(&(&1.id == own_id))
         |> Enum.map(& &1.max_parallel)
         |> Enum.sum()}

      {:error, error} ->
        Logger.error(
          "[Schedules.Validate] Could not read tenant #{tenant_id}'s schedules: #{inspect(error)}"
        )

        :error
    end
  end

  defp max_scheduled_runs(tenant_id) do
    case AlterneraProxy.Accounts.Tenant
         |> Ash.Query.filter(id == ^tenant_id)
         |> Ash.Query.select([:id, :max_scheduled_runs])
         |> Ash.read_one(actor: SystemActor.new(), authorize?: false) do
      {:ok, %{max_scheduled_runs: cap}} when is_integer(cap) ->
        {:ok, cap}

      other ->
        Logger.error(
          "[Schedules.Validate] Could not read tenant #{tenant_id}'s max_scheduled_runs: " <>
            inspect(other)
        )

        :error
    end
  end

  # The write changes one of `fields`, or enables the schedule, or creates it.
  defp checking?(changeset, fields) do
    changeset.action_type == :create or
      Enum.any?(fields, &Ash.Changeset.changing_attribute?(changeset, &1)) or
      (Ash.Changeset.changing_attribute?(changeset, :enabled) and
         Ash.Changeset.get_attribute(changeset, :enabled) == true)
  end

  defp value(changeset, field), do: Ash.Changeset.get_attribute(changeset, field)
end
