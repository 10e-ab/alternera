defmodule AlterneraProxy.Plugin.SignatureTest do
  @moduledoc """
  The signature (`Plugin.Signature`) and strict inputs
  (`Plugin.Inputs`), on Set's schema: what the walk finds in stored settings,
  and that a read outside it raises in strict mode, which the test suite sets.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.Inputs
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Signature
  alias AlterneraProxy.Plugins.Set

  defp header(name), do: %{"in" => "request_headers", "name" => name}
  defp var(name), do: %{"in" => "vars", "name" => name}

  defp signature(direction, rows),
    do:
      Signature.derive(Set.settings_schema(), %{"direction" => direction, "values" => rows}, true)

  test "the walk finds reads, writes and templates, each with its settings path" do
    sig =
      signature("request", [
        %{"to" => var("id"), "from" => header("X-User"), "default" => "${var.x}"},
        %{"to" => header("X-Env"), "value" => %{"json" => true}}
      ])

    assert sig.direction == :request
    assert [%{at: ["values", 0, "from"], location: %{in: :request_headers}}] = sig.reads

    assert [
             %{at: ["values", 0, "to"]},
             %{at: ["values", 1, "to"], location: %{in: :request_headers}}
           ] =
             sig.writes

    assert [%{text: "${var.x}", at: ["values", 0, "default"], label: "Set value 1 (default)"}] =
             sig.templates

    assert Signature.requirements(sig) == [:request]
    assert Signature.parts(sig) == [:variables, :request_headers]
    # It reads a variable but writes a header: neither neutral nor an answer step.
    refute Signature.follows?(sig)
    refute Signature.neutral?(sig)
    assert Signature.follows?(signature("request", [%{"to" => var("b"), "from" => var("a")}]))
    # A step that reads a variable and writes nothing (a call that only sends) follows too.
    reads_only = %Signature{
      direction: :request,
      reads: [%{at: ["x"], location: %{in: :vars, name: "a"}}]
    }

    assert Signature.neutral?(reads_only)
    assert Signature.follows?(reads_only)
    refute Signature.neutral?(%Signature{direction: :request})
  end

  test "a row on its own body puts the step in the body phase; a response step reading the request body keeps it" do
    body = %{"in" => "request_body", "path" => "a"}

    assert Signature.requirements(signature("request", [%{"to" => var("a"), "from" => body}])) ==
             [:request_body]

    sig = signature("response", [%{"to" => var("a"), "from" => body}])
    assert Signature.requirements(sig) == [:response]
    assert Signature.keeps_request_body?(sig)
  end

  test "settings that do not parse add nothing" do
    assert %Signature{reads: [], writes: [], templates: []} =
             signature("request", [%{"to" => "nowhere", "from" => 3}])

    assert %Signature{} = Signature.derive(Set.settings_schema(), :not_a_map, true)
  end

  test "strict inputs refuse a read or a write the signature does not declare; no mode resolves an undeclared template" do
    sig = signature("request", [%{"to" => var("id"), "from" => header("X-User")}])
    inputs = Inputs.new(nil, sig)
    {:ok, other} = Location.parse(header("X-Other"))
    {:ok, declared} = Location.parse(header("X-User"))

    assert Inputs.strict?()
    # A declared read goes through.
    _value = Inputs.read(inputs, declared)

    assert_raise ArgumentError, ~r/not in the step's signature/, fn ->
      Inputs.read(inputs, other)
    end

    assert_raise ArgumentError, ~r/no template at/, fn ->
      Inputs.resolve(inputs, ["values", 0, "value"])
    end

    assert_raise ArgumentError, ~r/not in the step's signature/, fn ->
      Inputs.with_write(inputs, other, "v")
    end
  end
end
