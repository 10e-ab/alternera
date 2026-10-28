defmodule AlterneraProxy.Testing.AutoMockCreatorTest do
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.Assertions.RequestBodyAssertion
  alias AlterneraProxy.Testing.AutoMockCreator
  alias AlterneraProxy.Testing.Test

  setup do
    tenant = create_tenant()
    {:ok, tenant: tenant}
  end

  defp create_exchange(tenant, attrs \\ %{}) do
    defaults = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/users/123",
      status_code: 200,
      request_headers: %{
        "host" => "api.example.com",
        "ALTERNERA-PROXY-TEST-ID" => "test-session-1"
      },
      response_headers: %{
        "content-type" => "application/json",
        "x-custom" => "value"
      },
      response_text_body: ~s({"name":"Alice","age":30}),
      response_content_type: "application/json",
      response_time_us: 50_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    }

    params = Map.merge(defaults, attrs)

    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, params)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  describe "create_test/4 - mock creation" do
    test "creates a mock from an exchange", %{tenant: tenant} do
      exchange = create_exchange(tenant)

      assert {:ok, test} = AutoMockCreator.create_test(exchange.id, "session-1", tenant.id)

      assert test.type == :mock
      assert test.enabled == true
      assert test.status_code == 200
      assert test.response_text_body == ~s({"name":"Alice","age":30})
      assert test.name == "GET https://api.example.com/users/123"
    end

    test "sets conditions for method, path, and test ID header", %{tenant: tenant} do
      exchange = create_exchange(tenant)

      {:ok, test} = AutoMockCreator.create_test(exchange.id, "session-1", tenant.id)

      conditions = test.conditions
      condition_values = Map.values(conditions)

      # Method condition
      assert Enum.any?(condition_values, fn c ->
               c["type"] == "method" and c["value"] == "GET"
             end)

      # Path condition: the host is the Host field
      assert %{"type" => "path", "operator" => "equals", "pattern" => "/users/123"} in condition_values
      assert test.host_pattern == "api.example.com"
      refute Enum.any?(condition_values, &(&1["type"] == "url"))

      # Test ID header condition
      assert Enum.any?(condition_values, fn c ->
               c["type"] == "header" and
                 c["field"] == "ALTERNERA-PROXY-TEST-ID" and
                 c["value"] == "session-1"
             end)
    end

    test "stores the test-id header once, under the casing the client used", %{tenant: tenant} do
      # A plain Map.put/3 of the canonical name would leave the stored request
      # carrying the header twice, and replays would then send it twice.
      exchange =
        create_exchange(tenant, %{
          request_headers: %{
            "host" => "api.example.com",
            "alternera-proxy-test-id" => "session-1"
          }
        })

      {:ok, test} = AutoMockCreator.create_test(exchange.id, "session-1", tenant.id)

      assert test.request_headers["alternera-proxy-test-id"] == "session-1"
      refute Map.has_key?(test.request_headers, "ALTERNERA-PROXY-TEST-ID")
    end

    test "adds SEQ condition when ALTERNERA-PROXY-TEST-SEQ header present", %{tenant: tenant} do
      exchange =
        create_exchange(tenant, %{
          request_headers: %{
            "ALTERNERA-PROXY-TEST-ID" => "session-1",
            "ALTERNERA-PROXY-TEST-SEQ" => "3"
          }
        })

      {:ok, test} = AutoMockCreator.create_test(exchange.id, "session-1", tenant.id)

      condition_values = Map.values(test.conditions)

      assert Enum.any?(condition_values, fn c ->
               c["type"] == "header" and
                 c["field"] == "ALTERNERA-PROXY-TEST-SEQ" and
                 c["value"] == "3"
             end)
    end

    test "filters illegal response headers (transfer-encoding, content-length)", %{
      tenant: tenant
    } do
      exchange =
        create_exchange(tenant, %{
          response_headers: %{
            "content-type" => "application/json",
            "transfer-encoding" => "chunked",
            "content-length" => "42",
            "x-custom" => "keep"
          }
        })

      {:ok, test} = AutoMockCreator.create_test(exchange.id, "session-1", tenant.id)

      refute Map.has_key?(test.response_headers, "transfer-encoding")
      refute Map.has_key?(test.response_headers, "content-length")
      assert test.response_headers["x-custom"] == "keep"
    end

    test "strips content-encoding when the stored body was decompressed", %{tenant: tenant} do
      # The stored body is decoded plaintext; replaying it labeled
      # `content-encoding: gzip` would make clients fail to gunzip it.
      exchange =
        create_exchange(tenant, %{
          response_headers: %{
            "content-type" => "application/json",
            "Content-Encoding" => "gzip"
          },
          response_body_decompressed: true
        })

      {:ok, test} = AutoMockCreator.create_test(exchange.id, "session-1", tenant.id)

      refute Enum.any?(test.response_headers, fn {k, _v} ->
               String.downcase(k) == "content-encoding"
             end)
    end

    test "keeps content-encoding when the stored body was NOT decompressed", %{tenant: tenant} do
      # Decompression disabled → the stored body is the raw compressed bytes;
      # the header still matches the body and must survive for replay.
      exchange =
        create_exchange(tenant, %{
          response_headers: %{
            "content-type" => "application/json",
            "content-encoding" => "gzip"
          },
          response_body_decompressed: false
        })

      {:ok, test} = AutoMockCreator.create_test(exchange.id, "session-1", tenant.id)

      assert test.response_headers["content-encoding"] == "gzip"
    end

    test "applies labels from opts", %{tenant: tenant} do
      exchange = create_exchange(tenant)

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id,
          labels: %{"env" => "staging", "suite" => "regression"}
        )

      assert test.labels["env"] == "staging"
      assert test.labels["suite"] == "regression"
    end

    test "auto-generates host and method labels", %{tenant: tenant} do
      exchange = create_exchange(tenant)

      {:ok, test} = AutoMockCreator.create_test(exchange.id, "session-1", tenant.id)

      assert test.labels["host"] == "api.example.com"
      assert test.labels["method"] == "GET"
    end

    test "matches the exchange's host, and a port that is not the default with a Port condition",
         %{tenant: tenant} do
      {:ok, mock} =
        AutoMockCreator.create_test(create_exchange(tenant).id, "session-1", tenant.id)

      assert mock.host_pattern == "api.example.com"
      refute Enum.any?(Map.values(mock.conditions), &(&1["type"] == "port"))

      exchange = create_exchange(tenant, %{url: "http://localhost:8082/users/123"})
      {:ok, mock} = AutoMockCreator.create_test(exchange.id, "session-2", tenant.id)

      assert mock.host_pattern == "localhost"

      assert %{"type" => "port", "operator" => "equals", "value" => 8082} in Map.values(
               mock.conditions
             )
    end

    test "auto-generates test-id label", %{tenant: tenant} do
      exchange = create_exchange(tenant)

      {:ok, test} = AutoMockCreator.create_test(exchange.id, "my-session", tenant.id)

      assert test.labels["test-id"] == "my-session"
    end

    test "auto-generates test-seq label when ALTERNERA-PROXY-TEST-SEQ header present", %{
      tenant: tenant
    } do
      exchange =
        create_exchange(tenant, %{
          request_headers: %{
            "host" => "api.example.com",
            "ALTERNERA-PROXY-TEST-ID" => "seq-session",
            "ALTERNERA-PROXY-TEST-SEQ" => "7"
          }
        })

      {:ok, test} = AutoMockCreator.create_test(exchange.id, "seq-session", tenant.id)

      assert test.labels["test-seq"] == "7"
    end

    test "omits test-seq label when ALTERNERA-PROXY-TEST-SEQ header absent", %{tenant: tenant} do
      exchange = create_exchange(tenant)

      {:ok, test} = AutoMockCreator.create_test(exchange.id, "no-seq", tenant.id)

      refute Map.has_key?(test.labels || %{}, "test-seq")
    end

    test "returns error for nonexistent exchange", %{tenant: tenant} do
      fake_id = Ecto.UUID.generate()
      result = AutoMockCreator.create_test(fake_id, "session-1", tenant.id)

      assert {:error, _} = result
    end

    test "returns error when exchange has no status code", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{status_code: nil})

      result = AutoMockCreator.create_test(exchange.id, "session-1", tenant.id)
      assert {:error, :no_response} = result
    end
  end

  describe "create_test/4 - URL filtering" do
    test "skips creation when URL matches exclude filter", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{url: "https://api.example.com/health"})

      result =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id, exclude_url: "health")

      assert {:skipped, :excluded} = result
    end

    test "skips creation when URL doesn't match include filter", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{url: "https://api.example.com/admin"})

      result =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id,
          include_url: "/api/users"
        )

      assert {:skipped, :not_included} = result
    end

    test "creates mock when URL matches include filter", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{url: "https://api.example.com/api/users"})

      result =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id,
          include_url: "/api/users"
        )

      assert {:ok, _test} = result
    end

    test "exclude wins over include", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{url: "https://api.example.com/api/users/health"})

      result =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id,
          include_url: "/api",
          exclude_url: "health"
        )

      assert {:skipped, :excluded} = result
    end

    test "invalid regex does not match (skips creation)", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{url: "https://api.example.com/test"})

      # Invalid regex in include_url - should not match, so URL is not included
      result =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id, include_url: "[invalid(")

      assert {:skipped, :not_included} = result
    end
  end

  describe "create_test/4 - URL filters come from a request header" do
    # The compiled-pattern cache is never evicted, so a pattern a client
    # chooses must not go into it.
    test "a filter is not kept in the regex cache", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{url: "https://api.example.com/api/users"})
      include = "/api/users(#{System.unique_integer([:positive])})?"
      exclude = "never#{System.unique_integer([:positive])}"

      assert {:ok, _test} =
               AutoMockCreator.create_test(exchange.id, "session-1", tenant.id,
                 include_url: include,
                 exclude_url: exclude
               )

      for pattern <- [include, exclude] do
        assert :ets.lookup(:pipelines_cache, {:regex, pattern, ""}) == []
      end
    end
  end

  describe "create_test/4 - spy creation" do
    test "creates a spy with assertions when types includes :spy", %{tenant: tenant} do
      exchange =
        create_exchange(tenant, %{
          status_code: 201,
          response_text_body: ~s({"id": 1, "created": true})
        })

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id, types: [:spy])

      assert test.type == :spy
      assert test.assertions != nil
      assert test.assertions != %{}

      assertions = test.assertions["assertions"]
      assert is_list(assertions)

      # Should have status code assertion
      status_assertion = Enum.find(assertions, &(&1["type"] == "status_code"))
      assert status_assertion != nil
      assert status_assertion["value"] == "201"

      # Should have response body assertion
      body_assertion = Enum.find(assertions, &(&1["type"] == "response_body"))
      assert body_assertion != nil
      assert body_assertion["value"] == ~s({"id": 1, "created": true})
    end

    # The spy evaluates the response after the pipelines' response steps, so
    # its body assertion is pinned to the body the client got.
    test "a spy's body assertion takes the rewritten body", %{tenant: tenant} do
      # The recorder writes `rewritten_bodies`; the create action does not
      # accept it, so the exchange view the codecs hand over carries it.
      exchange = create_exchange(tenant, %{response_text_body: ~s({"a":1})})

      view = %{
        exchange
        | rewritten_bodies: %{
            "response" => %{"storage_type" => "inline_text", "text" => ~s({"a":1,"b":2})}
          }
      }

      {:ok, test} =
        AutoMockCreator.create_test_from_view(view, "session-1", tenant.id, types: [:spy])

      body_assertion = Enum.find(test.assertions["assertions"], &(&1["type"] == "response_body"))
      assert body_assertion["value"] == ~s({"a":1,"b":2})
    end

    test "a mock takes the response headers before the steps", %{tenant: tenant} do
      exchange =
        create_exchange(tenant, %{
          response_headers: %{"content-type" => "application/json", "x-trace" => "a, b"},
          original_response: %{
            "headers" => %{"content-type" => "application/json", "x-trace" => "a"}
          }
        })

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id, types: [:mock])

      assert test.response_headers["x-trace"] == "a"
    end

    test "spy without response body gets no response-body assertion", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{response_text_body: nil})

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id, types: [:spy])

      assertions = test.assertions["assertions"]
      assert Enum.find(assertions, &(&1["type"] == "response_body")) == nil
      assert Enum.find(assertions, &(&1["type"] == "status_code")) != nil
    end

    test "spy with empty response body gets no response-body assertion", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{response_text_body: ""})

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id, types: [:spy])

      assertions = test.assertions["assertions"]
      assert Enum.find(assertions, &(&1["type"] == "response_body")) == nil
      assert Enum.find(assertions, &(&1["type"] == "status_code")) != nil
    end
  end

  describe "auto request-body assertions" do
    # Both types keep request assertions under "request" — the editor's Request
    # Assertions panel, folded back in for spies at evaluation time.
    defp request_assertions(test), do: get_in(test.assertions, ["request", "assertions"]) || []

    test "a mock records that the request carried no payload", %{tenant: tenant} do
      exchange = create_exchange(tenant)

      {:ok, mock} = AutoMockCreator.create_test(exchange.id, "no-body", tenant.id)

      assert [%{"type" => "request_body", "operator" => "is_empty"}] = request_assertions(mock)
    end

    test "a mock pins the payload the request carried", %{tenant: tenant} do
      exchange =
        create_exchange(tenant, %{
          method: "POST",
          request_text_body: ~s({"a":1}),
          request_body_size: 7
        })

      {:ok, mock} = AutoMockCreator.create_test(exchange.id, "with-body", tenant.id)

      assert [
               %{
                 "type" => "request_body",
                 "operator" => "equals",
                 "value" => ~s({"a":1}),
                 "normalize_json" => true
               }
             ] = request_assertions(mock)
    end

    test "presence mode stops at whether a payload was sent", %{tenant: tenant} do
      exchange =
        create_exchange(tenant, %{
          method: "POST",
          request_text_body: ~s({"a":1}),
          request_body_size: 7
        })

      {:ok, mock} =
        AutoMockCreator.create_test(exchange.id, "presence-body", tenant.id,
          assert_request_body: :presence
        )

      assert [%{"operator" => "not_empty"} = assertion] = request_assertions(mock)
      refute Map.has_key?(assertion, "value")
    end

    test "a payload that was not recorded as text falls back to presence", %{tenant: tenant} do
      # Binary / file-backed / over-cap bodies leave no text to pin.
      exchange = create_exchange(tenant, %{method: "POST", request_body_size: 4096})

      {:ok, mock} = AutoMockCreator.create_test(exchange.id, "binary-body", tenant.id)

      assert [%{"operator" => "not_empty"}] = request_assertions(mock)
    end

    test "off creates none", %{tenant: tenant} do
      exchange = create_exchange(tenant)

      {:ok, mock} =
        AutoMockCreator.create_test(exchange.id, "off-body", tenant.id, assert_request_body: :off)

      assert request_assertions(mock) == []
      assert mock.assertions == %{}
    end

    test "the skip list suppresses it for one type only", %{tenant: tenant} do
      exchange = create_exchange(tenant)

      {:ok, mock} =
        AutoMockCreator.create_test(exchange.id, "skip-mock", tenant.id,
          types: [:mock],
          assert_request_body_skip: [:mock]
        )

      assert request_assertions(mock) == []

      {:ok, spy} =
        AutoMockCreator.create_test(exchange.id, "skip-mock-not-spy", tenant.id,
          types: [:spy],
          assert_request_body_skip: [:mock]
        )

      assert [%{"operator" => "is_empty"}] = request_assertions(spy)
    end

    test "a spy keeps request and response assertions apart", %{tenant: tenant} do
      exchange =
        create_exchange(tenant, %{
          method: "POST",
          request_text_body: ~s({"a":1}),
          request_body_size: 7
        })

      {:ok, spy} = AutoMockCreator.create_test(exchange.id, "spy-body", tenant.id, types: [:spy])

      response_types = Enum.map(spy.assertions["assertions"], & &1["type"])
      assert "status_code" in response_types
      refute "request_body" in response_types

      assert [%{"type" => "request_body", "operator" => "equals"}] = request_assertions(spy)
    end

    test "a GET spy asserts that the request carried no payload", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{method: "GET"})

      {:ok, spy} = AutoMockCreator.create_test(exchange.id, "get-spy", tenant.id, types: [:spy])

      assert [%{"type" => "request_body", "operator" => "is_empty"}] = request_assertions(spy)
    end

    test "UPDATE re-baselines the assertion when the traffic changes", %{tenant: tenant} do
      exchange1 = create_exchange(tenant, %{method: "POST"})

      {:ok, mock} = AutoMockCreator.create_test(exchange1.id, "rebaseline", tenant.id)
      assert [%{"operator" => "is_empty"}] = request_assertions(mock)

      exchange2 =
        create_exchange(tenant, %{
          method: "POST",
          request_text_body: ~s({"now":"present"}),
          request_body_size: 18
        })

      request_data = %{
        method: "POST",
        scheme: "https",
        host: "api.example.com",
        path: "/users/123",
        headers: %{
          "host" => "api.example.com",
          "alternera-proxy-test-id" => "rebaseline"
        }
      }

      {:ok, updated} =
        AutoMockCreator.update_mock(exchange2.id, "rebaseline", tenant.id,
          request_data: request_data
        )

      reloaded =
        Ash.get!(Test, updated.id, actor: AlterneraProxy.SystemActor.new(), tenant: tenant.id)

      # The auto assertion follows the CURRENT default, so a mock recorded
      # under an older one is upgraded rather than left behind.
      assert [%{"operator" => "equals", "value" => ~s({"now":"present"})}] =
               request_assertions(reloaded)
    end

    test "a non-JSON payload is pinned as exact bytes, not as JSON", %{tenant: tenant} do
      form_body = "username=bob&sku=A1"

      exchange =
        create_exchange(tenant, %{
          method: "POST",
          request_text_body: form_body,
          request_body_size: byte_size(form_body)
        })

      {:ok, mock} = AutoMockCreator.create_test(exchange.id, "form-body", tenant.id)

      # JSON normalization would decode both sides and fail outright here, so
      # the generated assertion would reject the very bytes it was built from.
      assert [
               %{
                 "operator" => "equals",
                 "value" => ^form_body,
                 "normalize_json" => false
               }
             ] = request_assertions(mock)

      assert {:ok, _} =
               RequestBodyAssertion.evaluate(
                 hd(request_assertions(mock)),
                 %{body: form_body},
                 %{}
               )
    end

    test "UPDATE asserts a payload it cannot pin is THERE, not absent", %{tenant: tenant} do
      exchange1 =
        create_exchange(tenant, %{
          method: "POST",
          request_text_body: ~s({"a":1}),
          request_body_size: 7
        })

      {:ok, mock} = AutoMockCreator.create_test(exchange1.id, "unpinnable", tenant.id)
      assert [%{"operator" => "equals"}] = request_assertions(mock)

      # Present, but nothing recordable as text — binary, file-backed, or over
      # the cap. Asserting emptiness here would fail every later request.
      exchange2 =
        create_exchange(tenant, %{
          method: "POST",
          request_binary_body: <<0, 1, 2, 3>>,
          request_body_size: 4
        })

      {:ok, updated} =
        AutoMockCreator.update_mock(exchange2.id, "unpinnable", tenant.id,
          request_data: update_request_data("unpinnable")
        )

      reloaded =
        Ash.get!(Test, updated.id, actor: AlterneraProxy.SystemActor.new(), tenant: tenant.id)

      assert [%{"operator" => "not_empty"} = assertion] = request_assertions(reloaded)
      refute Map.has_key?(assertion, "value")
    end

    test "UPDATE adds the assertion to a mock created without one", %{tenant: tenant} do
      exchange1 = create_exchange(tenant, %{method: "POST"})

      {:ok, mock} =
        AutoMockCreator.create_test(exchange1.id, "was-off", tenant.id, assert_request_body: :off)

      assert [] = request_assertions(mock)

      exchange2 =
        create_exchange(tenant, %{
          method: "POST",
          request_text_body: ~s({"now":"present"}),
          request_body_size: 18
        })

      {:ok, updated} =
        AutoMockCreator.update_mock(exchange2.id, "was-off", tenant.id,
          request_data: update_request_data("was-off"),
          assert_request_body: :auto
        )

      reloaded =
        Ash.get!(Test, updated.id, actor: AlterneraProxy.SystemActor.new(), tenant: tenant.id)

      assert [%{"operator" => "equals", "value" => ~s({"now":"present"})}] =
               request_assertions(reloaded)
    end

    test "UPDATE with the assertion off leaves a mock without one alone", %{tenant: tenant} do
      exchange1 = create_exchange(tenant, %{method: "POST"})

      {:ok, _mock} =
        AutoMockCreator.create_test(exchange1.id, "stays-off", tenant.id,
          assert_request_body: :off
        )

      exchange2 =
        create_exchange(tenant, %{
          method: "POST",
          request_text_body: ~s({"now":"present"}),
          request_body_size: 18
        })

      {:ok, updated} =
        AutoMockCreator.update_mock(exchange2.id, "stays-off", tenant.id,
          request_data: update_request_data("stays-off"),
          assert_request_body: :off
        )

      reloaded =
        Ash.get!(Test, updated.id, actor: AlterneraProxy.SystemActor.new(), tenant: tenant.id)

      assert [] = request_assertions(reloaded)
    end

    defp update_request_data(test_id) do
      %{
        method: "POST",
        scheme: "https",
        host: "api.example.com",
        path: "/users/123",
        headers: %{
          "host" => "api.example.com",
          "alternera-proxy-test-id" => test_id
        }
      }
    end

    test "UPDATE leaves an operator-authored assertion's shape alone", %{tenant: tenant} do
      exchange1 = create_exchange(tenant, %{method: "POST"})

      {:ok, mock} = AutoMockCreator.create_test(exchange1.id, "authored", tenant.id)

      # Stand in for a hand-written assertion: same type, but not our id.
      authored = %{
        "request" => %{
          "combinator" => "and",
          "groups" => [],
          "assertions" => [
            %{
              "id" => "written-by-hand",
              "type" => "request_body",
              "operator" => "not_empty",
              "enabled" => true
            }
          ]
        }
      }

      {:ok, _} =
        mock
        |> Ash.Changeset.for_update(:update, %{assertions: authored}, authorize?: false)
        |> Ash.update(authorize?: false, tenant: tenant.id)

      exchange2 =
        create_exchange(tenant, %{
          method: "POST",
          request_text_body: ~s({"now":"present"}),
          request_body_size: 18
        })

      request_data = %{
        method: "POST",
        scheme: "https",
        host: "api.example.com",
        path: "/users/123",
        headers: %{"host" => "api.example.com", "alternera-proxy-test-id" => "authored"}
      }

      {:ok, updated} =
        AutoMockCreator.update_mock(exchange2.id, "authored", tenant.id,
          request_data: request_data
        )

      reloaded =
        Ash.get!(Test, updated.id, actor: AlterneraProxy.SystemActor.new(), tenant: tenant.id)

      assert [%{"id" => "written-by-hand", "operator" => "not_empty"} = assertion] =
               request_assertions(reloaded)

      refute Map.has_key?(assertion, "value")
    end
  end

  describe "spy request assertions reach the evaluator" do
    alias AlterneraProxy.Testing.TestExecutor

    test "a request assertion stored under \"request\" is evaluated" do
      spy = %{
        id: Ash.UUID.generate(),
        name: "spy",
        environment_id: nil,
        assertions: %{
          "combinator" => "and",
          "groups" => [],
          "assertions" => [
            %{"id" => "s1", "type" => "status_code", "operator" => "equals", "value" => "200"}
          ],
          "request" => %{
            "combinator" => "and",
            "groups" => [],
            "assertions" => [
              %{"id" => "r1", "type" => "request_body", "operator" => "not_empty"}
            ]
          }
        }
      }

      response = %{status: 200, headers: %{}, body: "ok"}

      # No request body: the request-side assertion must fail the spy.
      assert {:failure, _results, _dur, _t, _req, _resp, _tid} =
               TestExecutor.evaluate_assertions_post_response(spy, %{}, response, 1_000, nil)

      # With one, it passes.
      assert {:success, _results, _dur, _t, _req, _resp, _tid} =
               TestExecutor.evaluate_assertions_post_response(
                 spy,
                 %{body: ~s({"a":1})},
                 response,
                 1_000,
                 nil
               )
    end
  end

  describe "create_test/4 - type determination" do
    test "creates spy when types is [:spy]", %{tenant: tenant} do
      exchange = create_exchange(tenant)

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id, types: [:spy])

      assert test.type == :spy
    end

    test "mock_url match creates mock even with both types", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{url: "https://api.example.com/api/mock-this"})

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id,
          types: [:mock, :spy],
          mock_url: "mock-this",
          spy_url: "spy-this"
        )

      assert test.type == :mock
    end

    test "spy_url match creates spy", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{url: "https://api.example.com/api/spy-this"})

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id,
          types: [:mock, :spy],
          mock_url: "mock-this",
          spy_url: "spy-this"
        )

      assert test.type == :spy
    end

    test "mock_url wins over spy_url when both match", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{url: "https://api.example.com/api/both-match"})

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id,
          types: [:mock, :spy],
          mock_url: "both",
          spy_url: "both"
        )

      assert test.type == :mock
    end

    test "defaults to mock when neither URL filter matches", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{url: "https://api.example.com/api/no-match"})

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id,
          types: [:mock, :spy],
          mock_url: "WONTMATCH",
          spy_url: "ALSOWONTMATCH"
        )

      assert test.type == :mock
    end
  end

  describe "create_test/4 - spy selection by sequence step" do
    # The instrumenting policy stamps ALTERNERA-PROXY-TEST-SEQ on every backend call the
    # entry request fans out to; the entry request itself carries none.
    defp seq_exchange(tenant, seq, attrs \\ %{}) do
      headers =
        %{"host" => "api.example.com", "ALTERNERA-PROXY-TEST-ID" => "test-session-1"}
        |> then(fn h ->
          if seq, do: Map.put(h, "ALTERNERA-PROXY-TEST-SEQ", seq), else: h
        end)

      create_exchange(tenant, Map.put(attrs, :request_headers, headers))
    end

    test "entry request with no seq matches the null token", %{tenant: tenant} do
      exchange = seq_exchange(tenant, nil)

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id,
          types: [:mock, :spy],
          spy_seq: "null"
        )

      assert test.type == :spy
    end

    test "a downstream call carrying a seq does not match the null token", %{tenant: tenant} do
      exchange = seq_exchange(tenant, "1")

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id,
          types: [:mock, :spy],
          spy_seq: "null"
        )

      assert test.type == :mock
    end

    test "spy_url and spy_seq narrow each other (same host, downstream call)", %{tenant: tenant} do
      # SPY-URL alone would make this a spy; the seq filter excludes it because
      # the call is not the entry request.
      exchange = seq_exchange(tenant, "1", %{url: "https://api.example.com/api/orders"})

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id,
          types: [:mock, :spy],
          spy_url: "api.example.com",
          spy_seq: "null"
        )

      assert test.type == :mock
    end

    test "spy_url and spy_seq both matching creates a spy", %{tenant: tenant} do
      exchange = seq_exchange(tenant, nil, %{url: "https://api.example.com/api/orders"})

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id,
          types: [:mock, :spy],
          spy_url: "api.example.com",
          spy_seq: "null"
        )

      assert test.type == :spy
    end

    test "a token list matches each of its members", %{tenant: tenant} do
      for seq <- ["1", "22.1"] do
        exchange = seq_exchange(tenant, seq, %{url: "https://api.example.com/step/#{seq}"})

        {:ok, test} =
          AutoMockCreator.create_test(exchange.id, "session-#{seq}", tenant.id,
            types: [:mock, :spy],
            spy_seq: "1, 22.1"
          )

        assert test.type == :spy, "seq #{seq} should have matched the token list"
      end
    end

    test "seq matching is exact — no prefix or numeric widening", %{tenant: tenant} do
      for seq <- ["2", "22"] do
        exchange = seq_exchange(tenant, seq, %{url: "https://api.example.com/step/#{seq}"})

        {:ok, test} =
          AutoMockCreator.create_test(exchange.id, "session-#{seq}", tenant.id,
            types: [:mock, :spy],
            spy_seq: "1,22.1"
          )

        assert test.type == :mock, "seq #{seq} should not have matched the token list"
      end
    end

    test "mock_url wins even when the spy conditions match", %{tenant: tenant} do
      exchange = seq_exchange(tenant, nil, %{url: "https://api.example.com/api/static"})

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id,
          types: [:mock, :spy],
          mock_url: "/api/static",
          spy_url: "api.example.com",
          spy_seq: "null"
        )

      assert test.type == :mock
    end

    test "spy_url alone is unchanged by the new filter", %{tenant: tenant} do
      exchange = seq_exchange(tenant, "1", %{url: "https://api.example.com/api/spy-this"})

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "session-1", tenant.id,
          types: [:mock, :spy],
          spy_url: "spy-this"
        )

      assert test.type == :spy
    end
  end

  describe "create_test/4 - creation depth" do
    # The CREATE header travels with the request, so mocking one API also minted
    # mocks for every backend THAT api called, and so on to the leaves. The seq
    # header's dots are the nesting, so they are the depth.
    defp depth_exchange(tenant, seq, attrs) do
      headers =
        %{"host" => "api.example.com", "ALTERNERA-PROXY-TEST-ID" => "depth"}
        |> then(fn h -> if seq, do: Map.put(h, "ALTERNERA-PROXY-TEST-SEQ", seq), else: h end)

      create_exchange(tenant, Map.merge(%{request_headers: headers}, attrs))
    end

    test "call_depth/1 counts the seq's nesting" do
      assert AutoMockCreator.call_depth(nil) == 0
      assert AutoMockCreator.call_depth("") == 0
      assert AutoMockCreator.call_depth("22") == 1
      assert AutoMockCreator.call_depth("22.1") == 2
      assert AutoMockCreator.call_depth("22.1.3") == 3
    end

    test "a call within the limit is created", %{tenant: tenant} do
      exchange = depth_exchange(tenant, "22", %{url: "https://api.example.com/lvl1"})

      assert {:ok, test} =
               AutoMockCreator.create_test(exchange.id, "depth", tenant.id, create_max_depth: 1)

      assert test.type == :mock
    end

    test "a call past the limit is skipped", %{tenant: tenant} do
      exchange = depth_exchange(tenant, "22.1", %{url: "https://api.example.com/lvl2"})

      assert {:skipped, :too_deep} =
               AutoMockCreator.create_test(exchange.id, "depth", tenant.id, create_max_depth: 1)
    end

    test "the entry request is depth 0 and survives a limit of 0", %{tenant: tenant} do
      entry = depth_exchange(tenant, nil, %{url: "https://api.example.com/entry"})
      nested = depth_exchange(tenant, "1", %{url: "https://api.example.com/called"})

      assert {:ok, _} =
               AutoMockCreator.create_test(entry.id, "depth", tenant.id, create_max_depth: 0)

      assert {:skipped, :too_deep} =
               AutoMockCreator.create_test(nested.id, "depth", tenant.id, create_max_depth: 0)
    end

    test "no limit means every depth is created, as before", %{tenant: tenant} do
      exchange = depth_exchange(tenant, "22.1.3.4", %{url: "https://api.example.com/deep"})

      assert {:ok, _} = AutoMockCreator.create_test(exchange.id, "depth", tenant.id)
    end

    test "a string depth from the header is accepted", %{tenant: tenant} do
      # The header is carried raw off the hot path, so the creator is where
      # "1" becomes 1.
      exchange = depth_exchange(tenant, "22.1", %{url: "https://api.example.com/lvl2"})

      assert {:skipped, :too_deep} =
               AutoMockCreator.create_test(exchange.id, "depth", tenant.id, create_max_depth: "1")

      shallow = depth_exchange(tenant, "22", %{url: "https://api.example.com/lvl1"})

      assert {:ok, _} =
               AutoMockCreator.create_test(shallow.id, "depth", tenant.id,
                 create_max_depth: " 1 "
               )
    end

    test "an unreadable limit refuses to record rather than recording everything",
         %{tenant: tenant} do
      # Failing OPEN here would produce exactly the runaway the header exists to
      # prevent, and silently — the client never sees the proxy's log.
      exchange = depth_exchange(tenant, "22.1.3", %{url: "https://api.example.com/deep"})

      for bad <- ["two", "-1", "2.5", ""] do
        assert {:skipped, :invalid_max_depth} =
                 AutoMockCreator.create_test(exchange.id, "depth", tenant.id,
                   create_max_depth: bad
                 ),
               "#{inspect(bad)} must not be read as 'no limit'"
      end
    end

    test "empty seq components do not inflate the depth" do
      # A seq built by string-joining can end in a separator; reading "22." as
      # depth 3 would skip a level the operator asked to keep.
      assert AutoMockCreator.call_depth("22.") == 1
      assert AutoMockCreator.call_depth("22..1") == 2
      assert AutoMockCreator.call_depth(".") == 0
    end

    test "the depth gate wins over the URL filters", %{tenant: tenant} do
      # Ordering matters: a too-deep call must be skipped as too_deep, not
      # reported as an include-miss, or the debug log points at the wrong knob.
      exchange = depth_exchange(tenant, "22.1", %{url: "https://api.example.com/deep"})

      assert {:skipped, :too_deep} =
               AutoMockCreator.create_test(exchange.id, "depth", tenant.id,
                 create_max_depth: 1,
                 include_url: "api.example.com"
               )
    end
  end

  describe "create_test/4 - idempotency" do
    test "skips creation when matching test already exists", %{tenant: tenant} do
      exchange = create_exchange(tenant)

      # First create should succeed
      {:ok, _test} = AutoMockCreator.create_test(exchange.id, "session-1", tenant.id)

      # Create a new exchange with same pattern
      exchange2 =
        create_exchange(tenant, %{
          request_headers: %{
            "host" => "api.example.com",
            "ALTERNERA-PROXY-TEST-ID" => "session-1"
          }
        })

      # request_data uses atom keys matching TestMatcher's expected format
      request_data = %{
        method: "GET",
        scheme: "https",
        host: "api.example.com",
        path: "/users/123",
        headers: %{
          "host" => "api.example.com",
          "alternera-proxy-test-id" => "session-1"
        }
      }

      result =
        AutoMockCreator.create_test(exchange2.id, "session-1", tenant.id,
          request_data: request_data
        )

      assert {:skipped, :already_exists} = result
    end

    test "existing mock does not block spy creation with same test_id", %{tenant: tenant} do
      # Create a mock
      exchange1 = create_exchange(tenant, %{url: "https://api.example.com/mock-endpoint"})

      {:ok, mock} =
        AutoMockCreator.create_test(exchange1.id, "shared-id", tenant.id, types: [:mock])

      assert mock.type == :mock

      # Now create a spy with same test_id but different URL
      exchange2 =
        create_exchange(tenant, %{
          url: "https://api.example.com/spy-endpoint",
          request_headers: %{
            "host" => "api.example.com",
            "ALTERNERA-PROXY-TEST-ID" => "shared-id"
          }
        })

      request_data = %{
        method: "GET",
        scheme: "https",
        host: "api.example.com",
        path: "/spy-endpoint",
        headers: %{
          "host" => "api.example.com",
          "alternera-proxy-test-id" => "shared-id"
        }
      }

      result =
        AutoMockCreator.create_test(exchange2.id, "shared-id", tenant.id,
          types: [:spy],
          request_data: request_data
        )

      assert {:ok, spy} = result
      assert spy.type == :spy

      # Verify both exist
      tests = Ash.read!(Test, actor: AlterneraProxy.SystemActor.new(), tenant: tenant.id)
      types = Enum.map(tests, & &1.type) |> Enum.sort()
      assert types == [:mock, :spy]
    end

    test "same test_id + different URL creates a second mock (one mock per endpoint)",
         %{tenant: tenant} do
      # A single test_id groups a whole call flow (a primary request plus the
      # upstream sub-calls it triggers). Each DISTINCT endpoint must get its
      # own mock — dedup is per-request, not per-test_id. Regression for the
      # bug where only the first sub-call created a mock.
      exchange1 = create_exchange(tenant, %{url: "https://api.example.com/primary"})

      {:ok, m1} =
        AutoMockCreator.create_test(exchange1.id, "flow-id", tenant.id, types: [:mock])

      assert m1.type == :mock

      exchange2 =
        create_exchange(tenant, %{
          url: "https://api.example.com/sub-call",
          request_headers: %{
            "host" => "api.example.com",
            "ALTERNERA-PROXY-TEST-ID" => "flow-id"
          }
        })

      request_data = %{
        method: "GET",
        scheme: "https",
        host: "api.example.com",
        path: "/sub-call",
        headers: %{
          "host" => "api.example.com",
          "alternera-proxy-test-id" => "flow-id"
        }
      }

      result =
        AutoMockCreator.create_test(exchange2.id, "flow-id", tenant.id,
          types: [:mock],
          request_data: request_data
        )

      assert {:ok, m2} = result
      assert m2.type == :mock

      tests = Ash.read!(Test, actor: AlterneraProxy.SystemActor.new(), tenant: tenant.id)
      assert length(tests) == 2, "expected two mocks (one per endpoint), got #{length(tests)}"
    end

    test "existing spy blocks duplicate spy creation with same test_id", %{tenant: tenant} do
      # Create a spy
      exchange1 = create_exchange(tenant)
      {:ok, spy} = AutoMockCreator.create_test(exchange1.id, "spy-only", tenant.id, types: [:spy])
      assert spy.type == :spy

      # Try to create another spy with same test_id
      exchange2 =
        create_exchange(tenant, %{
          request_headers: %{
            "host" => "api.example.com",
            "ALTERNERA-PROXY-TEST-ID" => "spy-only"
          }
        })

      request_data = %{
        method: "GET",
        scheme: "https",
        host: "api.example.com",
        path: "/users/123",
        headers: %{
          "host" => "api.example.com",
          "alternera-proxy-test-id" => "spy-only"
        }
      }

      result =
        AutoMockCreator.create_test(exchange2.id, "spy-only", tenant.id,
          types: [:spy],
          request_data: request_data
        )

      assert {:skipped, :already_exists} = result
    end
  end

  describe "delete_mocks/3" do
    test "deletes tests matching the test_id header condition", %{tenant: tenant} do
      exchange = create_exchange(tenant)
      {:ok, test} = AutoMockCreator.create_test(exchange.id, "delete-me", tenant.id)

      assert {:ok, 1} = AutoMockCreator.delete_mocks("delete-me", tenant.id)

      # Verify test is deleted
      assert {:error, _} =
               Ash.get(Test, test.id,
                 actor: AlterneraProxy.SystemActor.new(),
                 tenant: tenant.id
               )
    end

    test "does not delete tests with different test_id", %{tenant: tenant} do
      exchange1 = create_exchange(tenant)
      {:ok, _test1} = AutoMockCreator.create_test(exchange1.id, "keep-me", tenant.id)

      exchange2 =
        create_exchange(tenant, %{
          url: "https://api.example.com/other",
          request_headers: %{"ALTERNERA-PROXY-TEST-ID" => "delete-me"}
        })

      {:ok, _test2} = AutoMockCreator.create_test(exchange2.id, "delete-me", tenant.id)

      assert {:ok, 1} = AutoMockCreator.delete_mocks("delete-me", tenant.id)

      # Original test should still exist
      tests =
        Ash.read!(Test, actor: AlterneraProxy.SystemActor.new(), tenant: tenant.id)

      assert length(tests) == 1

      assert hd(tests).name =~ "keep-me" or
               Enum.any?(Map.values(hd(tests).conditions), &(&1["value"] == "keep-me"))
    end

    test "returns 0 when no matching tests found", %{tenant: tenant} do
      assert {:ok, 0} = AutoMockCreator.delete_mocks("nonexistent", tenant.id)
    end

    test "filters by type when types option provided", %{tenant: tenant} do
      exchange = create_exchange(tenant)

      {:ok, _mock} =
        AutoMockCreator.create_test(exchange.id, "filter-type", tenant.id, types: [:mock])

      exchange2 =
        create_exchange(tenant, %{
          url: "https://api.example.com/spy-endpoint",
          request_headers: %{"ALTERNERA-PROXY-TEST-ID" => "filter-type"}
        })

      {:ok, _spy} =
        AutoMockCreator.create_test(exchange2.id, "filter-type", tenant.id, types: [:spy])

      # Only delete spies
      assert {:ok, 1} = AutoMockCreator.delete_mocks("filter-type", tenant.id, [:spy])

      # Mock should still exist
      tests = Ash.read!(Test, actor: AlterneraProxy.SystemActor.new(), tenant: tenant.id)
      assert length(tests) == 1
      assert hd(tests).type == :mock
    end
  end

  describe "update_mock/4" do
    test "updates mock response data from new exchange", %{tenant: tenant} do
      # Create initial mock
      exchange1 =
        create_exchange(tenant, %{
          response_text_body: ~s({"version": 1})
        })

      {:ok, mock} = AutoMockCreator.create_test(exchange1.id, "update-test", tenant.id)
      assert mock.response_text_body == ~s({"version": 1})

      # Create new exchange with updated response
      exchange2 =
        create_exchange(tenant, %{
          status_code: 201,
          response_text_body: ~s({"version": 2})
        })

      # Build request_data matching the mock's conditions
      request_data = %{
        method: "GET",
        scheme: "https",
        host: "api.example.com",
        path: "/users/123",
        headers: %{
          "host" => "api.example.com",
          "alternera-proxy-test-id" => "update-test"
        }
      }

      result =
        AutoMockCreator.update_mock(exchange2.id, "update-test", tenant.id,
          request_data: request_data
        )

      assert {:ok, updated} = result
      assert updated.response_text_body == ~s({"version": 2})
      assert updated.status_code == 201
    end

    test "merges new labels with existing labels", %{tenant: tenant} do
      exchange1 = create_exchange(tenant)

      {:ok, _mock} =
        AutoMockCreator.create_test(exchange1.id, "label-test", tenant.id,
          labels: %{"env" => "dev"}
        )

      exchange2 = create_exchange(tenant)

      request_data = %{
        method: "GET",
        scheme: "https",
        host: "api.example.com",
        path: "/users/123",
        headers: %{
          "host" => "api.example.com",
          "alternera-proxy-test-id" => "label-test"
        }
      }

      {:ok, updated} =
        AutoMockCreator.update_mock(exchange2.id, "label-test", tenant.id,
          request_data: request_data,
          labels: %{"suite" => "regression"}
        )

      assert updated.labels["env"] == "dev"
      assert updated.labels["suite"] == "regression"
    end

    test "auto-generates test-id label on update", %{tenant: tenant} do
      exchange1 = create_exchange(tenant)
      {:ok, _mock} = AutoMockCreator.create_test(exchange1.id, "id-label-test", tenant.id)

      exchange2 = create_exchange(tenant)

      request_data = %{
        method: "GET",
        scheme: "https",
        host: "api.example.com",
        path: "/users/123",
        headers: %{
          "host" => "api.example.com",
          "alternera-proxy-test-id" => "id-label-test"
        }
      }

      {:ok, updated} =
        AutoMockCreator.update_mock(exchange2.id, "id-label-test", tenant.id,
          request_data: request_data
        )

      assert updated.labels["test-id"] == "id-label-test"
    end

    test "auto-generates test-seq label on update when SEQ header present", %{tenant: tenant} do
      exchange1 = create_exchange(tenant)
      {:ok, _mock} = AutoMockCreator.create_test(exchange1.id, "seq-label-test", tenant.id)

      exchange2 =
        create_exchange(tenant, %{
          request_headers: %{
            "host" => "api.example.com",
            "ALTERNERA-PROXY-TEST-ID" => "seq-label-test",
            "ALTERNERA-PROXY-TEST-SEQ" => "42"
          }
        })

      request_data = %{
        method: "GET",
        scheme: "https",
        host: "api.example.com",
        path: "/users/123",
        headers: %{
          "host" => "api.example.com",
          "alternera-proxy-test-id" => "seq-label-test"
        }
      }

      {:ok, updated} =
        AutoMockCreator.update_mock(exchange2.id, "seq-label-test", tenant.id,
          request_data: request_data
        )

      assert updated.labels["test-seq"] == "42"
    end

    test "returns error when no matching test found", %{tenant: tenant} do
      exchange = create_exchange(tenant)

      request_data = %{
        method: "GET",
        scheme: "https",
        host: "api.example.com",
        path: "/nonexistent",
        headers: %{"alternera-proxy-test-id" => "no-match"}
      }

      result =
        AutoMockCreator.update_mock(exchange.id, "no-match", tenant.id,
          request_data: request_data
        )

      assert {:error, :not_found} = result
    end

    test "returns error when no request_data provided", %{tenant: tenant} do
      exchange = create_exchange(tenant)
      result = AutoMockCreator.update_mock(exchange.id, "test-id", tenant.id)

      assert {:error, :not_found} = result
    end

    test "adds SEQ condition if present in request but missing from mock", %{tenant: tenant} do
      # Create mock without SEQ
      exchange1 = create_exchange(tenant)
      {:ok, mock} = AutoMockCreator.create_test(exchange1.id, "seq-test", tenant.id)

      # Verify no SEQ condition yet
      refute Enum.any?(Map.values(mock.conditions), fn c ->
               c["field"] == "ALTERNERA-PROXY-TEST-SEQ"
             end)

      # Update with exchange that has SEQ header
      exchange2 =
        create_exchange(tenant, %{
          request_headers: %{
            "ALTERNERA-PROXY-TEST-ID" => "seq-test",
            "ALTERNERA-PROXY-TEST-SEQ" => "5"
          }
        })

      request_data = %{
        method: "GET",
        scheme: "https",
        host: "api.example.com",
        path: "/users/123",
        headers: %{
          "host" => "api.example.com",
          "alternera-proxy-test-id" => "seq-test"
        }
      }

      {:ok, updated} =
        AutoMockCreator.update_mock(exchange2.id, "seq-test", tenant.id,
          request_data: request_data
        )

      assert Enum.any?(Map.values(updated.conditions), fn c ->
               c["type"] == "header" and
                 c["field"] == "ALTERNERA-PROXY-TEST-SEQ" and
                 c["value"] == "5"
             end)
    end

    test "updates spy assertion values", %{tenant: tenant} do
      exchange1 =
        create_exchange(tenant, %{
          status_code: 200,
          response_text_body: ~s({"old": true})
        })

      {:ok, spy} =
        AutoMockCreator.create_test(exchange1.id, "spy-update", tenant.id, types: [:spy])

      assert spy.type == :spy

      exchange2 =
        create_exchange(tenant, %{
          status_code: 201,
          response_text_body: ~s({"new": true})
        })

      request_data = %{
        method: "GET",
        scheme: "https",
        host: "api.example.com",
        path: "/users/123",
        headers: %{
          "host" => "api.example.com",
          "alternera-proxy-test-id" => "spy-update"
        }
      }

      {:ok, updated} =
        AutoMockCreator.update_mock(exchange2.id, "spy-update", tenant.id,
          request_data: request_data
        )

      assertions = updated.assertions["assertions"]
      status_assertion = Enum.find(assertions, &(&1["type"] == "status_code"))
      body_assertion = Enum.find(assertions, &(&1["type"] == "response_body"))

      assert status_assertion["value"] == "201"
      assert body_assertion["value"] == ~s({"new": true})
    end

    test "returns not_found when types filter excludes the matched test", %{tenant: tenant} do
      exchange = create_exchange(tenant)

      {:ok, _mock} =
        AutoMockCreator.create_test(exchange.id, "type-mismatch", tenant.id, types: [:mock])

      exchange2 = create_exchange(tenant)

      request_data = %{
        method: "GET",
        scheme: "https",
        host: "api.example.com",
        path: "/users/123",
        headers: %{
          "host" => "api.example.com",
          "alternera-proxy-test-id" => "type-mismatch"
        }
      }

      result =
        AutoMockCreator.update_mock(exchange2.id, "type-mismatch", tenant.id,
          request_data: request_data,
          types: [:spy]
        )

      assert {:error, :not_found} = result
    end
  end

  describe "create_mock/4 (backward compat)" do
    test "delegates to create_test with types: [:mock]", %{tenant: tenant} do
      exchange = create_exchange(tenant)

      {:ok, test} = AutoMockCreator.create_mock(exchange.id, "compat-test", tenant.id)

      assert test.type == :mock
    end
  end

  describe "strip_mock_response_headers" do
    setup %{tenant: tenant} do
      # The cache is what `Settings` reads; the row alone is not enough.
      AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
      :ok
    end

    @with_cookie %{
      "content-type" => "application/json",
      "Set-Cookie" => "session=abc123"
    }

    test "an auto-created mock does not keep set-cookie", %{tenant: tenant} do
      exchange =
        create_exchange(tenant, %{
          request_headers: %{
            "host" => "api.example.com",
            "ALTERNERA-PROXY-TEST-ID" => "strip-mock-test"
          },
          response_headers: @with_cookie
        })

      {:ok, test} = AutoMockCreator.create_test(exchange.id, "strip-mock-test", tenant.id)

      # Auto mode builds its own params but must not disagree with the operator
      # surfaces about what a mock may serve.
      refute Map.has_key?(test.response_headers, "Set-Cookie")
      assert test.response_headers["content-type"] == "application/json"
    end

    test "an auto-created spy keeps it", %{tenant: tenant} do
      exchange =
        create_exchange(tenant, %{
          request_headers: %{
            "host" => "api.example.com",
            "ALTERNERA-PROXY-TEST-ID" => "strip-spy-test"
          },
          response_headers: @with_cookie
        })

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "strip-spy-test", tenant.id, types: [:spy])

      assert test.type == :spy
      assert test.response_headers["Set-Cookie"] == "session=abc123"
    end

    test "an auto-created spy keeps reserved names too", %{tenant: tenant} do
      # A spy's stored headers are the reference `ResponseDiffer` compares live
      # samples against, and live samples carry `Connection: keep-alive` from
      # an H1 upstream — `connection` is not in the differ's volatile list, so
      # a reference stripped of it would report phantom drift on every check.
      exchange =
        create_exchange(tenant, %{
          request_headers: %{
            "host" => "api.example.com",
            "ALTERNERA-PROXY-TEST-ID" => "spy-reserved-test"
          },
          response_headers: %{
            "content-type" => "application/json",
            "Connection" => "keep-alive"
          }
        })

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "spy-reserved-test", tenant.id, types: [:spy])

      assert test.response_headers["Connection"] == "keep-alive"
      assert test.response_headers["content-type"] == "application/json"
    end
  end

  describe "redacted response headers" do
    test "are not stored on an auto-created mock", %{tenant: tenant} do
      exchange =
        create_exchange(tenant, %{
          request_headers: %{
            "host" => "api.example.com",
            "ALTERNERA-PROXY-TEST-ID" => "redacted-resp-test"
          },
          response_headers: %{
            "Content-Type" => "application/json",
            "Set-Cookie" => "[REDACTED]"
          }
        })

      {:ok, test} = AutoMockCreator.create_test(exchange.id, "redacted-resp-test", tenant.id)

      refute Map.has_key?(test.response_headers, "Set-Cookie")
      assert test.response_headers["Content-Type"] == "application/json"
    end
  end

  describe "credential headers" do
    # Auto mode used to apply a strip list of its own here, which the four
    # operator-driven surfaces never had — the same exchange produced a mock
    # carrying `Authorization` from the monitor and one without it from a control
    # header. Whether a credential is stored at all is `DataRedactor`'s call,
    # made once before the exchange row was written.
    test "stores the recorded request headers as recorded", %{tenant: tenant} do
      exchange =
        create_exchange(tenant, %{
          request_headers: %{
            "host" => "api.example.com",
            "ALTERNERA-PROXY-TEST-ID" => "sensitive-test",
            "Authorization" => "Bearer secret-token",
            "Cookie" => "session=abc123",
            "X-Api-Key" => "sk-1234",
            "Accept" => "application/json"
          }
        })

      {:ok, test} = AutoMockCreator.create_test(exchange.id, "sensitive-test", tenant.id)

      assert test.request_headers["Authorization"] == "Bearer secret-token"
      assert test.request_headers["Cookie"] == "session=abc123"
      assert test.request_headers["X-Api-Key"] == "sk-1234"

      assert test.request_headers["host"] == "api.example.com"
      assert test.request_headers["Accept"] == "application/json"
      assert Map.has_key?(test.request_headers, "ALTERNERA-PROXY-TEST-ID")
    end

    test "inherits the redacted value when the exchange was redacted", %{tenant: tenant} do
      # What a redacting tenant's exchange row actually holds: `DataRedactor`
      # replaced the value before storage, so there is nothing left to strip.
      exchange =
        create_exchange(tenant, %{
          request_headers: %{
            "host" => "api.example.com",
            "ALTERNERA-PROXY-TEST-ID" => "redacted-test",
            "Authorization" => "[REDACTED]",
            "Accept" => "application/json"
          }
        })

      {:ok, test} = AutoMockCreator.create_test(exchange.id, "redacted-test", tenant.id)

      assert test.request_headers["Authorization"] == "[REDACTED]"
    end
  end

  describe "non-numeric condition keys" do
    test "update adds SEQ condition even when existing keys are non-numeric", %{tenant: tenant} do
      exchange1 = create_exchange(tenant)
      {:ok, mock} = AutoMockCreator.create_test(exchange1.id, "nonnum-test", tenant.id)

      # Manually add a non-numeric key to conditions to simulate edge case
      non_numeric_conditions =
        mock.conditions
        |> Map.put("method_check", %{
          "type" => "method",
          "operator" => "equals",
          "value" => "GET"
        })

      Ash.update!(mock, %{conditions: non_numeric_conditions},
        actor: AlterneraProxy.SystemActor.new(),
        tenant: tenant.id
      )

      # Now update with a SEQ header — should not crash on non-numeric keys
      exchange2 =
        create_exchange(tenant, %{
          request_headers: %{
            "ALTERNERA-PROXY-TEST-ID" => "nonnum-test",
            "ALTERNERA-PROXY-TEST-SEQ" => "1"
          }
        })

      result =
        AutoMockCreator.update_mock(exchange2.id, "nonnum-test", tenant.id,
          request_data: %{
            method: "GET",
            scheme: "https",
            host: "api.example.com",
            path: "/users/123",
            headers: %{"alternera-proxy-test-id" => "nonnum-test"}
          }
        )

      assert {:ok, updated} = result

      assert Enum.any?(Map.values(updated.conditions), fn c ->
               c["type"] == "header" and
                 c["field"] == "ALTERNERA-PROXY-TEST-SEQ" and
                 c["value"] == "1"
             end)
    end
  end

  describe "find_test_by_test_id error handling" do
    test "update_mock returns :not_found for nonexistent tenant", %{tenant: _tenant} do
      # Use a fake tenant_id that doesn't exist — Ash.read should fail gracefully
      result =
        AutoMockCreator.update_mock(
          Ash.UUID.generate(),
          "test-id",
          Ash.UUID.generate()
        )

      # The exchange does not exist under the (also-nonexistent) tenant. Depending
      # on the read path this surfaces either as the normalized `:not_found` tuple
      # or as the underlying Ash NotFound error — both mean "no such exchange".
      assert match?({:error, :not_found}, result) or
               match?({:error, %Ash.Error.Invalid{}}, result),
             "expected a not-found result, got: #{inspect(result)}"
    end
  end

  describe "create_test/4 - response delay" do
    test "defaults response_delay_ms to 0 when no delay option", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{response_time_us: 500_000})

      {:ok, test} = AutoMockCreator.create_test(exchange.id, "no-delay", tenant.id)

      assert test.response_delay_ms == 0
    end

    test "sets response_delay_ms from real response time when delay: :real", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{response_time_us: 2_500_000})

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "real-delay", tenant.id, delay: :real)

      assert test.response_delay_ms == 2500
    end

    test "sets explicit response_delay_ms when delay is an integer", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{response_time_us: 500_000})

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "explicit-delay", tenant.id, delay: 1000)

      assert test.response_delay_ms == 1000
    end

    test "sets delay to 0 when delay: :real but response_time_us is nil", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{response_time_us: nil})

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "nil-time", tenant.id, delay: :real)

      assert test.response_delay_ms == 0
    end

    test "sets delay to 0 ms when delay: 0", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{response_time_us: 500_000})

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "zero-delay", tenant.id, delay: 0)

      assert test.response_delay_ms == 0
    end

    test "sets delay on spy type as well", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{response_time_us: 3_000_000})

      {:ok, test} =
        AutoMockCreator.create_test(exchange.id, "spy-delay", tenant.id,
          types: [:spy],
          delay: :real
        )

      assert test.type == :spy
      assert test.response_delay_ms == 3000
    end
  end

  describe "update_mock/4 - response delay" do
    test "resets response_delay_ms to 0 when delay opt is absent", %{tenant: tenant} do
      exchange1 = create_exchange(tenant, %{response_time_us: 1_000_000})

      {:ok, mock} =
        AutoMockCreator.create_test(exchange1.id, "keep-delay", tenant.id, delay: 500)

      assert mock.response_delay_ms == 500

      exchange2 = create_exchange(tenant, %{response_time_us: 2_000_000})

      request_data = %{
        method: "GET",
        scheme: "https",
        host: "api.example.com",
        path: "/users/123",
        headers: %{
          "host" => "api.example.com",
          "alternera-proxy-test-id" => "keep-delay"
        }
      }

      {:ok, updated} =
        AutoMockCreator.update_mock(exchange2.id, "keep-delay", tenant.id,
          request_data: request_data
        )

      # update_mock loads with restricted select — reload to check delay
      reloaded =
        Ash.get!(Test, updated.id,
          actor: AlterneraProxy.SystemActor.new(),
          tenant: tenant.id
        )

      assert reloaded.response_delay_ms == 0
    end

    test "updates response_delay_ms when delay: :real", %{tenant: tenant} do
      exchange1 = create_exchange(tenant)
      {:ok, _mock} = AutoMockCreator.create_test(exchange1.id, "update-delay", tenant.id)

      exchange2 = create_exchange(tenant, %{response_time_us: 750_000})

      request_data = %{
        method: "GET",
        scheme: "https",
        host: "api.example.com",
        path: "/users/123",
        headers: %{
          "host" => "api.example.com",
          "alternera-proxy-test-id" => "update-delay"
        }
      }

      {:ok, updated} =
        AutoMockCreator.update_mock(exchange2.id, "update-delay", tenant.id,
          request_data: request_data,
          delay: :real
        )

      reloaded =
        Ash.get!(Test, updated.id,
          actor: AlterneraProxy.SystemActor.new(),
          tenant: tenant.id
        )

      assert reloaded.response_delay_ms == 750
    end

    test "updates response_delay_ms with explicit integer", %{tenant: tenant} do
      exchange1 = create_exchange(tenant)
      {:ok, _mock} = AutoMockCreator.create_test(exchange1.id, "int-delay", tenant.id)

      exchange2 = create_exchange(tenant)

      request_data = %{
        method: "GET",
        scheme: "https",
        host: "api.example.com",
        path: "/users/123",
        headers: %{
          "host" => "api.example.com",
          "alternera-proxy-test-id" => "int-delay"
        }
      }

      {:ok, updated} =
        AutoMockCreator.update_mock(exchange2.id, "int-delay", tenant.id,
          request_data: request_data,
          delay: 200
        )

      reloaded =
        Ash.get!(Test, updated.id,
          actor: AlterneraProxy.SystemActor.new(),
          tenant: tenant.id
        )

      assert reloaded.response_delay_ms == 200
    end
  end
end
