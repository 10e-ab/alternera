defmodule AlterneraProxy.Plugins.Configuration.OverridesTest do
  @moduledoc """
  The one parser behind the Configuration plugin's settings: today's
  vocabulary, the 2025-10 vocabulary it must still read, and what it
  refuses. The first-match merge across pipelines is
  `Pipelines.Runner.merge_directives/1`'s, tested with the runner.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ErrorAnswer
  alias AlterneraProxy.Plugins.Configuration.Overrides
  alias AlterneraProxy.Proxy.Streaming.RetryPolicy

  describe "parse/1" do
    test "reads today's vocabulary under string keys" do
      assert {%{retry_policy: :idempotent, timeout_ms: 5_000, protocol_preference: :http2}, []} =
               Overrides.parse(%{
                 "retry_policy" => "idempotent",
                 "timeout_ms" => 5_000,
                 "protocol_preference" => "http2"
               })
    end

    test "reads atom keys and atom values (an MCP or API caller)" do
      assert {%{retry_policy: :disabled, timeout_ms: 2_000, protocol_preference: :http1}, []} =
               Overrides.parse(%{
                 retry_policy: :disabled,
                 timeout_ms: "2000",
                 protocol_preference: :http1
               })
    end

    test "maps the 2025-10 vocabulary onto today's values" do
      assert {%{retry_policy: :safe}, []} = Overrides.parse(%{"retry_policy" => "safe_methods"})
      assert {%{retry_policy: :disabled}, []} = Overrides.parse(%{"retry_policy" => "none"})

      for old <- ~w(http2_only http2_preferred prefer_http2) do
        assert {%{protocol_preference: :http2}, []} =
                 Overrides.parse(%{"protocol_preference" => old}),
               old
      end

      assert {%{protocol_preference: :http1}, []} =
               Overrides.parse(%{"protocol_preference" => "http1_only"})
    end

    test "empty and tenant-default spellings are no override" do
      assert {%{}, []} =
               Overrides.parse(%{
                 "retry_policy" => "",
                 "timeout_ms" => "",
                 "protocol_preference" => "auto"
               })

      assert {%{}, []} = Overrides.parse(%{"timeout_ms" => nil})
      assert {%{}, []} = Overrides.parse(nil)
      assert {%{}, []} = Overrides.parse(%{"unrelated" => "kept elsewhere"})

      # The three keys accept the same spellings.
      for spelling <- ["auto", "default", "tenant_default", " Default "] do
        assert {%{}, []} = Overrides.parse(%{"timeout_ms" => spelling}), spelling
      end
    end

    test "today's retry policies are RetryPolicy's own list" do
      for policy <- RetryPolicy.policies() do
        assert {%{retry_policy: ^policy}, []} =
                 Overrides.parse(%{"retry_policy" => Atom.to_string(policy)})
      end
    end

    test "reports what it cannot read instead of guessing" do
      assert {%{timeout_ms: 1_000}, invalid} =
               Overrides.parse(%{
                 "retry_policy" => "sometimes",
                 "timeout_ms" => 1_000,
                 "protocol_preference" => "http3"
               })

      assert invalid == [{"retry_policy", "sometimes"}, {"protocol_preference", "http3"}]
    end

    test "timeout must be an integer inside the tenant bounds" do
      {min, max} = Overrides.timeout_bounds()
      assert {%{timeout_ms: ^min}, []} = Overrides.parse(%{"timeout_ms" => min})

      assert {%{timeout_ms: ^max}, []} =
               Overrides.parse(%{"timeout_ms" => Integer.to_string(max)})

      assert {%{}, [{"timeout_ms", 999}]} = Overrides.parse(%{"timeout_ms" => 999})
      assert {%{}, [{"timeout_ms", "1e4"}]} = Overrides.parse(%{"timeout_ms" => "1e4"})
      assert {%{}, [{"timeout_ms", 600_001}]} = Overrides.parse(%{"timeout_ms" => 600_001})
    end
  end

  describe "spool_threshold_bytes" do
    test "is an integer of at least 64 KiB, up to 1 GiB" do
      {min, max} = Overrides.spool_threshold_bounds()
      assert {min, max} == {65_536, 1_073_741_824}

      assert {%{spool_threshold_bytes: ^min}, []} =
               Overrides.parse(%{"spool_threshold_bytes" => min})

      assert {%{spool_threshold_bytes: ^max}, []} =
               Overrides.parse(%{spool_threshold_bytes: Integer.to_string(max)})

      assert {%{}, [{"spool_threshold_bytes", 65_535}]} =
               Overrides.parse(%{"spool_threshold_bytes" => 65_535})

      assert {%{}, [{"spool_threshold_bytes", "lots"}]} =
               Overrides.parse(%{"spool_threshold_bytes" => "lots"})

      assert {%{}, [{"spool_threshold_bytes", 1_073_741_825}]} =
               Overrides.parse(%{"spool_threshold_bytes" => 1_073_741_825})
    end

    test "the no-override spellings keep the tenant's" do
      for spelling <- ["", "auto", "Default", "tenant_default"] do
        assert {%{}, []} = Overrides.parse(%{"spool_threshold_bytes" => spelling}), spelling
      end
    end

    test "is one of the keys, after the other three" do
      assert Overrides.keys() ==
               ~w(retry_policy timeout_ms protocol_preference spool_threshold_bytes
                  large_body_recording record_exchange record_execution
                  response_decompression send_server_timing
                  pipeline_calls_send_traceparent redact_headers redact_query_params
                  redact_request_body redact_response_body error_detail
                  request_body_index response_body_index)
    end

    test "an invalid value is described like the others" do
      assert Overrides.describe_invalid({"spool_threshold_bytes", 10}) ==
               "spool_threshold_bytes=10"
    end
  end

  describe "RetryPolicy.permits?/2" do
    test "the four policies name growing method sets" do
      refute RetryPolicy.permits?(:disabled, "GET")

      assert RetryPolicy.permits?(:safe, "GET")
      assert RetryPolicy.permits?(:safe, "OPTIONS")
      refute RetryPolicy.permits?(:safe, "PUT")

      assert RetryPolicy.permits?(:idempotent, "PUT")
      assert RetryPolicy.permits?(:idempotent, "DELETE")
      refute RetryPolicy.permits?(:idempotent, "POST")

      assert RetryPolicy.permits?(:all_methods, "POST")
      assert RetryPolicy.permits?(:all_methods, "PATCH")
    end
  end

  describe "large_body_recording" do
    test "file and truncate parse to the overflow strategies" do
      assert {%{large_body_recording: :spill_to_file}, []} =
               Overrides.parse(%{"large_body_recording" => "file"})

      assert {%{large_body_recording: :truncate}, []} =
               Overrides.parse(%{large_body_recording: :truncate})
    end

    test "stored/2 gives the spelling back" do
      assert Overrides.stored(:large_body_recording, :spill_to_file) == "file"
      assert Overrides.stored(:large_body_recording, :truncate) == "truncate"
      assert Overrides.stored(:timeout_ms, 5000) == "5000"
    end

    test "the no-override spellings keep the tenant's, anything else is invalid" do
      for spelling <- ["", "auto", "Default", "tenant_default"] do
        assert {%{}, []} = Overrides.parse(%{"large_body_recording" => spelling}), spelling
      end

      assert {%{}, [{"large_body_recording", "spill_to_file"}]} =
               Overrides.parse(%{"large_body_recording" => "spill_to_file"})
    end
  end

  describe "error_detail" do
    test "reads the error answer's three levels, in any case, and atoms" do
      for {raw, level} <- [{"none", :none}, {"Pipeline", :pipeline}, {" full ", :full}] do
        assert {%{error_detail: ^level}, []} = Overrides.parse(%{"error_detail" => raw})
      end

      assert {%{error_detail: :full}, []} = Overrides.parse(%{error_detail: :full})
    end

    test "its values are the error answer's levels" do
      assert Overrides.values("error_detail") ==
               Enum.map(ErrorAnswer.levels(), &Atom.to_string/1)
    end

    test "the no-override spellings keep the tenant's, anything else is invalid" do
      for spelling <- ["", "auto", "default", "tenant_default", nil] do
        assert {%{}, []} = Overrides.parse(%{"error_detail" => spelling}), inspect(spelling)
      end

      assert {%{}, [{"error_detail", "verbose"}]} =
               Overrides.parse(%{"error_detail" => "verbose"})

      assert {%{}, [{"error_detail", 2}]} = Overrides.parse(%{"error_detail" => 2})
    end

    test "stored/2 gives the spelling back" do
      assert Overrides.stored(:error_detail, :pipeline) == "pipeline"
    end
  end

  describe "request_body_index and response_body_index" do
    test "read always and off; auto and blank are no override" do
      for key <- ~w(request_body_index response_body_index) do
        atom = String.to_existing_atom(key)
        assert {%{^atom => :always}, []} = Overrides.parse(%{key => "Always"})
        assert {%{^atom => :off}, []} = Overrides.parse(%{key => "off"})
        assert {%{}, []} = Overrides.parse(%{key => "auto"})
        assert {%{}, []} = Overrides.parse(%{key => ""})
        assert {%{}, [{^key, "sometimes"}]} = Overrides.parse(%{key => "sometimes"})
        assert Overrides.values(key) == ["always", "off"]
      end
    end
  end

  describe "the boolean keys" do
    test "read booleans and the on/off spellings, in any case" do
      for key <- ~w(record_exchange record_execution response_decompression send_server_timing
                   pipeline_calls_send_traceparent) do
        atom = String.to_existing_atom(key)

        for {raw, value} <- [
              {true, true},
              {false, false},
              {"true", true},
              {"FALSE", false},
              {"on", true},
              {" Off ", false},
              {"yes", true},
              {"no", false},
              {true, true}
            ] do
          assert {%{^atom => ^value}, []} = Overrides.parse(%{key => raw}),
                 "#{key} #{inspect(raw)}"
        end
      end
    end

    test "the no-override spellings keep the tenant's, anything else is invalid" do
      for spelling <- ["", "auto", "Default", "tenant_default", nil] do
        assert {%{}, []} = Overrides.parse(%{"record_exchange" => spelling}), inspect(spelling)
      end

      assert {%{}, [{"record_exchange", "maybe"}]} =
               Overrides.parse(%{"record_exchange" => "maybe"})

      assert {%{}, [{"record_execution", 1}]} = Overrides.parse(%{"record_execution" => 1})
    end

    test "values/1 and aliases/1 name the spellings" do
      assert Overrides.values("record_exchange") == ["true", "false"]

      assert Overrides.aliases("record_exchange") == %{
               "on" => "true",
               "yes" => "true",
               "off" => "false",
               "no" => "false"
             }

      assert Overrides.stored(:record_exchange, false) == "false"
    end
  end

  describe "the redaction lists" do
    test "read a list or one string, trimmed, blanks dropped" do
      assert {%{redact_headers: ["x-api-key", "x-token"]}, []} =
               Overrides.parse(%{"redact_headers" => [" x-api-key ", "", "x-token"]})

      assert {%{redact_query_params: ["sig"]}, []} =
               Overrides.parse(%{redact_query_params: "sig"})
    end

    test "an empty list, a blank string or a no-override spelling is no override" do
      for raw <- [[], [""], "", "  ", "auto", "default", nil] do
        assert {%{}, []} = Overrides.parse(%{"redact_headers" => raw}), inspect(raw)
      end
    end

    test "a non-string entry is invalid" do
      assert {%{}, [{"redact_headers", ["a", 1]}]} =
               Overrides.parse(%{"redact_headers" => ["a", 1]})

      assert {%{}, [{"redact_query_params", %{"a" => 1}}]} =
               Overrides.parse(%{"redact_query_params" => %{"a" => 1}})
    end

    test "body patterns must compile, and the error is kept" do
      pattern = ~S("password"\s*:\s*"[^"]*")

      assert {%{redact_request_body: [^pattern]}, []} =
               Overrides.parse(%{"redact_request_body" => [pattern]})

      assert {%{redact_response_body: ["token=\\w+"]}, []} =
               Overrides.parse(%{"redact_response_body" => "token=\\w+"})

      assert {%{}, [{"redact_request_body", ["ok", "(unclosed"], reason}]} =
               Overrides.parse(%{"redact_request_body" => ["ok", "(unclosed"]})

      described =
        Overrides.describe_invalid({"redact_request_body", ["ok", "(unclosed"], reason})

      assert described =~ ~s(redact_request_body="(unclosed")
      assert described =~ "missing"
    end

    test "stored/2 gives the list back" do
      assert Overrides.stored(:redact_headers, ["a", "b"]) == ["a", "b"]
    end
  end
end
