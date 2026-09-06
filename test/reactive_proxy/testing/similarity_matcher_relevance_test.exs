defmodule ReactiveProxy.Testing.SimilarityMatcherRelevanceTest do
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Testing.SimilarityMatcher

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

    ReactiveProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp mock_map(tenant, attrs) do
    Map.merge(
      %{
        id: Ecto.UUID.generate(),
        tenant_id: tenant.id,
        query_params: %{},
        request_headers: %{},
        request_text_body: nil,
        request_binary_body: nil,
        request_body_file_path: nil,
        status_code: 200,
        updated_at: DateTime.add(DateTime.utc_now(), -2, :hour),
        conditions: %{
          "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
          "1" => %{
            "type" => "url",
            "operator" => "equals_without_query",
            "pattern" => "https://api.example.com/users/123"
          }
        }
      },
      attrs
    )
  end

  defp analyze(tenant, mock) do
    SimilarityMatcher.analyze(mock,
      tenant_id: tenant.id,
      newer_than: DateTime.add(DateTime.utc_now(), -1, :hour)
    )
  end

  describe "wildcard url-condition mocks (§1.2)" do
    test "a wildcard url condition finds matching exchanges", %{tenant: tenant} do
      mock =
        mock_map(tenant, %{
          conditions: %{
            "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
            "1" => %{
              "type" => "url",
              "operator" => "wildcard",
              "pattern" => "https://api.example.com/users/*"
            }
          }
        })

      exchange = create_exchange(tenant, %{url: "https://api.example.com/users/123"})

      analysis = analyze(tenant, mock)

      assert Enum.any?(analysis.matches, fn %{exchange: e} -> e.id == exchange.id end),
             "wildcard-condition mocks must get pool coverage, got #{length(analysis.matches)} matches"
    end

    test "exchanges outside the wildcard pattern are not matched", %{tenant: tenant} do
      mock =
        mock_map(tenant, %{
          conditions: %{
            "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
            "1" => %{
              "type" => "url",
              "operator" => "wildcard",
              "pattern" => "https://api.example.com/users/*"
            }
          }
        })

      create_exchange(tenant, %{url: "https://api.example.com/companies/9"})

      analysis = analyze(tenant, mock)
      assert analysis.matches == []
    end
  end

  describe "template widening and classification (§2)" do
    test "exact-URL exchanges classify as identity matches, siblings as drift", %{tenant: tenant} do
      mock = mock_map(tenant, %{})

      exact = create_exchange(tenant, %{url: "https://api.example.com/users/123"})
      sibling = create_exchange(tenant, %{url: "https://api.example.com/users/456"})

      analysis = analyze(tenant, mock)

      assert [%{exchange: matched}] = analysis.matches
      assert matched.id == exact.id

      assert Enum.any?(analysis.drift_pool, fn entry ->
               entry.exchange.id == sibling.id and entry.reason == :template_only
             end)
    end

    test "sub-resource URLs are excluded from both pools", %{tenant: tenant} do
      mock = mock_map(tenant, %{})

      sub = create_exchange(tenant, %{url: "https://api.example.com/users/123/addresses"})

      analysis = analyze(tenant, mock)

      refute Enum.any?(analysis.matches, fn %{exchange: e} -> e.id == sub.id end)
      refute Enum.any?(analysis.drift_pool, fn entry -> entry.exchange.id == sub.id end)
    end

    test "matches carry a pairing explanation with score dimensions", %{tenant: tenant} do
      mock = mock_map(tenant, %{})
      create_exchange(tenant, %{url: "https://api.example.com/users/123"})

      assert [%{explanation: explanation}] = analyze(tenant, mock).matches

      assert is_list(explanation["conditions"])
      assert "url" in explanation["conditions"]
      assert explanation["query_identity"] == "no_params"
      assert explanation["body_identity"] == "no_body"
      assert is_map(explanation["dimensions"])
      assert explanation["dimensions"]["method"] == 1.0
    end
  end

  describe "generated test ids (relevance gate)" do
    @generated_id "11111111-2222-4333-8444-555555555555"

    # A mock created from an exchange that sent no test id: creation minted the
    # id into the condition and the stored request, and snapshotted the
    # exchange's own headers, which carry none.
    defp generated_id_mock(tenant) do
      mock_map(tenant, %{
        request_headers: %{"host" => "api.example.com", "REACTIVE-PROXY-TEST-ID" => @generated_id},
        conditions: %{
          "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
          "1" => %{
            "type" => "url",
            "operator" => "equals_without_query",
            "pattern" => "https://api.example.com/users/123"
          },
          "2" => %{
            "type" => "header",
            "field" => "REACTIVE-PROXY-TEST-ID",
            "operator" => "equals",
            "value" => @generated_id
          }
        },
        source_exchange_snapshot: %{
          "method" => "GET",
          "url" => "https://api.example.com/users/123",
          "request_headers" => %{"host" => "api.example.com"}
        }
      })
    end

    test "the traffic the mock was built from is adoptable", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{url: "https://api.example.com/users/123"})

      assert [%{exchange: matched, explanation: explanation}] =
               analyze(tenant, generated_id_mock(tenant)).matches

      assert matched.id == exchange.id
      assert explanation["conditions"] == ["method", "url"]
    end

    test "traffic addressed to another test id is drift, not a candidate", %{tenant: tenant} do
      other =
        create_exchange(tenant, %{
          url: "https://api.example.com/users/123",
          request_headers: %{"host" => "api.example.com", "REACTIVE-PROXY-TEST-ID" => "other"}
        })

      analysis = analyze(tenant, generated_id_mock(tenant))

      assert analysis.matches == []

      assert Enum.any?(analysis.drift_pool, fn entry ->
               entry.exchange.id == other.id and entry.reason == :conditions
             end)
    end

    test "an adopted id keeps the header condition as written", %{tenant: tenant} do
      mock =
        tenant
        |> generated_id_mock()
        |> put_in(
          [:source_exchange_snapshot, "request_headers"],
          %{"host" => "api.example.com", "REACTIVE-PROXY-TEST-ID" => @generated_id}
        )

      create_exchange(tenant, %{url: "https://api.example.com/users/123"})

      analysis = analyze(tenant, mock)

      assert analysis.matches == []
      assert Enum.any?(analysis.drift_pool, &(&1.reason == :conditions))
    end
  end

  describe "matches_pattern?/2 escape order" do
    test "a wildcard pattern matches a real URL" do
      assert SimilarityMatcher.matches_pattern?(
               "https://api.example.com/users/999",
               "https://*/users/*"
             )
    end

    test "dots stay literal" do
      refute SimilarityMatcher.matches_pattern?(
               "https://apiXexampleYcom/users/1",
               "https://api.example.com/users/*"
             )
    end
  end

  describe "relevance gate (§3)" do
    test "a body-asserted mock rejects a wrong-body exchange as :conditions drift",
         %{tenant: tenant} do
      mock =
        mock_map(tenant, %{
          request_text_body: ~s({"type":"order"}),
          conditions: %{
            "0" => %{"type" => "method", "operator" => "equals", "value" => "POST"},
            "1" => %{
              "type" => "url",
              "operator" => "equals_without_query",
              "pattern" => "https://api.example.com/orders"
            },
            "2" => %{
              "type" => "request_body_json",
              "operator" => "json_path",
              "json_path" => "$.type",
              "expected_value" => "order"
            }
          }
        })

      wrong_body =
        create_exchange(tenant, %{
          method: "POST",
          url: "https://api.example.com/orders",
          request_text_body: ~s({"type":"refund"})
        })

      analysis = analyze(tenant, mock)

      assert analysis.matches == []

      assert Enum.any?(analysis.drift_pool, fn entry ->
               entry.exchange.id == wrong_body.id and entry.reason == :conditions
             end)
    end

    test "a query-value mismatch classifies as :query_values drift", %{tenant: tenant} do
      mock = mock_map(tenant, %{query_params: %{"page" => "2"}})

      other_page =
        create_exchange(tenant, %{
          url: "https://api.example.com/users/123?page=3",
          query_params: %{"page" => "3"}
        })

      analysis = analyze(tenant, mock)

      assert analysis.matches == []

      assert Enum.any?(analysis.drift_pool, fn entry ->
               entry.exchange.id == other_page.id and entry.reason == :query_values
             end)
    end

    test "a missing stored request body classifies as :unknown_body", %{tenant: tenant} do
      mock =
        mock_map(tenant, %{
          request_text_body: ~s({"type":"order"}),
          conditions: %{
            "0" => %{"type" => "method", "operator" => "equals", "value" => "POST"},
            "1" => %{
              "type" => "url",
              "operator" => "equals_without_query",
              "pattern" => "https://api.example.com/orders"
            }
          }
        })

      bodyless =
        create_exchange(tenant, %{
          method: "POST",
          url: "https://api.example.com/orders"
        })

      analysis = analyze(tenant, mock)

      assert analysis.matches == []

      assert Enum.any?(analysis.drift_pool, fn entry ->
               entry.exchange.id == bodyless.id and entry.reason == :unknown_body
             end)
    end

    test "a fully matching exchange passes the gate with full identity levels",
         %{tenant: tenant} do
      body = ~s({"type":"order"})

      mock =
        mock_map(tenant, %{
          request_text_body: body,
          conditions: %{
            "0" => %{"type" => "method", "operator" => "equals", "value" => "POST"},
            "1" => %{
              "type" => "url",
              "operator" => "equals_without_query",
              "pattern" => "https://api.example.com/orders"
            },
            "2" => %{
              "type" => "request_body_json",
              "operator" => "json_path",
              "json_path" => "$.type",
              "expected_value" => "order"
            }
          }
        })

      create_exchange(tenant, %{
        method: "POST",
        url: "https://api.example.com/orders",
        request_text_body: body
      })

      assert [%{explanation: explanation}] = analyze(tenant, mock).matches

      assert "request_body_json" in explanation["conditions"]
      assert "method" in explanation["conditions"]
      assert "url" in explanation["conditions"]
      assert explanation["query_identity"] == "no_params"
      assert explanation["body_identity"] == "exact"
    end
  end
end
