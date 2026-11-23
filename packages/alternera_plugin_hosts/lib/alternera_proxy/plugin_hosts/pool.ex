defmodule AlterneraProxy.PluginHosts.Pool do
  @moduledoc """
  One plugin host served by several processes: `PluginHosts.Host` members,
  each with its own OS process started from the same spec. Calls spread
  over them, a crash takes down only the calls in flight on one member, and
  `rolling_restart/2` replaces them one at a time while the others serve.

  The pool is a supervisor of a `DynamicSupervisor`, which runs the
  members, and a `Pool.Manager`, which decides how many run: `:min` at
  boot, never more than `:max`, each in a slot (`Pool.Manager`), starts
  one more when every ready member has `:grow_at` calls in flight, and
  stops a member beyond `:min` that has been idle for `:idle_ms`. Should
  the manager stop, the pool restarts everything (`:one_for_all`), since
  only the manager knows the slots.

  ## Picking a member

  A member is in the pool's registry (duplicate keys, `{:pool, name}`) only
  while it is ready, and keeps its number of calls in flight in a
  `:counters` array shared by the pool. `call/4` reads both, with no message
  to any member: of two ready members picked at random it takes the one
  with fewer calls in flight ("power of two choices"), which spreads load
  nearly as well as asking every member and costs two counter reads.

  ## Failing over

  A call that a member refused before sending it (`Host.not_sent?/1`:
  starting, restarting, busy, unavailable, gone) goes to another ready
  member, each member tried at most once, within the call's deadline. A
  call that was sent and then lost (`:host_down`, `:timeout`) is never
  repeated: its operation may have had effects. With no ready member the
  call fails with `:no_ready_host`.

  ## Starting on demand

  A call, a `checkout/2` or a `ready_member/2` that finds no ready member
  at all waits for one within its deadline (`Pool.Manager.await_ready/2`),
  which starts a member when none is running: so a pool of `min: 0` runs
  nothing until it is called. It waits only while a member starts (or
  drains for a restart, or is being retired idle) or none runs; members
  all down between crashes or
  `:unavailable` answer at once, so a host in an outage fails fast. The
  wait ends at the deadline, or when every member has become
  `:unavailable`; the call then fails with `:no_ready_host`, never sent. A
  call whose ready members all refused it because they were stopping (a
  member retired idle, or draining for a restart, between the caller's
  lookup and its call) waits again, as if it had found none, at most twice
  within its deadline; one whose members refused it for another reason
  (busy, unavailable) fails at once.

  ## Definitions

  A call with `:definition` (`PluginHosts.Definition`) names its hash. A
  member that answers `unknown_definition` is sent the document
  (`Host.define/3`) and called again, once, within the same deadline; a
  document the member refuses is that refusal.
  """

  use Supervisor

  require Logger

  alias AlterneraProxy.PluginHosts.Definition
  alias AlterneraProxy.PluginHosts.Host
  alias AlterneraProxy.PluginHosts.Pool.Manager

  @registry AlterneraProxy.PluginHosts.PoolRegistry

  # What a member answers while it stops (drains for a retirement or a
  # restart, or has gone): a caller whose members all refused so waits for
  # another, at most this many times, within its deadline.
  @stopping [:host_restarting, :host_gone]
  @rewaits 2

  @doc """
  Starts a pool. Options: `:name` (the pool's name: the key calls use, any
  term), `:label` (what logs and member names call it, default `:name`
  when that is a string, else its `inspect`),
  `:min` (members started at boot, default 1; 0 starts none) and `:max`
  (most members, default 4; an `ArgumentError` unless `0 <= min <= max`
  and `max >= 1`), `:spec` (`t:Host.spec/0`; each member's log file gets its
  slot, `host.log` → `host-1.log`), `:registry` (a registry
  with duplicate keys, default `#{inspect(@registry)}`), `:supervisor_name`,
  `:scope` (the `:pg` scope the manager announces the host and its
  outages in and each ready member joins, `PluginHosts.Cluster`; none by
  default), `:idle_ms` (how long a member beyond `:min` may go without a
  call before it is stopped, default 600000), `:grow_at` (the calls in
  flight on every ready member at which one more starts, default 8) and
  the `Host` tunables, passed to every member.
  """
  def start_link(opts) do
    case Keyword.fetch(opts, :supervisor_name) do
      {:ok, server} -> Supervisor.start_link(__MODULE__, opts, name: server)
      :error -> Supervisor.start_link(__MODULE__, opts)
    end
  end

  def child_spec(opts) do
    %{
      id: {__MODULE__, Keyword.fetch!(opts, :name)},
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    label = Keyword.get_lazy(opts, :label, fn -> label(name) end)
    min = Keyword.get(opts, :min, 1)
    max = Keyword.get(opts, :max, 4)

    unless is_integer(min) and is_integer(max) and min >= 0 and max >= 1 and min <= max do
      raise ArgumentError,
            "plugin host pool #{inspect(name)}: min #{inspect(min)} and max " <>
              "#{inspect(max)} must be integers with 0 <= min <= max and max >= 1"
    end

    spec = Keyword.fetch!(opts, :spec)
    registry = Keyword.get(opts, :registry, @registry)
    counters = :counters.new(max, [:write_concurrency])
    last_use = :atomics.new(max, signed: true)
    scope = Keyword.get(opts, :scope)
    idle_ms = Keyword.get(opts, :idle_ms, 600_000)

    grow_at = Keyword.get(opts, :grow_at, 8)

    for {key, value} <- [idle_ms: idle_ms, grow_at: grow_at],
        not (is_integer(value) and value > 0) do
      raise ArgumentError,
            "plugin host pool #{inspect(name)}: #{key} #{inspect(value)} must be a positive integer"
    end

    host_opts =
      Keyword.drop(opts, [
        :name,
        :label,
        :min,
        :max,
        :spec,
        :registry,
        :supervisor_name,
        :scope,
        :idle_ms,
        :grow_at
      ])

    member = fn slot, manager ->
      pool = %{
        registry: registry,
        key: {:pool, name},
        index: slot,
        counters: counters,
        last_use: last_use,
        scope: scope,
        manager: manager,
        # A pool that cannot grow needs no :busy from its members.
        grow_at: if(max > min, do: grow_at)
      }

      {Host, host_opts ++ [name: "#{label}/#{slot}", spec: member_spec(spec, slot), pool: pool]}
    end

    children = [
      %{
        id: :members,
        start: {DynamicSupervisor, :start_link, [[strategy: :one_for_one]]},
        type: :supervisor
      },
      {Manager,
       pool_sup: self(),
       name: name,
       label: label,
       min: min,
       max: max,
       idle_ms: idle_ms,
       grow_at: grow_at,
       member: member,
       counters: counters,
       registry: registry,
       last_use: last_use,
       scope: scope}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end

  defp label(name) when is_binary(name), do: name
  defp label(name), do: inspect(name)

  # What the pool's log lines call it: the label its manager registered
  # under (`:label`), or the name when no manager is up.
  defp label_of(name, registry) do
    case Registry.lookup(registry, {:manager, name}) do
      [{_manager, label} | _] when is_binary(label) -> label
      _none -> label(name)
    end
  end

  defp member_spec(spec, index) do
    log_path = spec.log_path
    ext = Path.extname(log_path)
    %{spec | log_path: Path.rootname(log_path) <> "-#{index}" <> ext}
  end

  ## Calls

  @doc """
  Calls `op` on a ready member of pool `name` (see `Host.call/4`; options
  `:deadline_ms`, `:registry` and `:definition`, a `PluginHosts.Definition`
  the operation is in). Returns what the member returned, or `{:error,
  :no_ready_host}`. With no ready member it waits for one to start
  (see "Starting on demand"), within the deadline.
  """
  @spec call(term(), String.t(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def call(name, op, input, opts \\ []) do
    registry = Keyword.get(opts, :registry, @registry)
    deadline = now() + Keyword.get(opts, :deadline_ms, 5_000)

    opts =
      case Keyword.get(opts, :definition) do
        %Definition{hash: hash} ->
          Keyword.update(opts, :extras, %{"definition" => hash}, &Map.put(&1, "definition", hash))

        nil ->
          opts
      end

    call_within(name, registry, {op, input, opts}, deadline, @rewaits)
  end

  defp call_within(name, registry, {op, input, opts} = call, deadline, rewaits) do
    case await_members(name, registry, deadline) do
      {:ok, members} ->
        case attempt(members, name, op, input, opts, deadline, nil) do
          {:refused, reason} when reason in @stopping and rewaits > 0 ->
            Logger.info(
              "Plugin host pool #{label_of(name, registry)}: every member #{op} found was stopping " <>
                "(#{inspect(reason)}); waiting for another"
            )

            call_within(name, registry, call, deadline, rewaits - 1)

          {:refused, reason} ->
            no_member(name, registry, op, reason)

          reply ->
            reply
        end

      {:error, reason} ->
        no_member(name, registry, op, reason)
    end
  end

  defp no_member(name, registry, op, last) do
    Logger.warning(
      "Plugin host pool #{label_of(name, registry)}: no ready member for #{op}" <>
        if(last, do: " (last refusal: #{inspect(last)})", else: "")
    )

    {:error, :no_ready_host}
  end

  # The ready members, or, when there are none, the ones there are once a
  # member is ready (`Pool.Manager.await_ready/2`), before `deadline`.
  defp await_members(name, registry, deadline) do
    case Registry.lookup(registry, {:pool, name}) do
      [] ->
        with :ok <- timed_wait(fn -> await_ready(name, registry, deadline - now()) end),
             [_ | _] = members <- Registry.lookup(registry, {:pool, name}) do
          {:ok, members}
        else
          # Ready, then gone again before the lookup: none to call.
          [] -> {:error, :no_ready_host}
          {:error, _reason} = error -> error
        end

      members ->
        {:ok, members}
    end
  end

  @waited {__MODULE__, :waited_us}

  @doc """
  The microseconds this process spent waiting for a pool's member to be
  ready since the last take, 0 when it did not wait, and starts again. A
  step reads it to leave the wait out of the time the host worked
  (`PluginHosts.Step`): waiting for a member to start is no work of the
  host's.
  """
  @spec take_waited_us() :: non_neg_integer()
  def take_waited_us, do: Process.delete(@waited) || 0

  defp timed_wait(fun) do
    started = System.monotonic_time(:microsecond)
    result = fun.()
    waited = System.monotonic_time(:microsecond) - started
    Process.put(@waited, (Process.get(@waited) || 0) + waited)
    result
  end

  defp await_ready(_name, _registry, left) when left <= 0, do: {:error, :timeout}

  # Right after the pool restarted, the registry may still hold the
  # manager that stopped beside the new one.
  defp await_ready(name, registry, left) do
    case Enum.find(Registry.lookup(registry, {:manager, name}), &Process.alive?(elem(&1, 0))) do
      {manager, _value} -> Manager.await_ready(manager, left)
      nil -> {:error, :no_pool}
    end
  catch
    # The pool restarting or gone, or the manager slower than the deadline.
    :exit, reason ->
      Logger.warning(
        "Plugin host pool #{label_of(name, registry)}: waiting for a member failed: #{inspect(reason)}"
      )

      {:error, :no_pool}
  end

  @doc """
  A ready member of pool `name`, picked as `call/4` picks one, waiting for
  one to start when none is ready (see "Starting on demand"), and what is
  left of the deadline: `{:ok, pid, left_ms}`, or `{:error, :not_ready}`
  (none in time, or the deadline spent) or `{:error, :host_unavailable}`
  (none could start). Options: `:registry`, `:deadline_ms` (default 5000).
  """
  @spec ready_member(term(), keyword()) ::
          {:ok, pid(), pos_integer()} | {:error, :not_ready | :host_unavailable}
  def ready_member(name, opts \\ []) do
    registry = Keyword.get(opts, :registry, @registry)
    deadline = now() + Keyword.get(opts, :deadline_ms, 5_000)

    case await_members(name, registry, deadline) do
      {:ok, members} ->
        {pid, _value} = pick(members)

        case deadline - now() do
          left when left > 0 -> {:ok, pid, left}
          _spent -> {:error, :not_ready}
        end

      {:error, :host_unavailable} = error ->
        error

      {:error, reason} ->
        Logger.warning(
          "Plugin host pool #{label_of(name, registry)}: no ready member in time: #{inspect(reason)}"
        )

        {:error, :not_ready}
    end
  end

  # `{:refused, last}` once every member refused the call unsent.
  defp attempt([], _name, _op, _input, _opts, _deadline, last), do: {:refused, last}

  defp attempt(members, name, op, input, opts, deadline, _last) do
    left = deadline - now()

    if left <= 0 do
      {:error, :timeout}
    else
      {pid, _value} = member = pick(members)

      case call_member(pid, op, input, Keyword.put(opts, :deadline_ms, left), deadline) do
        {:error, reason} = error ->
          if Host.not_sent?(reason),
            do: attempt(List.delete(members, member), name, op, input, opts, deadline, reason),
            else: error

        reply ->
          reply
      end
    end
  end

  defp call_member(pid, op, input, opts, deadline) do
    case Host.call(pid, op, input, opts) do
      {:error, reason} = error ->
        with true <- Definition.unknown?(reason),
             %Definition{} = definition <- Keyword.get(opts, :definition),
             left when left > 0 <- deadline - now(),
             {:ok, _defined} <-
               Host.define(pid, Definition.frame(definition),
                 deadline_ms: left,
                 codec: Keyword.get(opts, :codec, :json)
               ),
             left when left > 0 <- deadline - now() do
          Host.call(pid, op, input, Keyword.put(opts, :deadline_ms, left))
        else
          {:error, define_error} ->
            # The host scrubs its refusal; this is the proxy's own guard.
            define_error = Definition.scrub(define_error, Keyword.get(opts, :definition))

            Logger.warning(
              "Plugin host: defining #{op}'s document failed: #{inspect(define_error)}"
            )

            {:error, define_error}

          left when is_integer(left) ->
            {:error, :timeout}

          _not_a_definition ->
            error
        end

      reply ->
        reply
    end
  end

  @doc """
  A ready member of pool `name` that serves calls over HTTP, picked as
  `call/4` picks one and counting the caller's call until `checkin/1`:
  `{:ok, %{pid, ref, port, protocols, token, cert, left_ms}}` (`left_ms`
  what is left of the deadline after any wait), or `{:error,
  :no_ready_host}` (no ready member has an HTTP endpoint). A member that
  stopped being ready since its registration is passed over. With no
  ready member it waits for one to start (see "Starting on demand").
  Options: `:registry`, `:deadline_ms` (how long it may wait, default
  5000).
  """
  @spec checkout(term(), keyword()) :: {:ok, map()} | {:error, :no_ready_host}
  def checkout(name, opts \\ []) do
    registry = Keyword.get(opts, :registry, @registry)
    deadline = now() + Keyword.get(opts, :deadline_ms, 5_000)
    checkout_within(name, registry, deadline, @rewaits)
  end

  defp checkout_within(name, registry, deadline, rewaits) do
    members =
      case await_members(name, registry, deadline) do
        {:ok, members} ->
          for {_pid, {_index, _counters, %{}}} = member <- members, do: member

        {:error, reason} ->
          Logger.warning(
            "Plugin host pool #{label_of(name, registry)}: no member got ready for an HTTP call: " <>
              inspect(reason)
          )

          []
      end

    case claim(members, {name, registry}, nil) do
      {:ok, member} ->
        {:ok, Map.put(member, :left_ms, max(deadline - now(), 1))}

      {:refused, reason} when reason in @stopping and rewaits > 0 ->
        Logger.info(
          "Plugin host pool #{label_of(name, registry)}: every member an HTTP call found was stopping " <>
            "(#{inspect(reason)}); waiting for another"
        )

        checkout_within(name, registry, deadline, rewaits - 1)

      {:refused, _reason} ->
        Logger.warning(
          "Plugin host pool #{label_of(name, registry)}: no ready member serves HTTP"
        )

        {:error, :no_ready_host}
    end
  end

  defp claim([], _pool, last), do: {:refused, last}

  defp claim(members, {name, registry} = pool, _last) do
    {pid, {_index, _counters, endpoint}} = member = pick(members)

    case Host.begin_http(pid) do
      {:ok, ref} ->
        {:ok, Map.merge(endpoint, %{pid: pid, ref: ref})}

      {:error, reason} ->
        Logger.warning(
          "Plugin host pool #{label_of(name, registry)}: member refused: #{inspect(reason)}"
        )

        claim(List.delete(members, member), pool, reason)
    end
  end

  @doc "Ends a call over HTTP that `checkout/2` began."
  @spec checkin(map()) :: :ok
  def checkin(%{pid: pid, ref: ref}), do: Host.end_http(pid, ref)

  @doc """
  Whether a ready member of pool `name` listens on `port` over HTTP.
  Option: `:registry`.
  """
  @spec listening?(term(), :inet.port_number(), keyword()) :: boolean()
  def listening?(name, port, opts \\ []) do
    registry = Keyword.get(opts, :registry, @registry)

    Enum.any?(
      Registry.lookup(registry, {:pool, name}),
      &match?({_pid, {_i, _c, %{port: ^port}}}, &1)
    )
  end

  # Two at random, the less loaded of the two. Each member registers
  @doc "The certificates of host `name`'s ready TLS members, as DER."
  @spec certs(String.t(), keyword()) :: [binary()]
  def certs(name, opts \\ []) do
    registry = Keyword.get(opts, :registry, @registry)

    for {_pid, {_index, _counters, %{cert: cert}}} <- Registry.lookup(registry, {:pool, name}),
        is_binary(cert),
        do: cert
  end

  # `{index, counters, endpoint}`; the counters are the pool's, shared by all.
  defp pick([member]), do: member

  defp pick(members) do
    [a, b] = Enum.take_random(members, 2)
    if in_flight(a) <= in_flight(b), do: a, else: b
  end

  defp in_flight({_pid, {index, counters, _endpoint}}), do: :counters.get(counters, index)

  ## Administration

  @doc "Every running member's `Host.status/1`, by slot; none for a pool that runs none."
  def status(pool), do: Enum.map(members(pool), &Host.status/1)

  @doc """
  The last catalogue a member of the pool had, or nil before any was
  ready (`Pool.Manager.catalogue/1`): what the pool serves, without
  starting a member.
  """
  def catalogue(pool), do: Manager.catalogue(manager(pool))

  @doc """
  The pool as a whole: `%{running, min, max, idle_ms, grow_at, waiting,
  catalogue, members}` (`Pool.Manager.summary/1`), each
  member its `Host.status/1` with its `slot` and `idle_ms`, the time since
  its last call started or ended.
  """
  def summary(pool) do
    summary = Manager.summary(manager(pool))

    members =
      for %{pid: pid, slot: slot, idle_ms: idle_ms} <- summary.members,
          %{} = status <- [member_status(pid)],
          do: Map.merge(status, %{slot: slot, idle_ms: idle_ms})

    %{summary | members: members}
  end

  # A member that stopped since the manager answered is left out.
  defp member_status(pid) do
    Host.status(pid)
  catch
    :exit, _reason -> nil
  end

  @doc """
  Restarts the members one at a time, each drained first, waiting for each
  to be ready again (with a new OS process) before the next. The others
  serve meanwhile. A member that is not ready (starting, waiting to
  start again, draining) is passed over: its next process starts anew. A lone member would leave none to serve, so when `max`
  allows the pool first starts one more (`Pool.Manager.add/1`), waits for
  it to be ready, and stops it (`Host.retire/1`) once the restart is done.
  Option: `:timeout_ms` per member (default 120000).
  """
  def rolling_restart(pool, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, 120_000)
    members = members(pool)
    extra = surge(pool, members, timeout)
    result = restart_each(members, timeout)
    if extra, do: retire_extra(extra)
    result
  end

  # The idle sweep may have stopped it already.
  defp retire_extra(extra) do
    Host.retire(extra)
  catch
    :exit, reason ->
      Logger.info(
        "Plugin host pool: the member started for a restart is gone: #{inspect(reason)}"
      )
  end

  defp surge(pool, [_lone], timeout) do
    case Manager.add(manager(pool)) do
      {:ok, extra} ->
        case await_replaced(extra, nil, now() + timeout) do
          :ok ->
            extra

          error ->
            Logger.error(
              "Plugin host pool: the member started to serve during a restart " <>
                "never got ready (#{inspect(error)}); restarting without it"
            )

            retire_extra(extra)
            nil
        end

      {:error, :full} ->
        nil

      {:error, reason} ->
        Logger.error(
          "Plugin host pool: starting a member to serve during a restart failed: " <>
            inspect(reason)
        )

        nil
    end
  end

  defp surge(_pool, _members, _timeout), do: nil

  # A member the idle sweep stopped meanwhile (`Pool.Manager`) has nothing
  # left to restart and is passed over.
  defp restart_each(members, timeout) do
    Enum.reduce_while(members, :ok, fn member, :ok ->
      case restart_one(member, timeout) do
        :ok ->
          {:cont, :ok}

        {:gone, reason} ->
          Logger.info(
            "Plugin host pool: rolling restart passed over a member that stopped: " <>
              inspect(reason)
          )

          {:cont, :ok}

        {:not_ready, {name, status}} ->
          Logger.info(
            "Plugin host pool: rolling restart passed over #{name}, #{status}: " <>
              "its next process starts anew"
          )

          {:cont, :ok}

        {:error, {name, error}} = halted ->
          Logger.error("Plugin host pool: rolling restart stopped at #{name}: #{inspect(error)}")
          {:halt, halted}
      end
    end)
  end

  defp restart_one(member, timeout) do
    %{name: name, os_pid: old_pid} = Host.status(member)

    case Host.restart(member) do
      :ok ->
        case await_replaced(member, old_pid, now() + timeout) do
          :ok -> :ok
          error -> {:error, {name, error}}
        end

      # Starting, waiting to, or draining already: its next process starts
      # from what is there now, so there is nothing to restart, and halting
      # here would leave the members after it as they were.
      {:error, status} when status in [:starting, :down, :unavailable, :draining] ->
        {:not_ready, {name, status}}

      error ->
        {:error, {name, error}}
    end
  catch
    :exit, {reason, _call} = exit when reason in [:noproc, :normal, :shutdown] -> {:gone, exit}
    :exit, reason -> {:error, {member, {:exit, reason}}}
  end

  @doc """
  Has every member read its operations again in place (`Host.reload/1`),
  one at a time: `{:ok, catalogue}`, the last member's, or the first
  member's error, the members after it left as they were. With none
  running it starts none, and answers the last catalogue (`catalogue/1`;
  `[]` before any member was ready): the next member reads the files as
  it starts.
  """
  @spec reload(Supervisor.supervisor()) :: {:ok, [map()]} | {:error, term()}
  def reload(pool) do
    Enum.reduce_while(members(pool), {:ok, catalogue(pool) || []}, fn member, _acc ->
      case Host.reload(member) do
        {:ok, _ops} = ok ->
          {:cont, ok}

        {:error, reason} = error ->
          Logger.error("Plugin host pool: reload stopped at a member: #{inspect(reason)}")
          {:halt, error}
      end
    end)
  end

  defp await_replaced(member, old_pid, deadline) do
    case Host.status(member) do
      %{status: :ready, os_pid: pid} when pid != old_pid ->
        :ok

      %{status: status} ->
        if now() >= deadline do
          {:not_ready, status}
        else
          Process.sleep(50)
          await_replaced(member, old_pid, deadline)
        end
    end
  end

  @doc "The running members' pids, by slot."
  def members(pool), do: Manager.members(manager(pool))

  defp manager(pool) do
    {_id, manager, _type, _modules} =
      pool |> Supervisor.which_children() |> List.keyfind(:manager, 0)

    manager
  end

  defp now, do: System.monotonic_time(:millisecond)
end
