defmodule Alternera.Pipelines.Triggers.Validate do
  @moduledoc """
  Refuses a `Pipelines.Trigger` write that could not run:

  - an update that turns a schedule (cron, interval, continuous) into a
    source trigger or back: the two are different kinds of trigger, made
    apart (`Trigger.kind/1`);
  - the timing its mode needs: a cron expression that parses (five fields,
    or six with seconds first) in a time zone that exists, or an interval;
  - `spread`, which only a continuous or source trigger may use;
  - a backoff cap below its base, and a retry cap below its base;
  - for a source trigger: no `source`, a source whose settings its
    plugin refuses (`Triggers.Source.check/2`), a `batch_size` past the
    source's `max_batch`, a `poll_wait_ms` past its `max_wait_ms`, a hold (`Consumer.hold_ms/1`: `timeout_ms` for
    each wave of runs a poll's messages wait through, and the settle
    margin) longer than the source holds a message, a
    pipeline that cannot take the call input `message` (it declares
    inputs, none of them a json `message`), and `inputs` that hold a
    `message` of their own; for any other mode, a `source`, source
    settings, a `batch_size`, a `poll_wait_ms` or a `record_source_calls`
    other than off;
  - a pipeline that is not the tenant's;
  - a proxy user that is not the tenant's, active and granted to pipelines;
  - a required call input of the pipeline that `inputs` leaves out, and a
    constant input that does not convert to its parameter's type or that
    its schema refuses;
  - `environment_ids` that are not the tenant's environments, one that
    runs on another installation (`location` `remote`: its triggers run
    there), and any without the `environments` licence;
  - for an enabled trigger, a sum of `max_parallel` over the tenant's
    enabled triggers, each counted once per environment it runs in
    (`Triggers.Unit`), past the tenant's `max_trigger_runs`.

  The pipeline, proxy user and input checks run when the write changes
  them or enables the trigger, so a trigger whose proxy user lost its
  grant can still be disabled or deleted.
  """

  use Ash.Resource.Validation

  require Ash.Query
  require Logger

  alias Alternera.Accounts.ProxyUser
  alias Alternera.Licensing
  alias Alternera.Pipelines.Declarations
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.SchemaRegistry
  alias Alternera.Pipelines.Trigger
  alias Alternera.Pipelines.Triggers.Consumer
  alias Alternera.Pipelines.Triggers.Source
  alias Alternera.Pipelines.Triggers.Timing
  alias Alternera.Pipelines.Triggers.Unit
  alias Alternera.SystemActor
  alias Alternera.Testing.Environment

  @impl true
  def validate(changeset, _opts, _context) do
    with :ok <- kind(changeset),
         :ok <- timing(changeset),
         :ok <- placement(changeset),
         :ok <- backoff(changeset),
         :ok <- retry(changeset),
         :ok <- batch_size(changeset),
         :ok <- poll_wait(changeset),
         :ok <- record_source_calls(changeset),
         :ok <- source(changeset),
         :ok <- pipeline_and_inputs(changeset),
         :ok <- proxy_user(changeset),
         :ok <- environments(changeset) do
      tenant_cap(changeset)
    end
  end

  defp kind(%{action_type: :update, data: %{mode: old}} = changeset) do
    new = value(changeset, :mode)

    if Trigger.kind(new) == Trigger.kind(old),
      do: :ok,
      else:
        {:error,
         field: :mode,
         message:
           "a #{Trigger.kind(old)} trigger stays one: create a #{Trigger.kind(new)} trigger instead"}
  end

  defp kind(_changeset), do: :ok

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
          else: {:error, field: :interval_ms, message: "an interval trigger needs interval_ms"}

      mode when mode in [:continuous, :source] ->
        :ok
    end
  end

  defp placement(changeset) do
    if value(changeset, :placement) == :spread and
         value(changeset, :mode) not in [:continuous, :source] do
      {:error,
       field: :placement,
       message:
         "only a continuous or source trigger can spread; cron and interval run on one node"}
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
  # covers the run and this (`Triggers.Runner`).
  @settle_margin_ms 30_000

  @doc "The time a source trigger leaves to settle a message after its run, in ms."
  @spec settle_margin_ms() :: pos_integer()
  def settle_margin_ms, do: @settle_margin_ms

  defp source(changeset) do
    source = value(changeset, :source)
    settings = value(changeset, :source_settings) || %{}

    cond do
      value(changeset, :mode) != :source and not is_nil(source) ->
        {:error,
         field: :source, message: "only a source trigger reads a message source: clear source"}

      value(changeset, :mode) != :source and settings != %{} ->
        {:error,
         field: :source_settings,
         message: "only a source trigger has source settings: set source_settings to {}"}

      value(changeset, :mode) != :source ->
        :ok

      is_nil(source) ->
        {:error, field: :source, message: "a source trigger needs a source"}

      checking?(changeset, [
        :mode,
        :source,
        :source_settings,
        :timeout_ms,
        :batch_size,
        :poll_wait_ms,
        :max_parallel
      ]) ->
        source_settings(source, settings, changeset)

      true ->
        :ok
    end
  end

  defp batch_size(changeset) do
    if value(changeset, :mode) != :source and not is_nil(value(changeset, :batch_size)),
      do:
        {:error,
         field: :batch_size, message: "only a source trigger polls in batches: clear batch_size"},
      else: :ok
  end

  defp poll_wait(changeset) do
    if value(changeset, :mode) != :source and not is_nil(value(changeset, :poll_wait_ms)),
      do:
        {:error,
         field: :poll_wait_ms, message: "only a source trigger polls a source: clear poll_wait_ms"},
      else: :ok
  end

  defp record_source_calls(changeset) do
    if value(changeset, :mode) != :source and value(changeset, :record_source_calls) != :off,
      do:
        {:error,
         field: :record_source_calls,
         message: "only a source trigger has a source whose calls are recorded: set it to off"},
      else: :ok
  end

  defp source_settings(source, settings, changeset) do
    timeout_ms = value(changeset, :timeout_ms)
    batch = value(changeset, :batch_size)
    parallel = value(changeset, :max_parallel)
    wait = value(changeset, :poll_wait_ms)

    case Source.check(source, settings) do
      {:ok, %{max_batch: max_batch}} when is_integer(batch) and batch > max_batch ->
        {:error,
         field: :batch_size,
         message: "the source receives at most #{max_batch} messages a poll; #{batch} do not fit"}

      {:ok, %{max_wait_ms: max_wait}} when is_integer(wait) and wait > max_wait ->
        {:error,
         field: :poll_wait_ms,
         message:
           "the source waits at most #{max_wait} ms for a first message; #{wait} ms is longer"}

      {:ok, %{max_hold_ms: hold}} ->
        if Consumer.hold_ms(timeout_ms, batch, parallel) > hold,
          do: hold_error(hold, timeout_ms, batch, parallel),
          else: :ok

      {:error, messages} ->
        {:error, field: :source_settings, message: Enum.join(messages, "; ")}
    end
  end

  defp hold_error(hold, timeout_ms, nil, _parallel) do
    {:error,
     field: :timeout_ms,
     message:
       "the source holds a message for at most #{hold} ms; a run's #{timeout_ms} ms " <>
         "and #{@settle_margin_ms} ms to settle it do not fit"}
  end

  defp hold_error(hold, timeout_ms, batch, parallel) do
    waves = Consumer.waves(batch, parallel)
    held = Consumer.hold_ms(timeout_ms, batch, parallel)

    {:error,
     field: :batch_size,
     message:
       "the source holds a message for at most #{hold} ms; #{batch} messages per poll at " <>
         "#{parallel} at once wait through #{waves} runs of #{timeout_ms} ms, and with " <>
         "#{@settle_margin_ms} ms to settle that is a hold of #{held} ms"}
  end

  defp pipeline_and_inputs(changeset) do
    if checking?(changeset, [:pipeline_id, :inputs, :mode]) do
      tenant_id = value(changeset, :tenant_id)
      mode = value(changeset, :mode)
      given = value(changeset, :inputs) || %{}
      # By name trimmed, as a run's Call step reads them
      # (`Plugin.Provisional.Inputs`).
      inputs = Map.new(given, fn {name, v} -> {trim(name), v} end)

      case read_pipeline(tenant_id, value(changeset, :pipeline_id)) do
        {:ok, pipeline} ->
          with :ok <- distinct_names(given, inputs),
               :ok <- message_input(mode, pipeline, inputs),
               :ok <- required_inputs(pipeline, with_message(mode, inputs)),
               do: input_values(tenant_id, pipeline, inputs)

        :not_found ->
          {:error, field: :pipeline_id, message: "no such pipeline in the tenant"}
      end
    else
      :ok
    end
  end

  # A consumer's `message` comes with each run, so it is never missing.
  defp with_message(:source, inputs), do: Map.put(inputs, "message", %{})
  defp with_message(_mode, inputs), do: inputs

  # A consumer's run passes the message as the call input `message`
  # (`Triggers.MessageRun`), which a pipeline that declares inputs must
  # declare, as json, or every run fails binding it.
  defp message_input(:source, pipeline, inputs) do
    message = Declarations.input_parameter(pipeline.parameters, "message")

    cond do
      Map.has_key?(inputs, "message") ->
        {:error,
         field: :inputs,
         message: "a source trigger passes the message as the input message; inputs cannot set it"}

      # A pipeline that declares nothing takes any input (`Declarations.bind/3`).
      pipeline.parameters in [nil, []] ->
        :ok

      is_nil(message) ->
        {:error,
         field: :pipeline_id,
         message:
           "the pipeline declares parameters but no input message: a source trigger " <>
             "passes each message as the json input message"}

      Declarations.type(message) != "json" ->
        {:error,
         field: :pipeline_id,
         message: "the pipeline's input message must be json: a source trigger passes an object"}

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

  # Each constant input (any value but a text holding a template) is held
  # as a run holds it (`Declarations.constant_check/3`): stored as text,
  # converted to the type of the parameter it fills and checked against
  # that parameter's schema; a template is only known when it is rendered.
  # The values are never named: an input may be a secret.
  defp input_values(tenant_id, pipeline, inputs) do
    lookup = SchemaRegistry.lookup(tenant_id, :newest)

    pipeline.parameters
    |> Declarations.input_parameters()
    |> Enum.find_value(:ok, fn parameter ->
      [name] = Declarations.names([parameter])

      with {:ok, value} <- Map.fetch(inputs, name),
           {:error, why} <- Declarations.constant_check(parameter, value, lookup) do
        {:error, field: :inputs, message: "the input #{name} #{why}"}
      else
        _fits -> nil
      end
    end)
  end

  # Two names that are one once trimmed would both fill one parameter.
  defp distinct_names(given, inputs) when map_size(given) == map_size(inputs), do: :ok

  defp distinct_names(given, _inputs) do
    [name | _rest] =
      given
      |> Map.keys()
      |> Enum.frequencies_by(&trim/1)
      |> Enum.filter(fn {_name, count} -> count > 1 end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()

    {:error, field: :inputs, message: "two inputs are both named #{name} once trimmed"}
  end

  defp trim(name) when is_binary(name), do: String.trim(name)
  defp trim(name), do: name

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
          "[Triggers.Validate] Could not read pipeline #{pipeline_id}: #{inspect(error)}"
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

  # Only an enabled trigger counts, and only a write that enables it or
  # raises its parallelism can take the sum past the cap.
  defp tenant_cap(changeset) do
    if value(changeset, :enabled) == true and
         checking?(changeset, [:max_parallel, :runs_in_live, :environment_ids]) do
      tenant_id = value(changeset, :tenant_id)
      own = value(changeset, :max_parallel) * places(changeset.data, changeset)

      with {:ok, cap} <- max_trigger_runs(tenant_id),
           {:ok, others} <- others_parallel(tenant_id, changeset.data.id) do
        if others + own > cap do
          {:error,
           field: :max_parallel,
           message:
             "the tenant's enabled triggers would run #{others + own} at once; " <>
               "max_trigger_runs is #{cap}"}
        else
          :ok
        end
      else
        # Refused rather than let an unread sum pass the cap (logged by the read).
        :error ->
          {:error, field: :max_parallel, message: "could not check the tenant's trigger cap"}
      end
    else
      :ok
    end
  end

  # How many environments the trigger as written runs in.
  defp places(data, changeset) do
    trigger = %{
      data
      | runs_in_live: value(changeset, :runs_in_live),
        environment_ids: value(changeset, :environment_ids)
    }

    trigger |> Unit.environments() |> length()
  end

  defp environments(changeset) do
    ids = value(changeset, :environment_ids) || []

    cond do
      ids == [] or not checking?(changeset, [:environment_ids]) ->
        :ok

      not Licensing.feature_enabled?(:environments) ->
        {:error,
         field: :environment_ids,
         message: "running a trigger in a named environment needs the environments licence"}

      true ->
        tenant_environments(value(changeset, :tenant_id), ids)
    end
  end

  defp tenant_environments(tenant_id, ids) do
    wanted = Enum.map(ids, &to_string/1)

    Environment
    |> Ash.Query.filter(id in ^wanted)
    |> Ash.Query.select([:id, :name, :location])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, found} ->
        remote = for environment <- found, environment.location == :remote, do: environment.name

        case {Enum.uniq(wanted) -- Enum.map(found, &to_string(&1.id)), remote} do
          {[], []} ->
            :ok

          {[], remote} ->
            {:error,
             field: :environment_ids,
             message:
               "#{Enum.join(remote, ", ")} runs on another installation: " <>
                 "its triggers run there, not here"}

          {missing, _remote} ->
            {:error,
             field: :environment_ids,
             message: "not an environment of the tenant: #{Enum.join(missing, ", ")}"}
        end

      {:error, error} ->
        Logger.error(
          "[Triggers.Validate] Could not read tenant #{tenant_id}'s environments: " <>
            inspect(error)
        )

        {:error, field: :environment_ids, message: "could not check the environments"}
    end
  end

  defp others_parallel(tenant_id, own_id) do
    Trigger
    |> Ash.Query.filter(tenant_id == ^tenant_id and enabled == true)
    |> Ash.Query.select([:id, :max_parallel, :runs_in_live, :environment_ids])
    |> Ash.read(actor: SystemActor.new(), authorize?: false)
    |> case do
      {:ok, triggers} ->
        {:ok,
         triggers
         |> Enum.reject(&(&1.id == own_id))
         |> Enum.map(&(&1.max_parallel * length(Unit.environments(&1))))
         |> Enum.sum()}

      {:error, error} ->
        Logger.error(
          "[Triggers.Validate] Could not read tenant #{tenant_id}'s triggers: #{inspect(error)}"
        )

        :error
    end
  end

  defp max_trigger_runs(tenant_id) do
    case Alternera.Accounts.Tenant
         |> Ash.Query.filter(id == ^tenant_id)
         |> Ash.Query.select([:id, :max_trigger_runs])
         |> Ash.read_one(actor: SystemActor.new(), authorize?: false) do
      {:ok, %{max_trigger_runs: cap}} when is_integer(cap) ->
        {:ok, cap}

      other ->
        Logger.error(
          "[Triggers.Validate] Could not read tenant #{tenant_id}'s max_trigger_runs: " <>
            inspect(other)
        )

        :error
    end
  end

  # The write changes one of `fields`, or enables the trigger, or creates it.
  defp checking?(changeset, fields) do
    changeset.action_type == :create or
      Enum.any?(fields, &Ash.Changeset.changing_attribute?(changeset, &1)) or
      (Ash.Changeset.changing_attribute?(changeset, :enabled) and
         Ash.Changeset.get_attribute(changeset, :enabled) == true)
  end

  defp value(changeset, field), do: Ash.Changeset.get_attribute(changeset, field)
end
