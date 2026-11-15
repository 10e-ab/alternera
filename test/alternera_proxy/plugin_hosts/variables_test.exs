defmodule AlterneraProxy.PluginHosts.VariablesTest do
  @moduledoc """
  A host entry's `variables`: the tenant variables its own routes read,
  sent to each member in a `variables` frame before the hello
  (`PluginHosts.Host`), Camel properties in the host (`DiskVariables`),
  their secrets out of the host's log and of what a call answers, a
  change restarting the members (`PluginHosts.Refresher`), and the
  Variables page's readers (`Plugins.Camel.variable_readers/1`). Against
  the Camel package's plugin_host (built with `mvn package`; skipped when
  it is not) and the tenant's variables in the database.

  async: false — the hosts are configured through the application env,
  and the members read the variables from their own processes.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers, only: [create_tenant: 1]
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]
  import ExUnit.CaptureLog

  alias AlterneraProxy.CamelHostRun
  alias AlterneraProxy.Pipelines.VariableReaders
  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.Host
  alias AlterneraProxy.PluginHosts.Refresher
  alias AlterneraProxy.Plugins.Camel
  alias AlterneraProxy.Plugins.Camel.HostSpec
  alias AlterneraProxy.Testing.Variable

  @root Path.expand("../../../packages/alternera_plugin_camel/plugin_host", __DIR__)
  @name "erp-vars"
  @secret "hunter2-secret-value"

  @route """
  - route:
      id: config
      from:
        uri: direct:config
        steps:
          - log:
              message: "connecting with {{secret.ERP_PASSWORD}}"
          - setBody:
              simple: "schema {{ERP_SCHEMA}}"
  """

  # No comma in a test's name: its tmp dir holds the routes, and Camel's
  # routes pattern splits on commas.
  @moduletag :tmp_dir
  @moduletag timeout: 120_000

  describe "an entry's variables" do
    test "are names as a route writes them, each once" do
      base = %{name: "erp", tenant: "acme"}

      assert PluginHosts.problem(Map.put(base, :variables, ["ERP_SCHEMA", "secret.ERP_PW"])) ==
               nil

      assert PluginHosts.problem(base) == nil

      for bad <- [["erp_schema"], ["secret."], ["A", "A"], "A", [:A], ["{{A}}"]] do
        assert PluginHosts.problem(Map.put(base, :variables, bad)) =~ "`variables`",
               inspect(bad)
      end
    end
  end

  describe "a Camel host that reads variables" do
    if not HostSpec.built?(@root) do
      @describetag skip: "the Camel package's plugin_host is not built (mvn package)"
    end

    if reason = CamelHostRun.skip_reason(@root), do: @describetag(skip: reason)

    setup %{tmp_dir: tmp_dir} do
      tenant = create_tenant(%{slug: "vars-#{System.unique_integer([:positive])}"})
      routes = Path.join(tmp_dir, "routes")
      File.mkdir_p!(routes)
      File.write!(Path.join(routes, "config.yaml"), @route)

      previous = Application.get_env(:alternera_plugin_camel, :hosts)

      entry = %{
        name: @name,
        pool: %{min: 1, max: 2},
        root: @root,
        routes: ["file:" <> routes <> "/*.yaml"],
        tenant: tenant.slug,
        variables: ["ERP_SCHEMA", "secret.ERP_PASSWORD"],
        host_opts: [backoff_min_ms: 100, backoff_max_ms: 300]
      }

      Application.put_env(:alternera_plugin_camel, :hosts, [entry])

      # The Camel kind writes its members' logs where it always does
      # (`PluginHosts.default_log_path/2`), whatever the entry says.
      on_exit(fn ->
        Enum.each(host_logs(tenant.slug), &File.rm/1)

        if previous,
          do: Application.put_env(:alternera_plugin_camel, :hosts, previous),
          else: Application.delete_env(:alternera_plugin_camel, :hosts)
      end)

      %{tenant: tenant, entry: entry, tmp_dir: tmp_dir}
    end

    defp start_host(entry, tenant) do
      start_supervised!(PluginHosts.pool_child(Camel, CamelHostRun.entry(entry), tenant.id))
    end

    defp define(tenant, key, value, secret? \\ false) do
      Variable
      |> Ash.Changeset.for_create(
        :create,
        %{key: key, value: value, is_secret: secret?, is_global: true},
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id, authorize?: false)
    end

    defp call(tenant),
      do: PluginHosts.call(Camel, @name, "config", %{}, tenant_id: tenant.id, deadline_ms: 20_000)

    defp ready_members(tenant) do
      case PluginHosts.status(Camel, @name, tenant.id) do
        {:ok, members} -> Enum.filter(members, &(&1.status == :ready))
        _none -> []
      end
    end

    test "its routes read them and their secrets stay out of its log", ctx do
      define(ctx.tenant, "ERP_SCHEMA", "dbo")
      define(ctx.tenant, "ERP_PASSWORD", @secret, true)
      start_host(ctx.entry, ctx.tenant)

      assert {:ok, %{"body" => "schema dbo"}} = call(ctx.tenant)

      log = host_log(ctx)
      assert log =~ "connecting with {{secret.ERP_PASSWORD}}"
      refute log =~ @secret
      assert log =~ "variables [ERP_SCHEMA, secret.ERP_PASSWORD]"

      assert Camel.variable_readers(ctx.tenant.id) == [
               %{label: "Camel host #{@name}", variables: ["ERP_SCHEMA", "secret.ERP_PASSWORD"]}
             ]

      readers = VariableReaders.for_tenant(ctx.tenant.id)
      assert VariableReaders.of(readers, "ERP_PASSWORD", true) == ["Camel host #{@name}"]
      assert VariableReaders.of(readers, "ERP_PASSWORD", false) == []
    end

    test "saving one restarts the members with its new value", ctx do
      schema = define(ctx.tenant, "ERP_SCHEMA", "dbo")
      define(ctx.tenant, "ERP_PASSWORD", @secret, true)
      start_host(ctx.entry, ctx.tenant)
      assert {:ok, %{"body" => "schema dbo"}} = call(ctx.tenant)
      [%{os_pid: old_pid}] = ready_members(ctx.tenant)

      schema
      |> Ash.Changeset.for_update(:update, %{value: "sales"}, tenant: ctx.tenant.id)
      |> Ash.update!(authorize?: false)

      assert wait_until(fn -> match?({:ok, %{"body" => "schema sales"}}, call(ctx.tenant)) end),
             "still #{inspect(call(ctx.tenant))}"

      assert [%{os_pid: new_pid}] = wait_for_one_ready(ctx.tenant)
      assert new_pid != old_pid
    end

    test "a variable not defined keeps it from starting until it is", ctx do
      raise_module_level(Host, :error)
      define(ctx.tenant, "ERP_SCHEMA", "dbo")

      log =
        capture_log(fn ->
          start_host(ctx.entry, ctx.tenant)
          Process.sleep(500)
          assert ready_members(ctx.tenant) == []
        end)

      assert log =~ "its variables do not resolve"
      assert log =~ "ERP_PASSWORD"

      define(ctx.tenant, "ERP_PASSWORD", @secret, true)
      assert wait_until(fn -> match?({:ok, %{"body" => "schema dbo"}}, call(ctx.tenant)) end)
    end

    test "values that no longer resolve stop the members until they do", ctx do
      raise_module_level(Refresher, :warning)
      define(ctx.tenant, "ERP_SCHEMA", "dbo")
      password = define(ctx.tenant, "ERP_PASSWORD", @secret, true)
      start_host(ctx.entry, ctx.tenant)
      wait_for_one_ready(ctx.tenant)

      log =
        capture_log(fn ->
          Ash.destroy!(password, tenant: ctx.tenant.id, authorize?: false)
          key = PluginHosts.key(ctx.tenant.id, @name)
          assert {:error, [_ | _]} = Refresher.refresh(Camel, key)
        end)

      assert log =~ "its variables no longer resolve"
      assert wait_until(fn -> ready_members(ctx.tenant) == [] end)
      Process.sleep(500)
      assert ready_members(ctx.tenant) == []

      define(ctx.tenant, "ERP_PASSWORD", @secret, true)
      assert wait_until(fn -> match?({:ok, %{"body" => "schema dbo"}}, call(ctx.tenant)) end)
    end

    test "a name its properties file defines too is refused at start", ctx do
      properties = Path.join(ctx.tmp_dir, "erp.properties")
      File.write!(properties, "ERP_SCHEMA=other\n")
      define(ctx.tenant, "ERP_SCHEMA", "dbo")
      define(ctx.tenant, "ERP_PASSWORD", @secret, true)

      capture_log(fn ->
        start_host(Map.put(ctx.entry, :properties, "file:" <> properties), ctx.tenant)
        assert wait_until(fn -> host_log(ctx) =~ "defines it too" end)
      end)

      assert ready_members(ctx.tenant) == []
      assert host_log(ctx) =~ "lists ERP_SCHEMA in variables"
    end
  end

  defp host_logs(slug), do: Path.wildcard("logs/plugin-host-camel-#{slug}-#{@name}*.log")

  defp host_log(ctx),
    do: Enum.map_join(host_logs(ctx.tenant.slug), &File.read!/1)

  defp wait_for_one_ready(tenant) do
    assert wait_until(fn -> length(ready_members(tenant)) == 1 end)
    ready_members(tenant)
  end

  defp wait_until(fun, deadline \\ System.monotonic_time(:millisecond) + 30_000) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(50)
        wait_until(fun, deadline)
    end
  end
end
