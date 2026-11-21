defmodule AlterneraProxy.PluginWasmFramework.UsesTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.PluginWasmFramework.Uses

  @declared ~s({"stores": {"sessions": ["get", "put"]}, "pipelines": ["enrich"],
                "variables": ["region"], "secrets": ["api_key"]})

  defp uses, do: elem(Uses.parse([@declared]), 1)

  defp bindings do
    {:ok, bindings} =
      Uses.bindings(%{
        "stores" => %{"sessions" => "checkout"},
        "pipelines" => %{"enrich" => "enrich-order"},
        "variables" => %{"region" => "REGION"},
        "secrets" => %{"api_key" => "API_KEY"}
      })

    bindings
  end

  describe "parse/1" do
    test "reads each kind; no section declares nothing" do
      assert %Uses{stores: %{"sessions" => ["get", "put"]}, pipelines: ["enrich"]} = uses()
      assert {:ok, empty} = Uses.parse([])
      assert Uses.empty?(empty)
    end

    test "refuses what is not a declaration, naming the fault" do
      for {content, words} <- [
            {"[1]", "not a JSON object"},
            {"{", "not valid JSON"},
            {~s({"files": []}), "unknown kind(s): files"},
            {~s({"stores": {"s": ["drop"]}}), "unknown operation(s)"},
            {~s({"stores": {"s": []}}), "must list the operations"},
            {~s({"pipelines": ["a b"]}), "invalid parameter name"},
            {~s({"variables": "x"}), "must be a list of names"}
          ] do
        assert {:error, message} = Uses.parse([content])
        assert message =~ words, "#{content}: #{message}"
      end

      assert {:error, "it has more than one alternera.uses section"} = Uses.parse(["{}", "{}"])
      assert {:error, _too_large} = Uses.parse([String.duplicate(" ", 17 * 1024)])
    end
  end

  test "bindings/1 refuses a name the proxy could not read back" do
    for {kind, real, words} <- [
          {"variables", "region", "no tenant variable name"},
          {"secrets", "{{API_KEY}}", "no tenant secret name"},
          {"stores", "a}}b", "no store name"},
          {"pipelines", "line\nbreak", "no pipeline name"},
          {"pipelines", String.duplicate("p", 256), "at most 255"}
        ] do
      assert {:error, message} = Uses.bindings(%{kind => %{"param" => real}})
      assert message =~ "bindings: #{kind} param", message
      assert message =~ words, message
    end

    assert {:ok, %{pipelines: %{"p" => "Enrich order"}}} =
             Uses.bindings(%{"pipelines" => %{"p" => " Enrich order "}})
  end

  test "check_bindings/2 names every unbound and undeclared parameter" do
    assert Uses.check_bindings(uses(), bindings()) == []

    {:ok, partial} = Uses.bindings(%{"stores" => %{"sessions" => "x", "other" => "y"}})

    assert Uses.check_bindings(uses(), partial) == [
             "Pipeline parameter enrich is not bound to a pipeline",
             "Variable parameter region is not bound to a tenant variable",
             "Secret parameter api_key is not bound to a tenant secret",
             "Store parameter other is bound but the module does not declare it"
           ]
  end

  describe "translate/3" do
    test "swaps the parameter for the bound name" do
      uses = {uses(), bindings()}
      assert {:ok, ["checkout", "k"]} = Uses.translate("store.get", ["sessions", "k"], uses)
      assert {:ok, ["enrich-order", %{}]} = Uses.translate("pipeline.call", ["enrich", %{}], uses)
      assert {:ok, ["REGION"]} = Uses.translate("tenant.var", ["region"], uses)
      assert {:ok, ["API_KEY"]} = Uses.translate("tenant.secret", ["api_key"], uses)
      assert {:ok, ["hello"]} = Uses.translate("log", ["hello"], uses)
    end

    test "refuses an undeclared name, operation or call" do
      uses = {uses(), bindings()}

      assert {:error, "not_declared", "the module does not declare a store parameter other"} =
               Uses.translate("store.get", ["other", "k"], uses)

      assert {:error, "not_declared", message} =
               Uses.translate("store.delete", ["sessions", "k"], uses)

      assert message =~ "delete operation on store parameter sessions"
    end

    test "a declared name left unbound is not_bound" do
      assert {:error, "not_bound", _message} =
               Uses.translate("tenant.var", ["region"], {uses(), %{}})
    end

    test "a module that declares nothing may only log, and the refusal says why" do
      {:ok, empty} = Uses.parse([])
      assert {:ok, ["hi"]} = Uses.translate("log", ["hi"], {empty, %{}})

      assert {:error, "not_declared", message} =
               Uses.translate("store.get", ["s", "k"], {empty, %{}})

      assert message =~ "a strip step may have removed its alternera.uses section"
    end
  end
end
