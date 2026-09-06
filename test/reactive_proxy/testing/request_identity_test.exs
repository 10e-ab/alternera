defmodule ReactiveProxy.Testing.RequestIdentityTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Testing.RequestIdentity

  defp build_exchange(attrs \\ %{}) do
    Map.merge(
      %{
        method: "GET",
        url: "https://api.example.com/person/1",
        request_headers: %{"Accept" => "application/json"},
        query_params: %{},
        client_ip: "127.0.0.1"
      },
      attrs
    )
  end

  defp build_mock(attrs \\ %{}) do
    Map.merge(
      %{
        method: "GET",
        query_params: %{},
        conditions: %{
          "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
          "1" => %{
            "type" => "url",
            "operator" => "equals_without_query",
            "pattern" => "https://api.example.com/person/1"
          }
        }
      },
      attrs
    )
  end

  defp never_loaded, do: fn -> raise "body loader must not be invoked" end

  describe "body_method?/1" do
    # Callers use this to decide up front whether a body loader will ever be
    # asked for — `SimilarityMatcher` reads the mock's request body once per
    # batch instead of once per gated exchange on the strength of it, so it has
    # to agree exactly with the ladder in `body_identity/3`.
    test "matches the methods the body identity ladder gates on" do
      for method <- ~w(POST PUT PATCH post put patch) do
        assert RequestIdentity.body_method?(method)
      end

      for method <- ~w(GET HEAD DELETE OPTIONS get) do
        refute RequestIdentity.body_method?(method)
      end
    end

    test "handles a missing method" do
      refute RequestIdentity.body_method?(nil)
      refute RequestIdentity.body_method?("")
    end
  end

  describe "build_request/2" do
    test "reconstructs the request map from an exchange" do
      exchange =
        build_exchange(%{
          method: "POST",
          url: "https://api.example.com/person/1?full=true",
          query_params: %{"full" => "true"}
        })

      request = RequestIdentity.build_request(exchange, never_loaded())

      assert request[:method] == "POST"
      assert request[:uri] == "https://api.example.com/person/1?full=true"
      assert request[:headers] == %{"Accept" => "application/json"}
      assert request[:query_string] == "full=true"
      assert request[:scheme] == "https"
      assert request[:host] == "api.example.com"
      assert request[:port] == 443
      assert request[:client_ip] == "127.0.0.1"
    end

    test "the body is lazy — building the request never invokes the loader" do
      request = RequestIdentity.build_request(build_exchange(), never_loaded())
      refute Map.has_key?(request, :body)
    end

    test "query_string falls back to the stored query_params map" do
      exchange =
        build_exchange(%{
          url: "https://api.example.com/person/1",
          query_params: %{"full" => "true"}
        })

      request = RequestIdentity.build_request(exchange, never_loaded())
      assert request[:query_string] == "full=true"
    end
  end

  describe "evaluate/3 — generated test ids" do
    @test_id "11111111-2222-4333-8444-555555555555"
    @test_id_condition %{
      "type" => "header",
      "field" => "REACTIVE-PROXY-TEST-ID",
      "operator" => "equals",
      "value" => @test_id
    }

    # A mock created from an exchange that sent no test id: the id was minted
    # at creation, the condition and stored request carry it, the snapshot's
    # request headers (the exchange's own) do not.
    defp generated_id_mock(extra_conditions \\ %{}) do
      build_mock(%{
        request_headers: %{"Accept" => "application/json", "REACTIVE-PROXY-TEST-ID" => @test_id},
        conditions:
          Map.merge(
            %{
              "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
              "1" => %{
                "type" => "url",
                "operator" => "equals_without_query",
                "pattern" => "https://api.example.com/person/1"
              },
              "2" => @test_id_condition
            },
            extra_conditions
          ),
        source_exchange_snapshot: %{
          "method" => "GET",
          "url" => "https://api.example.com/person/1",
          "request_headers" => %{"Accept" => "application/json"}
        }
      })
    end

    test "live traffic without the header is adoptable, and the id is not what it was paired on" do
      request = RequestIdentity.build_request(build_exchange(), never_loaded())

      assert {:adoptable, explanation} =
               RequestIdentity.evaluate(generated_id_mock(), request,
                 test_body_loader: never_loaded()
               )

      assert explanation["conditions"] == ["method", "url"]
    end

    test "a request that started sending the generated id is adoptable too" do
      exchange =
        build_exchange(%{
          request_headers: %{"Accept" => "application/json", "reactive-proxy-test-id" => @test_id}
        })

      request = RequestIdentity.build_request(exchange, never_loaded())

      assert {:adoptable, _} =
               RequestIdentity.evaluate(generated_id_mock(), request,
                 test_body_loader: never_loaded()
               )
    end

    test "a request addressed to a different test id still fails the gate" do
      exchange =
        build_exchange(%{
          request_headers: %{"Accept" => "application/json", "REACTIVE-PROXY-TEST-ID" => "other"}
        })

      request = RequestIdentity.build_request(exchange, never_loaded())

      assert {:drift, :conditions} =
               RequestIdentity.evaluate(generated_id_mock(), request,
                 test_body_loader: never_loaded()
               )
    end

    test "the other conditions are still enforced" do
      mock =
        generated_id_mock(%{
          "3" => %{
            "type" => "header",
            "field" => "REACTIVE-PROXY-TEST-SEQ",
            "operator" => "equals",
            "value" => "3"
          }
        })

      request = RequestIdentity.build_request(build_exchange(), never_loaded())

      assert {:drift, :conditions} =
               RequestIdentity.evaluate(mock, request, test_body_loader: never_loaded())

      assert {:drift, :query_values} =
               RequestIdentity.evaluate(
                 generated_id_mock(),
                 RequestIdentity.build_request(
                   build_exchange(%{query_params: %{"full" => "true"}}),
                   never_loaded()
                 ),
                 test_body_loader: never_loaded()
               )
    end

    test "an adopted id (the recorded request carried it) is enforced as written" do
      mock =
        generated_id_mock()
        |> put_in(
          [:source_exchange_snapshot, "request_headers"],
          %{"Accept" => "application/json", "Reactive-Proxy-Test-Id" => @test_id}
        )

      request = RequestIdentity.build_request(build_exchange(), never_loaded())

      assert {:drift, :conditions} =
               RequestIdentity.evaluate(mock, request, test_body_loader: never_loaded())
    end

    test "without a source snapshot the condition is enforced as written" do
      for snapshot <- [nil, %{}, %{"request_headers" => nil}] do
        mock = Map.put(generated_id_mock(), :source_exchange_snapshot, snapshot)
        request = RequestIdentity.build_request(build_exchange(), never_loaded())

        assert {:drift, :conditions} =
                 RequestIdentity.evaluate(mock, request, test_body_loader: never_loaded())
      end
    end

    test "a condition stamped `generated` at creation is relaxed without any snapshot" do
      # The stamp travels with the test through export/import, where the
      # source exchange and its snapshot do not — an imported generated-id
      # mock must not fall back to being permanently unadoptable.
      mock =
        generated_id_mock()
        |> Map.put(:source_exchange_snapshot, nil)
        |> put_in([:conditions, "2"], Map.put(@test_id_condition, "generated", true))

      request = RequestIdentity.build_request(build_exchange(), never_loaded())

      assert {:adoptable, explanation} =
               RequestIdentity.evaluate(mock, request, test_body_loader: never_loaded())

      assert explanation["conditions"] == ["method", "url"]

      # Addressed to another test: still a miss, stamp or no stamp.
      other =
        RequestIdentity.build_request(
          build_exchange(%{
            request_headers: %{"Accept" => "application/json", "REACTIVE-PROXY-TEST-ID" => "x"}
          }),
          never_loaded()
        )

      assert {:drift, :conditions} =
               RequestIdentity.evaluate(mock, other, test_body_loader: never_loaded())
    end

    test "the stamp is what `TestIdHeader.condition/2` writes" do
      alias ReactiveProxy.Testing.TestIdHeader

      assert TestIdHeader.condition(@test_id, generated: true) ==
               Map.put(@test_id_condition, "generated", true)

      assert TestIdHeader.condition(@test_id) == @test_id_condition
      assert TestIdHeader.generated_condition?(TestIdHeader.condition(@test_id, generated: true))
      refute TestIdHeader.generated_condition?(TestIdHeader.condition(@test_id))
    end

    test "only an equality condition on the test-id header is relaxed" do
      mock =
        generated_id_mock()
        |> put_in([:conditions, "2", "operator"], "contains")

      request = RequestIdentity.build_request(build_exchange(), never_loaded())

      assert {:drift, :conditions} =
               RequestIdentity.evaluate(mock, request, test_body_loader: never_loaded())
    end
  end

  describe "evaluate/3 — conditions gate" do
    test "a request matching all enabled conditions is adoptable" do
      request = RequestIdentity.build_request(build_exchange(), never_loaded())

      assert {:adoptable, explanation} =
               RequestIdentity.evaluate(build_mock(), request, test_body_loader: never_loaded())

      assert "method" in explanation["conditions"]
      assert "url" in explanation["conditions"]
      assert explanation["query_identity"] == "no_params"
      assert explanation["body_identity"] == "no_body"
    end

    test "a failing condition classifies as :conditions" do
      exchange = build_exchange(%{url: "https://api.example.com/person/2"})
      request = RequestIdentity.build_request(exchange, never_loaded())

      assert {:drift, :conditions} =
               RequestIdentity.evaluate(build_mock(), request, test_body_loader: never_loaded())
    end

    test "disabled conditions are not evaluated" do
      mock =
        build_mock(%{
          conditions: %{
            "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
            "1" => %{
              "type" => "url",
              "operator" => "equals_without_query",
              "pattern" => "https://api.example.com/other",
              "enabled" => false
            }
          }
        })

      request = RequestIdentity.build_request(build_exchange(), never_loaded())

      assert {:adoptable, explanation} =
               RequestIdentity.evaluate(mock, request, test_body_loader: never_loaded())

      refute "url" in explanation["conditions"]
    end

    test "a passing request_body_json assertion is adoptable and loads the body once" do
      mock =
        build_mock(%{
          method: "POST",
          conditions: %{
            "0" => %{"type" => "method", "operator" => "equals", "value" => "POST"},
            "1" => %{
              "type" => "request_body_json",
              "operator" => "json_path",
              "json_path" => "$.type",
              "expected_value" => "order"
            }
          }
        })

      body = ~s({"type":"order"})
      parent = self()

      loader = fn ->
        send(parent, :exchange_body_loaded)
        body
      end

      exchange = build_exchange(%{method: "POST"})
      request = RequestIdentity.build_request(exchange, loader)

      assert {:adoptable, explanation} =
               RequestIdentity.evaluate(mock, request, test_body_loader: fn -> body end)

      assert "request_body_json" in explanation["conditions"]
      assert explanation["body_identity"] == "exact"

      assert_received :exchange_body_loaded
      refute_received :exchange_body_loaded
    end

    test "a failing request_body_json assertion classifies as :conditions" do
      mock =
        build_mock(%{
          method: "POST",
          conditions: %{
            "0" => %{"type" => "method", "operator" => "equals", "value" => "POST"},
            "1" => %{
              "type" => "request_body_json",
              "operator" => "json_path",
              "json_path" => "$.type",
              "expected_value" => "order"
            }
          }
        })

      exchange = build_exchange(%{method: "POST"})
      request = RequestIdentity.build_request(exchange, fn -> ~s({"type":"refund"}) end)

      assert {:drift, :conditions} =
               RequestIdentity.evaluate(mock, request,
                 test_body_loader: fn -> ~s({"type":"order"}) end
               )
    end
  end

  describe "evaluate/3 — query identity" do
    test "equal maps pass with identity level equal" do
      mock = build_mock(%{query_params: %{"page" => "2"}})

      exchange =
        build_exchange(%{
          url: "https://api.example.com/person/1?page=2",
          query_params: %{"page" => "2"}
        })

      request = RequestIdentity.build_request(exchange, never_loaded())

      assert {:adoptable, explanation} =
               RequestIdentity.evaluate(mock, request, test_body_loader: never_loaded())

      assert explanation["query_identity"] == "equal"
    end

    test "both empty passes as no_params" do
      request = RequestIdentity.build_request(build_exchange(), never_loaded())

      assert {:adoptable, %{"query_identity" => "no_params"}} =
               RequestIdentity.evaluate(build_mock(), request, test_body_loader: never_loaded())
    end

    test "a query value mismatch classifies as :query_values" do
      mock = build_mock(%{query_params: %{"page" => "2"}})

      exchange =
        build_exchange(%{
          url: "https://api.example.com/person/1?page=3",
          query_params: %{"page" => "3"}
        })

      request = RequestIdentity.build_request(exchange, never_loaded())

      assert {:drift, :query_values} =
               RequestIdentity.evaluate(mock, request, test_body_loader: never_loaded())
    end

    test "a missing key on either side classifies as :query_values" do
      mock = build_mock(%{query_params: %{"page" => "2"}})
      request = RequestIdentity.build_request(build_exchange(), never_loaded())

      assert {:drift, :query_values} =
               RequestIdentity.evaluate(mock, request, test_body_loader: never_loaded())
    end
  end

  describe "evaluate/3 — body identity ladder" do
    defp post_mock(attrs \\ %{}) do
      build_mock(
        Map.merge(
          %{
            method: "POST",
            conditions: %{
              "0" => %{"type" => "method", "operator" => "equals", "value" => "POST"}
            }
          },
          attrs
        )
      )
    end

    defp evaluate_bodies(mock_body, exchange_body) do
      exchange = build_exchange(%{method: "POST"})
      request = RequestIdentity.build_request(exchange, fn -> exchange_body end)
      RequestIdentity.evaluate(post_mock(), request, test_body_loader: fn -> mock_body end)
    end

    test "identical bytes level exact" do
      assert {:adoptable, %{"body_identity" => "exact"}} =
               evaluate_bodies(~s({"a":1}), ~s({"a":1}))
    end

    test "JSON-decoded equality levels json_equal" do
      assert {:adoptable, %{"body_identity" => "json_equal"}} =
               evaluate_bodies(~s({"a":1,"b":2}), ~s({"b": 2, "a": 1}))
    end

    test "equal key-path sets with different values level structural" do
      assert {:adoptable, %{"body_identity" => "structural"}} =
               evaluate_bodies(~s({"a":1,"b":{"c":2}}), ~s({"a":9,"b":{"c":0}}))
    end

    test "different key-path sets classify as :body" do
      assert {:drift, :body} = evaluate_bodies(~s({"a":1}), ~s({"z":1}))
    end

    test "non-JSON unequal bodies classify as :body" do
      assert {:drift, :body} = evaluate_bodies("field=1", "field=2")
    end

    test "non-JSON identical bodies level exact" do
      assert {:adoptable, %{"body_identity" => "exact"}} = evaluate_bodies("field=1", "field=1")
    end

    test "a missing exchange body classifies as :unknown_body" do
      assert {:drift, :unknown_body} = evaluate_bodies(~s({"a":1}), nil)
    end

    test "a missing mock body classifies as :unknown_body" do
      assert {:drift, :unknown_body} = evaluate_bodies(nil, ~s({"a":1}))
    end

    test "GET requests skip body identity entirely" do
      request = RequestIdentity.build_request(build_exchange(), never_loaded())

      assert {:adoptable, %{"body_identity" => "no_body"}} =
               RequestIdentity.evaluate(build_mock(), request, test_body_loader: never_loaded())
    end
  end
end
