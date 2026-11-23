defmodule AlterneraProxy.Plugins.Command do
  @moduledoc """
  Calls an operation of a command plugin host the proxy runs: a program in
  any language that speaks the plugin hosts' protocol (frames on file descriptors
  3 and 4, and for HTTP or HTTPS a loopback channel; see
  `docs/internals.adoc`). The step names the host and the operation:

      %{"host" => "pricing",
        "operation" => "quote",
        "inputs" => [%{"name" => "sku", "value" => "${path.sku}"}],
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "quote"}}]}

  The step itself is `AlterneraProxy.PluginHosts.Step`; this module is the
  kind of its hosts (`PluginHosts.Kind`): their configuration, with the
  program as given,

      config :alternera_plugin_command,
        hosts: [
          %{name: "pricing", pool: %{min: 2, max: 2},
            executable: "/opt/pricing/bin/host",
            args: ["--config", "/etc/pricing.toml"], protocol: :msgpack,
            tenant: "acme"}
        ]

  (`executable`, `args`, `cd`, `env` and `log_path`; `pool` and the rest
  as for every plugin host, `PluginHosts`), and the suffix of
  their HTTP channel, `.command.internal` (`Plugin.Provisional.Upstream`,
  `PluginHosts.Endpoint`). An Apache Camel route has a plugin of its own,
  `Plugins.Camel`.

  Not shipped: installed only with `:experimental_plugins`
  (`AlterneraProxy.Plugins`).
  """

  use AlterneraProxy.Plugin,
    id: "command",
    directional: true,
    stoppable: true,
    run_in_task: true,
    body_handles: true,
    name: "Command",
    description:
      "Calls an operation of a command plugin host the proxy runs (a program in any language that speaks the plugin host protocol) with named inputs, and writes its JSON answer where its To rows say. It reaches outside the proxy: in the editor's preview it sends nothing until you play it.",
    feature: nil

  @behaviour AlterneraProxy.Plugin.Provisional.Analysis
  @behaviour AlterneraProxy.Plugin.Provisional.Editing
  @behaviour AlterneraProxy.Plugin.Provisional.Upstream
  @behaviour AlterneraProxy.PluginHosts.Kind

  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.Endpoint
  alias AlterneraProxy.PluginHosts.Step

  @step %Step{
    plugin: __MODULE__,
    id: "command",
    name: "Command",
    op_key: "operation",
    op_noun: "operation",
    op_description: "The operation to call, by the name the host's catalogue lists."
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
  def editor, do: AlterneraProxy.Plugins.Command.Editor

  @impl true
  def describe(settings), do: Step.describe(@step, settings)

  # The tenant's hosts of this kind that read its variables (their entries'
  # `variables`), for the Variables page; a change restarts them.
  @impl true
  def variable_readers(tenant_id) do
    for %{name: name, variables: names} <- PluginHosts.variable_readers(__MODULE__, tenant_id),
        do: %{label: "Command host #{name}", variables: names}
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
  def upstream_suffix, do: ".command.internal"

  @impl AlterneraProxy.Plugin.Provisional.Upstream
  def dial(host, port), do: Endpoint.dial(__MODULE__, host, port)

  @impl AlterneraProxy.Plugin.Provisional.Upstream
  def tls(host), do: Endpoint.tls(__MODULE__, host)

  ## The hosts' kind

  @impl PluginHosts.Kind
  def hosts_app, do: :alternera_plugin_command

  @impl PluginHosts.Kind
  def host_label, do: "Command"

  # The program as the entry gives it.
  @impl PluginHosts.Kind
  def host_spec(entry) do
    %{
      executable: entry.executable,
      args: Map.get(entry, :args, []),
      cd: Map.get(entry, :cd),
      env: Map.get(entry, :env, []),
      log_path:
        Map.get_lazy(entry, :log_path, fn -> PluginHosts.default_log_path(__MODULE__, entry) end)
    }
  end
end
