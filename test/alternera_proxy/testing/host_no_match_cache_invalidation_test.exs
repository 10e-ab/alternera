defmodule AlterneraProxy.Testing.HostNoMatchCacheInvalidationTest do
  @moduledoc """
  When a host has no tests, `TestMatcher` caches that fact so later requests to
  the same host skip matching entirely. The cache key is
  `{tenant_id, host, effective_version}`, where `effective_version` is the
  REQUEST's version override — `:default` for ordinary traffic — not the
  tenant's active compiled version.

  The key therefore does not move when the active version does. Activating a
  version that adds tests for a previously-empty host left the stale "no tests
  here" entry in place, and requests kept short-circuiting past the newly
  activated module until an unrelated Test CRUD write happened to flush the
  tenant's cache. Activation and the compiled-matching toggle now invalidate it
  directly.

  The cache is written only for a tenant whose enabled tests have a
  pattern-tier host (`TestMatcher`'s moduledoc), so these tests give the
  tenant one; a tenant with exact hosts only never writes a row.
  """

  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.{Test, TestMatcher, TestsCompiler, TestsStorage}

  @host "cache-invalidation.example.com"
  @empty_host "no-tests-here.example.com"

  setup context do
    tenant = create_tenant(%{name: "NoMatchCache #{System.unique_integer([:positive])}"})

    on_exit(fn -> TestMatcher.invalidate_host_no_match_cache(tenant.id) end)

    unless context[:exact_only], do: pattern_tier_test!(tenant)

    {:ok, tenant: tenant}
  end

  # An enabled test whose host is a regex: what makes host misses worth
  # caching. It matches none of the hosts below. The Host field no longer
  # takes a regex, so the row is written as one stored before that was.
  defp pattern_tier_test!(tenant) do
    test =
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "pattern-tier host",
          type: :mock,
          status_code: 200,
          host_pattern: "never.example.invalid",
          conditions: %{"0" => %{"type" => "method", "value" => "GET"}}
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    AlterneraProxy.Repo.query!("UPDATE tests SET host_pattern = $1 WHERE id = $2", [
      "^never-\\d+\\.example\\.invalid$",
      Ecto.UUID.dump!(test.id)
    ])

    test
  end

  # The matcher rebuilds the URL from these parts rather than reading a :url
  # key, so scheme/port/query_string have to be present for conditions to match.
  defp request(host, path) do
    %{
      method: "GET",
      path: path,
      host: host,
      headers: %{},
      query_string: "",
      scheme: "https",
      port: 443
    }
  end

  # A url condition is what gives the compiled module its per-host head, which
  # is what lets it answer "no tests for this host" instead of "no match".
  defp mock_for(host) do
    %{
      "id" => Ecto.UUID.generate(),
      "name" => "mock #{host}",
      "type" => "mock",
      "enabled" => true,
      "priority" => 100,
      "conditions" => [
        %{"type" => "url", "operator" => "starts_with", "pattern" => "https://#{host}/"}
      ],
      "status_code" => 200,
      "response_text_body" => "ok"
    }
  end

  # Compiles `tests` as `version` and activates it, the way the "Activate
  # version" button does — without touching any Test row, which is precisely
  # what let the stale cache entry survive.
  defp compile_and_activate!(tenant_id, tests, version) do
    {:ok, result} =
      TestsCompiler.compile_tests(tenant_id, tests, version: version, test_type: :mock)

    :ok =
      TestsStorage.store_bytecode(
        tenant_id,
        version,
        result.module_name,
        result.bytecode,
        nil,
        result.metadata
      )

    {:ok, _} = TestsStorage.set_active_version_by_type(tenant_id, :mock, version)
    :ok
  end

  defp cached_entries(tenant_id) do
    case :ets.info(:test_no_match_cache) do
      :undefined ->
        []

      _ ->
        :ets.select(:test_no_match_cache, [
          {{{:"$1", :_, :_}, :_}, [{:==, :"$1", tenant_id}], [true]}
        ])
    end
  end

  test "a version that adds tests for a cached-empty host starts matching", %{tenant: tenant} do
    # v1 knows nothing about @host, so the first request caches it as empty.
    compile_and_activate!(tenant.id, [mock_for("elsewhere.example.com")], 1)

    assert {:error, _} = TestMatcher.find_matching_test(request(@host, "/languages"), tenant.id)

    assert cached_entries(tenant.id) != [],
           "expected the empty host to be cached, otherwise this test proves nothing"

    # v2 adds a test for @host. Activation only — no Test record is written.
    compile_and_activate!(tenant.id, [mock_for(@host)], 2)

    assert {:ok, _test, _match_info} =
             TestMatcher.find_matching_test(request(@host, "/languages"), tenant.id)
  end

  test "activation drops the tenant's cached entries", %{tenant: tenant} do
    compile_and_activate!(tenant.id, [mock_for(@host)], 1)

    assert {:error, _} = TestMatcher.find_matching_test(request(@empty_host, "/x"), tenant.id)
    assert cached_entries(tenant.id) != []

    {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :mock, 1)

    assert cached_entries(tenant.id) == []
  end

  test "toggling compiled matching drops them too", %{tenant: tenant} do
    compile_and_activate!(tenant.id, [mock_for(@host)], 1)

    assert {:error, _} = TestMatcher.find_matching_test(request(@empty_host, "/x"), tenant.id)
    assert cached_entries(tenant.id) != []

    {:ok, _} = TestsStorage.set_compiled_enabled(tenant.id, false)

    assert cached_entries(tenant.id) == []
  end

  @tag :exact_only
  test "a compiled tenant with exact hosts only caches nothing", %{tenant: tenant} do
    compile_and_activate!(tenant.id, [mock_for(@host)], 1)

    assert {:error, _} = TestMatcher.find_matching_test(request(@empty_host, "/x"), tenant.id)
    assert {:ok, _, _} = TestMatcher.find_matching_test(request(@host, "/x"), tenant.id)
    assert cached_entries(tenant.id) == []
  end
end
