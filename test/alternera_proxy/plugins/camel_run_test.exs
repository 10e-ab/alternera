defmodule AlterneraProxy.Plugins.CamelRunTest do
  @moduledoc """
  Camel steps run by the pipeline runner against a real plugin host: a
  pool of the Camel host (the Camel package's plugin_host, built with `mvn package`;
  skipped when it is not), started under the application's
  `PluginHosts.Supervisor` registries.

  async: false — the hosts are configured through the application env.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.CamelHostRun
  alias AlterneraProxy.Pipelines.ErrorAnswer
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.{Error, Result}
  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.Plugins.Camel
  alias AlterneraProxy.Plugins.Camel.HostSpec

  @root Path.expand("../../../packages/alternera_plugin_camel/plugin_host", __DIR__)
  @routes "file:" <> Path.join(@root, "examples/routes") <> "/*.yaml"

  if not HostSpec.built?(@root) do
    @moduletag skip: "the Camel package's plugin_host is not built (mvn package)"
  end

  if reason = CamelHostRun.skip_reason(@root), do: @moduletag(skip: reason)

  @moduletag :tmp_dir

  @request %{
    id: "exchange-1",
    method: "GET",
    url: "http://h/customers/C-1",
    path: "/customers/C-1",
    headers: %{"x-user" => "ada"},
    pipeline_vars: %{"who" => "Ada"}
  }

  setup %{tmp_dir: tmp_dir} do
    previous = Application.get_env(:alternera_plugin_camel, :hosts)

    entry = %{
      name: "camel-test",
      pool: %{min: 2, max: 2},
      root: @root,
      routes: [@routes],
      debug_ops: true,
      log_path: Path.join(tmp_dir, "host.log"),
      tenant: "tenant-1"
    }

    Application.put_env(:alternera_plugin_camel, :hosts, [entry])
    start_supervised!(PluginHosts.pool_child(Camel, CamelHostRun.entry(entry), "tenant-1"))

    assert wait_until(fn ->
             match?({:ok, [_ | _]}, PluginHosts.catalogue(Camel, "camel-test", "tenant-1"))
           end)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_plugin_camel, :hosts, previous),
        else: Application.delete_env(:alternera_plugin_camel, :hosts)
    end)

    :ok
  end

  defp wait_until(fun, timeout \\ 30_000), do: wait_until(fun, now() + timeout, :deadline)

  defp wait_until(fun, deadline, :deadline) do
    cond do
      fun.() ->
        true

      now() >= deadline ->
        false

      true ->
        Process.sleep(25)
        wait_until(fun, deadline, :deadline)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp settings(overrides) do
    Map.merge(
      %{
        "host" => "camel-test",
        "route" => "greet",
        "inputs" => [%{"name" => "name", "value" => "${var.who}"}],
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "answer"}}]
      },
      overrides
    )
  end

  defp pipeline(settings, identity \\ %{}, tenant \\ "tenant-1") do
    step = %{"plugin" => "camel", "id" => "ext", "settings" => settings}

    Map.merge(
      %{id: "p", name: "t", tenant_id: tenant},
      Runner.prepare(%{on_receive: [step]}, Map.merge(%{tenant_id: tenant}, identity))
    )
  end

  defp run(settings, identity \\ %{}, tenant \\ "tenant-1"),
    do:
      Runner.run_request(
        pipeline(settings, identity, tenant),
        Map.put(@request, :tenant_id, tenant)
      )

  defp text(value), do: %{"name" => "text", "value" => value}

  defp summary(%Result{outcomes: outcomes}) do
    %{summary: summary} = Enum.find(outcomes, &(&1.plugin == "camel"))
    summary
  end

  test "calls a Camel route with the inputs and writes its answer" do
    result = run(settings(%{}))

    assert result.status == :cont
    assert result.exchange.vars["answer"] == "Hello Ada"
    assert %{call: %{host: "camel-test", operation: "greet"}, outbound_us: us} = summary(result)
    assert us > 0
  end

  test "a JSON answer is written as JSON, inputs from locations included" do
    result =
      run(
        settings(%{
          "route" => "debug.echo",
          "inputs" => [
            %{"name" => "who", "value" => "${var.who}"},
            %{"name" => "user", "from" => %{"in" => "request_headers", "name" => "x-user"}},
            %{"name" => "missing", "from" => %{"in" => "request_headers", "name" => "x-none"}}
          ]
        })
      )

    assert result.status == :cont
    assert result.exchange.vars["answer"] == %{"who" => "Ada", "user" => "ada"}
  end

  test "as an Implementation's own step its JSON answer is the response, as application/json" do
    step = %{
      "plugin" => "camel",
      "id" => "ext",
      "settings" =>
        settings(%{
          "route" => "debug.echo",
          "targets" => [%{"output" => "body", "to" => %{"in" => "response_body"}}]
        })
    }

    pipeline =
      Map.merge(
        %{id: "p", name: "t", tenant_id: "tenant-1"},
        Runner.prepare(%{implementation: [step]}, %{tenant_id: "tenant-1"})
      )

    result = Runner.run_request(pipeline, Map.put(@request, :tenant_id, "tenant-1"))

    # The response the Implementation's own steps make, before the codec sends it.
    assert %{body: body, headers: headers, written?: true} =
             result.message.pipeline_state.building

    assert JSON.decode!(body) == %{"name" => "Ada"}
    assert headers["Content-Type"] == "application/json"
  end

  test "the preview sends nothing and names the call as the real run does" do
    dry = run(settings(%{}), %{dry_run?: true})
    assert dry.status == :cont
    refute Map.has_key?(dry.exchange.vars, "answer")

    assert %{would_call: "camel-test greet", fingerprint: "hmac-sha256:" <> _ = fingerprint} =
             summary(dry)

    real = run(settings(%{}))
    assert summary(real).fingerprint == fingerprint

    other =
      run(settings(%{"inputs" => [%{"name" => "name", "value" => "Bob"}]}), %{dry_run?: true})

    refute summary(other).fingerprint == fingerprint
  end

  test "an unknown operation fails the step operation_failed" do
    assert %Result{status: :error, error: %Error{type: "operation_failed", message: message}} =
             run(settings(%{"route" => "nope"}))

    assert message =~ "unknown_op"
  end

  test "an answered call's summary has the route's trace" do
    result = run(settings(%{"route" => "number", "inputs" => [text("42")]}))

    assert result.status == :cont
    assert result.exchange.vars["answer"] == 42

    assert [%{"route" => "number", "step" => "text"}, %{"step" => "parse", "ms" => ms}] =
             summary(result).trace

    assert is_integer(ms)
  end

  test "a route's exception fails the step operation_failed, at the step that threw" do
    assert %Result{status: :error, error: %Error{} = error} =
             result =
             run(settings(%{"route" => "number", "inputs" => [text("twelve")]}))

    assert error.type == "operation_failed"

    assert error.message =~
             ~s(NumberFormatException at route number, step parse \(bean[java.lang.Integer]\): For input string: "twelve")

    refute error.on_purpose
    assert ErrorAnswer.status(error) == 502

    # The failed step keeps the trace up to the step that threw, and the
    # exception's class; the error does not carry them.
    failed = summary(result)
    assert failed.exception == "java.lang.NumberFormatException"
    assert Enum.map(failed.trace, & &1["step"]) == ["text", "parse"]
    assert is_integer(failed.outbound_us)
    refute Map.has_key?(Error.summary(error), :summary)
  end

  test "a route that fails on purpose fails the step with its type, message and status" do
    find = fn name ->
      run(settings(%{"route" => "find", "inputs" => [%{"name" => "name", "value" => name}]}))
    end

    assert %Result{status: :error, error: %Error{} = error} = result = find.("Cy")
    assert error.type == "not_found"
    assert error.message == "no one called Cy"
    assert error.status == 404
    assert error.on_purpose == true
    assert ErrorAnswer.status(error) == 404
    assert Enum.map(summary(result).trace, & &1["step"]) |> Enum.take(1) == ["known"]

    assert find.("Ada").exchange.vars["answer"] == "found Ada"
  end

  test "a tenant the host does not list, and an unknown host, are unavailable" do
    assert %Result{status: :error, error: %Error{type: "unavailable"}} =
             run(settings(%{}), %{}, "tenant-2")

    assert %Result{status: :error, error: %Error{type: "unavailable"}} =
             run(settings(%{"host" => "no-such-host"}))
  end

  test "a call past the step's timeout is stopped and the host told" do
    prepared =
      settings(%{
        "route" => "debug.sleep",
        "inputs" => [%{"name" => "ms", "from" => %{"in" => "vars", "name" => "ms"}}]
      })
      |> pipeline()
      |> put_in([:flow, :request, Access.at(0), :timeout_ms], 200)

    started = now()

    assert %Result{status: :error, error: %Error{type: "timeout"}} =
             Runner.run_request(prepared, Map.put(@request, :pipeline_vars, %{"ms" => 5_000}))

    assert now() - started < 1_500

    {:ok, members} = PluginHosts.status(Camel, "camel-test", "tenant-1")

    assert wait_until(
             fn ->
               Enum.all?(
                 elem(PluginHosts.status(Camel, "camel-test", "tenant-1"), 1),
                 &(&1.in_flight == 0)
               )
             end,
             3_000
           )

    assert Enum.all?(members, &(&1.status == :ready))
  end

  test "a source on a host that does not serve HTTP fails invalid_input, nothing sent" do
    assert %Result{status: :error, error: %Error{type: "invalid_input", message: message}} =
             run(settings(%{"source" => %{"in" => "vars", "name" => "who"}}))

    assert message =~ "protocol is HTTP or HTTPS"
  end

  test "a host that dies mid-call fails the step connection, and the pool serves on" do
    assert %Result{status: :error, error: %Error{type: "connection"}} =
             run(settings(%{"route" => "debug.exit", "inputs" => []}))

    assert %Result{status: :cont} = result = run(settings(%{}))
    assert result.exchange.vars["answer"] == "Hello Ada"
  end
end
