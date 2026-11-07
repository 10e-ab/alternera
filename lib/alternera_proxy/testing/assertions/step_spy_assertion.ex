defmodule AlterneraProxy.Testing.Assertions.StepSpyAssertion do
  @moduledoc """
  A test's spy on a step: what went into it (`step_input`) or came out of it
  (`step_output`) in a pipeline test's run, as `TestRun.Spy` kept it. A spy
  watches the run and changes nothing in it; a mock replaces a step.

  The row names the step (`pipeline_id`, `step_id`) and what to look at:
  `side` (`request` or `response`) and `part` (`method`, `url`, `status`,
  `header` with `header_name`, `json`, a key or field of a JSON body at
  `path`, or `body`, the whole body). Those but `body` check with `equals`,
  `contains`, `exists` or `matches` (a regular expression). `body` takes what
  a test's body assertion takes, through `RequestBodyAssertion`: its
  operators, `normalize_json`, `ignore_fields`, `path` and `schema`. A step
  runs in several phases: one of them holding is enough. A step that did not
  run fails and says why (`StepRuns.why_not_run/2`); one that holds no such
  part fails and says so.

  A result carries no `actual`: assertion results are stored, and what a step
  saw is not, nor masked there. The sidebar and the review show what was
  recorded beside the row, and the diff from it, to a viewer who may see it
  (`AssertionSuggestions.spy_mismatch/2`). Accepting a run renews an equality
  row that fails with what it saw there (`renewed/2`); `contains`, a pattern
  or a schema stay as a person wrote them.
  """

  @behaviour AlterneraProxy.Testing.Assertions.Assertion

  alias AlterneraProxy.RegexCache
  alias AlterneraProxy.Testing.Assertions.RequestBodyAssertion
  alias AlterneraProxy.Testing.Assertions.StepRuns

  @operators ["equals", "contains", "exists", "matches"]
  @body_operators RequestBodyAssertion.supported_operators()

  @doc "The operators a `part` checks with."
  @spec operators(String.t() | nil) :: [String.t()]
  def operators("body"), do: @body_operators
  def operators(_part), do: @operators

  @doc "The value a part holds in a spy's view, as text; nil when it has none."
  @spec read(map(), map()) :: String.t() | nil
  def read(view, %{"part" => "status"}), do: text(view[:status])
  def read(view, %{"part" => "method"}), do: text(view[:method])
  def read(view, %{"part" => "url"}), do: text(view[:url])

  def read(view, %{"part" => "header"} = config) do
    wanted = String.downcase(config["header_name"] || "")

    Enum.find_value(view[:headers] || %{}, fn {name, value} ->
      if String.downcase(to_string(name)) == wanted, do: text(value)
    end)
  end

  def read(view, %{"part" => "body"}), do: view[:body]
  def read(view, %{"part" => "json"} = config), do: json(view[:body], config["path"])
  def read(_view, _config), do: nil

  @doc "Whether the row states the whole value it expects: a run can stand in for it."
  @spec exact?(map()) :: boolean()
  def exact?(%{"part" => "body", "operator" => "json_path_equals"}), do: true
  def exact?(%{"operator" => "equals"}), do: true
  def exact?(_row), do: false

  @doc "The row's expected value, as text."
  @spec expected(map()) :: String.t()
  def expected(row), do: text(row["value"]) || ""

  @doc "The value in a spy's view that an exact row is compared with."
  @spec compared(map(), map()) :: String.t() | nil
  def compared(view, %{"part" => "body", "operator" => "json_path_equals"} = row),
    do: json(view[:body], row["path"])

  def compared(view, row), do: read(view, row)

  @doc "The row with what `response` saw, when it is exact and enabled and fails."
  @spec renewed(map(), map()) :: map()
  def renewed(row, response) do
    with true <- exact?(row) and row["enabled"] != false,
         {:error, _why} <- evaluate(row, nil, response),
         value when not is_nil(value) <-
           row |> views(response) |> Enum.find_value(&compared(&1, row)) do
      Map.put(row, "value", value)
    else
      _kept -> row
    end
  end

  defp json(nil, _path), do: nil
  defp json(_body, path) when path in [nil, ""], do: nil

  defp json(body, path) do
    with {:ok, decoded} <- Jason.decode(body),
         {:ok, value} when not is_nil(value) <- query(decoded, path) do
      text(value)
    else
      _no_such_value -> nil
    end
  end

  defp query(decoded, path) do
    Warpath.query(decoded, path)
  rescue
    _invalid -> :error
  end

  defp text(nil), do: nil
  defp text(value) when is_binary(value), do: value
  defp text(value) when is_number(value) or is_atom(value), do: to_string(value)
  defp text(value) when is_list(value) or is_map(value), do: encoded(value)
  defp text(value), do: inspect(value)

  defp encoded(value) do
    case Jason.encode(value) do
      {:ok, json} -> json
      {:error, _not_json} -> inspect(value)
    end
  end

  @impl true
  def evaluate(config, _request, response) do
    case StepRuns.entries(config, response) |> StepRuns.ran() do
      [] ->
        why = StepRuns.why_not_run(config, response)
        refused(config, "did not run (#{why}), so it has no #{word(config)}")

      _entries ->
        case views(config, response) do
          [] -> refused(config, "did not run on the #{config["side"]}")
          views -> judged(config, Enum.map(views, &read(&1, config)), views)
        end
    end
  end

  defp views(config, response) do
    for spy <- StepRuns.spies(config, response),
        to_string(spy.side) == config["side"],
        do: Map.get(spy, direction(config))
  end

  defp direction(%{"type" => "step_input"}), do: :input
  defp direction(_output), do: :output

  defp word(%{"type" => "step_input"}), do: "input"
  defp word(_output), do: "output"

  # The whole body goes through a test's own body assertion. Its results carry
  # the body, and a reason may quote it, so neither is passed on.
  defp judged(%{"part" => "body"} = config, _values, views) do
    operator = Map.get(config, "operator", "equals")

    if Enum.any?(views, &body_holds?(config, &1)) do
      {:ok, %{expected: text(config["value"]) || ""}}
    else
      refused(config, "#{what(config)} #{phrase(operator)}" <> cut(config, views))
    end
  end

  defp judged(config, values, views) do
    operator = Map.get(config, "operator", "equals")
    expected = to_string(config["value"] || "")

    case holding(operator, values, expected) do
      {:ok, true} ->
        {:ok, %{expected: expected}}

      {:ok, false} ->
        refused(config, words(config, operator, values, views))

      {:error, why} ->
        {:error, why}
    end
  end

  defp body_holds?(config, view) do
    match?({:ok, _holds}, RequestBodyAssertion.evaluate(config, %{body: view[:body]}, nil))
  end

  defp holding(operator, _values, _expected) when operator not in @operators,
    do: {:error, "Unknown operator: #{operator}"}

  defp holding("matches", values, expected) do
    case RegexCache.compile(expected) do
      {:ok, regex} ->
        {:ok, Enum.any?(values, &(is_binary(&1) and RegexCache.match_compiled?(regex, &1)))}

      {:error, _why} ->
        {:error, "#{inspect(expected)} is not a regular expression"}
    end
  end

  defp holding(operator, values, expected),
    do: {:ok, Enum.any?(values, &holds?(operator, &1, expected))}

  defp holds?("exists", value, _expected), do: not is_nil(value)
  defp holds?(_operator, nil, _expected), do: false
  defp holds?("equals", value, expected), do: value == expected
  defp holds?("contains", value, expected), do: String.contains?(value, expected)

  # In words, without the value: a reason is stored and shown to any viewer.
  defp words(config, operator, values, views) do
    if Enum.all?(values, &is_nil/1) do
      "#{what(config)} was not there" <> cut(config, views)
    else
      "#{what(config)} #{phrase(operator)}" <> cut(config, views)
    end
  end

  defp cut(%{"part" => part}, views) when part in ["body", "json"] do
    if Enum.any?(views, & &1[:truncated]), do: " (only the body's start was kept)", else: ""
  end

  defp cut(_config, _views), do: ""

  defp phrase("equals"), do: "did not equal the expected value"
  defp phrase("contains"), do: "did not contain the expected value"

  defp phrase(operator) when operator in ["matches", "matches_regex"],
    do: "did not match the pattern"

  defp phrase("exists"), do: "was not there"
  defp phrase("is_empty"), do: "was not empty"
  defp phrase("not_empty"), do: "was empty"
  defp phrase("json_path_equals"), do: "did not hold the expected value at the path"
  defp phrase("json_schema"), do: "did not match the schema"
  defp phrase(_operator), do: "did not hold"

  defp what(config) do
    "#{String.capitalize(word(config))} #{config["side"]} #{part(config)}"
  end

  defp part(%{"part" => "header"} = config), do: "header #{config["header_name"]}"

  defp part(%{"part" => "json", "path" => path}), do: "JSON body #{path}"
  defp part(config), do: to_string(config["part"])

  defp refused(config, why) do
    {:error, %{actual: nil, reason: "Step #{config["step_id"]}: #{why}"}}
  end

  @impl true
  def validate_config(%{"pipeline_id" => pipeline, "step_id" => step})
      when is_binary(pipeline) and is_binary(step),
      do: :ok

  def validate_config(_config), do: {:error, "pipeline_id and step_id are required"}

  @impl true
  def supported_operators, do: Enum.uniq(@operators ++ @body_operators)

  @impl true
  def type_label, do: "Spy"

  @impl true
  def type_description, do: "Checks what went into a step or came out of it"
end
