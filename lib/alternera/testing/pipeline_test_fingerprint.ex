defmodule Alternera.Testing.PipelineTestFingerprint do
  @moduledoc """
  What a pipeline test does, as one short text: two tests with the same
  fingerprint send the same request into the same answers and check the
  same things. A person's word that a test is right is kept with it
  (`Intakes.TestAgreements`), so a test changed afterwards is noticed.

  It covers the request (`input`), the expectations, what comparisons
  ignore, the store before the run, every frozen answer (the stubs), and
  whether the test is enabled. It leaves out what changes nothing about
  what is proven: the name, the labels, whose test it is (a draft's test
  that becomes the pipeline's keeps its fingerprint), how stale answers are
  looked for, and when anything was saved. The editing id of a check does
  not count either.

  ## A step that is renamed

  An answer and a check name their step, so the fingerprint changes when the
  step is renamed. Where the rename is carried through the tests
  (`PipelineTests.rename_steps/4`), the test keeps the fingerprints it had
  (`renamed`, `%{"now" => fingerprint, "before" => [fingerprint]}`), and
  `same?/2` takes them for the one it has now. They count only while
  `"now"` is still the test's fingerprint: any later change ends them.
  """

  alias Alternera.Testing.PipelineTest

  @answer [
    :kind,
    :pipeline_id,
    :step_id,
    :ordinal,
    :method,
    :url,
    :status_code,
    :response_headers,
    :response_text_body,
    :response_binary_body,
    :response_body_file_path,
    :response_content_type,
    :response_content_encoding,
    :response_is_truncated
  ]

  @doc "The fingerprint of a test read with its stubs."
  @spec of(PipelineTest.t()) :: String.t()
  def of(%PipelineTest{stubs: stubs} = test) when is_list(stubs) do
    digest(%{
      "enabled" => test.enabled,
      "input" => test.input,
      "expectations" => group(plain(test.expectations)),
      "ignored" => test.ignored_diff_patterns || %{},
      "store" => test.store_seed || [],
      "answers" => stubs |> Enum.map(&answer/1) |> Enum.sort()
    })
  end

  @doc "Whether `held`, a fingerprint kept earlier, is of what the test (with its stubs) does now."
  @spec same?(PipelineTest.t(), String.t() | nil) :: boolean()
  def same?(%PipelineTest{} = test, held), do: held != nil and held in all(test)

  @doc "The fingerprint of the test now, first, and those it had before its steps were renamed."
  @spec all(PipelineTest.t()) :: [String.t()]
  def all(%PipelineTest{} = test) do
    now = of(test)

    case test.renamed do
      %{"now" => ^now, "before" => before} -> [now | before]
      _changed_since -> [now]
    end
  end

  @doc "`renamed` of a test that had the fingerprints `before` and is `test` after a rename."
  @spec renamed(PipelineTest.t(), [String.t()]) :: map()
  def renamed(%PipelineTest{} = test, before) do
    now = of(test)
    %{"now" => now, "before" => before |> Enum.uniq() |> List.delete(now) |> Enum.take(50)}
  end

  @doc "A fingerprint of any plain value, whatever order its maps are in."
  @spec digest(term()) :: String.t()
  def digest(value) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary(plain(value), [:deterministic, minor_version: 2]))
    |> Base.url_encode64(padding: false)
  end

  defp answer(stub), do: Enum.map(@answer, &plain(Map.get(stub, &1)))

  # A group of checks without the editing ids of the groups and the checks; an
  # `id` inside what a check expects (a schema, a JSON value) is part of it.
  defp group(%{} = group) do
    group
    |> Map.delete("id")
    |> Map.replace_lazy("assertions", &each(&1, fn check -> Map.delete(check, "id") end))
    |> Map.replace_lazy("groups", &each(&1, fn inner -> group(inner) end))
  end

  defp group(other), do: other

  defp each(list, fun) when is_list(list),
    do: Enum.map(list, &if(is_map(&1), do: fun.(&1), else: &1))

  defp each(other, _fun), do: other

  # As the database gives it back: string keys, atoms as text.
  defp plain(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), plain(value)} end)

  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(value) when value in [nil, true, false], do: value
  defp plain(value) when is_atom(value), do: Atom.to_string(value)
  defp plain(value), do: value
end
