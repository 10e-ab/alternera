defmodule Alternera.Plugins.Script.LinkNames do
  @moduledoc """
  The names a script gives `remember` and `recall` as they are written, for
  the warning on save: one that is empty or holds `|` fails the step in a
  simulation's run (`Script.StoreApi`), and nowhere else, so nobody would see
  it before.
  """

  # The first argument when it is a text on one line without an escape.
  @call ~r/(?<![\w.:])(remember|recall)\s*\(\s*(?:"([^"\\\n]*)"|'([^'\\\n]*)')/

  @doc "Each name a run refuses, once, as a sentence."
  @spec warnings(map()) :: [String.t()]
  def warnings(%{"source" => source}) when is_binary(source) do
    for(
      [_all, call | name] <- Regex.scan(@call, without_comments(source)),
      name = List.last(name) || "",
      name == "" or String.contains?(name, "|"),
      do:
        "#{call}: the name must not be empty or contain |, got #{inspect(name)}; " <>
          "it fails in a simulation's run"
    )
    |> Enum.uniq()
  end

  def warnings(_settings), do: []

  defp without_comments(source), do: String.replace(source, ~r/^\s*--.*$/m, "")
end
