defmodule AlterneraWeb.PipelineNames do
  @moduledoc """
  Pipeline names where room is short. Pipelines of one application are often
  named "orders · POST /lines": beside each other, the part they share says
  nothing.
  """

  @separator " · "

  @doc "`names`, each without the application they all begin with; as they are when they do not."
  @spec short([String.t()]) :: [String.t()]
  def short([_, _ | _] = names) do
    split = Enum.map(names, &String.split(&1, @separator, parts: 2))

    case Enum.uniq_by(split, &hd/1) do
      [[_shared, _rest]] -> Enum.map(split, &List.last/1)
      _differ -> names
    end
  end

  def short(names), do: names

  @doc "`name` without the application it shares with `other`."
  @spec beside(String.t(), String.t()) :: String.t()
  def beside(name, other), do: [name, other] |> short() |> hd()
end
