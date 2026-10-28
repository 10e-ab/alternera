defmodule AlterneraProxy.Testing.BulkActionCacheInvalidationTest do
  @moduledoc """
  The matcher caches are per-node ETS, invalidated by the Test write hooks.
  Those hooks used to read `record.tenant_id` — and the records that reach a
  bulk action come from a list view whose narrow `select` leaves that field
  `%Ash.NotLoaded{}`. Every hook then invalidated nothing, silently, and the
  proxy kept serving a snapshot the database no longer agreed with: disabled
  mocks answering, re-enabled ones invisible, deleted ones still served.

  The hooks now take the tenant from the CHANGESET, which Ash guarantees on
  single and bulk paths alike, so what the caller selected no longer matters.
  """

  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.{Test, TestMatcher}

  setup do
    tenant = create_tenant()
    on_exit(fn -> TestMatcher.invalidate_for_tenant(tenant.id) end)
    {:ok, tenant: tenant}
  end

  defp create_mock(tenant, name) do
    Test
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: name,
      type: :mock,
      enabled: true,
      priority: 100,
      status_code: 200,
      response_text_body: "{}",
      conditions: %{
        "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
        "1" => %{
          "type" => "url",
          "operator" => "equals_without_query",
          "pattern" => "https://bulk.example.com/thing"
        }
      }
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp request(tenant) do
    %{
      method: "GET",
      url: "https://bulk.example.com/thing",
      headers: %{},
      host: "bulk.example.com",
      path: "/thing",
      query_string: nil,
      query_params: %{},
      scheme: "https",
      port: 443,
      client_ip: "127.0.0.1",
      tenant_id: tenant.id,
      body: ""
    }
  end

  # The shape a list view loads: display fields only, no :tenant_id.
  defp narrow_records(tenant) do
    Test
    |> Ash.Query.select([:id, :name, :enabled, :type, :priority])
    |> Ash.read!(authorize?: false, tenant: tenant.id)
  end

  defp cached?(tenant), do: :ets.lookup(:test_list_cache, tenant.id) != []

  defp warm_cache(tenant) do
    assert {:ok, _, _} = TestMatcher.find_matching_test(request(tenant), tenant.id)
    assert cached?(tenant)
  end

  defp bulk_disable(records, tenant, opts \\ []) do
    Ash.bulk_update(
      records,
      :update,
      %{enabled: false},
      [
        authorize?: false,
        tenant: tenant.id,
        strategy: :stream,
        return_records?: false,
        return_errors?: true
      ] ++ opts
    )
  end

  test "a bulk disable over narrowly-loaded records invalidates the matcher", %{tenant: tenant} do
    create_mock(tenant, "narrow disable")
    warm_cache(tenant)

    narrow = narrow_records(tenant)
    assert %Ash.NotLoaded{} = hd(narrow).tenant_id

    bulk_disable(narrow, tenant)

    refute cached?(tenant), "the hook must invalidate from the changeset's tenant"
    assert {:error, _} = TestMatcher.find_matching_test(request(tenant), tenant.id)
  end

  test "a bulk delete over narrowly-loaded records invalidates the matcher", %{tenant: tenant} do
    create_mock(tenant, "narrow delete")
    warm_cache(tenant)

    Ash.bulk_destroy(narrow_records(tenant), :destroy, %{},
      authorize?: false,
      tenant: tenant.id,
      strategy: :stream,
      return_errors?: true
    )

    refute cached?(tenant)
    assert {:error, _} = TestMatcher.find_matching_test(request(tenant), tenant.id)
  end

  test "`matcher_refresh: :deferred` makes the hooks leave the caches to the caller",
       %{tenant: tenant} do
    # The tree view's bulk path refreshes ONCE after the batch; per-record
    # refreshes there would cost a full-tenant read plus a tenant UPDATE per
    # row. This pins that the context flag is honoured — and therefore that
    # the bulk path's own refresh is load-bearing, not redundant.
    create_mock(tenant, "deferred")
    warm_cache(tenant)

    bulk_disable(narrow_records(tenant), tenant, context: %{matcher_refresh: :deferred})

    assert cached?(tenant), "with the refresh deferred, the hooks must not touch the cache"

    TestMatcher.invalidate_for_tenant(tenant.id)
    assert {:error, _} = TestMatcher.find_matching_test(request(tenant), tenant.id)
  end

  describe "the generation fence" do
    # A loader whose DB read began before a write committed would otherwise
    # re-insert the pre-commit list a moment AFTER the write's invalidation —
    # a stale snapshot with no TTL to age it out.
    test "invalidation bumps the generation and a stale loader declines to cache",
         %{tenant: tenant} do
      gen = TestMatcher.current_generation(tenant.id)

      TestMatcher.invalidate_for_tenant(tenant.id)
      assert TestMatcher.current_generation(tenant.id) == gen + 1

      # A loader that captured `gen` before its read must not store.
      assert :stale = TestMatcher.store_test_list_if_current(tenant.id, gen, [:pretend])
      refute cached?(tenant)

      # One that captured the current generation may.
      current = TestMatcher.current_generation(tenant.id)
      assert :ok = TestMatcher.store_test_list_if_current(tenant.id, current, [])
      assert cached?(tenant)
    end
  end

  test "a non-binary tenant id is tolerated (a destroy hook must not crash) but is not silent" do
    # Behaviour only: the warning text is deliberately not asserted here, as
    # raising the logger level in the test VM writes into the shared dev log
    # files. It is a caller bug the log makes visible; the contract is `:ok`.
    for bad <- [%Ash.NotLoaded{field: :tenant_id, type: :attribute}, nil, 42] do
      assert :ok = TestMatcher.invalidate_for_tenant(bad)
    end
  end
end
