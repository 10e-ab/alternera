defmodule AlterneraProxy.Monitoring.SystemNotificationsTest do
  @moduledoc """
  Contract for the installation-scoped system-notification producer
  (`specs/034-critical-system-event/contracts/system_notifications.md` §1–2,
  invariants I1–I6).

  Every notification this facade writes is installation-scoped
  (`tenant_id: nil`) and category `:system`. The interesting behavior is at
  the edges: what a repeat call does, what an *acknowledged* row does, and
  what recovery must undo.
  """
  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog
  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.Accounts.Notification
  alias AlterneraProxy.Monitoring.SystemNotifications
  alias AlterneraProxy.Workers.DataCleanupWorker
  alias Ecto.Adapters.SQL

  @ref "system:test_condition"
  @topic "notifications:installation"

  defp system, do: AlterneraProxy.SystemActor.new()

  defp fetch(ref \\ @ref) do
    Notification
    |> Ash.Query.filter(is_nil(tenant_id) and reference_id == ^ref)
    |> Ash.read!(actor: system(), authorize?: false)
    |> List.first()
  end

  defp raise_condition(opts \\ []) do
    SystemNotifications.upsert(
      Keyword.get(opts, :reference, @ref),
      Keyword.get(opts, :severity, :error),
      Keyword.get(opts, :title, "Test condition"),
      Keyword.get(opts, :message, "Something is wrong"),
      metadata: Keyword.get(opts, :metadata, %{})
    )
  end

  defp acknowledge!(notification) do
    user = create_user()

    Ash.update!(notification, %{acknowledged_by_id: user.id},
      action: :acknowledge,
      actor: system(),
      authorize?: false
    )
  end

  setup do
    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, @topic)
    :ok
  end

  describe "upsert/5 — creating and refreshing" do
    test "creates an installation-scoped :system notification and broadcasts" do
      assert :created = raise_condition()

      notification = fetch()
      assert notification.tenant_id == nil
      assert notification.category == :system
      assert notification.severity == :error
      assert notification.title == "Test condition"
      assert notification.message == "Something is wrong"
      assert notification.acknowledged == false
      assert notification.link == "/admin?admin_tab=notifications"

      assert_receive {:notifications_updated, :installation}
    end

    # I1: a steady condition must not spam the operator or the UI.
    test "identical visible content produces one row and one broadcast" do
      assert :created = raise_condition()
      assert_receive {:notifications_updated, :installation}

      assert :unchanged = raise_condition()

      refute_receive {:notifications_updated, :installation}, 100

      assert Notification
             |> Ash.Query.filter(is_nil(tenant_id) and reference_id == ^@ref)
             |> Ash.read!(actor: system(), authorize?: false)
             |> length() == 1
    end

    # Metadata moves every tick by construction (counts, timestamps). If it
    # counted as a change the UI would refresh forever on a steady condition.
    test "a metadata-only change is not a visible change" do
      assert :created = raise_condition(metadata: %{"count" => 1})
      assert_receive {:notifications_updated, :installation}

      assert :unchanged = raise_condition(metadata: %{"count" => 2})
      refute_receive {:notifications_updated, :installation}, 100
    end

    test "changed severity/title/message updates the row and broadcasts" do
      assert :created = raise_condition(message: "1200 ports open")
      assert_receive {:notifications_updated, :installation}

      assert :updated = raise_condition(message: "3192 ports open")
      assert_receive {:notifications_updated, :installation}

      assert fetch().message == "3192 ports open"
    end
  end

  describe "upsert/5 — acknowledged rows" do
    # I2: acknowledgement silences an ongoing condition. The resource's
    # upsert_condition refuses the write, which surfaces as StaleRecord; that
    # is the design working, not a failure, and must not reach error.log.
    test "returns :acknowledged, changes nothing, and logs no error" do
      assert :created = raise_condition(message: "first")
      acknowledge!(fetch())

      log =
        capture_log(fn ->
          assert :acknowledged = raise_condition(message: "second")
        end)

      refute log =~ "[error]"

      notification = fetch()
      assert notification.acknowledged == true
      assert notification.message == "first"
    end

    test "does not broadcast for an acknowledged row" do
      assert :created = raise_condition()
      assert_receive {:notifications_updated, :installation}
      acknowledge!(fetch())

      assert :acknowledged = raise_condition(message: "changed")
      refute_receive {:notifications_updated, :installation}, 100
    end
  end

  describe "resolve/1" do
    # The row is KEPT: an operator who was away should still be able to see
    # that something broke and then recovered. It leaves the banner by way of
    # `resolved_at`, not by being deleted.
    test "marks the row resolved instead of destroying it, and broadcasts" do
      assert :created = raise_condition()
      assert_receive {:notifications_updated, :installation}

      assert :resolved = SystemNotifications.resolve(@ref)

      notification = fetch()
      assert notification != nil
      assert notification.resolved_at != nil
      assert SystemNotifications.fetch_active(@ref) == nil

      assert_receive {:notifications_updated, :installation}
    end

    # I3: recovery must free the slot even when the operator silenced it,
    # otherwise the acknowledged row absorbs the next occurrence forever.
    test "resolves an acknowledged row too" do
      assert :created = raise_condition()
      acknowledge!(fetch())

      assert :resolved = SystemNotifications.resolve(@ref)
      assert fetch().resolved_at != nil
      assert SystemNotifications.fetch_active(@ref) == nil
    end

    test "resolving twice is a quiet no-op" do
      assert :created = raise_condition()
      assert :resolved = SystemNotifications.resolve(@ref)
      assert_receive {:notifications_updated, :installation}
      assert_receive {:notifications_updated, :installation}

      log =
        capture_log(fn ->
          assert :not_found = SystemNotifications.resolve(@ref)
        end)

      refute log =~ "[error]"
      refute_receive {:notifications_updated, :installation}, 100
    end

    test "is a quiet no-op when nothing is raised" do
      log =
        capture_log(fn ->
          assert :not_found = SystemNotifications.resolve(@ref)
        end)

      refute log =~ "[error]"
      refute_receive {:notifications_updated, :installation}, 100
    end
  end

  # I4: the whole point of freeing the slot on recovery — a recurrence must be
  # visible again, unacknowledged, rather than silently swallowed.
  describe "recurrence after recovery" do
    test "revives the row: visible again, unacknowledged, no longer resolved" do
      assert :created = raise_condition()
      acknowledge!(fetch())
      assert :resolved = SystemNotifications.resolve(@ref)

      assert :created = raise_condition(message: "it is back")

      notification = fetch()
      assert notification.acknowledged == false
      assert notification.acknowledged_at == nil
      assert notification.acknowledged_by_id == nil
      assert notification.resolved_at == nil
      assert notification.message == "it is back"
      assert SystemNotifications.fetch_active(@ref) != nil
    end

    test "revival broadcasts so open sessions see it return" do
      assert :created = raise_condition()
      assert :resolved = SystemNotifications.resolve(@ref)
      # drain the raise + resolve broadcasts
      assert_receive {:notifications_updated, :installation}
      assert_receive {:notifications_updated, :installation}

      assert :created = raise_condition()
      assert_receive {:notifications_updated, :installation}
    end

    test "reuses the single row rather than accumulating duplicates" do
      for _ <- 1..3 do
        raise_condition()
        SystemNotifications.resolve(@ref)
      end

      assert Notification
             |> Ash.Query.filter(is_nil(tenant_id) and reference_id == ^@ref)
             |> Ash.read!(actor: system(), authorize?: false)
             |> length() == 1
    end
  end

  # The facade decides revive-vs-refresh from a read taken before the write,
  # so a concurrent resolve between the two leaves the refresh running against
  # a row it believed was active. Driven directly here, since the interleaving
  # cannot be staged through the facade.
  describe "a refresh that races a resolve" do
    test "does not leave a resolved row carrying a live condition" do
      assert :created = raise_condition()
      assert :resolved = SystemNotifications.resolve(@ref)

      # Exactly what the facade's refresh branch would do, had the resolve
      # landed after its read.
      {:ok, _} =
        Ash.create(
          Notification,
          %{
            tenant_id: nil,
            category: :system,
            severity: :error,
            title: "Test condition",
            message: "still happening",
            reference_id: @ref,
            link: "/admin?admin_tab=notifications",
            link_text: "View system notifications",
            metadata: %{}
          },
          actor: system(),
          authorize?: false
        )

      notification = fetch()
      assert notification.message == "still happening"

      # The row describes something happening now, so it must not still be
      # filed as recovered — that combination is invisible everywhere.
      assert notification.resolved_at == nil
      assert SystemNotifications.fetch_active(@ref) != nil
    end
  end

  describe "isolation from other producers" do
    test "only touches its own reference" do
      assert :created = raise_condition(reference: "system:one")
      assert :created = raise_condition(reference: "system:two")

      assert :resolved = SystemNotifications.resolve("system:one")

      assert SystemNotifications.fetch_active("system:one") == nil
      assert SystemNotifications.fetch_active("system:two") != nil
    end

    # Kept-as-history rows would otherwise pile up for the life of the
    # installation — the per-tenant sweep cannot see them.
    test "old recovered and acknowledged rows are swept, live ones are not" do
      old = DateTime.utc_now() |> DateTime.add(-31, :day)

      raise_condition(reference: "system:old_recovered")
      raise_condition(reference: "system:old_acknowledged")
      raise_condition(reference: "system:still_broken")

      SystemNotifications.resolve("system:old_recovered")
      acknowledge!(fetch("system:old_acknowledged"))

      # Backdate both so they fall outside the 30-day window. Raw SQL because
      # the resource exposes no action that would let a caller rewrite these
      # timestamps — which is the correct design, not a gap to work around.
      for {ref, column} <- [
            {"system:old_recovered", "resolved_at"},
            {"system:old_acknowledged", "acknowledged_at"}
          ] do
        SQL.query!(
          Repo,
          "UPDATE notifications SET #{column} = $1 WHERE reference_id = $2",
          [old, ref]
        )
      end

      Oban.Testing.perform_job(DataCleanupWorker, %{}, repo: Repo)

      assert fetch("system:old_recovered") == nil
      assert fetch("system:old_acknowledged") == nil
      assert fetch("system:still_broken") != nil
    end

    # I5: `:system` rows share the notifications table with two workers that
    # each run a stale sweep. The cert sweep is category-scoped and the
    # api-key sweep is LIKE-scoped, so neither may touch these rows — pinned
    # here so a future sweep change cannot silently start deleting them.
    test "the certificate and API-key stale sweeps leave :system rows alone" do
      assert :created = raise_condition()

      Oban.Testing.perform_job(AlterneraProxy.Workers.CertificateExpiryChecker, %{}, repo: Repo)
      Oban.Testing.perform_job(AlterneraProxy.Workers.ApiKeyExpiryChecker, %{}, repo: Repo)

      assert fetch() != nil
    end
  end
end
