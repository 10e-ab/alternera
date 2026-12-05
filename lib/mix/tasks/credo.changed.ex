defmodule Mix.Tasks.Credo.Changed do
  @shortdoc "Runs credo on the Elixir files changed in the working tree"

  @moduledoc """
  Runs `mix credo` on the `.ex` and `.exs` files changed since a git ref,
  the same list `mix test.changed` maps to tests, instead of on the whole
  tree: a fraction of a second where the whole tree takes about twenty.

      mix credo.changed --strict                    # uncommitted changes (against HEAD)
      mix credo.changed --strict --base origin/main # everything on the branch

  Only files under the directories `.credo.exs` includes, and not under
  one it excludes, are checked, as a whole-tree run would. Every other
  argument goes to `mix credo`.

  A check that compares files with each other (the `Consistency` checks)
  sees only the changed files. The nightly lint job in CI runs credo on
  the whole tree.
  """

  use Boundary, classify_to: AlterneraWeb

  use Mix.Task

  alias Mix.Tasks.Test.Changed

  @config_file ".credo.exs"

  @impl Mix.Task
  def run(args) do
    {base, credo_args} = take_base(args, "HEAD", [])

    case Enum.filter(Changed.changed_paths(base), &checked?(&1, files_config())) do
      [] ->
        Mix.shell().info("No changed Elixir file under credo's included paths; credo skipped.")

      files ->
        Mix.Task.run("credo", credo_args ++ files)
    end
  end

  defp take_base([], base, acc), do: {base, Enum.reverse(acc)}
  defp take_base(["--base", ref | rest], _base, acc), do: take_base(rest, ref, acc)
  defp take_base(["--base=" <> ref | rest], _base, acc), do: take_base(rest, ref, acc)
  defp take_base([arg | rest], base, acc), do: take_base(rest, base, [arg | acc])

  # The default config's `files`: included path prefixes (globs expanded
  # to the directories that exist) and excluded patterns.
  defp files_config do
    {config, _binding} = Code.eval_file(@config_file)
    %{files: files} = Enum.find(config.configs, &(&1.name == "default"))

    included =
      Enum.flat_map(files.included, fn prefix ->
        if String.contains?(prefix, "*"),
          do: Enum.map(Path.wildcard(prefix), &(String.trim_trailing(&1, "/") <> "/")),
          else: [prefix]
      end)

    %{included: included, excluded: files.excluded}
  end

  defp checked?(path, %{included: included, excluded: excluded}) do
    Path.extname(path) in [".ex", ".exs"] and
      Enum.any?(included, &String.starts_with?(path, &1)) and
      not Enum.any?(excluded, &excluded?(path, &1))
  end

  defp excluded?(path, %Regex{} = regex), do: Regex.match?(regex, "/" <> path)
  defp excluded?(path, prefix) when is_binary(prefix), do: String.starts_with?(path, prefix)
end
