defmodule AlterneraProxy.Testing.PipelineTestTextTest do
  @moduledoc """
  A pipeline test's draft as text and back (`PipelineTestText`).
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.PipelineTestText

  @assertion %{
    "id" => "a1",
    "type" => "response_header",
    "header_name" => "x-part",
    "operator" => "equals",
    "value" => "1",
    "enabled" => true
  }

  @draft %{
    "name" => "GET /parts/1",
    "enabled" => true,
    "labels" => [["host", "parts.example"]],
    "input" => %{
      "method" => "GET",
      "url" => "http://parts.example/parts/1",
      "headers" => [["accept", "*/*"], ["accept", "text/plain"]],
      "body" => ""
    },
    "stubs" => [
      %{
        "key" => "k1",
        "id" => "s1",
        "kind" => "upstream",
        "pipeline_id" => nil,
        "step_id" => nil,
        "ordinal" => 0,
        "method" => nil,
        "url" => nil,
        "status_code" => 200,
        "response_headers" => [["content-type", "application/json"]],
        "response_text_body" => ~s({"a": 1}\n{"b": 2}\n),
        "binary" => false
      },
      %{
        "key" => "k2",
        "id" => "s2",
        "kind" => "call",
        "pipeline_id" => "p1",
        "step_id" => "token",
        "ordinal" => 1,
        "method" => "POST",
        "url" => "http://auth.example/token",
        "status_code" => 201,
        "response_headers" => [],
        "response_text_body" => nil,
        "binary" => true
      }
    ],
    "store_seed" => [],
    "expectations" => %{
      "combinator" => "and",
      "enabled" => true,
      "assertions" => [@assertion],
      "groups" => []
    },
    "ignored_headers" => ["date"],
    "ignored_paths" => ["$.requestId"]
  }

  defp round_trip(text, draft) do
    {:ok, fields} = PipelineTestText.parse(text)
    PipelineTestText.merge(fields, draft)
  end

  defp line_of(text, part) do
    text
    |> String.split("\n")
    |> Enum.find_index(&String.contains?(&1, part))
    |> Kernel.+(1)
  end

  test "text read back is the draft, ids and order of headers included" do
    assert round_trip(PipelineTestText.render(@draft), @draft) == @draft
  end

  test "a call test's parameters and context are its call, read back as rows" do
    draft =
      Map.update!(@draft, "input", fn input ->
        Map.merge(input, %{
          "kind" => "call",
          "inputs" => [["item_number", "42"]],
          "context" => [["tenant", "acme"]]
        })
      end)

    text = PipelineTestText.render(draft)
    assert text =~ "call:\n  parameters:\n    item_number: '42'"
    assert round_trip(text, draft)["input"] == draft["input"]

    # Without a call the test is a request test.
    request = round_trip(PipelineTestText.render(@draft), @draft)["input"]
    refute Map.has_key?(request, "kind")

    # A call with nothing in it is still one.
    empty = put_in(draft, ["input", "inputs"], []) |> put_in(["input", "context"], [])
    assert round_trip(PipelineTestText.render(empty), empty)["input"]["kind"] == "call"
  end

  test "the text shows no editing ids, and reads in order" do
    text = PipelineTestText.render(@draft)

    refute text =~ "a1"
    refute text =~ "k1"
    assert line_of(text, "name:") < line_of(text, "request:")
    assert line_of(text, "request:") < line_of(text, "answers:")
    assert line_of(text, "answers:") < line_of(text, "expectations:")
  end

  test "a changed value keeps the assertion's id, a new one gets its own" do
    text =
      @draft
      |> PipelineTestText.render()
      |> String.replace("value: '1'", "value: '2'")
      |> String.replace("value: \"1\"", "value: \"2\"")

    assert %{"assertions" => [%{"id" => "a1", "value" => "2"}]} =
             round_trip(text, @draft)["expectations"]

    {:ok, fields} = PipelineTestText.parse(PipelineTestText.render(@draft))
    row = %{"type" => "status_code", "operator" => "equals", "value" => "200"}
    fields = update_in(fields, ["expectations", "assertions"], &(&1 ++ [row]))

    assert %{"assertions" => [%{"id" => "a1"}, %{"id" => new}]} =
             PipelineTestText.merge(fields, @draft)["expectations"]

    assert is_binary(new) and new != "a1"
  end

  test "a stored header row of a name and a value reads as a pair does" do
    rows = [%{"name" => "accept", "value" => "*/*"}]
    draft = put_in(@draft, ["input", "headers"], rows)

    assert round_trip(PipelineTestText.render(draft), draft)["input"]["headers"] ==
             [["accept", "*/*"]]
  end

  test "a pasted copy of an answer is a new one, with its own ids" do
    {:ok, fields} = PipelineTestText.parse(PipelineTestText.render(@draft))
    fields = update_in(fields, ["answers"], fn [first | _] = rows -> rows ++ [first] end)

    assert [%{"key" => "k1", "id" => "s1"}, %{"key" => "k2"}, %{"key" => key, "id" => nil}] =
             PipelineTestText.merge(fields, @draft)["stubs"]

    assert key not in ["k1", "k2"]
  end

  test "a binary answer keeps what the text does not show" do
    draft = put_in(@draft, ["stubs", Access.at(1), "response_text_body"], "stored")
    assert round_trip(PipelineTestText.render(draft), draft) == draft
  end

  test "what it cannot read is refused on its line" do
    text = "name: x\nsomething: 1\n"
    assert {:error, [%{line: 2}]} = PipelineTestText.parse(text)

    assert {:error, [%{line: 2, message: message}]} =
             PipelineTestText.parse("name: x\nenabled: maybe\n")

    assert message =~ "true or false"

    assert {:error, [%{message: answers}]} =
             PipelineTestText.parse("name: x\nanswers:\n  - color: red\n")

    assert answers =~ "unknown field color"
  end

  test "the staleness setting is written when set and read back" do
    draft =
      Map.put(@draft, "staleness", %{
        "compare" => "full",
        "headers" => %{"upstream" => ["etag"], "owner/fetch" => ["x-total"]}
      })

    text = PipelineTestText.render(draft)
    assert text =~ "staleness:"
    assert text =~ "compare: full"
    assert round_trip(text, draft) == draft

    # Empty, it is left out; left out, it is empty.
    refute PipelineTestText.render(Map.put(@draft, "staleness", %{})) =~ "staleness"
    assert round_trip(PipelineTestText.render(@draft), draft)["staleness"] == %{}
  end

  test "a staleness setting that is not one is refused on its line" do
    for {text, expected} <- [
          {"staleness:\n  compare: values\n", "compare is"},
          {"staleness:\n  watch: etag\n", "unknown key"},
          {"staleness:\n  headers:\n    upstream: etag\n", "list of header names"},
          {"staleness: full\n", "must be a map"}
        ] do
      assert {:error, [%{line: 2, message: message}]} =
               PipelineTestText.parse("name: x\n" <> text)

      assert message =~ expected
    end
  end

  test "a value of the wrong kind in the request or an answer is refused" do
    for {text, expected} <- [
          {"request:\n  body: 5\n", "body is text"},
          {"answers:\n  - ordinal: x\n", "ordinal is a whole number"},
          {"answers:\n  - status_code: ok\n", "status_code is a number"},
          {"answers:\n  - step_id: 7\n", "step_id is text"},
          {"answers:\n  - binary: maybe\n", "binary must be true or false"}
        ] do
      assert {:error, [%{message: message}]} = PipelineTestText.parse("name: x\n" <> text)
      assert message =~ expected
    end
  end
end
