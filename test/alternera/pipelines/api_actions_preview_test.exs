defmodule Alternera.Pipelines.ApiActionsPreviewTest do
  @moduledoc """
  `ApiActions.preview/2`, which the MCP tool `preview_pipeline` and the
  JSON:API route `POST …/pipelines/preview` run: the editor's preview of a
  stored or unsaved pipeline against a recorded exchange, masked for the
  caller and JSON-ready. It sends, records and writes nothing.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Pipelines.ApiActions
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Preview
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.StoreConfig
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Settings.Defaults
  alias Alternera.TestHelpers

  @header %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-Added" => "yes"}}]}
  }

  # The pivot that sends the request on to the upstream.
  @upstream %{"id" => "upstream", "type" => "upstream"}

  setup do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)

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

    # Any limit may bypass, one above the in-memory hold and 0 included.
    large = Defaults.in_memory_hold_max_bytes() + 1

    for limit <- [large, 0] do
      assert {:ok, _result} =
               ApiActions.preview(
                 Map.merge(args, %{body_max_bytes: limit, over_limit: "bypass"}),
                 context
               )
    end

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

  describe "who may preview what" do
    # A Set step that copies a masked header to a name no mask list holds:
    # the result is masked by position, so this would show the value.
    @copy %{
      "plugin" => "set",
      "settings" => %{
        "values" => [
          %{
            "to" => %{"in" => "request_headers", "name" => "x-a"},
            "value" => "${request.headers.authorization}"
          }
        ]
      }
    }

    setup %{tenant: tenant} do
      exchange =
        HttpExchange
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://preview.example.test/secret",
          status_code: 200,
          request_headers: %{"authorization" => "Bearer s3cr3t-token"},
          response_headers: %{},
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      {:ok, secret: exchange}
    end

    defp context_of(tenant, role, key_role \\ nil),
      do: %{actor: TestHelpers.member_with_key(tenant, role, key_role), tenant: tenant.id}

    test "an unsaved pipeline's steps: only who may create pipelines",
         %{tenant: tenant, secret: exchange} do
      args = %{
        exchange_id: exchange.id,
        host_pattern: "preview.example.test",
        before: [@copy],
        implementation: [@upstream]
      }

      for {role, key_role} <- [
            {:log_viewer, nil},
            # The key's role is the floor, whatever its owner's.
            {:tenant_admin, :log_viewer}
          ] do
        context = context_of(tenant, role, key_role)

        assert {:error, %Ash.Error.Forbidden.Policy{}} = ApiActions.preview(args, context)

        assert {:error, %Ash.Error.Forbidden.Policy{}} =
                 ApiActions.preview(args, context, outcomes_only: true)
      end

      assert {:ok, _result} = ApiActions.preview(args, context_of(tenant, :tenant_admin))
      assert {:ok, _result} = ApiActions.preview(args, context_of(tenant, :developer))
    end

    test "a stored pipeline with fields or a draft given: only who may update it",
         %{tenant: tenant, secret: exchange} do
      pipeline = create_pipeline(tenant, %{before: [@header], implementation: [@upstream]})
      args = %{pipeline_id: pipeline.id, exchange_id: exchange.id}
      viewer = context_of(tenant, :log_viewer)

      assert {:error, %Ash.Error.Forbidden.Policy{}} =
               ApiActions.preview(Map.put(args, :before, [@copy]), viewer)

      assert {:error, %Ash.Error.Forbidden.Policy{}} =
               ApiActions.preview(args, viewer,
                 draft: %{host_pattern: "preview.example.test", before: [@copy]}
               )

      assert {:error, %Ash.Error.Forbidden.Policy{}} =
               ApiActions.preview(args, context_of(tenant, :tenant_admin, :log_viewer),
                 draft: %{before: [@copy]}
               )

      admin = context_of(tenant, :tenant_admin)
      assert {:ok, _result} = ApiActions.preview(Map.put(args, :before, [@copy]), admin)
    end

    test "the stored pipeline as it is: any member, masked for the caller",
         %{tenant: tenant, secret: exchange} do
      pipeline = create_pipeline(tenant, %{before: [@header], implementation: [@upstream]})
      args = %{pipeline_id: pipeline.id, exchange_id: exchange.id}

      assert {:ok, result} = ApiActions.preview(args, context_of(tenant, :log_viewer))
      assert result.request.after.headers["X-Added"] == "yes"
      refute Jason.encode!(result) =~ "s3cr3t-token"
    end

    # A Store step's get reads the store for real in a preview. What it
    # read from a store marked secret is shown as a recording keeps it.
    test "a stored pipeline's read of a secret store shows the placeholder",
         %{tenant: tenant, secret: exchange} do
      {:ok, _} =
        StoreConfig.upsert(tenant.id, "tokens", %{secret: true},
          authorize?: false,
          tenant: tenant.id
        )

      :ok =
        Store.put(tenant.id, {:named, "tokens"}, "erp", "live-upstream-token-7f3a",
          limits: Store.Limits.new(%{})
        )

      read = %{
        "id" => "read",
        "plugin" => "store",
        "settings" => %{
          "operation" => "get",
          "store" => "tokens",
          "key" => "erp",
          "target" => %{"in" => "vars", "name" => "token"}
        }
      }

      pipeline = create_pipeline(tenant, %{before: [read], implementation: [@upstream]})
      args = %{pipeline_id: pipeline.id, exchange_id: exchange.id}

      for role <- [:log_viewer, :tenant_admin] do
        assert {:ok, result} = ApiActions.preview(args, context_of(tenant, role))
        assert [%{id: "read", outcome: "applied"}] = result.request_outcomes
        refute Jason.encode!(result) =~ "live-upstream-token-7f3a"
      end
    end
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
