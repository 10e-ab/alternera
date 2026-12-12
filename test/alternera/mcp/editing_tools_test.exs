defmodule Alternera.Mcp.EditingToolsTest do
  @moduledoc """
  The MCP editing tools: an agent (a user with an API key) joins a
  pipeline's draft as a lease participant, reads what a human did through a
  process participant, applies operations the human receives, saves, leaves.
  """

  # Each test's sessions are keyed by its own tenants, so the application's
  # registry and supervisor are shared without one test seeing another's.
  use Alternera.DataCase, async: true

  import Alternera.EditingSessionHelpers
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Mcp.EditingTools
  alias Alternera.Pipelines.Pipeline

  defp agent(user, name \\ "dev-agent", role \\ :tenant_admin),
    do: %{
      user
      | __metadata__: Map.put(user.__metadata__ || %{}, :api_key, %{role: role, name: name})
    }

  defp call(action, args, actor, tenant) do
    EditingTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
    |> case do
      {:ok, result} -> {:ok, result}
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  defp join!(ctx, actor \\ nil, args \\ %{}) do
    args = Map.put_new(args, :document_id, ctx.pipeline.id)
    {:ok, result} = call(:join_editing_session, args, actor || agent(ctx.bob), ctx.tenant)
    result
  end

  describe "list_editing_sessions" do
    test "lists drafts with people, a new one included, and no other tenant's" do
      ctx = setup_session()
      other = setup_session()
      {_pid, _a, _snap} = join_as(ctx.session, ctx.ada, :a)
      {_pid, _o, _snap} = join_as(other.session, other.ada, :o)

      new_draft = join!(ctx, nil, %{document_id: nil})
      on_exit(fn -> stop_new(ctx.tenant.id, new_draft["document"]) end)
      assert "mcp:" <> _ = decode_participant(new_draft["token"])

      assert {:ok, %{"sessions" => sessions, "count" => 2}} =
               call(:list_editing_sessions, %{}, agent(ctx.bob), ctx.tenant)

      existing = Enum.find(sessions, &(&1["document_id"] == ctx.pipeline.id))
      assert existing["name"] == ctx.pipeline.name
      assert existing["diverged"] == false

      assert [%{"name" => "Ada", "participant_kind" => "user", "mode" => "edit"}] =
               existing["participants"]

      assert Enum.any?(sessions, &(&1["name"] == "New pipeline" and "dev-agent" in names(&1)))
      refute Enum.any?(sessions, &(&1["document_id"] == other.pipeline.id))
    end

    test "a draft nobody is in is not listed" do
      ctx = setup_session()

      assert {:ok, %{"sessions" => [], "count" => 0}} =
               call(:list_editing_sessions, %{}, agent(ctx.bob), ctx.tenant)
    end

    test "an unsupported kind is refused" do
      ctx = setup_session()

      assert {:error, message} =
               call(:list_editing_sessions, %{kind: "scenario"}, agent(ctx.bob), ctx.tenant)

      assert message =~ "Unsupported kind"
    end
  end

  describe "join_editing_session" do
    setup do: setup_session()

    test "joins an existing pipeline and returns the draft", ctx do
      result = join!(ctx)

      assert is_binary(result["token"])
      assert result["mode"] == "edit"
      assert result["rev"] == 0
      assert result["document"]["name"] == ctx.pipeline.name
      assert Map.has_key?(result, "participants")
      assert Map.has_key?(result, "changes")
      assert Map.has_key?(result, "activity")
    end

    test "watch: true joins read-only, as a log viewer", ctx do
      result = join!(ctx, agent(ctx.vic, "viewer", :log_viewer), %{watch: true})
      assert result["mode"] == "watch"
    end

    test "a log viewer's key may not join to edit", ctx do
      warnings(fn ->
        assert {:error, message} =
                 call(
                   :join_editing_session,
                   %{document_id: ctx.pipeline.id},
                   agent(ctx.vic, "viewer", :log_viewer),
                   ctx.tenant
                 )

        assert message =~ "denied"
      end)
    end

    test "a pipeline of another tenant is not found", ctx do
      other = setup_session()

      assert {:error, message} =
               call(
                 :join_editing_session,
                 %{document_id: other.pipeline.id},
                 agent(ctx.bob),
                 ctx.tenant
               )

      assert message =~ "not_found"
    end

    test "joining again gives the same place and token, not a second participant", ctx do
      %{"token" => token} = join!(ctx)
      %{"token" => again, "participants" => participants} = join!(ctx)

      assert again == token
      assert Enum.count(participants, &(&1["participant_kind"] == "agent")) == 1
    end

    test "an agent joins to edit while a person edits", ctx do
      {_pid, _a, _snap} = join_as(ctx.session, ctx.ada, :a)
      assert %{"mode" => "edit"} = join!(ctx)
    end
  end

  describe "get_editing_changes" do
    test "returns an operation a human made after the join" do
      ctx = setup_session()
      {_pid, a, _snap} = join_as(ctx.session, ctx.ada, :a)
      %{"token" => token, "rev" => rev} = join!(ctx)

      {:ok, 1} = Session.apply(ctx.session, a, set_tag("description", "by Ada"))

      assert {:ok, %{"ops" => [op], "rev" => 1, "resync" => false} = result} =
               call(
                 :get_editing_changes,
                 %{token: token, since_rev: rev},
                 agent(ctx.bob),
                 ctx.tenant
               )

      assert %{"by" => "Ada", "rev" => 1, "op" => %{"value" => "by Ada"}} = op
      assert Map.has_key?(result, "changes")
      assert Map.has_key?(result, "activity")

      assert {:ok, %{"ops" => []}} =
               call(
                 :get_editing_changes,
                 %{token: token, since_rev: 1},
                 agent(ctx.bob),
                 ctx.tenant
               )
    end

    test "a rev older than the history gets the snapshot" do
      ctx = setup_session(ops_history: 1)
      {_pid, a, _snap} = join_as(ctx.session, ctx.ada, :a)
      %{"token" => token} = join!(ctx)
      for n <- 1..3, do: {:ok, _} = Session.apply(ctx.session, a, set_tag("timeout_ms", n * 100))

      assert {:ok, %{"resync" => true, "snapshot" => %{"rev" => 3}}} =
               call(
                 :get_editing_changes,
                 %{token: token, since_rev: 0},
                 agent(ctx.bob),
                 ctx.tenant
               )
    end
  end

  describe "apply_editing_ops" do
    test "per-operation results, what others did, and the human receives the op by the key's name" do
      ctx = setup_session()
      {a_pid, a, _snap} = join_as(ctx.session, ctx.ada, :a)
      %{"token" => token} = join!(ctx)
      {:ok, 1} = Session.apply(ctx.session, a, set_tag("timeout_ms", 500))
      flush_participant(ctx.session, a_pid, :a)

      ops = [
        %{
          "type" => "insert_node",
          "list" => "before",
          "index" => 1,
          "node" => rewrite("added")
        },
        %{"type" => "set_node", "id" => "nope", "field" => "description", "value" => "x"},
        %{"type" => "set_node", "id" => "tag", "field" => "colour", "value" => "x"}
      ]

      warnings(fn ->
        assert {:ok, %{"results" => results, "rev" => 2, "others" => [other]}} =
                 call(
                   :apply_editing_ops,
                   %{token: token, ops: ops, base_rev: 0},
                   agent(ctx.bob),
                   ctx.tenant
                 )

        assert ["applied", "gone", %{"invalid" => message}] = results
        assert is_binary(message)
        assert %{"by" => "Ada", "rev" => 1} = other
      end)

      assert_receive {:a, {:editing, _, {:ops, 2, [%{by: "dev-agent"}]}}}

      assert Enum.any?(
               Session.snapshot(ctx.session).document["before"],
               &(&1["id"] == "added")
             )
    end

    test "more than 100 operations are refused" do
      ctx = setup_session()
      %{"token" => token} = join!(ctx)
      ops = for _ <- 1..101, do: set_tag("description", "x")

      warnings(fn ->
        assert {:error, message} =
                 call(
                   :apply_editing_ops,
                   %{token: token, ops: ops, base_rev: 0},
                   agent(ctx.bob),
                   ctx.tenant
                 )

        assert message =~ "too_many"
      end)
    end

    test "a watcher's operations are all refused" do
      ctx = setup_session()
      viewer = agent(ctx.vic, "viewer", :log_viewer)
      %{"token" => token} = join!(ctx, viewer, %{watch: true})

      warnings(fn ->
        assert {:ok, %{"results" => ["watching"]}} =
                 call(
                   :apply_editing_ops,
                   %{token: token, ops: [set_tag("description", "x")], base_rev: 0},
                   viewer,
                   ctx.tenant
                 )
      end)
    end
  end

  describe "the pipeline's tests on the draft" do
    @tested """
    name: tested orders
    host_pattern: api.shop.example
    before:
      - id: tag-env
        plugin: rewrite
        configuration:
          rewrites:
            - type: headers
              set:
                X-Env: staging
    implementation:
      - id: upstream
        type: upstream
    """

    @staging_test """
    - name: sends X-Env
      request: {method: GET, url: http://api.shop.example/orders/1}
      expectations:
        assertions:
          - {type: request_header, header_name: X-Env, operator: equals, value: staging}
    """

    # A saved pipeline with a passing test, and its draft open.
    defp tested(ctx) do
      {:ok, %{pipeline_id: id}} =
        Alternera.Mcp.PipelinesTools
        |> Ash.ActionInput.for_action(
          :save_pipeline_text,
          %{text: @tested, tests: @staging_test},
          actor: agent(ctx.bob),
          tenant: ctx.tenant.id
        )
        |> Ash.run_action()

      key = Sessions.key(ctx.tenant.id, :pipeline, to_string(id))
      {:ok, _session} = Sessions.open(key, idle_ms: 60_000)

      on_exit(fn ->
        if pid = Sessions.lookup(key),
          do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
      end)

      to_string(id)
    end

    test "an edit answers with them: a failure it caused, then the pass when put back" do
      ctx = setup_session()
      id = tested(ctx)
      %{"token" => token, "text" => text} = join!(ctx, nil, %{document_id: id, text: true})
      broken = String.replace(text, "X-Env: staging", "X-Env: production")

      assert {:ok, %{"changes" => changes, "tests" => tests}} =
               call(
                 :apply_editing_text,
                 %{token: token, text: broken},
                 agent(ctx.bob),
                 ctx.tenant
               )

      assert changes > 0
      assert %{"total" => 1, "passed" => 0, "failing" => [failing]} = tests
      assert %{"name" => "sends X-Env", "outcome" => "failed", "failures" => [failure]} = failing
      assert failure["expected"] == "staging"

      assert {:ok, %{"tests" => %{"total" => 1, "passed" => 1, "failing" => []}}} =
               call(:apply_editing_text, %{token: token, text: text}, agent(ctx.bob), ctx.tenant)

      # Nothing is stored.
      assert Ash.read!(Alternera.Testing.PipelineTestResult,
               tenant: ctx.tenant.id,
               authorize?: false
             ) == []
    end

    test "an edit that changed nothing runs none" do
      ctx = setup_session()
      id = tested(ctx)
      %{"token" => token, "text" => text} = join!(ctx, nil, %{document_id: id, text: true})

      assert {:ok, result} =
               call(:apply_editing_text, %{token: token, text: text}, agent(ctx.bob), ctx.tenant)

      refute Map.has_key?(result, "tests")
    end

    test "get_editing_changes with tests: true runs them, after someone else's change" do
      ctx = setup_session()
      id = tested(ctx)
      %{"token" => token} = join!(ctx, nil, %{document_id: id})
      session = Sessions.lookup(Sessions.key(ctx.tenant.id, :pipeline, id))
      {_pid, a, _snap} = join_as(session, ctx.ada, :a)

      {:ok, _rev} =
        Session.apply(session, a, %{"type" => "remove_node", "id" => "tag-env"})

      assert {:ok, %{"tests" => tests}} =
               call(
                 :get_editing_changes,
                 %{token: token, since_rev: 0, tests: true},
                 agent(ctx.bob),
                 ctx.tenant
               )

      assert %{"total" => 1, "passed" => 0, "failing" => [%{"outcome" => "failed"}]} = tests

      # Without tests: true, none run.
      assert {:ok, changes} =
               call(
                 :get_editing_changes,
                 %{token: token, since_rev: 0},
                 agent(ctx.bob),
                 ctx.tenant
               )

      refute Map.has_key?(changes, "tests")
    end

    test "the assistant at config_only learns which assertion failed, not its values" do
      ctx = setup_session()
      id = tested(ctx)

      assistant = %{
        ctx.bob
        | __metadata__:
            Map.put(ctx.bob.__metadata__ || %{}, :api_key, %{
              role: :tenant_admin,
              name: "assistant",
              conversation_id: Ecto.UUID.generate()
            })
      }

      %{"token" => token, "text" => text} =
        join!(ctx, assistant, %{document_id: id, text: true})

      broken = String.replace(text, "X-Env: staging", "X-Env: production")

      assert {:ok, %{"tests" => tests}} =
               call(:apply_editing_text, %{token: token, text: broken}, assistant, ctx.tenant)

      assert %{"failing" => [%{"failures" => [failure]}], "values" => "left out" <> _} = tests
      assert failure == %{"type" => "request_header"}
    end

    test "a new pipeline's draft has none to run" do
      ctx = setup_session()
      new_draft = join!(ctx, nil, %{document_id: nil})
      on_exit(fn -> stop_new(ctx.tenant.id, new_draft["document"]) end)

      assert {:ok, %{"tests" => %{"skipped" => "only a saved pipeline's draft" <> _}}} =
               call(
                 :get_editing_changes,
                 %{token: new_draft["token"], since_rev: 0, tests: true},
                 agent(ctx.bob),
                 ctx.tenant
               )
    end
  end

  describe "apply_editing_text" do
    test "join with text: true gives the draft as text in place of its document" do
      ctx = setup_session()
      result = join!(ctx, nil, %{text: true})

      refute Map.has_key?(result, "document")
      assert result["text"] =~ "name: #{ctx.pipeline.name}"
      assert result["text"] =~ "x-tag"
    end

    test "the changed text lands as the agent's operations, which the human receives" do
      ctx = setup_session()
      {a_pid, _a, _snap} = join_as(ctx.session, ctx.ada, :a)
      %{"token" => token, "text" => text} = join!(ctx, nil, %{text: true})
      flush_participant(ctx.session, a_pid, :a)

      changed =
        text
        |> String.replace("x-tag", "x-team")
        |> String.replace("host_pattern: api.example.com", "host_pattern: shop.example.com")

      assert {:ok, %{"changes" => changes, "rev" => rev, "failed" => [], "warnings" => _}} =
               call(
                 :apply_editing_text,
                 %{token: token, text: changed},
                 agent(ctx.bob),
                 ctx.tenant
               )

      assert changes >= 2
      assert rev == changes
      assert_receive {:a, {:editing, _, {:ops, _, [%{by: "dev-agent"} | _]}}}

      document = Session.snapshot(ctx.session).document
      assert document["host_pattern"] == "shop.example.com"
      [tag] = document["before"]
      assert tag["id"] == "tag"
      assert [%{"set" => %{"x-team" => "1"}}] = tag["settings"]["rewrites"]

      # Not saved: the stored pipeline is as it was.
      assert Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id).host_pattern ==
               "api.example.com"
    end

    test "the text as it is changes nothing" do
      ctx = setup_session()
      %{"token" => token, "text" => text} = join!(ctx, nil, %{text: true})

      assert {:ok, %{"changes" => 0, "rev" => 0, "failed" => []}} =
               call(:apply_editing_text, %{token: token, text: text}, agent(ctx.bob), ctx.tenant)
    end

    test "text that does not read, or fails the save check, changes nothing" do
      ctx = setup_session()
      %{"token" => token, "text" => text} = join!(ctx, nil, %{text: true})

      warnings(fn ->
        assert {:error, message} =
                 call(
                   :apply_editing_text,
                   %{token: token, text: "name: [unclosed"},
                   agent(ctx.bob),
                   ctx.tenant
                 )

        assert message =~ "nothing was changed"

        assert {:error, message} =
                 call(
                   :apply_editing_text,
                   %{token: token, text: String.replace(text, "plugin: rewrite", "plugin: nope")},
                   agent(ctx.bob),
                   ctx.tenant
                 )

        assert message =~ "nothing was changed"
        assert message =~ "line "
      end)

      assert Session.snapshot(ctx.session).rev == 0
    end
  end

  describe "commit_editing_session" do
    test "saves the draft, the version is the key's user's" do
      ctx = setup_session()
      bob = agent(ctx.bob)
      %{"token" => token} = join!(ctx, bob)

      {:ok, _} =
        call(
          :apply_editing_ops,
          %{token: token, ops: [set_tag("description", "saved by agent")], base_rev: 0},
          bob,
          ctx.tenant
        )

      assert {:ok, %{"committed" => true, "version_id" => version_id, "pipeline_id" => pid}} =
               call(:commit_editing_session, %{token: token}, bob, ctx.tenant)

      assert pid == ctx.pipeline.id

      version =
        Pipeline.Version
        |> Ash.Query.filter(id == ^version_id)
        |> Ash.read_one!(authorize?: false, tenant: ctx.tenant.id)

      assert version.user_id == ctx.bob.id
      stored = Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)
      step = Enum.find(stored.before, &(&1["id"] == "tag"))
      assert step["description"] == "saved by agent"
    end

    test "after an outside change it says base_moved, who and when" do
      ctx = setup_session()
      bob = agent(ctx.bob)
      %{"token" => token} = join!(ctx, bob)

      {:ok, _} =
        call(
          :apply_editing_ops,
          %{token: token, ops: [set_tag("description", "mine")], base_rev: 0},
          bob,
          ctx.tenant
        )

      pipeline = Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)
      Ash.update!(pipeline, %{name: "Renamed outside"}, actor: ctx.ada, tenant: ctx.tenant.id)

      warnings(fn ->
        assert {:ok, %{"committed" => false, "base_moved" => moved}} =
                 call(:commit_editing_session, %{token: token}, bob, ctx.tenant)

        assert is_binary(moved["by"])
        assert Map.has_key?(moved, "at")
        assert Map.has_key?(moved, "diff")
      end)
    end

    test "close: true leaves after saving" do
      ctx = setup_session()
      bob = agent(ctx.bob)
      %{"token" => token} = join!(ctx, bob)

      {:ok, _} =
        call(
          :apply_editing_ops,
          %{token: token, ops: [set_tag("description", "x")], base_rev: 0},
          bob,
          ctx.tenant
        )

      assert {:ok, %{"committed" => true}} =
               call(:commit_editing_session, %{token: token, close: true}, bob, ctx.tenant)

      assert {:error, message} =
               call(:get_editing_changes, %{token: token, since_rev: 0}, bob, ctx.tenant)

      assert message =~ "editing_session_gone"
    end
  end

  describe "a token belongs to whoever joined with it" do
    # Participant ids are listed to every participant: a watcher can read an
    # editor's id and build its token.
    test "a watcher presenting an editor's token is refused" do
      ctx = setup_session()
      bob = with_key_id(agent(ctx.bob), "key-bob")
      viewer = with_key_id(agent(ctx.vic, "viewer", :log_viewer), "key-vic")

      %{"token" => token} = join!(ctx, bob)
      %{"participants" => participants} = join!(ctx, viewer, %{watch: true})
      assert Enum.any?(participants, &(&1["id"] == decode_participant(token)))

      warnings(fn ->
        assert {:error, message} =
                 call(
                   :apply_editing_ops,
                   %{token: token, ops: [set_tag("description", "forged")], base_rev: 0},
                   viewer,
                   ctx.tenant
                 )

        assert message =~ "editing_session_gone"

        assert {:error, message} =
                 call(:commit_editing_session, %{token: token}, viewer, ctx.tenant)

        assert message =~ "editing_session_gone"
      end)

      assert {:ok, %{"rev" => 0}} =
               call(:get_editing_changes, %{token: token, since_rev: 0}, bob, ctx.tenant)
    end

    test "the same user's other key is refused too" do
      ctx = setup_session()
      first = with_key_id(agent(ctx.bob), "key-1")
      second = with_key_id(agent(ctx.bob), "key-2")
      %{"token" => token} = join!(ctx, first)

      warnings(fn ->
        assert {:error, message} =
                 call(:get_editing_changes, %{token: token, since_rev: 0}, second, ctx.tenant)

        assert message =~ "editing_session_gone"
      end)
    end
  end

  describe "leave_editing_session and tokens" do
    test "leaving ends the place; the token is then gone" do
      ctx = setup_session()
      bob = agent(ctx.bob)
      %{"token" => token} = join!(ctx, bob)

      assert {:ok, %{"ok" => true}} =
               call(:leave_editing_session, %{token: token}, bob, ctx.tenant)

      assert {:error, message} =
               call(:get_editing_changes, %{token: token, since_rev: 0}, bob, ctx.tenant)

      assert message =~ "editing_session_gone"
    end

    test "an unknown token is gone" do
      ctx = setup_session()

      for token <- ["garbage", Base.url_encode64("a|b", padding: false)] do
        assert {:error, message} =
                 call(
                   :get_editing_changes,
                   %{token: token, since_rev: 0},
                   agent(ctx.bob),
                   ctx.tenant
                 )

        assert message =~ "editing_session_gone"
      end
    end

    test "a token of another tenant is gone" do
      ctx = setup_session()
      other = setup_session()
      %{"token" => token} = join!(ctx)

      assert {:error, message} =
               call(
                 :get_editing_changes,
                 %{token: token, since_rev: 0},
                 agent(other.bob),
                 other.tenant
               )

      assert message =~ "editing_session_gone"
    end

    test "a lease that ran out is gone" do
      ctx = setup_session(lease_ms: 50, heartbeat_ms: 20)
      %{"token" => token} = join!(ctx)
      id = decode_participant(token)

      # The heartbeat drops the lease nobody renewed.
      assert_eventually(fn ->
        refute Enum.any?(Session.snapshot(ctx.session).participants, &(&1.id == id))
      end)

      assert {:error, message} =
               call(
                 :get_editing_changes,
                 %{token: token, since_rev: 0},
                 agent(ctx.bob),
                 ctx.tenant
               )

      assert message =~ "editing_session_gone"
    end

    test "too many calls a second are rate_limited" do
      ctx = setup_session(rate_per_s: 3)
      %{"token" => token} = join!(ctx)

      warnings(fn ->
        results =
          for _ <- 1..5,
              do:
                call(
                  :get_editing_changes,
                  %{token: token, since_rev: 0},
                  agent(ctx.bob),
                  ctx.tenant
                )

        assert {:error, message} = List.last(results)
        assert message =~ "rate_limited"
      end)
    end
  end

  defp names(session), do: Enum.map(session["participants"], & &1["name"])

  describe "preview_editing_draft" do
    setup do
      ctx = setup_session()

      exchange =
        Alternera.Proxy.HttpExchange
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          method: "GET",
          url: "https://api.example.com/orders/secret-order-id",
          status_code: 200,
          request_headers: %{"accept" => "application/json"},
          response_headers: %{"content-type" => "application/json"},
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        })
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      Map.put(ctx, :exchange, exchange)
    end

    # The agent changes the step's header value in the draft, unsaved.
    defp draft_change!(ctx) do
      %{"token" => token} = join!(ctx)
      settings = rewrite("tag", "from-draft")["settings"]
      op = %{"type" => "set_settings", "id" => "tag", "settings" => settings}

      {:ok, %{"results" => ["applied"]}} =
        call(
          :apply_editing_ops,
          %{token: token, ops: [op], base_rev: 0},
          agent(ctx.bob),
          ctx.tenant
        )

      token
    end

    test "runs the draft as it stands, not the saved pipeline", ctx do
      token = draft_change!(ctx)

      assert {:ok, result} =
               call(
                 :preview_editing_draft,
                 %{token: token, exchange_id: ctx.exchange.id},
                 agent(ctx.bob),
                 ctx.tenant
               )

      assert result.match.matched? == true
      assert result.request.after.headers["x-tag"] == "from-draft"
      assert result.exchange == %{id: ctx.exchange.id}
    end

    test "outcomes: what each step did, without a value from the exchange", ctx do
      token = draft_change!(ctx)

      assert {:ok, result} =
               call(
                 :preview_editing_draft_outcomes,
                 %{token: token, exchange_id: ctx.exchange.id},
                 agent(ctx.bob),
                 ctx.tenant
               )

      assert [%{id: "tag", outcome: "applied"}] = result.request.outcomes
      assert result.request.changed.headers_added == ["x-tag"]
      refute Jason.encode!(result) =~ "secret-order-id"
      refute Jason.encode!(result) =~ "from-draft"
    end

    test "a new pipeline's draft with no exchange to run against says what to pass", ctx do
      %{"token" => token, "document" => document} = join!(ctx, nil, %{document_id: nil})
      on_exit(fn -> stop_new(ctx.tenant.id, document) end)

      warnings(fn ->
        assert {:error, message} =
                 call(
                   :preview_editing_draft_outcomes,
                   %{token: token},
                   agent(ctx.bob),
                   ctx.tenant
                 )

        assert message =~ "exchange"
      end)
    end

    test "a token that is not the caller's is gone", ctx do
      token = draft_change!(ctx)

      warnings(fn ->
        assert {:error, message} =
                 call(
                   :preview_editing_draft,
                   %{token: token, exchange_id: ctx.exchange.id},
                   agent(ctx.ada),
                   ctx.tenant
                 )

        assert message =~ "editing_session_gone"
      end)
    end
  end

  defp with_key_id(actor, id),
    do: %{actor | __metadata__: update_in(actor.__metadata__, [:api_key], &Map.put(&1, :id, id))}

  defp decode_participant(token) do
    {:ok, raw} = Base.url_decode64(token, padding: false)
    raw |> String.split("|") |> List.last()
  end

  # The session of a draft started through the tool, by its document id.
  defp stop_new(tenant_id, %{"name" => _}), do: stop_new_sessions(tenant_id)
  defp stop_new(_tenant_id, _document), do: :ok

  defp stop_new_sessions(tenant_id) do
    for {^tenant_id, :pipeline, "new:" <> _} = key <-
          Registry.select(Alternera.Editing.SessionRegistry, [{{:"$1", :_, :_}, [], [:"$1"]}]),
        pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
  end
end
