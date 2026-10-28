defmodule AlterneraProxy.Accounts.TenantTest do
  @moduledoc """
  Tests for tenant protocol control fields and validations.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant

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

  describe "body pattern regex validations" do
    setup do
      {:ok, tenant} = create_tenant()
      {:ok, tenant: tenant}
    end

    test "accepts valid redact_body_patterns", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_masking, %{
          redact_body_patterns: ["password=\\w+"]
        })
        |> Ash.update(authorize?: false)

      assert updated.redact_body_patterns == ["password=\\w+"]
    end

    test "rejects invalid redact_body_patterns", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_masking, %{
          redact_body_patterns: ["[invalid(regex"]
        })
        |> Ash.update(authorize?: false)

      assert {:error, %Ash.Error.Invalid{} = error} = result
      assert Exception.message(error) =~ "[invalid(regex"
    end

    test "accepts valid mask_body_patterns", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_masking, %{
          mask_body_patterns: ["token=\\d+"]
        })
        |> Ash.update(authorize?: false)

      assert updated.mask_body_patterns == ["token=\\d+"]
    end

    test "rejects invalid mask_body_patterns", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_masking, %{
          mask_body_patterns: ["("]
        })
        |> Ash.update(authorize?: false)

      assert {:error, %Ash.Error.Invalid{} = error} = result
      assert Exception.message(error) =~ "invalid regex pattern"
    end

    # While allow_filter_on_masked_data is off, search strips mask patterns
    # with Postgres regexp_replace, so a mask pattern must use the syntax on
    # which Postgres matches at least what the screen masks.
    test "rejects a mask_body_pattern Postgres would read differently", %{tenant: tenant} do
      for {pattern, reason} <- [{"a++", "possessive"}, {~S<\btoken=\w+>, "backspace"}] do
        result =
          tenant
          |> Ash.Changeset.for_update(:update_masking, %{mask_body_patterns: [pattern]})
          |> Ash.update(authorize?: false)

        assert {:error, %Ash.Error.Invalid{} = error} = result
        assert Exception.message(error) =~ "cannot be used to keep masked values out of search"
        assert Exception.message(error) =~ reason
      end
    end

    test "redact_body_patterns are not held to the Postgres dialect", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_masking, %{redact_body_patterns: ["a++"]})
        |> Ash.update(authorize?: false)

      assert updated.redact_body_patterns == ["a++"]
    end

    test "accepts empty pattern lists", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_masking, %{
          mask_body_patterns: [],
          redact_body_patterns: []
        })
        |> Ash.update(authorize?: false)

      assert updated.mask_body_patterns == []
      assert updated.redact_body_patterns == []
    end

    test "generic update also validates body patterns", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update, %{
          redact_body_patterns: ["[bad"]
        })
        |> Ash.update(authorize?: false)

      assert {:error, _} = result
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
