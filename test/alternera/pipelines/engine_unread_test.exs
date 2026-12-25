defmodule Alternera.Pipelines.EngineUnreadTest do
  @moduledoc """
  With the database away a read of a tenant's pipelines waits out the
  pool's queue, and a request looks its tenant's list up more than once:
  each lookup reading again made a request on a cold cache take 24-30 s.
  A read with a list served before behind it is given up after the time a
  request waits for another's build, and after a failed read the list last
  served answers without reading again until the retry.

  A read is made slow by a telemetry handler that sleeps in the process
  that queried, the time a pool's queue holds a request.
  """
  # async: false — the tests hold a read for seconds on the node's shared
  # `:pipelines_cache`, which an async module clears whole
  # (`Pipelines.Cache.clear(:all)` in `EngineListCacheTest`), dropping the
  # list last served under them.
  use Alternera.DataCase, async: false

  import Alternera.PipelineFactory
  import Alternera.TestHelpers, only: [create_tenant: 0]
  import ExUnit.CaptureLog

  alias Alternera.Pipelines.Cache
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.ReadFailures

  # The time box is the wait for another's build, 2 000 ms: shorter here,
  # still long enough for a read that is not held to finish on a loaded
  # machine, so a test that is held waits out half a second, not two.
  @fill_wait_ms 500

  setup do
    Alternera.ScopedEnv.put_test_override(:pipelines_fill_wait_ms, @fill_wait_ms)

    tenant_id = create_tenant().id

    insert_pipeline(%{
      tenant_id: tenant_id,
      name: "Served",
      host_pattern: "served.example.com",
      enabled: true
    })

    Cache.clear(tenant_id)
    assert ["Served"] == names(tenant_id)
    # Saves clear the list but keep the one last served to fall back on.
    Cache.clear(tenant_id)

    on_exit(fn -> Engine.erase_pipelines(tenant_id) end)
    %{tenant_id: tenant_id}
  end

  test "a read slower than the time box is given up for the list last served", ctx do
    {micros, served} = slow_reads(fn -> :timer.tc(fn -> names(ctx.tenant_id) end) end)

    assert served == ["Served"]
    assert micros < 2_900_000
    assert [{_key, _retry_at}] = :ets.lookup(:pipelines_cache, unread_key(ctx))
  end

  test "after a failed read the list last served answers without reading until the retry",
       ctx do
    slow_reads(fn -> names(ctx.tenant_id) end)

    assert {["Served"], 0} = counting_queries(fn -> names(ctx.tenant_id) end)

    # Past the retry the next miss reads again, and a read that succeeds
    # drops the mark.
    :ets.insert(:pipelines_cache, {unread_key(ctx), System.monotonic_time(:millisecond) - 1})
    assert {["Served"], queries} = counting_queries(fn -> names(ctx.tenant_id) end)
    assert queries > 0
    assert :ets.lookup(:pipelines_cache, unread_key(ctx)) == []
  end

  test "a save's clear drops the mark: the next miss reads", ctx do
    # The mark a failed read leaves (the first test proves a slow read sets
    # it), set directly: the clear is what this test is about.
    retry_at = System.monotonic_time(:millisecond) + 60_000
    :ets.insert(:pipelines_cache, {unread_key(ctx), retry_at})

    Cache.clear(ctx.tenant_id)
    assert :ets.lookup(:pipelines_cache, unread_key(ctx)) == []
  end

  # A step whose read fails (an API definition, a registry schema) is
  # prepared as unavailable, as one that names something that does not
  # exist. Kept, the list failed every request through the step until the
  # next save. The failed read is stood in for by a note made during the
  # reads of the preparation (`Pipelines.ReadFailures`), where the reads
  # themselves note it.
  test "a list prepared on a read that failed is not kept", ctx do
    insert_pipeline(%{
      tenant_id: ctx.tenant_id,
      name: "Added",
      host_pattern: "added.example.com",
      enabled: true
    })

    Cache.clear(ctx.tenant_id)

    served = failing_reads(fn -> names(ctx.tenant_id) end)

    assert served == ["Served"]
    assert [{_key, _retry_at}] = :ets.lookup(:pipelines_cache, unread_key(ctx))

    # Past the retry a read that succeeds is kept.
    :ets.insert(:pipelines_cache, {unread_key(ctx), System.monotonic_time(:millisecond) - 1})
    assert Enum.sort(names(ctx.tenant_id)) == ["Added", "Served"]
    assert :ets.lookup(:pipelines_cache, unread_key(ctx)) == []
  end

  # A read that fails every time is not a database that is away: the list
  # is kept in the end, or the tenant's saves would never be served.
  test "a list is kept once its reads have failed more than three times in a row", ctx do
    insert_pipeline(%{
      tenant_id: ctx.tenant_id,
      name: "Added",
      host_pattern: "added.example.com",
      enabled: true
    })

    Cache.clear(ctx.tenant_id)

    for _try <- 1..3 do
      assert failing_reads(fn -> names(ctx.tenant_id) end) == ["Served"]
      :ets.insert(:pipelines_cache, {unread_key(ctx), System.monotonic_time(:millisecond) - 1})
    end

    assert Enum.sort(failing_reads(fn -> names(ctx.tenant_id) end)) == ["Added", "Served"]
    assert :ets.lookup(:pipelines_cache, unread_key(ctx)) == []
  end

  defp names(tenant_id), do: Enum.map(Engine.tenant_pipelines(tenant_id), & &1.name)

  # Runs `fun` with every query of this test's processes noted as a read
  # that failed; outside a preparation the note does nothing.
  defp failing_reads(fun) do
    test_pid = self()

    with_handler(
      fn ->
        if self() == test_pid or test_pid in Process.get(:"$callers", []),
          do: ReadFailures.note("a test read", :down)
      end,
      fun
    )
  end

  defp unread_key(ctx), do: {ctx.tenant_id, :pipelines_unread}

  # Runs `fun` with every query made by this test's processes held for
  # three seconds, past the time box.
  defp slow_reads(fun) do
    test_pid = self()

    with_handler(
      fn ->
        if self() == test_pid or test_pid in Process.get(:"$callers", []),
          do: Process.sleep(3_000)
      end,
      fn ->
        {result, _log} = with_log(fun)
        result
      end
    )
  end

  # The queries `fun` makes, in this process and in tasks it starts.
  defp counting_queries(fun) do
    test_pid = self()
    counter = :counters.new(1, [])

    with_handler(
      fn ->
        if self() == test_pid or test_pid in Process.get(:"$callers", []),
          do: :counters.add(counter, 1, 1)
      end,
      fn -> {fun.(), :counters.get(counter, 1)} end
    )
  end

  defp with_handler(on_query, fun) do
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:alternera, :repo, :query],
      fn _event, _measurements, _metadata, _config -> on_query.() end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end
  end
end
