defmodule AlterneraProxy.Plugins.CamelWrittenPickedBeansTest do
  @moduledoc """
  A written route's `toD` that picks the host's data source as the call runs,
  `#erp_${header.company}`, under a bean pattern of `written_routes.beans`
  (`erp_*`): the guard (`WrittenGuard`) takes it only in a toD and only under a
  listed pattern, and the host's check before the toD (`DynamicUriCheck`)
  refuses a value that names no listed bean, or a `${…}` elsewhere in the URI
  whose value would add an option. Against a real plugin host over its port
  and two in-memory H2 databases (`mvn package -Ph2`); without them the tests
  skip.

  async: false — the hosts are configured through the application env.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.CamelHostRun
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.{Error, Result}
  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.Plugins.Camel
  alias AlterneraProxy.Plugins.Camel.HostSpec

  @root Path.expand("../../../packages/alternera_plugin_camel/plugin_host", __DIR__)

  cond do
    not HostSpec.built?(@root) ->
      @moduletag skip: "the Camel package's plugin_host is not built (mvn package)"

    Path.wildcard(Path.join(@root, "target/test-lib/h2-*.jar")) == [] ->
      @moduletag skip: "the Camel plugin_host is built without H2 (mvn package -Ph2)"

    true ->
      :ok
  end

  if reason = CamelHostRun.skip_reason(@root, test_lib: true), do: @moduletag(skip: reason)

  @moduletag :tmp_dir
  @moduletag timeout: 120_000

  @request %{
    id: "exchange-1",
    method: "GET",
    url: "http://h/customers",
    path: "/customers",
    headers: %{},
    pipeline_vars: %{}
  }

  setup %{tmp_dir: tmp_dir} do
    # Not in tmp_dir: a test's name may hold a quote, which H2's RUNSCRIPT
    # path cannot, or a comma, which splits Camel's routes pattern.
    run = System.unique_integer([:positive])
    dir = Path.join(System.tmp_dir!(), "alternera-picked-#{run}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    bean = fn name, customer ->
      init = Path.join(dir, "#{name}.sql")

      File.write!(init, """
      CREATE TABLE IF NOT EXISTS CUSTOMER (ID INT NOT NULL PRIMARY KEY, NAME VARCHAR(80));
      MERGE INTO CUSTOMER KEY (ID) VALUES (1, '#{customer}');
      """)

      """
          - name: #{name}
            type: com.zaxxer.hikari.HikariDataSource
            properties:
              maximumPoolSize: 2
              jdbcUrl: "jdbc:h2:mem:#{name}_#{run};DB_CLOSE_DELAY=-1;INIT=RUNSCRIPT FROM '#{init}'"
      """
    end

    routes = Path.join(dir, "db.yaml")

    File.write!(
      routes,
      "- beans:\n" <>
        bean.("erp_254", "Ada") <>
        bean.("erp_223", "Grace") <> bean.("other", "Secret") <> bean.("erp-db", "Linus")
    )

    previous = Application.get_env(:alternera_plugin_camel, :hosts)

    entry = %{
      name: "camel-picked",
      pool: %{min: 1, max: 1},
      root: @root,
      routes: ["file:" <> routes],
      classpath: ["target/lib/*", "target/test-lib/*"],
      log_path: Path.join(tmp_dir, "host.log"),
      tenant: "tenant-1",
      written_routes: %{components: ["sql"], beans: ["erp_*", "erp-db"]}
    }

    Application.put_env(:alternera_plugin_camel, :hosts, [entry])
    start_supervised!(PluginHosts.pool_child(Camel, CamelHostRun.entry(entry), "tenant-1"))

    assert wait_until(fn ->
             match?(
               {:ok, [%{status: :ready}]},
               PluginHosts.status(Camel, "camel-picked", "tenant-1")
             )
           end)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_plugin_camel, :hosts, previous),
        else: Application.delete_env(:alternera_plugin_camel, :hosts)
    end)

    :ok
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

  defp route(step) do
    """
    - route:
        from:
          uri: direct:main
          steps:
            - #{step}
    """
  end

  defp run(definition, headers, opts \\ []) do
    inputs =
      Enum.map(headers, fn
        {name, {:from_header, header}} ->
          %{
            "name" => name,
            "from" => %{"in" => "request_headers", "name" => header},
            "as" => "header"
          }

        {name, value} ->
          %{"name" => name, "value" => value, "as" => "header"}
      end)

    settings = %{
      "host" => "camel-picked",
      "route" => "main",
      "definition" => definition,
      "inputs" => inputs,
      "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "answer"}}]
    }

    step = %{"plugin" => "camel", "id" => "ext", "settings" => settings}

    pipeline =
      Map.merge(
        %{id: "p", name: "t", tenant_id: "tenant-1"},
        Runner.prepare(%{on_receive: [step]}, %{tenant_id: "tenant-1"})
      )

    request =
      @request
      |> Map.put(:tenant_id, "tenant-1")
      |> Map.put(:headers, Keyword.get(opts, :headers, %{}))

    Runner.run_request(pipeline, request)
  end

  defp check(definition) do
    assert {:ok, %{"diagnostics" => diagnostics}} =
             PluginHosts.check(Camel, "camel-picked", "tenant-1", definition, "main")

    diagnostics
  end

  defp failed(result) do
    assert %Result{status: :error, error: %Error{message: message}} = result
    message
  end

  defp picked,
    do: route(~S|toD: "sql:select NAME from CUSTOMER?dataSource=#erp_${header.company}"|)

  test "a toD picks the listed data source a header names" do
    assert %Result{status: :cont} = result = run(picked(), %{"company" => "254"})
    assert result.exchange.vars["answer"] == [%{"NAME" => "Ada"}]

    assert %Result{status: :cont} = result = run(picked(), %{"company" => "223"})
    assert result.exchange.vars["answer"] == [%{"NAME" => "Grace"}]
  end

  test "a static name the pattern matches is a bean a written route may use" do
    definition = route(~S|to: "sql:select NAME from CUSTOMER?dataSource=#erp_223"|)
    assert %Result{status: :cont} = result = run(definition, %{})
    assert result.exchange.vars["answer"] == [%{"NAME" => "Grace"}]
  end

  test "a listed name is taken as it is, a - in it too" do
    definition = route(~S|to: "sql:select NAME from CUSTOMER?dataSource=#erp-db"|)
    assert check(definition) == []
    assert %Result{status: :cont} = result = run(definition, %{})
    assert result.exchange.vars["answer"] == [%{"NAME" => "Linus"}]
  end

  test "a header naming no bean of the pattern fails the call, the value unnamed" do
    message = failed(run(picked(), %{"company" => "999"}))
    assert message =~ "#erp_${header.company} named no bean a written route may use"
    refute message =~ "999"
    # Placed at the toD the author wrote, not at the check the host put
    # before it (a generated "process…" id labelled "Processor@…").
    assert message =~ ~r/step toD\d* \(check the \$\{…\} values of toD\[sql:/
    refute message =~ "Processor@"
  end

  test "a header that would reach another bean or add an option fails the call" do
    message = failed(run(picked(), %{"company" => "254&dataSource=#other"}))
    assert message =~ "named no bean a written route may use"

    elsewhere =
      route(
        ~S|toD: "sql:select NAME from CUSTOMER?outputType=${header.output}&dataSource=#erp_254"|
      )

    message = failed(run(elsewhere, %{"output" => "SelectList&dataSource=#other"}))
    assert message =~ "${header.output} gave a value with ?, & or #"
    refute message =~ "other"

    # A property placeholder from the request, which Camel would fill in
    # when it resolves the URI the toD built.
    message =
      failed(
        run(elsewhere, %{"output" => {:from_header, "x-output"}},
          headers: %{"x-output" => "{{secret.DB_PASSWORD}}"}
        )
      )

    assert message =~ "${header.output} gave a value with {{ or }}"
    refute message =~ "DB_PASSWORD"

    assert %Result{status: :cont} = run(elsewhere, %{"output" => "SelectOne"})
  end

  test "the guard takes a picked bean only in a toD under a listed pattern" do
    static = route(~S|to: "sql:select NAME from CUSTOMER?dataSource=#erp_${header.company}"|)
    assert [%{"severity" => "error", "message" => message}] = check(static)
    assert message =~ "picks its bean as the call runs, which takes a toD"

    unlisted = route(~S|toD: "sql:select NAME from CUSTOMER?dataSource=#other${header.company}"|)
    assert [%{"severity" => "error", "message" => message}] = check(unlisted)

    assert message =~
             "picks a bean by ${header.company} from other*, which is not a group of beans " <>
               "a written route may use (allowed: erp-db, erp_*)"

    assert check(picked()) == []
  end

  test "the guard refuses a toD query that would paste a value into the SQL" do
    pasted =
      route(
        ~S|toD: "sql:select NAME from CUSTOMER where ID = ${header.id}?dataSource=#erp_${header.company}"|
      )

    assert [%{"severity" => "error", "message" => message}] = check(pasted)
    assert message =~ "a toD fills each ${…} into its query as text"

    parameter =
      route(
        ~S|toD: "sql:select NAME from CUSTOMER where ID = :#id?dataSource=#erp_${header.company}"|
      )

    assert check(parameter) == []
    assert %Result{status: :cont} = result = run(parameter, %{"company" => "223", "id" => "1"})
    assert result.exchange.vars["answer"] == [%{"NAME" => "Grace"}]
  end

  test "the check prepares a picked data source's query on a bean of its pattern" do
    missing =
      route(~S|toD: "sql:select NAME from NO_SUCH_TABLE?dataSource=#erp_${header.company}"|)

    assert [%{"severity" => "warning", "message" => message}] = check(missing)
    assert message =~ "NO_SUCH_TABLE"
  end

  test "the vocabulary lists the beans a pattern stands for by name" do
    assert {:ok, vocabulary} = PluginHosts.vocabulary(Camel, "camel-picked", "tenant-1")
    assert vocabulary["beans"] == ["erp-db", "erp_223", "erp_254"]
  end
end
