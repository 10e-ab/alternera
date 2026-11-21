# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineBodyRequestCallTest do
  @moduledoc """
  Large held bodies handed to the steps that call out (spec 047, T065:
  B-28, B-29), at the forward door in both evaluation modes, over HTTP/1.1
  and h2c (M-fwd: the steps' calls go out through the forward side
  whatever door the client used, so the reverse door adds nothing here):

    * B-28: a Request step whose source is a 50 MB request body, held on
      disk: the service gets the whole body, with a content-length. A
      20 MiB service answer written as the request body (a whole-body
      target) is held within the pipeline's 32 MiB limit and reaches the
      upstream; under an 8 MiB limit the step fails.
    * B-29: a Call step, and a Script's `pipeline.call`, on a 5 MiB body
      held on disk: the called pipeline's body step runs on it.
    * B-30: a pipeline whose body steps all take the body as a handle (a
      Request whose source is the whole body), with no limit of its own,
      holds up to the instance's ceiling: a 20 MB body over the tenant's
      1 MiB cap reaches the service whole.
    * B-31: a Request whose source is a JSON path in the body reads it
      within the exchange's body limit (the tenant's 1 MiB cap here): on a
      3 MiB body the step fails, the message naming the limit.

  The service is the file's upstream. Every test ends with
  `ProxyProbe.await_baseline!/3`.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_body_request_call_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c], doors: [:forward])

  alias AlterneraProxy.SystemTest.BodyGen
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.ProxyProbe

  @moduletag :system_test

  @mib 1_048_576
  @answer 20 * @mib

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 BodyRequestCall")
    # The tenant's cap is pinned for B-30 and B-31; every other pipeline
    # here sets a limit of its own.
    PipelineMatrix.put_tenant_settings!(ctx, %{
      body_transformations_enabled: true,
      body_inspect_max_bytes: @mib
    })

    caller = H.caller!(ctx)
    service = "http://localhost:#{ctx.upstreams.plain.port}/service"

    # A Request to the service's echo that sends `source` as its body.
    source_call = fn id, source ->
      Map.put(
        H.request_as(caller, %{
          "method" => "POST",
          "url" => "#{service}/echo",
          "source" => source,
          "target" => %{"in" => "vars", "name" => "svc"},
          "timeout_ms" => 60_000
        }),
        "id",
        id
      )
    end

    H.create_pipeline!(ctx, "b28 source", "/rc-source/", %{
      body_max_bytes: 0,
      on_receive: [source_call.("call-source", %{"in" => "request_body"})],
      on_send: [H.respond(200, "${var.svc}", %{"content_type" => "application/json"})]
    })

    answer = fn id ->
      Map.put(
        H.request_as(caller, %{
          "method" => "GET",
          "url" => "#{service}/gen/#{@answer}/61/binary?length=1",
          "target" => %{"in" => "request_body"},
          "timeout_ms" => 60_000
        }),
        "id",
        id
      )
    end

    H.create_pipeline!(ctx, "b28 answer", "/rc-answer/", %{
      body_max_bytes: 32 * @mib,
      on_receive: [answer.("answer")]
    })

    H.create_pipeline!(ctx, "b28 answer capped", "/rc-capped/", %{
      body_max_bytes: 8 * @mib,
      on_receive: [answer.("capped")],
      on_error: [H.respond("${error.status}", "${error.type}")]
    })

    callee =
      H.create_pipeline!(ctx, "b29 callee", "/rc-never-sent/", %{
        body_max_bytes: 8 * @mib,
        on_receive: [
          Map.put(
            H.transform([%{"action" => "regex_replace", "pattern" => "A", "replacement" => "a"}]),
            "id",
            "callee-rewrite"
          )
        ]
      })

    H.create_pipeline!(ctx, "b30 raised", "/rc-raised/", %{
      on_receive: [source_call.("raised-source", %{"in" => "request_body"})],
      on_send: [H.respond(200, "${var.svc}", %{"content_type" => "application/json"})]
    })

    H.create_pipeline!(ctx, "b31 path", "/rc-path/", %{
      on_receive: [source_call.("path-source", %{"in" => "request_body", "path" => "$.id"})],
      on_error: [H.respond(500, "${error.type}")]
    })

    H.create_pipeline!(ctx, "b29 call", "/rc-call/", %{
      body_max_bytes: 8 * @mib,
      on_receive: [H.call(callee)]
    })

    H.create_pipeline!(ctx, "b29 script", "/rc-script/", %{
      body_max_bytes: 8 * @mib,
      on_receive: [
        H.script(~s|local before = req.body pipeline.call("#{callee}") return req.body|)
      ]
    })

    {:ok, ctx}
  end

  setup ctx do
    {:ok, baseline: ProxyProbe.baseline(ctx.tenant.id)}
  end

  defp settle(ctx), do: ProxyProbe.await_baseline!(ctx.baseline, ctx.tenant.id)

  defp hex(sha), do: Base.encode16(sha, case: :lower)

  defp post(ctx, path, body),
    do: PipelineMatrix.send!(ctx, method: "POST", path: path, body: body, read: :full)

  defp echo(ctx, response) do
    assert response.status == 200,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)} #{inspect(response.body)}"

    Jason.decode!(response.body)
  end

  @tag :large_body
  test "B-28: a Request step sends a 50 MB held body whole, with a content-length", ctx do
    size = 50_000_000

    response = post(ctx, "/rc-source/x", {:gen, size, 60, :binary})
    service = echo(ctx, response)
    assert service["body_bytes"] == size
    assert service["body_sha256"] == hex(BodyGen.sha256(size, 60, :binary))
    assert service["content_length"] == Integer.to_string(size)
    refute service["chunked"]

    step = H.step!(H.execution!(ctx, response.test_id), "call-source")
    assert %{"outcome" => "applied"} = step["request_body"], "#{ctx.label}: #{inspect(step)}"
    settle(ctx)
  end

  @tag :large_body
  test "B-28: a 20 MiB service answer becomes the body within the limit, fails over it", ctx do
    within = post(ctx, "/rc-answer/echo", "x")
    upstream = echo(ctx, within)
    assert upstream["body_bytes"] == @answer
    assert upstream["body_sha256"] == hex(BodyGen.sha256(@answer, 61, :binary))

    over = post(ctx, "/rc-capped/echo", "x")
    refute over.status == 200, "#{ctx.label}: a 20 MiB answer went through an 8 MiB limit"
    step = H.step!(H.execution!(ctx, over.test_id), "capped")
    body_step = step["request_body"] || step
    assert body_step["outcome"] == "failed", "#{ctx.label}: #{inspect(step)}"
    assert over.body == body_step["error_type"]

    settle(ctx)
  end

  test "B-29: a Call step and pipeline.call run the callee's body step on a held 5 MiB body",
       ctx do
    size = 5 * @mib

    expected =
      size
      |> BodyGen.stream(62, :binary)
      |> Stream.map(&String.replace(&1, "A", "a"))
      |> BodyGen.sha256_of()

    for path <- ["/rc-call/echo", "/rc-script/echo"] do
      response = post(ctx, path, {:gen, size, 62, :binary})
      upstream = echo(ctx, response)
      assert upstream["body_bytes"] == size, "#{ctx.label} #{path}"

      assert upstream["body_sha256"] == hex(expected),
             "#{ctx.label} #{path}: the callee's rewrite did not reach the upstream"
    end

    settle(ctx)
  end

  @tag :large_body
  test "B-30: a handle-only pipeline holds a 20 MB body past the tenant's cap", ctx do
    size = 20_000_000
    response = post(ctx, "/rc-raised/x", {:gen, size, 63, :binary})
    service = echo(ctx, response)
    assert service["body_bytes"] == size
    assert service["body_sha256"] == hex(BodyGen.sha256(size, 63, :binary))

    step = H.step!(H.execution!(ctx, response.test_id), "raised-source")
    assert %{"outcome" => "applied"} = step["request_body"], "#{ctx.label}: #{inspect(step)}"

    settle(ctx)
  end

  test "B-31: a JSON path read past the exchange's body limit fails the step", ctx do
    body = ~s({"id":1,"pad":") <> String.duplicate("x", 3 * @mib) <> ~s("})
    response = post(ctx, "/rc-path/x", body)

    assert response.status == 500,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.body)}"

    step = H.step!(H.execution!(ctx, response.test_id), "path-source")
    body_step = step["request_body"] || step
    assert body_step["outcome"] == "failed", "#{ctx.label}: #{inspect(step)}"
    assert inspect(step) =~ "over the exchange's body limit", "#{ctx.label}: #{inspect(step)}"
    settle(ctx)
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
