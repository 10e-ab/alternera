defmodule AlterneraProxy.Accounts.TenantHostListsTest do
  @moduledoc """
  The four tenant host lists — ignored hosts, recorded hosts, the
  large-payload file-storage domains and the TLS skip-verification
  hostnames — accept an exact host or a `*.domain` and nothing else
  (`HostPattern.validate/2`, tiers `[:exact, :suffix]`). Their matchers
  ignore any other shape, so the tenant refuses it on every action that
  writes the lists, naming the entry and the field.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant

  @recording_lists [:ignored_hosts, :recorded_hosts, :save_large_payload_to_file_domains]
  @all_lists @recording_lists ++ [:ssl_skip_verification_hostnames]

  setup do
    {:ok, tenant} =
      Tenant
      |> Ash.Changeset.for_create(:create, %{
        name: "Host Lists #{System.unique_integer([:positive])}"
      })
      |> Ash.create(authorize?: false)

    {:ok, tenant: tenant}
  end

  defp action_for(:ssl_skip_verification_hostnames), do: :update_protocol
  defp action_for(_list), do: :update_recording

  defp save(tenant, action, attrs) do
    tenant
    |> Ash.Changeset.for_update(action, attrs)
    |> Ash.update(authorize?: false)
  end

  defp field_error(error, field) do
    Enum.find(error.errors, fn e -> Map.get(e, :field) == field end)
  end

  for list <- @all_lists, bad <- ["api-*.ms.com", "**.x"] do
    test "#{list} refuses #{inspect(bad)} with an error naming it", %{tenant: tenant} do
      list = unquote(list)
      bad = unquote(bad)

      assert {:error, error} = save(tenant, action_for(list), %{list => ["ok.example.com", bad]})
      assert %{message: message} = field_error(error, list)
      assert message =~ inspect(bad)
    end

    test "#{list} refuses #{inspect(bad)} through the combined :update", %{tenant: tenant} do
      list = unquote(list)
      assert {:error, error} = save(tenant, :update, %{list => [unquote(bad)]})
      assert field_error(error, list)
    end
  end

  for list <- @all_lists do
    test "#{list} accepts an exact host, a *.domain, a *.tld and an IPv6 literal",
         %{tenant: tenant} do
      list = unquote(list)
      entries = ["x", "*.x", "*.ai", "[::1]", "api.example.com:8443"]

      assert {:ok, updated} = save(tenant, action_for(list), %{list => entries})
      assert Map.fetch!(updated, list) == entries
    end

    test "#{list} refuses a regex and the any-host *", %{tenant: tenant} do
      list = unquote(list)

      assert {:error, _} = save(tenant, action_for(list), %{list => ["^api\\.x$"]})
      assert {:error, _} = save(tenant, action_for(list), %{list => ["*"]})
    end
  end

  test "create refuses an invalid entry" do
    assert {:error, error} =
             Tenant
             |> Ash.Changeset.for_create(:create, %{
               name: "Host Lists #{System.unique_integer([:positive])}",
               ignored_hosts: ["api-*.ms.com"]
             })
             |> Ash.create(authorize?: false)

    assert field_error(error, :ignored_hosts)
  end

  test "an entry stored before the rule does not block an unrelated update",
       %{tenant: tenant} do
    AlterneraProxy.Repo.query!(
      "UPDATE tenants SET ignored_hosts = $1 WHERE id = $2",
      [["api-*.ms.com"], Ecto.UUID.dump!(tenant.id)]
    )

    {:ok, tenant} = Tenant.get_by_id(%{id: tenant.id}, authorize?: false)

    assert {:ok, _} = save(tenant, :update_recording, %{recording_mode: :record_selected})
  end

  test "the default ignored hosts a new tenant gets all pass", %{tenant: tenant} do
    assert tenant.ignored_hosts != []

    assert Enum.all?(
             tenant.ignored_hosts,
             &(AlterneraProxy.HostPattern.validate(&1, tiers: [:exact, :suffix]) == :ok)
           )
  end
end
