defmodule Alternera.Pipelines.Triggers.Source do
  @moduledoc """
  The proxy's side of a plugin's message source
  (`Alternera.Plugin.Provisional.Source`), for a trigger that
  consumes a queue: it finds the source by its plugin's id, checks its
  settings for a save, and opens, receives from, settles on, extends holds
  on and closes it.

  A source runs outside any exchange. What it would otherwise get from one
  comes from here:

    * its settings with every tenant variable reference (`{{NAME}}`)
      resolved in the scope of the environment the trigger runs in
      (`Triggers.Unit`, `WireSecrets.scope/1`) when it is opened, so each
      environment can name its own queue, except in its `reveal: true` fields, whose one
      `{{secret.NAME}}` the source reveals itself
      (`Plugin.Secret.reveal/3`, which reads the context's tenant). A
      variable changed later reaches the source when it is opened again;
    * the context its calls are made with: the tenant, the proxy user the
      trigger runs as (the source passes it to `Outbound.call/3`), the
      keys it may reveal, and what of its calls is recorded
      (`record_exchange/2`, from the trigger's `record_source_calls`). A
      call has no parent exchange. A recorded one is in the trigger's own
      trace (`trace_id/1`, the trigger's id), where the Triggers tab
      links to it; no `traceparent` is sent to the broker for it.

  Every function answers a tagged result and logs what failed: a source
  that raises or answers wrongly is caught by `Provisional.Source`, and
  its failure is the consumer's, never the caller's crash.
  """

  require Logger

  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.TenantVars
  alias Alternera.Pipelines.Trigger
  alias Alternera.Pipelines.Triggers.Unit
  alias Alternera.Pipelines.WireSecrets
  alias Alternera.Plugin.Provisional.Source, as: Contract

  @typedoc "A source opened by `open/1`."
  @type opened :: %{
          plugin: module(),
          module: module(),
          session: term(),
          capabilities: Contract.capabilities(),
          label: String.t()
        }

  @typedoc "What `open/1` needs of a trigger."
  @type spec :: %{
          required(:tenant_id) => String.t(),
          required(:proxy_user_id) => String.t(),
          required(:source) => String.t() | nil,
          required(:source_settings) => map() | nil,
          optional(:id) => String.t(),
          optional(:record_source_calls) => :off | :messages | :all,
          optional(atom()) => term()
        }

  @doc """
  The installed plugin with id `plugin_id` and its source module, or
  `{:error, message}` when no plugin has that id or it offers no source.
  """
  @spec fetch(term()) :: {:ok, module(), module()} | {:error, String.t()}
  def fetch(plugin_id) when is_binary(plugin_id) do
    with {:ok, plugin} <- plugin(plugin_id) do
      case Contract.of(plugin) do
        {:ok, module} -> {:ok, plugin, module}
        :none -> {:error, "#{plugin.__plugin__().name} cannot be a trigger's source"}
      end
    end
  end

  def fetch(_plugin_id), do: {:error, "a source is a plugin's id"}

  @doc """
  The name a source is shown under: its plugin's, else that of any
  installed plugin with the id (one that no longer offers a source), else
  the id itself.
  """
  @spec name(String.t() | nil) :: String.t()
  def name(plugin_id) do
    case fetch(plugin_id) do
      {:ok, plugin, _module} ->
        plugin.__plugin__().name

      {:error, _message} ->
        case PluginRegistry.fetch(plugin_id) do
          {:ok, plugin} -> plugin.__plugin__().name
          :error -> plugin_id || "an unknown source"
        end
    end
  end

  @doc """
  The sources a trigger may pick, as `{plugin id, name}` sorted by name:
  every installed plugin that offers one (`Contract.of/1`).
  """
  @spec available() :: [{String.t(), String.t()}]
  def available do
    test_sources = Map.values(Application.get_env(:alternera, :trigger_test_sources, %{}))

    for plugin <- Enum.uniq(test_sources ++ PluginRegistry.all()),
        match?({:ok, _module}, Contract.of(plugin)),
        meta = plugin.__plugin__() do
      {meta.id, meta.name}
    end
    |> Enum.sort_by(fn {_id, name} -> String.downcase(name) end)
  end

  @doc """
  The settings `plugin_id`'s source takes, as its `source_schema/0` describes
  them, or `{:error, message}`, logged when the source raises, when no
  installed plugin offers that source.
  """
  @spec schema(term()) :: {:ok, [map()]} | {:error, String.t()}
  def schema(plugin_id) do
    with {:ok, _plugin, module} <- fetch(plugin_id) do
      case module.source_schema() do
        fields when is_list(fields) ->
          {:ok, fields}

        other ->
          Logger.error(
            "[Triggers.Source] #{inspect(module)}.source_schema/0 answered #{inspect(other)}"
          )

          {:error, "the source describes no settings"}
      end
    end
  rescue
    error ->
      Logger.error(
        "[Triggers.Source] The settings of source #{inspect(plugin_id)} could not be read: " <>
          Exception.message(error)
      )

      {:error, "the source describes no settings"}
  end

  # A test names source plugins that are not installed under
  # `:trigger_test_sources` (`config/test.exs`); nothing else sets it.
  defp plugin(plugin_id) do
    case Map.fetch(Application.get_env(:alternera, :trigger_test_sources, %{}), plugin_id) do
      {:ok, plugin} -> {:ok, plugin}
      :error -> installed(plugin_id)
    end
  end

  defp installed(plugin_id) do
    case PluginRegistry.fetch(plugin_id) do
      {:ok, plugin} -> {:ok, plugin}
      :error -> {:error, "no plugin #{inspect(plugin_id)} is installed"}
    end
  end

  @doc """
  Whether `settings` are settings of `plugin_id`'s source, as stored (their
  tenant variable references unresolved): the source's capabilities with
  them, or messages, each prefixed with the plugin's name. For the save
  check of a trigger.
  """
  @spec check(term(), term()) :: {:ok, Contract.capabilities()} | {:error, [String.t()]}
  def check(plugin_id, settings) do
    case fetch(plugin_id) do
      {:ok, plugin, module} ->
        name = plugin.__plugin__().name

        with {:ok, opts} <- Contract.init(module, settings || %{}),
             {:ok, capabilities} <- capabilities_of(module, opts) do
          {:ok, capabilities}
        else
          {:error, messages} -> {:error, Enum.map(messages, &"#{name}: #{&1}")}
        end

      {:error, message} ->
        {:error, [message]}
    end
  end

  defp capabilities_of(module, opts) do
    case Contract.capabilities(module, opts) do
      {:ok, capabilities} -> {:ok, capabilities}
      {:error, message} -> {:error, [message]}
    end
  end

  @doc """
  Opens the source `spec` (a trigger) names: its settings resolved and
  checked, its capabilities read, its `open/2` called with the context the
  moduledoc describes. `{:error, type, message}`, logged, when any of it
  fails.
  """
  @spec open(spec()) :: {:ok, opened()} | Contract.failure()
  def open(%{source: plugin_id} = spec) do
    case fetch_failure(plugin_id) do
      {:ok, plugin, module} -> open(plugin, module, spec)
      error -> logged(error, "open", spec)
    end
  end

  @doc """
  `open/1` with the plugin and its source module already found
  (`fetch/1`).
  """
  @spec open(module(), module(), spec()) :: {:ok, opened()} | Contract.failure()
  def open(plugin, module, spec) do
    label = plugin.__plugin__().name
    reveal = Contract.reveal_keys(module)

    result =
      with {:ok, settings} <-
             resolve(spec.source_settings || %{}, reveal, {spec.tenant_id, environment(spec)}),
           {:ok, opts} <- init_failure(module, settings, label),
           {:ok, capabilities} <- capabilities_failure(module, opts, label),
           {:ok, session} <-
             Contract.open(module, opts, context(spec, plugin, reveal, capabilities)) do
        {:ok,
         %{
           plugin: plugin,
           module: module,
           session: session,
           capabilities: capabilities,
           label: label
         }}
      end

    logged(result, "open", %{label: label})
  end

  defp fetch_failure(plugin_id) do
    case fetch(plugin_id) do
      {:ok, plugin, module} -> {:ok, plugin, module}
      {:error, message} -> {:error, "invalid_config", message}
    end
  end

  defp init_failure(module, settings, label) do
    case Contract.init(module, settings) do
      {:ok, opts} -> {:ok, opts}
      {:error, messages} -> {:error, "invalid_config", "#{label}: #{Enum.join(messages, "; ")}"}
    end
  end

  # `Provisional.Source` logged the failure.
  defp capabilities_failure(module, opts, label) do
    case Contract.capabilities(module, opts) do
      {:ok, capabilities} -> {:ok, capabilities}
      {:error, message} -> {:error, "source_failed", "#{label}: #{message}"}
    end
  end

  # What a call may take beyond the source's longest wait: a long poll
  # answers only after `max_wait_ms`, so its call must outlast that.
  @call_margin_ms 10_000

  @doc """
  The context a source opened for `spec` makes its calls with, for the
  `plugin` whose source it is. Its `time_left_ms`, the time a call takes
  when it names none, covers the source's longest wait (`max_wait_ms`)
  with #{@call_margin_ms} ms to spare.
  """
  @spec context(spec(), module(), [String.t()], Contract.capabilities()) :: Contract.context()
  def context(spec, plugin, reveal_keys, capabilities) do
    %{
      tenant_id: spec.tenant_id,
      # The environment the trigger runs in (`Triggers.Unit`): a revealed
      # secret and the source's calls are its.
      environment_id: environment(spec),
      proxy_user_id: spec.proxy_user_id,
      reveal_keys: reveal_keys,
      plugin: plugin,
      record_exchange: record_exchange(spec, plugin),
      time_left_ms: capabilities.max_wait_ms + @call_margin_ms
    }
    |> with_max_messages(spec)
    |> with_trigger_id(spec)
    |> with_trace(spec)
  end

  # The most messages the runner holds at once: its runs in flight and one
  # poll's worth waiting (`Consumer.poll_size/2`).
  defp with_max_messages(context, %{max_parallel: parallel} = spec)
       when is_integer(parallel) and parallel > 0 do
    batch = Map.get(spec, :batch_size)

    Map.put(
      context,
      :max_messages,
      parallel + if(is_integer(batch) and batch > 0, do: batch, else: parallel)
    )
  end

  defp with_max_messages(context, _spec), do: context

  # Which trigger opens the source: a source a broker gives to one
  # consumer at a time can refuse another trigger's open.
  defp with_trigger_id(context, %{id: id}) when is_binary(id),
    do: Map.put(context, :trigger_id, id)

  defp with_trigger_id(context, _spec), do: context

  @doc """
  What of a source's calls the forward side records, for `spec`'s
  `record_source_calls`: `false` for `:off` (and a spec without it),
  `true` for `:all`, and for `:messages` `{:unless_empty_receive, module}`,
  which records every call but a receive the source module
  (`Provisional.Source.empty_receive?/3`) says brought nothing
  (`Proxy.Streaming.Recording`).
  """
  @spec record_exchange(spec(), module()) :: boolean() | {:unless_empty_receive, module()}
  def record_exchange(%{record_source_calls: :all}, _plugin), do: true

  def record_exchange(%{record_source_calls: :messages}, plugin) do
    case Contract.of(plugin) do
      {:ok, module} -> {:unless_empty_receive, module}
      :none -> true
    end
  end

  def record_exchange(_spec, _plugin), do: false

  @doc """
  The trace a trigger's recorded source calls are in: the trigger's id,
  a UUID as every trace id the proxy keeps (on the wire it would be its 32
  hex digits, `TraceContext.to_hex/1`). The same for every call of the
  trigger, so one Monitor filter finds them all.
  """
  @spec trace_id(String.t()) :: String.t()
  def trace_id(trigger_id) when is_binary(trigger_id), do: String.downcase(trigger_id)

  # Recorded calls carry the trigger's trace, and a Configuration
  # directive that keeps it off the wire: the broker gains nothing from it.
  defp with_trace(%{record_exchange: false} = context, _spec), do: context

  defp with_trace(context, %{id: id}) when is_binary(id) do
    Map.merge(context, %{
      trace_id: trace_id(id),
      directives: %{pipeline_calls_send_traceparent: false}
    })
  end

  defp with_trace(context, _spec), do: context

  # A trigger carries its environment in its metadata (`Triggers.Unit`); a
  # spec that is a plain map may name one.
  defp environment(%Trigger{} = trigger), do: Unit.environment(trigger)
  defp environment(spec), do: Map.get(spec, :environment_id)

  # Every text in the settings with its tenant variables resolved, the
  # `reveal` fields left as written.
  defp resolve(settings, reveal, tenant_and_environment) when is_map(settings) do
    scope = WireSecrets.scope(tenant_and_environment)

    Enum.reduce_while(settings, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      if key in reveal do
        {:cont, {:ok, Map.put(acc, key, value)}}
      else
        case resolve_value(value, scope) do
          {:ok, resolved} ->
            {:cont, {:ok, Map.put(acc, key, resolved)}}

          {:error, message} ->
            {:halt, {:error, "invalid_config", "the source's #{key}: #{message}"}}
        end
      end
    end)
  end

  defp resolve(_settings, _reveal, _tenant_id),
    do: {:error, "invalid_config", "a source's settings are an object"}

  defp resolve_value(text, scope) when is_binary(text),
    do: TenantVars.resolve(text, scope, allow_secret?: false)

  defp resolve_value(list, scope) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case resolve_value(item, scope) do
        {:ok, resolved} -> {:cont, {:ok, [resolved | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      error -> error
    end
  end

  defp resolve_value(%{} = map, scope) do
    Enum.reduce_while(map, {:ok, %{}}, fn {key, item}, {:ok, acc} ->
      case resolve_value(item, scope) do
        {:ok, resolved} -> {:cont, {:ok, Map.put(acc, key, resolved)}}
        error -> {:halt, error}
      end
    end)
  end

  defp resolve_value(other, _scope), do: {:ok, other}

  @doc """
  Up to `max` messages (at most the source's `max_batch`), waiting up to
  `wait_ms` for the first (at most the source's `max_wait_ms`, which a nil
  `wait_ms` takes), each held `hold_ms` (at most its `max_hold_ms`). A
  failure is logged.
  """
  @spec receive(opened(), pos_integer(), pos_integer(), pos_integer() | nil) ::
          {:ok, [Contract.message()]} | Contract.failure()
  def receive(
        %{module: module, session: session, capabilities: caps} = opened,
        max,
        hold_ms,
        wait_ms \\ nil
      )
      when is_integer(max) and max > 0 and is_integer(hold_ms) and hold_ms > 0 do
    module
    |> Contract.receive(
      session,
      min(max, caps.max_batch),
      min(wait_ms || caps.max_wait_ms, caps.max_wait_ms),
      min(hold_ms, caps.max_hold_ms)
    )
    |> logged("receive", opened)
  end

  @doc """
  Settles each `{handle, verdict}`: one answer per handle, in order. What
  failed is logged once per distinct failure, with how many messages it
  failed; a source's broken answer (`source_failed`) `Provisional.Source`
  has logged already.
  """
  @spec settle(opened(), [{term(), Contract.verdict()}]) :: [{term(), Contract.settle_result()}]
  def settle(%{module: module, session: session, label: label}, verdicts) do
    answers = Contract.settle(module, session, verdicts)
    log_failures(answers, label, "settle")
    answers
  end

  defp log_failures(answers, label, what) do
    answers
    |> Enum.flat_map(fn
      {_handle, {:error, type, message}} when type != "source_failed" -> [{type, message}]
      _settled_or_logged -> []
    end)
    |> Enum.frequencies()
    |> Enum.each(fn {{type, message}, count} ->
      Logger.warning(
        "[Triggers.Source] #{label} could not #{what} #{count} " <>
          "#{if count == 1, do: "message", else: "messages"}: #{type}: #{message}"
      )
    end)
  end

  @doc """
  Hides each `{handle, hold_ms}` for its `hold_ms` more, counted from now
  (`Provisional.Source.extend/3`): one answer per handle, in order. Only for
  a source whose capabilities say `extend_hold`. What failed is logged as
  `settle/2` logs it.
  """
  @spec extend(opened(), [{term(), pos_integer()}]) :: [{term(), Contract.settle_result()}]
  def extend(%{module: module, session: session, label: label}, holds) do
    answers = Contract.extend(module, session, holds)
    log_failures(answers, label, "extend the hold of")
    answers
  end

  @doc "Closes the source; always `:ok`."
  @spec close(opened(), term()) :: :ok
  def close(%{module: module, session: session}, reason),
    do: Contract.close(module, session, reason)

  # `Provisional.Source` logged a source's broken answer already.
  defp logged({:error, "source_failed", _message} = error, _what, _about), do: error

  defp logged({:error, type, message} = error, what, about) do
    Logger.warning(
      "[Triggers.Source] could not #{what} the source #{describe(about)}: #{type}: #{message}"
    )

    error
  end

  defp logged(result, _what, _about), do: result

  defp describe(%{label: label}), do: label

  defp describe(%{source: source} = spec),
    do: "#{inspect(source)} of tenant #{inspect(Map.get(spec, :tenant_id))}"
end
