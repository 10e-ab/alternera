defmodule AlterneraProxy.Plugins.Camel do
  @moduledoc """
  Calls an Apache Camel route on a Camel plugin host the proxy runs: a JVM
  (or a GraalVM native image) of a Maven project that depends on this
  package's host runtime (`host_runtime`) and lists its own components,
  such as this package's `plugin_host`, loaded with the installation's
  routes. A route whose `from` is `direct:<name>` is the
  route `<name>` a step names in its `route` setting:

      %{"host" => "erp",
        "route" => "customer.lookup",
        "inputs" => [%{"name" => "id", "value" => "${path.id}"}],
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "customer"}}]}

  The step itself is `AlterneraProxy.PluginHosts.Step`; this module is the
  kind of its hosts (`PluginHosts.Kind`): their configuration,

      config :alternera_plugin_camel,
        hosts: [
          %{name: "erp", pool: %{min: 2, max: 2}, protocol: :http2,
            routes: ["file:/etc/alternera/routes/erp/*.yaml"],
            properties: "file:/etc/alternera/routes/erp/erp.properties",
            tenant: "acme"}
        ]

  their command (`Plugins.Camel.HostSpec`, from `root`, `routes`,
  `properties`, `native`, `java`, `jvm_args`, `env`, `debug_ops`,
  `classpath` and `log_path`, `reload: :watch` for `--watch`, and
  `written_routes` for `--written-routes`), and the suffix of their HTTP channel, `.camel.internal`
  (`Plugin.Provisional.Upstream`, `PluginHosts.Endpoint`).

  Shipped: every installation installs it (`Pipelines.PluginRegistry`); where no
  host is configured, a Camel step has no host to pick.
  """

  use AlterneraProxy.Plugin,
    id: "camel",
    directional: true,
    stoppable: true,
    run_in_task: true,
    body_handles: true,
    name: "Camel",
    docs: "../../../docs/camel.md",
    guide: "../../../docs/guide.md",
    description:
      "Calls an Apache Camel route on a Camel plugin host the proxy runs, with named inputs, and writes its JSON answer where its To rows say. It reaches outside the proxy: in the editor's preview it sends nothing until you play it.",
    feature: nil

  @behaviour AlterneraProxy.Plugin.Provisional.Analysis
  @behaviour AlterneraProxy.Plugin.Provisional.Editing
  @behaviour AlterneraProxy.Plugin.Provisional.Tools
  @behaviour AlterneraProxy.Plugin.Provisional.Upstream
  @behaviour AlterneraProxy.PluginHosts.Kind

  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.Endpoint
  alias AlterneraProxy.PluginHosts.Step
  alias AlterneraProxy.PluginHosts.StepTools
  alias AlterneraProxy.Plugins.Camel.HostSpec

  require Logger

  @step %Step{
    plugin: __MODULE__,
    id: "camel",
    name: "Camel",
    op_key: "route",
    op_noun: "route",
    op_description:
      "The route to call, by the name the host's catalogue lists: a route whose `from` is `direct:<route>`.",
    # Camel's control headers (`Camel…`): the host makes inputs headers of the
    # exchange. An input name holds no dot, so `org.apache.camel.…` is no name.
    reserved_inputs: ["camel", "alternera"],
    input_destinations?: true,
    answer_headers?: true,
    # A step may hold its routes ("written here") for a host whose entry
    # has written_routes (`PluginHosts.Definition`).
    definitions?: true
  }

  @doc "The step's `PluginHosts.Step`."
  def step, do: @step

  @impl true
  def outputs, do: Step.outputs(@step)

  @impl true
  def init(settings), do: Step.init(@step, settings)

  @impl true
  def side_effect?, do: true

  @impl AlterneraProxy.Plugin
  def signature(settings, derived), do: Step.signature(settings, derived)

  @impl true
  def call(inputs, opts, context), do: Step.call(@step, inputs, opts, context)

  @impl true
  def replay_recorded(opts, exchange), do: Step.replay_recorded(@step, opts, exchange)

  @impl true
  def save_warnings(settings, %{tenant_id: tenant_id}),
    do: Step.save_warnings(@step, settings, tenant_id)

  @impl true
  def editor, do: AlterneraProxy.Plugins.Camel.Editor

  @doc "The source triggers' source: a route that ends at `alternera:source:<name>`."
  @spec source() :: module()
  def source, do: AlterneraProxy.Plugins.Camel.Source

  ## MCP tools: camel_check_route and camel_describe_host (`PluginHosts.StepTools`)

  @impl AlterneraProxy.Plugin.Provisional.Tools
  def tools, do: StepTools.tools(@step)

  @impl AlterneraProxy.Plugin.Provisional.Tools
  def run_tool(name, arguments, context), do: StepTools.run(@step, name, arguments, context)

  @impl true
  def describe(settings), do: Step.describe(@step, settings)

  # The tenant's hosts of this kind that read its variables (their entries'
  # `variables`), for the Variables page; a change restarts them.
  @impl true
  def variable_readers(tenant_id) do
    for %{name: name, variables: names} <- PluginHosts.variable_readers(__MODULE__, tenant_id),
        do: %{label: "Camel host #{name}", variables: names}
  end

  @impl true
  def variables_changed(tenant_id), do: PluginHosts.variables_changed(__MODULE__, tenant_id)

  @impl true
  def settings_schema, do: Step.settings_schema(@step)

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def produces_response?(settings), do: Step.produces_response?(settings)

  # Its editor draws the Configuration section toggle, so a section's menu
  # folds it with the others.
  @impl AlterneraProxy.Plugin.Provisional.Editing
  def configuration_toggle?, do: true

  ## Upstream: the hosts' HTTP channel (`PluginHosts.Endpoint`)

  @impl AlterneraProxy.Plugin.Provisional.Upstream
  def upstream_suffix, do: ".camel.internal"

  @impl AlterneraProxy.Plugin.Provisional.Upstream
  def dial(host, port), do: Endpoint.dial(__MODULE__, host, port)

  @impl AlterneraProxy.Plugin.Provisional.Upstream
  def tls(host), do: Endpoint.tls(__MODULE__, host)

  ## The hosts' kind

  @impl PluginHosts.Kind
  def hosts_app, do: :alternera_plugin_camel

  @impl PluginHosts.Kind
  def host_label, do: "Camel"

  # Routes are read again in place (`--watch`, the `reload` frame).
  @impl PluginHosts.Kind
  def reloads_in_place?, do: true

  # A step's routes "written here" reach the host in `define` frames.
  @impl PluginHosts.Kind
  def definitions?, do: true

  @impl PluginHosts.Kind
  def host_spec(entry) do
    warn_without_runtime(entry)

    entry
    |> Map.take([
      :root,
      :routes,
      :properties,
      :native,
      :java,
      :jvm_args,
      :env,
      :debug_ops,
      :classpath,
      :log_path
    ])
    |> put_written_routes(entry)
    |> Map.put(:watch, Map.get(entry, :reload) == :watch)
    |> Map.put_new_lazy(:log_path, fn -> PluginHosts.default_log_path(__MODULE__, entry) end)
    |> Map.to_list()
    |> HostSpec.spec()
  end

  defp put_written_routes(spec, %{written_routes: rules}) when is_map(rules),
    do: Map.put(spec, :written_routes, rules)

  defp put_written_routes(spec, _entry), do: spec

  # The entry's `classpath` is the JVM's whole classpath: one that leaves
  # out the runtime (written as extra jars, as it once was) starts a JVM
  # that cannot find its main class. Said here, where the entry is named,
  # rather than only as a ClassNotFoundException in the host's log.
  defp warn_without_runtime(%{native: true}), do: :ok

  defp warn_without_runtime(entry) do
    root = Map.get(entry, :root, HostSpec.default_root())
    classpath = Map.get(entry, :classpath, HostSpec.default_classpath())

    if not HostSpec.built?(root, classpath) do
      Logger.warning(
        "Camel host #{inspect(entry[:name])}: no alternera-camel-host jar on its classpath " <>
          "#{inspect(classpath)} under root #{inspect(root)}: build the host project " <>
          "(mvn package), and list target/lib/* when the entry's classpath names other jars"
      )
    end
  end
end
