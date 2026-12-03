defmodule AlterneraProxy.Mcp.ChoiceArguments do
  @moduledoc """
  Names the allowed values when a tool call gives a choice argument (an
  `:atom` argument, or an array of them, with `one_of`) a word it does
  not know.

  `Ash.Type.Atom` casts a string with `String.to_existing_atom/1` before
  it checks `one_of`, so a word that is no atom anywhere in the VM fails
  the cast and the caller reads a bare "is invalid", while a word that
  happens to be an atom gets "atom must be one of …". Every MCP client,
  the CLI and the assistant call through `/mcp`
  (`AlterneraProxyWeb.Plugs.McpNormalizeInput`), which asks `refusal/2`
  before the call runs: an unknown word is refused there with the
  values the argument takes, the same whichever atoms happen to exist.
  """

  @doc """
  The refusal for the tool call's choice arguments that name no allowed
  value, or nil when every one does (or the tool is not an Ash action).
  """
  @spec refusal(String.t(), map()) :: String.t() | nil
  def refusal(tool_name, input) when is_binary(tool_name) and is_map(input) do
    case action(tool_name) do
      nil ->
        nil

      action ->
        action.arguments
        |> Enum.flat_map(&unknown(&1, input))
        |> case do
          [] -> nil
          lines -> Enum.join(lines, "; ")
        end
    end
  end

  def refusal(_tool_name, _input), do: nil

  defp action(tool_name) do
    Enum.find_value(domains(), fn domain ->
      domain
      |> AshAi.Info.tools()
      |> Enum.find_value(fn tool ->
        if Atom.to_string(tool.name) == tool_name,
          do: Ash.Resource.Info.action(tool.resource, tool.action)
      end)
    end)
  end

  defp domains do
    for domain <- Application.get_env(:alternera_proxy, :ash_domains, []),
        Spark.Dsl.is?(domain, Ash.Domain),
        do: domain
  end

  defp unknown(%{name: name, type: type, constraints: constraints}, input) do
    key = Atom.to_string(name)

    case {type, Map.get(input, key)} do
      {Ash.Type.Atom, value} when is_binary(value) ->
        unknown_words(key, [value], constraints[:one_of])

      {{:array, Ash.Type.Atom}, values} when is_list(values) ->
        unknown_words(key, Enum.filter(values, &is_binary/1), constraints[:items][:one_of])

      _other ->
        []
    end
  end

  defp unknown_words(_key, _values, nil), do: []

  defp unknown_words(key, values, one_of) do
    allowed = Enum.map(one_of, &Atom.to_string/1)

    # "" casts to nil (no value), which `one_of` lets through.
    for value <- values, value != "", value not in allowed do
      "#{key}: #{inspect(value)} is not one of #{Enum.join(allowed, ", ")}"
    end
  end
end
