# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineForEachTest do
  @moduledoc """
  A For each through the live proxy, in every door × evaluation mode ×
  HTTP/1.1 and HTTP/2, looping over the JSON body the client sent. A loop
  over the body runs in the body phase, so its results go to the request
  body for the upstream's echo: a Respond in the Implementation answers at
  the head phase, before the loop has run.

    1. Inline steps: what each element's Return gives comes back in order.
    2. Inline steps making a real Request for each element, whose status
       the Return reads from the iteration's own variable.
    3. A named pipeline run for each element.
    4. `on_item_error: collect`: a failing element goes to `errors`.
    5. `on_item_error: stop`: the first failure reaches On error.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_for_each_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :http2])

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H

  @moduletag :system_test

  @items ~s({"items":["a","b","c"]})

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST For each")
    PipelineMatrix.put_tenant_settings!(ctx, %{body_transformations_enabled: true})

    {:ok, Map.put(ctx, :caller, H.caller!(ctx))}
  end

  # A path unique to the row, so each row's pipelines match only its own requests.
  defp path(ctx, base), do: "/#{base}-#{ctx.door}-#{ctx.mode}-#{ctx.protocol}"

  defp return(value),
    do: %{"id" => "ret", "plugin" => "return", "settings" => %{"value" => value}}

  defp loop(settings, steps \\ nil) do
    step = %{
      "id" => "loop",
      "plugin" => "for_each",
      "settings" =>
        Map.merge(
          %{
            "each" => %{"in" => "request_body", "path" => "$.items"},
            "targets" => [%{"output" => "body", "to" => %{"in" => "request_body"}}]
          },
          settings
        )
    }

    if steps, do: Map.put(step, "steps", steps), else: step
  end

  defp inline(steps, settings \\ %{}), do: loop(Map.put(settings, "inline", true), steps)

  defp send_items(ctx, path) do
    PipelineMatrix.send!(ctx,
      method: "POST",
      path: path <> "/echo",
      body: @items,
      headers: [{"content-type", "application/json"}]
    )
  end

  defp answered(ctx, response) do
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    response.body |> Jason.decode!() |> Map.fetch!("body") |> Jason.decode!()
  end

  test "1. inline steps return for each element, in order", ctx do
    path = path(ctx, "each-inline")

    H.create_pipeline!(ctx, path, path, %{
      before: [inline([return("${input.index}:${input.item}")])]
    })

    assert answered(ctx, send_items(ctx, path)) == ["0:a", "1:b", "2:c"]
  end

  test "2. inline steps make a real call for each element", ctx do
    {:ok, _} = TestServer.start()

    # TestServer serves a route once: one for each element.
    for _element <- 1..3 do
      TestServer.add("/each-call", to: &Plug.Conn.send_resp(&1, 201, "made"))
    end

    path = path(ctx, "each-request")

    call =
      ctx.caller
      |> H.request_as(%{
        "url" => TestServer.url("/each-call") <> "?item=${input.item}",
        "targets" => [%{"output" => "status", "to" => %{"in" => "vars", "name" => "code"}}]
      })
      |> Map.put("id", "fetch")

    H.create_pipeline!(ctx, path, path, %{
      before: [inline([call, return("${input.item}=${var.code}")])]
    })

    assert answered(ctx, send_items(ctx, path)) == ["a=201", "b=201", "c=201"]
  end

  test "3. a named pipeline runs for each element", ctx do
    path = path(ctx, "each-named")

    callee =
      H.create_pipeline!(ctx, "#{path} callee", "/never-sent#{path}", %{
        on_receive: [return("called ${input.item}")]
      })

    H.create_pipeline!(ctx, path, path, %{
      before: [loop(%{"pipeline_id" => callee})]
    })

    assert answered(ctx, send_items(ctx, path)) == ["called a", "called b", "called c"]
  end

  test "4. collect puts a failing element in errors and goes on", ctx do
    path = path(ctx, "each-collect")

    H.create_pipeline!(ctx, path, path, %{
      before: [
        inline([H.fail("nope", "no ${input.item}")], %{
          "on_item_error" => "collect",
          "targets" => [%{"output" => "errors", "to" => %{"in" => "request_body"}}]
        })
      ]
    })

    errors = answered(ctx, send_items(ctx, path))

    assert length(errors) == 3
    assert inspect(errors) =~ "no c"
  end

  test "5. stop ends the loop at the first failure, in On error", ctx do
    path = path(ctx, "each-stop")

    H.create_pipeline!(ctx, path, path, %{
      before: [inline([H.fail("nope", "no ${input.item}")])],
      on_error: [H.respond(418, "${error.message}")]
    })

    response = send_items(ctx, path)

    assert response.status == 418, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body =~ "element 0"
    assert response.body =~ "no a"
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
