defmodule AlterneraProxyWeb.JsonApi.PipelineTestsApiTest do
  @moduledoc """
  Spec 067 S11 (T095): pipeline tests on the JSON:API
  (`contracts/json-api.md`). Roles as in the UI, recorded values masked by
  the caller's `MaskingAccess` scope, a saved-pipelines run stored as
  `trigger: :api` and a draft run not stored, the review's verdicts, the
  stored runs, and schedules that work without their licence.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Testing.PipelineTest
  alias AlterneraProxy.Testing.PipelineTestRun
  alias AlterneraProxy.Testing.PipelineTests
  alias AlterneraProxy.Testing.PipelineTestSchedule

  @secret "Bearer s3cret-token"

  setup do
    tenant = create_tenant()
    admin = MaskingFixtures.member(tenant, "tenant_admin")

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "p#{System.unique_integer([:positive])}",
        host_pattern: "parts.example",
        priority: 100,
        implementation: [%{"id" => "up", "type" => "upstream"}],
        after: [
          %{
            "id" => "tag",
            "plugin" => "rewrite",
            "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Part" => "1"}}]}
          }
        ]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    exchange = exchange(tenant, pipeline)
    {:ok, test} = PipelineTests.save_from_exchange(exchange.id, pipeline.id, admin, tenant.id)

    %{tenant: tenant, pipeline: pipeline, saved: test, exchange: exchange}
  end

  defp exchange(tenant, pipeline) do
    ListFixtures.create_http_exchange(tenant, %{
      url: "http://parts.example/parts/1",
      direction: :reverse,
      request_headers: %{"accept" => "application/json", "authorization" => @secret},
      status_code: 200,
      upstream: "called",
      applied_pipeline_ids: [pipeline.id],
      response_headers: %{"content-type" => "application/json"},
      original_response: %{"headers" => %{"content-type" => "application/json"}},
      response_storage_type: :inline_text,
      response_text_body: ~s({"partNo":"1","stock":3}),
      response_body_size: 24
    })
  end

  defp key_conn(conn, tenant, role) do
    user = create_user()
    create_membership(user, tenant, to_string(role))

    {:ok, api_key} =
      AlterneraProxy.Accounts.ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: user.id,
          name: "Key #{System.unique_integer([:positive])}",
          role: role,
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    conn
    |> put_req_header("authorization", "Bearer #{api_key.__metadata__[:plaintext_api_key]}")
    |> put_req_header("content-type", "application/vnd.api+json")
  end

  defp base(ctx), do: "/api/tenants/#{ctx.tenant.id}/pipeline-tests"

  defp body(data), do: Jason.encode!(%{data: data})

  defp drop_header_step(ctx) do
    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{after: []})
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)
  end

  defp runs(ctx), do: Ash.read!(PipelineTestRun, tenant: ctx.tenant.id, authorize?: false)

  describe "reading" do
    test "a log viewer lists the tests without their recorded values", ctx do
      conn = key_conn(ctx.conn, ctx.tenant, :log_viewer)
      json = conn |> get(base(ctx)) |> json_response(200)

      assert %{"count" => 1, "pipeline_tests" => [item]} = json
      assert item["id"] == ctx.saved.id
      assert item["pipeline_id"] == ctx.pipeline.id
      refute Jason.encode!(json) =~ "s3cret"
    end

    test "filters by pipeline and by label", ctx do
      conn = key_conn(ctx.conn, ctx.tenant, :log_viewer)

      assert %{"count" => 0} =
               conn
               |> get(base(ctx), %{"pipeline_id" => Ecto.UUID.generate()})
               |> json_response(200)

      assert %{"count" => 0} =
               build_conn()
               |> key_conn(ctx.tenant, :log_viewer)
               |> get(base(ctx), %{"label" => "team:none"})
               |> json_response(200)
    end

    test "a test admin reads a test masked; a tenant admin reads it whole", ctx do
      masked =
        ctx.conn
        |> key_conn(ctx.tenant, :test_admin)
        |> get("#{base(ctx)}/#{ctx.saved.id}")
        |> json_response(200)

      assert masked["masked"] == true
      refute Jason.encode!(masked) =~ "s3cret"
      assert masked["input"]["url"] == "http://parts.example/parts/1"

      whole =
        build_conn()
        |> key_conn(ctx.tenant, :tenant_admin)
        |> get("#{base(ctx)}/#{ctx.saved.id}")
        |> json_response(200)

      assert whole["input"]["headers"]["authorization"] == @secret
      assert [%{"kind" => "upstream"}] = whole["stubs"]
    end
  end

  describe "writing" do
    test "a test admin saves a test from an exchange; a log viewer may not", ctx do
      data = %{exchange_id: ctx.exchange.id}

      refused =
        ctx.conn
        |> key_conn(ctx.tenant, :log_viewer)
        |> post("#{base(ctx)}/from-exchange", body(data))

      assert refused.status == 403

      json =
        build_conn()
        |> key_conn(ctx.tenant, :test_admin)
        |> post("#{base(ctx)}/from-exchange", body(data))
        |> json_response(201)

      assert json["pipeline_id"] == ctx.pipeline.id
      assert length(Ash.read!(PipelineTest, tenant: ctx.tenant.id, authorize?: false)) == 2
    end

    test "an update names the time it read; a moved test answers 409", ctx do
      conn = key_conn(ctx.conn, ctx.tenant, :test_admin)

      json =
        conn
        |> patch(
          "#{base(ctx)}/#{ctx.saved.id}",
          body(%{name: "Renamed", expected_updated_at: ctx.saved.updated_at})
        )
        |> json_response(200)

      assert json["name"] == "Renamed"

      stale =
        build_conn()
        |> key_conn(ctx.tenant, :test_admin)
        |> patch(
          "#{base(ctx)}/#{ctx.saved.id}",
          body(%{name: "Again", expected_updated_at: ctx.saved.updated_at})
        )

      assert stale.status == 409
    end

    test "an update sets how the staleness check compares the stubs; a bad one is a 400", ctx do
      conn = key_conn(ctx.conn, ctx.tenant, :test_admin)
      owner = ctx.pipeline.id

      json =
        conn
        |> patch(
          "#{base(ctx)}/#{ctx.saved.id}",
          body(%{staleness: %{compare: "full", headers: %{"#{owner}/fetch" => ["ETag"]}}})
        )
        |> json_response(200)

      # Shown with the test's own pipeline as `owner`, as an export writes it.
      assert json["staleness"] == %{
               "compare" => "full",
               "headers" => %{"owner/fetch" => ["etag"]}
             }

      assert %{staleness: %{"headers" => %{(^owner <> "/fetch") => ["etag"]}}} =
               Ash.get!(PipelineTest, ctx.saved.id, tenant: ctx.tenant.id, authorize?: false)

      refused =
        build_conn()
        |> key_conn(ctx.tenant, :test_admin)
        |> patch("#{base(ctx)}/#{ctx.saved.id}", body(%{staleness: %{compare: "values"}}))

      assert refused.status == 400
      assert refused.resp_body =~ "compare is"
    end

    test "deletes a test", ctx do
      conn = key_conn(ctx.conn, ctx.tenant, :test_admin)

      assert %{"deleted" => true} =
               conn |> delete("#{base(ctx)}/#{ctx.saved.id}") |> json_response(200)

      assert Ash.read!(PipelineTest, tenant: ctx.tenant.id, authorize?: false) == []
    end
  end

  describe "running" do
    test "a run on the saved pipelines is stored as the API's", ctx do
      json =
        ctx.conn
        |> key_conn(ctx.tenant, :test_admin)
        |> post("#{base(ctx)}/run", body(%{scope: %{test_id: ctx.saved.id}}))
        |> json_response(201)

      assert %{"run_id" => run_id, "results" => [%{"outcome" => "passed"}]} = json
      assert [%{id: ^run_id, trigger: :api, api_key_name: "Key " <> _}] = runs(ctx)
    end

    test "a draft run is not stored, and its failures show masked values as tokens", ctx do
      json =
        ctx.conn
        |> key_conn(ctx.tenant, :test_admin)
        |> post("#{base(ctx)}/run-draft", body(%{pipeline_id: ctx.pipeline.id, after: []}))
        |> json_response(201)

      assert %{"stored" => false, "results" => [result]} = json
      assert result["outcome"] == "failed"
      # A value the tenant does not mask reads as it is; a masked one, such
      # as the recorded Authorization header, only as its token.
      assert [%{"type" => "response_header", "expected" => "1"} | _] = result["failures"]
      refute Jason.encode!(result) =~ "s3cret"
      assert runs(ctx) == []
    end

    test "a run of a pipeline the tenant does not have is not found, and stores nothing", ctx do
      conn = key_conn(ctx.conn, ctx.tenant, :test_admin)
      scope = %{scope: %{pipeline_id: Ecto.UUID.generate()}}

      assert post(conn, "#{base(ctx)}/run", body(scope)).status == 404
      assert runs(ctx) == []

      draft = %{pipeline_id: Ecto.UUID.generate(), after: []}
      assert post(conn, "#{base(ctx)}/run-draft", body(draft)).status == 404
    end

    test "a log viewer may not run tests", ctx do
      conn = key_conn(ctx.conn, ctx.tenant, :log_viewer)
      assert post(conn, "#{base(ctx)}/run", body(%{scope: %{all: true}})).status == 403
    end
  end

  describe "the review" do
    test "ignorable names the failing header, and ignore makes the test pass", ctx do
      drop_header_step(ctx)
      conn = key_conn(ctx.conn, ctx.tenant, :tenant_admin)

      json = conn |> get("#{base(ctx)}/#{ctx.saved.id}/ignorable") |> json_response(200)
      assert %{"outcome" => "failed", "failures" => [failure]} = json
      assert failure["ignorable"] == [%{"header" => "x-part"}]

      build_conn()
      |> key_conn(ctx.tenant, :tenant_admin)
      |> post("#{base(ctx)}/#{ctx.saved.id}/ignore", body(%{field: %{header: "x-part"}}))
      |> json_response(201)

      assert %{"outcome" => "passed"} =
               build_conn()
               |> key_conn(ctx.tenant, :tenant_admin)
               |> get("#{base(ctx)}/#{ctx.saved.id}/ignorable")
               |> json_response(200)
    end

    test "accept takes a run's result as the expectations", ctx do
      drop_header_step(ctx)

      build_conn()
      |> key_conn(ctx.tenant, :test_admin)
      |> post("#{base(ctx)}/#{ctx.saved.id}/accept", body(%{}))
      |> json_response(201)

      test =
        Ash.get!(PipelineTest, ctx.saved.id,
          tenant: ctx.tenant.id,
          authorize?: false,
          load: :stubs
        )

      assert PipelineTests.run(test, ctx.tenant.id).outcome == :passed
    end

    test "a test admin may not ignore a field tenant-wide", ctx do
      conn = key_conn(ctx.conn, ctx.tenant, :test_admin)

      refused =
        post(
          conn,
          "#{base(ctx)}/#{ctx.saved.id}/ignore",
          body(%{field: %{body_path: "$.stock"}, scope: "tenant"})
        )

      assert refused.status == 403
    end

    test "the history lists the stored results", ctx do
      {:ok, _run, _} = PipelineTests.run_scope(:all, ctx.tenant.id)
      conn = key_conn(ctx.conn, ctx.tenant, :log_viewer)

      assert %{"history" => [%{"outcome" => "passed"}]} =
               conn |> get("#{base(ctx)}/#{ctx.saved.id}/history") |> json_response(200)
    end
  end

  describe "stored runs" do
    test "lists runs and reads one with its results", ctx do
      {:ok, run, _} = PipelineTests.run_scope(:all, ctx.tenant.id)
      conn = key_conn(ctx.conn, ctx.tenant, :log_viewer)
      runs_base = "/api/tenants/#{ctx.tenant.id}/pipeline-test-runs"

      assert %{"runs" => [%{"id" => id}]} = conn |> get(runs_base) |> json_response(200)
      assert id == run.id

      assert %{"results" => [%{"outcome" => "passed"}]} =
               build_conn()
               |> key_conn(ctx.tenant, :log_viewer)
               |> get("#{runs_base}/#{run.id}")
               |> json_response(200)
    end
  end

  describe "schedules" do
    setup do
      Licensing.put_test_override(:features, %{scheduled_pipeline_tests: false})
      on_exit(fn -> Licensing.delete_test_override(:features) end)
      :ok
    end

    test "a test admin sets a schedule without the licence, and it says it will not run", ctx do
      conn = key_conn(ctx.conn, ctx.tenant, :test_admin)

      json =
        conn
        |> post(
          "/api/tenants/#{ctx.tenant.id}/pipeline-test-schedules",
          Jason.encode!(%{
            data: %{
              type: "pipeline_test_schedule",
              attributes: %{pipeline_id: ctx.pipeline.id, cron_schedule: "0 * * * *"}
            }
          })
        )
        |> json_response(201)

      assert json["data"]["attributes"]["licensed"] == false

      assert [%{cron_schedule: "0 * * * *"}] =
               Ash.read!(PipelineTestSchedule, tenant: ctx.tenant.id, authorize?: false)
    end
  end
end
