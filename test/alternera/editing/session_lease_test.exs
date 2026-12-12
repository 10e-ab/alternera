defmodule Alternera.Editing.SessionLeaseTest do
  @moduledoc """
  Agents in an editing session: lease participants without a process, the
  history they catch up from, several operations at once, and the editor
  cap, which leaves agents out.
  """

  # Each test's session is keyed by its own tenant and pipeline, so the
  # application's registry and supervisor are shared without one test
  # seeing another's.
  use Alternera.DataCase, async: true

  import Alternera.EditingSessionHelpers

  require Ash.Query

  alias Alternera.Editing.Participant
  alias Alternera.Editing.Session
  alias Alternera.Licensing
  alias Alternera.SystemActor

  defp agent(user, name \\ "dev-agent"),
    do: %{
      user
      | __metadata__:
          Map.put(user.__metadata__ || %{}, :api_key, %{role: role_of(user), name: name})
    }

  # The key carries the role of its user's membership: Bob is a tenant
  # admin, Vic a log viewer.
  defp role_of(%{name: "Vic"}), do: :log_viewer
  defp role_of(_user), do: :tenant_admin

  defp join_agent(ctx, opts \\ []) do
    {:ok, id, snap} =
      Session.join(ctx.session, agent(ctx.bob), Keyword.merge([lease: true], opts))

    {id, snap}
  end

  defp with_key(actor, fields) do
    key = Map.merge(actor.__metadata__.api_key, fields)
    %{actor | __metadata__: Map.put(actor.__metadata__, :api_key, key)}
  end

  defp agents(ctx),
    do: Enum.filter(Session.snapshot(ctx.session).participants, &match?("mcp:" <> _, &1.id))

  defp participant(ctx, id), do: Enum.find(agents(ctx), &(&1.id == id))

  # True once `check` is, polling every 20 ms for up to two seconds.
  defp eventually(check, tries \\ 100) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(check, tries - 1)
    end
  end

  defp flush(ctx), do: flush_participant(ctx.session, ctx.a_pid, :a)

  # The lease the session holds for `id` runs until (monotonic ms).
  defp lease_until(ctx, id), do: :sys.get_state(ctx.session).participants[id].lease_until

  describe "lease participants" do
    setup do
      ctx = setup_session()
      {a_pid, a, _snap} = join_as(ctx.session, ctx.ada, :a)
      ctx = Map.merge(ctx, %{a: a, a_pid: a_pid})
      flush(ctx)
      ctx
    end

    test "a participant is held by the user and key that joined, never by an actor without an id",
         ctx do
      {id, _snap} = join_agent(ctx)

      assert Session.held_by?(ctx.session, id, agent(ctx.bob))
      refute Session.held_by?(ctx.session, id, agent(ctx.ada))
      refute Session.held_by?(ctx.session, id, nil)
      refute Session.held_by?(ctx.session, id, %{name: "no id"})
      refute Session.held_by?(ctx.session, "mcp:unknown", agent(ctx.bob))
    end

    test "an agent joins without a process and shows as an agent by its key's name", ctx do
      {id, snap} = join_agent(ctx)

      assert "mcp:" <> _ = id
      assert snap.rev == 0
      assert_receive {:a, {:editing, _, {:presence, participants}}}

      assert %{name: "dev-agent", participant_kind: :agent, mode: :edit} =
               Enum.find(participants, &(&1.id == id))
    end

    test "the assistant's agent shows as the assistant of its user", ctx do
      bob = ctx.bob

      actor = %{
        bob
        | __metadata__:
            Map.put(bob.__metadata__ || %{}, :api_key, %{
              role: :tenant_admin,
              name: "assistant:c1",
              conversation_id: Ecto.UUID.generate()
            })
      }

      {:ok, id, _snap} = Session.join(ctx.session, actor, lease: true)
      assert_receive {:a, {:editing, _, {:presence, participants}}}

      assert %{name: name, participant_kind: :agent} = Enum.find(participants, &(&1.id == id))
      assert name == "Assistant for #{bob.name}"
    end

    test "an agent says what it is working on; its change moves it there and ends the note",
         ctx do
      {id, snap} = join_agent(ctx)
      flush(ctx)

      :ok = Session.working_on(ctx.session, id, "tag", "settings", "  translating the output  ")
      assert_receive {:a, {:editing, _, {:presence, participants}}}

      assert %{focus: "tag", field: "settings", note: "translating the output"} =
               Enum.find(participants, &(&1.id == id))

      {:ok, %{results: [:applied]}} =
        Session.apply_many(
          ctx.session,
          id,
          [%{"type" => "set_meta", "field" => "description", "value" => "by the agent"}],
          snap.rev
        )

      assert_receive {:a, {:editing, _, {:ops, _rev, [entry]}}}
      assert %{participant_id: ^id, participant_kind: :agent, by: "dev-agent"} = entry

      participants = Session.snapshot(ctx.session).participants

      assert %{focus: "meta", field: "description", note: nil} =
               Enum.find(participants, &(&1.id == id))
    end

    test "process participants receive the agent's operations; the agent is sent nothing", ctx do
      {id, _snap} = join_agent(ctx)
      flush(ctx)

      {:ok, 1} = Session.apply(ctx.session, id, set_tag("description", "from the agent"))
      assert_receive {:a, {:editing, _, {:ops, 1, [%{by: "dev-agent"}]}}}
    end

    test "a lease not renewed runs out, and its row goes" do
      ctx = setup_session(lease_ms: 50, heartbeat_ms: 20)
      {_pid, a, _snap} = join_as(ctx.session, ctx.ada, :a)
      {id, _snap} = join_agent(ctx)
      assert a != id

      assert_receive {:a, {:editing, _, {:presence, participants}}}
                     when length(participants) == 2,
                     1_000

      assert_receive {:a, {:editing, _, {:presence, participants}}}
                     when length(participants) == 1,
                     1_000

      assert eventually(fn ->
               Participant
               |> Ash.Query.filter(participant_id == ^id)
               |> Ash.read!(actor: SystemActor.new(), tenant: ctx.tenant.id)
               |> Enum.empty?()
             end)
    end

    # Each call moves the lease to a full `lease_ms` from the call; that a
    # lease nobody renews runs out is the test above.
    test "each call renews the lease" do
      lease_ms = 60_000
      ctx = setup_session(lease_ms: lease_ms)
      {id, _snap} = join_agent(ctx)

      Enum.reduce(1..3, lease_until(ctx, id), fn _, held ->
        # The clock moves past the lease held so far.
        Process.sleep(2)
        called_at = System.monotonic_time(:millisecond)
        assert {:ok, _} = Session.changes_since(ctx.session, id, 0)

        renewed = lease_until(ctx, id)
        assert renewed >= called_at + lease_ms
        assert renewed > held
        renewed
      end)

      assert Enum.any?(Session.snapshot(ctx.session).participants, &(&1.id == id))
    end

    test "too many calls a second are refused" do
      ctx = setup_session(rate_per_s: 3)
      {id, _snap} = join_agent(ctx)

      log =
        warnings(fn ->
          results = for _ <- 1..4, do: Session.changes_since(ctx.session, id, 0)
          assert List.last(results) == {:error, :rate_limited}
        end)

      assert log =~ "calls a second"
    end

    test "an agent that joins again takes its own place, renewed, in the mode it asks", ctx do
      {id, _snap} = join_agent(ctx)
      assert %{mode: :edit} = participant(ctx, id)
      :ok = Session.working_on(ctx.session, id, "tag", "settings", "translating the output")

      # Its place, not what it was doing: the note and focus go.
      assert {again, _snap} = join_agent(ctx, mode: :watch)
      assert again == id
      assert [%{id: ^id, mode: :watch, focus: nil, field: nil, note: nil}] = agents(ctx)
    end

    test "another API key of the same user is another agent", ctx do
      first = with_key(agent(ctx.bob), %{id: "key-1"})
      second = with_key(agent(ctx.bob), %{id: "key-2"})

      {:ok, a, _snap} = Session.join(ctx.session, first, lease: true)
      {:ok, b, _snap} = Session.join(ctx.session, second, lease: true)

      assert a != b
      assert length(agents(ctx)) == 2
    end

    test "one assistant conversation is one place, whichever key it holds; another is another",
         ctx do
      conversation = Ecto.UUID.generate()

      keyed = fn id, conversation ->
        with_key(agent(ctx.bob), %{
          id: id,
          name: "assistant:#{conversation}",
          conversation_id: conversation
        })
      end

      {:ok, first, _snap} = Session.join(ctx.session, keyed.("key-1", conversation), lease: true)

      # The conversation's key was re-minted: still the same place, now held by the new key.
      {:ok, again, _snap} = Session.join(ctx.session, keyed.("key-2", conversation), lease: true)
      assert again == first
      assert Session.held_by?(ctx.session, first, keyed.("key-2", conversation))

      {:ok, other, _snap} =
        Session.join(ctx.session, keyed.("key-3", Ecto.UUID.generate()), lease: true)

      assert other != first
      assert length(agents(ctx)) == 2
    end

    test "an agent leaves", ctx do
      {id, _snap} = join_agent(ctx)
      :ok = Session.leave(ctx.session, id)
      refute Enum.any?(Session.snapshot(ctx.session).participants, &(&1.id == id))
    end
  end

  describe "changes_since/3" do
    setup do
      ctx = setup_session()
      {_pid, a, _snap} = join_as(ctx.session, ctx.ada, :a)
      {id, _snap} = join_agent(ctx)
      Map.merge(ctx, %{a: a, agent: id})
    end

    test "returns the operations after a revision, with who and the draft's state", ctx do
      for n <- 1..3,
          do: {:ok, _} = Session.apply(ctx.session, ctx.a, set_tag("timeout_ms", n * 100))

      assert {:ok,
              %{
                ops: ops,
                rev: 3,
                changes: changes,
                activity: activity,
                participants: participants
              }} =
               Session.changes_since(ctx.session, ctx.agent, 0)

      assert [%{rev: 1, by: "Ada"}, %{rev: 2}, %{rev: 3, op: %{"value" => 300}}] = ops
      assert [%{field: "timeout_ms"}] = changes
      assert length(activity) == 3
      assert length(participants) == 2

      assert {:ok, %{ops: []}} = Session.changes_since(ctx.session, ctx.agent, 3)
    end

    test "a revision older than the history gets a snapshot" do
      ctx = setup_session(ops_history: 2)
      {_pid, a, _snap} = join_as(ctx.session, ctx.ada, :a)
      {id, _snap} = join_agent(ctx)

      for n <- 1..3, do: {:ok, _} = Session.apply(ctx.session, a, set_tag("timeout_ms", n * 100))

      assert {:resync, %{rev: 3}} = Session.changes_since(ctx.session, id, 0)
      assert {:ok, %{ops: [%{rev: 2}, %{rev: 3}]}} = Session.changes_since(ctx.session, id, 1)
    end

    test "a save starts the history over", ctx do
      {:ok, _} = Session.apply(ctx.session, ctx.a, set_tag("description", "x"))
      {:ok, _info} = Session.commit(ctx.session, ctx.a)

      assert {:resync, %{rev: 2}} = Session.changes_since(ctx.session, ctx.agent, 0)
      assert {:ok, %{ops: []}} = Session.changes_since(ctx.session, ctx.agent, 2)
    end
  end

  describe "apply_many/4" do
    setup do
      ctx = setup_session()
      {_pid, a, _snap} = join_as(ctx.session, ctx.ada, :a)
      {id, _snap} = join_agent(ctx)
      Map.merge(ctx, %{a: a, agent: id})
    end

    test "each operation on its own, with what others did since", ctx do
      {:ok, 1} = Session.apply(ctx.session, ctx.a, set_tag("timeout_ms", 500))

      log =
        warnings(fn ->
          assert {:ok, %{results: results, rev: 2, others: others}} =
                   Session.apply_many(
                     ctx.session,
                     ctx.agent,
                     [
                       set_tag("description", "agent's"),
                       %{
                         "type" => "set_node",
                         "id" => "nope",
                         "field" => "description",
                         "value" => "x"
                       },
                       %{"type" => "set_node", "id" => "tag", "field" => "colour", "value" => "x"}
                     ],
                     0
                   )

          assert [:applied, :gone, {:invalid, _}] = results
          assert [%{rev: 1, by: "Ada"}] = others
        end)

      assert log =~ "refused"
    end

    test "more than 100 operations are refused", ctx do
      ops = for _ <- 1..101, do: set_tag("description", "x")

      warnings(fn ->
        assert {:error, :too_many} = Session.apply_many(ctx.session, ctx.agent, ops, 0)
      end)
    end

    test "a watching agent's operations are all refused", ctx do
      {:ok, watcher, _snap} =
        Session.join(ctx.session, agent(ctx.vic, "viewer-key"), lease: true, mode: :watch)

      warnings(fn ->
        assert {:ok, %{results: [:watching, :watching]}} =
                 Session.apply_many(
                   ctx.session,
                   watcher,
                   [set_tag("description", "x"), set_tag("timeout_ms", 1)],
                   0
                 )
      end)
    end
  end

  describe "the editor cap leaves agents out" do
    setup do
      ctx = setup_session()

      Licensing.put_test_override(
        :features,
        Map.put(Map.new(Licensing.configured_features()), :collaborative_editing, false)
      )

      ctx
    end

    test "a person and their agent both edit; a second person is refused naming the person only",
         ctx do
      {_pid, _a, _snap} = join_as(ctx.session, ctx.ada, :a)
      {_id, _snap} = join_agent(ctx)

      carl = Alternera.TestHelpers.create_user(%{name: "Carl"})
      Alternera.TestHelpers.create_membership(carl, ctx.tenant, "tenant_admin")

      warnings(fn ->
        assert {_pid, {:error, {:editor_cap, ["Ada"]}}} = join_as(ctx.session, carl, :c)
      end)
    end
  end
end
