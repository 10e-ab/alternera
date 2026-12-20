defmodule Alternera.Plugin.Editor.TemplateSuggestionsTest do
  @moduledoc """
  The `${…}` references a template field suggests: the request facts, what
  the pipeline names (inputs, path parameters, context) and the outputs of
  the steps before, each one a reference `Plugin.Template` resolves.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.Store.CacheKey
  alias Alternera.Plugin.Editor.TemplateSuggestions
  alias Alternera.Plugin.Provisional.ResponseCache
  alias Alternera.Plugin.Template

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

  defp caller,
    do: ~w(client.ref client.id client.name client.method client.subject client.issuer
           client.groups client.scopes)

  test "the facts, then the pipeline's inputs, path parameters and context" do
    assert values(TemplateSuggestions.base(@hints)) ==
             [
               "method",
               "path",
               "client_ip",
               "request_id",
               "timestamp",
               "key_exchange",
               "upstream_key_exchange",
               "allowed_methods",
               "input.order_id",
               "var.total",
               "path.id",
               "context.tenant_tier"
             ] ++ caller()
  end

  test "a json input's schema fields follow the inputs, saying whose and what type" do
    hints = Map.put(@hints, :input_fields, [{"order_id.total", "number"}, {"order_id.note", nil}])
    entries = TemplateSuggestions.base(hints)

    assert [total, note] = Enum.filter(entries, &String.starts_with?(&1.value, "input.order_id."))
    assert total.label == "${input.order_id.total}"
    assert total.description == "Field of input order_id, number, from its schema"
    assert note.description == "Field of input order_id, from its schema"

    assert Enum.find_index(entries, &(&1.value == "input.order_id")) + 1 ==
             Enum.find_index(entries, &(&1 == total))
  end

  test "without hints the facts and the caller" do
    assert values(TemplateSuggestions.base(nil)) ==
             ~w(method path client_ip request_id timestamp key_exchange upstream_key_exchange allowed_methods) ++
               caller()
  end

  test "the caller's fields are always offered" do
    assert "client.subject" in values(TemplateSuggestions.base(%{}))
    assert "client.groups" in values(TemplateSuggestions.base(@hints))
  end

  test "the error's fields only for a step that handles an error" do
    refute Enum.any?(values(TemplateSuggestions.base(@hints)), &String.starts_with?(&1, "error."))

    with_error = Map.put(@hints, :error, TemplateSuggestions.error_hints())
    errors = for "error." <> _ = value <- values(TemplateSuggestions.base(with_error)), do: value

    assert "error.message" in errors
    assert "error.status" in errors
    assert "error.step_id" in errors
    refute "error.outputs" in errors
  end

  test "an error hint names the fields offered" do
    hints = %{error: [{"message", nil}]}

    assert for("error." <> _ = v <- values(TemplateSuggestions.base(hints)), do: v) ==
             ["error.message"]
  end

  test "step_entries reads name_hints and steps_before from a step editor's assigns" do
    entries = TemplateSuggestions.step_entries(%{name_hints: @hints, steps_before: @steps})
    assert "input.order_id" in values(entries)
    assert "steps.lookup.body" in values(entries)
    assert values(TemplateSuggestions.step_entries(%{})) == values(TemplateSuggestions.base(nil))
  end

  test "json puts whole values first, marked literal, and gives nil for none" do
    assert TemplateSuggestions.json([], []) == nil
    assert TemplateSuggestions.json(nil, []) == nil

    [first, second | _] =
      [%{value: "no-store", description: "Never stored"}]
      |> TemplateSuggestions.json(TemplateSuggestions.base(nil))
      |> Jason.decode!()

    assert first == %{"value" => "no-store", "description" => "Never stored", "literal" => true}
    assert second["value"] == "method"
    refute Map.has_key?(second, "literal")
  end

  test "for_step is the JSON of a step editor's entries" do
    json = TemplateSuggestions.for_step(%{steps_before: @steps}, [%{value: "x"}])
    assert [%{"value" => "x", "literal" => true} | rest] = Jason.decode!(json)
    assert Enum.any?(rest, &(&1["value"] == "steps.lookup.body"))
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
    hints = Map.put(@hints, :error, TemplateSuggestions.error_hints())
    entries = TemplateSuggestions.base(hints) ++ TemplateSuggestions.steps(@steps)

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

  describe "for_cache_key/1" do
    test "the default key first, then what a cache key reads, with the URL parts after path" do
      hints = Map.put(@hints, :error, TemplateSuggestions.error_hints())

      [default | rest] =
        Jason.decode!(
          TemplateSuggestions.for_cache_key(%{name_hints: hints, steps_before: @steps})
        )

      assert default["value"] ==
               ResponseCache.default_key()

      assert default["literal"]
      assert default["label"] =~ "full URL"

      assert [
               "method",
               "path",
               "scheme",
               "host",
               "port",
               "query",
               "client_ip",
               "input.order_id",
               "var.total",
               "path.id",
               "steps.lookup.body",
               "steps.lookup.headers",
               "steps.lookup.headers.etag"
               | headers
             ] = Enum.map(rest, & &1["value"])

      # Then the request headers: the source exchange's first, then the catalogue's.
      assert hd(headers) == "header.accept"
      assert Enum.all?(headers, &String.starts_with?(&1, "header."))
      assert "header.accept-language" in headers
    end

    test "every suggested reference is one the cache key accepts" do
      json = TemplateSuggestions.for_cache_key(%{name_hints: @hints, steps_before: @steps})
      [_default | refs] = Jason.decode!(json)

      for %{"value" => value} <- refs do
        assert CacheKey.error("k ${#{value}}") == nil, value
      end
    end
  end
end
