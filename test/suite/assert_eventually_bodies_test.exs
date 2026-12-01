defmodule AlterneraProxy.Suite.AssertEventuallyBodiesTest do
  @moduledoc """
  Every function given to `assert_eventually` asserts.

  `assert_eventually/2` (`test/support/test_helpers.ex`) retries only while
  the function raises `ExUnit.AssertionError` or `MatchError`; whatever it
  returns counts as success. A body that is a bare condition,

      assert_eventually(fn -> recorded(trace_id) == [["reverse"]] end)

  returns `false` at once and the check passes without ever having held.
  The helper cannot catch that itself by failing on a `false` return:
  `refute x` returns `false` when it passes, so `fn -> refute x end` would
  fail. This test reads the suite's source instead, the bare and the
  module-qualified call alike, and fails on a call whose function

    * is not written out as `fn -> … end` (a capture such as `&ready?/0`, or
      a variable), since its body cannot be read here;
    * has no `assert`, `refute`, `flunk` or pattern match of its own: one
      inside a nested `fn` or `&` capture does not count, because
      `Enum.each([], fn r -> assert r.ok end)` never runs it; or
    * ends in a bare condition (a comparison, `in`, `not`/`!`, a literal
      boolean, or a call whose name ends in `?`), in any branch of an
      `if`/`unless`/`case`/`cond`/`with`, even after an earlier assertion:
      `fn -> assert is_list(rows); rows == [x] end` never checks `rows == [x]`.

  A body may still end in a value it returns once its assertions hold.
  """

  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  @assertions [
    :assert,
    :refute,
    :flunk,
    :assert_receive,
    :assert_received,
    :refute_receive,
    :refute_received,
    :assert_in_delta,
    :refute_in_delta,
    :assert_raise
  ]

  @comparisons [:==, :!=, :===, :!==, :<, :>, :<=, :>=, :=~, :in, :and, :or]

  test "every assert_eventually function asserts" do
    results =
      Path.wildcard(Path.join(@root, "test/**/*.{ex,exs}"))
      |> Enum.map(&scan_file/1)

    # A scan that read nothing would pass this test on no evidence at all.
    calls = results |> Enum.map(fn {count, _vacuous} -> count end) |> Enum.sum()
    assert calls > 100, "the scan found only #{calls} assert_eventually calls under test/"

    vacuous = Enum.flat_map(results, fn {_count, found} -> found end)

    assert vacuous == [], """
    #{length(vacuous)} assert_eventually call(s) check a condition without asserting it:

    #{Enum.map_join(vacuous, "\n", &"  #{&1}")}

    assert_eventually retries only on a raised assertion, so a bare `false`
    passes at once. Write the function out as `fn -> assert cond end`.
    """
  end

  test "the scan flags bare and trailing conditions, in either call form" do
    {count, flagged} =
      scan("""
      assert_eventually(fn -> count() == 1 end)
      TestHelpers.assert_eventually(fn -> not done?() end)
      AlterneraProxy.TestHelpers.assert_eventually(fn -> ready?() end, timeout: 10)
      assert_eventually(fn -> rows = q(); assert is_list(rows); rows == [1] end)
      assert_eventually(fn -> case q() do [] -> true; _ -> false end end)
      assert_eventually(fn -> assert r(); with {:ok, x} <- f() do x == 1 end end)
      assert_eventually(fn -> assert r(); with {:ok, x} <- f(), y = x do y else _ -> false end end)
      assert_eventually(fn -> assert r(); unless skip?(), do: count() == 1 end)
      assert_eventually(fn -> Enum.each(rows(), fn r -> assert r.ok end) end)
      assert_eventually(fn -> Enum.each(rows(), &assert(&1.ok)) end)
      assert_eventually(&ready?/0)
      TestHelpers.assert_eventually(check, timeout: 10)
      """)

    assert count == 12
    assert flagged == Enum.to_list(1..12)

    {count, passing} =
      scan("""
      assert_eventually(fn -> assert count() == 1 end)
      TestHelpers.assert_eventually(fn -> refute done?() end)
      assert_eventually(fn -> assert [row] = rows(); row end)
      assert_eventually(fn -> {:ok, value} = fetch(); value end)
      assert_eventually(fn -> assert {:ok, %{rows: [[id]]}} = q(); id && load(id) end)
      assert_eventually(fn -> case q() do [] -> :ok; [b] -> assert b == 1 end end)
      assert_eventually(fn -> with {:ok, x} <- f() do assert x == 1 end end)
      def assert_eventually(fun, opts) when is_function(fun, 0), do: run(fun, opts)
      """)

    assert {count, passing} == {7, []}
  end

  defp scan_file(path) do
    {:ok, ast} = path |> File.read!() |> Code.string_to_quoted(file: path)
    {count, lines} = scan_ast(ast)
    {count, Enum.map(lines, &"#{Path.relative_to(path, @root)}:#{&1}")}
  end

  defp scan(source), do: source |> Code.string_to_quoted!() |> scan_ast()

  # {calls seen, lines of the vacuous ones}.
  defp scan_ast(ast) do
    {_ast, {count, found}} =
      Macro.prewalk(ast, {0, []}, fn node, {count, found} = acc ->
        case eventually_call(node) do
          # A definition's head (the helper itself) is not a call.
          :definition ->
            {skip_head(node), acc}

          {:ok, line, fun} ->
            {node, {count + 1, if(vacuous?(fun), do: [line | found], else: found)}}

          :error ->
            {node, acc}
        end
      end)

    {count, Enum.reverse(found)}
  end

  defp eventually_call({kind, _, [_head | _]}) when kind in [:def, :defp], do: :definition
  # `assert_eventually(fun, …)` and `Mod.assert_eventually(fun, …)`.
  defp eventually_call({:assert_eventually, meta, [fun | _]}), do: {:ok, meta[:line], fun}

  defp eventually_call({{:., _, [_module, :assert_eventually]}, meta, [fun | _]}),
    do: {:ok, meta[:line], fun}

  defp eventually_call(_node), do: :error

  defp skip_head({kind, meta, [_head | rest]}), do: {kind, meta, [:head | rest]}

  defp vacuous?({:fn, _, [{:->, _, [[], body]}]}),
    do: not asserts?(body) or ends_in_condition?(body)

  # A capture or a variable: the body is out of sight.
  defp vacuous?(_fun), do: true

  defp asserts?(body) do
    {_ast, found?} =
      Macro.prewalk(body, false, fn
        # An assertion inside a nested function may never run.
        {kind, _, _}, acc when kind in [:fn, :&] -> {:nested, acc}
        {name, _, args} = node, _acc when name in @assertions and is_list(args) -> {node, true}
        # A match on a pattern (not a bare variable) raises MatchError.
        {:=, _, [{var, _, ctx}, _]} = node, acc when is_atom(var) and is_atom(ctx) -> {node, acc}
        {:=, _, [_pattern, _]} = node, _acc -> {node, true}
        node, acc -> {node, acc}
      end)

    found?
  end

  # Whether the value the function returns is a condition nobody checked.
  # Branching forms count if any branch ends in one.
  defp ends_in_condition?({:__block__, _, exprs}),
    do: exprs |> List.last() |> ends_in_condition?()

  defp ends_in_condition?({kind, _, [_condition, branches]}) when kind in [:if, :unless],
    do: branches |> Keyword.values() |> Enum.any?(&ends_in_condition?/1)

  defp ends_in_condition?({:case, _, [_subject, [do: clauses]]}),
    do: Enum.any?(clauses, &clause_ends_in_condition?/1)

  defp ends_in_condition?({:cond, _, [[do: clauses]]}),
    do: Enum.any?(clauses, &clause_ends_in_condition?/1)

  # `with a <- x, b <- y do body else clauses end`: any number of clauses,
  # then the keyword list.
  defp ends_in_condition?({:with, _, args}) when is_list(args) do
    blocks = List.last(args)

    ends_in_condition?(Keyword.get(blocks, :do)) or
      Enum.any?(Keyword.get(blocks, :else, []), &clause_ends_in_condition?/1)
  end

  defp ends_in_condition?({op, _, [_left, _right]}) when op in @comparisons, do: true
  defp ends_in_condition?({op, _, [_operand]}) when op in [:not, :!], do: true

  defp ends_in_condition?({{:., _, [_module, name]}, _, args}) when is_list(args),
    do: predicate?(name)

  defp ends_in_condition?({name, _, args}) when is_atom(name) and is_list(args),
    do: predicate?(name)

  defp ends_in_condition?(literal) when is_boolean(literal), do: true
  defp ends_in_condition?(_expr), do: false

  defp clause_ends_in_condition?({:->, _, [_patterns, body]}), do: ends_in_condition?(body)
  defp clause_ends_in_condition?(_clause), do: false

  defp predicate?(name) when is_atom(name),
    do: name |> Atom.to_string() |> String.ends_with?("?")

  defp predicate?(_name), do: false
end
