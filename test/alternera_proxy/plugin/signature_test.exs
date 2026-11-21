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

  test "the bodies a step uses are those it reads or writes, a body it only writes among them" do
    request_body = %{"in" => "request_body", "path" => "a"}
    response_body = %{"in" => "response_body", "path" => "b"}

    assert Signature.bodies(signature("response", [%{"to" => var("a"), "from" => header("X")}])) ==
             []

    assert Signature.bodies(signature("response", [%{"to" => var("a"), "from" => request_body}])) ==
             [:request_body]

    assert Signature.bodies(signature("response", [%{"to" => response_body, "value" => "v"}])) ==
             [:response_body]
  end

  test "a body read only at paths and never written is a path-read body" do
    at = fn path -> %{"in" => "response_body", "path" => path} end
    whole = %{"in" => "response_body"}

    assert Signature.path_only_bodies(
             signature("response", [
               %{"to" => var("a"), "from" => at.("a")},
               %{"to" => var("b"), "from" => at.("b.c")}
             ])
           ) == [:response_body]

    # Read whole as well: it is loaded.
    assert Signature.path_only_bodies(
             signature("response", [
               %{"to" => var("a"), "from" => at.("a")},
               %{"to" => var("b"), "from" => whole}
             ])
           ) == []

    # Written at a path as well: still handed, edited over its file, but
    # no longer read only.
    written_at_path =
      signature("response", [
        %{"to" => var("a"), "from" => at.("a")},
        %{"to" => at.("b"), "value" => "v"}
      ])

    assert Signature.path_only_bodies(written_at_path) == [:response_body]
    assert Signature.path_read_bodies(written_at_path) == []

    assert Signature.path_read_bodies(
             signature("response", [%{"to" => var("a"), "from" => at.("a")}])
           ) == [:response_body]

    # Written whole: it is loaded.
    assert Signature.path_only_bodies(
             signature("response", [
               %{"to" => var("a"), "from" => at.("a")},
               %{"to" => whole, "value" => "v"}
             ])
           ) == []

    assert Signature.path_only_bodies(
             signature("response", [%{"to" => var("a"), "from" => header("X")}])
           ) ==
             []
  end

  test "only_bodies leaves the bodies kept and nils the others" do
    view = %{Location.empty_view() | request_body: "req", response_body: "res"}

    assert %{request_body: nil, response_body: "res"} =
             Location.only_bodies(view, [:response_body])

    assert %{request_body: "req", response_body: "res"} =
             Location.only_bodies(view, [:request_body, :response_body])

    assert %{request_body: nil, response_body: nil} = Location.only_bodies(view, [])
  end

  test "strict inputs refuse a reads_any step a body it neither names nor was handed" do
    request_body = %{in: :request_body, path: nil}
    response_body = %{in: :response_body, path: nil}
    any = %Signature{direction: :response, reads_any: true}
    # The host's view of a response body step: its own body, not the request's.
    view = %{Location.empty_view() | response_body: "res", vars: %{"x" => 1}}

    assert {:ok, "res"} = Inputs.read(Inputs.new(view, any), response_body)
    # Its other reads go through, named or not.
    assert {:ok, 1} = Inputs.read(Inputs.new(view, any), %{in: :vars, name: "x"})

    assert_raise ArgumentError, ~r/a reads_any step names each body it reads/, fn ->
      Inputs.read(Inputs.new(view, any), request_body)
    end

    named = %{any | reads: [%{location: request_body, at: []}]}

    assert {:error, "the request body is not held"} =
             Inputs.read(Inputs.new(view, named), request_body)
  end
end
