defmodule AlterneraProxy.Pipelines.PluginToolSpecs do
  @moduledoc """
  Reads and checks the plugins' MCP tools for `Pipelines.PluginTools`, at
  compile time.
  """

  alias AlterneraProxy.Pipelines.PluginRegistry

  @access [:config, :data, :editing, :card]
  @types [:string, :integer, :boolean, :map, {:array, :string}, {:array, :map}]

  @doc "Every known plugin's tools, checked; raises on a bad one."
  def collect do
    tools =
      for {plugin, tool} <- raw(known(), &Code.ensure_compiled!/1),
          do: check!(plugin, tool)

    names = Enum.map(tools, & &1.name)

    case names -- Enum.uniq(names) do
      [] -> tools
      twice -> raise CompileError, description: "plugin tools named twice: #{inspect(twice)}"
    end
  end

  @doc "The plugins whose tools are read: every one the build knows."
  def known, do: PluginRegistry.known()

  @doc """
  A hash of what `plugins`' `tools/0` answer now, which
  `Pipelines.PluginTools.__mix_recompile__?/0` computes the same way.
  """
  def hash(plugins), do: :erlang.phash2(raw(plugins, &Code.ensure_loaded?/1))

  # While the proxy compiles, a plugin of its own (in lib/) may not be
  # compiled yet: wait for it (`Code.ensure_compiled!/1`, which raises
  # rather than skip one it cannot get), or its tools would be left out by
  # the order the files compile in.
  defp raw(plugins, ready?) do
    for plugin <- plugins,
        ready?.(plugin),
        function_exported?(plugin, :tools, 0),
        tool <- plugin.tools(),
        do: {plugin, tool}
  end

  defp check!(plugin, %{
         name: name,
         description: description,
         arguments: arguments,
         access: access
       })
       when is_binary(name) and is_binary(description) and is_list(arguments) do
    id = plugin.__plugin__().id

    unless Regex.match?(~r/^[a-z][a-z0-9_]*$/, name) and String.starts_with?(name, id <> "_"),
      do: fail(plugin, "tool #{inspect(name)} must be #{id}_ and lower case letters, digits, _")

    unless access in @access,
      do: fail(plugin, "tool #{name}: access must be one of #{inspect(@access)}")

    %{
      name: String.to_atom(name),
      plugin: plugin,
      description: description,
      access: access,
      arguments: Enum.map(arguments, &argument!(plugin, name, &1))
    }
  end

  defp check!(plugin, tool), do: fail(plugin, "not a tool: #{inspect(tool)}")

  defp argument!(plugin, tool, %{name: name, type: type, description: description} = argument)
       when is_binary(name) and is_binary(description) do
    unless Regex.match?(~r/^[a-z][a-z0-9_]*$/, name),
      do:
        fail(
          plugin,
          "tool #{tool}: argument #{inspect(name)} must be lower case letters, digits, _"
        )

    unless type in @types,
      do: fail(plugin, "tool #{tool}: argument #{name}'s type must be one of #{inspect(@types)}")

    %{
      name: String.to_atom(name),
      type: type,
      description: description,
      required?: Map.get(argument, :required?, false) == true
    }
  end

  defp argument!(plugin, tool, argument),
    do: fail(plugin, "tool #{tool}: not an argument: #{inspect(argument)}")

  defp fail(plugin, message),
    do: raise(CompileError, description: "#{inspect(plugin)}: #{message}")
end
