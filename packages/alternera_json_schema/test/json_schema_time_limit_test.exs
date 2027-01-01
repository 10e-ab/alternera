defmodule Alternera.JsonSchemaTimeLimitTest do
  @moduledoc """
  A check ends when its time is up (`JsonSchema.within/2`), and
  `JsonSchema.bounded?/1` says for which schemas that is soon enough to run
  in a process nothing can stop.
  """
  use ExUnit.Case, async: true

  alias Alternera.JsonSchema
  alias Alternera.JsonSchema.TimeLimit
  alias Alternera.Plugin.JsonDoc

  @draft_04 "http://json-schema.org/draft-04/schema#"
  @draft_06 "http://json-schema.org/draft-06/schema#"
  @draft_07 "http://json-schema.org/draft-07/schema#"
  @draft_2019 "https://json-schema.org/draft/2019-09/schema"
  @draft_2020 "https://json-schema.org/draft/2020-12/schema"
  @read_by_jsv [@draft_07, @draft_2019, @draft_2020]

  describe "within/2" do
    for draft <- @read_by_jsv do
      test "ends a check of many slow texts soon after its time, in #{draft}" do
        schema = %{"$schema" => unquote(draft), "items" => %{"pattern" => "^(a+)+$"}}
        value = List.duplicate("aaaaaaaaaaaa!", 50_000)

        {us, answer} =
          :timer.tc(fn -> JsonSchema.within(30, fn -> JsonSchema.validate(schema, value) end) end)

        assert answer == :timeout
        # Without the limit some four seconds.
        assert us < 1_500_000
      end
    end

    test "gives the answer of a check that ends in time, and leaves nothing behind" do
      schema = %{"type" => "string"}
      # The test host keeps its cache in the process.
      :ok = JsonSchema.check(schema)
      keys = Process.get_keys()

      assert JsonSchema.within(5_000, fn -> JsonSchema.validate(schema, "a") end) == {:ok, :ok}
      assert {:ok, {:error, [_]}} = JsonSchema.within(5_000, fn -> JsonSchema.validate(schema, 1) end)
      assert JsonSchema.within(:infinity, fn -> :done end) == {:ok, :done}
      assert :timeout = JsonSchema.within(-1, fn -> JsonSchema.validate(schema, "a") end)
      assert catch_throw(JsonSchema.within(5_000, fn -> throw(:mine) end)) == :mine
      assert Process.get_keys() -- keys == []
    end

    test "the sooner of two times counts, and the one that set it answers" do
      check = fn -> JsonSchema.validate(%{"type" => "string"}, "a") end

      assert JsonSchema.within(-1, fn -> JsonSchema.within(5_000, check) end) == :timeout
      assert JsonSchema.within(5_000, fn -> JsonSchema.within(-1, check) end) == {:ok, :timeout}
    end
  end

  describe "a pattern beside maxLength" do
    for draft <- @read_by_jsv do
      test "is not tried on a text over it, in #{draft}" do
        schema = %{"$schema" => unquote(draft), "maxLength" => 10, "pattern" => "\\s+$"}
        text = String.duplicate(" ", 20_000) <> "x"
        {us, answer} = :timer.tc(fn -> JsonSchema.validate(schema, text) end)

        assert {:error, [%{path: "$", message: "maxLength 10"}]} = answer
        assert us < 500_000
      end
    end

    test "is tried on every text that may be short enough" do
      schema = %{"maxLength" => 2, "pattern" => "^é+$"}

      assert JsonSchema.validate(schema, "éé") == :ok
      # Two characters of four bytes: as long as such a text can be.
      assert {:error, [%{message: "does not match ^é+$"}]} = JsonSchema.validate(schema, "😀😀")
      assert {:error, [%{message: "maxLength 2"}]} = JsonSchema.validate(schema, "abc")
      assert {:error, [%{message: "maxLength 2"}]} = JsonSchema.validate(schema, "ééa")
      assert JsonSchema.validate(schema, 12) == :ok
    end
  end

  describe "bounded?/1" do
    test "a schema with no pattern, recursive or not" do
      for draft <- @read_by_jsv do
        assert JsonSchema.bounded?(%{"$schema" => draft, "type" => "object"})

        assert JsonSchema.bounded?(%{
                 "$schema" => draft,
                 "anyOf" => [
                   %{"properties" => %{"a" => %{"$ref" => "#"}}},
                   %{"properties" => %{"b" => %{"$ref" => "#"}}}
                 ]
               })
      end
    end

    test "a pattern whose match takes few steps on a long text" do
      for source <- [
            "^[A-Z]{3}-[0-9]+$",
            "^a+$",
            "a$",
            "^\\d{4}-\\d{2}-\\d{2}(T\\d{2}:\\d{2}(:\\d{2}(\\.\\d+)?)?(Z|[+-]\\d{2}:\\d{2}))?$",
            "^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$",
            "^(GET|POST|\\p{Lu}{1,8})$",
            "^(?=.*[0-9])(?=.*[a-z]).{8,}$"
          ] do
        assert JsonSchema.bounded?(pattern(source)), source
      end
    end

    # Each took 0.4 to 3.3 seconds on a text of its kind.
    test "not a pattern whose repeats multiply, wherever it starts" do
      for source <- [
            "\\s+$",
            "^.*\\s*@",
            "^.*[^a]*a",
            "^.*\\d*x$",
            "^(.*)[^,]*,[0-9]$",
            "^(a+)+$",
            "^(a|b)*c",
            "^(a*)\\1$",
            "^(?=.*\\s*@)a",
            "^(?i)a",
            "^.{0,300}.{0,300}x.*"
          ] do
        refute JsonSchema.bounded?(pattern(source)), source
      end
    end

    test "a maxLength is the longest text its pattern is tried on" do
      beside = &JsonSchema.bounded?(Map.put(pattern(&1), "maxLength", &2))

      assert beside.("\\s+$", 1_000)
      refute beside.("\\s+$", 10_000)
      assert beside.("^[^@]+@[^@]+$", 254)
      refute beside.("(?:a|b){0,300}[ab]{0,300}d", 1_000)
      refute beside.("[ab]{1,300}[ab]{1,300}[xc]", 1_000)
    end

    # The promise itself, on texts that make a match fail late.
    test "what it says holds for the engine" do
      :rand.seed(:exsss, {1, 2, 3})
      parts = ~w"a b . [ab] [^a] (a|b) (?:ab) a* b+ .* .+? [ab]{0,20} [^b]{2,} a? (ab)* (?=.*b) c $"
      texts = for part <- ["a", "b", "ab", "aab"], do: String.duplicate(part, div(60_000, byte_size(part)))

      slowest =
        for _n <- 1..400,
            source = Enum.random(["^", ""]) <> Enum.map_join(1..Enum.random(1..5), fn _ -> Enum.random(parts) end),
            JsonSchema.bounded?(pattern(source)),
            text <- texts,
            reduce: {0, nil} do
          slowest ->
            {us, _answer} = :timer.tc(fn -> JsonSchema.validate(pattern(source), text) end)
            max(slowest, {us, source})
        end

      assert {us, _source} = slowest
      assert us < 1_000_000, inspect(slowest)
    end

    test "a pattern anywhere in the schema counts" do
      slow = pattern("\\s+$")

      for schema <- [
            %{"properties" => %{"a" => %{"items" => slow}}},
            %{"allOf" => [%{"not" => slow}]},
            %{"propertyNames" => slow},
            %{"$schema" => @draft_2020, "$ref" => "#/$defs/a", "$defs" => %{"a" => slow}},
            # A reference may lead into what is data to everything else.
            %{"$ref" => "#/definitions/a/default", "definitions" => %{"a" => %{"default" => slow}}}
          ] do
        refute JsonSchema.bounded?(schema), inspect(schema)
      end

      assert JsonSchema.bounded?(%{"properties" => %{"pattern" => %{"const" => slow}}})
    end

    test "a few patternProperties names that take few steps each" do
      names = &%{"patternProperties" => Map.new(&1, fn name -> {name, true} end)}
      assert JsonSchema.bounded?(names.(["^x-", "^[A-Z]{2}$"]))
      assert JsonSchema.bounded?(names.(for n <- 1..10, do: "^x#{n}-"))
      refute JsonSchema.bounded?(names.(for n <- 1..30, do: "^x#{n}-"))
      refute JsonSchema.bounded?(names.(["^x-.*$"]))
      refute JsonSchema.bounded?(names.(["x-"]))
      refute JsonSchema.bounded?(names.(["^" <> String.duplicate("(a|a)", 20)]))
      refute JsonSchema.bounded?(names.(["^(?i)x-"]))
      refute JsonSchema.bounded?(%{"patternProperties" => %{"^x-" => pattern("a+$")}})
      refute JsonSchema.bounded?(%{"patternProperties" => %{"^x-" => true}, "additionalProperties" => pattern("a+$")})
    end

    # `bounded?/1` reads what `JSV` builds: should a later one keep a pattern
    # where it does not look for one, no schema with a pattern is bounded.
    test "a built schema that holds a pattern in a shape it does not know is not" do
      assert {:ok, root} = JSV.build(%{"type" => "string"})
      assert TimeLimit.bounded?(root)

      for shape <- [~r/^a/, %{pattern: ~r/^a/}, [{:pattern, {"^a", ~r/^a/}}]] do
        refute TimeLimit.bounded?(%{root | validators: %{root: shape}}), inspect(shape)
      end
    end

    test "not in draft 4 or 6, nor for a schema that does not build" do
      for draft <- [@draft_04, @draft_06] do
        refute JsonSchema.bounded?(%{"$schema" => draft, "type" => "object"})
      end

      refute JsonSchema.bounded?(%{"$schema" => "nope"})
      refute JsonSchema.bounded?(%{"pattern" => "("})
    end

    test "a registry reference nothing embeds yet allows everything" do
      assert JsonSchema.bounded?(%{"$ref" => "registry:order"})
    end

    defp pattern(source), do: %{"pattern" => source}
  end

  describe "anchored?/1" do
    test "each top-level alternative starts with ^" do
      for source <- [
            "^a",
            "^",
            "^a|^b",
            "^(a|b)$",
            "^(?:a|b)|^c",
            "^(?=.*[0-9])(?!x)(?<name>a|b)(?<=b)$",
            "^[|(]+$",
            "^[]|]$",
            "^[^]|(]$",
            "^\\|a\\(b",
            "^[\\]|]"
          ] do
        assert TimeLimit.anchored?(source), source
      end
    end

    test "anything else is not, nor what it cannot read" do
      for source <- [
            "",
            "a",
            "a^",
            "^a|b",
            "^(a)|b",
            "|^a",
            "^a|",
            "(^a)",
            "^*a",
            "^?a",
            "^{0}a",
            "^[]|b]|(",
            "^[(]|b",
            "^[[:alpha:](]|b",
            "^\\Q(\\E|b",
            "^(?m)a",
            "^(?#()|b",
            "^(*ACCEPT)a",
            "(?m)^a"
          ] do
        refute TimeLimit.anchored?(source), source
      end
    end

    # The promise itself: a text that matches only past its start is no match.
    test "what it says holds for the engine" do
      :rand.seed(:exsss, {4, 5, 6})
      parts = ["^", "a", "b", "|", "(", ")", "(?:", "[", "]", "[^", "\\|", "\\(", "*", "?", "(?=", "^a|"]

      anchored =
        for _n <- 1..60_000,
            source = "^" <> Enum.map_join(1..Enum.random(1..7), fn _ -> Enum.random(parts) end),
            TimeLimit.anchored?(source),
            {:ok, regex} <- [Regex.compile(source, "u")],
            reduce: 0 do
          count ->
            for text <- ["ab", "ba", "xa|b", "x(a)b^"] do
              case Regex.run(regex, text, return: :index) do
                nil -> :ok
                [{at, _length} | _groups] -> assert at == 0, "#{source} matched #{text} at #{at}"
              end
            end

            count + 1
        end

      assert anchored > 1_000
    end
  end

  describe "the errors of a deep value" do
    test "one that fails below an allOf that refers back twice is not listed for every way to it" do
      back = %{"properties" => %{"a" => %{"$ref" => "#/definitions/n"}}}

      schema = %{
        "$ref" => "#/definitions/n",
        "definitions" => %{"n" => %{"type" => "object", "allOf" => [back, back]}}
      }

      value = Enum.reduce(1..40, 1, fn _n, inner -> %{"a" => inner} end)
      {us, answer} = :timer.tc(fn -> JsonSchema.validate(schema, value) end)

      path = "$" <> String.duplicate(".a", 40)
      assert {:error, errors} = answer
      assert Enum.uniq(errors) == [%{path: path, message: "type must be object"}]
      # Only what holds no list or object is checked again, so not 2^40 times.
      assert length(errors) <= 4
      assert us < 1_000_000
    end

    test "a path is written out to 64 names" do
      schema = %{"$schema" => @draft_2020, "items" => %{"$ref" => "#"}, "maxItems" => 0}
      value = Enum.reduce(1..3_000, [], fn _n, inner -> [inner] end)

      assert {:error, errors} = JsonSchema.validate(schema, value)
      assert length(errors) == 3_000
      assert List.last(errors).path == "$" <> String.duplicate("[0]", 64) <> "…"
    end

    test "a document checked in pieces writes the same paths" do
      leaf = %{"allOf" => [%{"items" => %{"items" => %{"type" => "string"}}}]}
      schema = Enum.reduce(1..63, leaf, fn _n, inner -> %{"items" => inner} end)
      value = Enum.reduce(1..65, 1, fn _n, inner -> [inner] end)
      {:ok, doc} = value |> Jason.encode!() |> JsonDoc.open()

      assert {:error, [%{path: path}]} = whole = JsonSchema.validate(schema, value)
      assert String.ends_with?(path, "[0]…")
      assert JsonSchema.validate_doc(schema, doc, small_piece_bytes: 1) == whole
    end
  end
end
