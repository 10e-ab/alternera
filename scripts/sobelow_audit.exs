# Low-threshold Sobelow scan, diffed against the triaged baseline.
#
#   elixir scripts/sobelow_audit.exs            # exit 1 and list new findings
#   elixir scripts/sobelow_audit.exs --update   # rewrite .sobelow-baseline
#
# Sobelow's own skip fingerprints (`--mark-skip-all` / `.sobelow-skips`)
# hash the line number, so any edit above a triaged call site made it
# "new" again: the weekly audit re-posted the whole triaged set as soon as
# the code moved. The baseline here keys a finding on check, file and
# variable instead, and compares counts: a triaged call site that moves
# stays accepted, a new call site of the same check in the same file on
# the same variable still shows up as one more than the baseline allows.
#
# Update the baseline only after triaging what the diff lists; the triage
# record is docs/SOBELOW_TRIAGE.md. Run from the repository root.

baseline_path = ".sobelow-baseline"
update? = "--update" in System.argv()

scan = fn root ->
  {output, _exit} =
    System.cmd(
      "mix",
      # `loadpaths` first: without it Mix runs a Sobelow archive installed on
      # the machine, of whatever version, before the project's own.
      ~w(do loadpaths + sobelow --threshold low --exit low --skip -i Config.CSP,Config.HTTPS --format json --root) ++
        [root],
      stderr_to_stdout: false
    )

  # Sobelow prints its version check on stdout ahead of the JSON document.
  case :binary.match(output, "{") do
    {start, _} ->
      output |> binary_part(start, byte_size(output) - start) |> JSON.decode!()

    :nomatch ->
      IO.puts(:stderr, "sobelow produced no JSON:\n" <> output)
      System.halt(2)
  end
end

# A root scan stops at its own `lib`, so each package is a scan of its own.
# A package that moved to its own repository can leave its build behind.
findings =
  ["." | "packages/*/mix.exs" |> Path.wildcard() |> Enum.map(&Path.dirname/1)]
  |> Enum.flat_map(fn root -> scan.(root) |> Map.fetch!("findings") |> Map.values() end)
  |> List.flatten()
  |> Enum.map(fn f -> Map.put(f, "key", "#{f["type"]}|#{f["file"]}|#{f["variable"]}") end)

counts = fn keys -> Enum.frequencies(keys) end

if update? do
  header = """
  # Triaged Sobelow low-threshold findings: check|file|variable, one line per
  # finding. Regenerate with `elixir scripts/sobelow_audit.exs --update` only
  # after triaging the diff; see docs/SOBELOW_TRIAGE.md.
  """

  File.write!(baseline_path, header <> Enum.map_join(Enum.sort(Enum.map(findings, & &1["key"])), "", &(&1 <> "\n")))
  IO.puts("#{baseline_path}: #{length(findings)} findings")
else
  baseline =
    baseline_path
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.reject(&String.starts_with?(&1, "#"))
    |> counts.()

  current = findings |> Enum.map(& &1["key"]) |> counts.()

  new_keys =
    for {key, n} <- current, n > Map.get(baseline, key, 0), into: %{} do
      {key, n - Map.get(baseline, key, 0)}
    end

  gone = Enum.sum(for {key, n} <- baseline, n > Map.get(current, key, 0), do: n - Map.get(current, key, 0))

  if gone > 0 do
    IO.puts("#{gone} baselined finding(s) no longer reported; `--update` would drop them.\n")
  end

  if new_keys == %{} do
    IO.puts("No findings beyond the #{Enum.sum(Map.values(baseline))} in #{baseline_path}.")
  else
    IO.puts("#{Enum.sum(Map.values(new_keys))} finding(s) not in #{baseline_path}:\n")

    # A key with more findings than the baseline allows lists all its
    # sites: which of them is the new one is for the triage to say.
    findings
    |> Enum.filter(&Map.has_key?(new_keys, &1["key"]))
    |> Enum.sort_by(&{&1["file"], &1["line"]})
    |> Enum.each(fn f ->
      extra = new_keys[f["key"]]
      note = if current[f["key"]] > extra, do: " (#{extra} new among #{current[f["key"]]})", else: ""
      IO.puts("[+] #{f["type"]} - #{f["file"]}:#{f["line"]} (#{f["variable"]})#{note}")
    end)

    System.halt(1)
  end
end
