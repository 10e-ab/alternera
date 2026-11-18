defmodule AlterneraProxy.Pipelines.ApiDefinitions.DriftFixTest do
  @moduledoc """
  The fixes of a drift report (`ApiDefinitions.DriftFix`) over real
  pipelines and definitions: which sides each drifting fact offers and
  suggests, the definition's text written in place, the pipeline maps
  changed, and a fixed definition saved and reported again without drift.
  """

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions.Drift
  alias AlterneraProxy.Pipelines.ApiDefinitions.DriftFix
  alias AlterneraProxy.Pipelines.ApiDefinitions.SourceText
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.YamlSource
  alias AlterneraProxy.Plugins.ValidateApi
  alias AlterneraProxy.TestHelpers

  @host "shop.example.com"
  @other %{"type" => "object", "required" => ["sku"]}

  setup do
    tenant = TestHelpers.create_tenant()
    user = TestHelpers.create_user(%{current_tenant_id: tenant.id})
    {:ok, tenant: tenant, user: user}
  end

  defp pipeline!(ctx, name, conditions, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: name,
          host_pattern: @host,
          priority: 100,
          conditions: conditions,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        attrs
      ),
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create!(tenant: ctx.tenant.id)
  end

  defp method(m), do: %{"type" => "method", "operator" => "equals", "value" => m}
  defp template(t), do: %{"type" => "path", "operator" => "template", "pattern" => t}
  defp header(name), do: %{"type" => "header", "name" => name, "operator" => "exists"}

  defp choice(id, conditions),
    do: %{
      "id" => id,
      "type" => "choice",
      "branches" => [%{"when" => conditions, "steps" => []}],
      "otherwise" => []
    }

  defp validate(id, settings), do: %{"id" => id, "plugin" => "validate", "settings" => settings}
  defp respond(id, settings), do: %{"id" => id, "plugin" => "respond", "settings" => settings}

  # A source with comments, so the tests see what an edit keeps.
  defp definition!(ctx, operation_yaml) do
    create_source!(ctx, """
    openapi: 3.1.0
    # The shop's API
    info:
      title: Shop
      version: "1"
    paths:
      /orders/{id}:
        # One order
        get:
    #{indent(operation_yaml, 6)}
    """)
  end

  defp create_source!(ctx, source) do
    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: ctx.tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: [@host],
          source: source
        },
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    definition
  end

  defp indent(text, n),
    do:
      text
      |> String.trim_trailing()
      |> String.split("\n")
      |> Enum.map_join("\n", &(String.duplicate(" ", n) <> &1))

  defp report!(definition, side \\ :saved) do
    {:ok, report} = Drift.report(definition, side: side)
    report
  end

  defp item(items, fact), do: Enum.find(items, &(&1.fact == fact))
  defp option(item, side), do: Enum.find(item.options, &(&1.side == side))

  defp save_source!(ctx, definition, source) do
    {:ok, saved} =
      ApiDefinition.update(definition, %{source: source}, actor: ctx.user, tenant: ctx.tenant.id)

    saved
  end

  defp facts(report, key) do
    report.operations |> Enum.find(&(&1.operation.key == key)) |> Map.fetch!(:facts)
  end

  test "a differing name offers both sides and suggests the definition", ctx do
    pipeline!(ctx, "Read order", [method("GET"), template("/orders/{id}")])

    definition =
      definition!(ctx, """
      operationId: getOrder
      parameters:
        - {name: id, in: path, required: true}
      responses:
        "200": {description: ok}
      """)

    items = DriftFix.suggest(definition, report!(definition))
    name = item(items, :name)

    assert name.suggested == :definition
    assert option(name, :definition).title =~ "Read order"
    assert option(name, :pipeline).title =~ "getOrder"

    {:ok, plan} = DriftFix.plan(definition, report!(definition), [option(name, :definition).id])

    # In place: the comments above and around the operation stay.
    assert plan.source =~ "# The shop's API"
    assert plan.source =~ "# One order"
    assert plan.source =~ "operationId: Read order"
    assert plan.pipelines == []

    saved = save_source!(ctx, definition, plan.source)
    refute Enum.any?(facts(report!(saved), "GET /orders/{id}"), &(&1.status != :same))
  end

  test "the pipeline side of a name renames the pipeline", ctx do
    pipeline = pipeline!(ctx, "Read order", [method("GET"), template("/orders/{id}")])

    definition =
      definition!(ctx, """
      operationId: getOrder
      parameters:
        - {name: id, in: path, required: true}
      responses:
        "200": {description: ok}
      """)

    report = report!(definition)
    id = report |> then(&DriftFix.suggest(definition, &1)) |> item(:name) |> option(:pipeline)

    {:ok, plan} = DriftFix.plan(definition, report, [id.id])

    assert plan.source == nil
    assert [%{pipeline: %{id: pipeline_id}, changed: %{name: "getOrder"}}] = plan.pipelines
    assert pipeline_id == pipeline.id
  end

  test "a request schema that differs suggests the pipeline: Validate API definition replaces Validate JSON",
       ctx do
    pipeline!(ctx, "Create order", [method("POST"), template("/orders/{id}")], %{
      before: [validate("check", %{"schema" => @other, "on_invalid" => "fail"})]
    })

    definition =
      create_source!(ctx, """
      openapi: 3.1.0
      info: {title: Shop, version: "1"}
      paths:
        /orders/{id}:
          post:
            parameters:
              - {name: id, in: path, required: true}
            requestBody:
              content:
                application/json:
                  schema: {type: object, required: [id]}
            responses:
              "200": {description: ok}
      """)

    report = report!(definition)
    body = definition |> DriftFix.suggest(report) |> item(:request_body)

    assert body.suggested == :pipeline
    assert option(body, :definition)
    pipeline_option = option(body, :pipeline)

    {:ok, plan} = DriftFix.plan(definition, report, [pipeline_option.id])
    assert [%{changed: changed}] = plan.pipelines

    assert [
             %{
               "id" => "check",
               "plugin" => "validate_api",
               "settings" => %{
                 "api_definition" => "Shop",
                 "path" => false,
                 "query" => false,
                 "headers" => false,
                 "on_invalid" => "fail"
               }
             }
           ] = changed.before

    # The other way: the step's schema written into the definition.
    {:ok, plan} = DriftFix.plan(definition, report, [option(body, :definition).id])
    {:ok, document, _text} = YamlSource.read(plan.source)

    assert get_in(document, [
             "paths",
             "/orders/{id}",
             "post",
             "requestBody",
             "content",
             "application/json",
             "schema"
           ]) == @other
  end

  test "statuses and parameters the chain has are added to the definition", ctx do
    pipeline!(ctx, "Read order", [method("GET"), template("/orders/{id}")], %{
      before: [
        choice("by-shop", [header("X-Shop")]),
        respond("gone", %{"status" => 410, "body" => "{}", "content_type" => "application/json"})
      ]
    })

    definition =
      definition!(ctx, """
      operationId: Read order
      parameters:
        - {name: id, in: path, required: true}
      responses:
        "200": {description: ok}
      """)

    report = report!(definition)
    items = DriftFix.suggest(definition, report)
    answers = item(items, :answers)
    parameters = item(items, :parameters)

    assert answers.suggested == :definition
    assert option(answers, :definition).title =~ "410"

    # The detail says what is written; what is left to do by hand is apart.
    assert option(answers, :definition).detail ==
             "Writes the 410 response (Gone) with the content type the Respond step names."

    assert option(answers, :definition).manual == [
             "Add a schema to the content: it is written without one."
           ]

    assert option(parameters, :definition).manual == []
    assert option(answers, :pipeline) == nil
    assert option(parameters, :definition).title =~ "header X-Shop"

    {:ok, plan} =
      DriftFix.plan(definition, report, [
        option(answers, :definition).id,
        option(parameters, :definition).id
      ])

    saved = save_source!(ctx, definition, plan.source)

    assert saved.document["paths"]["/orders/{id}"]["get"]["responses"]["410"] == %{
             "description" => "Gone",
             "content" => %{"application/json" => %{}}
           }

    assert %{"name" => "X-Shop", "in" => "header"} =
             List.last(saved.document["paths"]["/orders/{id}"]["get"]["parameters"])

    assert Enum.all?(facts(report!(saved), "GET /orders/{id}"), &(&1.status == :same))
  end

  test "path parameters have no fix and say why", ctx do
    pipeline!(ctx, "Read order", [method("GET"), template("/orders/{order}")])

    definition =
      definition!(ctx, """
      operationId: Read order
      parameters:
        - {name: id, in: path, required: true}
      responses:
        "200": {description: ok}
      """)

    params = definition |> DriftFix.suggest(report!(definition)) |> item(:path_params)
    assert params.options == []
    assert params.suggested == nil
    assert params.reason =~ "every operation under it"
  end

  test "an option no longer offered, and a fact with both sides chosen, are skipped", ctx do
    pipeline!(ctx, "Read order", [method("GET"), template("/orders/{id}")])

    definition =
      definition!(ctx, """
      operationId: getOrder
      parameters:
        - {name: id, in: path, required: true}
      responses:
        "200": {description: ok}
      """)

    report = report!(definition)
    name = definition |> DriftFix.suggest(report) |> item(:name)
    both = Enum.map(name.options, & &1.id)

    {:ok, plan} = DriftFix.plan(definition, report, ["GET /gone|name|definition" | both])

    assert plan.applied == []
    assert plan.source == nil and plan.pipelines == []
    reasons = Map.new(plan.skipped, &{&1.id, &1.reason})
    assert reasons["GET /gone|name|definition"] =~ "no longer offered"
    assert Enum.all?(both, &(reasons[&1] =~ "both sides"))
  end

  test "the live side offers nothing", ctx do
    pipeline!(ctx, "Read order", [method("GET"), template("/orders/{id}")])

    definition =
      definition!(ctx, """
      operationId: getOrder
      responses:
        "200": {description: ok}
      """)

    assert DriftFix.suggest(definition, %{report!(definition) | side: :live}) == []
  end

  test "a response schema that differs: the After check is replaced, status check off", ctx do
    pipeline!(ctx, "Read order", [method("GET"), template("/orders/{id}")], %{
      after: [validate("out", %{"schemas" => %{"200" => @other}})]
    })

    definition =
      definition!(ctx, """
      operationId: Read order
      parameters:
        - {name: id, in: path, required: true}
      responses:
        "200":
          description: ok
          content:
            application/json:
              schema: {type: object, required: [id]}
      """)

    report = report!(definition)
    responses = definition |> DriftFix.suggest(report) |> item(:responses)
    assert responses.suggested == :pipeline

    {:ok, plan} = DriftFix.plan(definition, report, [option(responses, :pipeline).id])

    assert [%{changed: %{after: [%{"id" => "out", "plugin" => "validate_api"} = step]}}] =
             plan.pipelines

    assert step["settings"] == %{
             "api_definition" => "Shop",
             "status" => false,
             "headers" => false
           }

    # A response step takes only a response's checks: no path or query.
    assert {:ok, _} = ValidateApi.init(Map.put(step["settings"], "direction", "response"))

    {:ok, plan} = DriftFix.plan(definition, report, [option(responses, :definition).id])
    saved = save_source!(ctx, definition, plan.source)

    assert get_in(saved.document, [
             "paths",
             "/orders/{id}",
             "get",
             "responses",
             "200",
             "content",
             "application/json",
             "schema"
           ]) == @other

    assert saved.document["paths"]["/orders/{id}"]["get"]["responses"]["200"]["description"] ==
             "ok"
  end

  test "a request schema nothing checks offers to add a check under a free id", ctx do
    pipeline!(ctx, "Create order", [method("POST"), template("/orders/{id}")], %{
      after: [validate("check-api-request", %{"schema" => @other, "on_invalid" => "continue"})]
    })

    definition =
      create_source!(ctx, """
      openapi: 3.1.0
      info: {title: Shop, version: "1"}
      paths:
        /orders/{id}:
          post:
            operationId: Create order
            parameters:
              - {name: id, in: path, required: true}
            requestBody:
              content:
                application/json:
                  schema: {type: object, required: [id]}
            responses:
              "200": {description: ok}
      """)

    report = report!(definition)
    body = definition |> DriftFix.suggest(report) |> item(:request_body)

    # Adding a check refuses traffic that passes today: not suggested.
    assert body.suggested == nil
    assert option(body, :definition) == nil

    {:ok, plan} = DriftFix.plan(definition, report, [option(body, :pipeline).id])

    assert [%{changed: %{before: [%{"id" => "check-api-request-2"} = step]}}] = plan.pipelines
    assert step["plugin"] == "validate_api"
    assert step["settings"]["api_definition"] == "Shop"
  end

  test "scopes go on the document's only OAuth scheme", ctx do
    pipeline!(ctx, "Read order", [method("GET"), template("/orders/{id}")], %{
      access_scopes: ["orders:read"]
    })

    definition =
      create_source!(ctx, """
      openapi: 3.1.0
      info: {title: Shop, version: "1"}
      paths:
        /orders/{id}:
          get:
            operationId: Read order
            parameters:
              - {name: id, in: path, required: true}
            responses:
              "200": {description: ok}
      components:
        securitySchemes:
          shop:
            type: oauth2
            flows:
              clientCredentials:
                tokenUrl: https://shop.example.com/token
                scopes: {"orders:read": read}
      """)

    report = report!(definition)
    security = definition |> DriftFix.suggest(report) |> item(:security)
    assert option(security, :pipeline) == nil

    {:ok, plan} = DriftFix.plan(definition, report, [option(security, :definition).id])
    saved = save_source!(ctx, definition, plan.source)

    assert saved.document["paths"]["/orders/{id}"]["get"]["security"] == [
             %{"shop" => ["orders:read"]}
           ]

    assert Enum.all?(facts(report!(saved), "GET /orders/{id}"), &(&1.status == :same))
  end

  test "two operations of one pipeline: clashing fixes are refused, equal ones applied once",
       ctx do
    pipeline!(ctx, "Order", [
      %{"type" => "method", "operator" => "equals", "value" => ["GET", "DELETE"]},
      template("/orders/{id}")
    ])

    definition =
      create_source!(ctx, """
      openapi: 3.1.0
      info: {title: Shop, version: "1"}
      paths:
        /orders/{id}:
          parameters:
            - {name: id, in: path, required: true}
          get:
            operationId: readOrder
            summary: An order
            responses:
              "200": {description: ok}
          delete:
            operationId: deleteOrder
            summary: An order
            responses:
              "204": {description: gone}
      """)

    report = report!(definition)
    items = DriftFix.suggest(definition, report)
    names = Enum.filter(items, &(&1.fact == :name))
    summaries = Enum.filter(items, &(&1.fact == :summary))
    assert length(names) == 2

    # Two renames to different names, and the same operationId twice.
    for side <- [:pipeline, :definition] do
      ids = Enum.map(names, &option(&1, side).id)
      {:ok, plan} = DriftFix.plan(definition, report, ids)
      assert plan.applied == []
      assert Enum.all?(plan.skipped, &(&1.reason =~ "same place"))
    end

    # The same description from both: set once.
    {:ok, plan} =
      DriftFix.plan(definition, report, Enum.map(summaries, &option(&1, :pipeline).id))

    assert length(plan.applied) == 2
    assert [%{changed: %{description: "An order"}}] = plan.pipelines
  end

  test "an operation behind a $ref says so", ctx do
    pipeline!(ctx, "Read order", [method("GET"), template("/orders/{id}")])

    definition =
      create_source!(ctx, """
      openapi: 3.1.0
      info: {title: Shop, version: "1"}
      paths:
        /orders/{id}:
          $ref: "#/components/pathItems/Order"
      components:
        pathItems:
          Order:
            get:
              operationId: getOrder
              parameters:
                - {name: id, in: path, required: true}
              responses:
                "200": {description: ok}
      """)

    name = definition |> DriftFix.suggest(report!(definition)) |> item(:name)
    assert [%{side: :pipeline}] = name.options

    report = report!(definition)
    {:ok, plan} = DriftFix.plan(definition, report, ["GET /orders/{id}|name|definition"])
    assert plan.applied == []
  end

  describe "SourceText.put_operation_fields/4" do
    @text """
    openapi: 3.1.0
    paths:
      /a:
        get:
          # keep me
          summary: old  # and me? no: the key is rewritten
          responses:
            "200": {description: ok}
      /b:
        get:
          summary: b
    """

    test "writes over a key in place and adds a new one at the end of the operation" do
      {:ok, document, _text} = YamlSource.read(@text)

      text =
        SourceText.put_operation_fields(@text, document, {"/a", "get"}, %{
          "summary" => "new",
          "operationId" => "a"
        })

      assert text =~ "# keep me"
      assert text =~ "summary: new"
      refute text =~ "summary: old"
      assert {:ok, read, _text} = YamlSource.read(text)
      assert read["paths"]["/a"]["get"]["operationId"] == "a"
      assert read["paths"]["/b"]["get"] == %{"summary" => "b"}
    end

    test "a flow-style document is written from the map" do
      text = ~s({"openapi": "3.1.0", "paths": {"/a": {"get": {"summary": "x"}}}})
      {:ok, document, _text} = YamlSource.read(text)

      written =
        SourceText.put_operation_fields(text, document, {"/a", "get"}, %{"summary" => "y"})

      assert {:ok, %{"paths" => %{"/a" => %{"get" => %{"summary" => "y"}}}}, _} =
               YamlSource.read(written)
    end
  end
end
