defmodule AlterneraProxy.Pipelines.RecipeIndex.Source do
  @moduledoc """
  Reads the recipe files into `RecipeIndex` entries at compile time: one
  per `#####` section, its slug, title, description, category and labels
  (see `AlterneraProxy.Pipelines.RecipeIndex`). The sections after an
  `<!-- index -->` line are `index?`: the aggregate recipes topic lists
  them by one line instead of in full.
  """

  @typedoc "One recipe: where it comes from (`topic`, the guide topic of its file) and what it holds."
  @type entry :: %{
          slug: String.t(),
          title: String.t(),
          description: String.t(),
          category: String.t() | nil,
          labels: %{String.t() => String.t()},
          topic: String.t(),
          index?: boolean(),
          text: String.t()
        }

  @doc "A file's text with each recipe's `category:` and `labels:` lines left out."
  @spec strip(String.t()) :: String.t()
  def strip(text) do
    # Only outside the code fences: a pipeline's YAML may have a `labels:`
    # key of its own at the start of a line.
    text
    |> String.split(~r/^```/m)
    |> Enum.with_index()
    |> Enum.map_join("```", fn
      {prose, index} when rem(index, 2) == 0 ->
        String.replace(prose, ~r/^(?:category|labels): .*\n/m, "")

      {fenced, _index} ->
        fenced
    end)
  end

  @doc "The recipes of a file's `text`, served under the guide topic `topic`."
  @spec parse(String.t(), String.t()) :: [entry()]
  def parse(text, topic) do
    {before_index, after_index} =
      case String.split(text, "<!-- index -->", parts: 2) do
        [head, tail] -> {head, tail}
        [head] -> {head, ""}
      end

    sections(before_index, topic, false) ++ sections(after_index, topic, true)
  end

  defp sections(text, topic, index?) do
    text
    |> String.split(~r/^(?=##### )/m)
    |> Enum.filter(&String.starts_with?(&1, "##### "))
    |> Enum.map(&entry(&1, topic, index?))
  end

  defp entry(section, topic, index?) do
    [heading | rest] = String.split(section, "\n", parts: 2)
    title = heading |> String.trim_leading("##### ") |> String.trim()
    body = Enum.at(rest, 0) || raise ArgumentError, "recipe #{inspect(title)} has no text"
    [paragraph | _] = String.split(String.trim_leading(body), ~r/\n\s*\n/, parts: 2)

    {keys, prose} =
      paragraph
      |> String.split("\n")
      |> Enum.split_with(&Regex.match?(~r/^(?:category|labels): /, &1))

    %{
      slug: slug(title),
      title: title,
      description: prose |> Enum.join(" ") |> String.trim(),
      category: key(keys, "category"),
      labels: labels(key(keys, "labels"), title),
      topic: topic,
      index?: index?,
      text: section |> strip() |> String.trim_trailing()
    }
  end

  defp key(lines, name) do
    Enum.find_value(lines, fn line ->
      case String.split(line, ": ", parts: 2) do
        [^name, value] -> String.trim(value)
        _other -> nil
      end
    end)
  end

  defp labels(nil, _title), do: %{}

  # A recipe file is read at compile time; a label that is not key=value
  # stops the build with the recipe's title rather than a bare MatchError.
  defp labels(text, title) do
    text
    |> String.split(",", trim: true)
    |> Map.new(fn pair ->
      case pair |> String.trim() |> String.split("=", parts: 2) do
        [key, value] ->
          {key, value}

        _other ->
          raise ArgumentError,
                "recipe #{inspect(title)}: a label is key=value, got #{inspect(String.trim(pair))}"
      end
    end)
  end

  @doc "A slug from a title, as the guide's topics take theirs."
  @spec slug(String.t()) :: String.t()
  def slug(title) do
    title
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "_")
    |> String.trim("_")
  end
end
