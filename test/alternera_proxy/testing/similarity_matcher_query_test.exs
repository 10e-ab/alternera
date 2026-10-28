defmodule AlterneraProxy.Testing.SimilarityMatcherQueryTest do
  @moduledoc """
  DB-backed tests for `SimilarityMatcher.find_similar_exchanges/2`: the
  LIKE-prefix URL narrowing, the `:limit` handling (regression: the limit used
  to be ignored whenever the test had a URL), and the recency-biased random
  sampling.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.SimilarityMatcher

  setup do
    tenant = create_tenant()
    {:ok, tenant: tenant}
  end

  defp create_exchange(tenant, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/users/123",
      status_code: 200,
      request_headers: %{"host" => "api.example.com"},
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"name":"Alice"}),
      response_content_type: "application/json",
      response_time_us: 50_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    }

    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # The matcher accepts any map shaped like a Test; it reads the URL/method
  # from conditions and the rest from top-level fields.
  defp build_test(url) do
    %{
      id: Ecto.UUID.generate(),
      url: nil,
      method: nil,
      query_params: %{},
      request_headers: %{},
      status_code: 200,
      updated_at: DateTime.add(DateTime.utc_now(), -1, :hour),
      conditions: %{
        "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
        "1" => %{
          "type" => "url",
          "operator" => "equals_without_query",
          "pattern" => url
        }
      }
    }
  end

  defp find(test, tenant, opts) do
    SimilarityMatcher.find_similar_exchanges(
      test,
      Keyword.merge([tenant_id: tenant.id, newer_than: test.updated_at], opts)
    )
  end

  describe "limit handling" do
    test "applies :limit when the test has a URL (regression)", %{tenant: tenant} do
      for i <- 1..15 do
        create_exchange(tenant, %{response_text_body: ~s({"n":#{i}})})
      end

      test = build_test("https://api.example.com/users/123")
      results = find(test, tenant, limit: 5)

      assert length(results) == 5
      assert Enum.all?(results, fn %{score: score} -> score >= 0.7 end)
    end

    test "returns everything when matches fit within :limit", %{tenant: tenant} do
      for i <- 1..3 do
        create_exchange(tenant, %{response_text_body: ~s({"n":#{i}})})
      end

      test = build_test("https://api.example.com/users/123")
      assert length(find(test, tenant, limit: 10)) == 3
    end
  end

  describe "recency-biased random sampling" do
    test "always includes the newest matches in the sample", %{tenant: tenant} do
      for i <- 1..15 do
        create_exchange(tenant, %{response_text_body: ~s({"n":#{i}})})
      end

      newest_ids =
        for i <- 16..17 do
          create_exchange(tenant, %{response_text_body: ~s({"n":#{i}})}).id
        end

      # Make the top-2 deterministic even if sequential creates land on the
      # same microsecond: push these two clearly ahead of the rest (the
      # recency bias sorts on created_at; ids stay untouched).
      import Ecto.Query
      future = DateTime.add(DateTime.utc_now(), 60, :second)

      AlterneraProxy.Repo.update_all(
        from(e in AlterneraProxy.Proxy.HttpExchange, where: e.id in ^newest_ids),
        set: [created_at: future]
      )

      test = build_test("https://api.example.com/users/123")
      result_ids = find(test, tenant, limit: 5) |> Enum.map(& &1.exchange.id)

      assert length(result_ids) == 5

      for id <- newest_ids do
        assert id in result_ids,
               "expected newest exchange #{id} to be reserved a sample slot"
      end
    end
  end

  describe "URL narrowing" do
    test "matches explicit default port and query-string spellings, rejects prefix over-matches",
         %{tenant: tenant} do
      port_variant = create_exchange(tenant, %{url: "https://api.example.com:443/users/123"})
      query_variant = create_exchange(tenant, %{url: "https://api.example.com/users/123?page=2"})
      _longer_id = create_exchange(tenant, %{url: "https://api.example.com/users/1234"})
      _subpath = create_exchange(tenant, %{url: "https://api.example.com/users/123/extra"})

      test = build_test("https://api.example.com/users/123")
      result_ids = find(test, tenant, limit: 10) |> Enum.map(& &1.exchange.id) |> Enum.sort()

      assert result_ids == Enum.sort([port_variant.id, query_variant.id])
    end

    test "underscores in URLs are matched literally, not as LIKE wildcards", %{tenant: tenant} do
      exact = create_exchange(tenant, %{url: "https://api.example.com/users_list"})
      _decoy = create_exchange(tenant, %{url: "https://api.example.com/usersXlist"})

      test = build_test("https://api.example.com/users_list")
      result_ids = find(test, tenant, limit: 10) |> Enum.map(& &1.exchange.id)

      assert result_ids == [exact.id]
    end

    test "non-default ports must match exactly", %{tenant: tenant} do
      exact = create_exchange(tenant, %{url: "https://api.example.com:8443/users/123"})
      _other_port = create_exchange(tenant, %{url: "https://api.example.com:9443/users/123"})

      test = build_test("https://api.example.com:8443/users/123")
      result_ids = find(test, tenant, limit: 10) |> Enum.map(& &1.exchange.id)

      assert result_ids == [exact.id]
    end
  end
end
