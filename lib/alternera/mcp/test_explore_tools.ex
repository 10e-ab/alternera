defmodule Alternera.Mcp.TestExploreTools do
  @moduledoc """
  Tools that read all of a tenant's mocks and spies at once, as `grep` and
  "find references" read a repository, instead of `get_test` one at a time:
  the tests' counterpart of the pipelines' explore tools.

    * `grep_tests`: a regex over every test's text, the YAML the test
      editor's Text layout shows (`Testing.Explore`), each hit with its
      line and field (`conditions[1]`).
    * `find_test_references`: the tests that name a host, a path, a header,
      a query parameter, a variable, an environment or a label; without a
      name, every name of the kind with its counts.
    * `lint_tests`: tests that can never match (shadowed, duplicates,
      inert rows), references to variables and environments that are gone,
      tests without conditions, and tests no request matched in `days`
      days (`Testing.Explore.Lint`), each with a severity and, where safe,
      a `fix` for `check_test_changes` / `save_test_changes`.

  They read the tests with the caller's actor and mask them as `get_test`
  does (`MaskingAccess`), so they show nothing `get_test` would not.
  `lint_tests` also reads the variables' keys (never their values), the
  environments' ids, and counts of the recorded executions per test.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  alias Alternera.Testing.Explore
  alias Alternera.Testing.Explore.Lint

  @max_limit 1_000

  json_api do
    type "test-exploration"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/tests/grep", :grep_tests
      route :get, "/tests/references", :find_test_references
      route :get, "/tests/lint", :lint_tests
    end
  end

  actions do
    action :grep_tests, :map do
      description """
      Search the text of every mock and spy for a regex.
      """

      argument :pattern, :string do
        description "A regex, matched per line"
        allow_nil? false
      end

      argument :literal, :boolean do
        description "true: pattern is plain text"
        default false
      end

      argument :case_sensitive, :boolean do
        description "true: match case"
        default false
      end

      argument :type, :string do
        description "Only mock or spy"
      end

      argument :enabled, :boolean do
        description "Only enabled (true) or disabled (false) tests"
      end

      argument :output, :string do
        description "matches (default), tests (hit count each) or count"
        default "matches"
      end

      argument :context, :integer do
        description "Lines around each hit, 0-5"
        default 0
        constraints min: 0, max: 5
      end

      argument :limit, :integer do
        description "Most hits returned (default 100)"
        default 100
        constraints min: 1, max: @max_limit
      end

      run fn input, context -> grep(input.arguments, context) end
    end

    action :find_test_references, :map do
      description """
      Find the mocks and spies that name something.
      """

      argument :kind, :string do
        description "host, path, header, query, variable, environment (its id) or label"
        allow_nil? false
      end

      argument :name, :string do
        description "The name (a host, a path such as /orders/1, …); omit for all"
      end

      argument :limit, :integer do
        description "Most places returned (default 200)"
        default 200
        constraints min: 1, max: @max_limit
      end

      run fn input, context -> references(input.arguments, context) end
    end

    action :lint_tests, :map do
      description """
      What looks wrong or unused across all mocks and spies.
      """

      argument :checks, {:array, :string} do
        description "Only these checks (default all)"
      end

      argument :test, :string do
        description "Only findings about this test (id or name)"
      end

      argument :days, :integer do
        description "The window no_traffic reads (default 30)"
        constraints min: 1, max: 365
      end

      run fn input, context -> lint(input.arguments, context) end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([:grep_tests, :find_test_references, :lint_tests]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end
  end

  # ── grep_tests ────────────────────────────────────────────────────────

  @doc false
  def grep(arguments, context) do
    with {:ok, output} <- output(arguments[:output]),
         {:ok, regex} <-
           Explore.compile(arguments.pattern,
             literal: arguments[:literal],
             case_sensitive: arguments[:case_sensitive]
           ),
         {:ok, tests} <- read(context),
         {:ok, tests} <- filter(tests, arguments) do
      found =
        tests
        |> Explore.documents(scope(context))
        |> Explore.search(regex,
          context: arguments[:context] || 0,
          limit: arguments[:limit] || 100
        )

      {:ok, found |> shape(output, length(tests)) |> with_hint(found, arguments)}
    end
  end

  defp output(nil), do: {:ok, "matches"}
  defp output(output) when output in ~w(matches tests count), do: {:ok, output}

  defp output(other),
    do: {:error, "output must be matches, tests or count, not #{inspect(other)}"}

  defp filter(tests, arguments) do
    with {:ok, tests} <- by_type(tests, arguments[:type]) do
      case arguments[:enabled] do
        nil -> {:ok, tests}
        enabled -> {:ok, Enum.filter(tests, &(&1.enabled == enabled))}
      end
    end
  end

  defp by_type(tests, blank) when blank in [nil, ""], do: {:ok, tests}

  defp by_type(tests, type) when type in ~w(mock spy probe),
    do: {:ok, Enum.filter(tests, &(to_string(&1.type) == type))}

  defp by_type(_tests, other), do: {:error, "type must be mock or spy, not #{inspect(other)}"}

  defp shape(found, "matches", searched), do: Map.put(found, :searched, searched)

  defp shape(found, "tests", searched),
    do: %{tests: found.tests, count: found.count, searched: searched, timed_out: found.timed_out}

  defp shape(found, "count", searched),
    do: %{
      count: found.count,
      tests: length(found.tests),
      searched: searched,
      timed_out: found.timed_out
    }

  # A model that escapes a regex's dot and asks for literal matching as well
  # searches for the backslash and finds nothing: say why.
  defp with_hint(result, %{count: 0}, %{literal: true, pattern: pattern}) do
    if pattern =~ ~r/\\[.\[\](){}*+?^$|\\]/,
      do:
        Map.put(
          result,
          :hint,
          "No hits. With literal: true the pattern is matched as written, backslashes " <>
            "included: drop the backslashes, or drop literal to match it as a regex."
        ),
      else: result
  end

  defp with_hint(result, _found, _arguments), do: result

  # ── find_test_references ──────────────────────────────────────────────

  @doc false
  def references(arguments, context) do
    with {:ok, tests} <- read(context) do
      Explore.references(tests, arguments.kind, arguments[:name], limit: arguments[:limit] || 200)
    end
  end

  # ── lint_tests ────────────────────────────────────────────────────────

  @doc false
  def lint(arguments, context) do
    checks = arguments[:checks]
    actor = Map.get(context, :actor)
    tenant = to_string(context.tenant)

    with :ok <- known_checks(checks),
         {:ok, tests} <- read(context),
         {:ok, only} <- only(tests, arguments[:test]),
         {:ok, names, environments} <- Lint.names(tenant, actor),
         {:ok, traffic} <- traffic(checks, tenant, arguments[:days] || 30) do
      findings =
        Lint.run(tests,
          checks: checks,
          test: only,
          names: names,
          environments: environments,
          traffic: traffic
        )

      {:ok,
       %{
         findings: findings,
         count: length(findings),
         by_check: Enum.frequencies_by(findings, & &1.check),
         checks: checks || Lint.checks()
       }
       |> traffic_note(checks, traffic)}
    end
  end

  defp traffic(checks, tenant, days) do
    if "no_traffic" in (checks || Lint.checks()),
      do: Lint.traffic(tenant, days),
      else: {:ok, nil}
  end

  defp traffic_note(result, checks, %{counts: nil, days: days}) do
    if "no_traffic" in (checks || Lint.checks()),
      do:
        Map.put(
          result,
          :note,
          "no_traffic did not run: no test execution is recorded in the last #{days} days"
        ),
      else: result
  end

  defp traffic_note(result, _checks, _traffic), do: result

  defp known_checks(nil), do: :ok

  defp known_checks(checks) do
    case checks -- Lint.checks() do
      [] -> :ok
      unknown -> {:error, "Unknown checks #{inspect(unknown)}: #{Enum.join(Lint.checks(), ", ")}"}
    end
  end

  defp only(_tests, blank) when blank in [nil, ""], do: {:ok, nil}

  defp only(tests, ref) do
    with {:ok, test} <- Explore.find_test(tests, ref), do: {:ok, to_string(test.id)}
  end

  # ── reading ───────────────────────────────────────────────────────────

  defp read(%{tenant: tenant} = context) when not is_nil(tenant),
    do: Explore.read_tests(to_string(tenant), Map.get(context, :actor))

  defp read(_context), do: {:error, "Tenant context required"}

  defp scope(context), do: Explore.scope(Map.get(context, :actor), to_string(context.tenant))
end
