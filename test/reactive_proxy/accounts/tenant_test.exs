defmodule ReactiveProxy.Accounts.TenantTest do
  @moduledoc """
  Tests for tenant protocol control fields and validations.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Accounts.Tenant

  defp create_tenant do
    Tenant
    |> Ash.Changeset.for_create(:create, %{name: "Test Tenant #{System.unique_integer()}"})
    |> Ash.create(authorize?: false)
  end

  describe "protocol control field defaults" do
    test "new tenant has default allowed_inbound_protocols" do
      {:ok, tenant} = create_tenant()
      assert tenant.allowed_inbound_protocols == [:http1, :https1, :h2c, :h2, :ws, :wss]
    end

    test "new tenant has default allowed_outbound_protocols" do
      {:ok, tenant} = create_tenant()
      assert tenant.allowed_outbound_protocols == [:http1, :https1, :h2c, :h2]
    end

    test "new tenant has default protocol_bridging" do
      {:ok, tenant} = create_tenant()
      assert tenant.protocol_bridging == :any
    end

    test "new tenant has default allowed_protocol_bridges" do
      {:ok, tenant} = create_tenant()
      assert tenant.allowed_protocol_bridges == []
    end

    test "new tenant has force_parse_reserialize defaulted to true (spec 021-implement-a-byte)" do
      {:ok, tenant} = create_tenant()
      assert tenant.force_parse_reserialize == true
    end
  end

  describe "force_parse_reserialize toggle" do
    setup do
      {:ok, tenant} = create_tenant()
      {:ok, tenant: tenant}
    end

    test "can be flipped to false via update_protocol", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_protocol, %{force_parse_reserialize: false})
        |> Ash.update(authorize?: false)

      assert updated.force_parse_reserialize == false
    end

    test "can be flipped back to true", %{tenant: tenant} do
      {:ok, off} =
        tenant
        |> Ash.Changeset.for_update(:update_protocol, %{force_parse_reserialize: false})
        |> Ash.update(authorize?: false)

      {:ok, on} =
        off
        |> Ash.Changeset.for_update(:update_protocol, %{force_parse_reserialize: true})
        |> Ash.update(authorize?: false)

      assert on.force_parse_reserialize == true
    end
  end

  describe "allowed_inbound_protocols validations" do
    setup do
      {:ok, tenant} = create_tenant()
      {:ok, tenant: tenant}
    end

    test "accepts valid inbound protocol combinations", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_protocol, %{
          allowed_inbound_protocols: [:http1, :https1, :h2c, :h2]
        })
        |> Ash.update(authorize?: false)

      assert updated.allowed_inbound_protocols == [:http1, :https1, :h2c, :h2]
    end

    test "accepts single inbound protocol", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_protocol, %{
          allowed_inbound_protocols: [:http1]
        })
        |> Ash.update(authorize?: false)

      assert updated.allowed_inbound_protocols == [:http1]
    end

    test "rejects empty allowed_inbound_protocols list", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_protocol, %{
          allowed_inbound_protocols: []
        })
        |> Ash.update(authorize?: false)

      assert {:error, _} = result
    end

    test "rejects invalid inbound protocol atoms", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_protocol, %{
          allowed_inbound_protocols: [:http1, :bogus]
        })
        |> Ash.update(authorize?: false)

      assert {:error, _} = result
    end

    test "rejects :ws without :http1 in the list", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_protocol, %{
          allowed_inbound_protocols: [:https1, :ws]
        })
        |> Ash.update(authorize?: false)

      assert {:error, _} = result
    end

    test "rejects :wss without :https1 in the list", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_protocol, %{
          allowed_inbound_protocols: [:http1, :wss]
        })
        |> Ash.update(authorize?: false)

      assert {:error, _} = result
    end

    test "accepts :ws when :http1 is present", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_protocol, %{
          allowed_inbound_protocols: [:http1, :ws]
        })
        |> Ash.update(authorize?: false)

      assert :ws in updated.allowed_inbound_protocols
      assert :http1 in updated.allowed_inbound_protocols
    end

    test "accepts :wss when :https1 is present", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_protocol, %{
          allowed_inbound_protocols: [:https1, :wss]
        })
        |> Ash.update(authorize?: false)

      assert :wss in updated.allowed_inbound_protocols
      assert :https1 in updated.allowed_inbound_protocols
    end

    test "accepts all six protocols together", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_protocol, %{
          allowed_inbound_protocols: [:http1, :https1, :h2c, :h2, :ws, :wss]
        })
        |> Ash.update(authorize?: false)

      assert length(updated.allowed_inbound_protocols) == 6
    end
  end

  describe "allowed_outbound_protocols validations" do
    setup do
      {:ok, tenant} = create_tenant()
      {:ok, tenant: tenant}
    end

    test "accepts valid outbound protocol combinations", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_protocol, %{
          allowed_outbound_protocols: [:http1, :https1]
        })
        |> Ash.update(authorize?: false)

      assert updated.allowed_outbound_protocols == [:http1, :https1]
    end

    test "rejects empty allowed_outbound_protocols list", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_protocol, %{
          allowed_outbound_protocols: []
        })
        |> Ash.update(authorize?: false)

      assert {:error, _} = result
    end

    test "rejects invalid outbound protocol atoms", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_protocol, %{
          allowed_outbound_protocols: [:http1, :ws]
        })
        |> Ash.update(authorize?: false)

      assert {:error, _} = result
    end
  end

  describe "protocol_bridging and allowed_protocol_bridges" do
    setup do
      {:ok, tenant} = create_tenant()
      {:ok, tenant: tenant}
    end

    test "accepts valid protocol_bridging values", %{tenant: tenant} do
      for bridging <- [:any, :same_only, :upgrade_only] do
        {:ok, updated} =
          tenant
          |> Ash.Changeset.for_update(:update_protocol, %{protocol_bridging: bridging})
          |> Ash.update(authorize?: false)

        assert updated.protocol_bridging == bridging
      end

      # :explicit requires at least one bridge
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_protocol, %{
          protocol_bridging: :explicit,
          allowed_protocol_bridges: [:http1_http1]
        })
        |> Ash.update(authorize?: false)

      assert updated.protocol_bridging == :explicit
    end

    test "accepts valid bridges when bridging is :explicit", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_protocol, %{
          protocol_bridging: :explicit,
          allowed_protocol_bridges: [:http1_http1, :https1_h2]
        })
        |> Ash.update(authorize?: false)

      assert updated.protocol_bridging == :explicit
      assert updated.allowed_protocol_bridges == [:http1_http1, :https1_h2]
    end

    test "rejects empty bridges when bridging is :explicit", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_protocol, %{
          protocol_bridging: :explicit,
          allowed_protocol_bridges: []
        })
        |> Ash.update(authorize?: false)

      assert {:error, _} = result
    end

    test "rejects invalid bridges when bridging is :explicit", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_protocol, %{
          protocol_bridging: :explicit,
          allowed_protocol_bridges: [:bogus_bridge]
        })
        |> Ash.update(authorize?: false)

      assert {:error, _} = result
    end

    test "ignores bridge validation when bridging is not :explicit", %{tenant: tenant} do
      # When bridging is :any, the bridges list is not validated
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_protocol, %{
          protocol_bridging: :any,
          allowed_protocol_bridges: []
        })
        |> Ash.update(authorize?: false)

      assert updated.protocol_bridging == :any
    end
  end

  describe "create action with protocol fields" do
    test "create accepts protocol fields" do
      {:ok, tenant} =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "Proto Tenant #{System.unique_integer()}",
          allowed_inbound_protocols: [:http1, :https1],
          allowed_outbound_protocols: [:http1],
          protocol_bridging: :same_only,
          allowed_protocol_bridges: []
        })
        |> Ash.create(authorize?: false)

      assert tenant.allowed_inbound_protocols == [:http1, :https1]
      assert tenant.allowed_outbound_protocols == [:http1]
      assert tenant.protocol_bridging == :same_only
      assert tenant.allowed_protocol_bridges == []
    end

    test "create validates ws-without-http1 dependency" do
      result =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "Bad Tenant #{System.unique_integer()}",
          allowed_inbound_protocols: [:https1, :ws]
        })
        |> Ash.create(authorize?: false)

      assert {:error, _} = result
    end
  end

  describe "update action with protocol fields" do
    test "generic update accepts protocol fields" do
      {:ok, tenant} = create_tenant()

      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update, %{
          allowed_inbound_protocols: [:http1, :h2c],
          allowed_outbound_protocols: [:http1, :h2c]
        })
        |> Ash.update(authorize?: false)

      assert updated.allowed_inbound_protocols == [:http1, :h2c]
      assert updated.allowed_outbound_protocols == [:http1, :h2c]
    end
  end
end
