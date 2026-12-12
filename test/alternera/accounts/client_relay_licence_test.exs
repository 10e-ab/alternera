defmodule Alternera.Accounts.ClientRelayLicenceTest do
  @moduledoc """
  A client that may assert the end client's address
  (`relay_client_address`) is part of the licensed secure relay. The
  clients tab gated the switch on `secure_relay`; the resource did not,
  so the JSON:API and MCP turned it on without the licence. Turning it off
  stays possible after a lapse.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Licensing

  setup do
    tenant = create_tenant()
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")
    client = create_client(tenant)
    %{tenant: tenant, admin: admin, client: client}
  end

  defp set_relay(client, value, admin, tenant) do
    client
    |> Ash.Changeset.for_update(:update, %{relay_client_address: value})
    |> Ash.update(actor: admin, tenant: tenant.id)
  end

  test "without the licence it cannot be turned on", ctx do
    Licensing.put_test_override(:features, %{secure_relay: false})

    assert {:error, %Ash.Error.Forbidden{}} =
             set_relay(ctx.client, true, ctx.admin, ctx.tenant)
  end

  test "with it, it can; and it can always be turned off", ctx do
    Licensing.put_test_override(:features, %{secure_relay: true})
    assert {:ok, on} = set_relay(ctx.client, true, ctx.admin, ctx.tenant)

    Licensing.put_test_override(:features, %{secure_relay: false})
    assert {:ok, %{relay_client_address: false}} = set_relay(on, false, ctx.admin, ctx.tenant)
  end
end
