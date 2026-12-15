defmodule Alternera.MixProject.PluginsLock do
  @moduledoc """
  `plugins.lock` against `mix.lock`, for `mix.exs`: loaded with
  `Code.require_file/2` before the project is compiled (an `.exs`, so the
  application does not compile it as well).

  With `config/plugins.exs` present the build's lock is `plugins.lock`,
  seeded from `mix.lock` and left alone after that, so a dependency bump in
  `mix.lock` never reaches it. `plugins.lock.base` is the `mix.lock` it was
  seeded from or last synced with. `warn/1` names the packages `mix.lock`
  changed since then that `plugins.lock` still holds otherwise; `sync/1`
  (`mix alternera.sync_plugins_lock`) copies those entries over. A package a
  plugin moved on its own (it needs another release) is neither named nor
  copied while `mix.lock` keeps it, and the plugins' own packages keep
  their versions.
  """

  @checked_env "ALTERNERA_PLUGINS_LOCK_CHECKED"

  @doc "Seeds `plugins.lock` and its base from `mix.lock`."
  def seed(root) do
    File.cp!(path(root, :mix), path(root, :plugins))
    File.cp!(path(root, :mix), path(root, :base))
  end

  @doc """
  Warns on stderr when `drifted/3` names packages. Once per run: the env
  var reaches the `mix` processes a task starts. A lock that does not read
  is left to Mix.
  """
  def warn(root) do
    with nil <- System.get_env(@checked_env),
         %{} = mix_lock <- read(path(root, :mix)),
         %{} = plugins_lock <- read(path(root, :plugins)) do
      System.put_env(@checked_env, "1")

      case drifted(mix_lock, read(path(root, :base)), plugins_lock) do
        [] ->
          :ok

        names ->
          IO.puts(
            :stderr,
            IO.ANSI.format([
              :yellow,
              "warning: mix.lock has moved on for #{Enum.join(names, ", ")}, and ",
              "plugins.lock, which this build uses, still holds the old entries. ",
              "Run `mix alternera.sync_plugins_lock` to take them over ",
              "(docs/WRITING_PLUGINS.md)."
            ])
          )
      end
    end
  end

  @doc """
  Copies into `plugins.lock` the entries `drifted/3` names and makes the
  current `mix.lock` the base. Returns the names with their versions.
  """
  def sync(root) do
    plugins_path = path(root, :plugins)

    File.exists?(plugins_path) ||
      Mix.raise("There is no plugins.lock: without config/plugins.exs the build uses mix.lock")

    mix_text = File.read!(path(root, :mix))
    mix_lock = read!(path(root, :mix))
    names = drifted(mix_lock, read(path(root, :base)), read!(plugins_path))

    File.write!(plugins_path, take_entries(File.read!(plugins_path), mix_text, names))
    File.write!(path(root, :base), mix_text)
    Enum.map(names, &entry_text(&1, mix_lock))
  end

  @doc """
  The packages `mix.lock` changed since `base` (nil when there is none:
  then every shared package that differs) and `plugins.lock` holds at
  another entry, sorted.
  """
  def drifted(mix_lock, base, plugins_lock) do
    for {package, entry} <- mix_lock,
        base == nil or Map.get(base, package) != entry,
        Map.has_key?(plugins_lock, package),
        Map.fetch!(plugins_lock, package) != entry do
      package
    end
    |> Enum.sort()
  end

  @doc """
  `plugins_text` with the entries of `names` replaced by `mix_text`'s, line
  for line: Mix writes a lock one entry to a line, `  "name": {...},`.
  """
  def take_entries(plugins_text, mix_text, names) do
    names = MapSet.new(names, &to_string/1)

    from_mix =
      for line <- String.split(mix_text, "\n"), name = entry_name(line), into: %{} do
        {name, line}
      end

    plugins_text
    |> String.split("\n")
    |> Enum.map_join("\n", fn line ->
      name = entry_name(line)
      if name in names, do: Map.fetch!(from_mix, name), else: line
    end)
  end

  defp entry_name(line) do
    case Regex.run(~r/\A  "([^"]+)": /, line) do
      [_match, name] -> name
      nil -> nil
    end
  end

  defp entry_text(name, lock) do
    case Map.fetch!(lock, name) do
      {:hex, _app, version, _hash, _tools, _deps, _repo, _outer} -> "#{name} #{version}"
      _other -> to_string(name)
    end
  end

  defp path(root, :mix), do: Path.join(root, "mix.lock")
  defp path(root, :plugins), do: Path.join(root, "plugins.lock")
  defp path(root, :base), do: Path.join(root, "plugins.lock.base")

  # As Mix reads a lock (it quotes every key, so warnings are off); nil when
  # it is missing or does not read.
  defp read(path) do
    opts = [file: path, emit_warnings: false]

    with {:ok, text} <- File.read(path),
         {:ok, quoted} <- Code.string_to_quoted(text, opts),
         {%{} = lock, _binding} <- Code.eval_quoted(quoted, [], opts) do
      lock
    else
      _unreadable -> nil
    end
  end

  defp read!(path), do: read(path) || Mix.raise("#{Path.basename(path)} does not read as a lock")
end
