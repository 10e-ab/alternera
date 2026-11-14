defmodule AlterneraProxy.Plugins.CamelWrittenTest do
  @moduledoc """
  Camel routes written in a step ("written here", `PluginHosts.Definition`)
  run by the pipeline runner against a real plugin host whose entry has
  `written_routes`: a pool of two members of the Camel package's
  plugin_host (built with `mvn package`; skipped when it is not), called
  over its port. The HTTP channel's half is in `PluginHosts.HttpCallTest`.

  async: false — the hosts are configured through the application env.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.{Error, Result}
  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.{Definition, Step}
  alias AlterneraProxy.Plugins.Camel
  alias AlterneraProxy.Plugins.Camel.HostSpec

  @root Path.expand("../../../packages/alternera_plugin_camel/plugin_host", __DIR__)
  @routes "file:" <> Path.join(@root, "examples/routes") <> "/*.yaml"

  if not HostSpec.built?(@root) do
    @moduletag skip: "the Camel package's plugin_host is not built (mvn package)"
  end

  @moduletag :tmp_dir
  @moduletag timeout: 120_000

  @request %{
    id: "exchange-1",
    method: "GET",
    url: "http://h/customers/C-1",
    path: "/customers/C-1",
    headers: %{},
    pipeline_vars: %{"who" => "Ada"}
  }

  @lookup """
  - route:
      id: lookup
      from:
        uri: direct:main
        steps:
          - setProperty:
              name: who
              simple: "${body[name]}"
          - to: direct:shape
          - to: direct:greet
          - setBody:
              simple: "${body} (via ${exchangeProperty.who})"
  - route:
      from:
        uri: direct:shape
        steps:
          - log: "shaping ${body[name]}"
  """

  setup %{tmp_dir: tmp_dir} do
    previous = Application.get_env(:alternera_plugin_camel, :hosts)

    entry = %{
      name: "camel-written",
      size: 2,
      root: @root,
      routes: [@routes],
      log_path: Path.join(tmp_dir, "host.log"),
      reload: true,
      tenants: ["tenant-1", "tenant-2"],
      written_routes: %{components: ["log"], calls: ["greet"], max_definitions: 2}
    }

    # Configured, never started: what it refuses, it refuses before calling.
    plain = %{name: "camel-plain", root: @root, routes: [@routes], tenants: ["tenant-1"]}

    Application.put_env(:alternera_plugin_camel, :hosts, [entry, plain])
    start_supervised!(PluginHosts.pool_child(Camel, entry))

    assert wait_until(fn ->
             match?(
               {:ok, [%{status: :ready}, %{status: :ready}]},
               PluginHosts.status(Camel, "camel-written")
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

  defp settings(definition, overrides \\ %{}) do
    Map.merge(
      %{
        "host" => "camel-written",
        "route" => "main",
        "definition" => definition,
        "inputs" => [%{"name" => "name", "value" => "${var.who}"}],
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "answer"}}]
      },
      overrides
    )
  end

  defp run(settings, tenant \\ "tenant-1", identity \\ %{}) do
    step = %{"plugin" => "camel", "id" => "ext", "settings" => settings}

    pipeline =
      Map.merge(
        %{id: "p", name: "t", tenant_id: tenant},
        Runner.prepare(%{on_receive: [step]}, Map.merge(%{tenant_id: tenant}, identity))
      )

    Runner.run_request(pipeline, Map.put(@request, :tenant_id, tenant))
  end

  defp summary(%Result{outcomes: outcomes}) do
    %{summary: summary} = Enum.find(outcomes, &(&1.plugin == "camel"))
    summary
  end

  defp refused(definition) do
    assert %Result{status: :error, error: %Error{type: "operation_failed", message: message}} =
             run(settings(definition))

    assert message =~ "invalid_definition"
    message
  end

  defp route(steps) do
    """
    - route:
        from:
          uri: direct:main
          steps:
    #{steps |> String.split("\n", trim: true) |> Enum.map_join("\n", &("        " <> &1))}
    """
  end

  test "a written route answers, calling its own route and a host route it may call" do
    result = run(settings(@lookup))

    assert result.status == :cont
    assert result.exchange.vars["answer"] == "Hello Ada (via Ada)"

    # The trace names the routes as written, without the document's hash.
    routes = summary(result).trace |> Enum.map(& &1["route"]) |> Enum.uniq()
    assert routes == ["main", "shape", "greet"]
  end

  test "every member learns the document on its first call there" do
    for _ <- 1..12 do
      assert run(settings(@lookup)).exchange.vars["answer"] == "Hello Ada (via Ada)"
    end
  end

  test "written routes are not operations of the host" do
    assert run(settings(@lookup)).status == :cont
    {:ok, ops} = PluginHosts.catalogue(Camel, "camel-written")
    names = Enum.map(ops, & &1["name"])
    assert "greet" in names
    refute Enum.any?(names, &(&1 in ["main", "shape"] or &1 =~ ~r/\A[0-9a-f]{32}\./))
  end

  test "the same text of two tenants is two documents, each tenant's own" do
    assert Definition.new("tenant-1", @lookup).hash != Definition.new("tenant-2", @lookup).hash
    assert run(settings(@lookup), "tenant-2").exchange.vars["answer"] == "Hello Ada (via Ada)"
    assert run(settings(@lookup), "tenant-1").exchange.vars["answer"] == "Hello Ada (via Ada)"
  end

  test "a reload removes the written routes, and the next call defines them again" do
    assert run(settings(@lookup)).status == :cont
    assert {:ok, _ops} = PluginHosts.reload(Camel, "camel-written")
    assert run(settings(@lookup)).exchange.vars["answer"] == "Hello Ada (via Ada)"
  end

  test "past max_definitions the least recently used goes, and comes back when called" do
    texts =
      for n <- 1..3 do
        route("""
        - setBody:
            constant: "doc #{n}"
        """)
      end

    for {text, n} <- Enum.with_index(texts, 1) do
      assert run(settings(text)).exchange.vars["answer"] == "doc #{n}"
    end

    assert run(settings(hd(texts))).exchange.vars["answer"] == "doc 1"
  end

  describe "the guard rails refuse" do
    test "a component the host does not list" do
      assert refused(route(~s(- to: "file:/tmp/out"))) =~ "the component file is not allowed"
    end

    test "a direct: call of a host route it does not list" do
      assert refused(route("- to: direct:shout")) =~ "direct:shout is neither"
    end

    test "a step that runs code" do
      assert refused(route("- process:\n    ref: anything")) =~ "the step process is not allowed"
    end

    test "a bean, and a #bean reference it does not list" do
      assert refused("- beans:\n    - name: x\n      type: java.util.ArrayList\n" <> @lookup) =~
               "route: entries only"

      assert refused(route(~s(- to: "log:x?exchangeFormatter=#formatter"))) =~
               "#formatter is not a bean"
    end

    test "simple that reads the host or calls a method" do
      for expression <- ["${env:HOME}", "${properties:mssql.password}", "${body.toUpperCase()}"] do
        assert refused(route("- setBody:\n    simple: \"#{expression}\"")) =~ "is not allowed"
      end
    end

    test "a placeholder, which would read the host's own properties" do
      assert refused(route(~s(- setBody:\n    constant: "{{mssql.password}}"))) =~
               "{{mssql.password}} is not a variable"
    end

    test "a language the host does not list" do
      assert refused(route("- setBody:\n    groovy: \"1 + 1\"")) =~ "the language groovy"
    end

    # Camel autowires camel-sql's dataSource from the registry's one data
    # source: a written sql: that names none would run as that bean.
    test "an endpoint that would use a bean of the host's its component picked itself",
         %{tmp_dir: tmp_dir} do
      beans = Path.join(tmp_dir, "beans")
      File.mkdir_p!(beans)

      File.write!(Path.join(beans, "erp.yaml"), """
      - beans:
          - name: erp
            type: com.zaxxer.hikari.HikariDataSource
      """)

      entry = %{
        name: "camel-ds",
        size: 1,
        root: @root,
        routes: [@routes, "file:" <> beans <> "/*.yaml"],
        log_path: Path.join(tmp_dir, "ds.log"),
        tenants: ["tenant-1"],
        written_routes: %{components: ["sql", "log"], beans: ["crm"]}
      }

      Application.put_env(
        :alternera_plugin_camel,
        :hosts,
        Application.get_env(:alternera_plugin_camel, :hosts) ++ [entry]
      )

      start_supervised!(PluginHosts.pool_child(Camel, entry))

      assert wait_until(fn ->
               match?({:ok, [%{status: :ready}]}, PluginHosts.status(Camel, "camel-ds"))
             end)

      ds = fn definition ->
        run(settings(definition, %{"host" => "camel-ds", "inputs" => []}))
      end

      assert %Result{status: :error, error: %Error{message: message}} =
               ds.(route(~s(- to: "sql:select 1")))

      assert message =~ "invalid_definition"
      assert message =~ "the sql component's dataSource is a bean of this host's"

      # A component with nothing of the host's in it is fine.
      assert ds.(route(~s(- setBody:\n    constant: "ok"\n- to: "log:x"))).exchange.vars[
               "answer"
             ] == "ok"
    end
  end

  test "a host whose entry has no written_routes is unavailable, nothing sent" do
    assert %Result{status: :error, error: %Error{type: "unavailable", message: message}} =
             run(settings(@lookup, %{"host" => "camel-plain"}))

    assert message =~ "takes no written routes"
  end

  test "the preview sends nothing, and a changed document is another call" do
    preview = run(settings(@lookup), "tenant-1", %{dry_run?: true})
    other = run(settings(@lookup <> "# changed\n"), "tenant-1", %{dry_run?: true})

    assert summary(preview).would_call =~ "camel-written main"
    refute summary(preview).fingerprint == summary(other).fingerprint
  end

  test "settings: the entry is a route name, the document text and not empty" do
    assert {:error, [message]} = Camel.init(settings("  "))
    assert message =~ "definition is empty"

    assert {:error, [message]} = Camel.init(settings(@lookup, %{"route" => "a/b"}))
    assert message =~ "is not a route name"

    assert {:error, [message]} = Camel.init(settings(42))
    assert message =~ "definition must be text"
  end

  describe "Try" do
    test "calls the written route with the sample values" do
      assert {:ok, %{body: "Hello Bea (via Bea)"}} =
               Step.try_call(Camel.step(), settings(@lookup), %{"name" => "Bea"}, nil, "tenant-1")
    end

    test "a document that is not YAML says where" do
      assert {:error, %{"type" => "invalid_definition", "line" => 2, "column" => 1} = error} =
               Step.try_call(
                 Camel.step(),
                 settings("- route:\n\tfrom:\n      uri: direct:main\n"),
                 %{},
                 nil,
                 "tenant-1"
               )

      assert error["message"] =~ "not YAML"
    end
  end
end
