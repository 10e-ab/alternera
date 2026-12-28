defmodule Alternera.Proxy.ReplayRequestDraftTest do
  @moduledoc """
  A request the app sends through a request's draft of a pipeline
  (`ReplayExecutor.replay/2` with `:request_draft`): it runs the draft as
  saved with the live pipelines around it, needs no listener, and nothing a
  client sends asks for it.

  async: false: the rows are written by the application's recorder in shared
  sandbox mode.
  """
  use ExUnit.Case, async: false

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers

  alias Alternera.Editing.Document
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Pipelines.RanPipelines
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.Scope
  alias Alternera.Proxy.ReplayExecutor

  setup do
    checkout_proxy_repos!()
    tenant = create_tenant(%{body_transformations_enabled: false})
    admin = MaskingFixtures.member(tenant, "tenant_admin")
    host = "draft-#{System.unique_integer([:positive])}.test"
    pipeline = insert_pipeline(attrs(tenant, host, "live"))

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    {:ok, request} = Submissions.start(tenant.id, admin, type.id, "Change it", %{}, [])
    {:ok, request} = Submissions.get(tenant.id, admin, request.id)
    {:ok, _link} = Submissions.link(request, admin, :pipeline, pipeline.id)
    {:ok, request} = Submissions.get(tenant.id, admin, request.id)
    {:ok, draft} = Drafts.take(request, pipeline.id, admin)

    ctx = %{
      tenant: tenant,
      admin: admin,
      host: host,
      pipeline: pipeline,
      request: request,
      draft: draft
    }

    save_draft(ctx, %{implementation: [respond("draft")]})
    ctx
  end

  defp attrs(tenant, host, body),
    do: %{
      tenant_id: tenant.id,
      name: "Orders #{System.unique_integer([:positive])}",
      host_pattern: host,
      priority: 50,
      implementation: [respond(body)]
    }

  defp respond(body),
    do: %{
      "id" => "answer",
      "plugin" => "respond",
      "settings" => %{"status" => 200, "body" => body}
    }

  defp count,
    do: %{
      "id" => "count",
      "plugin" => "store",
      "settings" => %{
        "operation" => "update",
        "store" => "runs",
        "key" => "count",
        "mode" => "increment",
        "by" => 1,
        "create_if_missing" => true,
        "target" => %{"in" => "vars", "name" => "count"}
      }
    }

  defp save_draft(ctx, changes) do
    definition =
      ctx.pipeline
      |> Map.merge(changes)
      |> Document.from_stored()
      |> Alternera.Editing.Kinds.RequestDraft.definition()

    ctx.draft
    |> Ash.Changeset.for_update(:update, %{definition: definition}, actor: ctx.admin)
    |> Ash.update!(tenant: ctx.tenant.id)
  end

  defp send_through(ctx, overrides) do
    ReplayExecutor.replay(
      Map.merge(
        %{
          method: "GET",
          url: "http://#{ctx.host}/orders",
          headers: [{"X-Test", "1"}],
          body: nil,
          mode: :proxy,
          tenant_id: ctx.tenant.id,
          request_draft: ctx.request.id
        },
        overrides
      ),
      timeout: 5_000
    )
  end

  # Written through `Repo` in the tests, by a task after the answer.
  defp await_executions(ctx, attempts \\ 150) do
    case Alternera.Repo.query!(
           "SELECT pipeline_revision, success FROM pipeline_executions WHERE tenant_id = $1",
           [Ecto.UUID.dump!(ctx.tenant.id)]
         ) do
      %{rows: []} when attempts > 0 ->
        Process.sleep(20)
        await_executions(ctx, attempts - 1)

      %{rows: rows} ->
        rows
    end
  end

  defp await_directions(ctx, attempts \\ 150) do
    case Alternera.TrafficRepo.query!(
           "SELECT direction FROM http_exchanges WHERE tenant_id = $1",
           [Ecto.UUID.dump!(ctx.tenant.id)]
         ) do
      %{rows: []} when attempts > 0 ->
        Process.sleep(20)
        await_directions(ctx, attempts - 1)

      %{rows: rows} ->
        List.flatten(rows)
    end
  end

  defp await_count(ctx, attempts \\ 250) do
    case Store.get(Scope.draft(ctx.tenant.id, ctx.request.id), {:named, "runs"}, "count") do
      {:ok, count, _meta} ->
        count

      :miss when attempts > 0 ->
        Process.sleep(20)
        await_count(ctx, attempts - 1)

      :miss ->
        0
    end
  end

  test "runs the draft, records it with no revision, and leaves the live pipeline", ctx do
    assert {:ok, %{status: 200, body: "draft"}} = send_through(ctx, %{})
    assert [[nil, true]] = await_executions(ctx)

    # The same request with no draft is the live pipeline's.
    assert %{implementation: [%{"settings" => %{"body" => "live"}}]} =
             Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)
  end

  test "a reverse site's request runs with no site served here, and never dials", ctx do
    assert {:ok, %{status: 200, body: "draft"}} = send_through(ctx, %{direction: :reverse})

    # On to the upstream: its own public name is not dialed.
    save_draft(ctx, %{implementation: [%{"id" => "up", "type" => "upstream"}]})
    assert {:ok, %{status: status, body: body}} = send_through(ctx, %{direction: :reverse})
    assert {status, body =~ "no_upstream"} == {502, true}, inspect({status, body})
  end

  test "a draft turned off runs nothing of the pipeline", ctx do
    save_draft(ctx, %{enabled: false})
    assert {:ok, %{status: 404}} = send_through(ctx, %{direction: :reverse})
  end

  test "a request that holds no draft is refused, not run live", ctx do
    assert {:ok, %{status: 503}} = send_through(ctx, %{request_draft: Uniq.UUID.uuid7()})
    assert {:error, _} = RequestDraft.pipelines(Uniq.UUID.uuid7(), ctx.tenant.id)
  end

  test "a reverse site's request is recorded as one, with no site served here", ctx do
    assert {:ok, %{status: 200}} = send_through(ctx, %{direction: :reverse})
    assert ["reverse"] = await_directions(ctx)
  end

  test "the recorded run says that a draft ran", ctx do
    assert {:ok, %{status: 200}} = send_through(ctx, %{})
    await_executions(ctx)

    assert [execution] =
             PipelineExecution
             |> Ash.Query.load(:draft_run)
             |> Ash.Query.set_context(%{unbounded_traffic_scan: "one test's rows"})
             |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)

    assert execution.draft_run
    assert PipelineExecution.draft_run?(execution)
    assert PipelineExecution.draft_run?(%{summary: execution.summary})
    refute PipelineExecution.draft_run?(%{summary: %{"steps" => []}})
  end

  test "a TRACE is sent, as through the listener", ctx do
    assert {:ok, %{status: 200, body: "draft"}} = send_through(ctx, %{method: "TRACE"})
  end

  test "a draft keeps stores of its own, which its next send reads", ctx do
    save_draft(ctx, %{implementation: [count(), respond("counted")]})
    now = System.system_time(:millisecond)

    assert {:ok, %{body: "counted"}} = send_through(ctx, %{})
    assert {:ok, %{body: "counted"}} = send_through(ctx, %{})

    assert :miss = Store.get(ctx.tenant.id, {:named, "runs"}, "count")

    # The two sends may stand on either side of an hour, each in its own.
    scopes =
      Enum.uniq(
        for at <- [now, System.system_time(:millisecond)],
            do: Scope.draft(ctx.tenant.id, ctx.request.id, at)
      )

    assert Enum.sum_by(scopes, fn scope ->
             case Store.get(scope, {:named, "runs"}, "count") do
               {:ok, count, _meta} -> count
               :miss -> 0
             end
           end) == 2

    Enum.each(scopes, &Store.drop_tenant/1)
  end

  test "of two pipelines with one priority the first by name goes first, as live", ctx do
    insert_pipeline(%{attrs(ctx.tenant, ctx.host, "first") | name: "A first"})
    assert {:ok, %{body: "first"}} = send_through(ctx, %{})
  end

  test "direct to upstream is refused", ctx do
    assert {:error, "Direct" <> _} = send_through(ctx, %{mode: :direct})
  end

  describe "a call the draft's steps make" do
    # A second pipeline, on a host of its own, that the first one calls.
    setup ctx do
      client = create_client(ctx.tenant, %{pipelines_may_act_as: true})
      host = "called-#{System.unique_integer([:positive])}.test"
      called = insert_pipeline(attrs(ctx.tenant, host, "live called"))

      {:ok, _link} = Submissions.link(ctx.request, ctx.admin, :pipeline, called.id)
      {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)

      call = %{
        "id" => "call",
        "plugin" => "request",
        "settings" => %{
          "url" => "http://#{host}/called",
          "method" => "GET",
          "as_client_id" => client.id,
          "targets" => [%{"output" => "body", "to" => %{"in" => "response_body"}}]
        }
      }

      Map.merge(ctx, %{request: request, called: called, call: call})
    end

    test "runs the request's draft of the pipeline it calls", ctx do
      {:ok, draft} = Drafts.take(ctx.request, ctx.called.id, ctx.admin)

      save_draft(%{ctx | pipeline: ctx.called, draft: draft}, %{
        implementation: [respond("draft called")]
      })

      save_draft(ctx, %{implementation: [ctx.call]})

      assert {:ok, %{body: "draft called"}} = send_through(ctx, %{})
    end

    test "runs the live pipeline it calls when the request holds no draft of it", ctx do
      save_draft(ctx, %{implementation: [ctx.call]})
      assert {:ok, %{body: "live called"}} = send_through(ctx, %{})
    end

    # A Call step finds its pipeline by id, not by host.
    test "a Call step runs the draft of its pipeline, and none that is turned off", ctx do
      {:ok, draft} = Drafts.take(ctx.request, ctx.called.id, ctx.admin)
      called = %{ctx | pipeline: ctx.called, draft: draft}

      call = %{
        "id" => "call",
        "plugin" => "call",
        "settings" => %{"pipeline_id" => ctx.called.id}
      }

      save_draft(ctx, %{implementation: [call]})
      save_draft(called, %{implementation: [respond("draft called")]})
      assert {:ok, %{body: "draft called"}} = send_through(ctx, %{})

      save_draft(called, %{implementation: [respond("draft called")], enabled: false})
      assert {:ok, %{status: status, body: body}} = send_through(ctx, %{})
      assert status >= 500
      refute body =~ "live called"
    end

    # The main flow has no draft: it runs live, and what it calls, two calls
    # down, runs the draft.
    test "a live main flow runs the drafts its calls reach, and records who called whom", ctx do
      call = fn pipeline ->
        %{"id" => "c", "plugin" => "call", "settings" => %{"pipeline_id" => pipeline.id}}
      end

      nested = fn name, host, pipeline ->
        attrs = attrs(ctx.tenant, host, "x")
        insert_pipeline(%{attrs | name: name, implementation: [call.(pipeline)]})
      end

      middle = nested.("Middle", "middle-#{ctx.host}", ctx.pipeline)
      main = nested.("Main", "main-#{ctx.host}", middle)

      assert {:ok, %{body: "draft"}} =
               send_through(ctx, %{url: "http://#{main.host_pattern}/orders"})

      await_executions(ctx)

      assert [
               %{
                 name: "Main",
                 draft?: false,
                 called: [%{name: "Middle", draft?: false, called: [%{draft?: true} = drafted]}]
               }
             ] = RanPipelines.tree(executions(ctx))

      assert drafted.id == ctx.pipeline.id
    end

    test "a called draft that failed is recorded as the draft", ctx do
      call = %{"id" => "c", "plugin" => "call", "settings" => %{"pipeline_id" => ctx.pipeline.id}}
      attrs = attrs(ctx.tenant, "main-#{ctx.host}", "x")
      main = insert_pipeline(%{attrs | implementation: [call]})
      # Its own upstream refuses the connection.
      failing = put_in(ctx.call, ["settings", "url"], "http://127.0.0.1:1/")
      save_draft(ctx, %{implementation: [failing]})

      assert {:ok, %{status: status}} =
               send_through(ctx, %{url: "http://#{main.host_pattern}/orders"})

      assert status >= 500
      await_executions(ctx)
      assert [%{draft?: false, called: [%{draft?: true}]}] = RanPipelines.tree(executions(ctx))
    end

    defp executions(ctx) do
      PipelineExecution
      |> Ash.Query.set_context(%{unbounded_traffic_scan: "one test's rows"})
      |> Ash.Query.load(:pipeline)
      |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)
      |> Enum.reject(&PipelineExecution.called?/1)
    end

    test "an Async step's run runs the drafts too", ctx do
      {:ok, draft} = Drafts.take(ctx.request, ctx.called.id, ctx.admin)
      called = %{ctx | pipeline: ctx.called, draft: draft}

      nested =
        insert_pipeline(
          Map.put(attrs(ctx.tenant, "nested-#{ctx.host}", "x"), :implementation, [
            %{"id" => "c", "plugin" => "call", "settings" => %{"pipeline_id" => ctx.called.id}}
          ])
        )

      save_draft(called, %{implementation: [count(), respond("draft called")]})
      client = create_client(ctx.tenant, %{pipelines_may_act_as: true})

      save_draft(ctx, %{
        implementation: [
          %{
            "id" => "later",
            "type" => "async",
            "settings" => %{"pipeline_id" => nested.id, "as_client_id" => client.id}
          },
          respond("started")
        ]
      })

      assert {:ok, %{body: "started"}} = send_through(ctx, %{})

      # The count is in the drafts' own store: the draft of the called pipeline
      # ran, inside the live pipeline the step started.
      assert await_count(ctx) == 1
    end

    test "runs the unsaved changes of the pipeline it calls", ctx do
      unsaved = %{ctx.called | implementation: [respond("unsaved called")]}

      caller =
        insert_pipeline(%{
          attrs(ctx.tenant, "caller-#{ctx.host}", "x")
          | implementation: [ctx.call]
        })

      assert {:ok, %{body: "unsaved called"}} =
               send_through(ctx, %{
                 url: "http://#{caller.host_pattern}/start",
                 request_draft: nil,
                 open_draft: unsaved
               })
    end
  end
end
