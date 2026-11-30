defmodule AlterneraProxy.PluginHosts.Host do
  @moduledoc """
  One plugin host: an OS process (a JVM running Camel, say) the proxy starts
  through a port and talks to in `PluginHosts.Frame`s on file
  descriptors 3 and 4 (`:nouse_stdio`). This process is the only owner of
  the port, and nothing the host does can reach further than it: a crash,
  a hang or bytes that are not a frame end the OS process, never the BEAM.

  ## Lifecycle

  The process is started through `/bin/sh -c 'exec …'` so its stdout and
  stderr go to the log file (`:log_path`) while the OS pid stays the
  host's. The Host sends `hello`; the host answers with its protocol
  version and its catalogue of operations, and the Host is `:ready`.
  An answer that does not come within `:boot_timeout_ms` counts as a
  failed start.

  A spec with `:variables` (an `{m, f, a}` answering `{:ok, values}` or
  `{:error, reasons}`, `PluginHosts.variable_values/2`) is read before
  every start, and the values go to the process in a `variables` frame
  ahead of the hello, never in its environment or arguments: the
  tenant variables the host's own routes read. A value that does not
  resolve is logged and counts as a failed start, so the backoff below
  tries again and defining the variable brings the host up. `status/1`
  says what the values were as `:variables`, a fingerprint
  (`fingerprint/1`), so the pool can tell a member that started with
  older values (`PluginHosts.Refresher`).

  While ready, the Host pings every `:ping_interval_ms`. A pong is answered
  by the host's reader, so a host that misses one by `:ping_timeout_ms` is
  stuck, and is killed. Whenever the process ends (it exited, it was
  killed, it sent something that is not a frame), every call in flight
  fails with `:host_down` and the process is started again after a
  backoff that doubles from `:backoff_min_ms` to `:backoff_max_ms`. After
  `:max_failures` failures in a row the Host is `:unavailable`: calls fail
  at once, and it keeps retrying at the longest backoff. A host that has
  been ready for `:stable_after_ms` has its failure count cleared.

  If the BEAM itself dies, the pipes close and the host exits at end of
  file on fd 3; that rule is the host's (see the Camel package's `plugin_host`).

  ## Calls

  `call/4` encodes in the caller's process, and the caller decodes the
  reply: this process only writes frames and routes replies by id, so it
  does no per-call work that grows with the payload. Calls run
  concurrently up to `:max_in_flight`; past it a call fails with
  `:host_busy` at once. Each call has a deadline: when it passes, the
  caller gets `:timeout` and the host a `cancel`. A caller that dies
  (a step's task killed at its time left) is noticed by a monitor and its
  call is cancelled.

  The errors say whether the call reached the host. `:host_starting`,
  `:host_restarting`, `:host_unavailable`, `:host_busy` and `:host_gone`
  mean it was never sent (`not_sent?/1`), so trying another host is safe.
  `:host_down` and `:timeout` mean it was sent and its outcome is unknown:
  a call with effects may have had them.

  ## Definitions

  `define/3` sends a written document (`PluginHosts.Definition`) in a
  `define` frame, on the frame channel whatever the call protocol; the host
  answers with a `reply` of the same id, as for a call, so a define has the
  call's deadline, limits and errors. A call that names a definition this
  member does not hold fails `{:op_failed, "unknown_definition", …}`, and
  `PluginHosts.Pool` and `PluginHosts.HttpCall` define it and call again.

  ## Reload

  `reload/2` asks the host to read its operations again in place (a Camel
  host its route files) with a `reload` frame; the host answers with a
  `catalogue` frame of the same id, the operations it now serves or why it
  kept the old ones, and the Host keeps the new catalogue. A host may also
  send a `catalogue` of id 0 on its own (a Camel host watching its route
  files), which the Host takes the same way. A host that does not answer a
  reload within `:reload_timeout_ms` fails it with `:timeout`, and is left
  running: a host that does not know the frame ignores it.

  ## Message sources

  `source/3` sends a call to one of the host's message sources (a `source`
  frame, answered as a call is). A source that pushes sends its messages
  in `messages` frames of id 0 naming a sink; `subscribe/3` names the
  process that gets them, as `{:plugin_host_messages, sink, payload}` (the
  frame's JSON, decoded), monitored and dropped when it ends. A frame for a
  sink nobody holds is dropped: the host takes its messages back when their
  hold lapses. When the host's process ends, every sink gets `%{"closed" =>
  "host_down"}` and is dropped, since what it was sent went back with the
  process.

  ## Restart and pools

  `restart/1` drains: the Host takes no new calls (`:host_restarting`),
  waits for the calls in flight up to `:drain_timeout_ms`, closes the
  channel and starts a new process. A planned restart is not a failure.

  A Host in an `PluginHosts.Pool` gets `:pool`, `%{registry, key,
  index, counters, last_use, manager, grow_at}`: while ready it is registered under `key` in the
  pool's registry, and it keeps its number of calls in flight in
  `counters` at `index`, so the pool picks a member with two ETS and
  counter reads and no message to any Host. With `last_use` (an
  `:atomics`) it also writes the time of its last activity, a call
  starting or ending, and the moment it became ready, at `index`: the
  pool stops a member idle too long. With `manager` (a pid) it sends it
  `{:member, index, self(), event}` when it becomes ready (`{:ready,
  catalogue}`), when it becomes `:unavailable` and when a reload changes
  its catalogue (`{:catalogue, ops}`): the pool answers callers waiting
  for a member to start (`Pool.Manager.await_ready/2`). With `grow_at`
  too it sends `:busy` when its calls in flight reach `grow_at`, then not
  again until they have dropped to half of it: the pool may start one more
  member.

  ## The HTTP call channel

  A host whose `protocol` is HTTP or HTTPS (`PluginHosts`, the value in
  `ALTERNERA_HOST_PROTOCOL`) serves calls on a loopback port of its own.
  Every start hands the process a new random token in
  `ALTERNERA_HOST_TOKEN`, which the host requires on every request, and,
  over HTTPS, a new certificate for its name with the key
  (`ALTERNERA_HOST_CERT`, `ALTERNERA_HOST_KEY`); its hello then carries
  `"http": {"port", "protocols"}`. While ready, the Host registers that
  endpoint with the token and the certificate beside its
  counters (`{index, counters, endpoint}`), and `PluginHosts.Endpoint`
  answers the dial of a call addressed to it. Calls over HTTP do not pass
  through this process: the frame channel stays the lifecycle (hello,
  ping, drain, end of file on fd 3). A caller reports each one
  (`begin_http/1`, `end_http/2`) and is monitored for as long, so a call
  over HTTP counts as in flight like a framed one, a drain waits for it, and
  a caller killed mid-call does not stay counted.
  """

  use GenServer

  require Logger

  alias AlterneraProxy.Plugin.Provisional.ChildEnv
  alias AlterneraProxy.PluginHosts.Cluster
  alias AlterneraProxy.PluginHosts.Frame
  alias X509.Certificate.Extension

  @protocol 1

  @defaults [
    max_in_flight: 64,
    max_frame_bytes: 16 * 1024 * 1024,
    boot_timeout_ms: 60_000,
    ping_interval_ms: 5_000,
    ping_timeout_ms: 5_000,
    backoff_min_ms: 500,
    backoff_max_ms: 30_000,
    max_failures: 5,
    stable_after_ms: 30_000,
    stop_grace_ms: 5_000,
    drain_timeout_ms: 30_000,
    reload_timeout_ms: 60_000
  ]

  @not_sent [:host_starting, :host_restarting, :host_unavailable, :host_busy, :host_gone]

  @type error ::
          :host_starting
          | :host_restarting
          | :host_down
          | :host_gone
          | :host_unavailable
          | :host_busy
          | :timeout
          | :too_large
          | :invalid_input
          | :invalid_reply
          | {:op_failed, String.t(), String.t(), map()}
          | {:reload_failed, String.t()}

  @typedoc """
  How to start the host: the executable and its arguments, the working
  directory, extra environment and the file its stdout and stderr go to.
  """
  @type spec :: %{
          required(:executable) => String.t(),
          required(:args) => [String.t()],
          required(:log_path) => String.t(),
          optional(:cd) => String.t(),
          optional(:env) => [{String.t(), String.t()}],
          optional(:variables) => {module(), atom(), [term()]}
        }

  ## API

  @doc """
  Starts a Host. Options: `:name` (the host's name, for logs and the
  registry), `:spec` (`t:spec/0`), `:server` (a GenServer name) and the
  tunables listed in the moduledoc.
  """
  def start_link(opts) do
    case Keyword.fetch(opts, :server) do
      {:ok, server} -> GenServer.start_link(__MODULE__, opts, name: server)
      :error -> GenServer.start_link(__MODULE__, opts)
    end
  end

  def child_spec(opts) do
    %{id: {__MODULE__, Keyword.fetch!(opts, :name)}, start: {__MODULE__, :start_link, [opts]}}
  end

  @doc """
  Calls operation `op` with `input` (JSON-ready). Returns `{:ok, values}`,
  the reply's `values` map, or `{:error, t:error/0}`; an error the
  operation answered is `{:op_failed, type, message, details}`, `details`
  the rest of the reply's error object (a Camel host's `status`,
  `on_purpose`, `exception`, `at` and `trace`). Options:
  `:deadline_ms` (default 5000) and `:extras`, more keys of the call frame
  beside `input` (a Camel step's `"headers"` and `"properties"`), none by
  default.
  """
  @spec call(GenServer.server(), String.t(), term(), keyword()) ::
          {:ok, map()} | {:error, error()}
  def call(host, op, input, opts \\ []) do
    deadline = Keyword.get(opts, :deadline_ms, 5_000)
    codec = Keyword.get(opts, :codec, :json)

    with {:ok, payload} <-
           opts
           |> Keyword.get(:extras, %{})
           |> Map.merge(%{"op" => op, "input" => input, "deadline_ms" => deadline})
           |> encode(codec) do
      case GenServer.call(host, {:call, payload, deadline}, deadline + 1_000) do
        {:ok, raw} -> decode_reply(raw, codec)
        {:error, _reason} = error -> error
      end
    end
  catch
    # The Host was not there to take the call: nothing was sent.
    :exit, {:noproc, _} = reason ->
      Logger.warning("Plugin host call #{op} found no host: #{inspect(reason)}")
      {:error, :host_gone}

    :exit, reason ->
      Logger.warning("Plugin host call #{op} lost its host: #{inspect(reason)}")
      {:error, :host_down}
  end

  @doc """
  Sends a written document to the host (`PluginHosts.Definition.frame/1`):
  `{:ok, %{"routes" => names, "inputs" => …}}`, or `{:error, t:error/0}`, a
  refusal as `{:op_failed, "invalid_definition", message, details}` (with
  `"line"` and `"column"` when the host knows where). Options:
  `:deadline_ms` (default 5000) and `:codec`.
  """
  @spec define(GenServer.server(), map(), keyword()) :: {:ok, map()} | {:error, error()}
  def define(host, definition, opts \\ []), do: request(host, :define, definition, opts)

  @doc """
  Has the host check a written document without defining it (a `check`
  frame, `%{"tenant", "text", "values", "entry"}`): `{:ok, %{"routes",
  "inputs", "diagnostics"}}`, each diagnostic `%{"severity", "message"}`
  with `"line"` and `"column"` when known, or `{:error, t:error/0}`.
  Options as `define/3`.
  """
  @spec check(GenServer.server(), map(), keyword()) :: {:ok, map()} | {:error, error()}
  def check(host, document, opts \\ []), do: request(host, :check, document, opts)

  @doc """
  Asks the host what the editor completes in a written document (a
  `vocabulary` frame, an empty object): `{:ok, map}` (the Camel host's
  `WrittenVocabulary`), or `{:error, t:error/0}`. Options as `define/3`.

  The host's rules and components do not change while its process runs,
  so the first answer with a body is kept for the process's generation
  and given again without a frame; a new process asks anew.
  """
  @spec vocabulary(GenServer.server(), keyword()) :: {:ok, map()} | {:error, error()}
  def vocabulary(host, opts \\ []) do
    case GenServer.call(host, :vocabulary_cached) do
      {:ok, reply} ->
        {:ok, reply}

      {:miss, gen} ->
        case request(host, :vocabulary, %{}, opts) do
          {:ok, %{"body" => %{}} = reply} ->
            GenServer.cast(host, {:vocabulary_cached, gen, reply})
            {:ok, reply}

          other ->
            other
        end
    end
  catch
    :exit, reason ->
      Logger.warning("Plugin host vocabulary lost its host: #{inspect(reason)}")
      {:error, :host_down}
  end

  @doc """
  Asks the host about a database a written route may use (a `describe`
  frame: `%{"bean"}`, with `"table"` or `"procedure"` as `%{"schema",
  "name"}`): `{:ok, %{"body" => answer}}` (the Camel host's
  `WrittenDatabases`), or `{:error, t:error/0}`. The host keeps its
  answers for a while; this keeps none. Options as `define/3`.
  """
  @spec describe(GenServer.server(), map(), keyword()) :: {:ok, map()} | {:error, error()}
  def describe(host, request, opts \\ []), do: request(host, :describe, request, opts)

  @doc """
  A call to one of the host's message sources (a `source` frame:
  `%{"source", "verb", …}`): `{:ok, values}` or `{:error, t:error/0}`, a
  refusal as `{:op_failed, type, message, details}`. Options as `define/3`.
  """
  @spec source(GenServer.server(), map(), keyword()) :: {:ok, map()} | {:error, error()}
  def source(host, request, opts \\ []), do: request(host, :source, request, opts)

  @doc """
  Sends the `messages` frames that name `sink` to `pid` (see "Message
  sources"), until `unsubscribe/2`, `pid`'s end or the host process's end.
  `{:error, :host_gone}` when the Host is not there.
  """
  @spec subscribe(GenServer.server(), String.t(), pid()) :: :ok | {:error, :host_gone}
  def subscribe(host, sink, pid) when is_binary(sink) and is_pid(pid) do
    GenServer.call(host, {:subscribe, sink, pid})
  catch
    :exit, reason ->
      Logger.warning("Plugin host subscribe found no host: #{inspect(reason)}")
      {:error, :host_gone}
  end

  @doc "Stops sending `sink`'s messages."
  @spec unsubscribe(GenServer.server(), String.t()) :: :ok
  def unsubscribe(host, sink), do: GenServer.cast(host, {:unsubscribe, sink})

  # A define, check, vocabulary or describe: a frame on the channel whose
  # reply has its id.
  defp request(host, type, payload_map, opts) do
    deadline = Keyword.get(opts, :deadline_ms, 5_000)
    codec = Keyword.get(opts, :codec, :json)

    with {:ok, payload} <- encode(payload_map, codec) do
      case GenServer.call(host, {type, payload, deadline}, deadline + 1_000) do
        {:ok, raw} -> decode_reply(raw, codec)
        {:error, _reason} = error -> error
      end
    end
  catch
    :exit, {:noproc, _} = reason ->
      Logger.warning("Plugin host #{type} found no host: #{inspect(reason)}")
      {:error, :host_gone}

    :exit, reason ->
      Logger.warning("Plugin host #{type} lost its host: #{inspect(reason)}")
      {:error, :host_down}
  end

  @doc "Whether `reason` says the call never reached the host, so another may take it."
  @spec not_sent?(term()) :: boolean()
  def not_sent?(reason), do: reason in @not_sent

  @doc "The Host's state for status pages and tests."
  def status(host), do: GenServer.call(host, :status)

  @doc """
  Starts the process now if it is waiting to start again after a failure
  (`:down`, `:unavailable`) rather than at the end of its backoff: what a
  start failed on (a tenant variable) may be fixed. Ignored in any other
  state.
  """
  @spec retry_now(GenServer.server()) :: :ok
  def retry_now(host), do: GenServer.cast(host, :retry_now)

  @doc """
  A fingerprint of a member's variable values (`status/1`'s `:variables`),
  to compare with what they read now; nil for none. Salted per node, so
  it says nothing of the values anywhere else.
  """
  @spec fingerprint(map() | nil) :: binary() | nil
  def fingerprint(nil), do: nil

  def fingerprint(values) when is_map(values),
    do: :crypto.hash(:sha256, [salt(), :erlang.term_to_binary(Enum.sort(values))])

  # Drawn once per node. Two members starting at once must not each store
  # their own (the first's fingerprints would then match nothing), so the
  # draw runs under a lock of this node alone.
  defp salt do
    case :persistent_term.get({__MODULE__, :salt}, nil) do
      nil -> :global.trans({{__MODULE__, :salt}, self()}, &draw_salt/0, [node()])
      salt -> salt
    end
  end

  defp draw_salt do
    case :persistent_term.get({__MODULE__, :salt}, nil) do
      nil ->
        salt = :crypto.strong_rand_bytes(32)
        :persistent_term.put({__MODULE__, :salt}, salt)
        salt

      salt ->
        salt
    end
  end

  @doc """
  Drains the host and starts a new process (see the moduledoc). Returns at
  once; `status/1` shows `:draining`, then `:starting`, then `:ready`.
  """
  def restart(host), do: GenServer.call(host, :restart)

  @doc """
  Drains the host as `restart/1` does, then stops the Host, `:normal`,
  its OS process with it. Returns at once. A Host that is not ready has
  nothing to drain and stops now.
  """
  @spec retire(GenServer.server()) :: :ok
  def retire(host), do: GenServer.call(host, :retire)

  @doc """
  Has the host read its operations again in place (see the moduledoc):
  `{:ok, catalogue}`, or `{:error, reason}`, `{:reload_failed, message}`
  when the host kept its old operations, `:timeout`, or the error of a
  Host that is not ready.
  """
  @spec reload(GenServer.server()) :: {:ok, [map()]} | {:error, error()}
  def reload(host) do
    GenServer.call(host, :reload, :infinity)
  catch
    :exit, reason ->
      Logger.warning("Plugin host reload found no host: #{inspect(reason)}")
      {:error, :host_gone}
  end

  @doc """
  Counts a call over HTTP as in flight on this member until `end_http/2`
  or the caller's death. `{:ok, ref}`, or `{:error, t:error/0}` for a
  member that is not ready (so it may be draining) or is gone.
  """
  @spec begin_http(GenServer.server()) :: {:ok, reference()} | {:error, error()}
  def begin_http(host) do
    GenServer.call(host, :begin_http)
  catch
    :exit, reason ->
      Logger.warning("Plugin host call over HTTP found no host: #{inspect(reason)}")
      {:error, :host_gone}
  end

  @doc "Ends a call `begin_http/1` counted."
  @spec end_http(GenServer.server(), reference()) :: :ok
  def end_http(host, ref), do: GenServer.cast(host, {:end_http, ref})

  # An input the codec cannot write (for JSON a body that is not UTF-8 text,
  # for either a tuple) is refused here, in the caller, before anything is
  # sent.
  defp encode(frame, codec) do
    {:ok, Frame.pack(frame, codec)}
  rescue
    error ->
      Logger.warning("Plugin host call input: not #{codec}: #{Exception.message(error)}")
      {:error, :invalid_input}
  end

  defp decode_reply(raw, codec) do
    case Frame.unpack(raw, codec) do
      {:ok, %{"ok" => true, "values" => values}} when is_map(values) ->
        {:ok, values}

      {:ok, %{"ok" => false, "error" => %{"type" => type, "message" => message} = error}}
      when is_binary(type) and is_binary(message) ->
        {:error, {:op_failed, type, message, Map.drop(error, ["type", "message"])}}

      other ->
        Logger.error("Plugin host sent a reply outside the protocol: #{inspect(other)}")
        {:error, :invalid_reply}
    end
  end

  ## Server

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state =
      %{
        name: Keyword.fetch!(opts, :name),
        spec: Keyword.fetch!(opts, :spec),
        status: :starting,
        port: nil,
        os_pid: nil,
        gen: 0,
        buffer: "",
        catalogue: [],
        vocabulary: nil,
        # Whether reaching the pool's grow_at sends :busy (`busy/2`).
        busy_armed: true,
        pending: %{},
        reloads: %{},
        callers: %{},
        next_id: 1,
        ping: nil,
        boot_timer: nil,
        failures: 0,
        started_at: nil,
        drain_timer: nil,
        http: nil,
        token: nil,
        tls: nil,
        http_calls: MapSet.new(),
        sinks: %{},
        sink_refs: %{},
        variables: nil,
        resolving: nil,
        tracked: 0,
        retiring: false,
        pool: Keyword.get(opts, :pool)
      }
      |> Map.merge(
        Map.new(@defaults, fn {key, default} -> {key, Keyword.get(opts, key, default)} end)
      )

    {:ok, state, {:continue, :spawn}}
  end

  @impl true
  def handle_continue(:spawn, state), do: {:noreply, spawn_host(state)}

  @impl true
  def handle_call({:call, payload, deadline}, from, state),
    do: send_request(:call, payload, deadline, from, state)

  # Answered as a call is: a reply of its id.
  def handle_call({type, payload, deadline}, from, state)
      when type in [:define, :check, :vocabulary, :describe, :source],
      do: send_request(type, payload, deadline, from, state)

  def handle_call({:subscribe, sink, pid}, _from, state) do
    state = drop_sink(state, sink)
    mref = Process.monitor(pid)

    {:reply, :ok,
     %{
       state
       | sinks: Map.put(state.sinks, sink, {pid, mref}),
         sink_refs: Map.put(state.sink_refs, mref, sink)
     }}
  end

  def handle_call(:vocabulary_cached, _from, %{vocabulary: {gen, reply}, gen: gen} = state),
    do: {:reply, {:ok, reply}, state}

  def handle_call(:vocabulary_cached, _from, state), do: {:reply, {:miss, state.gen}, state}

  def handle_call(:begin_http, {pid, _tag}, %{status: :ready} = state) do
    mref = Process.monitor(pid)
    {:reply, {:ok, mref}, settled(%{state | http_calls: MapSet.put(state.http_calls, mref)})}
  end

  def handle_call(:begin_http, _from, state),
    do: {:reply, {:error, unready_error(state.status)}, state}

  def handle_call(:restart, _from, %{status: :ready} = state) do
    Logger.info(
      "Plugin host #{state.name}: restart requested, draining #{in_flight(state)} call(s)"
    )

    {:reply, :ok, drain(state)}
  end

  def handle_call(:retire, _from, %{status: :ready} = state) do
    Logger.info("Plugin host #{state.name}: stopping, draining #{in_flight(state)} call(s)")
    {:reply, :ok, drain(%{state | retiring: true})}
  end

  def handle_call(:retire, _from, state) do
    Logger.info("Plugin host #{state.name}: stopping (#{state.status})")
    {:stop, :normal, :ok, state |> leave_pool() |> fail_pending()}
  end

  def handle_call(:reload, from, %{status: :ready} = state) do
    id = state.next_id
    timer = Process.send_after(self(), {:reload_timeout, state.gen, id}, state.reload_timeout_ms)
    state = %{state | reloads: Map.put(state.reloads, id, {from, timer}), next_id: id + 1}
    Logger.info("Plugin host #{state.name}: reload requested")

    case send_frame(state, :reload, id, "") do
      :ok -> {:noreply, state}
      {:error, reason} -> {:noreply, host_died(state, {:write_failed, reason})}
    end
  end

  def handle_call(:reload, _from, state),
    do: {:reply, {:error, unready_error(state.status)}, state}

  # Not ready: nothing to drain, and a new process is on its way already
  # (or the Host is draining). Starting another would only race it.
  def handle_call(:restart, _from, state), do: {:reply, {:error, state.status}, state}

  def handle_call(:status, _from, state) do
    reply =
      Map.take(state, [:name, :status, :os_pid, :catalogue, :failures, :variables])
      |> Map.put(:in_flight, in_flight(state))
      |> Map.put(:http_port, state.http && state.http.port)

    {:reply, reply, state}
  end

  # A call, define or check: a frame whose reply comes back by its id.
  defp send_request(type, payload, deadline, {pid, _tag} = from, %{status: :ready} = state) do
    cond do
      map_size(state.pending) >= state.max_in_flight ->
        {:reply, {:error, :host_busy}, state}

      byte_size(payload) + Frame.header_size() > state.max_frame_bytes ->
        {:reply, {:error, :too_large}, state}

      true ->
        id = state.next_id
        mref = Process.monitor(pid)
        timer = Process.send_after(self(), {:call_timeout, state.gen, id}, deadline)
        pending = Map.put(state.pending, id, %{from: from, mref: mref, timer: timer})

        state = %{
          state
          | pending: pending,
            callers: Map.put(state.callers, mref, id),
            next_id: id + 1
        }

        case send_frame(state, type, id, payload) do
          :ok -> {:noreply, settled(state)}
          {:error, reason} -> {:noreply, host_died(state, {:write_failed, reason})}
        end
    end
  end

  defp send_request(_type, _payload, _deadline, _from, state),
    do: {:reply, {:error, unready_error(state.status)}, state}

  @impl true
  def handle_cast({:end_http, mref}, state), do: {:noreply, end_http_call(state, mref)}

  def handle_cast({:unsubscribe, sink}, state), do: {:noreply, drop_sink(state, sink)}

  def handle_cast({:vocabulary_cached, gen, reply}, %{gen: gen} = state),
    do: {:noreply, %{state | vocabulary: {gen, reply}}}

  def handle_cast({:vocabulary_cached, _old_gen, _reply}, state), do: {:noreply, state}

  # The pending {:respawn, gen} is for this generation, which spawn_host
  # leaves, so it is dropped when it comes.
  def handle_cast(
        :retry_now,
        %{status: status, port: nil, resolving: nil, retiring: false} = state
      )
      when status in [:down, :unavailable] do
    Logger.info("Plugin host #{state.name}: starting again now (was #{status})")
    {:noreply, spawn_host(state)}
  end

  def handle_cast(:retry_now, state), do: {:noreply, state}

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    {:noreply, read_frames(%{state | buffer: state.buffer <> data})}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    {:noreply, host_died(%{state | port: nil}, {:exit_status, status})}
  end

  def handle_info({:EXIT, port, reason}, %{port: port} = state) do
    {:noreply, host_died(%{state | port: nil}, {:port_exit, reason})}
  end

  # A port this Host has already given up on: its last messages arrive late.
  def handle_info({port, _message}, state) when is_port(port), do: {:noreply, state}
  def handle_info({:EXIT, port, _reason}, state) when is_port(port), do: {:noreply, state}

  def handle_info({:call_timeout, gen, id}, %{gen: gen} = state) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        {:noreply, state}

      {call, pending} ->
        Logger.warning("Plugin host #{state.name}: call #{id} passed its deadline")
        Process.demonitor(call.mref, [:flush])
        GenServer.reply(call.from, {:error, :timeout})
        state = %{state | pending: pending, callers: Map.delete(state.callers, call.mref)}
        {:noreply, state |> cancel(id) |> settled()}
    end
  end

  def handle_info({:reload_timeout, gen, id}, %{gen: gen} = state) do
    case Map.pop(state.reloads, id) do
      {nil, _reloads} ->
        {:noreply, state}

      {{from, _timer}, reloads} ->
        Logger.warning(
          "Plugin host #{state.name}: no catalogue #{state.reload_timeout_ms} ms after a reload"
        )

        GenServer.reply(from, {:error, :timeout})
        {:noreply, %{state | reloads: reloads}}
    end
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{resolving: %{ref: ref} = resolving} = state
      ) do
    Process.cancel_timer(resolving.timer)

    result =
      case reason do
        {:resolved, result} -> result
        other -> {:error, ["reading them crashed: #{inspect(other, limit: 3)}"]}
      end

    {:noreply, resolved_now(resolving, result, %{state | resolving: nil})}
  end

  def handle_info({:resolve_timeout, ref}, %{resolving: %{ref: ref} = resolving} = state) do
    Process.demonitor(ref, [:flush])
    Process.exit(resolving.pid, :kill)
    result = {:error, ["reading them took over #{state.boot_timeout_ms} ms"]}
    {:noreply, resolved_now(resolving, result, %{state | resolving: nil})}
  end

  def handle_info({:resolve_timeout, _ref}, state), do: {:noreply, state}

  def handle_info({:DOWN, mref, :process, _pid, _reason}, state) do
    cond do
      MapSet.member?(state.http_calls, mref) -> {:noreply, end_http_call(state, mref)}
      Map.has_key?(state.sink_refs, mref) -> {:noreply, drop_sink(state, state.sink_refs[mref])}
      true -> {:noreply, caller_gone(state, mref)}
    end
  end

  def handle_info(:retired, state), do: {:stop, :normal, state}

  def handle_info({:drain_timeout, gen}, %{gen: gen, status: :draining} = state) do
    Logger.warning(
      "Plugin host #{state.name}: #{in_flight(state)} call(s) still in flight " <>
        "after #{state.drain_timeout_ms} ms of draining; restarting anyway"
    )

    {:noreply, restart_now(state)}
  end

  def handle_info({:boot_timeout, gen}, %{gen: gen, status: :starting} = state) do
    Logger.error("Plugin host #{state.name}: no hello in #{state.boot_timeout_ms} ms")
    {:noreply, kill(state, :boot_timeout)}
  end

  def handle_info({:ping, gen}, %{gen: gen, status: :ready} = state) do
    id = state.next_id
    timer = Process.send_after(self(), {:ping_timeout, gen, id}, state.ping_timeout_ms)
    state = %{state | ping: {id, timer}, next_id: id + 1}

    case send_frame(state, :ping, id, "") do
      :ok -> {:noreply, state}
      {:error, reason} -> {:noreply, host_died(state, {:write_failed, reason})}
    end
  end

  def handle_info({:ping_timeout, gen, id}, %{gen: gen, ping: {id, _timer}} = state) do
    Logger.error("Plugin host #{state.name}: no pong in #{state.ping_timeout_ms} ms")
    {:noreply, kill(state, :ping_timeout)}
  end

  def handle_info({:stable, gen}, %{gen: gen, status: :ready} = state),
    do: {:noreply, %{state | failures: 0}}

  def handle_info({:respawn, gen}, %{gen: gen, port: nil} = state),
    do: {:noreply, spawn_host(state)}

  # Timers of an earlier generation of the process, or of a state it left.
  def handle_info({tag, _gen}, state)
      when tag in [:boot_timeout, :ping, :stable, :respawn, :drain_timeout],
      do: {:noreply, state}

  def handle_info({tag, _gen, _id}, state)
      when tag in [:call_timeout, :ping_timeout, :reload_timeout],
      do: {:noreply, state}

  @impl true
  def terminate(_reason, %{port: nil}), do: :ok

  def terminate(_reason, state) do
    # Closing the pipes is the host's signal to exit; then TERM, then KILL.
    close_port(state.port)
    unless exited_within?(state.os_pid, state.stop_grace_ms), do: signal(state.os_pid, "TERM")
    unless exited_within?(state.os_pid, 1_000), do: signal(state.os_pid, "KILL")
    :ok
  end

  ## Process

  defp caller_gone(state, mref) do
    case Map.pop(state.callers, mref) do
      {nil, _callers} ->
        state

      {id, callers} ->
        {call, pending} = Map.pop(state.pending, id)
        Process.cancel_timer(call.timer)
        %{state | pending: pending, callers: callers} |> cancel(id) |> settled()
    end
  end

  defp spawn_host(state) do
    gen = state.gen + 1
    token = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    tls = mint_tls(state.spec)

    state = %{
      state
      | gen: gen,
        status: :starting,
        buffer: "",
        catalogue: [],
        vocabulary: nil,
        http: nil,
        token: token,
        tls: tls
    }

    case state.spec do
      %{variables: resolver} -> resolve(state, resolver, :start)
      _none -> open(state, nil)
    end
  end

  # The values of the spec's `:variables` are read in a process of its own,
  # monitored, so a slow read never keeps this one from answering its
  # status, a restart or a retire; it has the boot timeout to answer.
  # `purpose` is `:start` (open the process with them) or `:check` (a
  # ready member making sure it holds what the tenant defines now).
  defp resolve(state, {m, f, a}, purpose) do
    {pid, ref} = spawn_monitor(fn -> exit({:resolved, resolved(m, f, a)}) end)
    timer = Process.send_after(self(), {:resolve_timeout, ref}, state.boot_timeout_ms)
    %{state | resolving: %{ref: ref, pid: pid, timer: timer, gen: state.gen, purpose: purpose}}
  end

  defp resolved(m, f, a) do
    case apply(m, f, a) do
      {:ok, values} when is_map(values) -> {:ok, values}
      {:error, reasons} when is_list(reasons) -> {:error, reasons}
      {:error, :unreadable} -> {:error, ["the tenant's variables could not be read"]}
      other -> {:error, ["unexpected answer #{inspect(other, limit: 3)}"]}
    end
  rescue
    error -> {:error, [Exception.message(error)]}
  end

  # What a resolver answered, for the start or the check of the generation
  # it was asked for; one of an earlier generation is dropped.
  defp resolved_now(%{purpose: :start, gen: gen}, result, %{gen: gen, status: :starting} = state) do
    case result do
      {:ok, values} ->
        open(state, values)

      {:error, reasons} ->
        Logger.error(
          "Plugin host #{state.name}: not started, its variables do not resolve: " <>
            Enum.join(reasons, "; ")
        )

        host_died(state, :variables_unresolved)
    end
  end

  defp resolved_now(
         %{purpose: :check, gen: gen},
         {:ok, values},
         %{gen: gen, status: :ready} = state
       ) do
    if fingerprint(values) == state.variables do
      state
    else
      Logger.info(
        "Plugin host #{state.name}: its variables changed while it started; restarting, " <>
          "draining #{in_flight(state)} call(s)"
      )

      drain(state)
    end
  end

  # A check that could not read them: the Refresher acts on a variable
  # gone (`PluginHosts.Refresher`); a member keeps what it started with.
  defp resolved_now(%{purpose: :check}, {:error, reasons}, state) do
    Logger.warning(
      "Plugin host #{state.name}: could not check its variables once ready: " <>
        Enum.join(reasons, "; ")
    )

    state
  end

  defp resolved_now(_resolving, _result, state), do: state

  # Opens the process, the values (nil for none) going to it ahead of the
  # hello.
  defp open(state, values) do
    case open_port(state.spec, state.token, state.tls) do
      {:ok, port} ->
        {:os_pid, os_pid} = Port.info(port, :os_pid)
        Logger.info("Plugin host #{state.name}: started (os pid #{os_pid})")
        timer = Process.send_after(self(), {:boot_timeout, state.gen}, state.boot_timeout_ms)

        state = %{
          state
          | port: port,
            os_pid: os_pid,
            boot_timer: timer,
            started_at: now(),
            variables: fingerprint(values)
        }

        hello = JSON.encode!(%{"v" => @protocol})

        with :ok <- send_variables(state, values),
             :ok <- send_frame(state, :hello, 0, hello) do
          state
        else
          {:error, reason} -> host_died(state, {:write_failed, reason})
        end

      {:error, reason} ->
        Logger.error("Plugin host #{state.name}: could not start: #{inspect(reason)}")
        host_died(state, {:spawn_failed, reason})
    end
  end

  # Ready: the values it was given were read when it started, maybe a
  # while ago (a JVM takes seconds), and a change in between reached a
  # Refresher that skipped a member not ready yet. So it reads them once
  # more and restarts itself when they differ.
  defp check_variables(%{spec: %{variables: resolver}, resolving: nil} = state),
    do: resolve(state, resolver, :check)

  defp check_variables(state), do: state

  defp send_variables(_state, nil), do: :ok

  defp send_variables(state, values),
    do: send_frame(state, :variables, 0, JSON.encode!(%{"values" => values}))

  defp channel_env(spec, tls) do
    protocol = if spec[:protocol], do: [{"ALTERNERA_HOST_PROTOCOL", to_string(spec.protocol)}]
    pems = if tls, do: [{"ALTERNERA_HOST_CERT", tls.cert}, {"ALTERNERA_HOST_KEY", tls.key}]
    List.wrap(protocol) ++ List.wrap(pems)
  end

  # A TLS member's own certificate, new with each start, for the name calls
  # are addressed to. The key goes to this process only; the proxy trusts
  # the certificate alone (`Endpoint.ssl_options/1`).
  defp mint_tls(%{tls_host: name}) do
    key = X509.PrivateKey.new_ec(:secp256r1)

    cert =
      X509.Certificate.self_signed(key, "/CN=#{name}",
        template: :server,
        validity: 3650,
        extensions: [subject_alt_name: Extension.subject_alt_name([name])]
      )

    %{
      cert: X509.Certificate.to_pem(cert),
      key: X509.PrivateKey.to_pem(key, wrap: true),
      der: X509.Certificate.to_der(cert)
    }
  end

  defp mint_tls(_spec), do: nil

  defp open_port(spec, token, tls) do
    # Expanded here: the shell opens it after `cd`, in the host's directory.
    log_path = Path.expand(Map.fetch!(spec, :log_path))

    with :ok <- File.mkdir_p(Path.dirname(log_path)) do
      env = [
        {"ALTERNERA_HOST_LOG", log_path},
        {"ALTERNERA_HOST_TOKEN", token}
        | channel_env(spec, tls) ++ Map.get(spec, :env, [])
      ]

      options =
        [
          :binary,
          :exit_status,
          :nouse_stdio,
          args: [
            "-c",
            ~s(exec "$0" "$@" >>"$ALTERNERA_HOST_LOG" 2>&1),
            spec.executable | spec.args
          ],
          # The proxy's own secrets are unset first; what the spec sets
          # comes after and wins.
          env:
            ChildEnv.without_proxy_secrets() ++
              Enum.map(env, fn {k, v} -> {to_charlist(k), to_charlist(v)} end)
        ] ++ if(spec[:cd], do: [cd: spec.cd], else: [])

      {:ok, Port.open({:spawn_executable, "/bin/sh"}, options)}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp send_frame(%{port: port}, type, id, payload) do
    Port.command(port, Frame.encode(type, id, payload))
    :ok
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  defp read_frames(state) do
    case Frame.parse(state.buffer, state.max_frame_bytes) do
      {:ok, type, id, payload, rest} ->
        state = %{state | buffer: rest}

        case handle_frame(type, id, payload, state) do
          {:ok, state} -> read_frames(state)
          {:violation, reason} -> kill(state, {:protocol, reason})
        end

      :more ->
        state

      {:error, reason} ->
        Logger.error("Plugin host #{state.name}: not a frame: #{inspect(reason)}")
        kill(state, {:protocol, reason})
    end
  end

  defp handle_frame(:hello, _id, payload, %{status: :starting} = state) do
    case JSON.decode(payload) do
      {:ok, %{"v" => @protocol, "ops" => ops} = hello} when is_list(ops) ->
        Process.cancel_timer(state.boot_timer)
        boot_ms = now() - state.started_at

        Logger.info(
          "Plugin host #{state.name}: ready in #{boot_ms} ms, #{length(ops)} operation(s)"
        )

        Process.send_after(self(), {:stable, state.gen}, state.stable_after_ms)
        Process.send_after(self(), {:ping, state.gen}, state.ping_interval_ms)

        state = %{
          state
          | status: :ready,
            catalogue: ops,
            boot_timer: nil,
            http: endpoint(hello, state)
        }

        {:ok, state |> join_pool() |> check_variables()}

      other ->
        Logger.error("Plugin host #{state.name}: bad hello: #{inspect(other)}")
        {:violation, :bad_hello}
    end
  end

  defp handle_frame(:reply, id, payload, state) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        # A call that timed out or whose caller died; the host answered anyway.
        Logger.debug("Plugin host #{state.name}: late reply #{id} dropped")
        {:ok, state}

      {call, pending} ->
        Process.cancel_timer(call.timer)
        Process.demonitor(call.mref, [:flush])
        GenServer.reply(call.from, {:ok, payload})
        {:ok, settled(%{state | pending: pending, callers: Map.delete(state.callers, call.mref)})}
    end
  end

  # A host that watches its files may reload on its own before it has
  # answered the hello. The hello that follows carries the catalogue as it
  # is then, so this one is dropped and not taken for a protocol violation.
  defp handle_frame(:catalogue, 0, _payload, %{status: :starting} = state) do
    Logger.debug("Plugin host #{state.name}: reloaded on its own before the hello")
    {:ok, state}
  end

  # After a reload, of its id, or of id 0 when the host reloaded on its own.
  defp handle_frame(:catalogue, id, payload, %{status: status} = state)
       when status in [:ready, :draining] do
    {reply, state} =
      case JSON.decode(payload) do
        {:ok, %{"ops" => ops}} when is_list(ops) ->
          Logger.info("Plugin host #{state.name}: reloaded, #{length(ops)} operation(s)")
          notify(state.pool, {:catalogue, ops})
          {{:ok, ops}, %{state | catalogue: ops}}

        {:ok, %{"error" => %{"message" => message}}} when is_binary(message) ->
          Logger.error(
            "Plugin host #{state.name}: reload failed, old operations kept: #{message}"
          )

          {{:error, {:reload_failed, message}}, state}

        other ->
          Logger.error(
            "Plugin host #{state.name}: catalogue outside the protocol: #{inspect(other)}"
          )

          {{:error, :invalid_reply}, state}
      end

    case Map.pop(state.reloads, id) do
      {nil, _reloads} ->
        {:ok, state}

      {{from, timer}, reloads} ->
        Process.cancel_timer(timer)
        GenServer.reply(from, reply)
        {:ok, %{state | reloads: reloads}}
    end
  end

  defp handle_frame(:pong, id, _payload, %{ping: {id, timer}} = state) do
    Process.cancel_timer(timer)
    Process.send_after(self(), {:ping, state.gen}, state.ping_interval_ms)
    {:ok, %{state | ping: nil}}
  end

  defp handle_frame(:pong, _id, _payload, state), do: {:ok, state}

  # What a pushing source sends: to the sink's process, or dropped.
  defp handle_frame(:messages, _id, payload, state) do
    case JSON.decode(payload) do
      {:ok, %{"sink" => sink} = frame} when is_binary(sink) ->
        case Map.fetch(state.sinks, sink) do
          {:ok, {pid, _mref}} ->
            send(pid, {:plugin_host_messages, sink, frame})

          # A `closed` after the sink's own close is the usual end; messages
          # are deliveries held for a session nobody reads, until the host
          # expires it.
          :error when is_map_key(frame, "messages") ->
            Logger.warning(
              "Plugin host #{state.name}: messages for sink #{sink}, which nobody holds; " <>
                "the host gives them back when the session expires"
            )

          :error ->
            Logger.debug(
              "Plugin host #{state.name}: #{inspect(Map.keys(frame))} for sink #{sink}, which nobody holds"
            )
        end

        {:ok, state}

      other ->
        Logger.error(
          "Plugin host #{state.name}: messages outside the protocol: #{inspect(other, limit: 5)}"
        )

        {:violation, :bad_messages}
    end
  end

  defp handle_frame(type, _id, _payload, state) do
    Logger.error("Plugin host #{state.name}: unexpected #{type} frame")
    {:violation, {:unexpected, type}}
  end

  defp cancel(state, id) do
    case send_frame(state, :cancel, id, "") do
      :ok -> state
      {:error, reason} -> host_died(state, {:write_failed, reason})
    end
  end

  # Ends the OS process at once and treats it as gone: the port's last
  # messages, if any, then belong to a port this Host no longer has.
  defp kill(state, reason) do
    signal(state.os_pid, "KILL")
    close_port(state.port)
    host_died(%{state | port: nil}, reason)
  end

  defp host_died(state, reason) do
    if state.port, do: close_port(state.port)

    Logger.error(
      "Plugin host #{state.name}: process ended (#{inspect(reason)}), " <>
        "#{map_size(state.pending)} call(s) failed"
    )

    state = state |> fail_pending() |> leave_pool()
    if state.boot_timer, do: Process.cancel_timer(state.boot_timer)
    if state.ping, do: Process.cancel_timer(elem(state.ping, 1))
    if state.drain_timer, do: Process.cancel_timer(state.drain_timer)
    state = %{state | port: nil, os_pid: nil, ping: nil, boot_timer: nil, drain_timer: nil}

    if state.retiring, do: died_retiring(state), else: respawn_later(state)
  end

  # Retiring (`retire/1`): the process it was draining is gone, so the Host
  # stops now rather than start another.
  defp died_retiring(state) do
    Logger.info("Plugin host #{state.name}: retiring, so not started again")
    send(self(), :retired)
    %{state | status: :down, buffer: ""}
  end

  defp respawn_later(state) do
    failures = state.failures + 1

    {status, delay} =
      if failures >= state.max_failures do
        if state.status != :unavailable do
          Logger.error("Plugin host #{state.name}: unavailable after #{failures} failures")
          notify(state.pool, :unavailable)
        end

        {:unavailable, state.backoff_max_ms}
      else
        {:down, min(state.backoff_min_ms * Integer.pow(2, failures - 1), state.backoff_max_ms)}
      end

    gen = state.gen + 1
    Process.send_after(self(), {:respawn, gen}, delay)

    %{
      state
      | status: status,
        port: nil,
        os_pid: nil,
        gen: gen,
        pending: %{},
        callers: %{},
        ping: nil,
        boot_timer: nil,
        drain_timer: nil,
        buffer: "",
        failures: failures
    }
  end

  # After every change to the calls in flight: publish their number to the
  # pool, and finish a drain once the last one is answered.
  defp settled(%{status: :draining} = state) do
    if in_flight(state) == 0, do: state |> track() |> restart_now(), else: track(state)
  end

  defp settled(state), do: track(state)

  defp in_flight(state), do: map_size(state.pending) + MapSet.size(state.http_calls)

  # By its monitor's ref. A call of an earlier process of this Host, already
  # dropped by `fail_pending/1`, finds nothing.
  defp end_http_call(state, mref) do
    Process.demonitor(mref, [:flush])
    settled(%{state | http_calls: MapSet.delete(state.http_calls, mref)})
  end

  defp drain(state) do
    if state.ping, do: Process.cancel_timer(elem(state.ping, 1))
    timer = Process.send_after(self(), {:drain_timeout, state.gen}, state.drain_timeout_ms)
    settled(leave_pool(%{state | status: :draining, ping: nil, drain_timer: timer}))
  end

  # Drained for `retire/1`: what is still in flight fails, and the Host
  # stops (`:retired`), `terminate/2` ending the OS process.
  defp restart_now(%{retiring: true} = state) do
    if state.drain_timer, do: Process.cancel_timer(state.drain_timer)
    send(self(), :retired)
    fail_pending(%{state | drain_timer: nil})
  end

  # A planned restart: close the channel (the host exits at end of file),
  # make sure the old process goes, start the new one. Not a failure.
  defp restart_now(state) do
    if state.drain_timer, do: Process.cancel_timer(state.drain_timer)
    if state.port, do: close_port(state.port)
    reap(state.os_pid, state.stop_grace_ms)
    state = fail_pending(state)
    spawn_host(%{state | port: nil, os_pid: nil, ping: nil, drain_timer: nil})
  end

  defp reap(nil, _grace_ms), do: :ok

  defp reap(os_pid, grace_ms) do
    Task.start(fn -> unless exited_within?(os_pid, grace_ms), do: signal(os_pid, "KILL") end)
  end

  defp fail_pending(state) do
    Enum.each(state.pending, fn {_id, call} ->
      Process.cancel_timer(call.timer)
      Process.demonitor(call.mref, [:flush])
      GenServer.reply(call.from, {:error, :host_down})
    end)

    Enum.each(state.reloads, fn {_id, {from, timer}} ->
      Process.cancel_timer(timer)
      GenServer.reply(from, {:error, :host_down})
    end)

    Enum.each(state.http_calls, &Process.demonitor(&1, [:flush]))

    # What the sinks were sent went back with the process.
    Enum.each(state.sinks, fn {sink, {pid, mref}} ->
      Process.demonitor(mref, [:flush])
      send(pid, {:plugin_host_messages, sink, %{"sink" => sink, "closed" => "host_down"}})
    end)

    track(%{
      state
      | pending: %{},
        callers: %{},
        reloads: %{},
        http_calls: MapSet.new(),
        sinks: %{},
        sink_refs: %{}
    })
  end

  defp drop_sink(state, sink) do
    case Map.pop(state.sinks, sink) do
      {nil, _sinks} ->
        state

      {{_pid, mref}, sinks} ->
        Process.demonitor(mref, [:flush])
        %{state | sinks: sinks, sink_refs: Map.delete(state.sink_refs, mref)}
    end
  end

  # The hello's HTTP endpoint, with the token this start handed the host.
  defp endpoint(%{"http" => %{"port" => port, "protocols" => protocols}}, state)
       when is_integer(port) and port in 1..65_535 and is_list(protocols) do
    %{port: port, protocols: protocols, token: state.token, cert: state.tls && state.tls.der}
  end

  defp endpoint(_hello, _state), do: nil

  defp join_pool(%{pool: nil} = state), do: state

  defp join_pool(%{pool: pool} = state) do
    {:ok, _owner} =
      Registry.register(pool.registry, pool.key, {pool.index, pool.counters, state.http})

    {:pool, name} = pool.key
    :ok = Cluster.join(Map.get(pool, :scope), name, self())
    # Becoming ready counts as activity: the idle time runs from here.
    touch(pool)
    notify(pool, {:ready, state.catalogue})
    state
  end

  defp leave_pool(%{pool: nil} = state), do: state

  defp leave_pool(%{pool: pool} = state) do
    :ok = Registry.unregister(pool.registry, pool.key)
    {:pool, name} = pool.key
    :ok = Cluster.leave(Map.get(pool, :scope), name, self())
    state
  end

  defp track(%{pool: nil} = state), do: state

  defp track(%{pool: pool} = state) do
    in_flight = in_flight(state)
    :counters.add(pool.counters, pool.index, in_flight - state.tracked)
    touch(pool)
    busy(%{state | tracked: in_flight}, pool, in_flight)
  end

  # Reaching the pool's `grow_at` calls in flight: the manager starts one
  # more member when every ready one is as busy (`Pool.Manager`). Sent
  # once, then not again until the member has dropped to half of
  # `grow_at`, so one hovering at the threshold does not send one per call.
  # A pool that cannot grow has no `grow_at`.
  defp busy(state, %{grow_at: grow_at} = pool, in_flight) when is_integer(grow_at) do
    cond do
      state.busy_armed and in_flight >= grow_at ->
        notify(pool, :busy)
        %{state | busy_armed: false}

      not state.busy_armed and in_flight <= div(grow_at, 2) ->
        %{state | busy_armed: true}

      true ->
        state
    end
  end

  defp busy(state, _pool, _in_flight), do: state

  # The member's last activity (a call starting or ending, becoming ready), for the pool's
  # idle sweep (`Pool.Manager`). A pool started without `:last_use` has none.
  defp touch(%{last_use: last_use, index: index}),
    do: :atomics.put(last_use, index, System.monotonic_time(:millisecond))

  defp touch(_pool), do: :ok

  # Tells the pool's manager (`Pool.Manager`) what it waits on to answer
  # callers waiting for a start, and the catalogue it keeps while none runs.
  defp notify(%{manager: manager, index: index}, event) when is_pid(manager),
    do: send(manager, {:member, index, self(), event})

  defp notify(_pool, _event), do: :ok

  defp unready_error(:starting), do: :host_starting
  defp unready_error(:down), do: :host_restarting
  defp unready_error(:draining), do: :host_restarting
  defp unready_error(:unavailable), do: :host_unavailable

  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp signal(nil, _signal), do: :ok

  defp signal(os_pid, signal) do
    case System.cmd("kill", ["-#{signal}", Integer.to_string(os_pid)], stderr_to_stdout: true) do
      {_, 0} -> :ok
      # Already gone.
      {_output, _status} -> :ok
    end
  end

  defp exited_within?(os_pid, ms), do: exited_by?(os_pid, now() + ms)

  defp exited_by?(os_pid, deadline) do
    cond do
      not alive?(os_pid) ->
        true

      now() >= deadline ->
        false

      true ->
        Process.sleep(50)
        exited_by?(os_pid, deadline)
    end
  end

  defp alive?(os_pid) do
    match?({_, 0}, System.cmd("kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true))
  end

  defp now, do: System.monotonic_time(:millisecond)
end
