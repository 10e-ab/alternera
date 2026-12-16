defmodule Alternera.Mcp.EditingToolsTestsKindTest do
  @moduledoc """
  The MCP editing tools on a test (kind "test", feature 055 phase 4): an
  agent lists, joins, applies operations a human participant receives, saves
  and leaves; a large body is cut in results; `update_test` is refused
  while the draft has people in it unless `force`, and refused as stale on
  an old `expected_updated_at`.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use Alternera.DataCase, async: true

  import Alternera.EditingSessionHelpers
  import Alternera.TestHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Mcp.EditingTools
  alias Alternera.Mcp.TestingTools
  alias Alternera.SystemActor
  alias Alternera.Testing.Test

  setup do
    # A tenant that masks nothing: a test admin reads such a tenant's data
    # as it is, so may join a test's draft (see "a test admin who reads
    # masked" below for one that masks).
    tenant =
      create_tenant(%{
        name: "Test editing MCP #{System.unique_integer([:positive])}",
        mask_headers: [],
        mask_query_params: [],
        mask_body_patterns: []
      })

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    ada = create_user(%{name: "Ada"})
    create_membership(ada, tenant, "tenant_admin")
    bob = create_user(%{name: "Bob"})
    create_membership(bob, tenant, "test_admin")

    rec =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Orders mock",
        type: :mock,
        enabled: true,
        priority: 100,
        status_code: 200,
        response_text_body: "{}",
        request_text_body: String.duplicate("x", 70 * 1024),
        conditions: %{"item_0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
      })
      |> Ash.create!(actor: ada, tenant: tenant.id)

    key = Sessions.key(tenant.id, :test, rec.id)
    {:ok, session} = Sessions.open(key, idle_ms: 60_000)

    tenant_id = tenant.id

    on_exit(fn ->
      for {^tenant_id, :test, _id} = key <-
            Registry.select(Alternera.Editing.SessionRegistry, [
              {{:"$1", :_, :_}, [], [:"$1"]}
            ]),
          pid = Sessions.lookup(key),
          do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok, %{tenant: tenant, ada: ada, bob: bob, rec: rec, session: session}}
  end

  defp agent(user, role \\ :test_admin),
    do: %{
      user
      | __metadata__:
          Map.put(user.__metadata__ || %{}, :api_key, %{role: role, name: "test-agent"})
    }

  defp call(module \\ EditingTools, action, args, actor, tenant) do
    module
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
    |> case do
      {:ok, result} -> {:ok, result}
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  test "an agent joins a test's draft, a human receives its op, it saves", ctx do
    {_pid, _a, _snap} = join_as(ctx.session, ctx.ada, :a)

    {:ok, joined} =
      call(
        :join_editing_session,
        %{kind: "test", document_id: ctx.rec.id},
        agent(ctx.bob),
        ctx.tenant
      )

    assert joined["kind"] == "test"
    assert joined["document"]["request_text_body"] == %{"truncated" => true, "size" => 70 * 1024}

    {:ok, %{"sessions" => [listed]}} =
      call(:list_editing_sessions, %{kind: "test"}, agent(ctx.bob), ctx.tenant)

    assert listed["name"] == "Orders mock"

    assert {:ok, %{"sessions" => []}} =
             call(:list_editing_sessions, %{kind: "pipeline"}, agent(ctx.bob), ctx.tenant)

    {:ok, applied} =
      call(
        :apply_editing_ops,
        %{
          token: joined["token"],
          base_rev: joined["rev"],
          ops: [
            %{"type" => "set_field", "field" => "status_code", "value" => 404},
            %{"type" => "add_header", "row" => %{"name" => "x-agent", "value" => "1"}}
          ]
        },
        agent(ctx.bob),
        ctx.tenant
      )

    assert applied["results"] == ["applied", "applied"]

    assert_receive {:a,
                    {:editing, _key,
                     {:ops, _rev, [%{op: %{"type" => "set_field"}, by: "test-agent"}]}}},
                   2_000

    {:ok, committed} =
      call(:commit_editing_session, %{token: joined["token"]}, agent(ctx.bob), ctx.tenant)

    assert committed["committed"] == true
    assert committed["test_id"] == ctx.rec.id

    saved = Ash.get!(Test, ctx.rec.id, actor: SystemActor.new(), tenant: ctx.tenant.id)
    assert saved.status_code == 404
    assert saved.response_headers == %{"x-agent" => "1"}
    # The cut body was never sent back, so it is kept.
    assert byte_size(saved.request_text_body) == 70 * 1024
  end

  test "focus_editing_session puts the agent's note in the others' presence", ctx do
    {_pid, _a, _snap} = join_as(ctx.session, ctx.ada, :a)

    {:ok, joined} =
      call(
        :join_editing_session,
        %{kind: "test", document_id: ctx.rec.id},
        agent(ctx.bob),
        ctx.tenant
      )

    assert {:ok, %{"ok" => true}} =
             call(
               :focus_editing_session,
               %{
                 token: joined["token"],
                 node: "meta",
                 field: "response_text_body",
                 note: "translating"
               },
               agent(ctx.bob),
               ctx.tenant
             )

    assert %{note: "translating", focus: "meta", field: "response_text_body"} =
             ctx.session
             |> Session.snapshot()
             |> Map.fetch!(:participants)
             |> Enum.find(&(&1.participant_kind == :agent))
  end

  test "a key without a test-writing role may only watch", ctx do
    viewer = create_user(%{name: "Vic"})
    create_membership(viewer, ctx.tenant, "log_viewer")

    assert {:error, message} =
             call(
               :join_editing_session,
               %{kind: "test", document_id: ctx.rec.id},
               agent(viewer, :log_viewer),
               ctx.tenant
             )

    assert message =~ "denied" and message =~ "test_admin"
  end

  # A test's draft holds the values the test recorded, which the editor
  # masks for such a reader and this tool would hand over as they are.
  test "a test admin who reads masked does not join a test's draft", ctx do
    tenant = %{ctx.tenant | mask_headers: ["authorization"]}
    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    assert {:error, message} =
             call(
               :join_editing_session,
               %{kind: "test", document_id: ctx.rec.id, watch: true},
               agent(ctx.bob),
               ctx.tenant
             )

    assert message =~ "this tenant masks for you"

    # A tenant admin reads unmasked, and joins.
    assert {:ok, _joined} =
             call(
               :join_editing_session,
               %{kind: "test", document_id: ctx.rec.id},
               agent(ctx.ada, :tenant_admin),
               ctx.tenant
             )
  end

  test "update_test is refused while the draft is open, saves with force", ctx do
    {_pid, a, _snap} = join_as(ctx.session, ctx.ada, :a)

    {:ok, 1} =
      Session.apply(ctx.session, a, %{"type" => "set_field", "field" => "name", "value" => "Mine"})

    actor = with_api_key(ctx.bob, :test_admin)

    warnings(fn ->
      assert {:error, message} =
               call(
                 TestingTools,
                 :update_test,
                 %{test_id: ctx.rec.id, name: "Theirs"},
                 actor,
                 ctx.tenant
               )

      assert message =~ "editing_session_open" and message =~ "Ada"
    end)

    assert {:ok, %{name: "Theirs"}} =
             call(
               TestingTools,
               :update_test,
               %{test_id: ctx.rec.id, name: "Theirs", force: true},
               actor,
               ctx.tenant
             )

    _ = :sys.get_state(ctx.session)
    assert %{diverged: %{}} = Session.snapshot(ctx.session)
  end

  test "update_test with an old expected_updated_at is stale", ctx do
    actor = with_api_key(ctx.bob, :test_admin)
    old = ctx.rec.updated_at |> DateTime.add(-5, :second) |> DateTime.to_iso8601()

    assert {:error, message} =
             call(
               TestingTools,
               :update_test,
               %{test_id: ctx.rec.id, name: "Late", expected_updated_at: old},
               actor,
               ctx.tenant
             )

    assert message =~ "stale"

    assert {:ok, %{name: "On time"}} =
             call(
               TestingTools,
               :update_test,
               %{
                 test_id: ctx.rec.id,
                 name: "On time",
                 expected_updated_at: DateTime.to_iso8601(ctx.rec.updated_at)
               },
               actor,
               ctx.tenant
             )
  end
end
