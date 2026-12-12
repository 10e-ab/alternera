defmodule Alternera.Editing.SessionEndedTest do
  @moduledoc """
  How a new pipeline's draft ends (`Editing.EndedDrafts`): observers hear the
  outcome, and the key stays closed after a Create or a Discard, while a
  draft that merely idled out starts again.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Pipeline

  setup do
    tenant = create_tenant(%{name: "Ended #{System.unique_integer([:positive])}"})
    ada = create_user(%{name: "Ada"})
    create_membership(ada, tenant, "tenant_admin")
    {:ok, tenant: tenant, ada: ada, key: Sessions.new_key(tenant.id, :pipeline)}
  end

  defp filled(session, participant) do
    for {field, value} <- [{"name", "Ended"}, {"host_pattern", "ended.example.com"}] do
      {:ok, _rev} =
        Session.apply(session, participant, %{
          "type" => "set_meta",
          "field" => field,
          "value" => value
        })
    end

    # An enabled pipeline is created with a response source (`Kinds.Pipeline`).
    {:ok, _rev} =
      Session.apply(session, participant, %{
        "type" => "insert_node",
        "list" => "implementation",
        "index" => 0,
        "node" => %{"type" => "upstream", "id" => "upstream"}
      })
  end

  defp stopped(session) do
    ref = Process.monitor(session)
    assert_receive {:DOWN, ^ref, :process, ^session, _reason}, 2_000
  end

  test "a Create tells observers who and what, and closes the key", ctx do
    {:ok, session} = Sessions.open(ctx.key)
    {:ok, participant, _snapshot} = Session.join(session, ctx.ada)
    filled(session, participant)
    Session.observe(session)

    assert {:ok, %{created: true, pipeline_id: id}} = Session.commit(session, participant)
    id = to_string(id)
    key = ctx.key

    assert_receive {:editing_observed_ended, ^key,
                    %{outcome: {:created, ^id}, by: "Ada", participant_id: ^participant} = info}

    stopped(session)
    assert Sessions.open(key) == {:error, {:draft_ended, info}}
    assert Sessions.ended(key) == {:ok, info}
    assert [_one] = Ash.read!(Pipeline, tenant: ctx.tenant.id, authorize?: false)
  end

  test "a Discard tells observers and closes the key", ctx do
    {:ok, session} = Sessions.open(ctx.key)
    {:ok, participant, _snapshot} = Session.join(session, ctx.ada)
    Session.observe(session)

    assert :ok = Session.discard(session, participant)
    key = ctx.key
    assert_receive {:editing_observed_ended, ^key, %{outcome: :discarded, by: "Ada"}}
    stopped(session)
    assert {:error, {:draft_ended, %{outcome: :discarded}}} = Sessions.open(key)
  end

  test "an idle timeout is no ending: the key opens again and observers hear nothing", ctx do
    {:ok, session} = Sessions.open(ctx.key, idle_ms: 10)
    Session.observe(session)
    stopped(session)

    refute_received {:editing_observed_ended, _key, _info}
    assert Sessions.ended(ctx.key) == :error
    assert {:ok, again} = Sessions.open(ctx.key, idle_ms: 60_000)
    assert again != session
    assert {:ok, _participant, _snapshot} = Session.join(again, ctx.ada)
  end

  test "a saved pipeline's save and discard end nothing", ctx do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        name: "Stored #{System.unique_integer([:positive])}",
        host_pattern: "stored.example.com"
      })
      |> Ash.create!(actor: ctx.ada)

    key = Sessions.key(ctx.tenant.id, :pipeline, pipeline.id)
    {:ok, session} = Sessions.open(key)
    {:ok, participant, _snapshot} = Session.join(session, ctx.ada)
    Session.observe(session)

    {:ok, _rev} =
      Session.apply(session, participant, %{
        "type" => "set_meta",
        "field" => "description",
        "value" => "Changed"
      })

    assert {:ok, %{created: false}} = Session.commit(session, participant)
    assert :ok = Session.discard(session, participant)
    assert Process.alive?(session)

    refute_received {:editing_observed_ended, _key, _info}
    assert Sessions.ended(key) == :error
    assert {:ok, ^session} = Sessions.open(key)
  end

  test "a new test's key is not closed", ctx do
    key = Sessions.new_key(ctx.tenant.id, :test)
    {:ok, session} = Sessions.open(key)
    {:ok, participant, _snapshot} = Session.join(session, ctx.ada)

    assert :ok = Session.discard(session, participant)
    stopped(session)
    assert Sessions.ended(key) == :error
  end
end
