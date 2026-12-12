defmodule Alternera.Review.SessionTest do
  @moduledoc """
  The tenant's shared test review (spec 060): who is in it and on which
  item, agents as lease participants, proposals, the decisions it hears, other
  instances' rows and the `:collaborative_editing` gate.
  """

  # Each test's review and editing sessions are keyed by its own tenant and
  # stopped when it exits, and the licence override follows `$callers`, so
  # the application's registry and supervisor are shared safely.
  use Alternera.DataCase, async: true

  import ExUnit.CaptureLog
  import Alternera.TestHelpers

  alias Alternera.Editing.Participant
  alias Alternera.Licensing
  alias Alternera.Review.Session
  alias Alternera.Review.Sessions
  alias Alternera.SystemActor

  setup do
    tenant = create_tenant(%{name: "Review #{System.unique_integer([:positive])}"})
    ada = create_user(%{name: "Ada"})
    create_membership(ada, tenant, "tenant_admin")
    bob = create_user(%{name: "Bob"})
    create_membership(bob, tenant, "test_admin")
    vic = create_user(%{name: "Vic"})
    create_membership(vic, tenant, "log_viewer")

    {:ok, session} = Sessions.open(tenant.id, idle_ms: 60_000)

    on_exit(fn ->
      if pid = Sessions.lookup(tenant.id),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    %{tenant: tenant, ada: ada, bob: bob, vic: vic, session: session}
  end

  defp gate(on?) do
    Licensing.put_test_override(
      :features,
      Map.new(Licensing.configured_features()) |> Map.put(:collaborative_editing, on?)
    )
  end

  defp agent(user, name \\ "review-agent"),
    do: %{
      user
      | __metadata__:
          Map.put(user.__metadata__ || %{}, :api_key, %{
            id: "key-" <> name,
            role: :tenant_admin,
            name: name
          })
    }

  # Joins from a process of its own that forwards what it receives as
  # `{tag, message}`.
  defp join_as(session, actor, tag) do
    parent = self()

    pid =
      spawn_link(fn ->
        send(parent, {:joined, self(), Session.join(session, actor, pid: self())})
        forward(parent, tag)
      end)

    receive do
      {:joined, ^pid, {:ok, id, snap}} -> {pid, id, snap}
      {:joined, ^pid, error} -> {pid, error}
    after
      5_000 -> flunk("join did not answer")
    end
  end

  defp forward(parent, tag) do
    receive do
      :stop ->
        :ok

      message ->
        send(parent, {tag, message})
        forward(parent, tag)
    end
  end

  defp warnings(fun) do
    Alternera.LogLevelHelpers.raise_module_level(Session, :warning)
    capture_log([level: :warning], fun)
  end

  defp item, do: "candidate:" <> Ecto.UUID.generate()

  defp rows(ctx) do
    Participant
    |> Ash.Query.for_read(:for_draft, %{kind: :review, document_id: "tenant"})
    |> Ash.read!(actor: SystemActor.new(), tenant: ctx.tenant.id)
  end

  test "people join, see each other, and see who is on which item", ctx do
    gate(true)
    {_pa, a, snap} = join_as(ctx.session, ctx.ada, :a)
    assert [%{name: "Ada", mode: :edit, participant_kind: :user}] = snap.participants
    assert_receive {:a, {:review, _, {:presence, [_]}}}

    {_pb, b, _snap} = join_as(ctx.session, ctx.bob, :b)
    assert_receive {:a, {:review, _, {:presence, [_, %{name: "Bob"}]}}}

    c1 = item()
    :ok = Session.focus(ctx.session, b, c1)
    assert_receive {:a, {:review, _, {:presence, participants}}}
    assert %{focus: ^c1} = Enum.find(participants, &(&1.id == b))

    assert Sessions.claims(ctx.tenant.id, a) == %{c1 => ["Bob"]}
    assert Enum.any?(rows(ctx), &(&1.participant_id == b and &1.focus == c1))
  end

  test "a log viewer joins to watch", ctx do
    gate(true)
    {_pid, _id, snap} = join_as(ctx.session, ctx.vic, :v)
    assert [%{name: "Vic", mode: :watch}] = snap.participants
  end

  test "a page that goes away leaves, with its row", ctx do
    gate(true)
    {pid, a, _snap} = join_as(ctx.session, ctx.ada, :a)
    assert Enum.any?(rows(ctx), &(&1.participant_id == a))

    Process.unlink(pid)
    Process.exit(pid, :kill)

    assert_eventually(fn -> assert Session.snapshot(ctx.session).participants == [] end)
    assert_eventually(fn -> assert rows(ctx) == [] end)
  end

  test "an unknown item is refused", ctx do
    gate(true)
    {_pid, a, _snap} = join_as(ctx.session, ctx.ada, :a)
    assert {:error, :unknown_item} = Session.focus(ctx.session, a, "test:1")
    assert {:error, :unknown_item} = Session.propose(ctx.session, a, "candidate:x", "dismiss", "")
  end

  describe "claim_first" do
    test "two participants opening the same queue at once get different items", ctx do
      gate(true)
      {_pa, a, _snap} = join_as(ctx.session, ctx.ada, :a)
      {_pb, b, _snap} = join_as(ctx.session, ctx.bob, :b)
      queue = [item(), item(), item()]

      claimed =
        [a, b]
        |> Enum.map(fn id ->
          Task.async(fn -> Session.claim_first(ctx.session, id, queue) end)
        end)
        |> Task.await_many()
        |> Enum.map(fn {:ok, claimed} -> claimed end)

      assert Enum.sort(claimed) == Enum.sort(Enum.take(queue, 2))

      foci = Session.snapshot(ctx.session).participants |> Map.new(&{&1.id, &1.focus})
      assert Enum.sort([foci[a], foci[b]]) == Enum.sort(claimed)
    end

    test "passes over held items and takes the first when every one is held", ctx do
      gate(true)
      {_pa, a, _snap} = join_as(ctx.session, ctx.ada, :a)
      {_pb, b, _snap} = join_as(ctx.session, ctx.bob, :b)
      [c1, c2] = [item(), item()]

      assert {:ok, ^c1} = Session.claim_first(ctx.session, a, [c1, c2])
      assert {:ok, ^c2} = Session.claim_first(ctx.session, b, [c1, c2])
      # Its own focus does not hold an item against itself.
      assert {:ok, ^c1} = Session.claim_first(ctx.session, a, [c1, c2])
      # Everything held by others: the first, as a hint and not a lock.
      assert {:ok, ^c2} = Session.claim_first(ctx.session, a, [c2])
      assert {:ok, nil} = Session.claim_first(ctx.session, a, [])

      foci = Session.snapshot(ctx.session).participants |> Map.new(&{&1.id, &1.focus})
      assert foci == %{a => c2, b => c2}
    end

    test "refuses unknown items and participants that are not joined", ctx do
      gate(true)
      {_pa, a, _snap} = join_as(ctx.session, ctx.ada, :a)
      assert {:error, :unknown_item} = Session.claim_first(ctx.session, a, [item(), "test:1"])
      assert {:error, :not_joined} = Session.claim_first(ctx.session, "lv:nobody", [item()])
    end
  end

  describe "agents" do
    test "join as lease participants, propose, and read what happened since", ctx do
      gate(true)
      {_pa, a, _snap} = join_as(ctx.session, ctx.ada, :a)
      {:ok, agent_id, snap} = Session.join(ctx.session, agent(ctx.ada), lease: true)
      assert "mcp:" <> _ = agent_id

      assert %{participant_kind: :agent, name: "review-agent"} =
               Enum.find(snap.participants, &(&1.id == agent_id))

      c1 = item()
      :ok = Session.focus(ctx.session, agent_id, c1, "checking $.requestId")

      assert {:ok, %{verdict: "dismiss"}} =
               Session.propose(ctx.session, agent_id, c1, "dismiss", "only a request id changed")

      assert_receive {:a, {:review, _, {:proposals, %{^c1 => %{by: "review-agent"}}}}}

      Phoenix.PubSub.broadcast(
        Alternera.PubSub,
        "tenant:#{ctx.tenant.id}:tests",
        {:review_decided,
         %{item: c1, test_id: Ecto.UUID.generate(), verdict: :dismissed, by: "Ada"}}
      )

      # The decision settles the candidate, so its proposal goes.
      assert_receive {:a, {:review, _, {:proposals, proposals}}}
      assert proposals == %{}

      assert {:ok, changes} = Session.changes_since(ctx.session, agent_id, 0)

      assert [%{type: "proposed", seq: 1}, %{type: "decided", by: "Ada", verdict: :dismissed}] =
               changes.events

      assert {:ok, %{events: []}} = Session.changes_since(ctx.session, agent_id, changes.seq)
      assert Enum.any?(changes.participants, &(&1.id == a))
    end

    test "a person declines a proposal", ctx do
      gate(true)
      {_pa, a, _snap} = join_as(ctx.session, ctx.ada, :a)
      {:ok, agent_id, _snap} = Session.join(ctx.session, agent(ctx.ada), lease: true)
      c1 = item()
      {:ok, _} = Session.propose(ctx.session, agent_id, c1, "accept_all", "the upstream moved")
      :ok = Session.drop_proposal(ctx.session, a, c1)

      assert {:ok, %{proposals: [], events: [_, %{type: "declined", by: "Ada"}]}} =
               Session.changes_since(ctx.session, agent_id, 0)
    end

    test "only the actor that joined holds the participant", ctx do
      gate(true)
      {:ok, agent_id, _snap} = Session.join(ctx.session, agent(ctx.ada), lease: true)
      assert Session.held_by?(ctx.session, agent_id, agent(ctx.ada))
      refute Session.held_by?(ctx.session, agent_id, agent(ctx.bob))
      refute Session.held_by?(ctx.session, agent_id, ctx.ada)
    end

    test "a lease not renewed runs out" do
      tenant = create_tenant(%{name: "Review lease #{System.unique_integer([:positive])}"})
      ada = create_user(%{name: "Ada"})
      create_membership(ada, tenant, "tenant_admin")

      {:ok, session} =
        Alternera.Review.Sessions.open(tenant.id, lease_ms: 50, heartbeat_ms: 20)

      on_exit(fn ->
        DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, session)
      end)

      {:ok, agent_id, _snap} = Session.join(session, agent(ada), lease: true)
      assert_eventually(fn -> assert Session.snapshot(session).participants == [] end)
      assert {:error, :not_joined} = Session.changes_since(session, agent_id, 0)
    end
  end

  describe "the :collaborative_editing gate" do
    test "without it a second person is refused with who reviews; agents always join", ctx do
      gate(false)
      {_pa, _a, _snap} = join_as(ctx.session, ctx.ada, :a)

      log =
        warnings(fn ->
          assert {_pid, {:error, {:review_cap, ["Ada"]}}} = join_as(ctx.session, ctx.bob, :b)
        end)

      assert log =~ "refused"
      assert {:ok, _id, _snap} = Session.join(ctx.session, agent(ctx.bob), lease: true)
      assert {_pid, _a2, _snap} = join_as(ctx.session, ctx.ada, :a2)
    end

    test "a reviewer of another instance counts", ctx do
      gate(false)

      Participant
      |> Ash.Changeset.for_create(
        :upsert,
        %{
          tenant_id: ctx.tenant.id,
          kind: :review,
          document_id: "tenant",
          participant_id: "lv:remote",
          instance_id: "another-instance",
          name: "Rita",
          participant_kind: :user,
          mode: :edit,
          last_seen: DateTime.utc_now()
        },
        actor: SystemActor.new(),
        tenant: ctx.tenant.id
      )
      |> Ash.create!()

      warnings(fn ->
        assert {_pid, {:error, {:review_cap, ["Rita"]}}} = join_as(ctx.session, ctx.ada, :a)
      end)

      assert Enum.any?(Sessions.participants(ctx.tenant.id), &(&1.name == "Rita"))
    end

    test "with it there is no limit", ctx do
      gate(true)
      {_pa, _a, _snap} = join_as(ctx.session, ctx.ada, :a)
      assert {_pid, _b, _snap} = join_as(ctx.session, ctx.bob, :b)
    end
  end

  test "review rows are no editing session's", ctx do
    gate(true)
    {_pa, _a, _snap} = join_as(ctx.session, ctx.ada, :a)
    assert Alternera.Editing.Sessions.list(ctx.tenant.id) == []
  end
end
