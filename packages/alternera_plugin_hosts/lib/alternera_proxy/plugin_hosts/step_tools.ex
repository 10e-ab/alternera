defmodule AlterneraProxy.PluginHosts.StepTools do
  @moduledoc """
  The MCP tools of a plugin-host step that takes written documents
  (`AlterneraProxy.Plugin.Provisional.Tools`), for an agent writing one: the
  same check the editor and a save run (`Step.check/3`), and what a host
  offers such a document, which the editor completes from.

    * `<id>_check_<op noun>` checks a document against a host without
      defining it, and answers its problems with their lines, what the
      entry reads and the document's routes.
    * `<id>_describe_host` lists the tenant's hosts with no `host`; with
      one, `on_host`, what a step may call on the host itself, and what a
      document written for it may use (steps, languages, components, the
      disk beans it may name, `direct_calls`, the host routes it may call,
      and the bean types it may define); with a `component`,
      that component's options; with a `bean`, a database's tables, views
      and procedures, and with a `table` or `procedure` its columns or
      parameters.

  The describe is `:config`: it reads the host's configuration and a
  database's structure, never what traffic carried. The check is
  `:editing`: it defines nothing, but it puts the tenant's secrets into a
  document the caller writes and has the host start it, which a key that
  may only read should not do.
  """

  require Logger

  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.Step

  @doc "The step's tools (`c:AlterneraProxy.Plugin.Provisional.Tools.tools/0`)."
  @spec tools(Step.t()) :: [map()]
  def tools(%Step{definitions?: true} = step) do
    [
      %{
        name: check_name(step),
        access: :editing,
        description: """
        Check routes a #{step.name} step holds ("written here") against a host, as a
        save does, without keeping them: problems (error or warning, message,
        line), the entry #{step.op_noun}'s inputs, the document's routes.
        """,
        arguments: [
          %{name: "host", type: :string, required?: true, description: "The host's name"},
          %{
            name: "definition",
            type: :string,
            required?: true,
            description: "The YAML document"
          },
          %{
            name: step.op_key,
            type: :string,
            description: "The entry #{step.op_noun}'s direct: name"
          },
          %{
            name: "inputs",
            type: {:array, :map},
            description: "The step's input rows: {name, as} (field, header, property)"
          },
          %{
            name: "body",
            type: :boolean,
            description: "The step sends a body"
          }
        ]
      },
      %{
        name: describe_name(step),
        access: :config,
        description: """
        What a #{step.name} host offers. No host: the tenant's hosts. host:
        on_host (#{step.op_noun}s a step calls) and, for written routes,
        steps, languages, components, beans, direct_calls (host routes they
        may call), bean types. component: its options. bean: a database's
        tables; table or procedure: columns or parameters.
        """,
        arguments: [
          %{name: "host", type: :string, description: "The host's name"},
          %{name: "component", type: :string, description: "A scheme, e.g. sql"},
          %{name: "bean", type: :string, description: "A database bean"},
          %{name: "table", type: :string, description: "With bean: [schema.]table"},
          %{name: "procedure", type: :string, description: "With bean: [schema.]procedure"}
        ]
      }
    ]
  end

  def tools(%Step{}), do: []

  @doc "Runs one of the step's tools (`c:AlterneraProxy.Plugin.Provisional.Tools.run_tool/3`)."
  @spec run(Step.t(), String.t(), map(), %{tenant_id: term()}) ::
          {:ok, map()} | {:error, String.t()}
  def run(%Step{} = step, name, arguments, %{tenant_id: tenant_id}) do
    cond do
      name == check_name(step) -> check(step, arguments, tenant_id)
      name == describe_name(step) -> describe(step, arguments, tenant_id)
      true -> {:error, "no tool #{name}"}
    end
  end

  defp check_name(step), do: "#{step.id}_check_#{step.op_noun}"
  defp describe_name(step), do: "#{step.id}_describe_host"

  ## Check

  defp check(step, arguments, tenant_id) do
    host = arguments["host"]

    settings =
      %{
        "host" => host,
        "definition" => arguments["definition"],
        step.op_key => arguments[step.op_key],
        "inputs" => List.wrap(arguments["inputs"])
      }
      |> then(&if(arguments["body"] == true, do: Map.put(&1, "source", "body"), else: &1))

    with :ok <- written_host(step, host, tenant_id) do
      case Step.check(step, settings, tenant_id) do
        {:ok, %{diagnostics: diagnostics, inputs: inputs, routes: routes}} ->
          problems = Enum.map(diagnostics, &Map.take(&1, [:severity, :message, :line, :column]))

          {:ok,
           %{
             ok: not Enum.any?(problems, &(&1.severity == :error)),
             problems: problems,
             inputs: inputs,
             routes: routes
           }}

        :none ->
          {:error, "nothing to check: the definition is empty"}

        {:error, message} ->
          {:error, "the routes could not be checked: #{message}"}
      end
    end
  end

  ## Describe

  defp describe(step, %{"host" => host} = arguments, tenant_id) when is_binary(host) do
    with :ok <- known_host(step, host, tenant_id) do
      cond do
        is_binary(arguments["bean"]) -> database(step, host, tenant_id, arguments)
        is_binary(arguments["component"]) -> component(step, host, tenant_id, arguments)
        true -> host_overview(step, host, tenant_id)
      end
    end
  end

  defp describe(step, _arguments, tenant_id) do
    hosts =
      for name <- PluginHosts.names_for(step.plugin, tenant_id),
          do: %{
            name: name,
            written_routes: PluginHosts.written_routes?(step.plugin, name, tenant_id)
          }

    {:ok, %{hosts: hosts}}
  end

  defp host_overview(step, host, tenant_id) do
    with {:ok, on_host} <- catalogue(step, host, tenant_id) do
      overview = %{
        host: host,
        written_routes: PluginHosts.written_routes?(step.plugin, host, tenant_id),
        on_host: on_host
      }

      if overview.written_routes do
        with {:ok, vocabulary} <- vocabulary(step, host, tenant_id) do
          {:ok, Map.merge(overview, written(vocabulary))}
        end
      else
        {:ok, overview}
      end
    end
  end

  # What a step may call on the host itself (On the host), by name.
  defp catalogue(step, host, tenant_id) do
    case PluginHosts.catalogue(step.plugin, host, tenant_id) do
      {:ok, ops} ->
        {:ok, Enum.map(ops, &Map.take(&1, ["name", "description"]))}

      {:error, reason} ->
        Logger.warning("#{step.name} describe: host #{host}'s catalogue: #{inspect(reason)}")
        {:error, "#{host}'s #{step.op_noun}s could not be read: #{Step.error_text(reason)}"}
    end
  end

  # What the editor completes from, cut to what an agent picks between: the
  # names, and for a bean type the properties it may set. A component's
  # options are its own call.
  defp written(vocabulary) do
    %{
      camel: vocabulary["camel"],
      steps: Map.keys(vocabulary["steps"] || %{}),
      languages: Map.keys(vocabulary["expressions"] || %{}),
      components:
        for {scheme, about} <- vocabulary["components"] || %{} do
          %{scheme: scheme, title: about["title"], syntax: about["syntax"]}
        end,
      beans: vocabulary["beans"] || [],
      direct_calls: vocabulary["calls"] || [],
      bean_types: vocabulary["bean_types"] || %{}
    }
  end

  defp component(step, host, tenant_id, %{"component" => scheme}) do
    with {:ok, vocabulary} <- vocabulary(step, host, tenant_id) do
      case vocabulary["components"] do
        %{^scheme => about} ->
          {:ok, Map.put(about, "scheme", scheme)}

        components ->
          {:error,
           "a written route on #{host} may not use the component #{scheme}; it may use " <>
             Enum.join(Map.keys(components || %{}), ", ")}
      end
    end
  end

  defp database(step, host, tenant_id, %{"bean" => bean} = arguments) do
    object =
      cond do
        is_binary(arguments["table"]) -> %{"table" => object_name(arguments["table"])}
        is_binary(arguments["procedure"]) -> %{"procedure" => object_name(arguments["procedure"])}
        true -> %{}
      end

    case PluginHosts.describe(step.plugin, host, tenant_id, bean, object) do
      {:ok, described} ->
        {:ok, Map.put(described, "bean", bean)}

      {:error, reason} ->
        Logger.warning("#{step.name} describe of #{bean} on host #{host}: #{inspect(reason)}")
        {:error, "#{bean} on #{host} could not be described: #{Step.error_text(reason)}"}
    end
  end

  defp object_name(name) do
    case String.split(name, ".", parts: 2) do
      [schema, name] -> %{"schema" => schema, "name" => name}
      [name] -> %{"name" => name}
    end
  end

  defp vocabulary(step, host, tenant_id) do
    case PluginHosts.vocabulary(step.plugin, host, tenant_id) do
      {:ok, vocabulary} ->
        {:ok, vocabulary}

      {:error, reason} ->
        Logger.warning("#{step.name} describe: host #{host}'s vocabulary: #{inspect(reason)}")
        {:error, "#{host} could not be described: #{Step.error_text(reason)}"}
    end
  end

  ## Hosts

  defp known_host(step, host, tenant_id) do
    if PluginHosts.allowed?(step.plugin, host, tenant_id),
      do: :ok,
      else:
        {:error,
         "no #{step.name} host #{host} is available to this tenant#{hosts_hint(step, tenant_id)}"}
  end

  defp written_host(step, host, tenant_id) do
    with :ok <- known_host(step, host, tenant_id) do
      if PluginHosts.written_routes?(step.plugin, host, tenant_id),
        do: :ok,
        else: {:error, "#{host} takes no written routes: a step calls only its own routes"}
    end
  end

  defp hosts_hint(step, tenant_id) do
    case PluginHosts.names_for(step.plugin, tenant_id) do
      [] -> ""
      names -> "; its hosts are " <> Enum.join(names, ", ")
    end
  end
end
