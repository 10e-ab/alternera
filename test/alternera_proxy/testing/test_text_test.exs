defmodule AlterneraProxy.Testing.TestTextTest do
  @moduledoc """
  A test as text (`Testing.TestText`), the test editor's Text layout: what
  it writes, what it reads back, what it keeps of the document, and where
  it says something is wrong.
  """

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.Editing.TestDocument
  alias AlterneraProxy.Testing.TestText

  defp mock(attrs \\ %{}) do
    %{
      name: "GET /orders/{id}",
      type: :mock,
      enabled: true,
      priority: 30,
      host_pattern: "api.example.com",
      conditions: %{
        "item_0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
        "item_1" => %{"type" => "path", "operator" => "matches", "value" => "/orders/*"}
      },
      status_code: 200,
      response_headers: %{"content-type" => "application/json", "x-a" => "1"},
      response_text_body: ~s({\n  "id": 42\n}),
      response_script: "return {status = 201}\n",
      labels: %{"team" => "orders"},
      response_delay_ms: 0,
      answer_over_pipeline: false
    }
    |> Map.merge(attrs)
    |> TestDocument.from_stored()
  end

  defp read_into(doc, text, display \\ nil) do
    {:ok, fields} = TestText.parse(text)
    TestText.merge(fields, doc, display || doc)
  end

  test "writes what the test is, matches and answers, in reading order, without editing ids" do
    text = TestText.render(mock())

    assert text =~ ~r/\Aname: .*\ntype: mock\nenabled: true\npriority: 30\n/
    assert text =~ "host_pattern: api.example.com"
    assert text =~ "  - name: content-type\n    value: application/json"
    assert text =~ "response_script: |\n  return {status = 201}"
    refute text =~ "_eid"
    refute text =~ "_key"
    # A switch at its default and an empty field are left out.
    refute text =~ "answer_over_pipeline"
    refute text =~ "response_delay_ms"
    refute text =~ "similarity_config"
  end

  test "reads its own text back as the same document" do
    doc = mock()
    assert read_into(doc, TestText.render(doc)) == doc
  end

  test "a change reads as that change alone; a condition left as it was keeps its ids" do
    doc = mock()

    changed =
      doc
      |> TestText.render()
      |> String.replace("status_code: 200", "status_code: 201")
      |> String.replace("value: /orders/*", "value: /orders/**")

    merged = read_into(doc, changed)

    assert merged["status_code"] == 201
    [method, path] = merged["conditions"]
    [old_method, old_path] = doc["conditions"]
    assert method == old_method
    # Changed in place: the id of the one at its place.
    assert path["_eid"] == old_path["_eid"]
    assert path["value"] == "/orders/**"

    assert Map.drop(merged, ~w(status_code conditions)) ==
             Map.drop(doc, ~w(status_code conditions))
  end

  test "a header row turned off says so, and one turned on again drops it" do
    doc = mock()

    off =
      read_into(
        doc,
        String.replace(
          TestText.render(doc),
          "    value: '1'",
          "    value: '1'\n    enabled: false"
        )
      )

    assert [%{"name" => "content-type"}, %{"name" => "x-a", "enabled" => false}] =
             off["response_headers"]

    assert TestText.render(off) =~ "enabled: false"
  end

  test "a value shown masked that still reads masked keeps the stored one" do
    mask = DataMasker.mask_value()
    real = mock(%{request_headers: %{"authorization" => "Bearer secret"}})
    display = Map.put(real, "request_headers", %{"authorization" => mask})

    text =
      display
      |> TestText.render()
      |> String.replace("priority: 30", "priority: 31")

    merged = read_into(real, text, display)

    assert merged["request_headers"] == %{"authorization" => "Bearer secret"}
    assert merged["priority"] == 31
  end

  test "what it cannot read is refused, each reason on its line" do
    text = "name: x\ntype: mock\npriority: high\nstatus_code: 200\nfoo: 1\n"

    assert {:error, [%{line: 5, message: "Unknown field \"foo\"." <> _}]} = TestText.parse(text)

    assert {:error, [%{line: 3, message: "priority: a whole number."}]} =
             TestText.parse("name: x\ntype: mock\npriority: high\n")

    assert {:error, [%{line: 2, message: "type: " <> _}]} =
             TestText.parse("name: x\ntype: stub\n")

    assert {:error, [%{message: "type: the test's type" <> _}]} = TestText.parse("name: x\n")

    assert {:error, [%{message: "conditions: each condition" <> _}]} =
             TestText.parse("name: x\ntype: mock\nconditions:\n  - method\n")

    # A bracket never closed is marked where it opened.
    assert {:error, [%{line: 4, message: "YAML could not be read on line 4" <> _}]} =
             TestText.parse("name: x\ntype: mock\npriority: 1\nconditions: [\n")
  end

  test "response headers may be written as a plain map" do
    {:ok, fields} =
      TestText.parse("name: x\ntype: mock\nresponse_headers:\n  content-type: text/plain\n")

    assert fields["response_headers"] == [
             %{"name" => "content-type", "value" => "text/plain", "enabled" => true}
           ]
  end

  test "the save's check finds what the resource refuses, on the lines of its fields" do
    doc = mock(%{status_code: 99, host_pattern: "http://bad host"})
    text = TestText.render(doc)

    errors = TestText.check(doc, Ecto.UUID.generate(), nil)
    assert Enum.any?(errors, &(&1.field == "status_code"))
    assert Enum.any?(errors, &(&1.field == "host_pattern"))

    lines = String.split(text, "\n")

    for %{line: line, message: message} <- TestText.diagnostics(text, errors) do
      field = message |> String.split(":") |> hd()
      assert Enum.at(lines, line - 1) =~ field <> ":"
    end

    assert TestText.check(mock(), Ecto.UUID.generate(), nil) == []
  end
end
