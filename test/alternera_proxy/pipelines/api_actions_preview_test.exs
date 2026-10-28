defmodule AlterneraProxy.Pipelines.ApiActionsPreviewTest do
  @moduledoc """
  `ApiActions.preview/2`, which the MCP tool `preview_pipeline` and the
  JSON:API route `POST …/pipelines/preview` run: the editor's preview of a
  stored or unsaved pipeline against a recorded exchange, masked for the
  caller and JSON-ready. It sends, records and writes nothing.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.ApiActions
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Preview
  alias AlterneraProxy.Pipelines.Runner.Error
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxy.TestHelpers

  @header %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-Added" => "yes"}}]}
  }

  # The pivot that sends the request on to the upstream.
  @upstream %{"id" => "upstream", "plugin" => "upstream"}

  setup do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :log_viewer)

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "POST",
        url: "https://preview.example.test/orders/7",
        status_code: 201,
        request_headers: %{"content-type" => "application/json"},
        response_headers: %{"content-type" => "application/json"},
        request_text_body: ~s({"qty":1}),
        request_content_type: "application/json",
        response_text_body: ~s({"ok":true}),
        response_content_type: "application/json",
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok,
     tenant: tenant, actor: actor, exchange: exchange, context: %{actor: actor, tenant: tenant.id}}
  end

  defp create_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "p#{System.unique_integer([:positive])}",
          host_pattern: "preview.example.test"
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  test "an unsaved pipeline against an exchange: the editor's preview, JSON-ready",
       %{exchange: exchange, context: context} do
    args = %{
      exchange_id: exchange.id,
      host_pattern: "preview.example.test",
      before: [@header],
      implementation: [@upstream]
    }

    assert {:ok, result} = ApiActions.preview(args, context)
    assert result |> Jason.encode!() |> is_binary()

    assert result.match.matched? == true
    assert result.request.after.headers["X-Added"] == "yes"
    refute Map.has_key?(result.request.before.headers, "X-Added")
    assert [%{outcome: "applied", plugin: "rewrite"}] = result.request_outcomes
    assert result.exchange == %{id: exchange.id}
  end

  test "a stored pipeline, with a section given replacing its own",
       %{tenant: tenant, exchange: exchange, context: context} do
    pipeline = create_pipeline(tenant, %{before: [@header], implementation: [@upstream]})

    assert {:ok, %{request_outcomes: [_]}} =
             ApiActions.preview(%{pipeline_id: pipeline.id, exchange_id: exchange.id}, context)

    assert {:ok, %{request_outcomes: []}} =
             ApiActions.preview(
               %{pipeline_id: pipeline.id, exchange_id: exchange.id, before: []},
               context
             )
  end

  test "without exchange_id: the linked exchange", %{
    tenant: tenant,
    exchange: exchange,
    context: context
  } do
    pipeline =
      create_pipeline(tenant, %{
        before: [@header],
        implementation: [@upstream],
        source_exchange_id: exchange.id
      })

    assert {:ok, %{exchange: %{id: id}}} =
             ApiActions.preview(%{pipeline_id: pipeline.id}, context)

    assert id == exchange.id
  end

  test "with no exchange to run against: an error that says what to pass", %{context: context} do
    assert {:error, %Ash.Error.Action.InvalidArgument{field: :exchange_id} = error} =
             ApiActions.preview(
               %{host_pattern: "x", before: [@header], implementation: [@upstream]},
               context
             )

    assert Exception.message(error) =~ "pass exchange_id"
  end

  # The preview holds the body as live traffic would, so a limit it is
  # given is checked as a saved one is, never read as a refusal.
  test "body_max_bytes and over_limit given are checked as the pipeline's are",
       %{exchange: exchange, context: context} do
    args = %{exchange_id: exchange.id, host_pattern: "preview.example.test"}

    assert {:error, %Ash.Error.Action.InvalidArgument{field: :over_limit}} =
             ApiActions.preview(Map.put(args, :over_limit, "reject"), context)

    assert {:error, %Ash.Error.Action.InvalidArgument{field: :body_max_bytes}} =
             ApiActions.preview(Map.put(args, :body_max_bytes, -1), context)

    # A limit above what may be held in memory refuses; bypass is refused.
    large = Defaults.in_memory_hold_max_bytes() + 1

    assert {:error, %Ash.Error.Action.InvalidArgument{field: :over_limit}} =
             ApiActions.preview(
               Map.merge(args, %{body_max_bytes: large, over_limit: "bypass"}),
               context
             )

    assert {:ok, _result} = ApiActions.preview(Map.put(args, :body_max_bytes, large), context)
    assert {:ok, _result} = ApiActions.preview(Map.put(args, :body_max_bytes, 0), context)

    assert {:ok, _result} =
             ApiActions.preview(
               Map.merge(args, %{body_max_bytes: 1_024, over_limit: "bypass"}),
               context
             )
  end

  test "an exchange that is not stored: not found", %{context: context} do
    assert {:error, %Ash.Error.Query.NotFound{}} =
             ApiActions.preview(%{exchange_id: Ecto.UUID.generate(), host_pattern: "x"}, context)
  end

  test "a branch taken shows in the outcomes", %{exchange: exchange, context: context} do
    choice = %{
      "type" => "choice",
      "branches" => [
        %{"when" => [%{"type" => "method", "value" => "POST"}], "steps" => [@header]}
      ]
    }

    assert {:ok, %{request_outcomes: outcomes}} =
             ApiActions.preview(
               %{
                 exchange_id: exchange.id,
                 host_pattern: "preview.example.test",
                 before: [choice],
                 implementation: [@upstream]
               },
               context
             )

    assert Enum.any?(outcomes, &(&1[:outcome] == "branched"))
  end

  test "outcomes_only: the match and each step's outcome, no recorded value",
       %{exchange: exchange, context: context} do
    args = %{
      exchange_id: exchange.id,
      host_pattern: "preview.example.test",
      before: [Map.put(@header, "id", "add")],
      implementation: [@upstream]
    }

    assert {:ok, result} = ApiActions.preview(args, context, outcomes_only: true)

    assert result.match == %{matched?: true, host?: true, conditions: []}
    assert [%{id: "add", plugin: "rewrite", outcome: "applied"} = step] = result.request.outcomes
    refute Map.has_key?(step, :summary)
    refute Map.has_key?(step, :error)
    assert result.request.changed.headers_added == ["X-Added"]
    assert result.request.changed.headers_removed == []
    assert result.exchange == %{id: exchange.id}

    # Nothing from the exchange: no head, no body, no URL.
    encoded = Jason.encode!(result)
    refute encoded =~ "orders/7"
    refute encoded =~ "qty"
    refute encoded =~ "application/json"
    refute Map.has_key?(result.request, :before)
    refute Map.has_key?(result.request, :after)
  end

  test "draft: its fields replace the stored pipeline's, a cleared one included",
       %{tenant: tenant, exchange: exchange, context: context} do
    pipeline = create_pipeline(tenant, %{before: [@header], implementation: [@upstream]})
    draft = %{host_pattern: "preview.example.test", before: nil, implementation: [@upstream]}

    assert {:ok, result} =
             ApiActions.preview(
               %{pipeline_id: pipeline.id, exchange_id: exchange.id, before: [@header]},
               context,
               draft: draft
             )

    assert result.request_outcomes == []
    refute Map.has_key?(result.request.after.headers, "X-Added")
  end

  describe "Preview.external/1" do
    test "a skipped body, an error and a binary body become plain data" do
      error = Error.new("failed", "no", step_id: "fail-1")

      result =
        Preview.external(%{
          bodies: %{request: {:skipped, "body transformations are off"}, response: nil},
          request_stop: %{error: error, status: 502},
          raw: <<255, 0, 1>>,
          at: ~U[2026-10-09 10:00:00Z]
        })

      assert result.bodies.request == %{skipped: "body transformations are off"}

      assert result.request_stop.error == %{
               type: "failed",
               message: "no",
               step_id: "fail-1",
               attempt: 1
             }

      assert result.raw == %{base64: Base.encode64(<<255, 0, 1>>)}
      assert result.at == "2026-10-09T10:00:00Z"
      assert Jason.encode!(result)
    end
  end
end
