defmodule AlterneraProxy.Plugins.CamelWrittenValuesTest do
  @moduledoc """
  The tenant variables and secrets a Camel step's written routes read
  (`{{NAME}}`, `{{secret.NAME}}`): resolved for the tenant and sent beside
  the text (`PluginHosts.Definition`), against a real plugin host over its
  port, and the secrets taken out of what comes back (`Plugin.Secret.scrub/2`).
  The rest of written routes is `CamelWrittenTest`.

  async: false — the hosts are configured through the application env.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TenantVarFixtures
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.CamelHostRun
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.{Error, Result}
  alias AlterneraProxy.Plugin.Secret
  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.{Definition, Step}
  alias AlterneraProxy.Plugins.Camel
  alias AlterneraProxy.Plugins.Camel.HostSpec

  @root Path.expand("../../../packages/alternera_plugin_camel/plugin_host", __DIR__)
  @routes "file:" <> Path.join(@root, "examples/routes") <> "/*.yaml"

  if not HostSpec.built?(@root) do
    @moduletag skip: "the Camel package's plugin_host is not built (mvn package)"
  end

  if reason = CamelHostRun.skip_reason(@root), do: @moduletag(skip: reason)

  @moduletag :tmp_dir
  @moduletag timeout: 120_000

  @secret "s3cr3t-partner-key"

  # Reads a plain variable into the answer, sends the secret to an
  # endpoint (its URI is in the trace), and back as a header.
  @document """
  - route:
      from:
        uri: direct:main
        steps:
          - to: "log:partner-{{secret.PARTNER_KEY}}"
          - setHeader:
              name: X-Partner
              simple: "key {{secret.PARTNER_KEY}}"
          - setBody:
              simple: "{{GREETING}} ${body[name]}"
  """

  setup %{tmp_dir: tmp_dir} do
    tenant = create_tenant()
    create_variable(tenant.id, "GREETING", "Hello")
    create_variable(tenant.id, "PARTNER_KEY", @secret, secret: true)

    previous = Application.get_env(:alternera_plugin_camel, :hosts)

    entry = %{
      name: "camel-values",
      pool: %{min: 1, max: 1},
      root: @root,
      routes: [@routes],
      log_path: Path.join(tmp_dir, "host.log"),
      tenant: tenant.slug,
      written_routes: %{components: ["log"]}
    }

    Application.put_env(:alternera_plugin_camel, :hosts, [entry])
    start_supervised!(PluginHosts.pool_child(Camel, CamelHostRun.entry(entry), tenant.id))

    assert wait_until(fn ->
             match?({:ok, [%{status: :ready}]}, CamelHostRun.status(Camel, "camel-values"))
           end)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_plugin_camel, :hosts, previous),
        else: Application.delete_env(:alternera_plugin_camel, :hosts)
    end)

    # The member's log (`PluginHosts.default_log_path/2`, with its index),
    # read from where it stood when the test began.
    log_path = Path.join("logs", "plugin-host-camel-#{tenant.slug}-camel-values-1.log")
    {:ok, tenant: tenant, log: {log_path, log_size(log_path)}}
  end

  defp wait_until(fun, timeout \\ 60_000), do: wait_until(fun, now() + timeout, :deadline)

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

  defp log_size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size
      {:error, _none} -> 0
    end
  end

  defp log_since({path, from}) do
    text = File.read!(path)
    binary_part(text, from, byte_size(text) - from)
  end

  defp settings(definition) do
    %{
      "host" => "camel-values",
      "route" => "main",
      "definition" => definition,
      "inputs" => [%{"name" => "name", "value" => "Ada"}],
      "targets" => [
        %{"output" => "body", "to" => %{"in" => "vars", "name" => "answer"}},
        %{"output" => "headers", "to" => %{"in" => "vars", "name" => "headers"}}
      ]
    }
  end

  defp run(settings, tenant_id) do
    step = %{"plugin" => "camel", "id" => "ext", "settings" => settings}

    pipeline =
      Map.merge(
        %{id: "p", name: "t", tenant_id: tenant_id},
        Runner.prepare(%{on_receive: [step]}, %{tenant_id: tenant_id})
      )

    Runner.run_request(pipeline, %{
      id: "exchange-1",
      method: "GET",
      url: "http://h/",
      path: "/",
      headers: %{},
      tenant_id: tenant_id
    })
  end

  defp summary(%Result{outcomes: outcomes}) do
    %{summary: summary} = Enum.find(outcomes, &(&1.plugin == "camel"))
    summary
  end

  test "the routes read the tenant's variables and secrets; the secret never comes back",
       %{tenant: tenant, log: log} do
    result = run(settings(@document), tenant.id)

    assert result.status == :cont
    assert result.exchange.vars["answer"] == "Hello Ada"
    assert result.exchange.vars["headers"]["x-partner"] == "key {{secret.PARTNER_KEY}}"

    labels = Enum.map_join(summary(result).trace, "\n", & &1["label"])
    assert labels =~ "partner-{{secret.PARTNER_KEY}}"
    refute inspect(summary(result)) =~ @secret
    # Camel's log: endpoint names its logger after the endpoint.
    assert wait_until(fn -> log_since(log) =~ "partner-{{secret.PARTNER_KEY}}" end, 5_000)
    refute log_since(log) =~ @secret
  end

  test "a route's error quotes no secret", %{tenant: tenant} do
    text = """
    - route:
        from:
          uri: direct:main
          steps:
            - setProperty:
                name: AlterneraErrorType
                constant: refused
            - setProperty:
                name: AlterneraErrorMessage
                simple: "the partner refused {{secret.PARTNER_KEY}}"
            - stop: {}
    """

    assert %Result{status: :error, error: %Error{type: "refused", message: message}} =
             run(settings(text), tenant.id)

    assert message == "the partner refused {{secret.PARTNER_KEY}}"
  end

  test "a reference the tenant does not define fails the step before anything is sent",
       %{tenant: tenant} do
    text = String.replace(@document, "{{GREETING}}", "{{NO_SUCH}}")

    assert %Result{status: :error, error: %Error{type: "unresolved_variable", message: message}} =
             run(settings(text), tenant.id)

    assert message =~ "{{NO_SUCH}}"
  end

  test "a changed value is another document", %{tenant: tenant} do
    {values, []} = Secret.values(Camel, "definition", tenant.id, @document)
    assert values == %{"GREETING" => "Hello", "secret.PARTNER_KEY" => @secret}

    first = Definition.new(tenant.id, @document, values)
    second = Definition.new(tenant.id, @document, %{values | "GREETING" => "Hi"})
    assert first.hash != second.hash
    refute inspect(first) =~ @secret
  end

  test "the step lists what the routes read, secrets allowed" do
    written =
      for {"{{" <> _ = text, kind} <- Camel.templates(settings(@document)), do: {text, kind}

    assert Enum.sort(written) == [{"{{GREETING}}", :secret}, {"{{secret.PARTNER_KEY}}", :secret}]
  end

  test "the check sends the values: the references pass, an unknown one is refused on its line",
       %{tenant: tenant} do
    assert {:ok, %{diagnostics: []}} = Step.check(Camel.step(), settings(@document), tenant.id)

    text = String.replace(@document, "{{GREETING}}", "{{NO_SUCH}}")

    assert {:ok, %{diagnostics: [proxy, %{severity: :error, line: 10, message: message}]}} =
             Step.check(Camel.step(), settings(text), tenant.id)

    # Why it did not resolve, from the proxy; where, from the host.
    assert %{severity: :error, line: nil} = proxy
    assert proxy.message =~ "NO_SUCH"
    assert message =~ "{{NO_SUCH}} is not a variable or secret"
  end

  test "a secret that comes back URL-encoded is scrubbed too", %{tenant: tenant, log: log} do
    create_variable(tenant.id, "SPACED_KEY", "two words/and+more", secret: true)

    text = """
    - route:
        from:
          uri: direct:main
          steps:
            - to: "log:k-{{secret.SPACED_KEY}}"
            - setHeader:
                name: X-Partner
                simple: "{{secret.SPACED_KEY}}"
            - setBody:
                simple: "{{GREETING}} ${body[name]}"
    """

    result = run(settings(text), tenant.id)
    assert result.status == :cont
    assert result.exchange.vars["headers"]["x-partner"] == "{{secret.SPACED_KEY}}"

    shown = inspect(summary(result))

    for form <- ["two words/and+more", "two+words%2Fand%2Bmore", "two%20words%2Fand%2Bmore"] do
      refute shown =~ form
      refute log_since(log) =~ form
    end
  end

  test "a changed value changes the preview's fingerprint", %{tenant: tenant} do
    salute = create_variable(tenant.id, "SALUTE", "Hello")
    text = String.replace(@document, "{{GREETING}}", "{{SALUTE}}")

    fingerprint = fn ->
      step = %{"plugin" => "camel", "id" => "ext", "settings" => settings(text)}

      pipeline =
        Map.merge(
          %{id: "p", name: "t", tenant_id: tenant.id},
          Runner.prepare(%{on_receive: [step]}, %{tenant_id: tenant.id})
        )

      result =
        Runner.run_request(
          pipeline,
          %{
            id: "x",
            method: "GET",
            url: "http://h/",
            path: "/",
            headers: %{},
            tenant_id: tenant.id,
            pipeline_dry_run: true
          }
        )

      summary(result).fingerprint
    end

    before = fingerprint.()
    assert is_binary(before)

    salute
    |> Ash.Changeset.for_update(:update, %{value: "Hi"}, tenant: tenant.id)
    |> Ash.update!(tenant: tenant.id, authorize?: false)

    refute fingerprint.() == before
  end

  test "Try sends the values too, and its trace quotes no secret", %{tenant: tenant} do
    assert {:ok, %{body: "Hello Bea", headers: headers, trace: trace}} =
             Step.try_call(Camel.step(), settings(@document), %{"name" => "Bea"}, nil, tenant.id)

    assert headers["X-Partner"] == "key {{secret.PARTNER_KEY}}" or
             headers["x-partner"] == "key {{secret.PARTNER_KEY}}"

    refute inspect(trace) =~ @secret
  end
end
