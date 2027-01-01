defmodule Mix.Tasks.Test.Changed do
  @shortdoc "Runs the tests that reference what changed in the working tree"

  @moduledoc """
  Runs only the test files that reference the modules changed since a git
  ref, instead of the whole suite. A LiveView edit runs the files that
  visit its page in tens of seconds, a pure module its own test file in a
  few; the suite takes about 90.

      mix test.changed                    # uncommitted changes (against HEAD)
      mix test.changed --base origin/main # everything on the branch
      mix test.changed --list             # print the selection, run nothing
      mix test.changed --parallel 1       # never split the run over partitions
      mix test.changed --all              # the whole suite, split by recorded time
      mix test.changed --trace --seed 0   # anything else goes to mix test

  ## How the selection works

  The changed files are those `git diff` reports between the merge base
  of `--base` (default `HEAD`) and the working tree, plus untracked files.
  Changed `.ex` files map to the modules they define, and a `.heex`
  template to the module that embeds it, through the compiler's manifest.
  From those modules the task walks *dependents* (project modules whose
  source references them) for `--hops` hops (default 1), so a component
  tested only through its parent LiveView is still reached, and then runs
  every test file that references a module in that set, plus the changed
  test files themselves and every test file whose references are not
  known yet. A test file references a module by name, or by navigating to
  a path the router maps to it: `live(conn, "/monitor")` counts as a
  reference to `ProxyMonitorLive`.

  The walk never adds or crosses a *hub*, a module with at least `--hub`
  dependents (default 30): `Router`, `Endpoint`, `Repo`, `Settings`, the
  component libraries. Every ConnCase test references `Router`, so one
  step through it selects a third of the suite, and `mix test --stale`,
  which walks the same graph without bounds, selects 83% of it from any
  web module. A changed hub still selects the tests that reference it.

  Which modules a test file references is recorded by this task itself,
  through a compiler tracer, each time it runs the file (see
  `Mix.Tasks.Test.Changed.Refs`), and keyed by the file's content, so an
  edited test file runs regardless until it has been recorded again. A
  file this store has never seen falls back to Mix's own `--stale`
  manifest while it is no newer than that manifest, and runs regardless
  otherwise; on a fresh clone with neither, the first run is the whole
  suite and the store is complete afterwards. The store sits in the git
  common directory (`.git/alternera/test_changed_refs`), so every worktree
  of a clone shares it and a new worktree's first run is not the suite.

  ## How the selection runs

  The files run through the `test` alias (`Mix.Task.run/2` resolves
  aliases), which creates and migrates the database and runs `ash.setup`
  first. A selection with 20 or more
  `async: false` files runs as `--parallel` partitions (default 4), each a
  BEAM with a database of its own that no other run is using
  (`Mix.Tasks.Test.Changed.Databases`), because the serial modules run one at
  a time and dominate a large selection's wall time (see
  `Mix.Tasks.Test.Changed.Partitions`); a smaller one runs in this BEAM.

  `--all` runs every test file instead of a selection, always as
  `--parallel` partitions, dealt by recorded time as above. It is what
  `mix test.parallel` runs, and keeps every file's references and time
  current for the next selection.

  ## What it cannot see

  The selection is a heuristic bounded by `--hops`. A test that reaches a
  change through a hub or through more hops than the bound, a change to
  `config/` or `test/test_helper.exs`, or behaviour a test exercises
  without referencing the module or its route (a raw HTTP request to the
  proxy) is not selected. Unmapped changed files are listed; CI runs the
  whole suite.
  """

  use Boundary, classify_to: AlterneraWeb

  use Mix.Task

  alias Mix.Tasks.Test.Changed.Databases
  alias Mix.Tasks.Test.Changed.Graph
  alias Mix.Tasks.Test.Changed.Partitions
  alias Mix.Tasks.Test.Changed.Refs
  alias Mix.Tasks.Test.Changed.Routes
  alias Mix.Tasks.Test.Changed.Timings

  @router AlterneraWeb.Router

  @default_hops 1
  @default_hub 30
  @default_parallel 4
  @mix_test_manifest "compile.test_stale"
  @mix_test_manifest_vsn 2

  @impl Mix.Task
  def run(args) do
    {opts, passthrough} =
      parse(
        args,
        %{base: "HEAD", hops: @default_hops, hub: @default_hub, parallel: @default_parallel},
        []
      )

    cond do
      opts[:help] ->
        Mix.shell().info(@moduledoc)

      Mix.env() != :test ->
        Mix.raise("mix test.changed runs in the test environment: MIX_ENV=test mix test.changed")

      true ->
        reject_manifest_pruning!(passthrough)
        Mix.Task.run("compile", [])

        if opts[:all],
          do: run_all(opts, passthrough),
          else: select_and_run(opts, passthrough)
    end
  end

  defp parse([], opts, passthrough), do: {opts, Enum.reverse(passthrough)}
  defp parse(["--help" | rest], opts, pt), do: parse(rest, Map.put(opts, :help, true), pt)
  defp parse(["--list" | rest], opts, pt), do: parse(rest, Map.put(opts, :list, true), pt)
  defp parse(["--all" | rest], opts, pt), do: parse(rest, Map.put(opts, :all, true), pt)
  defp parse(["--base", ref | rest], opts, pt), do: parse(rest, Map.put(opts, :base, ref), pt)
  defp parse(["--base=" <> ref | rest], opts, pt), do: parse(rest, Map.put(opts, :base, ref), pt)
  defp parse(["--hops", n | rest], opts, pt), do: parse(["--hops=" <> n | rest], opts, pt)
  defp parse(["--hub", n | rest], opts, pt), do: parse(["--hub=" <> n | rest], opts, pt)
  defp parse(["--parallel", n | rest], opts, pt), do: parse(["--parallel=" <> n | rest], opts, pt)

  defp parse(["--parallel=" <> n | rest], opts, pt),
    do: parse(rest, Map.put(opts, :parallel, max(int!(n, "--parallel"), 1)), pt)

  defp parse(["--hops=" <> n | rest], opts, pt),
    do: parse(rest, Map.put(opts, :hops, int!(n, "--hops")), pt)

  defp parse(["--hub=" <> n | rest], opts, pt),
    do: parse(rest, Map.put(opts, :hub, int!(n, "--hub")), pt)

  defp parse([arg | rest], opts, pt), do: parse(rest, opts, [arg | pt])

  defp int!(value, flag) do
    case Integer.parse(value) do
      {n, ""} when n >= 0 -> n
      _ -> Mix.raise("#{flag} expects a non-negative integer, got #{inspect(value)}")
    end
  end

  # `mix test --stale` given files, or run as a partition, prunes Mix's
  # manifest to those files, and this task seeds its store from it.
  defp reject_manifest_pruning!(passthrough) do
    pruning =
      Enum.filter(passthrough, &(&1 == "--stale" or String.starts_with?(&1, "--partitions")))

    if pruning != [] do
      Mix.raise(
        "#{Enum.join(pruning, " ")} cannot be passed through: with an explicit file list it " <>
          "prunes Mix's compile.test_stale manifest to those files"
      )
    end
  end

  defp select_and_run(opts, passthrough) do
    changed = changed_paths(opts.base)
    tests = test_files()
    {graph, unknown, digests} = load_graph(tests)

    {seeds, unmapped} = Graph.modules_for_paths(graph, changed)
    modules = Graph.expand(graph, seeds, opts.hops, opts.hub)
    changed_tests = Enum.filter(changed, &(&1 in tests))
    unmapped = Enum.reject(unmapped, &(&1 in tests))

    selected =
      (Graph.select_tests(graph, modules) ++ changed_tests ++ unknown)
      |> Enum.uniq()
      |> Enum.sort()

    report(changed, seeds, modules, selected, unmapped, unknown, opts)

    cond do
      opts[:list] -> :ok
      selected == [] -> Mix.shell().info("No test file references the change; nothing to run.")
      true -> run(selected, passthrough, digests, opts.parallel)
    end
  end

  defp run_all(opts, passthrough) do
    tests = Enum.sort(test_files())

    if opts[:list] do
      Enum.each(tests, &Mix.shell().info(&1))
    else
      digests = Map.new(tests, &{&1, Refs.digest(read!(&1))})
      n = min(opts.parallel, length(tests))
      run(tests, passthrough, digests, opts.parallel, n)
    end
  end

  defp run(selected, passthrough, digests, parallel, n \\ nil) do
    {{recorded, times}, failed} =
      case n || Partitions.count(selected, parallel) do
        1 ->
          {record_run(selected, passthrough), []}

        n ->
          # Loads config/runtime.exs, where DB_HOST and the like are applied.
          Mix.Task.run("app.config", [])

          {recorded, failed, dir} =
            Databases.with_free_base(System.get_env("MIX_TEST_PARTITION", ""), n, fn base ->
              Partitions.run(selected, n, passthrough, Timings.read(), base: base)
            end)

          {recorded, Enum.map(failed, &{&1, dir})}
      end

    Timings.merge(times)

    # A failing partition's references are as complete as a passing one's.
    Refs.merge(
      for {path, refs} <- recorded, digest = digests[path], into: %{}, do: {path, {digest, refs}}
    )

    case failed do
      [] ->
        :ok

      [{_, dir} | _] ->
        Mix.raise(
          "test partition(s) #{Enum.map_join(failed, ", ", &elem(&1, 0))} failed; output in #{dir}"
        )
    end
  end

  @doc """
  Runs `files` through the `test` alias (database setup, then `mix test`)
  under the tracer and returns what each file referenced, so the next run
  knows it, and how long each took (`Mix.Tasks.Test.Changed.Timings`;
  none when `passthrough` filters the run). A run that raises (a test
  file that does not compile) records nothing: its references are
  partial.
  """
  @spec record_run([Path.t()], [String.t()]) :: {%{Path.t() => [module()]}, Timings.t()}
  def record_run(files, passthrough) do
    timed? = passthrough == []
    if timed?, do: Timings.install()
    session = Refs.start_tracing()

    try do
      Mix.Task.run("test", files ++ passthrough)
      recorded = Refs.stop_tracing(session)
      times = Timings.take()
      {recorded, if(timed?, do: times, else: %{})}
    catch
      kind, reason ->
        Refs.stop_tracing(session)
        Timings.take()
        :erlang.raise(kind, reason, __STACKTRACE__)
    after
      if timed?, do: Timings.uninstall()
    end
  end

  defp report(changed, seeds, modules, selected, unmapped, unknown, opts) do
    shell = Mix.shell()

    shell.info(
      "#{length(changed)} changed file(s) since #{opts.base} -> #{MapSet.size(seeds)} module(s) " <>
        "-> #{MapSet.size(modules)} with dependents (#{opts.hops} hop(s), hubs >= #{opts.hub} skipped) " <>
        "-> #{length(selected)} test file(s)"
    )

    if unmapped != [] do
      shell.info("Not mapped to a module (a config, script or asset change needs a full run):")
      Enum.each(unmapped, &shell.info("  #{&1}"))
    end

    if unknown != [] do
      shell.info(
        "References not recorded yet, selected regardless: #{length(unknown)} test file(s)"
      )
    end

    if opts[:list] do
      shell.info("Selected:")
      Enum.each(selected, &shell.info("  #{&1}"))
    end
  end

  ## Changed files

  @doc """
  The files changed between the merge base of `base` and the working
  tree, plus untracked ones; deleted files are left out. `mix credo.changed`
  checks the same list.
  """
  @spec changed_paths(String.t()) :: [Path.t()]
  def changed_paths(base) do
    from = if base == "HEAD", do: "HEAD", else: hd(git!(["merge-base", base, "HEAD"]))
    diff = git!(["diff", "--name-only", "--relative", "--diff-filter=ACMR", from])
    untracked = git!(["ls-files", "--others", "--exclude-standard"])

    (diff ++ untracked)
    |> Enum.uniq()
    |> Enum.filter(&File.regular?/1)
  end

  defp git!(args) do
    case System.cmd("git", args, stderr_to_stdout: true) do
      {out, 0} -> String.split(out, "\n", trim: true)
      {out, status} -> Mix.raise("git #{Enum.join(args, " ")} failed (#{status}):\n#{out}")
    end
  end

  # Every test file under the project's test paths, as `mix test` finds them.
  defp test_files do
    config = Mix.Project.config()
    pattern = config[:test_pattern] || "*_test.exs"

    for dir <- config[:test_paths] || ["test"],
        path <- Path.wildcard(Path.join(dir, "**/" <> pattern)),
        into: MapSet.new(),
        do: path
  end

  ## The graph

  # Returns the graph, the test files whose references are unknown, and
  # the digest of every test file (to key the store by after the run).
  defp load_graph(tests) do
    store = Refs.read()
    mix_manifest = read_mix_test_manifest()
    mix_written = Mix.Utils.last_modified(mix_test_manifest_path())

    {known, unknown, digests} =
      Enum.reduce(tests, {%{}, [], %{}}, fn path, {known, unknown, digests} ->
        content = read!(path)
        digest = Refs.digest(content)
        digests = Map.put(digests, path, digest)
        routed = Routes.modules_for(@router, Routes.paths_in(content))

        case recorded_refs(path, digest, store, mix_manifest, mix_written) do
          {:ok, refs} -> {Map.put(known, path, refs ++ routed), unknown, digests}
          :unknown -> {known, [path | unknown], digests}
        end
      end)

    {Graph.new(read_elixir_manifest(), known), Enum.sort(unknown), digests}
  end

  defp recorded_refs(path, digest, store, mix_manifest, mix_written) do
    case Refs.lookup(store, path, digest) do
      {:ok, refs} ->
        {:ok, refs}

      :error ->
        case mix_manifest do
          %{^path => refs} when mix_written > 0 ->
            if Mix.Utils.last_modified(path) <= mix_written, do: {:ok, refs}, else: :unknown

          _ ->
            :unknown
        end
    end
  end

  defp read!(path) do
    case File.read(path) do
      {:ok, content} -> content
      {:error, reason} -> Mix.raise("cannot read #{path}: #{:file.format_error(reason)}")
    end
  end

  # The compiler manifest: which modules each source defines and references.
  defp read_elixir_manifest do
    require Mix.Compilers.Elixir, as: CE

    [manifest] = Mix.Tasks.Compile.Elixir.manifests()
    {modules, sources} = CE.read_manifest(manifest)

    modules_by_source =
      Enum.reduce(modules, %{}, fn {mod, CE.module(sources: paths)}, acc ->
        Enum.reduce(paths, acc, &Map.update(&2, &1, [mod], fn l -> [mod | l] end))
      end)

    for {path,
         CE.source(
           runtime_references: r,
           compile_references: c,
           export_references: e,
           external: external
         )} <- sources,
        into: %{} do
      {path,
       %{
         modules: Map.get(modules_by_source, path, []),
         refs: r ++ c ++ e,
         external: Enum.map(external, fn {file, _mtime, _digest} -> file end)
       }}
    end
  end

  # Mix's --stale manifest, the seed for files the store has not recorded:
  # which modules each test file referenced when it last ran under --stale.
  defp read_mix_test_manifest do
    manifest = mix_test_manifest_path()

    case File.read(manifest) do
      {:ok, bin} ->
        case :erlang.binary_to_term(bin) do
          [@mix_test_manifest_vsn | tests] ->
            Map.new(tests, fn {path, {:source, compile_refs, runtime_refs, _external}} ->
              {path, compile_refs ++ runtime_refs}
            end)

          _other ->
            Mix.shell().info(
              "#{manifest} has a format this task does not know; not used as a seed"
            )

            %{}
        end

      {:error, :enoent} ->
        %{}

      {:error, reason} ->
        Mix.raise("cannot read #{manifest}: #{:file.format_error(reason)}")
    end
  end

  defp mix_test_manifest_path, do: Path.join(Mix.Project.manifest_path(), @mix_test_manifest)
end
