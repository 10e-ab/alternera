defmodule AlterneraProxy.Pipelines.TestRun.SpyTest do
  @moduledoc """
  What a test's run keeps of each step's trace (`TestRun.Spy`).
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.TestRun.Spy

  defp spy(trace), do: [%{id: "s", trace: trace}] |> Spy.keep() |> hd() |> Map.fetch!(:spy)

  test "a body phase has its bodies, with no message" do
    spy =
      spy(%{
        phase: :response_body,
        before: %{msg: nil, body: "in", content_type: nil},
        after: %{msg: nil, body: "out", content_type: nil}
      })

    assert %{side: :response, input: %{body: "in"}, output: %{body: "out"}} = spy
  end

  test "a head phase has its message, with no body" do
    spy =
      spy(%{
        phase: :response,
        before: %{msg: %{status: 200, headers: %{"a" => "1"}}, body: nil},
        after: %{msg: %{status: 201, headers: %{"a" => "2"}}, body: nil}
      })

    assert %{input: %{status: 200, body: nil}, output: %{status: 201}} = spy
    assert spy.output.headers == %{"a" => "2"}
  end

  test "a header that is no pair is left out, and stops nothing" do
    spy =
      spy(%{
        phase: :response,
        before: %{msg: %{status: 200, headers: %{}}, body: nil},
        after: %{msg: %{status: 200, headers: [{"a", "1"}, :odd]}, body: nil}
      })

    assert spy.output.headers == %{"a" => "1"}
  end

  test "a step that answered has the answer as its output" do
    spy =
      spy(%{
        phase: :request,
        before: %{msg: %{method: "GET", url: "http://a/", headers: %{}}, body: nil},
        after: %{
          msg: %{method: "GET", url: "http://a/", headers: %{}},
          body: nil,
          answer: %{status: 403, headers: [{"x", "y"}], body: "no"}
        }
      })

    assert %{status: 403, answered: true, body: "no", headers: %{"x" => "y"}} = spy.output
  end

  test "a body is cut, on a character, and says so; one that is not text is not kept" do
    long = String.duplicate("a", 65_535) <> "é" <> "b"

    assert %{body: body, truncated: true} =
             spy(%{phase: :request_body, before: %{body: long}, after: %{body: long}}).input

    assert byte_size(body) == 65_535

    assert %{body: nil} =
             spy(%{phase: :request_body, before: %{body: <<255>>}, after: %{body: ""}}).input
  end

  test "the trace goes, in the pipelines a step called too" do
    trace = %{phase: :request, before: %{msg: nil}, after: %{msg: nil}}
    [outcome] = Spy.keep([%{id: "s", trace: trace, calls: [%{id: "c", trace: trace}]}])

    refute Map.has_key?(outcome, :trace)
    assert [%{spy: %{}} = called] = outcome.calls
    refute Map.has_key?(called, :trace)

    assert [%{calls: [called]}] = Spy.drop([%{trace: trace, calls: [%{trace: trace}]}])
    refute Map.has_key?(called, :trace)
  end
end
