defmodule AlterneraProxy.Testing.Assertions.StoreWritesAssertion do
  @moduledoc """
  Asserts what a pipeline test run wrote to its private store (spec 067):
  the entries it put, changed or removed against the test's seed, each
  `%{"store", "key", "value", "deleted"}`. The run puts them on the
  response as `:store_writes`.

    * `equals`: exactly these writes, no more, no fewer;
    * `includes`: at least these.

  Ignored: an entry's remaining lifetime, which depends on when it is read.
  """

  @behaviour AlterneraProxy.Testing.Assertions.Assertion

  @impl true
  def evaluate(config, _request, response) do
    actual = response |> Kernel.||(%{}) |> Map.get(:store_writes, []) |> Enum.map(&plain/1)
    expected = config |> Map.get("value", []) |> List.wrap() |> Enum.map(&plain/1)

    missing = expected -- actual
    extra = actual -- expected

    case Map.get(config, "operator", "equals") do
      "equals" when missing == [] and extra == [] ->
        {:ok, %{actual: actual}}

      "includes" when missing == [] ->
        {:ok, %{actual: actual}}

      operator when operator in ["equals", "includes"] ->
        {:error, describe(missing, if(operator == "equals", do: extra, else: []))}

      operator ->
        {:error, "Unknown operator: #{operator}"}
    end
  end

  defp plain(write) do
    %{
      "store" => to_string(get(write, :store)),
      "key" => to_string(get(write, :key)),
      "value" => get(write, :value),
      "deleted" => get(write, :deleted) == true
    }
  end

  defp get(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp describe(missing, extra) do
    [
      if(missing != [], do: "not written: " <> Enum.map_join(missing, ", ", &shown/1)),
      if(extra != [], do: "also written: " <> Enum.map_join(extra, ", ", &shown/1))
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("; ")
  end

  defp shown(%{"deleted" => true} = write), do: "#{write["store"]}/#{write["key"]} (deleted)"
  defp shown(write), do: "#{write["store"]}/#{write["key"]} = #{inspect(write["value"])}"

  @impl true
  def validate_config(%{"value" => value}) when is_list(value), do: :ok
  def validate_config(_config), do: {:error, "value must be a list of writes"}

  @impl true
  def supported_operators, do: ["equals", "includes"]

  @impl true
  def type_label, do: "Store writes"

  @impl true
  def type_description, do: "Validates what the run wrote to its store"
end
