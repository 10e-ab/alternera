defmodule AlterneraProxy.Plugin.Editor.TemplateSuggestionsTest do
  @moduledoc """
  The `${…}` references a template field suggests: the request facts, what
  the pipeline names (inputs, path parameters, context) and the outputs of
  the steps before, each one a reference `Plugin.Template` resolves.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.Editor.TemplateSuggestions
  alias AlterneraProxy.Plugin.Template

  @hints %{
    input: [{"order_id", nil}],
    vars: [{"total", nil}],
    path: [{"id", nil}],
    context: [{"tenant_tier", nil}],
    request_headers: [{"accept", "text/html"}]
  }

  @steps [
    %{
      id: "lookup",
      outputs: [
        %{name: "body", label: "Response body", keyed?: false, kind: :body},
        %{name: "headers", label: "Headers", keyed?: true, kind: :headers, keys: ["etag"]}
      ]
    }
  ]

  defp values(entries), do: Enum.map(entries, & &1.value)

  test "the facts, then the pipeline's inputs, path parameters and context" do
    assert values(TemplateSuggestions.base(@hints)) == [
             "method",
             "path",
             "client_ip",
             "request_id",
             "timestamp",
             "allowed_methods",
             "input.order_id",
             "var.total",
             "path.id",
             "context.tenant_tier"
           ]
  end

  test "without hints only the facts" do
    assert length(TemplateSuggestions.base(nil)) == 6
  end

  test "each step output, and a keyed one's known keys" do
    assert values(TemplateSuggestions.steps(@steps)) == [
             "steps.lookup.body",
             "steps.lookup.headers",
             "steps.lookup.headers.etag"
           ]
  end

  test "entries show the reference as written and say what it reads" do
    [entry | _] = TemplateSuggestions.steps(@steps)
    assert entry.label == "${steps.lookup.body}"
    assert entry.description == "Output of step lookup: Response body"
  end

  test "every suggestion is a reference the template resolver knows" do
    entries = TemplateSuggestions.base(@hints) ++ TemplateSuggestions.steps(@steps)

    for %{value: value} <- entries do
      assert Template.check("${#{value}}") == :ok, value
    end
  end

  test "encode gives the JSON the hook reads, nil for none" do
    assert TemplateSuggestions.encode([], []) == nil
    json = TemplateSuggestions.encode(TemplateSuggestions.base(nil), @steps)
    assert json |> Jason.decode!() |> Enum.map(& &1["value"]) |> Enum.member?("steps.lookup.body")
  end

  describe "literals/1" do
    test "a boolean field offers true and false first, written as they are" do
      json =
        TemplateSuggestions.encode(
          TemplateSuggestions.base(@hints),
          [],
          TemplateSuggestions.literals("boolean")
        )

      assert [
               %{"value" => "true", "literal" => true},
               %{"value" => "false", "literal" => true} | rest
             ] =
               Jason.decode!(json)

      refute Enum.any?(rest, &Map.get(&1, "literal"))
      assert TemplateSuggestions.literals("number") == []
      assert TemplateSuggestions.literals(nil) == []
    end
  end
end
