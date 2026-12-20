defmodule Alternera.Editing.SessionInstancesTest do
  @moduledoc """
  An editing session and other instances: the `Editing.Participant` rows it
  writes and sweeps, the participants of other instances it shows, and the poll
  of the draft row while they are there.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use Alternera.DataCase, async: true

  import Alternera.EditingSessionHelpers
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Editing.Document
  alias Alternera.Editing.Draft
  alias Alternera.Editing.Participant
  alias Alternera.Editing.Session
  alias Alternera.InstanceIdentity
  alias Alternera.SystemActor

  setup do
    setup_session(heartbeat_ms: 50, poll_ms: 50)
  end

  defp system(ctx), do: [actor: SystemActor.new(), tenant: ctx.tenant.id]

  defp rows(ctx) do
    Participant
    |> Ash.Query.filter(document_id == ^ctx.pipeline.id)
    |> Ash.read!(system(ctx))
  end

  defp remote_row(ctx, attrs \\ %{}) do
    Participant
    |> Ash.Changeset.for_create(
      :upsert,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          kind: :pipeline,
          document_id: ctx.pipeline.id,
          participant_id: "lv:remote",
          instance_id: "another-instance",
          name: "Rita",
          participant_kind: :user,
          mode: :edit,
          focus: "tag",
          last_seen: DateTime.utc_now()
        },
        attrs
      ),
      system(ctx)
    )
    |> Ash.create!()
  end

  test "a join writes the participant's row; focus reaches it; a leave deletes it", ctx do
    {_pid, a, _snap} = join_as(ctx.session, ctx.ada, :a)

    assert [%Participant{participant_id: ^a, mode: :edit, name: "Ada"} = row] = rows(ctx)
    assert row.instance_id == InstanceIdentity.id()

    Session.focus(ctx.session, a, "tag")
    assert_eventually(fn -> assert [%Participant{focus: "tag"}] = rows(ctx) end)

    :ok = Session.leave(ctx.session, a)
    assert rows(ctx) == []
  end

  test "a beat deletes the tenant's rows not seen for 90 seconds", ctx do
    {_pid, _a, _snap} = join_as(ctx.session, ctx.ada, :a)

    remote_row(ctx, %{participant_id: "lv:gone", last_seen: DateTime.add(DateTime.utc_now(), -91)})

    assert_eventually(fn -> refute Enum.any?(rows(ctx), &(&1.participant_id == "lv:gone")) end)
  end

  test "a participant of another instance shows as remote, until its row ages out", ctx do
    {_pid, _a, _snap} = join_as(ctx.session, ctx.ada, :a)
    remote_row(ctx)

    assert_receive {:a, {:editing, _, {:presence, participants}}}
                   when length(participants) == 2,
                   1_000

    assert %{name: "Rita", remote: true, focus: "tag"} = Enum.find(participants, & &1.remote)
    assert %{name: "Ada", remote: false} = Enum.find(participants, &(not &1.remote))

    flush_presence()
    remote_row(ctx, %{last_seen: DateTime.add(DateTime.utc_now(), -91)})

    assert_receive {:a, {:editing, _, {:presence, [%{name: "Ada"}]}}}, 1_000
  end

  test "while another instance has participants, its writes to the draft reach this one", ctx do
    {_pid, _a, _snap} = join_as(ctx.session, ctx.ada, :a)
    remote_row(ctx)
    assert_receive {:a, {:editing, _, {:presence, [_, _]}}}, 1_000

    write_from_other_instance(ctx, "renamed elsewhere")

    assert_receive {:a, {:editing, _, {:resync, snapshot}}}, 1_000
    assert snapshot.document["name"] == "renamed elsewhere"
    assert %{"type" => "resynced"} = List.last(snapshot.activity)
  end

  test "without participants of another instance nothing polls the draft", ctx do
    {_pid, _a, _snap} = join_as(ctx.session, ctx.ada, :a)
    write_from_other_instance(ctx, "renamed elsewhere")
    refute_receive {:a, {:editing, _, {:resync, _}}}, 300
  end

  # The presence the join broadcast (Ada alone) is still in the mailbox
  # behind the one with the remote participant; left there, a later
  # `assert_receive` of Ada alone takes it at once instead of waiting for
  # the beat that ages the remote row out, and the poll is still running.
  defp flush_presence do
    receive do
      {:a, {:editing, _, {:presence, _}}} -> flush_presence()
    after
      0 -> :ok
    end
  end

  # What another instance's session does: apply an operation and write it
  # to the draft row with the compare-and-set.
  defp write_from_other_instance(ctx, name) do
    draft = draft(ctx)

    {:ok, document, _op} =
      Document.apply(draft.document, %{"type" => "set_meta", "field" => "name", "value" => name})

    draft
    |> Ash.Changeset.for_update(:apply_op, %{
      base_rev: draft.rev,
      document: document,
      entry: %{"type" => "set_meta", "by" => "Rita", "field" => "name", "rev" => draft.rev + 1},
      last_editor: "Rita"
    })
    |> Ash.update!(system(ctx))
  end

  test "the poll stops once the other instance's participants are gone", ctx do
    {_pid, _a, _snap} = join_as(ctx.session, ctx.ada, :a)
    remote_row(ctx)
    assert_receive {:a, {:editing, _, {:presence, [_, _]}}}, 1_000
    flush_presence()
    remote_row(ctx, %{last_seen: DateTime.add(DateTime.utc_now(), -91)})
    assert_receive {:a, {:editing, _, {:presence, [_]}}}, 1_000

    write_from_other_instance(ctx, "later")
    refute_receive {:a, {:editing, _, {:resync, _}}}, 300
    assert %Draft{} = draft(ctx)
  end
end
