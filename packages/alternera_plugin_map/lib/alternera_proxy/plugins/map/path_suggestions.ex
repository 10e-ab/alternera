defmodule AlterneraProxy.Plugins.Map.PathSuggestions do
  @moduledoc """
  What a Map step's path fields suggest, from the JSON paths of the body the
  editor previews (`json_paths` in the editor contract, `$.a.0.b` form, every
  object key and array index a path, parents first): written as the Map step
  writes them, without the leading `$.`.

    * `arrays/1`, for **Each**: the arrays, the paths with an element `.0`
      under them, `$` for a body that is itself one. An array inside an
      array element (`a.0.b`) is left out: Each takes one array, not one
      element's.
    * `fields/2`, for a row's **From**: the paths inside one element of the
      array Each names, or inside the body without Each, each once whatever
      element it was seen in.

  Names only, never values.
  """

  @doc "The array paths of `paths`, as Each takes them."
  @spec arrays([String.t()] | nil) :: [String.t()]
  def arrays(paths) do
    paths = paths || []
    known = MapSet.new(paths)
    root = if MapSet.member?(known, "$.0"), do: ["$"], else: []

    root ++
      for "$." <> path <- paths,
          MapSet.member?(known, "$." <> path <> ".0"),
          not indexed?(path),
          do: path
  end

  @doc """
  The paths a From may take with `each` set as it is (blank: the body's
  root object), relative to what one row reads.
  """
  @spec fields([String.t()] | nil, String.t() | nil) :: [String.t()]
  def fields(paths, each) do
    prefix =
      case String.trim(each || "") do
        "" -> nil
        "$" -> "$"
        path -> "$." <> String.replace_prefix(path, "$.", "")
      end

    (paths || [])
    |> Enum.flat_map(&inside(&1, prefix))
    |> Enum.uniq()
  end

  # Without Each, a path of the root object; with it, the rest of a path
  # after the array and an element's index.
  defp inside("$." <> path, nil), do: [path]

  defp inside(path, prefix) do
    case String.split(String.replace_prefix(path, prefix <> ".", "\n"), ".", parts: 2) do
      ["\n" <> index, rest] -> if digits?(index), do: [rest], else: []
      _other -> []
    end
  end

  defp indexed?(path), do: path |> String.split(".") |> Enum.any?(&digits?/1)

  defp digits?(""), do: false
  defp digits?(text), do: String.match?(text, ~r/\A\d+\z/)
end
