defmodule AlterneraProxy.Pipelines.Schedules.Validate do
  @moduledoc """
  Refuses a `Pipelines.Schedule` write that could not run:

  - the timing its mode needs: a cron expression that parses (five fields,
    or six with seconds first) in a time zone that exists, or an interval;
  - `spread`, which only a continuous or consume schedule may use;
  - a backoff cap below its base, and a retry cap below its base;
  - for a consume schedule: no `source`, a source whose settings its
    plugin refuses (`Schedules.Source.check/2`), a `timeout_ms` that with
    the settle margin is longer than the source holds a message, a
    pipeline that cannot take the call input `message` (it declares
    inputs, none of them a json `message`), and `inputs` that hold a
    `message` of their own; for any other mode, a `source` or source
    settings;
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
  alias AlterneraProxy.Pipelines.Schedules.Source
  alias AlterneraProxy.Pipelines.Schedules.Timing
  alias AlterneraProxy.SystemActor

  @impl true
  def validate(changeset, _opts, _context) do
    with :ok <- timing(changeset),
         :ok <- placement(changeset),
         :ok <- backoff(changeset),
         :ok <- retry(changeset),
         :ok <- source(changeset),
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

      mode when mode in [:continuous, :consume] ->
        :ok
    end
  end

  defp placement(changeset) do
    if value(changeset, :placement) == :spread and
         value(changeset, :mode) not in [:continuous, :consume] do
      {:error,
       field: :placement,
       message:
         "only a continuous or consume schedule can spread; cron and interval run on one node"}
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

  defp retry(changeset) do
    if value(changeset, :retry_max_ms) < value(changeset, :retry_base_ms) do
      {:error, field: :retry_max_ms, message: "the retry cap is below its base"}
    else
      :ok
    end
  end

  # What a settle may take after a run's time is up: a message's hold
  # covers the run and this (`Schedules.Runner`).
  @settle_margin_ms 30_000

  @doc "The time a consume schedule leaves to settle a message after its run, in ms."
  @spec settle_margin_ms() :: pos_integer()
  def settle_margin_ms, do: @settle_margin_ms

  defp source(changeset) do
    source = value(changeset, :source)
    settings = value(changeset, :source_settings) || %{}

    cond do
      value(changeset, :mode) != :consume and not is_nil(source) ->
        {:error,
         field: :source, message: "only a consume schedule reads a message source: clear source"}

      value(changeset, :mode) != :consume and settings != %{} ->
        {:error,
         field: :source_settings,
         message: "only a consume schedule has source settings: set source_settings to {}"}

      value(changeset, :mode) != :consume ->
        :ok

      is_nil(source) ->
        {:error, field: :source, message: "a consume schedule needs a source"}

      checking?(changeset, [:mode, :source, :source_settings, :timeout_ms]) ->
        source_settings(source, settings, value(changeset, :timeout_ms))

      true ->
        :ok
    end
  end

  defp source_settings(source, settings, timeout_ms) do
    case Source.check(source, settings) do
      {:ok, %{max_hold_ms: hold}} when timeout_ms + @settle_margin_ms > hold ->
        {:error,
         field: :timeout_ms,
         message:
           "the source holds a message for at most #{hold} ms; a run's #{timeout_ms} ms " <>
             "and #{@settle_margin_ms} ms to settle it do not fit"}

      {:ok, _capabilities} ->
        :ok

      {:error, messages} ->
        {:error, field: :source_settings, message: Enum.join(messages, "; ")}
    end
  end

  defp pipeline_and_inputs(changeset) do
    if checking?(changeset, [:pipeline_id, :inputs, :mode]) do
      tenant_id = value(changeset, :tenant_id)
      mode = value(changeset, :mode)
      inputs = value(changeset, :inputs) || %{}

      case read_pipeline(tenant_id, value(changeset, :pipeline_id)) do
        {:ok, pipeline} ->
          with :ok <- message_input(mode, pipeline, inputs),
               do: required_inputs(pipeline, with_message(mode, inputs))

        :not_found ->
          {:error, field: :pipeline_id, message: "no such pipeline in the tenant"}
      end
    else
      :ok
    end
  end

  # A consumer's `message` comes with each run, so it is never missing.
  defp with_message(:consume, inputs), do: Map.put(inputs, "message", %{})
  defp with_message(_mode, inputs), do: inputs

  # A consumer's run passes the message as the call input `message`
  # (`Schedules.MessageRun`), which a pipeline that declares inputs must
  # declare, as json, or every run fails binding it.
  defp message_input(:consume, pipeline, inputs) do
    message =
      pipeline.parameters
      |> Declarations.input_parameters()
      |> Enum.find(&(Declarations.names([&1]) == ["message"]))

    cond do
      Map.has_key?(inputs, "message") ->
        {:error,
         field: :inputs,
         message:
           "a consume schedule passes the message as the input message; inputs cannot set it"}

      # A pipeline that declares nothing takes any input (`Declarations.bind/3`).
      pipeline.parameters in [nil, []] ->
        :ok

      is_nil(message) ->
        {:error,
         field: :pipeline_id,
         message:
           "the pipeline declares parameters but no input message: a consume schedule " <>
             "passes each message as the json input message"}

      Declarations.type(message) != "json" ->
        {:error,
         field: :pipeline_id,
         message: "the pipeline's input message must be json: a consume schedule passes an object"}

      true ->
        :ok
    end
  end

  defp message_input(_mode, _pipeline, _inputs), do: :ok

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
