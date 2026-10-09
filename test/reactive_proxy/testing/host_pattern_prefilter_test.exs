defmodule ReactiveProxy.Testing.HostPatternPrefilterTest do
  @moduledoc """
  The interpreted matcher first asks whether any test could apply to the
  request's host. That pre-check read a host condition's "value", the API's
  key, while the editor stores the host under "pattern" with the wildcard
  operator — so a test whose only host-related condition came from the
  editor's Host Pattern was skipped before evaluation.
  """

  use ReactiveProxy.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Repo
  alias ReactiveProxy.Testing.{Test, TestMatcher}

  @matches_any_get %{"0" => %{"type" => "method", "value" => "GET"}}

  setup do
    tenant = create_tenant(%{name: "HostPrefilter #{System.unique_integer([:positive])}"})
    on_exit(fn -> TestMatcher.invalidate_host_no_match_cache(tenant.id) end)
    {:ok, tenant: tenant}
  end

  defp create_mock(tenant, host_condition) do
    Test
    |> Ash.Changeset.for_create(
      :create,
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
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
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

  test "an editor-built Host Pattern condition reaches evaluation", %{tenant: tenant} do
    mock =
      create_mock(tenant, %{
        "type" => "host",
        "operator" => "matches",
        "pattern" => "api.example.com"
      })

    assert {:ok, %{id: id}, _} =
             TestMatcher.find_matching_test(request("api.example.com"), tenant.id)

    assert id == mock.id
  end

  test "a wildcard Host Pattern is honoured by the pre-check", %{tenant: tenant} do
    mock =
      create_mock(tenant, %{
        "type" => "host",
        "operator" => "matches",
        "pattern" => "*.example.com"
      })

    assert {:ok, %{id: id}, _} =
             TestMatcher.find_matching_test(request("api.example.com"), tenant.id)

    assert id == mock.id
    assert {:error, _} = TestMatcher.find_matching_test(request("api.example.org"), tenant.id)
  end

  test "an API-style host value still works", %{tenant: tenant} do
    mock =
      create_mock(tenant, %{
        "type" => "host",
        "operator" => "equals",
        "value" => "api.example.com"
      })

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
    # and the host was cached as having no tests at all.

    defp url_mock(tenant, operator, pattern) do
      create_mock(tenant, %{"type" => "url", "operator" => operator, "pattern" => pattern})
    end

    defp no_match_cached?(tenant_id, host) do
      :ets.match_object(:test_no_match_cache, {{tenant_id, host, :_}, :_}) != []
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

      # Whatever the full match decides, the pre-filter must not have
      # declared the host empty of tests.
      _ = TestMatcher.find_matching_test(request("api.example.com"), tenant.id)
      refute no_match_cached?(tenant.id, "api.example.com")
    end

    test "starts_with on a bare scheme and host prefix pins no host", %{tenant: tenant} do
      # `https://api.ex` is a prefix of `https://api.example.com`, so the
      # pre-filter must not read `api.ex` as the test's host. (The full match
      # normalises the pattern to `https://api.ex/`, which decides the rest.)
      url_mock(tenant, "starts_with", "https://api.ex")

      _ = TestMatcher.find_matching_test(request("api.example.com"), tenant.id)
      refute no_match_cached?(tenant.id, "api.example.com")
    end

    test "a literal URL still filters other hosts out", %{tenant: tenant} do
      url_mock(tenant, "equals_without_query", "https://api.example.com/api/users")

      assert {:error, _} = TestMatcher.find_matching_test(request("other.example.com"), tenant.id)
      assert no_match_cached?(tenant.id, "other.example.com")
    end

    test "the pinned host is compared without regard to case", %{tenant: tenant} do
      # Hostnames are case-insensitive, and a pre-filter may only ever be
      # wider than the match it guards; the full match decides the rest.
      url_mock(tenant, "starts_with", "https://API.Example.com/api")

      _ = TestMatcher.find_matching_test(request("api.example.com"), tenant.id)
      refute no_match_cached?(tenant.id, "api.example.com")
    end
  end
end
