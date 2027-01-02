defmodule Alternera.Proxy.Streaming.H1RequestBodyTransformTest do
  # Request body transformations of pipelines on the H1 codec: with the
  # tenant's `body_transformations_enabled` on, the body of a request a pipeline
  # with a `body` transformation fired for is read, rewritten and forwarded
  # with a new Content-Length (`BodyRewrite`). Tests are matched on the body
  # the client sent.
  #
  # The forwarder runs in a `Task.async` of the test, so it reads the test's
  # own settings cache and reaches its sandbox. The tests that spool to the
  # body storage directory, set the instance's ceiling on a held body or its
  # held-bytes or disk budget are in `H1RequestBodyHeldTest`, which runs
  # serial.
  use Alternera.DataCase, async: true

  import Alternera.H1RequestBodyTransformHelpers

  import Alternera.PipelineExecutionHelpers,
    only: [await_body_outcome: 2, await_termination: 1]

  @moduletag :use_traffic_repo

  import Alternera.TestHelpers

  setup do
    tenant = create_tenant(%{body_transformations_enabled: false})
    watch_body_inspection(tenant.id)
    {:ok, tenant: tenant}
  end

  describe "body transformations off" do
    test "with Bypass the body goes through untouched; the pipeline's other transformations apply",
         %{tenant: tenant} do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [
          %{"type" => "headers", "add" => %{"x-pipelined" => "yes"}},
          body_op("append", %{"value" => "!"})
        ],
        %{over_limit: "bypass"}
      )

      assert post(tenant, "/orders", "hello") == "upstream"

      {head, body} = split(upstream_request())
      assert head =~ "x-pipelined: yes"
      assert body == "hello"
      refute_receive {:buffered, _}, 50
    end

    test "with Refuse (the default) the body step fails body_unavailable and the request fails closed",
         %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])

      {head, answer} = refused_post(tenant, "hello")

      assert head =~ ~r/^HTTP\/1.1 502/
      assert ~s({"error":{"code":") <> _ = answer
      refute_upstream_request()

      assert {%{"status" => "failed"}, summary, false} = await_body_outcome(tenant.id, :request)

      assert [%{"request_body" => %{"outcome" => "failed", "error_type" => "body_unavailable"}}] =
               summary["steps"]
    end

    test "a request without a body is not refused", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])

      assert request(
               tenant,
               "GET /orders HTTP/1.1\r\nHost: {upstream}\r\nConnection: close\r\n\r\n"
             ) == "upstream"

      _get = upstream_request()

      # Nor is an empty one (`Content-Length: 0`).
      assert post(tenant, "/orders", "") == "upstream"
      assert {_head, ""} = split(upstream_request())
    end
  end

  describe "body transformations on" do
    test "a text transformation is forwarded with a new Content-Length", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("append", %{"value" => " world"}),
        holds()
      ])

      tenant = allow_transformations(tenant)

      assert post(tenant, "/orders", "hello") == "upstream"

      {head, body} = split(upstream_request())
      assert body == "hello world"
      assert declared_length(head) == byte_size("hello world")
      # The client's header name keeps its case.
      assert head =~ "Content-Length: 11"

      # The recording keeps the body the client sent, and the rewritten one
      # next to it.
      recorded = await_recorded_exchange(tenant.id)
      assert recorded.request == "hello"

      assert %{
               "request" => %{
                 "storage_type" => "inline_text",
                 "text" => "hello world",
                 "size" => 11
               }
             } =
               recorded.rewritten
    end

    # The head is rebuilt twice, by the header step and then for the new
    # body, each time from the spelling map `put_request_head/3` keeps on
    # `parsed`: the upstream gets the client's names as the client wrote
    # them, and the step's as the step wrote it.
    test "a header step and a body rewrite keep every name's spelling", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        %{"type" => "headers", "set" => %{"X-Step-Added" => "yes"}},
        body_op("append", %{"value" => " world"}),
        holds()
      ])

      tenant = allow_transformations(tenant)

      raw =
        "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nX-Mixed-Case: 1\r\n" <>
          "Content-Length: 5\r\nConnection: close\r\n\r\nhello"

      assert request(tenant, raw) == "upstream"

      {head, body} = split(upstream_request())
      assert body == "hello world"
      assert head =~ "\r\nX-Mixed-Case: 1"
      assert head =~ "\r\nX-Step-Added: yes"
      assert head =~ "\r\nContent-Length: 11"
      refute head =~ "x-mixed-case"
    end

    # F46: the head phase records a body step as skipped; the body phase's
    # outcome replaces that placeholder, so the execution says it ran.
    test "a body step that ran is recorded with the body phase's outcome", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("append", %{"value" => " world"}),
        holds()
      ])

      tenant = allow_transformations(tenant)

      assert post(tenant, "/orders", "hello") == "upstream"

      assert {%{"status" => "applied"}, summary, true} = await_body_outcome(tenant.id, :request)

      assert [%{"outcome" => "applied", "request_body" => %{"outcome" => "applied"}} | _] =
               summary["steps"]
    end

    # The pipeline's body index setting, and whether the body phase built
    # one, go on the execution for both sides.
    test "the execution records how each body was indexed", %{tenant: tenant} do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => " "}), holds()],
        %{request_body_index: "always"}
      )

      tenant = allow_transformations(tenant)
      body = ~s({"order":{"id":7}})

      request(
        tenant,
        "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Type: application/json\r\n" <>
          "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
      )

      assert {%{"status" => "applied"}, summary, true} = await_body_outcome(tenant.id, :request)

      assert summary["body_index"] == %{
               "request" => %{"setting" => "always", "built" => "json"},
               "response" => %{"setting" => "auto", "built" => "no_body_steps"}
             }

      # A request without a body: its steps did not run, and it says why.
      Alternera.Repo.query!("DELETE FROM pipeline_executions WHERE tenant_id = $1", [
        Ecto.UUID.dump!(tenant.id)
      ])

      request(
        tenant,
        "GET /orders HTTP/1.1\r\nHost: {upstream}\r\nConnection: close\r\n\r\n"
      )

      assert {%{"status" => "skipped"}, summary, true} = await_body_outcome(tenant.id, :request)
      assert summary["body_index"]["request"] == %{"setting" => "always", "built" => "no_body"}
    end

    # F29: `Content-Length: 0` declares a body, an empty one, so the steps
    # run on it; a request with no framing header has none and they are
    # skipped.
    test "an empty body (Content-Length: 0) is one the steps run on", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("append", %{"value" => "!"}),
        holds()
      ])

      tenant = allow_transformations(tenant)

      assert post(tenant, "/orders", "") == "upstream"
      {head, body} = split(upstream_request())
      assert body == "!"
      assert declared_length(head) == 1

      assert request(
               tenant,
               "GET /orders HTTP/1.1\r\nHost: {upstream}\r\nConnection: close\r\n\r\n"
             ) == "upstream"

      {head, body} = split(upstream_request())
      assert body == ""
      refute head =~ ~r/content-length/i
    end

    test "a chunked body is forwarded with a Content-Length instead", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("json_set", %{"field" => "kind", "value" => ~s("rewritten")})
      ])

      tenant = allow_transformations(tenant)

      assert request(
               tenant,
               "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nTransfer-Encoding: chunked\r\n" <>
                 "Connection: close\r\n\r\n" <>
                 "8\r\n{\"kind\":\r\n6\r\n\"old\"}\r\n0\r\n\r\n"
             ) == "upstream"

      {head, body} = split(upstream_request())
      refute head =~ ~r/transfer-encoding/i
      assert body == ~s({"kind":"rewritten"})
      assert declared_length(head) == byte_size(body)
    end

    test "a compressed body is decoded, rewritten and compressed again", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("json_remove", %{"field" => "secret"})
      ])

      tenant = allow_transformations(tenant)
      gzipped = :zlib.gzip(~s({"keep":1,"secret":"s"}))

      assert request(
               tenant,
               "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Encoding: gzip\r\n" <>
                 "Content-Length: #{byte_size(gzipped)}\r\nConnection: close\r\n\r\n" <> gzipped
             ) == "upstream"

      {head, body} = split(upstream_request())
      assert head =~ ~r/content-encoding: gzip/i
      assert declared_length(head) == byte_size(body)
      assert :zlib.gunzip(body) == ~s({"keep":1})
    end

    test "with Bypass, a body over the cap goes through untouched", %{tenant: tenant} do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => "!"}), holds()],
        %{over_limit: "bypass"}
      )

      tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})
      body = String.duplicate("x", 32)

      assert post(tenant, "/orders", body) == "upstream"

      {head, forwarded} = split(upstream_request())
      assert forwarded == body
      assert declared_length(head) == 32
    end

    test "with Refuse, a body over the tenant's cap is answered 413 before it is read", %{
      tenant: tenant
    } do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("append", %{"value" => "!"}),
        holds()
      ])

      tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})

      {head, answer} = refused_post(tenant, String.duplicate("x", 32))

      assert head =~ ~r/^HTTP\/1.1 413/
      assert ~s({"error":{"code":") <> _ = answer
      refute_upstream_request()

      assert {%{"status" => "failed", "error" => message}, summary, false} =
               await_body_outcome(tenant.id, :request)

      assert message == "the request body is over the tenant's body inspection cap of 8 bytes"

      assert [%{"request_body" => %{"outcome" => "failed", "error_type" => "body_too_large"}} | _] =
               summary["steps"]
    end

    test "a body over the tenant's cap but under a pipeline's limit is rewritten", %{
      tenant: tenant
    } do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => "!"}), holds()],
        %{
          body_max_bytes: 64,
          over_limit: "bypass"
        }
      )

      tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})
      body = String.duplicate("x", 32)

      assert post(tenant, "/orders", body) == "upstream"

      {head, forwarded} = split(upstream_request())
      assert forwarded == body <> "!"
      assert declared_length(head) == 33
    end

    test "with bypass, a body over the pipeline's limit goes through, recorded as over the limit",
         %{tenant: tenant} do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => "!"}), holds()],
        %{
          body_max_bytes: 16,
          over_limit: "bypass"
        }
      )

      tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})
      body = String.duplicate("x", 32)

      assert post(tenant, "/orders", body) == "upstream"
      assert {_head, ^body} = split(upstream_request())

      assert {%{"status" => "skipped", "reason" => "body over the limit"}, _summary, _} =
               await_body_outcome(tenant.id, :request)
    end

    test "a body over a refusing pipeline's limit is answered 413 before it is read", %{
      tenant: tenant
    } do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => "!"})],
        %{
          body_max_bytes: 16
        }
      )

      tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})
      body = String.duplicate("x", 32)

      {head, answer} =
        request(
          tenant,
          "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: 32\r\n" <>
            "Connection: close\r\n\r\n" <> body,
          full: true
        )

      assert head =~ ~r/^HTTP\/1.1 413/
      assert ~s({"error":{"code":") <> _ = answer
      refute_upstream_request()

      assert {%{"status" => "failed"}, summary, false} = await_body_outcome(tenant.id, :request)

      assert [%{"request_body" => %{"outcome" => "failed", "error_type" => "body_too_large"}}] =
               summary["steps"]
    end

    # D-9 (spec 047): the refusal leaves the upload unread. Closed plainly,
    # the connection was reset under the client still writing it, and the
    # client lost the 413; the lingering close drains it first.
    test "a client still writing a large body over the limit reads the 413", %{tenant: tenant} do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => "!"})],
        %{body_max_bytes: 1024}
      )

      tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})
      size = 6 * 1024 * 1024

      {head, _answer} =
        request(
          tenant,
          "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: #{size}\r\n\r\n",
          full: true,
          stream_body: :binary.copy("x", size)
        )

      assert head =~ ~r/^HTTP\/1.1 413/
      assert head =~ ~r/\r\nconnection: close/i
      refute_upstream_request()
    end

    test "a chunked body that crosses a refusing pipeline's limit is answered 413", %{
      tenant: tenant
    } do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => "!"})],
        %{
          body_max_bytes: 16
        }
      )

      tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})

      {head, _answer} =
        request(
          tenant,
          "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nTransfer-Encoding: chunked\r\n" <>
            "Connection: close\r\n\r\n" <>
            "10\r\n0123456789abcdef\r\n10\r\n0123456789abcdef\r\n0\r\n\r\n",
          full: true
        )

      assert head =~ ~r/^HTTP\/1.1 413/
      refute_upstream_request()
    end

    test "On error answers a refused body", %{tenant: tenant} do
      on_error = [
        %{
          "plugin" => "respond",
          "settings" => %{"status" => "${error.status}", "body" => "too big: ${error.type}"}
        }
      ]

      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => "!"})],
        %{
          body_max_bytes: 16,
          on_error: on_error
        }
      )

      tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})

      {head, answer} =
        request(
          tenant,
          "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: 32\r\n" <>
            "Connection: close\r\n\r\n" <> String.duplicate("x", 32),
          full: true
        )

      assert head =~ ~r/^HTTP\/1.1 413/
      assert answer == "too big: body_too_large"
    end

    test "a JSON transformation of a body that is not JSON leaves it as it is", %{
      tenant: tenant
    } do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("json_set", %{"field" => "a", "value" => "1"})
      ])

      tenant = allow_transformations(tenant)

      assert post(tenant, "/orders", "plain text") == "upstream"
      assert {_head, "plain text"} = split(upstream_request())
    end

    test "a request the pipeline does not match is not read", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant)

      assert post(tenant, "/invoices", "hello") == "upstream"
      assert {_head, "hello"} = split(upstream_request())
    end

    test "tests are matched on the body the client sent", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("replace", %{"value" => "other"})
      ])

      create_mock(
        tenant,
        %{"1" => path_condition("/orders"), "2" => body_condition("needle")},
        "mock"
      )

      tenant =
        allow_transformations(tenant, %{body_matching_enabled: true, body_match_max_bytes: 1_024})

      assert post(tenant, "/orders", "a needle") == "mock"
      assert post(tenant, "/orders", "hay") == "upstream"
      assert {_head, "other"} = split(upstream_request())
    end
  end

  describe "a request whose steps all stream" do
    test "goes upstream chunked as the client sends it", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("prepend", %{"value" => "<"}),
        body_op("append", %{"value" => ">"})
      ])

      tenant = allow_transformations(tenant)
      {client, task, host} = open_client(tenant, start_reporting_upstream())

      :ok =
        :gen_tcp.send(
          client,
          "POST /orders HTTP/1.1\r\nHost: #{host}\r\nContent-Length: 10\r\n" <>
            "Connection: close\r\n\r\nfirst"
        )

      # The head and the first part reach the upstream before the client
      # sent the rest.
      early = await_upstream_part("first")
      [head, _] = :binary.split(early, "\r\n\r\n")
      assert head =~ ~r/transfer-encoding: chunked/i
      refute head =~ ~r/content-length/i

      :ok = :gen_tcp.send(client, "-last")
      assert recv_all(client) =~ "upstream"
      assert Task.await(task, 3_000) == :ok

      {_head, body} = split(upstream_request())
      assert dechunk(body) == "<first-last>"

      recorded = await_recorded_exchange(tenant.id)
      assert recorded.request == "first-last"
      assert %{"request" => %{"text" => "<first-last>"}} = recorded.rewritten
    end

    # A client body that breaks off partway cannot be taken back from the
    # upstream; the client is told its body was bad.
    test "a client array that breaks off partway gets a 400", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [], %{
        steps: [
          %{
            "plugin" => "map",
            "settings" => %{
              "direction" => "request",
              "each" => "",
              "fields" => [%{"to" => "id", "from" => "Id"}]
            }
          }
        ]
      })

      tenant = allow_transformations(tenant)
      body = ~s([{"Id":1},{"Id" 2}])

      {head, response} =
        request(
          tenant,
          "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: #{byte_size(body)}\r\n" <>
            "Connection: close\r\n\r\n" <> body,
          full: true,
          failed: true
        )

      assert head =~ "HTTP/1.1 400"
      assert response =~ "a pipeline step could not read the request body"

      {outcome, summary, success} = await_body_outcome(tenant.id, :request)
      refute success
      # The step's entry from the request head gains its body phase's outcome.
      assert [%{"request_body" => %{"outcome" => "failed", "error_type" => "malformed_body"}}] =
               summary["steps"]

      assert %{"status" => "failed"} = outcome

      assert %{
               termination: "proxy_refused",
               termination_reason: "request_framing",
               termination_phase: "request_body"
             } = await_termination(tenant.id)
    end

    test "a Lua 5.4 step in Stream mode maps an upload of many pieces", %{tenant: tenant} do
      source = """
      stream { from = "$.rows" }
      function each(r) if r.n % 2 == 0 then return obj("n", r.n) end end
      function tail(t, stats) return obj("seen", stats.records) end
      """

      create_pipeline(tenant, [path_condition("/orders")], [], %{
        steps: [
          %{
            "plugin" => "lua54",
            "settings" => %{"direction" => "request", "mode" => "stream", "source" => source}
          }
        ]
      })

      tenant = allow_transformations(tenant)
      rows = Enum.map_join(1..4_000, ",", &~s({"n":#{&1},"pad":"#{String.duplicate("x", 60)}"}))
      body = ~s({"rows":[#{rows}]})

      request(
        tenant,
        "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Type: application/json\r\n" <>
          "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n",
        stream_body: body,
        timeout: 5_000
      )

      {head, sent} = split(upstream_request())
      assert head =~ ~r/transfer-encoding: chunked/i

      assert Jason.decode!(dechunk(sent)) ==
               %{"rows" => for(n <- 2..4_000//2, do: %{"n" => n}), "seen" => 4_000}
    end

    # The step failed on its own account: the exchange fails closed, as a
    # held body's failure does, and blames the pipeline (D-12).
    test "a record script error mid-body fails closed and records the step failed", %{
      tenant: tenant
    } do
      create_pipeline(tenant, [path_condition("/orders")], [], %{
        steps: [
          %{
            "plugin" => "script",
            "settings" => %{
              "direction" => "request",
              "language" => "lua",
              "source" =>
                ~s|function each(r) if r.Id == 2 then error("record 2") end return r end|
            }
          }
        ]
      })

      tenant = allow_transformations(tenant)
      body = ~s([{"Id":1},{"Id":2},{"Id":3}])

      {head, response} =
        request(
          tenant,
          "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: #{byte_size(body)}\r\n" <>
            "Connection: close\r\n\r\n" <> body,
          full: true,
          failed: true
        )

      # The pipeline error answer, as a held body's failure gets it (R7).
      assert head =~ "HTTP/1.1 500"
      assert head =~ "Content-Type: application/json"
      assert head =~ "Content-Language: en"
      assert response =~ ~s({"error":{"code":"script_error","message":"A pipeline script failed.")
      refute response =~ "record 2"

      {outcome, summary, success} = await_body_outcome(tenant.id, :request)
      refute success

      assert [
               %{
                 "request_body" =>
                   %{"outcome" => "failed", "error_type" => "script_error"} = entry
               }
             ] =
               summary["steps"]

      assert entry["error"] =~ "record 2"
      assert %{"status" => "failed"} = outcome

      assert %{"type" => "script_error"} = summary["error"]

      assert %{
               termination: "proxy_error",
               termination_reason: "pipeline_failed",
               termination_phase: "request_body"
             } = await_termination(tenant.id)
    end

    test "a chunked body is re-chunked through the steps", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant)

      assert request(
               tenant,
               "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nTransfer-Encoding: chunked\r\n" <>
                 "Connection: close\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n"
             ) == "upstream"

      {head, body} = split(upstream_request())
      assert head =~ ~r/transfer-encoding: chunked/i
      assert dechunk(body) == "abcde!"
    end

    test "is not held: over the tenant's cap it is still changed", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})
      body = String.duplicate("x", 32)

      assert post(tenant, "/orders", body) == "upstream"
      {_head, forwarded} = split(upstream_request())
      assert dechunk(forwarded) == body <> "!"
    end

    # A refusing hold forces a hold only when its limit is finite: no body
    # is over an unlimited one, so there is nothing to refuse (D-10).
    test "a pipeline with no limit (0) that refuses still streams", %{tenant: tenant} do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => "!"})],
        %{
          body_max_bytes: 0,
          over_limit: "refuse"
        }
      )

      tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})
      body = String.duplicate("x", 32)

      assert post(tenant, "/orders", body) == "upstream"
      {head, forwarded} = split(upstream_request())
      assert head =~ ~r/transfer-encoding: chunked/i
      assert dechunk(forwarded) == body <> "!"
    end

    test "an HTTP/1.0 request is held and sent with a length", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant)

      assert request(
               tenant,
               "POST /orders HTTP/1.0\r\nHost: {upstream}\r\nContent-Length: 5\r\n\r\nhello"
             ) == "upstream"

      {head, body} = split(upstream_request())
      refute head =~ ~r/transfer-encoding/i
      assert body == "hello!"
      assert declared_length(head) == 6
    end

    test "a body read to match on is held", %{tenant: tenant} do
      create_pipeline(tenant, [body_condition("hello")], [body_op("append", %{"value" => "!"})])

      tenant =
        allow_transformations(tenant, %{body_matching_enabled: true, body_match_max_bytes: 1_024})

      assert post(tenant, "/orders", "hello") == "upstream"
      {head, body} = split(upstream_request())
      assert body == "hello!"
      assert declared_length(head) == 6
    end

    # The connections the upstream accepted that the test has not counted yet,
    # without a quiet window: the test dials a sentinel connection of its own,
    # and the listener accepts in the order the connections arrived, so every
    # earlier connection's `:upstream_connection` comes before the sentinel's
    # (one process's messages keep their order). The sentinel's own is not
    # counted.
    defp connections_before_sentinel(port, seen) do
      {:ok, sentinel} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      :ok = :gen_tcp.send(sentinel, "sentinel " <> seen)
      assert_receive :upstream_sentinel, 2_000
      :gen_tcp.close(sentinel)
      count_received(:upstream_connection, 0) - 1
    end

    defp count_received(message, n) do
      receive do
        ^message -> count_received(message, n + 1)
      after
        0 -> n
      end
    end

    # S9: a streamed body is not kept, so it cannot be sent again. Under a
    # policy that retries every method, an upstream that resets once the body
    # began sees one connection, and the client gets no answer from a second
    # attempt. (A held body is not re-sent here either: the retry sites act
    # before the body goes out. This pins that a streamed body stays so.)
    test "a request whose upstream resets after the body began is not retried", %{
      tenant: tenant
    } do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant, %{retry_policy: :all_methods})
      upstream_port = start_resetting_upstream("first")
      {client, task, host} = open_client(tenant, upstream_port)

      :ok =
        :gen_tcp.send(
          client,
          "POST /orders HTTP/1.1\r\nHost: #{host}\r\nContent-Length: 10\r\n" <>
            "Connection: close\r\n\r\nfirst"
        )

      assert_receive :upstream_connection, 2_000
      Process.sleep(100)
      _ = :gen_tcp.send(client, "-last")

      response = recv_all(client)
      refute response =~ "HTTP/1.1 200"
      Task.await(task, 3_000)
      # The forwarder has ended, so any second attempt has dialed by now.
      assert connections_before_sentinel(upstream_port, "first") == 0
    end
  end
end
