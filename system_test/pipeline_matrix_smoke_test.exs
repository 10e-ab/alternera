# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineMatrixSmokeTest do
  @moduledoc """
  The spec-047 matrix itself, end to end: in every door × evaluation mode ×
  client protocol row, a pipeline sets a request header and a response
  header, the upstream sees the one and the client the other, and the
  exchange and its execution row are recorded with the row's mode (and, at
  the reverse door, as a reverse exchange of the file's site).

  If this file is red, every other matrix file is meaningless.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_matrix_smoke_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2, :https1])

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.SystemTest.PipelineClient
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H

  require Ash.Query

  @moduletag :system_test

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 Smoke")

    H.create_pipeline!(ctx, "header", "/st047-smoke", %{
      on_receive: [Map.put(H.set_header("X-ST047", "#{ctx.door}-#{ctx.mode}"), "id", "mark-request")],
      on_send: [Map.put(H.set_header("X-ST047-Response", "seen"), "id", "mark-response")]
    })

    {:ok, ctx}
  end

  test "a pipeline rewrites both directions and is recorded in the row's mode", ctx do
    response = PipelineMatrix.send!(ctx, path: "/st047-smoke/echo")

    assert response.error == nil, "#{ctx.label}: #{inspect(response.error)}"
    assert response.status == 200, "#{ctx.label}: status #{response.status} #{response.body}"
    assert PipelineClient.header(response, "x-pipeline-upstream") == "1"
    assert PipelineClient.header(response, "x-st047-response") == "seen"

    echo = Jason.decode!(response.body)
    assert echo["headers"]["x-st047"] == ["#{ctx.door}-#{ctx.mode}"]

    exchange = H.recorded!(ctx, response.test_id)
    mode = to_string(exchange.pipeline_evaluation_mode)

    case ctx.mode do
      :compiled -> assert String.starts_with?(mode, "compiled"), "recorded mode #{inspect(mode)}"
      :interpreted -> assert mode in ["interpreted", ""], "recorded mode #{inspect(mode)}"
    end

    execution = H.execution!(ctx, response.test_id)
    assert execution["success"] == true
    H.assert_outcome(execution, "mark-request", "applied")
    H.assert_outcome(execution, "mark-response", "applied")

    if ctx.door == :reverse do
      stored = stored_exchange!(ctx, exchange.id)
      assert stored.direction == :reverse
      assert stored.reverse_site_id == ctx.site.id
    end
  end

  # The test API does not expose `direction` / `reverse_site_id`; read the
  # row itself (system tests share the proxy's database).
  defp stored_exchange!(ctx, id) do
    cutoff = DateTime.from_unix!(System.os_time(:second) - 600)

    case HttpExchange
         |> Ash.Query.filter(id == ^id and requested_at >= ^cutoff)
         |> Ash.read_one(authorize?: false, tenant: ctx.tenant.id) do
      {:ok, %HttpExchange{} = exchange} -> exchange
      other -> flunk("exchange #{id} not readable: #{inspect(other)}")
    end
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
