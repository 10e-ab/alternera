defmodule AlterneraProxy.Testing.HostPatternPrefilterTest do
  @moduledoc """
  The interpreted matcher first asks whether any test could apply to the
  request's host. That pre-check read a host condition's "value", the API's
  key, while the editor stores the host under "pattern" with the wildcard
  operator — so a test whose only host-related condition came from the
  editor's Host Pattern was skipped before evaluation.

  Host conditions are refused on write now (the Host field and a Port
  condition replace them); a test the host-pattern migration could not
  convert keeps its stored host condition, so those tests write the row
  past the resource.
  """

  use AlterneraProxy.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Repo
  alias AlterneraProxy.Testing.{Test, TestMatcher, TestsCompiler, TestsStorage}

  @matches_any_get %{"0" => %{"type" => "method", "value" => "GET"}}

  setup do
    tenant = create_tenant(%{name: "HostPrefilter #{System.unique_integer([:positive])}"})
    on_exit(fn -> TestMatcher.invalidate_host_no_match_cache(tenant.id) end)
    {:ok, tenant: tenant}
  end

  defp create_mock(tenant, host_condition, attrs \\ %{}) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "host mock #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          priority: 100,
          status_code: 200,
          response_text_body: "ok",
          conditions: %{"0" => host_condition}
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp hosted_mock(tenant, host_pattern),
    do:
      create_mock(tenant, %{"type" => "method", "value" => "GET"}, %{host_pattern: host_pattern})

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

  # `conditions` is an unvalidated map, so a JSON write can store anything;
  # write it straight to the row the way such a write would leave it.
  defp create_mock_with_conditions(tenant, conditions, priority) do
    mock = create_mock(tenant, %{"type" => "method", "value" => "GET"})

    from(t in "tests", where: t.id == type(^mock.id, :binary_id))
    |> Repo.update_all(set: [conditions: conditions, priority: priority])

    TestMatcher.invalidate_test_list_cache(tenant.id)
    mock
  end

  defp request(host) do
    %{
      method: "GET",
      path: "/api/users",
      host: host,
      headers: %{"host" => host},
      query_string: "",
      scheme: "https",
      port: 443
    }
  end

  test "a host condition is refused on write", %{tenant: tenant} do
    error =
      assert_raise Ash.Error.Invalid, fn ->
        create_mock(tenant, %{
          "type" => "host",
          "operator" => "equals",
          "value" => "a.example.com"
        })
      end

    assert Exception.message(error) =~ "host conditions are no longer supported"
  end

  test "a stored editor-built Host Pattern condition reaches evaluation", %{tenant: tenant} do
    mock =
      create_mock_with_conditions(
        tenant,
        %{"0" => %{"type" => "host", "operator" => "matches", "pattern" => "api.example.com"}},
        100
      )

    assert {:ok, %{id: id}, _} =
             TestMatcher.find_matching_test(request("api.example.com"), tenant.id)

    assert id == mock.id
  end

  test "a stored wildcard Host Pattern is honoured by the pre-check", %{tenant: tenant} do
    mock =
      create_mock_with_conditions(
        tenant,
        %{"0" => %{"type" => "host", "operator" => "matches", "pattern" => "*.example.com"}},
        100
      )

    assert {:ok, %{id: id}, _} =
             TestMatcher.find_matching_test(request("api.example.com"), tenant.id)

    assert id == mock.id
    assert {:error, _} = TestMatcher.find_matching_test(request("api.example.org"), tenant.id)
  end

  test "a stored API-style host value still works", %{tenant: tenant} do
    mock =
      create_mock_with_conditions(
        tenant,
        %{"0" => %{"type" => "host", "operator" => "equals", "value" => "api.example.com"}},
        100
      )

    assert {:ok, %{id: id}, _} =
             TestMatcher.find_matching_test(request("api.example.com"), tenant.id)

    assert id == mock.id
  end

  describe "a test whose conditions the matcher cannot read" do
    test "a null enabled flag does not stop the tenant's other tests matching", %{
      tenant: tenant
    } do
      # The host pre-filter read the flag with a strict `and`, which raised on
      # nil, and a raise there answered :list_failed for the whole request.
      create_mock_with_conditions(
        tenant,
        %{
          "0" => %{"type" => "host", "value" => "api.example.com", "enabled" => nil},
          "1" => %{"type" => "path", "operator" => "matches", "pattern" => "/never"}
        },
        1
      )

      good = create_mock_with_conditions(tenant, @matches_any_get, 100)

      assert {:ok, %{id: id}, _} =
               TestMatcher.find_matching_test(request("api.example.com"), tenant.id)

      assert id == good.id
    end

    test "is skipped, and reported once rather than on every request", %{tenant: tenant} do
      broken =
        create_mock_with_conditions(tenant, %{"0" => %{"type" => "method", "value" => 7}}, 1)

      good = create_mock_with_conditions(tenant, @matches_any_get, 100)

      # The test env mutes Logger; raise the level for this module only.
      Logger.put_module_level(TestMatcher, :error)
      on_exit(fn -> Logger.delete_module_level(TestMatcher) end)

      log =
        capture_log(fn ->
          for _ <- 1..3 do
            assert {:ok, %{id: id}, _} =
                     TestMatcher.find_matching_test(request("api.example.com"), tenant.id)

            assert id == good.id
          end
        end)

      assert length(String.split(log, "Skipping test #{inspect(broken.id)}")) == 2
    end
  end

  describe "a url condition only pins a host when its pattern is a literal URL" do
    # The pre-filter read a host out of ANY url condition with URI.parse. A
    # wildcard or regex pattern yields `*.example.com` or `api\.example\.com`,
    # which no request host equals, so the test was dropped before evaluation
    # and the host was cached as having no tests at all. The host index
    # applies the same rule (`TestHost.derived_pattern/1`): such a test is
    # filed under any host.

    defp url_mock(tenant, operator, pattern) do
      create_mock(tenant, %{"type" => "url", "operator" => operator, "pattern" => pattern})
    end

    defp no_match_cached?(tenant_id, host) do
      :ets.match_object(:test_no_match_cache, {{tenant_id, host, :_}, :_}) != []
    end

    defp mode(tenant, host) do
      {_result, mode} = TestMatcher.find_matching_test_with_mode(request(host), tenant.id)
      mode
    end

    test "a wildcard pattern reaches evaluation and caches nothing", %{tenant: tenant} do
      mock = url_mock(tenant, "wildcard", "https://*.example.com/api/*")

      assert {:ok, %{id: id}, _} =
               TestMatcher.find_matching_test(request("api.example.com"), tenant.id)

      assert id == mock.id
      refute no_match_cached?(tenant.id, "api.example.com")
    end

    test "a regex pattern reaches evaluation and caches nothing", %{tenant: tenant} do
      mock = url_mock(tenant, "regex", "^https://api\\.example\\.com/api/.*$")

      assert {:ok, %{id: id}, _} =
               TestMatcher.find_matching_test(request("api.example.com"), tenant.id)

      assert id == mock.id
      refute no_match_cached?(tenant.id, "api.example.com")
    end

    test "matches (the editor's spelling) is treated like any non-literal pattern", %{
      tenant: tenant
    } do
      url_mock(tenant, "matches", "https://*.example.com/api/*")

      # Whatever the full match decides, the host index must not have
      # declared the host empty of tests.
      refute mode(tenant, "api.example.com") == :no_host_tests
      refute no_match_cached?(tenant.id, "api.example.com")
    end

    test "starts_with on a bare scheme and host prefix pins no host", %{tenant: tenant} do
      # `https://api.ex` is a prefix of `https://api.example.com`, so the
      # pre-filter must not read `api.ex` as the test's host. (The full match
      # normalises the pattern to `https://api.ex/`, which decides the rest.)
      url_mock(tenant, "starts_with", "https://api.ex")

      refute mode(tenant, "api.example.com") == :no_host_tests
      refute no_match_cached?(tenant.id, "api.example.com")
    end

    test "a literal URL still filters other hosts out", %{tenant: tenant} do
      url_mock(tenant, "equals_without_query", "https://api.example.com/api/users")

      assert {{:error, _}, :no_host_tests} =
               TestMatcher.find_matching_test_with_mode(request("other.example.com"), tenant.id)

      # An exact-host tenant answers the host question in map lookups, so
      # the miss is not cached (see "the host no-match cache" below).
      refute no_match_cached?(tenant.id, "other.example.com")
    end

    test "the pinned host is compared without regard to case", %{tenant: tenant} do
      # Hostnames are case-insensitive, and a pre-filter may only ever be
      # wider than the match it guards; the full match decides the rest.
      url_mock(tenant, "starts_with", "https://API.Example.com/api")

      refute mode(tenant, "api.example.com") == :no_host_tests
      refute no_match_cached?(tenant.id, "api.example.com")
    end
  end

  describe "the test's host_pattern" do
    test "is honoured before the conditions", %{tenant: tenant} do
      mock = hosted_mock(tenant, "api.example.com")

      assert {:ok, %{id: id}, _} =
               TestMatcher.find_matching_test(request("API.example.com"), tenant.id)

      assert id == mock.id
      assert {:error, _} = TestMatcher.find_matching_test(request("web.example.com"), tenant.id)
      refute TestMatcher.matches?(mock, request("web.example.com"))
    end

    test "a suffix and a pattern answer the hosts they cover", %{tenant: tenant} do
      suffix = hosted_mock(tenant, "*.example.com")

      assert {:ok, %{id: id}, _} =
               TestMatcher.find_matching_test(request("a.b.example.com"), tenant.id)

      assert id == suffix.id
      assert {:error, _} = TestMatcher.find_matching_test(request("example.com"), tenant.id)
    end
  end

  describe "the host no-match cache" do
    test "a tenant with exact-host tests only never writes a row", %{tenant: tenant} do
      hosted_mock(tenant, "api.example.com")

      create_mock_with_conditions(
        tenant,
        %{"0" => %{"type" => "host", "operator" => "equals", "value" => "b.example.com"}},
        100
      )

      create_mock(tenant, %{
        "type" => "url",
        "operator" => "starts_with",
        "pattern" => "https://c.example.com/"
      })

      for host <- ["x.example.org", "y.example.org", "x.example.org"] do
        assert {:error, _} = TestMatcher.find_matching_test(request(host), tenant.id)
      end

      assert cached_entries(tenant.id) == []
    end

    test "a tenant with a *.suffix host does not either", %{tenant: tenant} do
      hosted_mock(tenant, "*.example.com")
      assert {:error, _} = TestMatcher.find_matching_test(request("x.example.org"), tenant.id)
      assert cached_entries(tenant.id) == []
    end

    # A glob host is refused on write; a stored one (left by the
    # host-pattern migration) is written past the resource.
    test "a tenant with a stored pattern-tier host does", %{tenant: tenant} do
      mock = hosted_mock(tenant, "api.example.com")

      from(t in "tests", where: t.id == type(^mock.id, :binary_id))
      |> Repo.update_all(set: [host_pattern: "api-*.example.com"])

      TestMatcher.invalidate_test_list_cache(tenant.id)

      assert {:error, _} = TestMatcher.find_matching_test(request("x.example.org"), tenant.id)
      assert cached_entries(tenant.id) != []

      # A host the pattern covers still matches: only the miss was cached.
      assert {:ok, _, _} =
               TestMatcher.find_matching_test(request("api-eu.example.com"), tenant.id)
    end
  end

  describe "a wildcard-URL test" do
    @wildcard_url %{
      "type" => "url",
      "operator" => "wildcard",
      "pattern" => "https://*.example.com/api/*"
    }

    test "matches cold in interpreted mode", %{tenant: tenant} do
      mock = create_mock(tenant, @wildcard_url)

      assert {:ok, %{id: id}, _} =
               TestMatcher.find_matching_test(request("api.example.com"), tenant.id)

      assert id == mock.id
    end

    test "matches cold in compiled mode", %{tenant: tenant} do
      mock = create_mock(tenant, @wildcard_url)

      tests = [
        %{
          "id" => mock.id,
          "name" => mock.name,
          "type" => "mock",
          "enabled" => true,
          "priority" => 100,
          "conditions" => mock.conditions,
          "status_code" => 200,
          "response_text_body" => "ok"
        }
      ]

      {:ok, result} =
        TestsCompiler.compile_tests(tenant.id, tests,
          version: 1,
          test_type: :mock
        )

      :ok =
        TestsStorage.store_bytecode(
          tenant.id,
          1,
          result.module_name,
          result.bytecode,
          nil,
          result.metadata
        )

      {:ok, _} =
        TestsStorage.set_active_version_by_type(tenant.id, :mock, 1)

      assert {:ok, %{id: id}, %{match_type: :compiled}} =
               TestMatcher.find_matching_test(request("api.example.com"), tenant.id)

      assert id == mock.id
    end
  end
end
