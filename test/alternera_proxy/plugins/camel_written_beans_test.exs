defmodule AlterneraProxy.Plugins.CamelWrittenBeansTest do
  @moduledoc """
  The beans a Camel step's written document defines (`beans:`, the host's
  `WrittenBeans`): created from the host entry's `bean_types`, checked
  against `jdbc_urls` and `max_pool_size`, shared by content and closed
  when unused, against a real plugin host over its port. The pool points
  at a host name that does not resolve, so a call fails to connect and
  nothing reaches a database.

  async: false — the hosts are configured through the application env.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TenantVarFixtures
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.CamelHostRun
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.{Error, Result}
  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.Step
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

  @password "pw-s3cr3t-crm"

  @bean """
  - beans:
      - name: crm
        type: com.zaxxer.hikari.HikariDataSource
        properties:
          jdbcUrl: "jdbc:sqlserver://crm.invalid:1433;databaseName=crm;encrypt=false"
          username: "{{DB_USER}}"
          password: "{{secret.DB_PASSWORD}}"
          connectionTimeout: 250
  """

  @route """
  - route:
      from:
        uri: direct:main
        steps:
          - to: "sql:select 1?dataSource=#crm"
  """

  setup %{tmp_dir: tmp_dir} do
    tenant = create_tenant()
    create_variable(tenant.id, "DB_USER", "app")
    create_variable(tenant.id, "DB_PASSWORD", @password, secret: true)

    previous = Application.get_env(:alternera_plugin_camel, :hosts)

    entry = %{
      name: "camel-beans",
      pool: %{min: 1, max: 1},
      root: @root,
      routes: [@routes],
      log_path: Path.join(tmp_dir, "host.log"),
      tenant: tenant.slug,
      written_routes: %{
        components: ["sql", "log"],
        # The second is on no class path: the host names it at start, and
        # a step that defines one is refused with the reason.
        bean_types: ["com.zaxxer.hikari.HikariDataSource", "com.example.NotHere"],
        jdbc_urls: ["jdbc:sqlserver://*.invalid:1433;databaseName=*;encrypt=false"],
        max_pool_size: 3,
        bean_idle_seconds: 1,
        max_definitions: 1
      }
    }

    Application.put_env(:alternera_plugin_camel, :hosts, [entry])
    start_supervised!(PluginHosts.pool_child(Camel, CamelHostRun.entry(entry), tenant.id))

    assert wait_until(fn ->
             match?({:ok, [%{status: :ready}]}, CamelHostRun.status(Camel, "camel-beans"))
           end)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_plugin_camel, :hosts, previous),
        else: Application.delete_env(:alternera_plugin_camel, :hosts)
    end)

    log_path = Path.join("logs", "plugin-host-camel-#{tenant.slug}-camel-beans-1.log")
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

  defp count(text, part), do: length(String.split(text, part)) - 1

  defp settings(definition) do
    %{
      "host" => "camel-beans",
      "route" => "main",
      "definition" => definition,
      "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "answer"}}]
    }
  end

  defp run(definition, tenant_id) do
    step = %{"plugin" => "camel", "id" => "ext", "settings" => settings(definition)}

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

  defp labels(%Result{outcomes: outcomes}) do
    %{summary: summary} = Enum.find(outcomes, &(&1.plugin == "camel"))
    Enum.map_join(summary[:trace] || [], "\n", & &1["label"])
  end

  test "a route uses the pool its document defines, named by its content, the password kept out",
       %{tenant: tenant, log: log} do
    assert %Result{status: :error, error: %Error{message: message}} =
             result = run(@bean <> @route, tenant.id)

    # The pool was created and tried: the host name does not resolve.
    assert message =~ "crm.invalid" or message =~ "Connection" or message =~ "connection"
    refute message =~ "no bean"
    refute inspect(result) =~ @password
    refute labels(result) =~ "alternera.w."

    assert wait_until(fn -> log_since(log) =~ "opened written bean crm" end, 5_000)
    refute log_since(log) =~ @password
  end

  test "two documents with the same bean share one pool; one no definition holds is closed",
       %{tenant: tenant, log: log} do
    run(@bean <> @route, tenant.id)

    # Another route text, the same bean: max_definitions 1 evicts the
    # first definition, and the second takes the pool over.
    other = String.replace(@route, "select 1", "select 2")
    run(@bean <> other, tenant.id)
    assert count(log_since(log), "opened written bean crm") == 1

    # A third with another pool evicts the second: crm is held by no one
    # and closes after bean_idle_seconds.
    third = String.replace(@bean, "databaseName=crm", "databaseName=crm2")
    run(third <> @route, tenant.id)
    assert count(log_since(log), "opened written bean crm") == 2
    assert wait_until(fn -> log_since(log) =~ "closed written bean crm" end, 10_000)
  end

  test "the check refuses each bean the rules do not allow, on its line, and routes keep their lines",
       %{tenant: tenant} do
    text = """
    - beans:
        - name: other
          type: java.util.ArrayList
        - name: far
          type: com.zaxxer.hikari.HikariDataSource
          properties:
            jdbcUrl: "jdbc:sqlserver://db.example.com:1433;databaseName=x"
        - name: big
          type: com.zaxxer.hikari.HikariDataSource
          properties:
            maximumPoolSize: 50
        - name: loader
          type: com.zaxxer.hikari.HikariDataSource
          properties:
            driverClassName: com.example.Driver
    - route:
        from:
          uri: direct:main
          steps:
            - to: "sql:select 1?dataSource=#nosuch"
    """

    assert {:ok, %{diagnostics: diagnostics}} =
             Step.check(Camel.step(), settings(text), tenant.id)

    by_line = Map.new(diagnostics, &{&1.line, &1.message})
    assert by_line[2] =~ "java.util.ArrayList is not one this host lets a step create"
    assert by_line[4] =~ "names a database this host does not let a step connect to"
    assert by_line[8] =~ "maximumPoolSize is at most 3"
    assert by_line[12] =~ "driverClassName is not one a step may set"
    assert by_line[20] =~ "#nosuch is not a bean a written route may use"
  end

  # A check creates the beans (and connects to nothing): every setter it
  # calls must be callable, in a native image too (plugin_host/native-image).
  test "any property a step may set is set, beyond those the tests recorded", %{tenant: tenant} do
    text =
      """
      - beans:
          - name: crm
            type: com.zaxxer.hikari.HikariDataSource
            properties:
              jdbcUrl: "jdbc:sqlserver://crm.invalid:1433;databaseName=crm;encrypt=false"
              minimumIdle: 0
              idleTimeout: 60000
              readOnly: true
              schema: sales
              autoCommit: false
      """ <> @route

    assert {:ok, %{diagnostics: diagnostics}} =
             Step.check(Camel.step(), settings(text), tenant.id)

    assert Enum.filter(diagnostics, &(&1.severity == :error)) == []
  end

  test "an allowed type the host cannot load is refused with the reason", %{tenant: tenant} do
    text =
      """
      - beans:
          - name: gone
            type: com.example.NotHere
      """ <> @route

    assert {:ok, %{diagnostics: diagnostics}} =
             Step.check(Camel.step(), settings(text), tenant.id)

    assert %{message: message} = Enum.find(diagnostics, &(&1.line == 2))

    reason =
      if CamelHostRun.native?(),
        do: "this native image has no metadata for the type",
        else: "it is not on the class path"

    assert message =~ "this host cannot create a com.example.NotHere: #{reason}"
  end

  test "a #bean in a to's parameters: map is checked as one in its uri", %{tenant: tenant} do
    text = """
    - route:
        from:
          uri: direct:main
          steps:
            - to:
                uri: "sql:select 1"
                parameters:
                  dataSource: "#nosuch"
    """

    assert {:ok, %{diagnostics: [%{severity: :error, message: message} | _]}} =
             Step.check(Camel.step(), settings(text), tenant.id)

    assert message =~ "#nosuch is not a bean a written route may use"
  end

  test "the vocabulary lists the bean types with the properties a step may set, and sql's options",
       %{tenant: tenant} do
    assert {:ok, vocabulary} = PluginHosts.vocabulary(Camel, "camel-beans", tenant.id)

    hikari = vocabulary["bean_types"]["com.zaxxer.hikari.HikariDataSource"]["properties"]
    assert hikari["jdbcUrl"] == "text"
    assert hikari["maximumPoolSize"] == "integer"
    assert hikari["autoCommit"] == "boolean"
    refute Map.has_key?(hikari, "driverClassName")
    refute Map.has_key?(hikari, "dataSourceJNDI")

    assert vocabulary["types"]["document"]["properties"] |> Map.keys() |> Enum.sort() ==
             ["beans", "route"]

    assert vocabulary["types"]["bean"]["properties"]["type"]["enum"] ==
             ["com.zaxxer.hikari.HikariDataSource"]

    sql = vocabulary["components"]["sql"]
    assert [%{"name" => "query"} | _] = sql["path"]
    assert sql["options"]["outputType"]["enum"] |> Enum.member?("SelectOne")
    assert Map.has_key?(sql["options"], "dataSource")
    # A consumer's option: a written URI is a to.
    refute Map.has_key?(sql["options"], "onConsume")
  end

  test "the check passes a document with a bean, and a define refuses what it refuses",
       %{tenant: tenant} do
    assert {:ok, %{diagnostics: []}} =
             Step.check(Camel.step(), settings(@bean <> @route), tenant.id)

    assert {:ok, %{diagnostics: [%{severity: :error, line: 9, message: message}]}} =
             Step.check(Camel.step(), settings(@bean <> @bean <> @route), tenant.id)

    assert message =~ "one beans: entry"

    assert %Result{status: :error, error: %Error{message: refused}} =
             run(String.replace(@bean, "crm.invalid", "crm.example.com") <> @route, tenant.id)

    assert refused =~ "names a database this host does not let a step connect to"

    refute refused =~ @password
  end

  test "a block value in a bean keeps the next entry's lines", %{tenant: tenant} do
    text = """
    - beans:
        - name: crm
          type: com.zaxxer.hikari.HikariDataSource
          properties:
            jdbcUrl: "jdbc:sqlserver://crm.invalid:1433;databaseName=crm;encrypt=false"
            poolName: |
              crm-pool
    - route:
        from:
          uri: direct:main
          steps:
            - to: "sql:select 1?dataSource=#crm"
    """

    assert {:ok, %{diagnostics: [], routes: ["main"]}} =
             Step.check(Camel.step(), settings(text), tenant.id)
  end

  test "an address the patterns do not spell out is refused: an added property, a leading space",
       %{tenant: tenant} do
    for url <- [
          "jdbc:sqlserver://crm.invalid:1433;databaseName=crm;encrypt=false;serverName=db.example.com",
          "jdbc:sqlserver://crm.invalid:1433;databaseName=crm;serverName=db.example.com;encrypt=false",
          " jdbc:sqlserver://db.example.com:1433;databaseName=crm;encrypt=false"
        ] do
      text =
        String.replace(
          @bean,
          "jdbc:sqlserver://crm.invalid:1433;databaseName=crm;encrypt=false",
          url
        )

      assert {:ok, %{diagnostics: [%{line: 2, message: message}]}} =
               Step.check(Camel.step(), settings(text <> @route), tenant.id),
             url

      assert message =~ "names a database this host does not let a step connect to"
    end
  end

  test "a #name with a space after it is refused, not looked up as written", %{tenant: tenant} do
    route = String.replace(@route, "#crm", "#crm &outputType=SelectOne")

    assert {:ok, %{diagnostics: [%{message: message}]}} =
             Step.check(Camel.step(), settings(@bean <> route), tenant.id)

    assert message =~ "is not a bean a written route may use"
  end

  test "a null key is refused on its line", %{tenant: tenant} do
    route = String.replace(@route, "    from:", "    ~: x\n    from:")

    assert {:ok, %{diagnostics: [%{line: 10, message: message}]}} =
             Step.check(Camel.step(), settings(@bean <> route), tenant.id)

    assert message =~ "is not allowed in a written route"
  end

  test "a pool closed and opened again is the new one, for a toD too", %{tenant: tenant, log: log} do
    dynamic = String.replace(@route, "- to: \"sql:", "- toD: \"sql:")
    run(@bean <> dynamic, tenant.id)

    # Another pool evicts the definition; crm closes when unused.
    run(String.replace(@bean, "databaseName=crm", "databaseName=crm2") <> @route, tenant.id)
    assert wait_until(fn -> log_since(log) =~ "closed written bean crm" end, 10_000)

    assert %Result{status: :error, error: %Error{message: message}} =
             run(@bean <> dynamic, tenant.id)

    refute message =~ "has been closed"
    assert count(log_since(log), "opened written bean crm") == 3
  end
end
