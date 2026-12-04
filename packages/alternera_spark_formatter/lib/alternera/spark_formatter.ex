defmodule Alternera.SparkFormatter do
  @moduledoc """
  `Spark.Formatter`, run only on the files it can change.

  `Spark.Formatter` reorders the sections of a module that `use`s one of
  the DSLs named in `config :spark, :formatter` (here `Ash.Resource` and
  `Ash.Domain`). To find those it parses every `.ex` and `.exs` file with
  Sourceror, which is most of `mix format`'s time on this tree: about four
  in five of its seconds, for the few hundred files of ~4,500 that use a
  DSL. Every other file it hands to `Code.format_string!/2` unchanged.

  This plugin looks for a configured DSL's name after `use` in the text
  first and calls `Spark.Formatter` only when one is there; any other file
  goes straight to `Code.format_string!/2`, as `Spark.Formatter` would have
  sent it. The text test only has to never miss a file Spark would change:
  `Spark.Formatter` matches the module after `use` literally, without the
  file's aliases, so a file it changes always spells the name out. A file
  that does not parse is returned as it is, as `Spark.Formatter` returns it.

      plugins: [Alternera.SparkFormatter, Phoenix.LiveView.HTMLFormatter]
  """

  @behaviour Mix.Tasks.Format

  # Spark is a dependency of the project, not of this package: the plugin
  # runs only inside the project's `mix format`.
  @compile {:no_warn_undefined, Spark.Formatter}

  @impl Mix.Tasks.Format
  def features(_opts), do: [extensions: [".ex", ".exs"]]

  @impl Mix.Tasks.Format
  def format(contents, opts) do
    if Regex.match?(dsl_use(), contents) do
      Spark.Formatter.format(contents, opts)
    else
      plain(contents, opts)
    end
  end

  defp plain(contents, opts) do
    IO.iodata_to_binary([Code.format_string!(contents, opts), ?\n])
  rescue
    # Spark.Formatter leaves a file it cannot parse as it is.
    _error in [SyntaxError, TokenMissingError, MismatchedDelimiterError] -> contents
  end

  # `use` followed by one of the configured DSL modules, and not by a
  # module nested under it (`use Ash.Resource.Change` is not a resource).
  defp dsl_use do
    names =
      for {key, _value} <- Application.get_env(:spark, :formatter, []),
          key != :remove_parens?,
          do: key |> to_string() |> String.replace_prefix("Elixir.", "") |> Regex.escape()

    case names do
      [] ->
        ~r/(?!)/

      names ->
        Regex.compile!("\\buse\\s*\\(?\\s*(?:Elixir\\.)?(?:#{Enum.join(names, "|")})(?![\\w.])")
    end
  end
end
