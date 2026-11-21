defmodule AlterneraProxy.Testing.TestMatcherLoadingSlotTest do
  @moduledoc """
  The test-list cache's loading slot (`TestMatcher`, a `SingleFlight`
  claim): a claimer killed while it reads the list leaves its slot behind,
  since its `after` does not run. The next request takes the slot over,
  loads the list and caches it, instead of waiting out the 500 ms and
  reading the list uncached.

  async: false — the test-list cache is a global ETS table.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.TestMatcher

  @table :test_list_cache

  defp request,
    do: %{
      method: "GET",
      host: "slot.example.com",
      path: "/x",
      url: "http://slot.example.com/x",
      headers: %{}
    }

  defp dead_pid do
    pid = spawn(fn -> :ok end)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    pid
  end

  defp claim_row(tenant_id, owner),
    do: {{:loading, tenant_id}, owner, System.monotonic_time(:millisecond), make_ref()}

  defp match_timed(tenant_id) do
    {us, _} = :timer.tc(fn -> TestMatcher.find_matching_test_with_mode(request(), tenant_id) end)
    div(us, 1000)
  end

  setup do
    tenant = create_tenant()
    :ok = TestMatcher.invalidate_for_tenant(tenant.id)
    on_exit(fn -> :ets.delete(@table, {:loading, tenant.id}) end)
    %{tenant_id: tenant.id}
  end

  test "a dead claimer's slot is freed, and the list is loaded and cached", %{
    tenant_id: tenant_id
  } do
    :ets.insert(@table, claim_row(tenant_id, dead_pid()))

    assert match_timed(tenant_id) < 400
    assert :ets.lookup(@table, {:loading, tenant_id}) == []
    assert [{^tenant_id, tests, _index}] = :ets.lookup(@table, tenant_id)
    assert is_list(tests)
  end

  test "a slot of an older shape, left over from a hot reload, is freed", %{
    tenant_id: tenant_id
  } do
    :ets.insert(@table, {{:loading, tenant_id}, true})

    assert match_timed(tenant_id) < 400
    assert :ets.lookup(@table, {:loading, tenant_id}) == []
    assert [{^tenant_id, _tests, _index}] = :ets.lookup(@table, tenant_id)
  end

  test "a live claimer is waited for, not displaced", %{tenant_id: tenant_id} do
    claimer = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(claimer, :kill) end)
    row = claim_row(tenant_id, claimer)
    :ets.insert(@table, row)

    # Nobody fills the cache, so the waiter gives up after its 500 ms and
    # loads the list itself, caching it for the next request.
    assert match_timed(tenant_id) >= 500
    assert :ets.lookup(@table, {:loading, tenant_id}) == [row]
    assert [{^tenant_id, _tests, _index}] = :ets.lookup(@table, tenant_id)
  end
end
