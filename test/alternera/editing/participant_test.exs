defmodule Alternera.Editing.ParticipantTest do
  @moduledoc """
  `Editing.Participant`: the heartbeat upsert and the 90-second liveness window.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Editing.Participant
  alias Alternera.SystemActor
  alias Alternera.TestHelpers

  setup do
    {:ok, tenant: TestHelpers.create_tenant()}
  end

  defp opts(tenant), do: [actor: SystemActor.new(), tenant: tenant.id]

  defp upsert(tenant, attrs) do
    Participant
    |> Ash.Changeset.for_create(
      :upsert,
      Map.merge(
        %{
          tenant_id: tenant.id,
          kind: :pipeline,
          document_id: "doc-1",
          participant_id: "c1",
          instance_id: "i1",
          name: "Ann",
          participant_kind: :user,
          mode: :edit,
          last_seen: DateTime.utc_now()
        },
        attrs
      ),
      opts(tenant)
    )
    |> Ash.create!()
  end

  defp for_draft(tenant) do
    Participant
    |> Ash.Query.for_read(:for_draft, %{kind: :pipeline, document_id: "doc-1"}, opts(tenant))
    |> Ash.read!()
  end

  test "upserting twice leaves one row, updated", %{tenant: t} do
    first = upsert(t, %{})
    second = upsert(t, %{focus: "step-3", mode: :watch})

    assert first.id == second.id
    assert [row] = for_draft(t)
    assert row.focus == "step-3"
    assert row.mode == :watch
  end

  test "for_draft leaves out a participant last seen 2 minutes ago; stale returns it", %{
    tenant: t
  } do
    upsert(t, %{})
    gone = upsert(t, %{participant_id: "c2", last_seen: DateTime.add(DateTime.utc_now(), -120)})

    assert ["c1"] == t |> for_draft() |> Enum.map(& &1.participant_id)

    stale = Participant |> Ash.Query.for_read(:stale, %{}, opts(t)) |> Ash.read!()
    assert [gone.id] == Enum.map(stale, & &1.id)
  end
end
