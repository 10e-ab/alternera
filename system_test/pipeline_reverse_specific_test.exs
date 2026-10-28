# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineReverseSpecificTest do
  @moduledoc """
  What pipelines do only at the reverse door (spec 047, T058), in both
  evaluation modes over HTTP/1.1 and HTTP/2:

    1. The site's forwarding headers (`X-Forwarded-*`) are written after the
       pipelines, so a pipeline cannot set them.
    2. A Proxy User condition never matches: reverse traffic has no proxy
       user.
    3. The pipeline sees the client-facing scheme and host (the site's),
       not the upstream's.

  A host or URL rewrite winning over the site's upstream, and the SSRF
  guard on it, are `pipeline_rewrite_test.exs`; the WebSocket upgrade with
  a secret is `pipeline_secrets_wire_writers_test.exs`.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_reverse_specific_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(doors: [:reverse], protocols: [:http1, :http2])

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 ReverseOnly")
    user = SystemTestHelper.get_system_test_proxy_user()

    H.create_pipeline!(ctx, "forwarded", "/rv-forwarded", %{
      on_receive: [H.set_header("X-Forwarded-For", "203.0.113.66"), H.set_header("X-Forwarded-Host", "spoofed.example")]
    })

    H.create_pipeline!(ctx, "proxy user", "/rv-proxy-user", %{
      conditions: [
        %{"type" => "path", "operator" => "starts_with", "pattern" => "/rv-proxy-user"},
        %{"type" => "proxy_user", "value" => user.id}
      ],
      on_receive: [H.set_header("X-Proxy-User", "matched")]
    })

    H.create_pipeline!(ctx, "identity", "/rv-identity", %{
      on_receive: [H.script(~s{return "seen"}, %{"target" => %{"in" => "vars", "name" => "x"}}), H.set_header("X-Seen-Path", "${path}")]
    })

    {:ok, ctx}
  end

  defp echo!(ctx, response) do
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    Jason.decode!(response.body)
  end

  test "1. a pipeline cannot set the forwarding headers", ctx do
    headers = echo!(ctx, PipelineMatrix.send!(ctx, path: "/rv-forwarded/echo"))["headers"]

    refute headers["x-forwarded-for"] == ["203.0.113.66"], "the pipeline's X-Forwarded-For survived: #{inspect(headers)}"
    refute headers["x-forwarded-host"] == ["spoofed.example"], "the pipeline's X-Forwarded-Host survived"
  end

  test "2. a Proxy User condition never matches", ctx do
    headers = echo!(ctx, PipelineMatrix.send!(ctx, path: "/rv-proxy-user/echo"))["headers"]
    refute Map.has_key?(headers, "x-proxy-user")
  end

  test "3. the pipeline sees the client-facing request", ctx do
    response = PipelineMatrix.send!(ctx, path: "/rv-identity/echo?q=1")
    headers = echo!(ctx, response)["headers"]
    assert hd(headers["x-seen-path"]) =~ "/rv-identity/echo"

    execution = H.execution!(ctx, response.test_id)
    url = execution["original_url"] || ""
    assert url =~ ctx.site.host, "the pipeline saw #{inspect(url)}, not the site's host"
    expected_scheme = if ctx.protocol == :http1, do: "http://", else: "https://"
    assert String.starts_with?(url, expected_scheme), "the pipeline saw #{inspect(url)}"
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
