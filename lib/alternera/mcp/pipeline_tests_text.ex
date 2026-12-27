defmodule Alternera.Mcp.PipelineTestsText do
  @moduledoc """
  A pipeline's tests as YAML text beside its own text, for
  `check_pipeline_text` and `save_pipeline_text` (`Mcp.PipelineTextTools`):
  the check that a change does what was asked, run before the save.

  A test says, in the form of the pipeline test editor's Text layout
  (`Testing.PipelineTestText`), what a request is, what the upstream (and
  each call) answers, and what must then be true (`expectations`). The
  text is a list of such tests, each item starting with `- `; a single
  test may come as a map, and a list under a `tests:` key is read as the
  list.

    * `read/1` reads the text, each problem on its line: what
      `PipelineTestText.parse/1` refuses, a test without a name or without
      an expectation, an assertion of a type the evaluator does not know
      (`PipelineTestApi.assertion_types/0`), a header assertion without
      `header_name`, an assertion without an `operator`, a value shown
      as `**********`, which would save the mask, and a token in a regex.
      A test may name a recorded exchange on an `exchange: <id>` line of
      its own: the request and the recorded answers are then the
      exchange's (`PipelineTestApi.exchange_test/2`), and the test writes
      only what must be true.
    * `resolve/4` puts the value back for each token (`MaskToken`) the
      tests hold: a masked value is shown as `masked:` and eight hex
      digits, and written back it stands for that value. A token resolves
      only against the values of the pipeline's stored tests and of the
      exchanges the tests name; any other is refused on its line.
    * `drafts/4` turns each test read into a draft over the pipeline's
      stored test of the same name, or over a new test of the pipeline
      (`PipelineTestDraft.new/1`), or over its exchange's test when it names
      one. A field the text leaves out keeps the
      stored test's (or the new test's) value, so a test is changed by
      writing its name and the fields that change.
    * `run/4` runs those drafts, and every other enabled stored test of the
      pipeline, on the tenant's pipelines with the unsaved one in place of
      its stored version (`PipelineTestApi.run_unsaved/3`). Nothing is
      stored.
    * `save/4` saves the drafts after the pipeline (`PipelineTestDraft.save/5`).
    * `render/2` writes the stored tests as such a list, for
      `get_pipeline_text`: name, request method and URL, expectations,
      the staleness setting when it is set (its own pipeline as `owner`),
      shown as the viewer may see them, a masked value as its token. The answers, headers and bodies are
      not shown and stay as stored when a test is written back without them.

  A new pipeline has no id while it is checked: its tests run on it under
  one made up for the run (`new_pipeline/2`), and the drafts' answers are
  moved to the saved pipeline's id before they are saved.
  """

  alias Alternera.Assistant.ContextOverrides
  alias Alternera.DataMasker
  alias Alternera.MaskingAccess
  alias Alternera.MaskToken
  alias Alternera.Pipelines.Conventions
  alias Alternera.Pipelines.Declarations
  alias Alternera.Pipelines.Explore
  alias Alternera.Pipelines.Private
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestApi
  alias Alternera.Testing.PipelineTestDraft
  alias Alternera.Testing.PipelineTests
  alias Alternera.Testing.PipelineTestText
  alias Alternera.YamlText

  @header_types ~w(request_header response_header)
  @step_types ~w(step_called step_outcome step_summary step_input step_output)
  @no_operator ~w(answered_by store_writes) ++ @step_types

  @pipeline_defaults %{
    enabled: true,
    priority: 100,
    private: false,
    conditions: [],
    before: [],
    implementation: [],
    after: [],
    on_error: [],
    parameters: [],
    context: []
  }

  @type test :: %{
          required(:name) => String.t(),
          required(:fields) => map(),
          required(:line) => pos_integer(),
          optional(:exchange_id) => String.t(),
          optional(:base) => map()
        }

  @template_name "what this test proves"

  @doc "The name `template/1` gives its test, which `read/1` refuses as it is."
  @spec template_name() :: String.t()
  def template_name, do: @template_name

  @doc """
  A test to fill in for a pipeline that has none, shaped from the
  pipeline's host, method and path condition: a request it takes, the
  upstream's answer and one expectation; for a private pipeline a call
  test, a value for each parameter and what the call returns. Its name is a placeholder
  `read/1` refuses, so that the template is not saved as it stands.

  When the pipeline's tenant has a rule for test names
  (`Pipelines.Conventions`), a comment line above the test names it, so
  the name the model writes in place of the placeholder can conform. The
  placeholder itself stays as it is, not the rule's example: an example
  copied as a name would be accepted, and name nothing the test proves.
  """
  @spec template(map()) :: String.t()
  def template(pipeline) do
    conditions = Map.get(pipeline, :conditions) || []
    method = condition(conditions, "method", "value") || "GET"
    path = example_path(condition(conditions, "path", "pattern"))
    host = example_host(Map.get(pipeline, :host_pattern))

    tenant_id = Map.get(pipeline, :tenant_id)

    # Unless the tenant turned its conventions line off (Assistant.ContextSwitch).
    rule =
      case ContextOverrides.enabled?(tenant_id, "conventions") &&
             Conventions.hint(tenant_id, [:test_name]) do
        hint when is_binary(hint) -> "# " <> hint <> "\n"
        _none -> ""
      end

    if Private.private?(pipeline),
      do: rule <> call_template(pipeline, host),
      else: rule <> request_template(method, host, path)
  end

  # A private pipeline's tests are call tests: what a caller passes it, and
  # what the call returns.
  defp call_template(pipeline, host) do
    parameters =
      pipeline
      |> Map.get(:parameters)
      |> Kernel.||([])
      |> Declarations.input_parameters()
      |> Enum.map(&(Map.get(&1, "name") || Map.get(&1, :name)))
      |> Enum.map_join(", ", &"#{&1}: example")

    """
    - name: #{@template_name}
      call: {parameters: {#{parameters}}}
      request: {method: GET, url: http://#{host}/}
      expectations:
        assertions:
          - {type: call_outcome, operator: equals, value: returned}
          - {type: call_result, operator: equals, value: '{"id":1}', normalize_json: true}
    """
  end

  defp request_template(method, host, path) do
    """
    - name: #{@template_name}
      request: {method: #{method}, url: http://#{host}#{path}}
      answers: [{kind: upstream, status_code: 200, response_body: '{"id":1}'}]
      expectations:
        assertions:
          - {type: status_code, operator: equals, value: 200}
          - {type: request_header, header_name: X-Example, operator: equals, value: changed}
    """
  end

  defp condition(conditions, type, field) do
    Enum.find_value(conditions, fn condition ->
      condition = Map.new(condition, fn {key, value} -> {to_string(key), value} end)
      if to_string(condition["type"]) == type, do: condition[field]
    end)
  end

  # A path the condition takes: a template's {name} as 1, a glob's * as x.
  defp example_path(pattern) when is_binary(pattern) and pattern != "" do
    path =
      pattern
      |> String.replace(~r/\{[^}]*\}/, "1")
      |> String.replace("*", "x")

    if String.starts_with?(path, "/"), do: path, else: "/" <> path
  end

  defp example_path(_pattern), do: "/"

  defp example_host(pattern) when is_binary(pattern) and pattern != "" do
    pattern |> String.split(",") |> hd() |> String.trim() |> String.replace("*", "www")
  end

  defp example_host(_pattern), do: "example.test"

  @doc """
  The tests of `text`, each `%{name, fields, line}` (`line` where it
  starts), or the reason it cannot be read, each problem on its line.
  """
  @spec read(String.t()) :: {:ok, [test()]} | {:error, String.t()}
  def read(text) when is_binary(text) do
    case items(text) do
      {:ok, []} ->
        {:error, "The tests are empty: give a list of tests, each starting with '- name: …'."}

      {:ok, items} ->
        items
        |> Enum.map(&read_item/1)
        |> collect()

      {:error, diagnostics} ->
        {:error, message(diagnostics)}
    end
  end

  defp collect(results) do
    case Enum.flat_map(results, fn
           {:ok, _test} -> []
           {:error, diagnostics} -> diagnostics
         end) do
      [] ->
        tests = for {:ok, test} <- results, do: test
        names = Enum.map(tests, &key(&1.name))

        case names -- Enum.uniq(names) do
          [] ->
            {:ok, tests}

          [twice | _] ->
            test = tests |> Enum.filter(&(key(&1.name) == twice)) |> List.last()
            {:error, message([YamlText.error(test.line, "Two tests are named #{test.name}.")])}
        end

      diagnostics ->
        {:error, message(diagnostics)}
    end
  end

  defp message(diagnostics) do
    "The tests do not read; nothing was run or saved.\n" <>
      Enum.map_join(Enum.sort_by(diagnostics, & &1.line), "\n", &"line #{&1.line}: #{&1.message}")
  end

  # The items of the list, each `{first line number, its text unindented}`.
  # Lines keep their numbers: an item's text has the same lines as the
  # list, so a problem found in it is placed by adding its first line.
  defp items(text) do
    numbered = text |> String.split("\n") |> Enum.with_index(1)
    numbered = under_tests_key(numbered)

    case Enum.filter(numbered, fn {line, _n} -> item_start?(line) end) do
      [] ->
        if Enum.all?(numbered, fn {line, _n} -> blank?(line) end),
          do: {:ok, []},
          else: {:ok, [{first_line(numbered), Enum.map(numbered, &elem(&1, 0))}]}

      [{_line, first} | _] ->
        stray =
          for {line, n} <- numbered, n < first, not blank?(line) do
            YamlText.error(n, "Each test of the list starts with '- ' at the start of a line.")
          end

        if stray == [], do: {:ok, chunks(numbered, first)}, else: {:error, stray}
    end
  end

  # `tests:` on a line of its own, the list below it: the list, the key's
  # line left blank so that every line keeps its number.
  defp under_tests_key(numbered) do
    case Enum.split_while(numbered, fn {line, _n} -> blank?(line) end) do
      {before, [{key, n} | after_key]} when key in ["tests:", "tests: "] ->
        indent =
          after_key
          |> Enum.reject(fn {line, _n} -> blank?(line) end)
          |> Enum.map(fn {line, _n} -> YamlText.indent(line) end)
          |> Enum.min(fn -> 0 end)

        before ++
          [{"", n} | Enum.map(after_key, fn {line, m} -> {drop_indent(line, indent), m} end)]

      _other ->
        numbered
    end
  end

  defp chunks(numbered, first) do
    numbered
    |> Enum.drop_while(fn {_line, n} -> n < first end)
    |> Enum.chunk_while(
      [],
      fn {line, _n} = row, acc ->
        if item_start?(line) and acc != [],
          do: {:cont, Enum.reverse(acc), [row]},
          else: {:cont, [row | acc]}
      end,
      fn
        [] -> {:cont, []}
        acc -> {:cont, Enum.reverse(acc), []}
      end
    )
    |> Enum.map(fn [{head, n} | rest] ->
      {n, [String.replace_prefix(head, "-", " ") | Enum.map(rest, &elem(&1, 0))]}
    end)
    |> Enum.map(fn {n, lines} -> {n, Enum.map(lines, &drop_indent(&1, 2))} end)
  end

  defp item_start?(line), do: line == "-" or String.starts_with?(line, "- ")

  defp blank?(line), do: String.trim(line) == "" or String.starts_with?(String.trim(line), "#")

  defp first_line(numbered),
    do: Enum.find_value(numbered, 1, fn {line, n} -> if not blank?(line), do: n end)

  defp drop_indent(line, count) do
    spaces = min(YamlText.indent(line), count)
    binary_part(line, spaces, byte_size(line) - spaces)
  end

  defp read_item({first, lines}) do
    {exchange_id, lines} = exchange_line(lines)
    # Blank lines before the item keep the lines in their place.
    text = String.duplicate("\n", first - 1) <> Enum.join(lines, "\n")

    with {:ok, fields} <- PipelineTestText.parse(text),
         [] <- problems(fields, text, first) do
      {:ok,
       %{name: String.trim(fields["name"]), fields: fields, line: first}
       |> then(&if(exchange_id, do: Map.put(&1, :exchange_id, exchange_id), else: &1))}
    else
      {:error, diagnostics} -> {:error, diagnostics}
      diagnostics when is_list(diagnostics) -> {:error, diagnostics}
    end
  end

  # `exchange: <id>` at the item's top level: the exchange the test is
  # drawn from, not a field of the test's own text, so its line is left
  # blank for the parse.
  defp exchange_line(lines) do
    {lines, found} =
      Enum.map_reduce(lines, nil, fn line, found ->
        case Regex.run(~r/^exchange:\s*["']?([0-9a-fA-F-]{36})["']?\s*$/, line) do
          [_line, id] when is_nil(found) -> {"", id}
          _other -> {line, found}
        end
      end)

    {found, lines}
  end

  defp problems(fields, text, first) do
    at = fn key -> YamlText.key_line(text, key) || first end

    name =
      cond do
        not is_binary(fields["name"]) or String.trim(fields["name"]) == "" ->
          [YamlText.error(first, "A test needs a name: what it proves, in a few words.")]

        String.trim(fields["name"]) == template_name() ->
          [
            YamlText.error(
              first,
              "This is the template's name: name the test for what it proves, and make its " <>
                "expectations say that."
            )
          ]

        true ->
          []
      end

    masked =
      if String.contains?(text, DataMasker.mask_value()),
        do: [
          YamlText.error(
            YamlText.line_of(text, &String.contains?(&1, DataMasker.mask_value())) || first,
            "A value shown as #{DataMasker.mask_value()} cannot be saved back: leave the " <>
              "field out to keep it."
          )
        ],
        else: []

    name ++ masked ++ assertion_problems(fields["expectations"], text, at.("expectations"))
  end

  defp assertion_problems(nil, _text, _line), do: []

  defp assertion_problems(group, text, line) do
    case assertions(group) do
      [] ->
        [
          YamlText.error(
            line,
            "expectations hold no assertion: say what must be true, such as " <>
              "{type: request_header, header_name: X-Env, operator: equals, value: staging}."
          )
        ]

      rows ->
        Enum.flat_map(rows, &assertion_problem(&1, text, line))
    end
  end

  defp assertions(%{} = group) do
    List.wrap(group["assertions"]) ++ Enum.flat_map(List.wrap(group["groups"]), &assertions/1)
  end

  defp assertions(_other), do: []

  defp assertion_problem(row, text, line) do
    type = row["type"]

    at =
      YamlText.line_of(text, &String.contains?(&1, "type: #{type}")) ||
        line

    case type_problem(type, row) || operator_problem(type, row) do
      nil -> []
      message -> [YamlText.error(at, message)]
    end
  end

  # What the type asks of the row: a type the evaluator knows, and the
  # header or step it names.
  defp type_problem(type, row) do
    cond do
      type not in PipelineTestApi.assertion_types() ->
        "Unknown assertion type #{inspect(type)}. Types: " <>
          Enum.join(Enum.sort(PipelineTestApi.assertion_types()), ", ") <> "."

      type in @header_types and not is_binary(row["header_name"]) ->
        "A #{type} assertion names its header in header_name."

      type in @step_types and not is_binary(row["step_id"]) ->
        "A #{type} assertion names its step in step_id."

      true ->
        nil
    end
  end

  # An operator where the type takes one, one it has, and no token in a
  # regex.
  defp operator_problem(type, %{"operator" => operator} = row) when is_binary(operator) do
    operators = PipelineTestApi.assertion_operators(type) || []

    cond do
      operator == "matches_regex" and MaskToken.token?(row["value"]) ->
        "A masked value's token cannot be part of a regex: use equals or not_equals with " <>
          "the token alone."

      operator not in operators ->
        "A #{type} assertion has no operator #{operator}: it takes " <>
          Enum.join(operators, ", ") <> "."

      true ->
        nil
    end
  end

  defp operator_problem(type, _row) when type in @no_operator, do: nil

  defp operator_problem(type, _row),
    do: "A #{type} assertion needs an operator, such as equals, contains, exists or not_exists."

  @doc """
  The tests read (`read/1`) with each token (`MaskToken`) their fields hold
  replaced by its value, and each test that names an exchange with its
  exchange's draft under `:base`: `{:ok, tests}`, or why not, the problem
  on its line of `text`. A token resolves against the values of `stored`
  (the pipeline's tests) and of the exchanges the tests name that the
  caller sees masked, and against nothing else. `also` are tests the caller
  was shown beside `stored` (the pipeline's own, beside a request's).
  """
  @spec resolve([test()], String.t() | nil, [PipelineTest.t()], map(), [PipelineTest.t()]) ::
          {:ok, [test()]} | {:error, String.t()}
  def resolve(tests, text, stored, context, also \\ [])
  def resolve([], _text, _stored, _context, _also), do: {:ok, []}

  def resolve(tests, text, stored, context, also) do
    with :ok <- conventions(tests, stored, context.tenant),
         {:ok, tests} <- with_exchanges(tests, context) do
      scope =
        context
        |> Map.get(:actor)
        |> MaskingAccess.scope(context.tenant)
        |> DataMasker.tokenized(context.tenant)

      known =
        Enum.flat_map(stored ++ also, &PipelineTests.hidden_values(&1, scope)) ++
          Enum.flat_map(tests, &Map.get(&1, :hidden, []))

      dictionary = MaskToken.dictionary(context.tenant, known)

      tests
      |> Enum.map(fn test ->
        case MaskToken.resolve(test.fields, dictionary) do
          {:ok, fields} -> {:ok, test |> Map.put(:fields, fields) |> Map.delete(:hidden)}
          {:error, unknown} -> {:error, Enum.map(unknown, &unknown_token(&1, text, test.line))}
        end
      end)
      |> collect_resolved()
    end
  end

  # The tenant's refusing rules on test names (`Pipelines.Conventions`),
  # for each test this text adds: a test written under a stored test's name
  # keeps its name. Each on the test's first line, where its name is.
  defp conventions(tests, stored, tenant_id) do
    case for(
           test <- new_tests(tests, stored),
           {:refuse, message} <- Conventions.check(:test_name, test.name, tenant_id),
           do: YamlText.error(test.line, "Test #{test.name}: #{message}")
         ) do
      [] ->
        :ok

      diagnostics ->
        {:error,
         "A test name breaks a rule of this tenant; nothing was run or saved.\n" <>
           Enum.map_join(diagnostics, "\n", &"line #{&1.line}: #{&1.message}")}
    end
  end

  @doc """
  The tenant's warning rules on the names of the tests in `tests` that are
  not in `stored`, as warnings of a check or a save (`Pipelines.Conventions`).
  """
  @spec name_warnings([test()], [PipelineTest.t()], String.t() | nil) :: [String.t()]
  def name_warnings(tests, stored, tenant_id) do
    for test <- new_tests(tests, stored),
        {:warn, message} <- Conventions.check(:test_name, test.name, tenant_id),
        do: "Test #{test.name}: #{message}"
  end

  defp new_tests(tests, stored) do
    names = MapSet.new(stored, &key(&1.name))
    Enum.reject(tests, &MapSet.member?(names, key(&1.name)))
  end

  defp with_exchanges(tests, context) do
    Enum.reduce_while(tests, {:ok, []}, fn test, {:ok, acc} ->
      case Map.get(test, :exchange_id) do
        nil ->
          {:cont, {:ok, acc ++ [test]}}

        id ->
          case PipelineTestApi.exchange_test(id, context) do
            {:ok, %{draft: draft, hidden: hidden}} ->
              {:cont, {:ok, acc ++ [Map.merge(test, %{base: draft, hidden: hidden})]}}

            {:error, error} ->
              {:halt, {:error, exchange_error(test, id, error)}}
          end
      end
    end)
  end

  defp exchange_error(test, id, %{__exception__: true} = error),
    do:
      "Test #{test.name} cannot be drawn from exchange #{id}: #{Exception.message(error)}; " <>
        "nothing was run or saved."

  defp exchange_error(test, id, error),
    do:
      "Test #{test.name} cannot be drawn from exchange #{id}: #{inspect(error)}; " <>
        "nothing was run or saved."

  defp unknown_token(token, text, first) do
    line = (is_binary(text) && YamlText.line_of(text, &String.contains?(&1, token))) || first

    YamlText.error(
      line,
      "#{token} is not a masked value of this pipeline's tests or of their exchanges: " <>
        "write the value itself, or leave the field out to keep the stored one."
    )
  end

  defp collect_resolved(results) do
    case Enum.flat_map(results, fn
           {:ok, _test} -> []
           {:error, diagnostics} -> diagnostics
         end) do
      [] -> {:ok, for({:ok, test} <- results, do: test)}
      diagnostics -> {:error, message(diagnostics)}
    end
  end

  @doc """
  The tests read (`read/1`) as drafts of the pipeline `owner` (stored form,
  `:id` set), each over the stored test of the same name in `stored` or a
  new test: `[{draft, original | nil}]`.
  """
  @spec drafts([test()], map(), [PipelineTest.t()]) :: [{map(), PipelineTest.t() | nil}]
  def drafts(tests, owner, stored) do
    by_name = Map.new(stored, &{key(&1.name), &1})

    for test <- tests do
      original = by_name[key(test.name)]

      base =
        cond do
          exchange = Map.get(test, :base) -> Map.put(exchange, "name", test.name)
          original -> PipelineTestDraft.from_test(original)
          true -> new_draft(owner)
        end

      {:ok, shown} = base |> PipelineTestText.render() |> PipelineTestText.parse()
      draft = PipelineTestText.merge(Map.merge(shown, test.fields), base)
      {Map.update(draft, "stubs", [], &owned(&1, owner)), original}
    end
  end

  # A call answer that names no pipeline, or names `owner` as an exported
  # test does, answers a step of the pipeline under test: the stored one,
  # or a new one under the id it runs with, which `save/4` moves to the
  # saved id. A new pipeline's text has no id to name otherwise. Where that
  # leaves two answers for one call (the draft's own for a Request step and
  # the text's), the later, the text's, is the one kept.
  defp owned(stubs, owner) do
    id = to_string(owner.id)

    stubs
    |> Enum.map(fn stub ->
      if to_string(stub["kind"]) == "call" and Map.get(stub, "pipeline_id") in [nil, "", "owner"],
        do: Map.put(stub, "pipeline_id", id),
        else: stub
    end)
    |> Enum.reverse()
    |> Enum.uniq_by(&call_key/1)
    |> Enum.reverse()
  end

  # Two answers to one call are one: the later (the text's) is kept. Any
  # other stub is its own, so each keeps a key no other has.
  defp call_key(stub) do
    if to_string(stub["kind"]) == "call",
      do: {:call, stub["pipeline_id"], stub["step_id"], stub["ordinal"] || 0},
      else: {:other, make_ref()}
  end

  # A new test's request goes to the pipeline's host; one it does not
  # name stays as the draft makes it.
  defp new_draft(owner), do: PipelineTestDraft.new(owner)

  @doc """
  A pipeline not saved yet, in the stored form a test run takes, from the
  `fields` its text holds: the defaults of a new pipeline under an id made
  up for the run.
  """
  @spec new_pipeline(map(), String.t()) :: map()
  def new_pipeline(fields, tenant_id) do
    @pipeline_defaults
    |> Map.merge(fields)
    |> Map.merge(%{id: Ash.UUID.generate(), tenant_id: tenant_id})
  end

  @doc """
  Runs `drafts` (`drafts/3`) of the pipeline `owner` (stored form), with
  `stored`, the pipeline's stored tests, those the drafts do not replace,
  on the tenant's pipelines with `owner` in place of its stored version.
  `{:ok, %{passed, results}}`: `passed` when every test passed. `base` is
  the pipelines to run among when they are not the saved ones (a request's
  drafts in place).
  """
  @spec run([{map(), PipelineTest.t() | nil}], map(), [PipelineTest.t()], map(), [map()] | nil) ::
          {:ok, %{passed: boolean(), results: [map()]}} | {:error, term()}
  def run(drafts, owner, stored, context, base \\ nil) do
    owner_id = to_string(owner.id)
    replaced = for {_draft, %PipelineTest{id: id}} <- drafts, do: id

    with {:ok, written} <- to_tests(drafts, owner_id) do
      others =
        for test <- stored,
            test.enabled,
            test.id not in replaced,
            do: test

      pipelines = with_unsaved(context.tenant, [owner], [], base)

      with {:ok, mine} <- PipelineTestApi.run_unsaved(written, pipelines, context),
           {:ok, theirs} <- PipelineTestApi.run_unsaved(others, pipelines, context) do
        results =
          Enum.map(mine, &Map.put(&1, :test, "yours")) ++
            Enum.map(theirs, &Map.put(&1, :test, "stored"))

        {:ok, %{passed: Enum.all?(results, &(&1.outcome == :passed)), results: results}}
      end
    end
  end

  @doc """
  Runs the enabled tests of every pipeline that calls `owner` (stored
  form, the unsaved text over it), directly or through others
  (`Pipelines.Explore.call_graph/1`, so a Script's `pipeline.call` counts),
  on the tenant's pipelines with `owner` in place of its stored version.
  `check_pipeline_text` runs its own tests too, and the change of a
  helper shows only in its callers' tests (the assistant eval's review
  of a helper that renamed the header its caller's test asserts).

  `{:ok, nil}` when nothing calls `owner`; else `{:ok, %{passed, callers,
  results}}`, `callers` the names, each result with its `pipeline`.
  """
  @spec run_callers(map(), map(), [map()] | nil) :: {:ok, map() | nil} | {:error, term()}
  def run_callers(owner, context, base \\ nil) do
    owner_id = to_string(owner.id)
    pipelines = with_unsaved(context.tenant, [owner], [], base)

    case pipelines |> Explore.call_graph() |> Explore.all_callers(owner_id) do
      [] ->
        {:ok, nil}

      caller_ids ->
        with {:ok, run} <- run_tests_of(caller_ids, pipelines, context) do
          names = Map.new(pipelines, &{to_string(&1.id), &1.name})
          {:ok, Map.put(run, :callers, Enum.map(caller_ids, &names[&1]))}
        end
    end
  end

  @doc """
  The tenant's pipelines as the tests run them
  (`PipelineTests.tenant_pipelines/1`), with each of `unsaved` (stored
  form, an unsaved text over it) in place of its stored version, a new
  one added, and the pipelines whose ids are `removed` left out. `base`
  takes the place of the tenant's saved pipelines when given.
  """
  @spec with_unsaved(String.t(), [map()], [String.t()], [map()] | nil) :: [map()]
  def with_unsaved(tenant_id, unsaved, removed \\ [], base \\ nil) do
    ids = MapSet.new(unsaved, &to_string(&1.id)) |> MapSet.union(MapSet.new(removed))

    (base || PipelineTests.tenant_pipelines(tenant_id))
    |> Enum.reject(&MapSet.member?(ids, to_string(&1.id)))
    |> Kernel.++(unsaved)
  end

  @doc """
  Runs the enabled tests of the pipelines `pipeline_ids` on `pipelines`
  (`with_unsaved/2`): `{:ok, %{passed, results}}`, each result with its
  `pipeline` (name) and `pipeline_id`, or the read's error. `adjust`
  changes each test before it runs (a step rename's mocks).
  """
  @spec run_tests_of([String.t()], [map()], map(), (map() -> map())) ::
          {:ok, map()} | {:error, term()}
  def run_tests_of(pipeline_ids, pipelines, context, adjust \\ & &1) do
    names = Map.new(pipelines, &{to_string(&1.id), &1.name})

    with {:ok, tests} <- tests_of(pipeline_ids, context),
         tests = Enum.map(tests, fn {id, test} -> {id, adjust.(test)} end),
         {:ok, results} <-
           PipelineTestApi.run_unsaved(Enum.map(tests, &elem(&1, 1)), pipelines, context) do
      results =
        tests
        |> Enum.zip(results)
        |> Enum.map(fn {{pipeline_id, _test}, result} ->
          Map.merge(result, %{pipeline: names[pipeline_id], pipeline_id: pipeline_id})
        end)

      {:ok, %{passed: Enum.all?(results, &(&1.outcome == :passed)), results: results}}
    end
  end

  defp tests_of(pipeline_ids, context) do
    Enum.reduce_while(pipeline_ids, {:ok, []}, fn id, {:ok, acc} ->
      case PipelineTestApi.pipeline_tests(id, context) do
        {:ok, tests} -> {:cont, {:ok, acc ++ for(test <- tests, test.enabled, do: {id, test})}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp to_tests(drafts, owner_id) do
    Enum.reduce_while(drafts, {:ok, []}, fn {draft, original}, {:ok, acc} ->
      case PipelineTestDraft.to_test(draft, owner_id, original) do
        {:ok, test} ->
          {:cont, {:ok, acc ++ [test]}}

        {:error, message} ->
          {:halt, {:error, "Test #{draft["name"]} cannot run: #{message}"}}
      end
    end)
  end

  @doc """
  Saves `drafts` as tests of the saved pipeline `pipeline_id`; the answers
  that named `run_id` (the id a new pipeline ran under) name the saved
  one. Each result is `%{name, saved: true, id}` or `%{name, saved: false,
  error}`. A new test belongs to the request draft `request_draft_id` when
  one is given.
  """
  @spec save(
          [{map(), PipelineTest.t() | nil}],
          String.t(),
          String.t() | nil,
          map(),
          String.t() | nil
        ) :: [map()]
  def save(drafts, pipeline_id, run_id, context, request_draft_id \\ nil) do
    for {draft, original} <- drafts do
      draft =
        Map.update(
          draft,
          "stubs",
          [],
          &Enum.map(&1, fn stub -> moved(stub, run_id, pipeline_id) end)
        )

      case PipelineTestDraft.save(
             draft,
             pipeline_id,
             original,
             context.actor,
             context.tenant,
             request_draft_id
           ) do
        {:ok, test} -> %{name: test.name, saved: true, id: test.id}
        {:error, message} -> %{name: draft["name"], saved: false, error: message}
      end
    end
  end

  defp moved(%{"pipeline_id" => id} = stub, run_id, pipeline_id)
       when is_binary(run_id) and id == run_id,
       do: Map.put(stub, "pipeline_id", to_string(pipeline_id))

  defp moved(stub, _run_id, _pipeline_id), do: stub

  @doc """
  `tests`, a pipeline's stored tests, as a list `read/1` reads back: name,
  request method and URL, expectations, as the viewer may see them, and
  `staleness` when set.
  Nil when there are none.
  """
  @spec render([PipelineTest.t()], map()) :: String.t() | nil
  def render([], _context), do: nil

  def render(tests, context) do
    scope =
      context
      |> Map.get(:actor)
      |> MaskingAccess.scope(context.tenant)
      |> DataMasker.tokenized(context.tenant)

    items =
      Enum.map_join(tests, "", fn test ->
        shown = PipelineTests.shown_test(test, context.tenant, scope)
        input = shown["input"] || %{}

        %{
          "name" => test.name,
          "enabled" => test.enabled,
          "input" =>
            %{"method" => input["method"], "url" => input["url"]}
            |> Map.merge(shown_call(input)),
          "expectations" => shown["expectations"],
          # Written only when set (`render/1` leaves an empty map out).
          "staleness" => shown["staleness"]
        }
        |> PipelineTestText.render()
        |> String.trim_trailing("\n")
        |> String.split("\n")
        |> Enum.with_index()
        |> Enum.map_join(fn
          {line, 0} -> "- " <> line <> "\n"
          {line, _n} -> "  " <> line <> "\n"
        end)
      end)

    "# A field left out of a test keeps its stored value; answers, headers and bodies\n" <>
      "# are not shown here. masked:… stands for a value masked for you.\n" <> items
  end

  # A call test's parameters and context, as the draft holds them (rows).
  defp shown_call(%{"kind" => "call"} = input) do
    rows = fn values -> Enum.map(values || %{}, fn {name, value} -> [name, value] end) end
    %{"kind" => "call", "inputs" => rows.(input["inputs"]), "context" => rows.(input["context"])}
  end

  defp shown_call(_input), do: %{}

  defp key(name), do: name |> String.trim() |> String.downcase()
end
