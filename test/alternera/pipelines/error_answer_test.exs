defmodule Alternera.Pipelines.ErrorAnswerTest do
  @moduledoc """
  `Pipelines.ErrorAnswer`: the OData error a pipeline failure that
  nothing answered is answered with. The bodies are those of
  `specs/065-pipeline-error-response/contracts/examples.md`.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.ErrorAnswer
  alias Alternera.Pipelines.Runner.Error

  @id "0199f0c4-7a10-7c3e-9d2b-3f2a1c9e4b11"
  @json "application/json"

  @erp_url "https://erp.example.test:443/main/erpapplications/projection/v1/PartHandling.svc/PartCatalogSet(PartNo='100000001D')"

  defp erp_404 do
    Error.new("http_status", "the call answered 404",
      status: 404,
      step_id: "item",
      step: %{
        "id" => "item",
        "plugin" => "request",
        "description" => nil,
        "pipeline_id" => "p1",
        "pipeline_name" => "erp · get item"
      },
      request: %{"method" => "GET", "url" => @erp_url, "query" => %{}},
      response: %{
        "status" => 404,
        "headers" => %{"content-type" => "application/json", "x-backend" => "erp-7"},
        "content_type" => "application/json",
        "body" => %{
          "error" => %{"code" => "ODP_RESOURCE_NOTFOUND", "message" => "Resource not found."}
        },
        "body_truncated" => false
      }
    )
  end

  defp body(error, level, content_type \\ @json),
    do: ErrorAnswer.build(error, level, @id, content_type).body

  describe "examples.md" do
    test "§1: an upstream 404 at none" do
      answer = ErrorAnswer.build(erp_404(), :none, @id, @json)

      assert answer.status == 404
      assert answer.content_type == @json
      assert answer.headers == [{"Content-Type", @json}, {"Content-Language", "en"}]

      assert answer.body ==
               ~s({"error":{"code":"http_status","message":"The upstream answered 404 Not Found.","innererror":{"request_id":"#{@id}","innererror":{"code":"ODP_RESOURCE_NOTFOUND","status":404}}}})
    end

    test "§2: the same at pipeline" do
      assert body(erp_404(), :pipeline) ==
               ~s({"error":{"code":"http_status","message":"the call answered 404","innererror":{"request_id":"#{@id}","pipeline":"erp · get item","step":{"id":"item","plugin":"request"},"innererror":{"code":"ODP_RESOURCE_NOTFOUND","status":404}}}})
    end

    test "§3: the same at full" do
      assert body(erp_404(), :full) ==
               ~s({"error":{"code":"http_status","message":"the call answered 404","innererror":{"request_id":"#{@id}","pipeline":"erp · get item","step":{"id":"item","plugin":"request"},"request":{"method":"GET","url":"#{@erp_url}"},"innererror":{"code":"ODP_RESOURCE_NOTFOUND","status":404,"message":"Resource not found."}}}})
    end

    test "§4: an upstream 503 whose body is not JSON" do
      error = %{
        erp_404()
        | message: "the call answered 503",
          status: 503,
          response: %{"status" => 503, "body" => "<html>down</html>"}
      }

      answer = ErrorAnswer.build(error, :none, @id, @json)
      assert answer.status == 502

      assert answer.body ==
               ~s({"error":{"code":"http_status","message":"The upstream answered 503 Service Unavailable.","innererror":{"request_id":"#{@id}","innererror":{"code":"SERVICE_UNAVAILABLE","status":503}}}})
    end

    test "§5: Google's 403 at full, a secret as its reference" do
      error =
        Error.new("http_status", "the call answered 403",
          status: 403,
          step: %{
            "id" => "languages",
            "plugin" => "request",
            "pipeline_name" => "google · languages"
          },
          request: %{
            "method" => "GET",
            "url" => "https://translation.googleapis.com:443/language/translate/v2/languages",
            "query" => %{"key" => "{{secret.GOOGLE_TRANSLATE_APIKEY}}"}
          },
          response: %{
            "status" => 403,
            "body" => %{
              "error" => %{
                "code" => 403,
                "message" => "API key not valid. Please pass a valid API key.",
                "status" => "PERMISSION_DENIED"
              }
            }
          }
        )

      answer = ErrorAnswer.build(error, :full, @id, @json)
      assert answer.status == 403

      assert answer.body ==
               ~s({"error":{"code":"http_status","message":"the call answered 403","innererror":{"request_id":"#{@id}","pipeline":"google · languages","step":{"id":"languages","plugin":"request"},"request":{"method":"GET","url":"https://translation.googleapis.com:443/language/translate/v2/languages?key={{secret.GOOGLE_TRANSLATE_APIKEY}}"},"innererror":{"code":"PERMISSION_DENIED","status":403,"message":"API key not valid. Please pass a valid API key."}}}})
    end

    test "§7: an On error that failed while handling an upstream 404" do
      own =
        Error.new("script_error", "attempt to index a nil value",
          step: %{
            "id" => "map-error",
            "plugin" => "script",
            "pipeline_name" => "alternera-api · request context"
          },
          cause: erp_404()
        )

      answer = ErrorAnswer.build(own, :pipeline, @id, @json)
      assert answer.status == 500

      assert answer.body ==
               ~s({"error":{"code":"script_error","message":"attempt to index a nil value","innererror":{"request_id":"#{@id}","pipeline":"alternera-api · request context","step":{"id":"map-error","plugin":"script"},"innererror":{"code":"http_status","message":"the call answered 404","pipeline":"erp · get item","step":{"id":"item","plugin":"request"},"innererror":{"code":"ODP_RESOURCE_NOTFOUND","status":404}}}}})

      assert body(own, :none) ==
               ~s({"error":{"code":"script_error","message":"A pipeline script failed.","innererror":{"request_id":"#{@id}","innererror":{"code":"http_status","message":"The upstream answered 404 Not Found.","innererror":{"code":"ODP_RESOURCE_NOTFOUND","status":404}}}}})
    end

    test "§8: XML" do
      answer = ErrorAnswer.build(erp_404(), :none, @id, "application/xml")

      assert answer.headers == [
               {"Content-Type", "application/xml"},
               {"Content-Language", "en"}
             ]

      assert answer.body ==
               ~s(<?xml version="1.0" encoding="UTF-8"?><error xmlns="http://docs.oasis-open.org/odata/ns/metadata"><code>http_status</code><message>The upstream answered 404 Not Found.</message><innererror><request_id>#{@id}</request_id><innererror><code>ODP_RESOURCE_NOTFOUND</code><status>404</status></innererror></innererror></error>)
    end

    test "XML nests step and request, and escapes text" do
      error = %{erp_404() | message: "a <b> & 'c'"}
      xml = body(error, :full, "text/xml")

      assert xml =~ "<message>a &lt;b&gt; &amp; &apos;c&apos;</message>"
      assert xml =~ "<step><id>item</id><plugin>request</plugin></step>"
      assert xml =~ "<request><method>GET</method><url>"
      assert xml =~ "PartNo=&apos;100000001D&apos;"
    end
  end

  describe "status/1" do
    test "a Fail step's status" do
      error =
        Error.new("bad_request", "q is required",
          status: 400,
          on_purpose: true,
          step: %{"plugin" => "fail"}
        )

      assert ErrorAnswer.status(error) == 400
    end

    test "a Fail step's status that cannot carry a body is 500, raised on purpose" do
      for status <- [100, 101, 199, 204, 205, 304] do
        error = Error.new("x", "m", status: status, on_purpose: true, step: %{"plugin" => "fail"})
        assert ErrorAnswer.status(error) == 500
      end

      assert ErrorAnswer.status(
               Error.new("x", "m", on_purpose: true, step: %{"plugin" => "fail"})
             ) ==
               500

      assert ErrorAnswer.status(
               Error.new("x", "m", status: 200, on_purpose: true, step: %{"plugin" => "fail"})
             ) ==
               200
    end

    test "a status another step sets stays in the record" do
      assert ErrorAnswer.status(
               Error.new("validation", "x", status: 400, step: %{"plugin" => "validate"})
             ) == 502

      assert ErrorAnswer.status(Error.new("connection", "x", status: 400)) == 502
    end

    test "an upstream 4xx passes through, anything else is 502" do
      for {upstream, answer} <- [
            {400, 400},
            {404, 404},
            {499, 499},
            {500, 502},
            {503, 502},
            {302, 502}
          ] do
        assert ErrorAnswer.status(Error.new("http_status", "x", status: upstream)) == answer
      end
    end

    test "body_too_large keeps 413 for a request body and 502 for a response body" do
      assert ErrorAnswer.status(Error.new("body_too_large", "x", status: 413)) == 413
      assert ErrorAnswer.status(Error.new("body_too_large", "x", status: 502)) == 502
    end

    test "without a status of its own, the type's: 500 the pipeline's, 503, 504, 502 the upstream's" do
      for {type, status} <- [
            {"script_error", 500},
            {"crashed", 500},
            {"invalid_config", 500},
            {"unresolved_variable", 500},
            {"not_found", 500},
            {"store_full", 500},
            {"unavailable", 503},
            {"store_unavailable", 503},
            {"timeout", 504},
            {"deadline", 504},
            {"connection", 502},
            {"tls", 502},
            {"response_too_large", 502},
            {"validation", 502},
            {"operation_failed", 502}
          ] do
        assert {type, ErrorAnswer.status(Error.new(type, "x"))} == {type, status}
      end

      # A status the type does not keep gives way to the type's own.
      assert ErrorAnswer.status(Error.new("timeout", "x", status: 400)) == 504
    end

    # The For each's and Async step's own failures are the pipeline's, and
    # a full Async slot is the proxy busy: none of them the upstream's.
    test "a For each's and an Async step's types are the pipeline's, a full slot 503" do
      for {type, status} <- [
            {"invalid_items", 500},
            {"no_items", 500},
            {"too_many_items", 500},
            {"no_response", 500},
            {"no_client", 500},
            {"async_full", 503},
            {"no_upstream", 502}
          ] do
        assert {type, ErrorAnswer.status(Error.new(type, "x"))} == {type, status}
        assert type in Enum.map(Error.types(), & &1.type)
      end
    end

    test "body_unavailable keeps 503, the answer to a full budget, and carries Retry-After" do
      error = Error.new("body_unavailable", "x", status: 503, retry_after_ms: 2_000)
      assert ErrorAnswer.status(error) == 503
      assert ErrorAnswer.status(Error.new("body_unavailable", "x", status: 413)) == 502

      answer = ErrorAnswer.build(error, :none, "req-1", "application/json")
      assert {"Retry-After", "2"} in answer.headers
    end

    test "a 401 with a challenge carries WWW-Authenticate; another status does not" do
      challenge = ~s(Bearer realm="api")
      error = Error.new("unauthenticated", "x", status: 401, challenge: challenge)

      answer = ErrorAnswer.build(error, :none, "req-1", "application/json")
      assert answer.status == 401
      assert {"WWW-Authenticate", challenge} in answer.headers

      forbidden = Error.new("forbidden", "x", status: 403, challenge: challenge)

      refute List.keymember?(
               ErrorAnswer.build(forbidden, :none, "r", "application/json").headers,
               "WWW-Authenticate",
               0
             )
    end

    test "memory_limit keeps 503 and 502, a claim the budget refused for its load" do
      error = Error.new("memory_limit", "x", status: 503, retry_after_ms: 2_000)
      assert ErrorAnswer.status(error) == 503

      answer = ErrorAnswer.build(error, :none, "req-1", "application/json")
      assert answer.status == 503
      assert {"Retry-After", "2"} in answer.headers

      # A response step's claim refused: the response's answer.
      assert ErrorAnswer.status(Error.new("memory_limit", "x", status: 502)) == 502

      # Stopped at its own memory limit: the pipeline's failure.
      assert ErrorAnswer.status(Error.new("memory_limit", "x")) == 500
      assert ErrorAnswer.status(Error.new("memory_limit", "x", status: 413)) == 500
    end
  end

  describe "the upstream's code (FR-008, D7)" do
    defp upstream_code(body, level \\ :none) do
      error = %{erp_404() | response: %{"status" => 404, "body" => body}}

      %{"error" => %{"innererror" => %{"innererror" => inner}}} =
        Jason.decode!(body(error, level))

      inner
    end

    test "Problem Details: type, else title when type is about:blank or absent" do
      assert %{"code" => "https://x.example/out-of-stock", "message" => "only 2 left"} =
               upstream_code(
                 %{
                   "type" => "https://x.example/out-of-stock",
                   "title" => "Out of stock",
                   "detail" => "only 2 left"
                 },
                 :full
               )

      assert %{"code" => "Not Found", "message" => "Not Found"} =
               upstream_code(%{"type" => "about:blank", "title" => "Not Found"}, :full)

      assert %{"code" => "Gone"} = upstream_code(%{"title" => "Gone"})
    end

    test "a body decoded with its keys' order reads the same" do
      body =
        Jason.decode!(~s({"error":{"code":"ODP_RESOURCE_NOTFOUND","message":"m"}}),
          objects: :ordered_objects
        )

      assert %{"code" => "ODP_RESOURCE_NOTFOUND", "message" => "m"} = upstream_code(body, :full)
    end

    test "a value that is not a string is ignored" do
      assert %{"code" => "NOT_FOUND"} = upstream_code(%{"error" => %{"code" => 17}})
      assert %{"code" => "NOT_FOUND"} = upstream_code(%{"error" => %{"code" => %{"a" => 1}}})
    end

    test "a body that is text (not JSON, or cut at the cap) gives the status text" do
      assert %{"code" => "NOT_FOUND", "status" => 404} = upstream_code(~s({"error":{"code":"AB))
      assert %{"code" => "NOT_FOUND"} = upstream_code(nil)
      assert %{"code" => "NOT_FOUND"} = upstream_code([1, 2])
    end

    test "the upstream's message only at full" do
      refute Map.has_key?(
               upstream_code(%{"error" => %{"code" => "A", "message" => "m"}}),
               "message"
             )

      refute Map.has_key?(
               upstream_code(%{"error" => %{"code" => "A", "message" => "m"}}, :pipeline),
               "message"
             )
    end

    test "an error with no upstream response has no upstream level" do
      inner =
        Error.new("timeout", "the step's time ran out", status: 504)
        |> body(:full)
        |> Jason.decode!()
        |> get_in(["error", "innererror"])

      assert inner == %{"request_id" => @id}
    end
  end

  describe "messages (FR-003)" do
    test "a Fail step's message at every level" do
      error =
        Error.new("bad_request", "q is required",
          status: 400,
          on_purpose: true,
          step: %{"id" => "f", "plugin" => "fail", "pipeline_name" => "p"}
        )

      for level <- ErrorAnswer.levels() do
        assert %{"error" => %{"code" => "bad_request", "message" => "q is required"}} =
                 Jason.decode!(body(error, level))
      end
    end

    test "a type that is no proxy type and no Fail step's gets a plain sentence at none" do
      error = Error.new("my_slug", "internal detail", step: %{"plugin" => "script"})

      assert %{"error" => %{"message" => "The pipeline failed."}} =
               Jason.decode!(body(error, :none))

      assert %{"error" => %{"message" => "internal detail"}} =
               Jason.decode!(body(error, :pipeline))
    end

    # Validate API refuses a path, a method or a parameter, not only a
    # body; at none each says which of them by its status.
    test "a validation failure at none says what was refused, by its status" do
      for {status, sentence} <- [
            {404, "The API has no operation at this path."},
            {405, "The API does not take this method at this path."},
            {400, "The request does not match what the pipeline expects."},
            {502, "The message did not pass the pipeline's checks."}
          ] do
        error =
          Error.new("validation", "the cookie session is required",
            status: status,
            step: %{"plugin" => "validate_api"}
          )

        assert %{"error" => %{"code" => "validation", "message" => ^sentence}} =
                 Jason.decode!(body(error, :none))
      end
    end

    test "every proxy type has a sentence" do
      for %{type: type} <- Error.types() do
        assert is_binary(ErrorAnswer.sentence(type, 404)), "no sentence for #{type}"
      end
    end
  end

  describe "what level none holds (FR-009)" do
    test "no pipeline, step, URL, upstream message or other upstream byte" do
      body = body(erp_404(), :none)

      for leak <- [
            "erp · get item",
            "item",
            "erp",
            "Resource not found",
            "erp-7"
          ] do
        refute body =~ leak
      end
    end

    test "an error with no step has no pipeline or step at any level" do
      error = Error.new("connection", "refused")

      for level <- ErrorAnswer.levels() do
        refute body(error, level) =~ ~s("pipeline")
        refute body(error, level) =~ ~s("step")
      end
    end
  end

  describe "cuts (D8)" do
    test "a message over 1024 bytes is cut on a character boundary, ending in …" do
      # "é" is two bytes: the cut lands in the middle of one.
      error = Error.new("crashed", String.duplicate("é", 600))
      %{"error" => %{"message" => message}} = Jason.decode!(body(error, :pipeline))

      assert byte_size(message) <= 1024
      assert String.valid?(message)
      assert String.ends_with?(message, "…")
    end

    test "text that is not valid UTF-8 is repaired, not a crash" do
      bad = "bad " <> <<0xFF, 0xFE>> <> " bytes"

      error =
        Error.new("broken", bad, on_purpose: true, step: %{"plugin" => "fail", "id" => <<0xC3>>})

      for level <- ErrorAnswer.levels(), type <- ["application/json", "application/xml"] do
        body = ErrorAnswer.build(error, level, @id, type).body
        assert String.valid?(body)
        assert body =~ "bad \uFFFD"
      end
    end

    test "a pipeline's and a step's names are cut at 256 bytes" do
      long = String.duplicate("n", 400)

      error =
        Error.new("crashed", "x",
          step: %{"pipeline_name" => long, "id" => long, "plugin" => "script"}
        )

      %{"error" => %{"innererror" => inner}} = Jason.decode!(body(error, :pipeline))

      assert byte_size(inner["pipeline"]) == 256
      assert byte_size(inner["step"]["id"]) == 256
    end

    test "a query value that is not text still builds the answer" do
      error = %{
        erp_404()
        | request: %{
            "method" => "GET",
            "url" => "https://a/p",
            "query" => %{"n" => 7, "l" => ["x"]}
          }
      }

      %{"error" => %{"innererror" => %{"request" => %{"url" => url}}}} =
        Jason.decode!(body(error, :full))

      assert url == ~s(https://a/p?l=["x"]&n=7)
    end

    test "the XML form drops control characters XML does not allow" do
      error =
        Error.new("broken", "a\u0001b\u001Fc\td", on_purpose: true, step: %{"plugin" => "fail"})

      xml = body(error, :none, "application/xml")

      assert xml =~ "<message>abc\td</message>"
      # JSON escapes them instead.
      assert body(error, :none) =~ ~s("a\\u0001b\\u001Fc\\td")
    end

    test "a read code is cut at 256 bytes, a URL at 2048" do
      error = %{
        erp_404()
        | request: %{"method" => "GET", "url" => "https://a/" <> String.duplicate("p", 3000)},
          response: %{
            "status" => 404,
            "body" => %{"error" => %{"code" => String.duplicate("C", 300)}}
          }
      }

      %{"error" => %{"innererror" => inner}} = Jason.decode!(body(error, :full))

      assert byte_size(inner["request"]["url"]) == 2048
      assert byte_size(inner["innererror"]["code"]) == 256
      assert String.ends_with?(inner["innererror"]["code"], "…")
    end
  end

  describe "a refused call" do
    test "a throttle's answers 429 and says when to come back, in whole seconds" do
      error =
        Error.new("throttled", "no turn within the wait",
          status: 429,
          retry_after_ms: 59_001,
          declared_status: true
        )

      answer = ErrorAnswer.build(error, :pipeline, @id, @json)

      assert answer.status == 429
      assert {"Retry-After", "60"} in answer.headers
    end

    test "an open breaker's answers 503 with Retry-After" do
      error =
        Error.new("circuit_open", "the circuit is open",
          status: 503,
          retry_after_ms: 4_000,
          declared_status: true
        )

      answer = ErrorAnswer.build(error, :pipeline, @id, @json)

      assert answer.status == 503
      assert {"Retry-After", "4"} in answer.headers
    end

    test "no retry time, no Retry-After" do
      error = Error.new("throttled", "x", status: 429, declared_status: true)

      refute ErrorAnswer.build(error, :pipeline, @id, @json).headers
             |> List.keymember?("Retry-After", 0)
    end

    test "a status is kept only when it is declared for the type" do
      assert ErrorAnswer.status(Error.new("circuit_open", "x", status: 503)) == 502
      assert ErrorAnswer.status(Error.new("cache_miss", "x", status: 504)) == 502

      assert ErrorAnswer.status(Error.new("cache_miss", "x", status: 504, declared_status: true)) ==
               504

      assert ErrorAnswer.status(Error.new("ok", "x", status: 204, declared_status: true)) == 502
    end
  end
end
