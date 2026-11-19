defmodule AlterneraProxy.Testing.AssertionSchemasTest do
  @moduledoc """
  A `json_schema` assertion that names a registry schema
  (`Testing.AssertionSchemas`): resolved before it runs, failing when the
  schema cannot be read, refused on save when the name does not exist,
  and counted as a use of the schema, so the schema cannot be deleted
  from under it.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.Archive
  alias AlterneraProxy.ExportImport.Importer
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxy.Pipelines.SchemaRegistry.UsedBy
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.Assertions.Evaluator
  alias AlterneraProxy.Testing.Assertions.RequestBodyAssertion
  alias AlterneraProxy.Testing.AssertionSchemas
  alias AlterneraProxy.Testing.PipelineTest
  alias AlterneraProxy.Testing.PipelineTests
  alias AlterneraProxy.Testing.Test, as: TestResource
  alias AlterneraProxy.Testing.TestExecutor
  alias AlterneraProxyWeb.Live.Shared.TestExecutionView

  @order %{"type" => "object", "required" => ["id"]}

  setup do
    {:ok, _pid} = SettingsCache.start_test_instance(self())

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, is_super_admin: true})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    %{tenant: tenant, user: user}
  end

  defp schema!(ctx, name, body) do
    {:ok, schema} =
      Schema.create(%{tenant_id: ctx.tenant.id, name: name, body: body},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    schema
  end

  defp tree(schema, type \\ "response_body"),
    do: %{
      "combinator" => "and",
      "assertions" => [
        %{
          "id" => "a1",
          "type" => type,
          "operator" => "json_schema",
          "schema" => schema,
          "enabled" => true
        }
      ]
    }

  defp ref(name), do: %{"$ref" => "registry:" <> name}

  defp mock(ctx, assertions) do
    TestResource
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        name: "Orders mock",
        type: :mock,
        status_code: 200,
        assertions: assertions
      },
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create(tenant: ctx.tenant.id)
  end

  defp pipeline!(ctx) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: ctx.tenant.id,
      name: "Orders",
      host_pattern: "orders.example.com",
      priority: 100,
      implementation: [%{"id" => "upstream", "type" => "upstream"}]
    })
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
  end

  defp pipeline_test(ctx, pipeline, expectations) do
    PipelineTest
    |> Ash.Changeset.for_create(:create, %{
      pipeline_id: pipeline.id,
      name: "Answers an order",
      input: %{"method" => "GET", "url" => "http://orders.example.com/o", "headers" => %{}},
      expectations: expectations
    })
    |> Ash.Changeset.force_change_attribute(:tenant_id, ctx.tenant.id)
    |> Ash.create(tenant: ctx.tenant.id, authorize?: false)
  end

  defp message({:error, %Ash.Error.Invalid{errors: errors}}),
    do: Enum.map_join(errors, "; ", &Exception.message/1)

  defp evaluate(tree, body),
    do: Evaluator.evaluate(tree, %{}, %{response_text_body: body})

  describe "resolve/3" do
    test "embeds the schema an assertion names, which then judges the body", ctx do
      schema!(ctx, "orders/Order", @order)
      resolved = AssertionSchemas.resolve(tree(ref("orders/Order")), ctx.tenant.id, :newest)

      assert {:success, _} = evaluate(resolved, ~s({"id": 1}))
      assert {:failure, _} = evaluate(resolved, ~s({"name": "x"}))
    end

    test "an assertion whose schema is missing fails, naming it", ctx do
      resolved = AssertionSchemas.resolve(tree(ref("orders/Gone")), ctx.tenant.id, :newest)

      assert {:failure, %{assertions: [result]}} = evaluate(resolved, ~s({"id": 1}))
      assert inspect(result) =~ "orders/Gone"
    end

    test "unresolved, the assertion fails rather than passing everything" do
      assert {:failure, _} = evaluate(tree(ref("orders/Order")), ~s({"id": 1}))
    end

    test "a tree that names no registry schema is handed back as it is", ctx do
      tree = tree(@order)
      assert AssertionSchemas.resolve(tree, ctx.tenant.id, :newest) == tree
      assert AssertionSchemas.references(tree) == []
    end

    test "a pipeline test's input carries its expectations resolved", ctx do
      schema!(ctx, "orders/Order", @order)
      {:ok, test} = pipeline_test(ctx, pipeline!(ctx), tree(ref("orders/Order")))

      %{expectations: %{"assertions" => [assertion]}} =
        PipelineTests.test_input(test, ctx.tenant.id)

      assert %{"definitions" => %{"registry:orders/Order" => _}} = assertion["schema"]
      refute Map.has_key?(assertion, "schema_error")
    end
  end

  describe "a save" do
    test "a mock naming a schema that does not exist is refused", ctx do
      result = mock(ctx, tree(ref("orders/Gone")))
      assert message(result) =~ "orders/Gone"
    end

    test "a pipeline test naming a schema that does not exist is refused", ctx do
      result = pipeline_test(ctx, pipeline!(ctx), tree(ref("orders/Gone")))
      assert message(result) =~ "orders/Gone"
    end

    test "a schema that exists, or one written in, saves", ctx do
      schema!(ctx, "orders/Order", @order)
      assert {:ok, _} = mock(ctx, tree(ref("orders/Order")))
      assert {:ok, _} = mock(ctx, tree(%{"type" => "object", "required" => 7}))
    end
  end

  describe "uses" do
    test "tests and pipeline tests that name a schema use it, and it cannot be deleted", ctx do
      order = schema!(ctx, "orders/Order", @order)
      pipeline = pipeline!(ctx)
      {:ok, mock} = mock(ctx, tree(ref("orders/Order")))
      {:ok, test} = pipeline_test(ctx, pipeline, tree(ref("orders/Order")))

      assert {:ok, uses} = UsedBy.of(ctx.tenant.id, "orders/Order")

      assert %{kind: :test, test_id: mock.id, test_name: "Orders mock"} in uses

      assert %{
               kind: :pipeline_test,
               test_id: test.id,
               test_name: "Answers an order",
               pipeline_id: pipeline.id,
               pipeline_name: "Orders"
             } in uses

      result = Schema.destroy(order, actor: ctx.user, tenant: ctx.tenant.id)
      assert message(result) =~ "test Orders mock"
      assert message(result) =~ "pipeline test Answers an order of Orders"
    end
  end

  describe "the run paths" do
    defp request(ctx, body),
      do: %{
        method: "POST",
        url: "http://orders.example.com/orders",
        headers: %{"content-type" => "application/json"},
        host: "orders.example.com",
        path: "/orders",
        query_string: nil,
        query_params: %{},
        scheme: "http",
        port: 80,
        client_ip: "127.0.0.1",
        tenant_id: ctx.tenant.id,
        body: body
      }

    defp mock_failed?(ctx, mock, body) do
      {:ok, response} = TestExecutor.execute_mock(mock, request(ctx, body), ctx.tenant.id)
      response.metadata.assertion_failed
    end

    test "a mock's request assertion reads the schema, and a save reaches the next request",
         ctx do
      order = schema!(ctx, "orders/Order", @order)

      {:ok, mock} =
        mock(ctx, %{"request" => tree(ref("orders/Order"), "request_body")})

      refute mock_failed?(ctx, mock, ~s({"id": 1}))
      assert mock_failed?(ctx, mock, ~s({"name": "x"}))

      assert [{_key, %{} = cached}] =
               :ets.lookup(:pipelines_cache, {ctx.tenant.id, :assertion_schemas})

      assert map_size(cached) == 1

      # The schema now also requires a name: the cached closure is dropped
      # with the tenant's pipelines (`Pipelines.Cache.clear/2`).
      {:ok, _} =
        Schema.update(order, %{body: Map.put(@order, "required", ["id", "name"])},
          actor: ctx.user,
          tenant: ctx.tenant.id
        )

      assert mock_failed?(ctx, mock, ~s({"id": 1}))
      refute mock_failed?(ctx, mock, ~s({"id": 1, "name": "x"}))
    end

    test "a mock whose schema is gone fails its assertion, naming the schema", ctx do
      {:ok, mock} = mock(ctx, %{})
      mock = %{mock | assertions: %{"request" => tree(ref("orders/Gone"), "request_body")}}

      {:ok, response} = TestExecutor.execute_mock(mock, request(ctx, ""), ctx.tenant.id)
      assert response.metadata.assertion_failed
      assert inspect(response.metadata.assertion_results) =~ "orders/Gone"
    end

    test "a spy's response assertion reads the schema", ctx do
      schema!(ctx, "orders/Order", @order)

      spy = %{
        id: Ecto.UUID.generate(),
        name: "orders spy",
        environment_id: nil,
        assertions: tree(ref("orders/Order"))
      }

      evaluate = fn body ->
        response = %{status: 200, headers: %{"content-type" => "application/json"}, body: body}

        spy
        |> TestExecutor.evaluate_assertions_post_response(
          request(ctx, ""),
          response,
          1_000,
          ctx.tenant.id
        )
        |> elem(0)
      end

      assert evaluate.(~s({"id": 1})) == :success
      assert evaluate.(~s({"name": "x"})) == :failure
    end

    test "a failed execution's re-check reads the schema as it is now", ctx do
      schema!(ctx, "orders/Order", @order)
      {:ok, mock} = mock(ctx, tree(ref("orders/Order")))

      execution = fn actual ->
        %{
          test: mock,
          assertion_results: [%{"assertion_id" => "a1", "passed" => false, "actual" => actual}]
        }
      end

      assert TestExecutionView.assertion_states(execution.(~s({"id": 1}))) == %{"a1" => :passing}

      assert TestExecutionView.assertion_states(execution.(~s({"name": "x"}))) == %{
               "a1" => :failing
             }
    end
  end

  describe "an empty body" do
    test "a request assertion whose schema was not read says so, not that the body is empty" do
      config = %{"operator" => "json_schema", "schema" => ref("orders/Gone")}

      assert {:error, "Schema error: it names registry:orders/Gone, which was not read"} =
               RequestBodyAssertion.evaluate(
                 config,
                 %{body: ""},
                 %{}
               )
    end
  end

  describe "an import" do
    defp file(ctx, tests, schemas) do
      {:ok, zip} =
        Archive.create_archive(tests, [], ctx.tenant,
          include_settings: false,
          schemas: schemas
        )

      zip
    end

    defp preview_errors(yaml, tenant, user) do
      {:ok, preview} = Importer.validate(yaml, tenant.id, actor: user)
      Enum.join(preview.errors, "\n")
    end

    test "the preview refuses a test whose schema neither the target nor the file holds",
         ctx do
      order = schema!(ctx, "orders/Order", @order)
      {:ok, mock} = mock(ctx, %{"request" => tree(ref("orders/Order"), "request_body")})

      target = create_tenant()
      target_user = create_user(%{current_tenant_id: target.id, is_super_admin: true})

      assert preview_errors(file(ctx, [mock], []), target, target_user) =~
               ~s(Test "Orders mock": a json_schema assertion's schema: no schema named orders/Order)

      refute preview_errors(file(ctx, [mock], [order]), target, target_user) =~ "orders/Order"
    end
  end
end
