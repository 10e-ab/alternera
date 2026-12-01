defmodule AlterneraProxy.Plugin.Provisional.Source do
  @moduledoc """
  Provisional: added for consuming queues from a pipeline trigger, and a
  change to it needs a changelog line but no new major
  (`docs/USER_PLUGINS_DESIGN.md`).

  A message source: a queue a plugin can read messages from and settle
  them on, for a runner the proxy owns. The proxy opens the source, asks it
  for messages when it has room for them, runs a pipeline once per message
  and settles each message by how its run ended. The loop, the
  concurrency, the backoff and the recording are the proxy's; the broker's
  verbs are the plugin's.

  A plugin offers one by exporting `source/0`, answering the module that
  implements this behaviour (`of/1` finds it). The plugin's step and its
  source are separate: a source stands in no pipeline and runs outside any
  exchange.

  ## Settings

  A source has settings of its own, described by `source_schema/0` as a
  step's are by `settings_schema/0`. `init/2` checks them before the
  plugin's `source_init/1` sees them:

    * every key is one the schema names;
    * no text holds a `${…}` reference: there is no exchange to read;
    * a `{{secret.NAME}}` reference stands only in a field declared
      `reveal: true`, as exactly the field's value, for the source to reveal
      with `AlterneraProxy.Plugin.Secret.reveal/3`; nothing resolves one
      anywhere else outside an exchange.

  `source_init/1` sees the settings twice: as stored, when the proxy checks
  a save (tenant variable references `{{NAME}}` still in them, so a check
  that needs the value must let a reference through), and with every
  `{{NAME}}` outside the `reveal: true` fields replaced, when the proxy
  opens the source. It answers the source's opts, plain data.

  ## The session

  `open/2` answers a session, a handle the proxy passes to every later
  call. The proxy may receive and settle at the same time from different
  processes, so the calls do not hand a new session back: a source whose
  state changes as it runs (a broker connection) keeps it in a process of
  its own and puts the pid in the session.

  ## The context

  `open/2` gets the context the source makes its calls with: the tenant,
  the proxy user the trigger runs as, the keys it may reveal. A source
  makes each HTTP call through `AlterneraProxy.Plugin.Provisional.Outbound.call/3`
  with `call_context/2` of that context and the call's time, as the proxy
  user (`as: {:proxy_user, context.proxy_user_id}`), so the forward side's
  pipelines, the SSRF guard and the tenant's outbound settings apply to it.

  ## Recording a source's calls

  Whether the proxy records a source's calls is the trigger's
  `record_source_calls`, which the context carries; a source passes the
  context through and does nothing about it. For the `messages` level the
  proxy records a receive only when it brought messages, and only the
  source can tell an empty receive from its call: the optional
  `empty_receive?/2` does, from the call's request (method, url, headers)
  and its answer (status, headers, body). The forward side asks it once
  the answer is in, before the call's exchange is written, so it must be
  quick and must not call out. A source without it has every receive
  recorded at that level.

  ## Messages and verdicts

  A message is `t:message/0`: `handle` is the source's own, opaque to the
  proxy but plain data, since it is kept in the runner's state and crosses
  processes. A verdict is `:ack` (done with it), `{:retry, delay_ms}`
  (deliver it again, not before the delay) or `:reject` (it cannot be
  processed). A source whose capabilities say `settles_reject` is asked
  `{:reject, delay_ms}` instead: a reject, which waits the delay first
  only where the broker would deliver a rejected message again.

  ## Keeping a hold alive

  A source whose broker can lengthen a message's hold after the receive
  says so with `extend_hold: true` in its capabilities and implements the
  optional `extend/2`, which hides each handle for `hold_ms` more, counted
  from the call. The proxy then receives with a short hold and extends it
  while the message waits for its run and while the run lasts, so a message
  whose consumer died comes back after that short hold, not after the
  longest a run may take. A source without it is held, from the receive,
  for as long as its run may take.

  ## Calling a source

  The proxy and the test kit call a source through `open/3`, `receive/5`,
  `settle/3`, `extend/3`, `close/3`, `capabilities/2` and `init/2` here, never directly:
  they rescue a source that raises, check the shape of what it answers and
  log what is wrong, so a broken source is a consumer failure and never the
  runner's crash.
  """

  require Logger

  alias AlterneraProxy.Plugin.Secret

  @typedoc "A message a source delivered."
  @type message :: %{
          required(:id) => String.t(),
          required(:handle) => term(),
          required(:body) => binary(),
          required(:attributes) => %{String.t() => String.t()},
          required(:receive_count) => pos_integer() | nil,
          required(:sent_at) => DateTime.t() | nil
        }

  @type verdict :: :ack | {:retry, non_neg_integer()} | :reject | {:reject, non_neg_integer()}

  @typedoc """
  What a source can do: the most messages one `receive/4` brings
  (`max_batch`), the longest it blocks waiting for the first
  (`max_wait_ms`) and the longest it can keep a message from other
  consumers (`max_hold_ms`). A source must honour `{:retry, delay}`'s delay
  at the broker: the proxy's backoff and its floor on a reject rely on it,
  and a broker that can only redeliver at once cannot be a source.

  `extend_hold` is optional, `false` when absent: `true` says `extend/2`
  can lengthen a hold (see "Keeping a hold alive"). `capabilities/2` keeps
  it `true` only when the source exports `extend/2`.

  `settles_reject` is optional, `false` when absent: `true` says the source
  settles a `:reject` at its broker (a RabbitMQ reject to the queue's
  dead-letter exchange, a Camel consumer's failed exchange), so the
  proxy hands it the reject as `{:reject, delay_ms}`: where a rejected
  message would come back (a Camel file consumer reads a failed exchange
  again), the source waits the delay before it settles. Without it a
  reject is settled as a retry and the queue's own redrive policy moves a
  message that keeps coming back.
  """
  @type capabilities :: %{
          required(:max_batch) => pos_integer(),
          required(:max_wait_ms) => pos_integer(),
          required(:max_hold_ms) => pos_integer(),
          optional(:extend_hold) => boolean(),
          optional(:settles_reject) => boolean()
        }

  @typedoc """
  What a source makes its calls with: `tenant_id`, `proxy_user_id` (whom
  its calls are made as), `reveal_keys` (the `reveal: true` fields of
  `source_schema/0`) and, from the host, whatever it needs to make them,
  among it `max_messages`, the most messages the trigger's runner holds at
  once (its runs in flight and one poll waiting), for a source whose broker
  takes a prefetch, and `trigger_id`, the trigger that opens it, for a
  source that is one trigger's at a time.
  """
  @type context :: %{
          required(:tenant_id) => String.t() | nil,
          required(:proxy_user_id) => String.t() | nil,
          required(:reveal_keys) => [String.t()],
          optional(atom()) => term()
        }

  @typedoc "Why a call failed: an error type (`connection`, `timeout`, `http_status`…) and a message."
  @type failure :: {:error, String.t(), String.t()}

  @type settle_result :: :ok | failure()

  @doc "The source's settings, as `settings_schema/0` describes a step's."
  @callback source_schema() :: [AlterneraProxy.Plugin.schema_field()]

  @doc "The settings checked into the source's opts (see the moduledoc), or messages."
  @callback source_init(settings :: map()) :: {:ok, opts :: term()} | {:error, [String.t()]}

  @doc "What the source opened with `opts` can do."
  @callback capabilities(opts :: term()) :: capabilities()

  @doc "Opens the source: anything it must do before the first receive. Answers the session."
  @callback open(opts :: term(), context()) :: {:ok, session :: term()} | failure()

  @doc """
  Up to `max` messages, waiting up to `wait_ms` for the first, each kept
  from other consumers for `hold_ms`. `{:ok, []}` when none came.
  """
  @callback receive(
              session :: term(),
              max :: pos_integer(),
              wait_ms :: non_neg_integer(),
              hold_ms :: pos_integer()
            ) :: {:ok, [message()]} | failure()

  @doc """
  Settles each handle with its verdict. Answers each handle with `:ok` or
  why it failed, or one failure for all of them.
  """
  @callback settle(session :: term(), [{handle :: term(), verdict()}]) ::
              {:ok, [{handle :: term(), settle_result()}]} | failure()

  @doc """
  Hides each handle from other consumers for its `hold_ms` more, counted
  from the call (see "Keeping a hold alive"). Answers each handle with
  `:ok` or why it failed, or one failure for all of them. Optional; called
  only when the capabilities say `extend_hold: true`.
  """
  @callback extend(session :: term(), [{handle :: term(), hold_ms :: pos_integer()}]) ::
              {:ok, [{handle :: term(), settle_result()}]} | failure()

  @doc "Closes the source; `reason` is why. Always answers `:ok`."
  @callback close(session :: term(), reason :: term()) :: :ok

  @typedoc "A call as `empty_receive?/2` sees it."
  @type call_request :: %{
          required(:method) => String.t(),
          required(:url) => String.t(),
          required(:headers) => [{String.t(), String.t()}]
        }

  @typedoc """
  An answer as `empty_receive?/2` sees it: `body` is nil when the answer was
  larger than the forward side keeps for the check (it then holds messages).
  """
  @type call_response :: %{
          required(:status) => 100..599 | nil,
          required(:headers) => [{String.t(), String.t()}],
          required(:body) => binary() | nil
        }

  @doc """
  Whether one of the source's calls was a receive that brought no message
  (see "Recording a source's calls"). Optional: without it every receive
  counts as one that brought messages.
  """
  @callback empty_receive?(call_request(), call_response()) :: boolean()

  @optional_callbacks empty_receive?: 2, extend: 2

  # What each part of a delivered message must be, and what is wrong when it is not.
  @message_checks [
    {:handle, &__MODULE__.plain_data?/1, "its handle is not plain data"},
    {:attributes, &__MODULE__.text_by_text?/1, "its attributes are not text by text"},
    {:receive_count, &__MODULE__.count?/1, "its receive_count is not a positive integer"},
    {:sent_at, &__MODULE__.time?/1, "its sent_at is not a DateTime"}
  ]

  # A reference into an exchange, which a source has none of.
  @exchange_reference "${"
  @secret_reference "{{secret."
  # What a source released at once because it delivered more than it was asked.
  @release_now {:retry, 0}

  @doc """
  The module that implements `plugin`'s source (its `source/0`), or `:none`
  when the plugin offers none.
  """
  @spec of(module()) :: {:ok, module()} | :none
  def of(plugin) when is_atom(plugin) do
    with true <- Code.ensure_loaded?(plugin),
         true <- function_exported?(plugin, :source, 0),
         source when is_atom(source) <- plugin.source(),
         true <- source?(source) do
      {:ok, source}
    else
      _none -> :none
    end
  rescue
    error ->
      failed_raise(plugin, :source, error)
      :none
  catch
    kind, reason ->
      failed_raise(plugin, :source, {kind, reason})
      :none
  end

  @doc "Whether `module` implements every required callback of a source."
  @spec source?(module()) :: boolean()
  def source?(module) when is_atom(module) do
    optional = __MODULE__.behaviour_info(:optional_callbacks)

    Code.ensure_loaded?(module) and
      Enum.all?(__MODULE__.behaviour_info(:callbacks) -- optional, fn {name, arity} ->
        function_exported?(module, name, arity)
      end)
  end

  def source?(_other), do: false

  @doc """
  The `reveal: true` keys of `module`'s `source_schema/0`; none, logged,
  when the schema cannot be read (`init/2` then refuses the settings).
  """
  @spec reveal_keys(module()) :: [String.t()]
  def reveal_keys(module) do
    for %{key: key} = field <- module.source_schema(), Map.get(field, :reveal) == true, do: key
  rescue
    error ->
      failed_raise(module, :source_schema, error)
      []
  catch
    kind, reason ->
      failed_raise(module, :source_schema, {kind, reason})
      []
  end

  @doc """
  `settings` checked as the moduledoc says, then by `module.source_init/1`:
  `{:ok, opts}` or `{:error, messages}`, never a raise.
  """
  @spec init(module(), term()) :: {:ok, term()} | {:error, [String.t()]}
  def init(module, settings) when is_map(settings) do
    schema = module.source_schema()
    known = Enum.map(schema, & &1.key)
    reveal = for %{key: key} = field <- schema, Map.get(field, :reveal) == true, do: key

    problems =
      Enum.flat_map(settings, fn {key, value} ->
        cond do
          not is_binary(key) or key not in known ->
            ["#{inspect(key)} is not a setting of this source"]

          key in reveal ->
            reveal_problems(key, value)

          true ->
            value_problems(key, value)
        end
      end)

    if problems == [], do: plugin_init(module, settings), else: {:error, problems}
  rescue
    error -> init_failed(module, :source_schema, error)
  catch
    kind, reason -> init_failed(module, :source_schema, {kind, reason})
  end

  def init(_module, _settings), do: {:error, ["a source's settings are an object"]}

  defp reveal_problems(_key, nil), do: []

  # The host leaves a revealed field as written and `Secret.reveal/3` takes
  # one secret reference and nothing else, so anything else here could
  # never be revealed.
  defp reveal_problems(key, value) when is_binary(value) do
    cond do
      String.trim(value) == "" -> []
      String.contains?(value, @exchange_reference) -> [no_exchange(key)]
      Secret.reference?(value) -> []
      true -> ["#{key} is one tenant secret reference, {{secret.NAME}}, and nothing else"]
    end
  end

  defp reveal_problems(key, _value), do: ["#{key} is text"]

  defp value_problems(key, value) do
    texts = texts(value)

    cond do
      Enum.any?(texts, &String.contains?(&1, @exchange_reference)) ->
        [no_exchange(key)]

      Enum.any?(texts, &String.contains?(&1, @secret_reference)) ->
        ["#{key} cannot hold a secret reference: only a field the source reveals can"]

      true ->
        []
    end
  end

  defp no_exchange(key),
    do: "#{key} cannot use ${…}: a source runs outside any exchange, so there is nothing to read"

  defp texts(text) when is_binary(text), do: [text]
  defp texts(%{} = map), do: Enum.flat_map(map, fn {k, v} -> texts(k) ++ texts(v) end)
  defp texts(list) when is_list(list), do: Enum.flat_map(list, &texts/1)
  defp texts(_other), do: []

  defp plugin_init(module, settings) do
    case module.source_init(settings) do
      {:ok, opts} ->
        if plain_data?(opts),
          do: {:ok, opts},
          else: init_broken(module, "opts that are not plain data")

      {:error, [_ | _] = messages} ->
        if Enum.all?(messages, &is_binary/1),
          do: {:error, messages},
          else: init_broken(module, "messages that are not text")

      other ->
        init_broken(module, inspect(other))
    end
  rescue
    error -> init_failed(module, :source_init, error)
  catch
    kind, reason -> init_failed(module, :source_init, {kind, reason})
  end

  # A source that broke the contract, as opposed to settings it refused:
  # logged, and answered as the settings' messages.
  defp init_broken(module, what) do
    {:error, "source_failed", message} = failed(module, :source_init, what)
    {:error, [message]}
  end

  defp init_failed(module, callback, error) do
    {:error, "source_failed", message} = failed_raise(module, callback, error)
    {:error, [message]}
  end

  @doc """
  `module.capabilities(opts)`, rescued and checked: `{:ok, capabilities}`
  or `{:error, message}`, logged.
  """
  @spec capabilities(module(), term()) :: {:ok, capabilities()} | {:error, String.t()}
  def capabilities(module, opts) do
    case module.capabilities(opts) do
      %{max_batch: batch, max_wait_ms: wait, max_hold_ms: hold} = capabilities
      when is_integer(batch) and batch > 0 and is_integer(wait) and wait > 0 and
             is_integer(hold) and hold > 0 ->
        {:ok,
         capabilities
         |> Map.take([:max_batch, :max_wait_ms, :max_hold_ms])
         |> Map.put(:extend_hold, extend_hold?(module, capabilities))
         |> Map.put(:settles_reject, Map.get(capabilities, :settles_reject) == true)}

      other ->
        {:error, "source_failed", message} = failed(module, :capabilities, inspect(other))
        {:error, message}
    end
  rescue
    error -> capabilities_failed(module, error)
  catch
    kind, reason -> capabilities_failed(module, {kind, reason})
  end

  # Declared and implemented: a source that declares it without `extend/2`
  # is logged and held the long way.
  defp extend_hold?(module, %{extend_hold: true}) do
    if function_exported?(module, :extend, 2) do
      true
    else
      Logger.error(
        "[Provisional.Source] #{inspect(module)} declares extend_hold without extend/2; " <>
          "its holds are not extended"
      )

      false
    end
  end

  defp extend_hold?(_module, _capabilities), do: false

  defp capabilities_failed(module, error) do
    {:error, "source_failed", message} = failed_raise(module, :capabilities, error)
    {:error, message}
  end

  @doc "`module.open(opts, context)`, rescued and checked."
  @spec open(module(), term(), context()) :: {:ok, term()} | failure()
  def open(module, opts, context) do
    case module.open(opts, context) do
      {:ok, session} -> {:ok, session}
      {:error, type, message} = error when is_binary(type) and is_binary(message) -> error
      other -> failed(module, :open, inspect(other))
    end
  rescue
    error -> failed_raise(module, :open, error)
  catch
    kind, reason -> failed_raise(module, :open, {kind, reason})
  end

  @doc """
  `module.receive(session, max, wait_ms, hold_ms)`, rescued and checked:
  every message well-formed (its optional keys filled in), at most `max`.
  A message that is not is dropped and logged; it comes back when its hold
  lapses.
  """
  @spec receive(module(), term(), pos_integer(), non_neg_integer(), pos_integer()) ::
          {:ok, [message()]} | failure()
  def receive(module, session, max, wait_ms, hold_ms)
      when is_integer(max) and max > 0 and is_integer(wait_ms) and wait_ms >= 0 and
             is_integer(hold_ms) and hold_ms > 0 do
    case module.receive(session, max, wait_ms, hold_ms) do
      {:ok, messages} when is_list(messages) ->
        {kept, extra} = messages |> Enum.flat_map(&checked_message(module, &1)) |> Enum.split(max)
        release_extra(module, session, max, extra)
        {:ok, kept}

      {:error, type, message} = error when is_binary(type) and is_binary(message) ->
        error

      other ->
        failed(module, :receive, inspect(other))
    end
  rescue
    error -> failed_raise(module, :receive, error)
  catch
    kind, reason -> failed_raise(module, :receive, {kind, reason})
  end

  defp release_extra(_module, _session, _max, []), do: :ok

  # A source that delivered more than `max`: the rest go back to the queue
  # at once instead of staying hidden for the whole hold.
  defp release_extra(module, session, max, extra) do
    Logger.error(
      "[Provisional.Source] #{inspect(module)} delivered #{max + length(extra)} messages " <>
        "for at most #{max}; #{length(extra)} released at once"
    )

    settle(module, session, Enum.map(extra, &{&1.handle, @release_now}))
    :ok
  end

  defp checked_message(module, message) do
    case check_message(message) do
      {:ok, message} ->
        [message]

      {:error, why} ->
        Logger.error(
          "[Provisional.Source] #{inspect(module)} delivered a message that is dropped " <>
            "(#{why}): #{inspect(message, limit: 10)}"
        )

        []
    end
  end

  @doc """
  `message` as `t:message/0` has it, its optional keys (`attributes`,
  `receive_count`, `sent_at`) filled in when absent, or why it is not one.
  """
  @spec check_message(term()) :: {:ok, message()} | {:error, String.t()}
  def check_message(%{id: id, handle: handle, body: body} = message)
      when is_binary(id) and id != "" and is_binary(body) do
    message = %{
      id: id,
      handle: handle,
      body: body,
      attributes: Map.get(message, :attributes) || %{},
      receive_count: Map.get(message, :receive_count),
      sent_at: Map.get(message, :sent_at)
    }

    case Enum.find(@message_checks, fn {key, ok?, _why} -> not ok?.(Map.fetch!(message, key)) end) do
      nil -> {:ok, message}
      {_key, _ok?, why} -> {:error, why}
    end
  end

  def check_message(_other), do: {:error, "it has no text id, handle and binary body"}

  @doc false
  def text_by_text?(map),
    do: is_map(map) and Enum.all?(map, fn {k, v} -> is_binary(k) and is_binary(v) end)

  @doc false
  def count?(count), do: is_nil(count) or (is_integer(count) and count > 0)

  @doc false
  def time?(at), do: is_nil(at) or match?(%DateTime{}, at)

  @doc """
  `module.settle(session, verdicts)`, rescued and checked: one answer per
  handle given, in the order given. A handle the source did not answer, or
  a failure of the whole call, answers that handle with a failure.
  """
  @spec settle(module(), term(), [{term(), verdict()}]) :: [{term(), settle_result()}]
  def settle(_module, _session, []), do: []

  def settle(module, session, verdicts) when is_list(verdicts),
    do: per_handle(module, :settle, verdicts, fn -> module.settle(session, verdicts) end)

  @doc """
  `module.extend(session, holds)`, rescued and checked as `settle/3` is:
  one answer per `{handle, hold_ms}` given, in the order given.
  """
  @spec extend(module(), term(), [{term(), pos_integer()}]) :: [{term(), settle_result()}]
  def extend(_module, _session, []), do: []

  def extend(module, session, holds) when is_list(holds),
    do: per_handle(module, :extend, holds, fn -> module.extend(session, holds) end)

  # One answer per entry, from what `call` answered: a handle the source did
  # not answer, or a failure of the whole call, answers it with a failure.
  defp per_handle(module, callback, entries, call) do
    case call.() do
      {:ok, answers} when is_list(answers) ->
        {good, bad} = Enum.split_with(answers, &settle_answer?/1)

        if bad != [] do
          Logger.error(
            "[Provisional.Source] #{inspect(module)}.#{callback} answered entries that are not " <>
              "{handle, :ok | {:error, type, message}}: #{inspect(bad, limit: 10)}"
          )
        end

        by_handle = Map.new(good)

        Enum.map(entries, fn {handle, _asked} ->
          {handle,
           Map.get(by_handle, handle) ||
             {:error, "unsettled", "the source gave no answer for this message"}}
        end)

      {:error, type, message} = error when is_binary(type) and is_binary(message) ->
        all(entries, error)

      other ->
        all(entries, failed(module, callback, inspect(other)))
    end
  rescue
    error -> all(entries, failed_raise(module, callback, error))
  catch
    kind, reason -> all(entries, failed_raise(module, callback, {kind, reason}))
  end

  defp all(entries, failure), do: Enum.map(entries, fn {handle, _asked} -> {handle, failure} end)

  defp settle_answer?({_handle, :ok}), do: true

  defp settle_answer?({_handle, {:error, type, message}})
       when is_binary(type) and is_binary(message),
       do: true

  defp settle_answer?(_other), do: false

  @doc "`module.close(session, reason)`, rescued: always `:ok`."
  @spec close(module(), term(), term()) :: :ok
  def close(module, session, reason) do
    answer = module.close(session, reason)
    if answer != :ok, do: failed(module, :close, inspect(answer))
    :ok
  rescue
    error ->
      failed_raise(module, :close, error)
      :ok
  catch
    kind, caught ->
      failed_raise(module, :close, {kind, caught})
      :ok
  end

  @doc """
  `module.empty_receive?(request, response)`, rescued: `false` (the call is
  recorded) when the source does not implement it, raises or answers
  anything but a boolean, which is logged.
  """
  @spec empty_receive?(module(), call_request(), call_response()) :: boolean()
  def empty_receive?(module, request, response) do
    if Code.ensure_loaded?(module) and function_exported?(module, :empty_receive?, 2) do
      case module.empty_receive?(request, response) do
        answer when is_boolean(answer) ->
          answer

        other ->
          Logger.error(
            "[Provisional.Source] #{inspect(module)}.empty_receive?/2 answered #{inspect(other)}, " <>
              "not a boolean; the call is recorded"
          )

          false
      end
    else
      false
    end
  rescue
    error ->
      failed_raise(module, :empty_receive?, error)
      false
  catch
    kind, caught ->
      failed_raise(module, :empty_receive?, {kind, caught})
      false
  end

  @doc """
  The context for one of the source's outbound calls: `context` with the
  call's time, which `Outbound.call/3` takes as the call's deadline.
  """
  @spec call_context(context(), pos_integer()) :: map()
  def call_context(context, timeout_ms) when is_map(context) and is_integer(timeout_ms),
    do: Map.put(context, :time_left_ms, max(timeout_ms, 1))

  @doc """
  Whether `term` is plain data the compiler can embed as a literal: no pid,
  port, reference, function or compiled regex anywhere in it.
  """
  @spec plain_data?(term()) :: boolean()
  def plain_data?(%Regex{}), do: false
  def plain_data?(%_{} = struct), do: struct |> Map.from_struct() |> plain_data?()

  def plain_data?(%{} = map),
    do: Enum.all?(map, fn {key, value} -> plain_data?(key) and plain_data?(value) end)

  def plain_data?(list) when is_list(list), do: Enum.all?(list, &plain_data?/1)
  def plain_data?(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> plain_data?()

  def plain_data?(term),
    do: not (is_pid(term) or is_reference(term) or is_function(term) or is_port(term))

  defp failed(module, callback, what) do
    message = bad_answer(module, callback, what)
    Logger.error("[Provisional.Source] #{message}")
    {:error, "source_failed", message}
  end

  defp failed_raise(module, callback, error) do
    message = raised(module, callback, error)
    Logger.error("[Provisional.Source] #{message}")
    {:error, "source_failed", message}
  end

  defp bad_answer(module, callback, what),
    do: "#{inspect(module)}.#{callback} answered #{String.slice(what, 0, 300)}"

  defp raised(module, callback, %{__exception__: true} = error),
    do: "#{inspect(module)}.#{callback} raised #{Exception.message(error)}"

  defp raised(module, callback, other),
    do: "#{inspect(module)}.#{callback} failed: #{inspect(other, limit: 10)}"
end
