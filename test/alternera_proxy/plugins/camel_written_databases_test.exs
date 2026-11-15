defmodule AlterneraProxy.Plugins.CamelWrittenDatabasesTest do
  @moduledoc """
  The databases behind the disk data sources a written route may name
  (`written_routes.beans`, the Camel host's `WrittenDatabases`): `describe`
  lists their tables, views and procedures and reads one's columns or
  parameters, and a check prepares a document's `sql:` queries and warns
  about what the database refuses. Against a real plugin host over its
  port and an in-memory H2 database, whose jar `mvn package -Ph2` puts in
  `target/test-lib` and the host entry's `classpath` names beside
  `target/lib`; without it the
  tests skip.

  async: false — the hosts are configured through the application env.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.CamelHostRun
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

  @schema """
  CREATE TABLE IF NOT EXISTS CUSTOMER (ID INT NOT NULL PRIMARY KEY, NAME VARCHAR(80), TIER VARCHAR(10));
  CREATE VIEW IF NOT EXISTS GOLD AS SELECT ID, NAME FROM CUSTOMER WHERE TIER = 'gold';
  CREATE SCHEMA IF NOT EXISTS SALES;
  CREATE TABLE IF NOT EXISTS SALES.REGION (CODE VARCHAR(4) NOT NULL);
  CREATE ALIAS IF NOT EXISTS BUMP FOR 'java.lang.Math.abs(int)';
  """

  setup %{tmp_dir: tmp_dir} do
    # Not in tmp_dir: a test's name, and so its directory, may hold a
    # quote, which H2's RUNSCRIPT path cannot, or a comma, which splits
    # Camel's routes pattern.
    database = "erp_#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), "alternera-#{database}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    init = Path.join(dir, "init.sql")
    File.write!(init, @schema)

    routes = Path.join(dir, "db.yaml")

    File.write!(routes, """
    - beans:
        - name: erp
          type: com.zaxxer.hikari.HikariDataSource
          properties:
            maximumPoolSize: 2
            jdbcUrl: "jdbc:h2:mem:#{database};DB_CLOSE_DELAY=-1;INIT=RUNSCRIPT FROM '#{init}'"
        - name: notASource
          type: java.util.ArrayList
    """)

    previous = Application.get_env(:alternera_plugin_camel, :hosts)

    entry = %{
      name: "camel-db",
      pool: %{min: 1, max: 1},
      root: @root,
      routes: ["file:" <> routes],
      classpath: ["target/lib/*", "target/test-lib/*"],
      log_path: Path.join(tmp_dir, "host.log"),
      tenant: "tenant-1",
      written_routes: %{
        components: ["sql", "sql-stored", "log"],
        beans: ["erp", "notASource"]
      }
    }

    Application.put_env(:alternera_plugin_camel, :hosts, [entry])
    start_supervised!(PluginHosts.pool_child(Camel, CamelHostRun.entry(entry), "tenant-1"))

    assert wait_until(fn ->
             match?({:ok, [%{status: :ready}]}, PluginHosts.status(Camel, "camel-db", "tenant-1"))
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

  defp described(bean, object \\ %{}, tenant \\ "tenant-1"),
    do: PluginHosts.describe(Camel, "camel-db", tenant, bean, object)

  defp warnings(text) do
    assert {:ok, %{"diagnostics" => diagnostics}} =
             PluginHosts.check(Camel, "camel-db", "tenant-1", text, "main")

    assert Enum.all?(diagnostics, &(&1["severity"] == "warning")), inspect(diagnostics)
    diagnostics
  end

  describe "describe" do
    test "lists the tables, views and procedures, system schemas left out" do
      assert {:ok, names} = described("erp")

      assert names["product"] == "H2"
      assert names["default_schema"] == "PUBLIC"

      tables = Enum.map(names["tables"], &{&1["schema"], &1["name"], &1["kind"]})
      assert {"PUBLIC", "CUSTOMER", "table"} in tables
      assert {"PUBLIC", "GOLD", "view"} in tables
      assert {"SALES", "REGION", "table"} in tables
      refute Enum.any?(names["tables"], &(&1["schema"] == "INFORMATION_SCHEMA"))

      assert Enum.any?(names["procedures"], &(&1["name"] == "BUMP"))
      refute Map.has_key?(names, "truncated")
    end

    test "reads a table's columns and a procedure's parameters" do
      assert {:ok, %{"columns" => columns}} =
               described("erp", %{"table" => %{"schema" => "PUBLIC", "name" => "CUSTOMER"}})

      assert [
               %{"name" => "ID", "nullable" => false},
               %{"name" => "NAME", "nullable" => true},
               %{"name" => "TIER"}
             ] = columns

      assert {:ok, %{"parameters" => [parameter]}} =
               described("erp", %{"procedure" => %{"schema" => "PUBLIC", "name" => "BUMP"}})

      assert %{"mode" => "in", "jdbc_type" => "INTEGER"} = parameter
    end

    test "only a listed data source, for a tenant the host lists" do
      # Asking again would not change the answer.
      assert {:error, {:op_failed, "unknown_bean", message, %{"retry" => false}}} =
               described("crm")

      assert message =~ "not a bean a written route may use"

      assert {:error, {:op_failed, "unknown_bean", message, _}} = described("notASource")
      assert message =~ "not a data source"

      # Another tenant's host is no host to it at all.
      assert {:error, :not_found} = described("erp", %{}, "tenant-9")
    end
  end

  describe "a check prepares the queries" do
    test "a query the database takes gives no warning" do
      assert [] =
               warnings("""
               - route:
                   from:
                     uri: direct:main
                     steps:
                       - to: "sql:select c.name from customer c where c.id = :#${body[id]} and tier = :#tier?dataSource=#erp"
               """)
    end

    test "what the database refuses is a warning on the query's line" do
      [warning] =
        warnings("""
        - route:
            from:
              uri: direct:main
              steps:
                - log: start
                - to: "sql:select nosuch from customer?dataSource=#erp"
        """)

      assert warning["line"] == 6
      assert warning["message"] =~ "the database #erp refuses this query"
      assert warning["message"] =~ ~r/NOSUCH/i
    end

    test "a stored procedure the database lacks is a warning" do
      [warning] =
        warnings("""
        - route:
            from:
              uri: direct:main
              steps:
                - to: "sql-stored:BUMP(INTEGER ${body[n]})?dataSource=#erp"
                - to: "sql-stored:nosuch(INTEGER ${body[n]})?dataSource=#erp"
        """)

      assert warning["line"] == 6
      assert warning["message"] =~ "has no procedure nosuch"
    end
  end
end
