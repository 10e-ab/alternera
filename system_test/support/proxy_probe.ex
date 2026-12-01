defmodule AlterneraProxy.SystemTest.ProxyProbe do
  @moduledoc """
  Test-side wrapper around `AlterneraProxy.Testing.PipelineProbe` and
  `LoadTestProbe` on the running proxy node: memory, the held-bytes budget,
  the spool files a pipeline keeps on disk, and the test-mode-only levers
  (a smaller budget for one test, a forced sweep, killing the one body
  holder).

  Needs the proxy started as a named node (`--name alternera_proxy@127.0.0.1`,
  or `PROXY_NODE`) and, for the levers, `TEST_MODE_ENABLED=true`. When the
  node cannot be reached, `available?/0` says why and the large-body files
  skip the cases that need it.
  """

  import ExUnit.Assertions

  require Logger

  alias AlterneraProxy.SystemTest.Bootstrap

  @probe AlterneraProxy.Testing.PipelineProbe
  @load_probe AlterneraProxy.Testing.LoadTestProbe

  @doc "The proxy node the probe calls."
  def proxy_node do
    case System.get_env("PROXY_NODE") do
      nil -> :"alternera_proxy@127.0.0.1"
      value -> String.to_atom(value)
    end
  end

  @doc "`:ok`, or `{:skip, reason}` when the proxy node cannot be reached or lacks the probe."
  def available? do
    with :ok <- ensure_distributed(),
         true <- Node.connect(proxy_node()) || {:skip, "cannot connect to #{proxy_node()}"},
         {:module, _} <- rpc(:code, :ensure_loaded, [@probe]) do
      :ok
    else
      {:skip, _} = skip -> skip
      {:error, _} -> {:skip, "#{inspect(@probe)} is not loaded on #{proxy_node()} (older build?)"}
      other -> {:skip, "proxy probe unavailable: #{inspect(other)}"}
    end
  end

  @doc """
  The proxy's log directory (`logs/` under the proxy node's working
  directory): `error.log`, `debug.log` and the info log.
  """
  def log_dir, do: Path.join(rpc!(File, :cwd!, []), "logs")

  @doc "The size of `path` on the proxy node, 0 when it is missing."
  def file_size(path), do: rpc!(@probe, :file_size, [path])

  @doc "What `path` on the proxy node holds past `offset`."
  def read_from(path, offset), do: rpc!(@probe, :read_from, [path, offset])

  @doc """
  The directory the proxy spools `tenant_id`'s held bodies to today (the
  tenant's date directory in the body store), as the proxy node sees it:
  today is the proxy's, so a run across UTC midnight looks where the
  proxy writes.
  """
  def storage_dir(tenant_id) do
    AlterneraProxy.BodyStorage
    |> rpc!(:date_dir, [tenant_id, proxy_today()])
    |> Path.expand()
  end

  @doc "Today's UTC date on the proxy node."
  def proxy_today, do: rpc!(Date, :utc_today, [])

  @doc "Memory by class, from `LoadTestProbe.snapshot/1`."
  def memory, do: rpc!(@load_probe, :snapshot, [1]).memory

  @doc "The held-bytes budget: `%{limit_bytes, held_bytes, claims}`."
  def held_bytes, do: rpc!(@probe, :held_bytes, [])

  @doc "The spool files of `tenant_id`: `[%{path, bytes}]`."
  def spool_files(tenant_id), do: rpc!(@probe, :spool_files, [tenant_id])

  @doc """
  Runs `fun` with the held-bytes budget limited to `bytes`, putting the
  limit back afterwards whatever `fun` does.
  """
  def with_budget!(bytes, fun) do
    {:ok, before} = rpc!(@probe, :set_budget_limit, [bytes])

    try do
      fun.()
    after
      case rpc(@probe, :set_budget_limit, [before]) do
        {:ok, _} ->
          :ok

        other ->
          Logger.error("ProxyProbe: could not restore the held-bytes budget: #{inspect(other)}")
      end
    end
  end

  @doc "Runs the held-file sweep now for files older than `max_age_ms`."
  def force_held_sweep!(max_age_ms) do
    {:ok, stats} = rpc!(@probe, :sweep_held_files, [max_age_ms])
    stats
  end

  @doc "Kills the one process holding a body for the pipelines."
  def kill_body_holder! do
    case rpc!(@probe, :kill_body_holder, []) do
      {:ok, pid} -> pid
      {:error, reason} -> flunk("could not kill the body holder: #{inspect(reason)}")
    end
  end

  @doc "A reading to compare against later with `await_baseline!/2`."
  def baseline(tenant_id) do
    %{
      memory: memory(),
      held: held_bytes(),
      spool: MapSet.new(spool_files(tenant_id), & &1.path)
    }
  end

  @doc """
  Waits up to `:timeout_ms` (30 s) for the proxy to let go of what a test
  made it hold: no held bytes or claims, no spool file that was not there
  at `before`, and binary memory back within max(5 %, 32 MiB) of `before`.
  Fails naming whatever is still held.
  """
  def await_baseline!(before, tenant_id, opts \\ []) do
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout_ms, 30_000)
    await(before, tenant_id, deadline)
  end

  defp await(before, tenant_id, deadline) do
    held = held_bytes()
    new_files = Enum.reject(spool_files(tenant_id), &MapSet.member?(before.spool, &1.path))
    binary = memory().binary
    slack = max(div(before.memory.binary, 20), 32 * 1024 * 1024)

    settled? =
      held.held_bytes == 0 and held.claims == 0 and new_files == [] and
        binary <= before.memory.binary + slack

    cond do
      settled? ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("""
        the proxy did not return to baseline:
          held bytes #{held.held_bytes}, claims #{held.claims}
          new spool files #{inspect(Enum.map(new_files, & &1.path))}
          binary memory #{binary} (before #{before.memory.binary}, slack #{slack})
        """)

      true ->
        Process.sleep(250)
        await(before, tenant_id, deadline)
    end
  end

  @doc """
  Why the resource-package tests cannot run, for a module's `skip` tag: a
  reason when the proxy does not register the finance package (it is opt-in,
  in `config/plugins.exs`), nil when it does, or when the node cannot be
  reached or the call fails, in which case the tests run and find out over
  REST. It runs as the module loads, outside any test, so it never fails.
  """
  def finance_skip do
    with :ok <- available?(),
         nil <- rpc(AlterneraProxy.Resources.Registry, :get, ["finance.vat_code"]) do
      "the proxy does not register the finance resource package (config/plugins.exs)"
    else
      {:badrpc, reason} ->
        Logger.warning(
          "[ProxyProbe] could not ask the proxy for the finance package: #{inspect(reason)}"
        )

        nil

      _registered_or_unreachable ->
        nil
    end
  end

  @doc "Calls `module.function(args)` on the proxy node; fails the test on a bad RPC."
  def call!(module, function, args), do: rpc!(module, function, args)

  defp rpc!(module, function, args) do
    case rpc(module, function, args) do
      {:badrpc, reason} -> flunk("RPC #{inspect(module)}.#{function} failed: #{inspect(reason)}")
      result -> result
    end
  end

  defp rpc(module, function, args) do
    :ok = ensure_distributed()
    :rpc.call(proxy_node(), module, function, args, 15_000)
  end

  # The same distribution setup `RemoteTelemetry` uses.
  defp ensure_distributed do
    Bootstrap.start_distributed()
    if Node.alive?(), do: :ok, else: {:skip, "the test VM could not start distribution"}
  end
end
