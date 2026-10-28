defmodule AlterneraProxy.Pipelines.MatchTestAllowedMethodsTest do
  @moduledoc """
  The 405 recipe end to end: endpoint pipelines that match a path and a
  method, a method-limited wrapper that lists nothing, and one
  last-resort pipeline with no per-API data that answers `405` with
  `Allow` when `req.allowed_methods` is not empty and `404` otherwise. The match tester reports `allowed_methods`; the same pipelines
  compiled answer the same.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.Compiler
  alias AlterneraProxy.Pipelines.Evaluator
  alias AlterneraProxy.Pipelines.MatchTest
  alias AlterneraProxy.Pipelines.Pipeline

  @host "alternera-api.example.test"

  # The last-resort pipeline's Implementation: a script keeps the list as
  # `allow` (nothing when it is empty), a choice answers from it.
  @not_found [
    %{
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => """
        if #req.allowed_methods > 0 then
          return table.concat(req.allowed_methods, ", ")
        end
        """,
        "target" => %{"in" => "vars", "name" => "allow"}
      }
    },
    %{
      "type" => "choice",
      "branches" => [
        %{
          "when" => [%{"type" => "var", "name" => "allow", "operator" => "exists"}],
          "steps" => [
            %{
              "plugin" => "respond",
              "settings" => %{
                "status" => 405,
                "headers" => [%{"name" => "Allow", "value" => "${var.allow}"}],
                "body" => "method not allowed"
              }
            }
          ]
        }
      ],
      "otherwise" => [
        %{"plugin" => "respond", "settings" => %{"status" => 404, "body" => "not found"}}
      ]
    }
  ]

  defp ok, do: [%{"plugin" => "respond", "settings" => %{"status" => 200, "body" => "pong"}}]

  defp definitions do
    [
      %{
        name: "alternera-api · health",
        priority: 50,
        conditions: [
          %{"type" => "path", "operator" => "regex", "pattern" => "/health$"},
          %{"type" => "method", "value" => "GET"}
        ],
        implementation: [%{"id" => "continue", "plugin" => "continue", "settings" => %{}}]
      },
      %{
        name: "translate-sapi · GET /ping",
        priority: 100,
        conditions: [
          %{"type" => "path", "operator" => "equals", "pattern" => "/translate-sapi/v1/ping"},
          %{"type" => "method", "value" => "GET"}
        ],
        implementation: ok()
      },
      %{
        name: "alternera-api · not found",
        priority: 900,
        conditions: [],
        implementation: @not_found
      }
    ]
  end

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()

    for attrs <- definitions() do
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(attrs, %{
          tenant_id: tenant.id,
          host_pattern: @host,
          enabled: true,
          before: [],
          after: []
        })
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    {:ok, tenant: tenant}
  end

  # The answer the cascade made: status and headers.
  defp answer(%{pipeline_result: %{status: :respond, answer: answer}}), do: answer
  defp answer(other), do: flunk("no answer: #{inspect(Map.get(other, :pipeline_result))}")

  test "the match tester: DELETE on a GET path lists GET, an unknown path nothing",
       %{tenant: tenant} do
    assert {:ok, %{allowed_methods: ["GET"]} = result} =
             MatchTest.run(tenant.id, %{
               method: "DELETE",
               url: "https://#{@host}/translate-sapi/v1/ping"
             })

    assert Enum.map(result.pipelines, & &1.name) == ["alternera-api · not found"]
    assert result |> Jason.encode!() |> is_binary()

    assert {:ok, %{allowed_methods: []}} =
             MatchTest.run(tenant.id, %{
               method: "GET",
               url: "https://#{@host}/translate-sapi/v1/nope"
             })

    assert {:ok, %{allowed_methods: []}} =
             MatchTest.run(tenant.id, %{
               method: "DELETE",
               url: "https://#{@host}/other-api/v1/health"
             })
  end

  test "interpreted and compiled answer 405 with Allow: GET, and 404", %{tenant: tenant} do
    pipelines =
      for attrs <- definitions() do
        %{
          "id" => Ecto.UUID.generate(),
          "name" => attrs.name,
          "enabled" => true,
          "priority" => attrs.priority,
          "host_pattern" => @host,
          "conditions" => attrs.conditions,
          "before" => [],
          "implementation" => attrs.implementation,
          "after" => []
        }
      end

    {:ok, compiled} = Compiler.compile_pipelines(tenant.id, pipelines, version: 1)

    for mode <- [:interpreted, {:compiled, compiled.module_name, 1}] do
      request = fn method, path ->
        %{
          tenant_id: tenant.id,
          method: method,
          path: path,
          host: @host,
          scheme: "https",
          port: 443,
          url: "https://#{@host}#{path}",
          query_string: "",
          headers: %{},
          request_id: "req-1",
          client_ip: "127.0.0.1"
        }
      end

      {:ok, not_allowed, _} =
        Evaluator.evaluate(request.("DELETE", "/translate-sapi/v1/ping"), tenant.id, nil,
          evaluation_mode: mode
        )

      assert %{status: 405} = response = answer(not_allowed), "#{inspect(mode)}"
      assert allow_header(response) == "GET"

      {:ok, not_found, _} =
        Evaluator.evaluate(request.("GET", "/translate-sapi/v1/nope"), tenant.id, nil,
          evaluation_mode: mode
        )

      assert %{status: 404} = response = answer(not_found), "#{inspect(mode)}"
      assert allow_header(response) == nil

      {:ok, found, _} =
        Evaluator.evaluate(request.("GET", "/translate-sapi/v1/ping"), tenant.id, nil,
          evaluation_mode: mode
        )

      assert %{status: 200} = answer(found)

      # The GET-only health wrapper continues, it answers no path: no 405.
      {:ok, wrapped, _} =
        Evaluator.evaluate(request.("DELETE", "/other-api/v1/health"), tenant.id, nil,
          evaluation_mode: mode
        )

      assert %{status: 404} = answer(wrapped), "#{inspect(mode)}"
    end
  end

  defp allow_header(%{headers: headers}) do
    Enum.find_value(headers, fn {name, value} ->
      if String.downcase(name) == "allow", do: value
    end)
  end
end
