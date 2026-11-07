defmodule AlterneraProxy.Pipelines.Conventions do
  @moduledoc """
  A tenant's conventions (`Pipelines.Convention`) as checks: what a value
  of a kind breaks, the line that tells a model the rules before it
  writes, and the cache that keeps them off the database.

  A rule applies to one kind of value:

    * `:pipeline_name`, `:pipeline_description`, `:step_id`, `:test_name`
      (a mock's, a spy's or a pipeline test's name) and `:variable_key`:
      the value itself;
    * `:pipeline_label`: the value of the pipeline's label `label_key`; a
      pipeline without that label breaks every rule on it;
    * `:pipeline_needs_test`: a new pipeline saved through the MCP tools
      without the tests that prove it (`needs_test/1`).

  `rule_kind` says what is asked of the value: `:pattern` (the regular
  expression must match the WHOLE value; compiled as `\\A(?:…)\\z`),
  `:required` (present and not blank) or `:one_of` (one of `values`).

  `check/3` answers `[]` or one `{severity, message}` per broken rule,
  `:refuse` before `:warn`, the message rendered as "<message> (for
  example <example>)". The callers decide what a severity does: a
  pipeline write turns a refusal into an error on the field and a
  warning into one of the write's warnings
  (`Changes.ValidateSections`); a test or a variable refuses, and reports
  a warning through the tool or the editor that saved it.

  ## The cache

  The tenant's enabled rules, compiled, are one entry of the settings
  cache's table (`SettingsCache.get_conventions/1`). A miss reads them
  from the database once and stores them; a write of a rule drops the
  entry on this node (`Convention`'s after-transaction hook), and the
  settings cache's full refresh drops every tenant's entry, which is how
  another node of a cluster sees a change: within
  `Settings.Defaults.settings_refresh_ms/0`.
  """

  require Logger
  require Ash.Query

  alias AlterneraProxy.Pipelines.Convention
  alias AlterneraProxy.RegexCache
  alias AlterneraProxy.SettingsCache

  @kinds [
    :pipeline_name,
    :step_id,
    :pipeline_label,
    :pipeline_description,
    :test_name,
    :variable_key,
    :pipeline_needs_test
  ]

  @max_pattern_bytes 200

  @typedoc "A rule as the checks read it."
  @type rule :: %{
          id: String.t() | nil,
          applies_to: atom(),
          rule_kind: :pattern | :required | :one_of,
          regex: Regex.t() | nil,
          values: [String.t()],
          label_key: String.t() | nil,
          severity: :refuse | :warn,
          message: String.t(),
          example: String.t() | nil
        }

  @type finding :: {:refuse | :warn, String.t()}

  @doc "The kinds of value a rule applies to."
  @spec kinds() :: [atom()]
  def kinds, do: @kinds

  @doc "The longest pattern a rule may hold, in bytes."
  @spec max_pattern_bytes() :: pos_integer()
  def max_pattern_bytes, do: @max_pattern_bytes

  @doc """
  `{:ok, regex}` for a rule's pattern, matched against the whole value, or
  `{:error, reason}`: longer than #{@max_pattern_bytes} bytes, a
  backreference (they can make a match take very long), or a pattern that
  does not compile.
  """
  @spec compile_pattern(String.t() | nil) :: {:ok, Regex.t()} | {:error, String.t()}
  def compile_pattern(source) when is_binary(source) do
    cond do
      String.trim(source) == "" ->
        {:error, "is empty"}

      byte_size(source) > @max_pattern_bytes ->
        {:error, "is longer than #{@max_pattern_bytes} bytes"}

      backreference?(source) ->
        {:error, "holds a backreference, which a convention may not use"}

      true ->
        case Regex.compile("\\A(?:" <> source <> ")\\z", "u") do
          {:ok, regex} -> {:ok, regex}
          {:error, {reason, at}} -> {:error, "does not compile: #{reason} at #{at}"}
        end
    end
  end

  def compile_pattern(_source), do: {:error, "is empty"}

  # A backreference is `\1`–`\9`, `\k<n>` / `\k'n'` / `\k{n}`,
  # `\g1` / `\g{n}` / `\g-1` / `\g+1` or `(?P=n)`, written after an even
  # run of backslashes (none counts), so `\\1`, a literal backslash then
  # `1`, is not one. This reads the source, not the compiled pattern: a form
  # it misses is still bounded by the length cap and `RegexCache`'s match
  # limit, under which a match that runs too long counts as no match.
  @backreference ~r/(?<!\\)(?:\\\\)*(?:\\(?:[1-9]|[kg][<{'0-9+-])|\(\?P=)/
  defp backreference?(source), do: Regex.match?(@backreference, source)

  @doc """
  A stored rule (a `Convention`, or a map with its fields) as the checks
  read it; nil for a pattern that no longer compiles, which is logged and
  left out.
  """
  @spec compile(map()) :: rule() | nil
  def compile(convention) do
    regex =
      if convention.rule_kind == :pattern do
        case compile_pattern(convention.rule) do
          {:ok, regex} ->
            regex

          {:error, reason} ->
            Logger.error(
              "Convention #{inspect(Map.get(convention, :id))} left out: its pattern #{reason}"
            )

            :invalid
        end
      end

    unless regex == :invalid do
      %{
        id: Map.get(convention, :id),
        applies_to: convention.applies_to,
        rule_kind: convention.rule_kind,
        regex: regex,
        values: Map.get(convention, :values) || [],
        label_key: Map.get(convention, :label_key),
        severity: convention.severity,
        message: convention.message,
        example: Map.get(convention, :example)
      }
    end
  end

  @doc """
  The tenant's enabled rules, compiled, in their order: from the settings
  cache, or read and cached on a miss. A read that fails is logged and
  checks nothing (a convention is the tenant's own rule, not a guard of
  the proxy, so an outage does not stop every save).
  """
  @spec for_tenant(String.t() | nil) :: [rule()]
  def for_tenant(nil), do: []

  def for_tenant(tenant_id) do
    case SettingsCache.get_conventions(tenant_id) do
      {:ok, rules} ->
        rules

      :miss ->
        case load(tenant_id) do
          {:ok, rules} ->
            SettingsCache.put_conventions(tenant_id, rules)
            rules

          {:error, error} ->
            Logger.error(
              "Could not read the conventions of tenant #{tenant_id}; nothing is checked " <>
                "against them: #{inspect(error)}"
            )

            []
        end
    end
  end

  @doc "Drops the tenant's cached rules on this node; the next check reads them again."
  @spec refresh(String.t() | nil) :: :ok
  def refresh(nil), do: :ok
  def refresh(tenant_id), do: SettingsCache.drop_conventions(tenant_id)

  @default_needs_test_message "A new pipeline is saved with the tests that prove it"

  @doc """
  The rules a new tenant starts with: a new pipeline saved through the MCP
  tools comes with its tests (`pipeline_needs_test`, refusing). A local
  model that had checked its tests saved the pipeline without them
  (research §18), so the rule is on until a tenant admin changes it. The
  migration that added conventions gave every existing tenant the same.
  """
  @spec default_rules() :: [map()]
  def default_rules do
    [
      %{
        applies_to: :pipeline_needs_test,
        rule_kind: :required,
        severity: :refuse,
        message: @default_needs_test_message
      }
    ]
  end

  @doc """
  Creates `default_rules/0` for a new tenant (`Accounts.Hooks.tenant_created/1`).
  A failure is logged and leaves the tenant without them; it does not undo
  the tenant.
  """
  @spec seed_defaults(String.t()) :: :ok
  def seed_defaults(tenant_id) do
    for rule <- default_rules() do
      rule
      |> Map.put(:tenant_id, tenant_id)
      |> Convention.create_convention(
        tenant: tenant_id,
        actor: AlterneraProxy.SystemActor.new(),
        authorize?: false
      )
      |> case do
        {:ok, _rule} ->
          :ok

        {:error, error} ->
          Logger.error(
            "Could not give tenant #{tenant_id} its default convention " <>
              "#{inspect(rule.applies_to)}: #{inspect(error)}"
          )
      end
    end

    :ok
  end

  defp load(tenant_id) do
    Convention
    |> Ash.Query.filter(enabled == true)
    |> Ash.Query.sort(position: :asc, inserted_at: :asc)
    |> Ash.read(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, conventions} -> {:ok, conventions |> Enum.map(&compile/1) |> Enum.reject(&is_nil/1)}
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  What `value` of `kind` breaks among the tenant's rules: `[]`, or one
  `{severity, message}` per broken rule, refusals first. For
  `:pipeline_label` the value is the pipeline's labels map.
  """
  @spec check(atom(), term(), String.t() | nil) :: [finding()]
  def check(kind, value, tenant_id), do: check_rules(for_tenant(tenant_id), kind, value)

  @doc "`check/3` against a list of rules instead of a tenant's."
  @spec check_rules([rule()], atom(), term()) :: [finding()]
  def check_rules(rules, kind, value) do
    rules
    |> Enum.filter(
      &(&1.applies_to == kind and kind != :pipeline_needs_test and broken?(&1, value))
    )
    |> Enum.sort_by(&if(&1.severity == :refuse, do: 0, else: 1))
    |> Enum.map(&{&1.severity, render(&1)})
  end

  @doc "Whether `value` breaks `rule`."
  @spec broken?(rule(), term()) :: boolean()
  def broken?(%{applies_to: :pipeline_label, label_key: key} = rule, labels) do
    case label(labels, key) do
      nil -> true
      value -> value_broken?(rule, value)
    end
  end

  def broken?(rule, value), do: value_broken?(rule, value)

  defp value_broken?(%{rule_kind: :required}, value), do: blank?(value)

  # A tenant's pattern on a value a client may have chosen: under
  # `RegexCache`'s match limit, where a match that runs past it is logged
  # and counts as no match, so the rule refuses rather than lets through.
  defp value_broken?(%{rule_kind: :pattern, regex: regex}, value),
    do: not RegexCache.match_compiled?(regex, text(value))

  defp value_broken?(%{rule_kind: :one_of, values: values}, value),
    do: text(value) not in values

  defp label(labels, key) when is_map(labels) and is_binary(key) do
    Enum.find_value(labels, fn {name, value} ->
      if to_string(name) == key and not blank?(value), do: text(value)
    end)
  end

  defp label(_labels, _key), do: nil

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: value
  defp text(value), do: to_string(value)

  defp blank?(value), do: String.trim(text(value)) == ""

  @doc """
  The tenant's rule that a new pipeline saved through the MCP tools needs
  its tests, as `{severity, message}`, or nil when it has none.
  """
  @spec needs_test(String.t() | nil) :: finding() | nil
  def needs_test(tenant_id) do
    tenant_id
    |> for_tenant()
    |> Enum.filter(&(&1.applies_to == :pipeline_needs_test))
    |> Enum.sort_by(&if(&1.severity == :refuse, do: 0, else: 1))
    |> case do
      [rule | _] -> {rule.severity, render(rule)}
      [] -> nil
    end
  end

  @doc ~S|A rule's message as a refusal says it: "<message> (for example <example>)".|
  @spec render(map()) :: String.t()
  def render(%{message: message, example: example}) when is_binary(example) and example != "",
    do: "#{String.trim_trailing(message, ".")} (for example #{example})"

  def render(%{message: message}), do: message

  @doc """
  One line naming the tenant's rules on `kinds`, for the result a model
  writes from (`get_pipeline_text`'s note), or nil when there are none:
  "Pipeline names here: <message>, for example <example>." A rule is named
  once, refusing or not: the line is so a first try can conform.
  """
  @spec hint(String.t() | nil, [atom()]) :: String.t() | nil
  def hint(tenant_id, kinds) do
    tenant_id
    |> for_tenant()
    |> hint_rules(kinds)
  end

  @doc "`hint/2` over a list of rules."
  @spec hint_rules([rule()], [atom()]) :: String.t() | nil
  def hint_rules(rules, kinds) do
    case Enum.filter(rules, &(&1.applies_to in kinds and &1.applies_to != :pipeline_needs_test)) do
      [] ->
        nil

      named ->
        Enum.map_join(named, " ", fn rule ->
          example =
            if rule.example in [nil, ""], do: "", else: ", for example #{rule.example}"

          "#{subject(rule)} here: #{String.trim_trailing(rule.message, ".")}#{example}."
        end)
    end
  end

  @doc "What a rule is about, as the hint and the UI name it."
  @spec subject(map()) :: String.t()
  def subject(%{applies_to: :pipeline_label, label_key: key}), do: "Pipeline label #{key}"
  def subject(%{applies_to: kind}), do: kind_label(kind)

  @doc "A kind of value as the UI names it."
  @spec kind_label(atom()) :: String.t()
  def kind_label(:pipeline_name), do: "Pipeline names"
  def kind_label(:step_id), do: "Step ids"
  def kind_label(:pipeline_label), do: "Pipeline labels"
  def kind_label(:pipeline_description), do: "Pipeline descriptions"
  def kind_label(:test_name), do: "Test names"
  def kind_label(:variable_key), do: "Variable keys"
  def kind_label(:pipeline_needs_test), do: "New pipelines"

  @doc """
  The example a `:test_name` pattern rule gives, to shape a placeholder
  name by; nil when the tenant has none.
  """
  @spec test_name_example(String.t() | nil) :: String.t() | nil
  def test_name_example(tenant_id) do
    Enum.find_value(for_tenant(tenant_id), fn rule ->
      if rule.applies_to == :test_name and rule.example not in [nil, ""], do: rule.example
    end)
  end

  @doc """
  A tool's result with the tenant's warning rules that `value` of `kind`
  breaks appended to its `warnings`; the result unchanged when it breaks
  none, or when `value` is nil (the write did not set it). A refusing
  rule never gets here: the write was refused.
  """
  @spec with_warnings(map(), atom(), term(), String.t() | nil) :: map()
  def with_warnings(result, _kind, nil, _tenant_id), do: result

  def with_warnings(result, kind, value, tenant_id) do
    case for({:warn, message} <- check(kind, value, tenant_id), do: message) do
      [] -> result
      warnings -> Map.update(result, :warnings, warnings, &(List.wrap(&1) ++ warnings))
    end
  end

  @doc """
  The findings of a write as strings for a tool result or a flash: each
  refusal or warning prefixed by what it is about.
  """
  @spec messages([finding()], String.t()) :: [String.t()]
  def messages(findings, about), do: Enum.map(findings, fn {_severity, m} -> "#{about}: #{m}" end)
end
