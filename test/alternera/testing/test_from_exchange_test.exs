defmodule Alternera.Testing.TestFromExchangeTest do
  @moduledoc """
  The default labels a test built from an exchange carries.

  A test created by hand used to carry no labels at all, so it was absent from
  the test list's tree view and from every label filter — while the mock the
  proxy created from the very same call was labelled. `default_labels/2` is the
  one builder both paths use.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.SettingsCache
  alias Alternera.Testing.{TestFromExchange, TestIdHeader}

  doctest Alternera.Testing.TestFromExchange, import: true

  # Every field `params/4` reads, so a test can hand it a plain map.
  defp full_exchange(overrides \\ %{}) do
    %{
      id: "11111111-1111-1111-1111-111111111111",
      method: "GET",
      url: "https://api.example.com/users/123?page=2",
      request_headers: %{"host" => "api.example.com"},
      query_params: %{"page" => "2"},
      request_text_body: nil,
      request_binary_body: nil,
      request_body_file_path: nil,
      request_content_type: nil,
      request_body_size: nil,
      request_storage_type: nil,
      request_is_truncated: false,
      status_code: 200,
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"ok": true}),
      response_binary_body: nil,
      response_body_file_path: nil,
      response_content_type: "application/json",
      response_body_size: 12,
      response_storage_type: nil,
      response_is_truncated: false,
      response_time_us: 50_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    }
    |> Map.merge(overrides)
  end

  defp exchange(overrides \\ %{}) do
    Map.merge(
      %{
        method: "GET",
        url: "https://api.example.com/users/123?page=2",
        request_headers: %{"host" => "api.example.com"}
      },
      overrides
    )
  end

  describe "host_pattern" do
    # The Host field takes no port: one that is not the scheme's default is
    # a Port condition.
    test "a mock or spy gets the exchange's host, and a Port condition for a port that is not the default" do
      for type <- [:mock, :spy],
          {url, host, port} <- [
            {"https://API.example.com/users/1", "api.example.com", nil},
            {"https://api.example.com:443/users/1", "api.example.com", nil},
            {"https://api.example.com:8443/users/1", "api.example.com", 8443},
            {"http://localhost:8082/users/1", "localhost", 8082}
          ] do
        params = TestFromExchange.params(full_exchange(%{url: url}), type, "tenant-1")
        assert params.host_pattern == host, "#{type} #{url}"

        port_conditions =
          params.conditions |> Map.values() |> Enum.filter(&(&1["type"] == "port"))

        expected =
          if port, do: [%{"type" => "port", "operator" => "equals", "value" => port}], else: []

        assert port_conditions == expected, "#{type} #{url}"
      end
    end

    test "a probe gets no host" do
      assert TestFromExchange.params(full_exchange(), :probe, "tenant-1").host_pattern == nil
    end
  end

  describe "reserved_header?/1" do
    test "covers the headers the proxy owns on the wire, case-insensitively" do
      for name <- ~w(content-length transfer-encoding date connection keep-alive
                     host upgrade te trailer proxy-connection proxy-authenticate
                     proxy-authorization) do
        assert TestFromExchange.reserved_header?(name)
        assert TestFromExchange.reserved_header?(String.upcase(name))
      end
    end

    test "covers alternera-* control headers whatever their casing" do
      assert TestFromExchange.reserved_header?("ALTERNERA-TEST-ID")
      assert TestFromExchange.reserved_header?("alternera-test-seq")
      assert TestFromExchange.reserved_header?("Alternera-Anything")
    end

    test "leaves ordinary headers alone" do
      for name <- ["Accept", "content-type", "user-agent", "Authorization", "X-Trace-Id"] do
        refute TestFromExchange.reserved_header?(name)
      end
    end

    test "accepts an atom key" do
      assert TestFromExchange.reserved_header?(:"content-length")
      refute TestFromExchange.reserved_header?(:accept)
    end

    test "drops exactly these from a test's response headers" do
      params =
        TestFromExchange.params(
          full_exchange(%{
            response_headers: %{
              "Content-Type" => "application/json",
              "Content-Length" => "12",
              "Date" => "Mon, 01 Jan 2026 00:00:00 GMT",
              "ALTERNERA-PIPELINE-APPLIED" => "1",
              "X-Trace-Id" => "abc"
            }
          }),
          :mock,
          "tenant-1"
        )

      assert params.response_headers == %{
               "Content-Type" => "application/json",
               "X-Trace-Id" => "abc"
             }
    end

    test "a spy keeps reserved names — its headers are a diff reference" do
      # A spy never serves its stored response headers; they are what
      # `ResponseDiffer` compares live samples against, and live samples carry
      # `Connection: keep-alive` from an H1 upstream on every exchange. A
      # reference stripped of it would report a phantom "added" header forever.
      headers = %{
        "Content-Type" => "application/json",
        "Connection" => "keep-alive",
        "Keep-Alive" => "timeout=5",
        "Date" => "Mon, 01 Jan 2026 00:00:00 GMT"
      }

      params =
        TestFromExchange.params(
          full_exchange(%{response_headers: headers}),
          :spy,
          "tenant-1"
        )

      assert params.response_headers == headers
    end
  end

  describe "strip_mock_response_headers" do
    setup do
      tenant =
        create_tenant(%{
          name: "Strip Tenant #{System.unique_integer([:positive])}",
          strip_mock_response_headers: ["set-cookie", "X-Internal-Trace"]
        })

      # The cache is what `Settings` reads; the row alone is not enough.
      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
      {:ok, tenant: tenant}
    end

    @stripped %{
      "Content-Type" => "application/json",
      "Set-Cookie" => "session=abc123",
      "X-Internal-Trace" => "t-1",
      "X-Trace-Id" => "keep-me"
    }

    test "a mock does not keep a listed header", %{tenant: tenant} do
      params =
        TestFromExchange.params(
          full_exchange(%{response_headers: @stripped}),
          :mock,
          tenant.id
        )

      # Listed names go, whatever their casing on the wire.
      refute Map.has_key?(params.response_headers, "Set-Cookie")
      refute Map.has_key?(params.response_headers, "X-Internal-Trace")

      assert params.response_headers == %{
               "Content-Type" => "application/json",
               "X-Trace-Id" => "keep-me"
             }
    end

    test "a spy keeps everything", %{tenant: tenant} do
      params =
        TestFromExchange.params(
          full_exchange(%{response_headers: @stripped}),
          :spy,
          tenant.id
        )

      # A spy never serves these — they are the reference `ResponseDiffer`
      # compares live traffic against, so stripping would only create drift.
      assert params.response_headers == @stripped
    end

    test "a tenant with an empty list keeps everything" do
      tenant =
        create_tenant(%{
          name: "No Strip Tenant #{System.unique_integer([:positive])}",
          strip_mock_response_headers: []
        })

      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      params =
        TestFromExchange.params(full_exchange(%{response_headers: @stripped}), :mock, tenant.id)

      assert params.response_headers == @stripped
    end

    test "defaults to stripping set-cookie for a tenant that configured nothing" do
      tenant = create_tenant(%{name: "Default Tenant #{System.unique_integer([:positive])}"})
      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      assert tenant.strip_mock_response_headers == ["set-cookie"]

      params =
        TestFromExchange.params(full_exchange(%{response_headers: @stripped}), :mock, tenant.id)

      refute Map.has_key?(params.response_headers, "Set-Cookie")
      assert params.response_headers["X-Internal-Trace"] == "t-1"
    end

    test "falls back to the default list when the tenant is not cached" do
      # A settings-cache miss (boot window, unknown tenant) must fail closed:
      # the configured default still strips set-cookie rather than silently
      # letting a mock keep a captured session cookie.
      params =
        TestFromExchange.params(
          full_exchange(%{response_headers: @stripped}),
          :mock,
          Ecto.UUID.generate()
        )

      refute Map.has_key?(params.response_headers, "Set-Cookie")
      assert params.response_headers["X-Internal-Trace"] == "t-1"
    end
  end

  describe "content-encoding on a decompressed body" do
    @decompressed_headers %{
      "Content-Type" => "application/json",
      "Content-Encoding" => "gzip"
    }

    test "a mock drops it — the stored body is plaintext" do
      params =
        TestFromExchange.params(
          full_exchange(%{
            response_headers: @decompressed_headers,
            response_body_decompressed: true
          }),
          :mock,
          "tenant-1"
        )

      assert params.response_headers == %{"Content-Type" => "application/json"}
    end

    test "a mock keeps it when the stored body was NOT decompressed" do
      params =
        TestFromExchange.params(
          full_exchange(%{
            response_headers: @decompressed_headers,
            response_body_decompressed: false
          }),
          :mock,
          "tenant-1"
        )

      assert params.response_headers["Content-Encoding"] == "gzip"
    end

    test "a spy keeps it — live samples carry the same recorded shape" do
      params =
        TestFromExchange.params(
          full_exchange(%{
            response_headers: @decompressed_headers,
            response_body_decompressed: true
          }),
          :spy,
          "tenant-1"
        )

      assert params.response_headers["Content-Encoding"] == "gzip"
    end
  end

  describe "response_content_encoding — the coding a mock re-applies at serve time" do
    defp encoding_for(type, overrides) do
      TestFromExchange.params(full_exchange(overrides), type, "tenant-1").response_content_encoding
    end

    test "a mock built from a decompressed body remembers the origin's coding" do
      assert encoding_for(:mock, %{
               response_headers: %{"Content-Encoding" => "gzip"},
               response_body_decompressed: true
             }) == "gzip"
    end

    test "the coding is normalized to what the executor compresses with" do
      assert encoding_for(:mock, %{
               response_headers: %{"content-encoding" => " X-Gzip "},
               response_body_decompressed: true
             }) == "gzip"

      assert encoding_for(:mock, %{
               response_headers: %{"content-encoding" => "BR"},
               response_body_decompressed: true
             }) == "br"
    end

    test "a coding the executor cannot produce yields nil" do
      assert encoding_for(:mock, %{
               response_headers: %{"content-encoding" => "compress"},
               response_body_decompressed: true
             }) == nil
    end

    test "a body stored as recorded replays with its own header, so nil" do
      assert encoding_for(:mock, %{
               response_headers: %{"content-encoding" => "gzip"},
               response_body_decompressed: false
             }) == nil
    end

    test "an uncompressed origin response yields nil" do
      assert encoding_for(:mock, %{response_body_decompressed: true}) == nil
    end

    test "spies and probes never carry one" do
      overrides = %{
        response_headers: %{"content-encoding" => "gzip"},
        response_body_decompressed: true
      }

      assert encoding_for(:spy, overrides) == nil
      assert encoding_for(:probe, overrides) == nil
    end
  end

  describe "redacted response headers" do
    test "are not stored on a test built from a redacted exchange" do
      params =
        TestFromExchange.params(
          full_exchange(%{
            response_headers: %{
              "Content-Type" => "application/json",
              "Set-Cookie" => "[REDACTED]",
              "X-Trace-Id" => "abc"
            }
          }),
          :mock,
          "tenant-1"
        )

      # A mock cannot serve `Set-Cookie: [REDACTED]` — that is a placeholder,
      # not a cookie. Dropped here so the stored test matches what it sends.
      assert params.response_headers == %{
               "Content-Type" => "application/json",
               "X-Trace-Id" => "abc"
             }
    end

    test "a header redacted to a marker list is dropped from a mock too" do
      # The recorder folds a repeated header into a list and redaction maps
      # every element to the marker. `X-Session-Token` is not in any strip
      # list, so the redaction drop is the only thing standing between the
      # marker and the stored mock.
      params =
        TestFromExchange.params(
          full_exchange(%{
            response_headers: %{
              "Content-Type" => "application/json",
              "X-Session-Token" => ["[REDACTED]", "[REDACTED]"]
            }
          }),
          :mock,
          "tenant-1"
        )

      assert params.response_headers == %{"Content-Type" => "application/json"}
    end

    test "a spy keeps the marker — sampled exchanges are redacted the same way" do
      # The staleness checker compares the spy's reference against STORED
      # exchange rows, which the same tenant list redacted at recording time —
      # `[REDACTED]` on both sides is a match. A reference with the header
      # dropped instead would report a phantom "added" diff on every check.
      headers = %{
        "Content-Type" => "application/json",
        "X-Session-Token" => ["[REDACTED]", "[REDACTED]"]
      }

      params =
        TestFromExchange.params(
          full_exchange(%{response_headers: headers}),
          :spy,
          "tenant-1"
        )

      assert params.response_headers == headers
    end

    test "a repeated set-cookie with real values is kept on a spy" do
      params =
        TestFromExchange.params(
          full_exchange(%{
            response_headers: %{"Set-Cookie" => ["session=abc123", "csrf=xyz"]}
          }),
          :spy,
          "tenant-1"
        )

      assert params.response_headers == %{"Set-Cookie" => ["session=abc123", "csrf=xyz"]}
    end

    test "a redacted body is kept as recorded" do
      params =
        TestFromExchange.params(
          full_exchange(%{response_text_body: ~s({"token": "[REDACTED]", "id": 7})}),
          :mock,
          "tenant-1"
        )

      # Deliberate: dropping a key would change the body's shape, and the
      # redacted body is still structurally valid.
      assert params.response_text_body == ~s({"token": "[REDACTED]", "id": 7})
    end

    test "a real value is kept" do
      # An unlisted header: the uncached tenant falls back to the default
      # strip list, which covers set-cookie only.
      params =
        TestFromExchange.params(
          full_exchange(%{response_headers: %{"X-Request-Id" => "abc123"}}),
          :mock,
          "tenant-1"
        )

      assert params.response_headers == %{"X-Request-Id" => "abc123"}
    end
  end

  describe "default_labels/2" do
    test "labels the host, path, method and test id" do
      assert TestFromExchange.default_labels(exchange(), "cart-42") == %{
               "host" => "api.example.com",
               "path" => "/users/123",
               "method" => "GET",
               "test-id" => "cart-42"
             }
    end

    test "labels a URL without a path as /" do
      assert TestFromExchange.default_labels(exchange(%{url: "https://api.example.com"}), nil)[
               "path"
             ] == "/"
    end

    test "labels the sequence position, whatever the header's casing" do
      labels =
        exchange(%{request_headers: %{"alternera-test-seq" => "3"}})
        |> TestFromExchange.default_labels("cart-42")

      assert labels["test-seq"] == "3"
    end

    test "omits the test id when the test carries none" do
      labels = TestFromExchange.default_labels(exchange(), nil)

      refute Map.has_key?(labels, "test-id")
      assert labels["host"] == "api.example.com"
    end

    test "omits a label rather than storing it blank" do
      labels =
        exchange(%{
          method: "",
          url: "/relative/path",
          request_headers: %{"ALTERNERA-TEST-SEQ" => ""}
        })
        |> TestFromExchange.default_labels("cart-42")

      assert labels == %{"path" => "/relative/path", "test-id" => "cart-42"}
    end
  end

  describe "params/4 labels" do
    test "labels a test id the request actually sent" do
      params =
        full_exchange(%{
          request_headers: %{"host" => "api.example.com", "alternera-test-id" => "cart-42"}
        })
        |> TestFromExchange.params(:mock, "tenant-1")

      assert params.labels["test-id"] == "cart-42"
    end

    test "does not label the id it minted for a request that sent none" do
      params = TestFromExchange.params(full_exchange(), :mock, "tenant-1")

      # The minted id is a suggestion to start sending, so it belongs on the
      # condition and the stored request — but as a label it would be unique to
      # this one test, making the `test-id` grouping a node per test.
      refute Map.has_key?(params.labels, "test-id")

      assert params.labels == %{
               "host" => "api.example.com",
               "path" => "/users/123",
               "method" => "GET"
             }

      assert %{"2" => %{"type" => "header", "value" => minted}} = params.conditions
      assert is_binary(minted)
    end
  end

  describe "params/4 path condition" do
    test "matches on the path with its query; the host is the Host field" do
      params = TestFromExchange.params(full_exchange(), :mock, "tenant-1")

      assert params.conditions["1"] == %{
               "type" => "path",
               "operator" => "equals",
               "pattern" => "/users/123?page=2"
             }

      assert params.host_pattern == "api.example.com"
      refute Enum.any?(Map.values(params.conditions), &(&1["type"] == "url"))
    end

    test "path_condition/1 reads a bare host as /" do
      assert TestFromExchange.path_condition("https://api.example.com")["pattern"] == "/"
      assert TestFromExchange.path_condition(nil)["pattern"] == "/"
    end
  end

  describe "params/4 test-id condition" do
    test "the call depth header is no condition: matching never sees it" do
      params =
        full_exchange(%{
          request_headers: %{"alternera-depth" => "3", "alternera-env" => "staging"}
        })
        |> TestFromExchange.params(:mock, "tenant-1")

      fields = params.conditions |> Map.values() |> Enum.map(& &1["field"])
      assert "alternera-env" in fields
      refute "alternera-depth" in fields
      assert TestFromExchange.creation_instruction_header?("Alternera-Depth")
    end

    test "migration headers are no condition: the next run sends other values" do
      headers = %{
        "ALTERNERA-MIGRATION-ID" => "run-1",
        "alternera-migration-seq" => "2.1",
        "alternera-test-id" => "cart-42",
        "alternera-test-seq" => "2",
        "alternera-env" => "staging"
      }

      for type <- [:mock, :spy] do
        params =
          TestFromExchange.params(full_exchange(%{request_headers: headers}), type, "tenant-1")

        fields =
          for %{"type" => "header", "field" => field} <- Map.values(params.conditions),
              do: String.downcase(field)

        assert Enum.sort(fields) == ["alternera-env", "alternera-test-id", "alternera-test-seq"]

        # The recorded request is kept as it was.
        assert params.request_headers["ALTERNERA-MIGRATION-ID"] == "run-1"
      end
    end

    test "minted and adopted ids get the same condition" do
      minted = TestFromExchange.params(full_exchange(), :mock, "tenant-1").conditions["2"]

      adopted =
        full_exchange(%{
          request_headers: %{"host" => "api.example.com", "alternera-test-id" => "cart-42"}
        })
        |> TestFromExchange.params(:mock, "tenant-1")
        |> Map.fetch!(:conditions)
        |> Map.fetch!("2")

      assert adopted == TestIdHeader.condition("cart-42")
      assert Map.delete(minted, "value") == Map.delete(adopted, "value")
      refute Map.has_key?(minted, "generated")
    end
  end

  describe "params/4 with a pinned :test_id" do
    test "binds the mock to the id the caller passed" do
      # The create-from-exchange modal shows the id before creating, and
      # resolving mints a new UUID per call — so without pinning, the created
      # mock would be bound to an id other than the one displayed and copied.
      params = TestFromExchange.params(full_exchange(), :mock, "tenant-1", test_id: "shown-id")

      assert params.conditions["2"] == %{
               "type" => "header",
               "field" => "ALTERNERA-TEST-ID",
               "operator" => "equals",
               "value" => "shown-id"
             }

      assert params.request_headers["ALTERNERA-TEST-ID"] == "shown-id"
    end

    test "a probe still carries none, whatever was passed" do
      params = TestFromExchange.params(full_exchange(), :probe, "tenant-1", test_id: "shown-id")

      assert params.conditions == %{}
      refute Map.has_key?(params.request_headers || %{}, "ALTERNERA-TEST-ID")
    end

    test "a blank pin falls back to resolving, rather than storing an empty id" do
      params = TestFromExchange.params(full_exchange(), :mock, "tenant-1", test_id: "")

      assert %{"value" => resolved} = params.conditions["2"]
      assert {:ok, _uuid} = Ecto.UUID.cast(resolved)
    end

    test "pinning the id the request already sent still labels it as adopted" do
      exchange =
        full_exchange(%{
          request_headers: %{"host" => "api.example.com", "alternera-test-id" => "cart-42"}
        })

      params = TestFromExchange.params(exchange, :mock, "tenant-1", test_id: "cart-42")

      assert params.labels["test-id"] == "cart-42"
      assert params.request_headers == exchange.request_headers
    end
  end

  describe "the defaults the modal prefills with" do
    test "default_priority/0 is the priority params/4 would have used" do
      assert TestFromExchange.default_priority() ==
               TestFromExchange.params(full_exchange(), :mock, "tenant-1").priority
    end
  end

  # A mock's answer goes through the matched pipelines' response steps when
  # it is served, so a mock is built from the response before them; a spy
  # evaluates the response after them, as the client got it.
  describe "an exchange a pipeline's response steps changed" do
    @after_steps %{"content-type" => "application/json", "x-trace" => "a, b"}
    @before_steps %{"content-type" => "application/json", "x-trace" => "a"}

    test "a mock takes the headers before the steps" do
      params =
        TestFromExchange.params(
          full_exchange(%{
            response_headers: @after_steps,
            original_response: %{"headers" => @before_steps}
          }),
          :mock,
          "tenant-1"
        )

      assert params.response_headers == @before_steps
    end

    test "a mock reads the coding to re-apply from the headers before the steps" do
      exchange =
        full_exchange(%{
          response_headers: %{"content-type" => "application/json"},
          original_response: %{"headers" => %{"content-encoding" => "gzip"}},
          response_body_decompressed: true
        })

      assert TestFromExchange.response_content_encoding(exchange, :mock) == "gzip"
    end

    test "a mock takes the recorded headers when no step changed them" do
      params =
        TestFromExchange.params(
          full_exchange(%{response_headers: @after_steps, original_response: nil}),
          :mock,
          "tenant-1"
        )

      assert params.response_headers == @after_steps
    end

    test "a spy keeps the headers the client got" do
      params =
        TestFromExchange.params(
          full_exchange(%{
            response_headers: @after_steps,
            original_response: %{"headers" => @before_steps}
          }),
          :spy,
          "tenant-1"
        )

      assert params.response_headers == @after_steps
    end

    test "the client's body is the rewritten one when there is one" do
      exchange =
        full_exchange(%{
          response_text_body: ~s({"a":1}),
          rewritten_bodies: %{
            "response" => %{"storage_type" => "inline_text", "text" => ~s({"a":1,"b":2})}
          }
        })

      assert TestFromExchange.client_response_text_body(exchange) == ~s({"a":1,"b":2})

      assert TestFromExchange.client_response_text_body(
               full_exchange(%{response_text_body: ~s({"a":1}), rewritten_bodies: nil})
             ) == ~s({"a":1})
    end

    # The mock keeps the upstream's body; its own serving rewrites it again.
    test "a mock keeps the body before the steps" do
      params =
        TestFromExchange.params(
          full_exchange(%{
            response_text_body: ~s({"a":1}),
            rewritten_bodies: %{
              "response" => %{"storage_type" => "inline_text", "text" => ~s({"a":1,"b":2})}
            }
          }),
          :mock,
          "tenant-1"
        )

      assert params.response_text_body == ~s({"a":1})
    end
  end
end
