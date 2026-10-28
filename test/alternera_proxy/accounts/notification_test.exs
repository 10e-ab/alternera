defmodule AlterneraProxy.Accounts.NotificationTest do
  @moduledoc """
  Regression/coverage tests for installation-scoped notifications
  (`tenant_id: nil`), added alongside `multitenancy.global? true` so an
  installation-wide fact (e.g. secure-ingress endpoint certificate expiry)
  can be surfaced to super admins only, without a tenant to hang it off of.

  Tenant-scoped notification behaviour (the pre-existing, unchanged path) is
  also pinned here so a regression in the shared policy block is caught.
  """
  use AlterneraProxy.DataCase, async: true
  require Ash.Query
  import Ash.Expr

  import AlterneraProxy.TestHelpers,
    only: [create_user: 1, create_tenant: 1, create_membership: 3]

  alias AlterneraProxy.Accounts.Notification
  alias AlterneraProxy.SystemActor
  alias Ash.Resource.Info

  defp system, do: AlterneraProxy.SystemActor.new()

  # Scoped to this test process rather than the global app env, so the module
  # can stay async (see AlterneraProxy.Licensing.put_test_override/2 docs).
  defp set_features(features) do
    AlterneraProxy.Licensing.put_test_override(:features, features)
  end

  # Ash wraps a filtered-out read as Invalid<NotFound> and an outright policy
  # denial as Forbidden. Both mean "denied"; assert on that property.
  defp assert_denied({:error, %Ash.Error.Forbidden{}}), do: :ok

  defp assert_denied({:error, %Ash.Error.Invalid{errors: errors}}) do
    assert Enum.any?(errors, &match?(%Ash.Error.Query.NotFound{}, &1)),
           "expected a NotFound among #{inspect(errors)}"
  end

  defp assert_denied(other),
    do: flunk("expected the request to be denied, got: #{inspect(other)}")

  defp installation_notification_attrs(overrides \\ %{}) do
    Map.merge(
      %{
        tenant_id: nil,
        category: :certificate_expiry,
        severity: :warning,
        title: "Secure ingress certificate expiring",
        message: "The secure-ingress endpoint certificate expires soon.",
        reference_id: "cert_expiry:secure_ingress:#{Ecto.UUID.generate()}"
      },
      overrides
    )
  end

  defp create_installation_notification(overrides \\ %{}) do
    Notification
    |> Ash.Changeset.for_create(:create, installation_notification_attrs(overrides))
    |> Ash.create!(actor: system())
  end

  describe "installation-scoped notifications (tenant_id: nil)" do
    test "creating one succeeds, without a tenant: option (global? true)" do
      assert {:ok, notification} =
               Notification
               |> Ash.Changeset.for_create(:create, installation_notification_attrs())
               |> Ash.create(actor: system())

      assert notification.tenant_id == nil
      assert notification.category == :certificate_expiry
    end

    test "an ordinary tenant member cannot read it" do
      notification = create_installation_notification()

      tenant = create_tenant(%{})
      member = create_user(%{})
      create_membership(member, tenant, "tenant_admin")

      # exists(tenant.memberships, ...) has nothing to traverse when
      # tenant_id is nil, so the ordinary read policy cannot match.
      Notification |> Ash.get(notification.id, actor: member) |> assert_denied()
    end

    test "an ordinary tenant member cannot read it even as a member of many tenants" do
      notification = create_installation_notification()

      member = create_user(%{})

      for _ <- 1..3 do
        tenant = create_tenant(%{})
        create_membership(member, tenant, "tenant_admin")
      end

      Notification |> Ash.get(notification.id, actor: member) |> assert_denied()
    end

    test "a super admin with :super_admin_bypass enabled can read it" do
      set_features(%{super_admin_bypass: true})
      notification = create_installation_notification()

      admin = create_user(%{is_super_admin: true})

      assert {:ok, loaded} = Ash.get(Notification, notification.id, actor: admin)
      assert loaded.id == notification.id
    end

    test "a super admin CANNOT read it when :super_admin_bypass is disabled" do
      # Documents the real limitation: SuperAdminCheck is the only bypass a
      # super-admin actor gets here, and it is itself licensing-gated. If the
      # feature is off (e.g. Free tier), a super-admin actor is authorized
      # exactly like an ordinary user for this resource — denied, since it
      # has no tenant membership giving it access to a nil-tenant row. The
      # intended consumer (an already-super-admin-gated route/LiveView)
      # reads via the `system` actor bypass instead, which is unaffected by
      # this flag.
      set_features(%{super_admin_bypass: false})
      notification = create_installation_notification()

      admin = create_user(%{is_super_admin: true})

      Notification |> Ash.get(notification.id, actor: admin) |> assert_denied()
    end

    test "the system actor can always read it" do
      notification = create_installation_notification()

      assert {:ok, loaded} = Ash.get(Notification, notification.id, actor: system())
      assert loaded.id == notification.id
    end
  end

  describe "reference_id dedup with tenant_id: nil (unique_reference_per_tenant, nils_distinct? false)" do
    # These pin the exact behaviour CertificateExpiryChecker-style daily
    # upserts rely on: the identity's unique index is built `NULLS NOT
    # DISTINCT`, and the `:create` action itself declares `upsert? true`
    # (with `upsert_identity :unique_reference_per_tenant`), so a plain
    # `Ash.create` call — no explicit `action: :upsert` or `upsert?: true`
    # option needed at the call site — merges into the existing row instead
    # of erroring or inserting a duplicate.
    defp count_by_reference(reference_id) do
      Notification
      |> Ash.Query.filter(expr(reference_id == ^reference_id))
      |> Ash.read!(authorize?: false)
      |> length()
    end

    test "a second create with the same reference_id and tenant_id: nil UPSERTS (same id, merged fields), not an error, not a duplicate row" do
      reference_id = "cert_expiry:secure_ingress:#{Ecto.UUID.generate()}"

      assert {:ok, first} =
               Notification
               |> Ash.Changeset.for_create(
                 :create,
                 installation_notification_attrs(%{
                   reference_id: reference_id,
                   title: "Certificate expiring soon"
                 })
               )
               |> Ash.create(actor: system())

      assert {:ok, second} =
               Notification
               |> Ash.Changeset.for_create(
                 :create,
                 installation_notification_attrs(%{
                   reference_id: reference_id,
                   title: "Certificate expiring very soon"
                 })
               )
               |> Ash.create(actor: system())

      # Same row (upsert), not {:error, ...} and not a second row.
      assert second.id == first.id
      assert second.title == "Certificate expiring very soon"
      assert second.inserted_at == first.inserted_at
      assert DateTime.compare(second.updated_at, first.updated_at) in [:gt, :eq]

      assert count_by_reference(reference_id) == 1
    end

    test "three creates with the same reference_id and tenant_id: nil still collapse to one row" do
      reference_id = "cert_expiry:secure_ingress:#{Ecto.UUID.generate()}"

      for title <- ["v1", "v2", "v3"] do
        assert {:ok, _} =
                 Notification
                 |> Ash.Changeset.for_create(
                   :create,
                   installation_notification_attrs(%{reference_id: reference_id, title: title})
                 )
                 |> Ash.create(actor: system())
      end

      assert count_by_reference(reference_id) == 1
    end
  end

  describe "tenant-scoped notifications (unchanged behaviour)" do
    setup do
      tenant = create_tenant(%{})
      member = create_user(%{})
      create_membership(member, tenant, "tenant_admin")

      %{tenant: tenant, member: member}
    end

    defp create_tenant_notification(tenant, overrides \\ %{}) do
      attrs =
        Map.merge(
          %{
            tenant_id: tenant.id,
            category: :certificate_expiry,
            severity: :warning,
            title: "Tenant certificate expiring",
            message: "A tenant certificate expires soon.",
            reference_id: "cert_expiry:tenant_cert:#{Ecto.UUID.generate()}"
          },
          overrides
        )

      Notification
      |> Ash.Changeset.for_create(:create, attrs)
      |> Ash.create!(actor: system(), tenant: tenant.id)
    end

    test "a tenant member can read their own tenant's notification", ctx do
      notification = create_tenant_notification(ctx.tenant)

      assert {:ok, loaded} =
               Ash.get(Notification, notification.id, actor: ctx.member, tenant: ctx.tenant.id)

      assert loaded.id == notification.id
    end

    test "a member of another tenant cannot read it", ctx do
      notification = create_tenant_notification(ctx.tenant)

      other_tenant = create_tenant(%{})
      outsider = create_user(%{})
      create_membership(outsider, other_tenant, "tenant_admin")

      Notification
      |> Ash.get(notification.id, actor: outsider, tenant: ctx.tenant.id)
      |> assert_denied()
    end

    test "an ordinary member can acknowledge their own tenant's notification", ctx do
      notification = create_tenant_notification(ctx.tenant)

      assert {:ok, updated} =
               notification
               |> Ash.Changeset.for_update(:acknowledge, %{acknowledged_by_id: ctx.member.id},
                 actor: ctx.member,
                 tenant: ctx.tenant.id
               )
               |> Ash.update()

      assert updated.acknowledged == true
    end

    test "per-tenant reference_id dedup still upserts a second create into the same row", ctx do
      reference_id = "cert_expiry:tenant_cert:#{Ecto.UUID.generate()}"

      first = create_tenant_notification(ctx.tenant, %{reference_id: reference_id, title: "v1"})
      second = create_tenant_notification(ctx.tenant, %{reference_id: reference_id, title: "v2"})

      assert second.id == first.id
      assert second.title == "v2"

      count =
        Notification
        |> Ash.Query.filter(expr(reference_id == ^reference_id and tenant_id == ^ctx.tenant.id))
        |> Ash.read!(authorize?: false)
        |> length()

      assert count == 1
    end

    test "two different tenants may share the same reference_id without colliding", ctx do
      other_tenant = create_tenant(%{})
      reference_id = "cert_expiry:tenant_cert:#{Ecto.UUID.generate()}"

      notif1 = create_tenant_notification(ctx.tenant, %{reference_id: reference_id})
      notif2 = create_tenant_notification(other_tenant, %{reference_id: reference_id})

      assert notif1.id != notif2.id
      assert notif1.tenant_id == ctx.tenant.id
      assert notif2.tenant_id == other_tenant.id

      count =
        Notification
        |> Ash.Query.filter(expr(reference_id == ^reference_id))
        |> Ash.read!(authorize?: false)
        |> length()

      assert count == 2
    end
  end

  describe "severity_rank" do
    # The Elixir function and the Ash calculation are two spellings of one
    # table — one sorts the merged banner list in memory, the other sorts
    # Ash-side reads. Adding a severity to the `one_of` constraint without
    # updating both would sort those two paths differently.
    test "the function and the Ash calculation agree for every allowed severity" do
      severities =
        Notification
        |> Info.attribute(:severity)
        |> Map.fetch!(:constraints)
        |> Keyword.fetch!(:one_of)

      for severity <- severities do
        notification =
          Notification
          |> Ash.Changeset.for_create(:create, %{
            tenant_id: nil,
            category: :system,
            severity: severity,
            title: "rank #{severity}",
            message: "rank check",
            reference_id: "system:rank:#{severity}"
          })
          |> Ash.create!(actor: SystemActor.new())
          |> Ash.load!([:severity_rank], actor: SystemActor.new())

        assert notification.severity_rank == Notification.severity_rank(severity),
               "severity_rank disagrees for #{severity}"
      end
    end

    test "errors outrank warnings, which outrank info" do
      assert Notification.severity_rank(:error) > Notification.severity_rank(:warning)
      assert Notification.severity_rank(:warning) > Notification.severity_rank(:info)
    end
  end
end
