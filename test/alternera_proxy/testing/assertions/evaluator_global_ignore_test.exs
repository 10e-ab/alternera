defmodule AlterneraProxy.Testing.Assertions.EvaluatorGlobalIgnoreTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.Assertions.Evaluator

  # Tenant-wide ignore paths are folded into the assertions structure before
  # evaluation, so they reach body assertions at any depth without the
  # evaluator or the individual assertion modules knowing tenant rules exist.

  @drifting %{
    "combinator" => "and",
    "enabled" => true,
    "assertions" => [
      %{
        "type" => "response_body",
        "operator" => "equals",
        "enabled" => true,
        "value" => ~s({"ok":true,"created_date":"A"})
      }
    ],
    "groups" => []
  }

  @response %{response_text_body: ~s({"ok":true,"created_date":"B"})}

  describe "global_ignore_fields option" do
    test "without the option the drift still fails" do
      assert {:failure, _} = Evaluator.evaluate(@drifting, %{}, @response)
    end

    test "a tenant-wide path makes it pass" do
      assert {:success, _} =
               Evaluator.evaluate(@drifting, %{}, @response,
                 global_ignore_fields: [%{"path" => "$.created_date"}]
               )
    end

    test "plain string paths work too" do
      assert {:success, _} =
               Evaluator.evaluate(@drifting, %{}, @response,
                 global_ignore_fields: ["$.created_date"]
               )
    end

    test "an unrelated tenant-wide path leaves the failure standing" do
      assert {:failure, _} =
               Evaluator.evaluate(@drifting, %{}, @response,
                 global_ignore_fields: ["$.something_else"]
               )
    end

    test "a genuine difference still fails while a path is globally ignored" do
      response = %{response_text_body: ~s({"ok":false,"created_date":"B"})}

      assert {:failure, _} =
               Evaluator.evaluate(@drifting, %{}, response,
                 global_ignore_fields: ["$.created_date"]
               )
    end

    test "reaches an assertion nested in a group" do
      nested = %{
        "combinator" => "and",
        "enabled" => true,
        "assertions" => [],
        "groups" => [@drifting]
      }

      assert {:failure, _} = Evaluator.evaluate(nested, %{}, @response)

      assert {:success, _} =
               Evaluator.evaluate(nested, %{}, @response,
                 global_ignore_fields: ["$.created_date"]
               )
    end

    test "applies to request body assertions as well" do
      structure = %{
        "combinator" => "and",
        "enabled" => true,
        "assertions" => [
          %{
            "type" => "request_body",
            "operator" => "equals",
            "enabled" => true,
            "value" => ~s({"ok":true,"created_date":"A"})
          }
        ],
        "groups" => []
      }

      request = %{body: ~s({"ok":true,"created_date":"B"})}

      assert {:failure, _} = Evaluator.evaluate(structure, request, %{})

      assert {:success, _} =
               Evaluator.evaluate(structure, request, %{},
                 global_ignore_fields: ["$.created_date"]
               )
    end
  end
end
