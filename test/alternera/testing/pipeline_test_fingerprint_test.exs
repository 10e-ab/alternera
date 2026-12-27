defmodule Alternera.Testing.PipelineTestFingerprintTest do
  @moduledoc "What changes the fingerprint of a pipeline test, and what does not."

  use ExUnit.Case, async: true

  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestFingerprint, as: Fingerprint
  alias Alternera.Testing.PipelineTestStub

  @check %{"id" => "a", "type" => "status_code", "operator" => "equals", "value" => 200}

  defp test_with(changes \\ %{}) do
    struct!(
      %PipelineTest{
        id: "one",
        name: "takes the order",
        enabled: true,
        input: %{"method" => "POST", "url" => "http://a.example/", "body" => "x"},
        expectations: %{"combinator" => "and", "assertions" => [@check]},
        ignored_diff_patterns: %{},
        store_seed: [],
        stubs: [answer(%{ordinal: 1}), answer(%{ordinal: 2, response_text_body: "no"})]
      },
      changes
    )
  end

  defp answer(changes),
    do:
      struct!(
        %PipelineTestStub{
          kind: :upstream,
          step_id: "up",
          ordinal: 1,
          status_code: 200,
          response_headers: %{"a" => "1"},
          response_text_body: "yes"
        },
        changes
      )

  defp same?(changes), do: Fingerprint.of(test_with(changes)) == Fingerprint.of(test_with())

  test "the name, whose it is, a check's editing id and the order answers are read in do not count" do
    assert same?(%{name: "Another", id: "two"})
    assert same?(%{request_draft_id: Ecto.UUID.generate(), pipeline_id: Ecto.UUID.generate()})

    assert same?(%{
             expectations: %{"assertions" => [%{@check | "id" => "b"}], "combinator" => "and"}
           })

    assert same?(%{stubs: Enum.reverse(test_with().stubs)})
    assert same?(%{ignored_diff_patterns: nil, store_seed: nil})
    assert same?(%{stubs: Enum.map(test_with().stubs, &%{&1 | source_exchange_id: "x"})})
  end

  test "the request, a check, an answer, the store, what is ignored and being off do" do
    for changes <- [
          %{enabled: false},
          %{input: %{test_with().input | "body" => "y"}},
          %{expectations: %{"combinator" => "or", "assertions" => [@check]}},
          %{expectations: %{"combinator" => "and", "assertions" => [%{@check | "value" => 201}]}},
          %{expectations: %{"combinator" => "and", "assertions" => []}},
          %{ignored_diff_patterns: %{"headers" => ["date"]}},
          %{store_seed: [%{"key" => "k", "value" => 1}]},
          %{stubs: [answer(%{})]},
          %{stubs: [answer(%{status_code: 503}), Enum.at(test_with().stubs, 1)]},
          %{stubs: [answer(%{step_id: "down"}), Enum.at(test_with().stubs, 1)]}
        ] do
      refute same?(changes), inspect(changes)
    end
  end

  test "an id inside what a check expects counts" do
    schema = fn type ->
      check = %{@check | "value" => %{"properties" => %{"id" => %{"type" => type}}}}
      inner = %{"id" => type, "combinator" => "or", "assertions" => [check]}
      %{expectations: %{"assertions" => [], "groups" => [inner]}}
    end

    refute Fingerprint.of(test_with(schema.("integer"))) ==
             Fingerprint.of(test_with(schema.("string")))
  end

  test "one from before a rename counts until the test changes again" do
    old = Fingerprint.of(test_with())
    renamed = test_with(%{stubs: [answer(%{step_id: "down"})]})
    refute Fingerprint.same?(renamed, old)

    kept = %{renamed | renamed: Fingerprint.renamed(renamed, [old])}
    assert Fingerprint.same?(kept, old)
    refute Fingerprint.same?(%{kept | enabled: false}, old)
    refute Fingerprint.same?(kept, nil)

    # A second rename keeps both.
    again = %{kept | stubs: [answer(%{step_id: "third"})]}
    again = %{again | renamed: Fingerprint.renamed(again, Fingerprint.all(kept))}
    assert Fingerprint.same?(again, old)
    assert Fingerprint.same?(again, Fingerprint.of(renamed))
  end
end
