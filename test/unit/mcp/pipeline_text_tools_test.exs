defmodule Alternera.Mcp.PipelineTextToolsTest do
  @moduledoc """
  `get_pipeline_text`, `check_pipeline_text`, `save_pipeline_text` and
  `preview_pipeline`'s `text` (`Mcp.PipelineTextTools`): the text reads back to the pipeline it came
  from, an edited text saves, and a text that does not read or does not
  pass the save check is refused with the line of each problem and
  nothing saved.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Mcp.PipelinesTools
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Specs.Library
  alias Alternera.TestHelpers

  @orders """
  name: orders api
  host_pattern: api.shop.example
  implementation:
    - id: upstream
      type: upstream
  """

  setup do
    tenant = TestHelpers.create_tenant()
    %{tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  defp run(ctx, action, args) do
    PipelinesTools
    |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp stored(ctx, id), do: Ash.get!(Pipeline, id, tenant: ctx.tenant.id, authorize?: false)

  defp message({:error, error}), do: Exception.message(error)

  test "a new pipeline is saved from text, and its text reads back the same", ctx do
    assert {:ok, %{saved: true, pipeline_id: id}} =
             run(ctx, :save_pipeline_text, %{text: @orders})

    assert {:ok, %{text: text, updated_at: updated_at}} =
             run(ctx, :get_pipeline_text, %{pipeline_id: id})

    assert text =~ "name: orders api"
    assert text =~ "type: upstream"

    # Saved back unchanged, the pipeline is the same.
    before = stored(ctx, id)

    assert {:ok, %{saved: true}} =
             run(ctx, :save_pipeline_text, %{
               text: text,
               pipeline_id: id,
               expected_updated_at: DateTime.to_iso8601(updated_at)
             })

    after_save = stored(ctx, id)
    assert after_save.implementation == before.implementation
    assert after_save.host_pattern == before.host_pattern
  end

  test "the text of a pipeline that serves a spec comes with the spec; any other without", ctx do
    {:ok, %{pipeline_id: id}} = run(ctx, :save_pipeline_text, %{text: @orders})

    assert {:ok, plain} = run(ctx, :get_pipeline_text, %{pipeline_id: id})
    refute Map.has_key?(plain, :specs)
    refute plain.note =~ "specs"

    {:ok, %{spec: spec}} =
      Library.write_document(ctx.tenant.id, ctx.actor, %{
        name: "Orders",
        summary: "An order reaches the warehouse.",
        headings: [
          %{name: "Sending", scenarios: [%{text: "A paid order is sent", question: "How fast?"}]}
        ]
      })

    {:ok, _} = Library.link(ctx.tenant.id, ctx.actor, spec.id, :pipeline, id)

    assert {:ok, %{specs: specs, note: note, text: text}} =
             run(ctx, :get_pipeline_text, %{pipeline_id: id})

    assert text == plain.text
    assert note =~ "specs is what this pipeline must keep doing: read it first."
    assert specs =~ "The spec the pipeline serves. This is what the pipeline must keep doing."
    assert specs =~ "needs the scenario changed first, by a person"
    assert specs =~ "Spec #{spec.id}:\n# Orders"
    assert specs =~ "- A paid order is sent [question]\n  Question: How fast?"

    # Another tenant's key reads neither the pipeline nor, with it, the spec.
    other = TestHelpers.create_tenant()
    outsider = %{tenant: other, actor: TestHelpers.member_with_key(other, :tenant_admin)}
    assert {:error, _} = run(outsider, :get_pipeline_text, %{pipeline_id: id})
  end

  test "an edited text changes the pipeline", ctx do
    {:ok, %{pipeline_id: id}} = run(ctx, :save_pipeline_text, %{text: @orders})
    {:ok, %{text: text}} = run(ctx, :get_pipeline_text, %{pipeline_id: id})

    # The text has `before: []`: a step list replaces that line.
    edited =
      String.replace(
        text,
        "before: []\n",
        """
        before:
          - id: tag-env
            plugin: set
            configuration:
              values:
                - to:
                    in: request_headers
                    name: X-Env
                  value: staging
        """
      )

    assert {:ok, %{valid: true}} =
             run(ctx, :check_pipeline_text, %{text: edited, pipeline_id: id})

    # A check saves nothing.
    assert stored(ctx, id).before == []

    assert {:ok, %{saved: true}} =
             run(ctx, :save_pipeline_text, %{text: edited, pipeline_id: id})

    assert [%{"id" => "tag-env", "plugin" => "set"}] = stored(ctx, id).before
  end

  test "a text that does not read is refused with its line, nothing saved", ctx do
    text = @orders <> "before:\n  - id: x\n    plugin: no-such-plugin\n"
    result = run(ctx, :save_pipeline_text, %{text: text})

    assert message(result) =~ "does not read as a pipeline"
    assert message(result) =~ ~r/line 7: /
    assert Ash.read!(Pipeline, tenant: ctx.tenant.id, authorize?: false) == []
  end

  test "a key written twice is refused on its second line", ctx do
    result = run(ctx, :check_pipeline_text, %{text: @orders <> "before: []\nbefore: []\n"})
    assert message(result) =~ "line 7: before is written twice (lines 6 and 7)"
  end

  test "a pipeline without tests comes with a test to fill in, refused as it stands", ctx do
    text =
      String.replace(@orders, "implementation:", """
      conditions:
        - {type: method, operator: equals, value: GET}
        - {type: path, operator: template, pattern: "/orders/{id}"}
      implementation:\
      """)

    {:ok, %{pipeline_id: id}} = run(ctx, :save_pipeline_text, %{text: text})

    assert {:ok, %{tests: nil, tests_template: template, note: note}} =
             run(ctx, :get_pipeline_text, %{pipeline_id: id})

    assert template =~ "request: {method: GET, url: http://api.shop.example/orders/1}"
    assert note =~ "pass it as tests"
    # Nothing in it but the upstream: the generic line.
    assert note =~ "get_pipeline_guide with query"

    assert message(
             run(ctx, :check_pipeline_text, %{pipeline_id: id, text: text, tests: template})
           ) =~
             "line 1: This is the template's name"

    named =
      template
      |> String.replace("what this test proves", "orders answer 200")
      |> String.replace(~r/\n.*X-Example.*/, "")

    assert {:ok, %{tests_passed: true}} =
             run(ctx, :check_pipeline_text, %{pipeline_id: id, text: text, tests: named})
  end

  test "a pipeline linked to an exchange gets its test drawn from that exchange", ctx do
    {:ok, %{pipeline_id: id}} = run(ctx, :save_pipeline_text, %{text: @orders})

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        method: "GET",
        url: "http://api.shop.example/orders/1",
        status_code: 200,
        request_headers: %{},
        response_headers: %{"content-type" => "application/json"},
        response_storage_type: :inline_text,
        response_text_body: ~s({"order":{"id":1,"internal_id":"x9"}}),
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    ctx
    |> stored(id)
    |> Ash.Changeset.for_update(:connect_exchange, %{source_exchange_id: exchange.id},
      tenant: ctx.tenant.id,
      authorize?: false
    )
    |> Ash.update!()

    assert {:ok, %{pipeline_id: ^id, tests: tests, exchange: _shown, note: note}} =
             run(ctx, :get_pipeline_text, %{pipeline_id: id})

    assert tests =~ "exchange: #{exchange.id}"
    # A JSON answer names the body recipes.
    assert note =~ "Recipes like this: recipe:remove_a_field_from_a_json_response"
  end

  test "the note names the recipes that do what the pipeline's steps do", ctx do
    text =
      @orders <>
        """
        after:
          - id: drop-server
            plugin: rewrite
            configuration:
              rewrites:
                - {type: headers, remove: [Server]}
        """

    {:ok, %{pipeline_id: id}} = run(ctx, :save_pipeline_text, %{text: text})
    assert {:ok, %{note: note}} = run(ctx, :get_pipeline_text, %{pipeline_id: id})
    assert note =~ "Recipes like this: recipe:remove_a_response_header (Remove a response header)"
    assert note =~ "topic recipe:<slug>"
  end

  test "the note finds steps held inside an around container", ctx do
    text =
      @orders <>
        """
        after:
          - type: around
            plugin: circuit_breaker
            configuration:
              name: orders
            steps:
              - id: drop-server
                plugin: rewrite
                configuration:
                  rewrites:
                    - {type: headers, remove: [Server]}
        """

    {:ok, %{pipeline_id: id}} = run(ctx, :save_pipeline_text, %{text: text})
    assert {:ok, %{note: note}} = run(ctx, :get_pipeline_text, %{pipeline_id: id})
    assert note =~ "recipe:remove_a_response_header"
  end

  test "a save or check without pipeline_id of a stored pipeline's name names its id", ctx do
    {:ok, %{pipeline_id: id}} = run(ctx, :save_pipeline_text, %{text: @orders})

    result = run(ctx, :save_pipeline_text, %{text: @orders})
    assert message(result) =~ "save again with pipeline_id #{id}"

    result = run(ctx, :check_pipeline_text, %{text: @orders})
    assert message(result) =~ "Nothing was checked"
    assert message(result) =~ "call again with pipeline_id #{id}"

    assert {:ok, %{valid: true}} =
             run(ctx, :check_pipeline_text, %{text: @orders, pipeline_id: id})

    copy = String.replace(@orders, "name: orders api", "name: orders api copy")
    assert {:ok, %{saved: true}} = run(ctx, :save_pipeline_text, %{text: copy})
  end

  test "get_pipeline_text without an id names exchange_id", ctx do
    assert message(run(ctx, :get_pipeline_text, %{})) =~ "or exchange_id to start a new pipeline"
  end

  test "tests written into the text are pointed to the tests argument", ctx do
    text = @orders <> "tests:\n  - name: x\n"
    result = run(ctx, :check_pipeline_text, %{text: text})

    assert message(result) =~ ~s(Unknown field "tests")
    assert message(result) =~ "pass them as the tests argument"
  end

  test "a step the save check refuses is named on the line of its id", ctx do
    {:ok, %{pipeline_id: id}} = run(ctx, :save_pipeline_text, %{text: @orders})

    text =
      @orders <>
        """
        before:
          - id: broken
            plugin: script
            configuration:
              language: lua
              source: "return ("
        """

    for action <- [:check_pipeline_text, :save_pipeline_text] do
      result = run(ctx, action, %{text: text, pipeline_id: id})
      assert message(result) =~ "does not pass the save check"
      assert message(result) =~ ~r/line (6|7|8|9|10): Step broken/
    end

    assert stored(ctx, id).before == []
  end

  test "preview_pipeline runs a text, and refuses one that does not read", ctx do
    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        method: "GET",
        url: "https://api.shop.example/orders/7",
        status_code: 200,
        request_headers: %{},
        response_headers: %{},
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    text =
      @orders <>
        """
        before:
          - id: tag-env
            plugin: set
            configuration:
              values:
                - to:
                    in: request_headers
                    name: X-Env
                  value: staging
        """

    assert {:ok, result} =
             run(ctx, :preview_pipeline, %{text: text, exchange_id: exchange.id})

    assert result.match.matched? == true
    assert Jason.encode!(result) =~ "X-Env"

    result = run(ctx, :preview_pipeline, %{text: text <> "  - id: [", exchange_id: exchange.id})
    assert message(result) =~ "nothing was previewed"
    assert message(result) =~ ~r/line \d+: /
  end

  test "a save over a pipeline that changed since it was read is refused", ctx do
    {:ok, %{pipeline_id: id}} = run(ctx, :save_pipeline_text, %{text: @orders})
    {:ok, %{text: text}} = run(ctx, :get_pipeline_text, %{pipeline_id: id})

    result =
      run(ctx, :save_pipeline_text, %{
        text: text,
        pipeline_id: id,
        expected_updated_at: "2020-01-01T00:00:00Z"
      })

    assert {:error, _} = result
  end
end
