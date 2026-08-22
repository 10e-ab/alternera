defmodule ReactiveProxy.SeedsTest do
  @moduledoc """
  Guards the fresh-install path.

  The default tenant used to be created with `Ash.Seed.seed!/2`, which writes
  straight to the data layer and bypasses the `:create` action that applies the
  configured `:default_settings`. It also passed explicit empty masking lists.
  Either alone was enough to leave the primary tenant of every fresh install
  recording authorization headers and passwords in the clear, while tenants
  created later through the UI were masked correctly.
  """
  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Seeds
  alias ReactiveProxy.Settings.Defaults

  # The test database is already seeded with a default tenant, so exercising the
  # fresh-install branch means removing it first. Rolled back with the sandbox
  # transaction at the end of each test. Tenant deletion refuses enabled
  # tenants, so disable before destroying.
  defp simulate_fresh_install do
    Tenant
    |> Ash.read!(authorize?: false)
    |> Enum.filter(&(&1.name == Seeds.default_tenant_name()))
    |> Enum.each(fn tenant ->
      tenant
      |> Ash.update!(%{disabled: true}, action: :update, authorize?: false)
      |> Ash.destroy!(authorize?: false)
    end)
  end

  describe "default_tenant!/0 on a fresh install" do
    setup do
      simulate_fresh_install()
      :ok
    end

    test "the fresh-install tenant inherits the configured masking defaults" do
      tenant = Seeds.default_tenant!()

      assert tenant.mask_headers == Defaults.mask_headers()
      assert tenant.mask_query_params == Defaults.mask_query_params()
      assert tenant.mask_body_patterns == Defaults.mask_body_patterns()
    end

    test "masking is actually populated, not merely equal to an empty default" do
      # Pins the property that matters on a real install: the shipped config is
      # non-empty and reaches the tenant. Equality alone would pass vacuously if
      # someone emptied :default_settings.
      tenant = Seeds.default_tenant!()

      assert "authorization" in tenant.mask_headers
      assert "cookie" in tenant.mask_headers
      assert "password" in tenant.mask_query_params
      assert tenant.mask_body_patterns != []
    end

    test "redaction stays off — it destroys data and must be opted into" do
      tenant = Seeds.default_tenant!()

      refute tenant.redaction_enabled
      assert tenant.redact_headers == []
      assert tenant.redact_query_params == []
      assert tenant.redact_body_patterns == []
    end
  end

  describe "default_tenant!/0 re-runs" do
    setup do
      simulate_fresh_install()
      :ok
    end

    test "is idempotent — a second run returns the same tenant" do
      first = Seeds.default_tenant!()
      second = Seeds.default_tenant!()

      assert first.id == second.id

      matching =
        Tenant
        |> Ash.read!(authorize?: false)
        |> Enum.filter(&(&1.name == Seeds.default_tenant_name()))

      assert length(matching) == 1
    end

    test "an existing tenant is returned untouched" do
      existing = Seeds.default_tenant!()

      {:ok, customized} =
        existing
        |> Ash.Changeset.for_update(:update_masking, %{mask_headers: ["x-custom"]})
        |> Ash.update(authorize?: false)

      # A re-run must not reset an operator's customizations.
      assert Seeds.default_tenant!().mask_headers == customized.mask_headers
    end
  end
end
