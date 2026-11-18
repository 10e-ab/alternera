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

  alias AlterneraProxy.CamelHostRun
  alias AlterneraProxy.Pipelines.PluginSaveWarnings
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

  if reason = CamelHostRun.skip_reason(@root), do: @moduletag(skip: reason)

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
      pool: %{min: 2, max: 2},
      root: @root,
      routes: [@routes],
      log_path: Path.join(tmp_dir, "host.log"),
      reload: true,
      tenant: "tenant-1",
      written_routes: %{components: ["log"], calls: ["greet"], max_definitions: 2}
    }

    # The tenant's, but does not run: what it refuses, it refuses before
    # calling.
    plain = %{
      name: "camel-plain",
      root: @root,
      routes: [@routes],
      pool: %{min: 0, max: 1},
      tenant: "tenant-1"
    }

    Application.put_env(:alternera_plugin_camel, :hosts, [entry, plain])
    start_supervised!(PluginHosts.pool_child(Camel, CamelHostRun.entry(entry), "tenant-1"))
    start_supervised!(CamelHostRun.unstartable(PluginHosts.pool_child(Camel, plain, "tenant-1")))

    assert wait_until(fn ->
             match?(
               {:ok, [%{status: :ready}, %{status: :ready}]},
               PluginHosts.status(Camel, "camel-written", "tenant-1")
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

  test "a long step label comes whole in the trace, not cut at 120 characters" do
    text = String.duplicate("word ", 100)
    result = run(settings(route(~s(- log: "#{text}"\n- setBody:\n    constant: done))))

    assert result.status == :cont
    labels = Enum.map(summary(result).trace, & &1["label"])
    assert Enum.any?(labels, &(&1 == "log[#{text}]"))
  end

  test "past 8000 characters of labels, the shortest long ones are cut to 120 first" do
    query = String.duplicate("x", 3_000)
    logs = Enum.map_join(1..10, "\n", fn n -> ~s(- log: "#{n}#{String.duplicate("y", 600)}") end)

    result =
      run(settings(route(~s(- log: "#{query}"\n) <> logs <> "\n- setBody:\n    constant: done")))

    assert result.status == :cont
    labels = Enum.map(summary(result).trace, & &1["label"])

    # The longest stays whole; three of the 600s are cut, the rest kept.
    assert "log[#{query}]" in labels
    ys = Enum.filter(labels, &(&1 =~ "yyy"))
    assert length(ys) == 10
    assert Enum.count(ys, &(String.length(&1) == 120 and String.ends_with?(&1, "…"))) == 3
    assert Enum.count(ys, &(String.length(&1) > 600)) == 7
  end

  # Every step (`WrittenGuard.STEPS`), every default language, a result type
  # and every convert type (`CONVERT_TYPES`) a written route may hold: what a
  # native image must take (record_native_metadata.sh records it from this
  # run, and PLUGIN_HOST_NATIVE=1 runs it against the image).
  @every """
  - route:
      from:
        uri: direct:main
        steps:
          - convertBodyTo:
              type: java.util.Map
          - setVariable:
              name: who
              jsonpath: "$.name"
          - setProperty:
              name: tier
              constant: gold
          - setHeader:
              name: XCount
              simple:
                expression: "${random(3,4)}"
                resultType: java.lang.Integer
          - setHeader:
              name: copy
              header: XCount
          - removeHeader:
              name: copy
          - setHeader:
              name: XGone
              constant: x
          - removeHeaders:
              pattern: "XGone*"
          - setProperty:
              name: scratchOne
              exchangeProperty: tier
          - setProperty:
              name: scratchTwo
              variable: who
          - removeProperty:
              name: scratchOne
          - removeProperties:
              pattern: "scratch*"
          - filter:
              simple: "${exchangeProperty.tier} == 'gold'"
              steps:
                - setVariable:
                    name: seen
                    constant: "yes"
                - log: "gold ${variable.who}"
          - choice:
              when:
                - simple: "${variable.who} == 'Ada'"
                  steps:
                    - setBody:
                        constant: "12"
              otherwise:
                steps:
                  - setBody:
                      constant: "0"
          - convertBodyTo:
              type: Integer
          - convertBodyTo:
              type: java.lang.Integer
          - convertBodyTo:
              type: Long
          - convertBodyTo:
              type: java.lang.Long
          - convertBodyTo:
              type: Double
          - convertBodyTo:
              type: java.lang.Double
          - convertBodyTo:
              type: String
          - convertBodyTo:
              type: java.lang.String
          - convertBodyTo:
              type: byte[]
          - convertBodyTo:
              type: String
          - setVariable:
              name: number
              simple: "${body}"
          - setBody:
              constant: "true"
          - convertBodyTo:
              type: Boolean
          - convertBodyTo:
              type: java.lang.Boolean
          - setVariable:
              name: flag
              simple: "${body}"
          - doTry:
              steps:
                - setBody:
                    constant: twelve
                - convertBodyTo:
                    type: java.lang.Integer
              doCatch:
                - exception:
                    - java.lang.NumberFormatException
                    - java.lang.IllegalArgumentException
                  steps:
                    - setVariable:
                        name: caught
                        simple: "${exception.message}"
              doFinally:
                steps:
                  - setProperty:
                      name: done
                      constant: "yes"
          - setBody:
              constant: "a,b,c"
          - split:
              simple: "${body}"
              steps:
                - to: "log:every?level=OFF"
                - toD: "log:every-${body}?level=OFF"
          - setVariable:
              name: year
              simple: "${date:now:yyyy}"
          - transform:
              simple: "${variable.who} ${variable.seen} ${variable.number} ${exchangeProperty.done} ${header.XCount} ${variable.flag} ${variable.year}"
          - to: direct:tail
          - setBody:
              constant: never reached
  - route:
      from:
        uri: direct:tail
        steps:
          - setBody:
              simple: "${body} [${variable.caught}]"
          - stop: {}
  """

  test "a document with every step, language and convert type a written route may hold" do
    result = run(settings(@every))

    assert result.status == :cont, inspect(result.error)
    year = Date.utc_today().year

    assert result.exchange.vars["answer"] =~
             ~r/\AAda yes 12\.0 yes 3 true #{year} \[.*twelve.*\]\z/
  end

  test "every member learns the document on its first call there" do
    for _ <- 1..12 do
      assert run(settings(@lookup)).exchange.vars["answer"] == "Hello Ada (via Ada)"
    end
  end

  test "written routes are not operations of the host" do
    assert run(settings(@lookup)).status == :cont
    {:ok, ops} = PluginHosts.catalogue(Camel, "camel-written", "tenant-1")
    names = Enum.map(ops, & &1["name"])
    assert "greet" in names
    refute Enum.any?(names, &(&1 in ["main", "shape"] or &1 =~ ~r/\A[0-9a-f]{32}\./))
  end

  test "the same text of two tenants is two documents, and the host runs its own tenant's" do
    assert Definition.new("tenant-1", @lookup).hash != Definition.new("tenant-2", @lookup).hash
    assert run(settings(@lookup), "tenant-1").exchange.vars["answer"] == "Hello Ada (via Ada)"
    assert run(settings(@lookup), "tenant-2").status == :error
  end

  test "a reload removes the written routes, and the next call defines them again" do
    assert run(settings(@lookup)).status == :cont
    assert {:ok, _ops} = PluginHosts.reload(Camel, "camel-written", "tenant-1")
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

    test "a bean on a host with no bean_types, and a #bean reference it does not list" do
      assert refused("- beans:\n    - name: x\n      type: java.util.ArrayList\n" <> @lookup) =~
               "this host takes no beans written in a step"

      assert refused("- rest:\n    path: /x\n" <> @lookup) =~
               "route: entries and one beans: entry only, not rest"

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
        pool: %{min: 1, max: 1},
        root: @root,
        routes: [@routes, "file:" <> beans <> "/*.yaml"],
        log_path: Path.join(tmp_dir, "ds.log"),
        tenant: "tenant-1",
        written_routes: %{components: ["sql", "log"], beans: ["crm"]}
      }

      Application.put_env(
        :alternera_plugin_camel,
        :hosts,
        Application.get_env(:alternera_plugin_camel, :hosts) ++ [entry]
      )

      start_supervised!(PluginHosts.pool_child(Camel, CamelHostRun.entry(entry), "tenant-1"))

      assert wait_until(fn ->
               match?(
                 {:ok, [%{status: :ready}]},
                 PluginHosts.status(Camel, "camel-ds", "tenant-1")
               )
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

  describe "vocabulary" do
    test "the host's steps, languages and components, cut to what the guard allows" do
      assert {:ok, vocabulary} = PluginHosts.vocabulary(Camel, "camel-written", "tenant-1")

      assert vocabulary["camel"] =~ ~r/^4\./

      steps = vocabulary["steps"]

      for key <- ~w(to toD setBody setHeader choice split log doTry),
          do: assert(Map.has_key?(steps, key))

      for key <- ~w(bean process doCatch doFinally aggregate enrich),
          do: refute(Map.has_key?(steps, key))

      assert Map.keys(vocabulary["expressions"]) |> Enum.sort() ==
               ~w(constant exchangeProperty header jsonpath simple variable)

      types = vocabulary["types"]
      split = types[steps["split"]]
      assert split["expression"] == true
      assert Map.has_key?(split["properties"], "streaming")

      for key <- ~w(aggregationStrategy executorService onPrepare simple),
          do: refute(Map.has_key?(split["properties"], key))

      refute Map.has_key?(types[steps["log"]]["properties"], "logger")
      assert types[steps["to"]]["string"] == true
      assert types[steps["to"]]["properties"]["uri"]["uri"] == "to"
      assert types[steps["to"]]["properties"]["parameters"]["options"] == true
      assert "java.util.Map" in types[steps["convertBodyTo"]]["properties"]["type"]["enum"]

      when_type = types[steps["choice"]]["properties"]["when"]["items"]
      assert types[when_type]["expression"] == true
      assert types[when_type]["properties"]["steps"]["steps"] == true

      assert types["document"]["properties"] |> Map.keys() == ["route"]
      assert types["route"]["properties"] |> Map.keys() |> Enum.sort() == ~w(description from id)
      assert types["from"]["properties"]["uri"]["uri"] == "from"

      assert vocabulary["components"] |> Map.keys() |> Enum.sort() == ["direct", "log"]
      log = vocabulary["components"]["log"]
      assert log["syntax"] =~ "log:"
      assert Map.has_key?(log["options"], "level")
      assert vocabulary["calls"] == ["greet"]
      assert vocabulary["beans"] == []
      assert vocabulary["bean_types"] == %{}

      assert Enum.any?(
               vocabulary["simple"],
               &match?(%{"token" => "header.", "names" => true}, &1)
             )
    end

    test "every simple token it offers is one the guard lets a route use" do
      assert {:ok, %{"simple" => tokens}} =
               PluginHosts.vocabulary(Camel, "camel-written", "tenant-1")

      for %{"token" => token} = entry <- tokens do
        written =
          cond do
            entry["names"] -> token <> "x"
            String.ends_with?(token, "[") -> token <> "x]"
            true -> token
          end

        text = """
        - route:
            from:
              uri: direct:main
              steps:
                - log: "${#{written}}"
        """

        assert {:ok, %{"diagnostics" => diagnostics}} =
                 PluginHosts.check(Camel, "camel-written", "tenant-1", text, "main")

        assert Enum.filter(diagnostics, &(&1["severity"] == "error")) == [],
               "${#{written}}: #{inspect(diagnostics)}"
      end
    end

    test "another tenant gets none: the host is no host to it" do
      assert {:error, :not_found} = PluginHosts.vocabulary(Camel, "camel-written", "tenant-9")
    end

    test "a host that takes no written routes has none" do
      assert {:error, :not_accepted} = PluginHosts.vocabulary(Camel, "camel-plain", "tenant-1")
    end
  end

  describe "check" do
    defp check(text, entry \\ "main"),
      do: PluginHosts.check(Camel, "camel-written", "tenant-1", text, entry)

    test "a good document: no diagnostics, its routes and what each reads" do
      assert {:ok, %{"diagnostics" => [], "routes" => ["main", "shape"], "inputs" => inputs}} =
               check(@lookup)

      assert [%{"name" => "name", "as" => "field"}] = inputs["main"]
    end

    test "every problem, each on its line, and nothing defined" do
      text =
        route("""
        - to: "file:/tmp/out"
        - setBody:
            simple: "${env:HOME}"
        - process:
            ref: anything
        """)

      assert {:ok, %{"diagnostics" => diagnostics}} = check(text)

      assert [
               %{"severity" => "error", "line" => 5, "message" => file},
               %{"severity" => "error", "line" => 6, "message" => env},
               %{"severity" => "error", "line" => 8, "message" => process}
             ] = diagnostics

      assert file =~ "the component file"
      assert env =~ "${env:HOME}"
      assert process =~ "the step process"
    end

    test "what a define refuses when the routes do not start is an error too" do
      text = route(~s(- to: "log:x?notAnOption=1"\n))

      assert {:ok, %{"diagnostics" => [%{"severity" => "error", "message" => message}]}} =
               check(text)

      assert message =~ "the routes did not start"
      assert message =~ "notAnOption"
      refute message =~ ~r/[0-9a-f]{32}/

      # The trial left nothing behind: the same check again says the same.
      assert {:ok, %{"diagnostics" => [%{"message" => ^message}]}} = check(text)
    end

    test "a placeholder the guard refuses still leaves the routes and what they read" do
      text =
        route("""
        - setProperty:
            name: customerId
            simple: "${body[id]}"
        - setHeader:
            name: password
            constant: "{{mssql.password}}"
        """)

      assert {:ok, %{"diagnostics" => [%{"line" => line, "message" => message}]} = checked} =
               check(text)

      assert message =~ "{{mssql.password}} is not a variable"
      assert line == 10
      assert checked["routes"] == ["main"]
      assert [%{"name" => "id", "as" => "field"}] = checked["inputs"]["main"]

      assert {:ok, %{routes: ["main"], inputs: [%{name: "id", as: "field"}]}} =
               Step.check(Camel.step(), settings(text), "tenant-1")
    end

    test "a document's beans are read as YAML, never by Camel, and checked beside its placeholders" do
      text = """
      - beans:
          - name: probe
            type: java.util.ArrayList
            properties:
              initialCapacity: "{{mssql.password}}"
      - route:
          from:
            uri: direct:main
            steps:
              - log: hi
      """

      assert {:ok, %{"diagnostics" => diagnostics, "routes" => ["main"]}} = check(text)

      assert [placeholder, beans] = Enum.map(diagnostics, & &1["message"])
      assert placeholder =~ "{{mssql.password}} is not a variable"
      assert beans =~ "this host takes no beans written in a step"
    end

    # Camel reads a document whose placeholders the guard refused, for its
    # routes and inputs. It resolves no placeholder while it reads, so the
    # host's own property values never come back; this keeps it so.
    test "a refused placeholder's value never comes back from a check", %{tmp_dir: tmp_dir} do
      properties = Path.join(tmp_dir, "host.properties")
      File.write!(properties, "host.secret=SECRET-4242\n")

      entry = %{
        name: "camel-props",
        pool: %{min: 1, max: 1},
        root: @root,
        routes: [@routes],
        properties: "file:" <> properties,
        log_path: Path.join(tmp_dir, "props.log"),
        tenant: "tenant-1",
        written_routes: %{components: ["log"]}
      }

      Application.put_env(
        :alternera_plugin_camel,
        :hosts,
        Application.get_env(:alternera_plugin_camel, :hosts) ++ [entry]
      )

      start_supervised!(PluginHosts.pool_child(Camel, CamelHostRun.entry(entry), "tenant-1"))

      assert wait_until(fn ->
               match?(
                 {:ok, [%{status: :ready}]},
                 PluginHosts.status(Camel, "camel-props", "tenant-1")
               )
             end)

      text = """
      - route:
          id: "r{{host.secret}}"
          description: "d{{host.secret}}"
          from:
            uri: "direct:x{{host.secret}}"
            steps:
              - setBody:
                  simple: "${body[{{host.secret}}]}"
              - to: "log:{{host.secret}}"
      """

      for entry <- ["main", "x{{host.secret}}", nil] do
        assert {:ok, %{"diagnostics" => [_ | _]} = checked} =
                 PluginHosts.check(Camel, "camel-props", "tenant-1", text, entry)

        refute JSON.encode!(checked) =~ "SECRET-4242"
      end
    end

    test "a choice's own id goes under the hash, so two documents may share it" do
      document = fn word ->
        route("""
        - choice:
            id: found
            when:
              - simple: "${body} == null"
                steps:
                  - log: none
            otherwise:
              id: other
              steps:
                - setBody:
                    constant: #{word}
        """)
      end

      assert {:ok, %{"diagnostics" => []}} = check(document.("one"))

      for word <- ["one", "two"] do
        assert %Result{status: :cont, error: nil} = run(settings(document.(word)))
      end
    end

    test "a route that does not start at direct: is named by where it starts" do
      text =
        "- route:\n    from:\n      uri: timer:x\n      steps:\n        - process:\n            ref: a\n"

      assert {:ok, %{"diagnostics" => [start, step]}} = check(text, nil)
      assert start["message"] =~ "starts at direct:<name>, not timer:x"
      assert step["message"] =~ "route from timer:x, process"
    end

    test "a text the guard refuses before Camel reads it is one error with its place" do
      assert {:ok, %{"diagnostics" => [%{"severity" => "error", "line" => 2, "column" => 1}]}} =
               check("- route:\n\tfrom:\n    uri: direct:main\n")
    end

    test "warns of an entry the document lacks, and of a route the entry never reaches" do
      assert {:ok, %{"diagnostics" => [%{"severity" => "warning", "message" => missing}]}} =
               check(@lookup, "other")

      assert missing =~ "the entry route other is no route of this document"

      unreached =
        @lookup <>
          "- route:\n    from:\n      uri: direct:spare\n      steps:\n        - log: x\n"

      assert {:ok, %{"diagnostics" => [%{"severity" => "warning", "line" => 18} = spare]}} =
               check(unreached)

      assert spare["message"] =~ "route spare is not reached"
    end

    test "the step's check adds what the entry reads against what the rows send" do
      document =
        route("""
        - setBody:
            simple: "${body[name]} ${header.who}"
        """)

      assert {:ok, %{diagnostics: diagnostics, inputs: inputs}} =
               Step.check(
                 Camel.step(),
                 settings(document, %{
                   "inputs" => [
                     %{"name" => "name", "value" => "Ada"},
                     %{"name" => "who", "value" => "x", "as" => "property"},
                     %{"name" => "extra", "value" => "x"}
                   ]
                 }),
                 "tenant-1"
               )

      assert Enum.sort(inputs) == [%{name: "name", as: "field"}, %{name: "who", as: "header"}]

      assert Enum.map(diagnostics, & &1.message) == [
               "input who goes as a property, but the route reads it as a header",
               "the route does not read input extra"
             ]

      assert Enum.all?(diagnostics, &(&1.severity == :warning))

      # What a called host route reads counts as read.
      assert {:ok, %{diagnostics: []}} = Step.check(Camel.step(), settings(@lookup), "tenant-1")
    end

    test "nothing to check: no document, or a host that takes none" do
      assert :none =
               Step.check(Camel.step(), %{"host" => "camel-written", "route" => "greet"}, "t")

      assert :none =
               Step.check(Camel.step(), settings(@lookup, %{"host" => "camel-plain"}), "tenant-1")
    end

    test "at save, each finding is a warning on its step, and a host that is down says so" do
      broken = route(~s(- to: "file:/tmp/out"))
      step = %{"id" => "ext", "plugin" => "camel", "settings" => settings(broken)}

      assert [refused, unread] = PluginSaveWarnings.warnings(%{before: [step]}, "tenant-1")

      assert refused =~
               "Step ext: the routes written here, line 5: route main, to: the component file"

      assert unread == "Step ext: the routes written here: the route does not read input name"

      assert [] =
               PluginSaveWarnings.warnings(
                 %{before: [put_in(step, ["settings", "definition"], @lookup)]},
                 "tenant-1"
               )

      stopped = %{
        name: "camel-stopped",
        root: @root,
        tenant: "tenant-1",
        pool: %{min: 0, max: 1},
        written_routes: %{}
      }

      Application.put_env(
        :alternera_plugin_camel,
        :hosts,
        Application.get_env(:alternera_plugin_camel, :hosts) ++ [stopped]
      )

      start_supervised!(
        CamelHostRun.unstartable(PluginHosts.pool_child(Camel, stopped, "tenant-1"))
      )

      down = put_in(step, ["settings", "host"], "camel-stopped")

      assert ["Step ext: the routes written here could not be checked: the host could not start"] =
               PluginSaveWarnings.warnings(%{before: [down]}, "tenant-1")
    end

    test "a host whose entry has no written_routes takes no check" do
      assert {:error, :not_accepted} =
               PluginHosts.check(Camel, "camel-plain", "tenant-1", @lookup, "main")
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

  describe "MCP tools" do
    defp tool(name, arguments, tenant \\ "tenant-1"),
      do: Camel.run_tool(name, arguments, %{tenant_id: tenant})

    test "the plugin's tools are the check and the describe" do
      assert Enum.map(Camel.tools(), & &1.name) == ["camel_check_route", "camel_describe_host"]
      assert Enum.map(Camel.tools(), & &1.access) == [:editing, :config]
    end

    test "camel_check_route: a good document, then one with a problem on its line" do
      assert {:ok, %{ok: true, problems: [], routes: ["main", "shape"], inputs: inputs}} =
               tool("camel_check_route", %{
                 "host" => "camel-written",
                 "definition" => @lookup,
                 "route" => "main",
                 "inputs" => [%{"name" => "name"}]
               })

      assert inputs == [%{name: "name", as: "field"}]

      assert {:ok, %{ok: false, problems: [problem | _]}} =
               tool("camel_check_route", %{
                 "host" => "camel-written",
                 "definition" => route(~s(- to: "file:/tmp/out")),
                 "route" => "main"
               })

      assert %{severity: :error, line: 5} = problem
      assert problem.message =~ "the component file"
    end

    test "camel_check_route compares the rows with what the entry reads" do
      assert {:ok, %{ok: true, problems: problems}} =
               tool("camel_check_route", %{
                 "host" => "camel-written",
                 "definition" => @lookup,
                 "route" => "main",
                 "inputs" => [%{"name" => "other"}]
               })

      messages = Enum.map(problems, & &1.message)
      assert "the route reads the field name, which no input sends" in messages
      assert "the route does not read input other" in messages
    end

    test "camel_check_route refuses a host that takes no written routes, or not the tenant's" do
      assert {:error, message} =
               tool("camel_check_route", %{"host" => "camel-plain", "definition" => @lookup})

      assert message =~ "takes no written routes"

      assert {:error, message} =
               tool("camel_check_route", %{"host" => "nosuch", "definition" => @lookup})

      assert message =~ "no Camel host nosuch"
      assert message =~ "camel-written"

      assert {:error, _} =
               tool(
                 "camel_check_route",
                 %{"host" => "camel-plain", "definition" => @lookup},
                 "tenant-2"
               )
    end

    test "camel_describe_host: the tenant's hosts, then what one offers" do
      assert {:ok, %{hosts: hosts}} = tool("camel_describe_host", %{})

      assert Enum.sort_by(hosts, & &1.name) == [
               %{name: "camel-plain", written_routes: false},
               %{name: "camel-written", written_routes: true}
             ]

      assert {:ok, %{hosts: []}} = tool("camel_describe_host", %{}, "tenant-2")

      assert {:ok, described} = tool("camel_describe_host", %{"host" => "camel-written"})
      assert described.written_routes
      assert described.direct_calls == ["greet"]
      assert "log" in Enum.map(described.components, & &1.scheme)
      assert "setBody" in described.steps
      assert "simple" in described.languages
      assert "greet" in Enum.map(described.on_host, & &1["name"])
    end

    test "camel_describe_host: a component's options, and one the host does not allow" do
      assert {:ok, %{"scheme" => "log", "options" => options}} =
               tool("camel_describe_host", %{"host" => "camel-written", "component" => "log"})

      assert Map.has_key?(options, "showBody")

      assert {:error, message} =
               tool("camel_describe_host", %{"host" => "camel-written", "component" => "sql"})

      assert message =~ "may not use the component sql"
    end

    test "camel_describe_host: a host whose routes cannot be read says so" do
      # camel-plain is the tenant's, but its member cannot start.
      assert {:error, message} = tool("camel_describe_host", %{"host" => "camel-plain"})
      assert message == "camel-plain's routes could not be read: the host could not start"
    end

    test "camel_describe_host: a bean the host does not list" do
      assert {:error, message} =
               tool("camel_describe_host", %{"host" => "camel-written", "bean" => "erp"})

      assert message =~ "erp on camel-written could not be described"
    end
  end
end
