defmodule AlterneraProxy.Testing.Explore.Lint do
  @moduledoc """
  What looks wrong or unused across a tenant's mocks and spies
  (`lint_tests`, `Mcp.TestExploreTools`). Each finding names its check, a
  severity (`error`: the test cannot do what it says; `warning`: it is
  unreachable or its setting is dead; `info`: worth a look), the test and,
  where a change is safe, a `fix` that `check_test_changes` and
  `save_test_changes` take back as `lint_fixes`.

  The checks follow the matcher (`TestMatcher`): enabled mocks are tried
  first, in priority order and then the oldest first, and the first whose
  host and conditions match answers; spies are tried the same way among
  themselves, for a request no mock answers or to watch one a mock or a
  pipeline answered. A test without conditions is never matched by them,
  only through its test-id header.

    * `shadowed`: an enabled test that an earlier enabled test of the same
      type always takes first. The earlier one takes every host the later
      one does (no `host_pattern`, the same one, or a pattern that takes the
      later one's exact host), and each of its enabled condition rows is one
      of the later test's rows, or a `path`/`url` `starts_with` row whose
      prefix the later row's `equals` or `starts_with` pattern begins with.
      So every request the later test matches, the earlier matches first.
      The fix disables the later test: the traffic its conditions match
      goes on being answered as it is. A request that names it in its
      test-id header is the one it still answers, and stops answering.
      Conservative: a pair the rule cannot prove (a regex row, rows on
      different fields) is not reported.
    * `duplicate`: the same, both ways: the two match the same requests.
    * `inert_condition`: an enabled condition row that matches nothing, as
      `create_test` refuses it now: a `path`, `url` or `host` row without a
      pattern, a `method` row without a value, a `header` or `query` row
      naming no field.
    * `missing_variable`: a `{{NAME}}` in the host pattern, conditions or
      assertions that neither a global variable nor one of the test's
      environment defines. It is compared as written, so the row cannot
      match what was meant.
    * `missing_environment`: an `environment_id` naming an environment that
      is gone. The variables then load as global only, so the fix clears it
      and nothing changes in what the test does.
    * `unconditioned`: an enabled test without enabled condition rows:
      only a request naming it in its test-id header reaches it.
    * `no_traffic`: an enabled test with conditions, older than the window,
      with no recorded execution in the last `days` days
      (`test_executions`). Left out when the tenant has no execution at all
      in the window (recording off or kept for less), so no test reads as
      idle for lack of records.
  """

  import Ecto.Query

  require Logger

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.Matching.Conditions
  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Repo
  alias AlterneraProxy.Testing.Environment
  alias AlterneraProxy.Testing.Explore
  alias AlterneraProxy.Testing.Variable

  @checks ~w(shadowed duplicate inert_condition missing_variable missing_environment
             unconditioned no_traffic)
  @fixable ~w(shadowed duplicate missing_environment)
  @prefix_types ~w(path url)

  @doc "Every check, in the order findings are listed."
  @spec checks() :: [String.t()]
  def checks, do: @checks

  @doc "The checks whose findings may carry a fix."
  @spec fixable() :: [String.t()]
  def fixable, do: @fixable

  @doc """
  The findings for `tests` (in the matcher's order). Options: `:checks`
  (default all), `:test` (only findings about this test's id), `:names`
  (`%{global: MapSet, by_environment: %{id => MapSet}}`, the variable
  keys), `:environments` (a MapSet of the environment ids that exist),
  `:traffic` (`%{days, counts}` from `traffic/2`, nil to skip `no_traffic`).
  """
  @spec run([map()], keyword()) :: [map()]
  def run(tests, opts \\ []) do
    checks = Keyword.get(opts, :checks) || @checks
    only = Keyword.get(opts, :test)

    checks
    |> Enum.flat_map(&check(&1, tests, opts))
    |> Enum.filter(&(only == nil or &1.test_id == only))
  end

  defp check("shadowed", tests, _opts), do: covered(tests, :shadowed)
  defp check("duplicate", tests, _opts), do: covered(tests, :duplicate)

  defp check("inert_condition", tests, _opts) do
    for test <- tests,
        test.enabled,
        {row, index} <- Explore.condition_rows(test),
        enabled_row?(row),
        reason = inert(row),
        reason != nil do
      finding(
        "inert_condition",
        "error",
        test,
        "conditions[#{index}] #{reason}: it matches no request"
      )
    end
  end

  defp check("missing_variable", tests, opts) do
    case Keyword.get(opts, :names) do
      nil ->
        []

      names ->
        for test <- tests,
            name <-
              Explore.variables_in([test.host_pattern, test.conditions, test.assertions]),
            not defined?(names, name, test.environment_id) do
          finding(
            "missing_variable",
            "error",
            test,
            "{{#{name}}} is not a variable#{env_note(test)}: it is compared as written"
          )
          |> Map.put(:name, name)
        end
    end
  end

  defp check("missing_environment", tests, opts) do
    case Keyword.get(opts, :environments) do
      nil ->
        []

      environments ->
        for test <- tests,
            test.environment_id != nil,
            not MapSet.member?(environments, to_string(test.environment_id)) do
          finding(
            "missing_environment",
            "warning",
            test,
            "its environment #{test.environment_id} is gone; its variables load as global only"
          )
          |> Map.put(:fix, %{
            check: "missing_environment",
            test_id: to_string(test.id),
            set: %{environment_id: nil}
          })
        end
    end
  end

  defp check("unconditioned", tests, _opts) do
    for test <- tests, test.enabled, enabled_rows(test) == [] do
      finding(
        "unconditioned",
        "info",
        test,
        "it has no enabled condition: only a request naming it in its test-id header reaches it"
      )
    end
  end

  defp check("no_traffic", tests, opts) do
    case Keyword.get(opts, :traffic) do
      %{counts: counts, days: days, since: since} when is_map(counts) ->
        for test <- tests,
            test.enabled,
            enabled_rows(test) != [],
            older?(test, since),
            Map.get(counts, to_string(test.id), 0) == 0 do
          finding("no_traffic", "info", test, "no request matched it in the last #{days} days")
        end

      _none ->
        []
    end
  end

  defp older?(%{inserted_at: %DateTime{} = at}, since), do: DateTime.compare(at, since) == :lt
  defp older?(_test, _since), do: true

  defp env_note(%{environment_id: nil}), do: " (global)"
  defp env_note(_test), do: " (global or in its environment)"

  defp defined?(names, name, environment_id) do
    MapSet.member?(names.global, name) or
      (environment_id != nil and
         MapSet.member?(
           Map.get(names.by_environment, to_string(environment_id), MapSet.new()),
           name
         ))
  end

  defp finding(check, severity, test, message) do
    %{
      check: check,
      severity: severity,
      test: Explore.label(test),
      test_id: to_string(test.id),
      type: to_string(test.type),
      message: message
    }
  end

  # ── shadowing ─────────────────────────────────────────────────────────

  defp covered(tests, kind) do
    for {type, of_type} <- tests |> Enum.filter(& &1.enabled) |> Enum.group_by(& &1.type),
        {later, at} <- Enum.with_index(of_type),
        enabled_rows(later) != [],
        found = first_cover(Enum.take(of_type, at), later),
        found != nil,
        {earlier, both_ways?} = found,
        kind == :duplicate == both_ways? do
      check = Atom.to_string(kind)

      message =
        if both_ways?,
          do: "it matches the same requests as #{Explore.label(earlier)}, which is tried first",
          else: "#{Explore.label(earlier)} matches every request it does and is tried first"

      finding(check, "warning", later, message <> " (the #{type}s' order: priority, then age)")
      |> Map.merge(%{
        by: Explore.label(earlier),
        by_test_id: to_string(earlier.id),
        fix: %{check: check, test_id: to_string(later.id), set: %{enabled: false}}
      })
    end
  end

  defp first_cover(earlier, later) do
    Enum.find_value(earlier, fn candidate ->
      if enabled_rows(candidate) != [] and covers?(candidate, later),
        do: {candidate, covers?(later, candidate)}
    end)
  end

  @doc false
  @spec covers?(map(), map()) :: boolean()
  def covers?(a, b) do
    hosts_cover?(a.host_pattern, b.host_pattern) and
      Enum.all?(enabled_rows(a), fn row -> Enum.any?(enabled_rows(b), &row_covers?(row, &1)) end)
  end

  defp hosts_cover?(nil, _b), do: true
  defp hosts_cover?(_a, nil), do: false

  defp hosts_cover?(a, b) do
    String.downcase(a) == String.downcase(b) or (exact_host?(b) and host_matches?(a, b))
  end

  defp exact_host?(host), do: host =~ ~r/^[A-Za-z0-9.-]+$/

  defp host_matches?(pattern, host) do
    HostPattern.match?(pattern, String.downcase(host), nil)
  rescue
    error ->
      Logger.warning("Lint: host pattern #{inspect(pattern)} failed: #{inspect(error)}")
      false
  end

  defp row_covers?(a, b) do
    a == b or prefix_covers?(a, b)
  end

  defp prefix_covers?(%{"type" => type, "operator" => "starts_with"} = a, %{"type" => type} = b)
       when type in @prefix_types do
    Map.get(b, "operator", "equals") in ["equals", "starts_with"] and
      Map.drop(a, ["operator", "pattern", "value"]) ==
        Map.drop(b, ["operator", "pattern", "value"]) and
      String.starts_with?(Conditions.host_pattern(b), Conditions.host_pattern(a))
  end

  defp prefix_covers?(_a, _b), do: false

  # A test's enabled condition rows, compared without their editing keys.
  defp enabled_rows(test) do
    for {row, _index} <- Explore.condition_rows(test), enabled_row?(row) do
      row
      |> Map.drop(["_key", "_eid", "enabled", "id"])
      |> Map.put_new("operator", "equals")
    end
  end

  defp enabled_row?(row), do: Map.get(row, "enabled", true) != false

  # Why a row matches nothing, or nil.
  defp inert(%{"type" => type} = row) when type in ["path", "url", "host"] do
    if Conditions.host_pattern(row) == "", do: "has no pattern"
  end

  defp inert(%{"type" => "method"} = row) do
    unless is_binary(row["value"]) and row["value"] != "", do: "has no value"
  end

  defp inert(%{"type" => "header"} = row),
    do: if(is_nil(Explore.field_of(row, :header)), do: "names no header")

  defp inert(%{"type" => "query"} = row),
    do: if(is_nil(Explore.field_of(row, :query)), do: "names no query parameter")

  defp inert(%{"type" => type}) when is_binary(type), do: nil
  defp inert(_row), do: "has no type"

  # ── what the checks read ──────────────────────────────────────────────

  @doc """
  The variable keys of `tenant_id`, `%{global, by_environment}`, and the
  ids of its environments, read as `actor`.
  """
  @spec names(String.t(), term()) :: {:ok, map(), MapSet.t()} | {:error, String.t()}
  def names(tenant_id, actor) do
    with {:ok, variables} <-
           read(Variable, [:id, :key, :is_global, :environment_id], tenant_id, actor),
         {:ok, environments} <- read(Environment, [:id], tenant_id, actor) do
      global = for v <- variables, v.is_global, into: MapSet.new(), do: v.key

      by_environment =
        variables
        |> Enum.reject(& &1.is_global)
        |> Enum.group_by(&to_string(&1.environment_id), & &1.key)
        |> Map.new(fn {id, keys} -> {id, MapSet.new(keys)} end)

      {:ok, %{global: global, by_environment: by_environment},
       MapSet.new(environments, &to_string(&1.id))}
    end
  end

  defp read(resource, fields, tenant_id, actor) do
    resource
    |> Ash.Query.select(fields)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, rows} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error("Lint: reading #{inspect(resource)} failed: #{inspect(error)}")
        {:error, "Could not read the tenant's variables and environments"}
    end
  end

  @doc """
  The executions per test of `tenant_id` in the last `days` days, read from
  `test_executions` by the time-ordered id. `{:ok, %{days, since, counts}}`
  with `counts` nil when the tenant has none in the window.
  """
  @spec traffic(String.t(), pos_integer()) :: {:ok, map()} | {:error, String.t()}
  def traffic(tenant_id, days) do
    since = DateTime.add(DateTime.utc_now(), -days, :day)
    floor = UUIDv7.from_datetime(since)

    query =
      from e in "test_executions",
        where: e.tenant_id == type(^tenant_id, :binary_id) and e.id >= type(^floor, :binary_id),
        group_by: e.test_id,
        select: {e.test_id, count()}

    counts =
      case Repo.all(query) do
        [] -> nil
        rows -> Map.new(rows, fn {id, count} -> {Ecto.UUID.load!(id), count} end)
      end

    {:ok, %{days: days, since: since, counts: counts}}
  rescue
    error ->
      Logger.error("Lint: reading the test executions failed: #{Exception.message(error)}")
      {:error, "The test executions could not be read"}
  end
end
