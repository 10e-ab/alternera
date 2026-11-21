# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineScriptTest do
  @moduledoc """
  The Script plugin (Lua) through the live proxy (spec 047, T050: FR-012),
  in every door × evaluation mode × HTTP/1.1, h2c and HTTP/2:

    1. Reads the request's headers and body and writes a header, a
       variable and the body.
    2. `tenant.var("NAME")` returns a plain variable's value.
    3. A script that raises fails `script_error`.
    4. A script returning a table to a header fails `invalid_result`.
    5. A script that grows without bound is stopped (`script_error`, as the user guide lists it), and the
       proxy stays up for the next request.
    6. The sandbox: `os`, `io`, `load` and `require` are not there.

  A script stopped by its time budget is `pipeline_budgets_cascade_test.exs`;
  `tenant.secret` is the secrets files; `pipeline.call` is
  `pipeline_call_test.exs`.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_script_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  @var "ST047_SCRIPT_REGION"

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 Script")

    previous = SystemTestHelper.get_system_test_tenant().body_transformations_enabled
    {:ok, _} = SystemTestHelper.update_tenant_via_api(ctx.tenant.id, %{body_transformations_enabled: true})
    on_exit(fn -> SystemTestHelper.update_tenant_via_api(ctx.tenant.id, %{body_transformations_enabled: previous}) end)

    variable_id = create_variable!(ctx, @var, "eu-north")
    on_exit(fn -> delete_variable(ctx, variable_id) end)

    target = fn place, name -> %{"target" => %{"in" => place, "name" => name}} end

    H.create_pipeline!(ctx, "works", "/sc-works", %{
      on_receive: [
        H.script(~s{return "seen:" .. req.headers["x-in"]}, target.("request_headers", "X-Out")),
        H.script(~s{return string.upper(req.body)}, %{"target" => %{"in" => "request_body"}}),
        H.script(~s{return "kept"}, target.("vars", "note")),
        H.set_header("X-Note", "${var.note}")
      ]
    })

    H.create_pipeline!(ctx, "tenant var", "/sc-tenant-var", %{
      on_receive: [H.script(~s{return tenant.var("#{@var}")}, target.("request_headers", "X-Region"))]
    })

    failing = fn path, id, source ->
      H.create_pipeline!(ctx, id, path, %{
        on_receive: [Map.put(H.script(source, target.("request_headers", "X-Never")), "id", id)],
        on_error: [H.respond(500, "${error.type}")]
      })
    end

    failing.("/sc-raise", "raises", ~s{error("on purpose")})
    failing.("/sc-table", "table", ~s|return {1, 2, 3}|)
    failing.("/sc-grow", "grows", ~s|local t = {} local i = 0 while true do i = i + 1 t[i] = string.rep("x", 4096) end|)
    failing.("/sc-os", "uses-os", ~s{return os.getenv("HOME")})
    failing.("/sc-io", "uses-io", ~s{return io.open("/etc/passwd"):read("*a")})
    failing.("/sc-load", "uses-load", ~s{return load("return 1")()})
    failing.("/sc-require", "uses-require", ~s{return require("os")})

    {:ok, ctx}
  end

  defp echo!(ctx, response) do
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)} #{response.body}"
    Jason.decode!(response.body)
  end

  defp assert_failed(ctx, path, id, type) do
    # A POST with a body: a script the save-time reader cannot follow (one
    # that calls `load`) holds the body and runs in the body phase, which a
    # request without a body never reaches.
    response = PipelineMatrix.send!(ctx, method: "POST", path: path <> "/echo", body: "x")

    step = H.step!(H.execution!(ctx, response.test_id), id)
    # The phase the step ran in: its body phase's entry when it ran there
    # (the head entry then carries that outcome without the error), else
    # the head entry.
    ran = step["request_body"] || step
    assert ran["outcome"] == "failed" and ran["error_type"] == type, "#{ctx.label} #{id}: #{inspect(step)}"

    assert response.status == 500, "#{ctx.label} #{id}: #{response.status} #{response.body}"
    assert response.body == type, "#{ctx.label} #{id}: #{response.body}"
    ran
  end

  test "1. reads the request and writes a header, a variable and the body", ctx do
    echo =
      echo!(ctx, PipelineMatrix.send!(ctx, method: "POST", path: "/sc-works/echo", headers: [{"x-in", "abc"}], body: "hello"))

    assert echo["headers"]["x-out"] == ["seen:abc"]
    assert echo["headers"]["x-note"] == ["kept"]
    assert echo["body"] == "HELLO"
  end

  test "2. tenant.var returns a plain variable's value", ctx do
    echo = echo!(ctx, PipelineMatrix.send!(ctx, path: "/sc-tenant-var/echo"))
    assert echo["headers"]["x-region"] == ["eu-north"]
  end

  test "3. a script that raises fails script_error", ctx do
    assert_failed(ctx, "/sc-raise", "raises", "script_error")
  end

  test "4. a table returned to a header fails invalid_result", ctx do
    assert_failed(ctx, "/sc-table", "table", "invalid_result")
  end

  # The user guide's error table: a Script over its own memory limit is
  # `script_error`; `memory_limit` is a body step's task over its limit.
  test "5. unbounded growth is stopped (script_error) and the proxy carries on", ctx do
    failed = assert_failed(ctx, "/sc-grow", "grows", "script_error")
    assert failed["error"] =~ "memory limit"
    assert echo!(ctx, PipelineMatrix.send!(ctx, path: "/sc-tenant-var/echo"))["headers"]["x-region"] == ["eu-north"]
  end

  test "6. the sandbox has no os, io, load or require", ctx do
    for {path, id} <- [{"/sc-os", "uses-os"}, {"/sc-io", "uses-io"}, {"/sc-load", "uses-load"}, {"/sc-require", "uses-require"}] do
      assert_failed(ctx, path, id, "script_error")
    end
  end

  defp create_variable!(ctx, key, value) do
    SystemTestHelper.ResourceTracker.start_link()
    url = "#{H.api_base()}/tenants/#{ctx.tenant.id}/variables"
    attrs = %{key: key, value: value, is_secret: false, is_global: true, tenant_id: ctx.tenant.id}

    # A leftover from a killed run would make the create a duplicate.
    {:ok, %{status: 200, body: %{"data" => existing}}} = Req.get(url, headers: auth(ctx), retry: false)
    for %{"id" => id, "attributes" => %{"key" => ^key}} <- existing, do: delete_variable(ctx, id)

    case Req.post(url, body: Jason.encode!(%{data: %{type: "variable", attributes: attrs}}), headers: auth(ctx), retry: false) do
      {:ok, %{status: status, body: body}} when status in [200, 201] -> get_in(body, ["data", "id"])
      other -> flunk("failed to create variable #{key}: #{inspect(other)}")
    end
  end

  defp delete_variable(ctx, id),
    do: Req.delete("#{H.api_base()}/tenants/#{ctx.tenant.id}/variables/#{id}", headers: auth(ctx), retry: false)

  defp auth(ctx), do: [{"authorization", "Bearer #{ctx.api_key}"}, {"content-type", "application/vnd.api+json"}]
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
