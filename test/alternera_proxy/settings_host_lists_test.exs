defmodule AlterneraProxy.SettingsHostListsTest do
  @moduledoc """
  The writers behind the monitor's "Passthrough <host>",
  "Passthrough *.<domain>" and file-storage buttons produce entries the host-list
  matcher reads (`ProxyHelpers.host_in_list?/2`): a host lowercased, a
  domain as two entries (`x` and `*.x`, since a bare `x` matches only
  that host), and removals that pick entries with `HostPattern` instead
  of a suffix test without a dot boundary.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Settings

  setup do
    tenant = create_tenant(%{ignored_hosts: [], recorded_hosts: []})
    admin = create_user(%{is_super_admin: true})
    {:ok, tenant: tenant, admin: admin}
  end

  defp reload(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false)

  defp put_recorded(tenant, hosts) do
    {:ok, tenant} =
      tenant
      |> Ash.Changeset.for_update(:update_recording, %{recorded_hosts: hosts})
      |> Ash.update(authorize?: false)

    tenant
  end

  describe "add_host_to_ignore_list/3" do
    test "writes the host lowercased without a trailing dot", %{tenant: t, admin: a} do
      assert {:ok, _} = Settings.add_host_to_ignore_list(t.id, "https://API.Example.COM./x", a)
      assert reload(t).ignored_hosts == ["api.example.com"]

      assert {:error, :already_ignored} =
               Settings.add_host_to_ignore_list(t.id, "api.example.com", a)
    end
  end

  describe "add_domain_to_ignore_list/3" do
    test "writes the domain and its *. twin", %{tenant: t, admin: a} do
      assert {:ok, _} = Settings.add_domain_to_ignore_list(t.id, "https://api.Example.com/x", a)
      assert reload(t).ignored_hosts == ["example.com", "*.example.com"]

      assert {:error, :already_ignored} =
               Settings.add_domain_to_ignore_list(t.id, "www.example.com", a)
    end

    test "adds only the missing twin", %{tenant: t, admin: a} do
      assert {:ok, _} = Settings.add_host_to_ignore_list(t.id, "example.com", a)
      assert {:ok, _} = Settings.add_domain_to_ignore_list(t.id, "www.example.com", a)
      assert Enum.sort(reload(t).ignored_hosts) == ["*.example.com", "example.com"]
    end

    test "a single-label host gets its twin; the port is not part of the entry",
         %{tenant: t, admin: a} do
      assert {:ok, _} = Settings.add_domain_to_ignore_list(t.id, "http://localhost:9999/x", a)
      assert reload(t).ignored_hosts == ["localhost", "*.localhost"]
    end

    test "an IP address is ignored as itself, without a twin", %{tenant: t, admin: a} do
      assert {:ok, _} = Settings.add_domain_to_ignore_list(t.id, "http://10.0.0.1:8080/x", a)
      assert reload(t).ignored_hosts == ["10.0.0.1"]
    end
  end

  describe "add_domain_to_file_storage_domains/3" do
    test "writes the domain and its *. twin", %{tenant: t, admin: a} do
      assert {:ok, _, "example.com"} =
               Settings.add_domain_to_file_storage_domains(t.id, "https://api.example.com/", a)

      assert reload(t).save_large_payload_to_file_domains == ["example.com", "*.example.com"]
    end
  end

  describe "remove_host_from_recorded_list/3" do
    test "removes every entry matching the host", %{tenant: t, admin: a} do
      put_recorded(t, ["api.ms.com", "*.ms.com", "other.com"])

      assert {:ok, _, removed} = Settings.remove_host_from_recorded_list(t.id, "API.ms.com", a)
      assert removed == "api.ms.com, *.ms.com"
      assert reload(t).recorded_hosts == ["other.com"]
    end

    test "does not take an entry that only ends in the same letters", %{tenant: t, admin: a} do
      put_recorded(t, ["ms.com", "*.ms.com"])

      assert {:error, :not_recorded} =
               Settings.remove_host_from_recorded_list(t.id, "forms.com", a)

      assert reload(t).recorded_hosts == ["ms.com", "*.ms.com"]
    end
  end

  describe "remove_domain_from_recorded_list/3" do
    test "removes both twins and the hosts below the domain", %{tenant: t, admin: a} do
      put_recorded(t, ["ms.com", "*.ms.com", "api.ms.com", "forms.com", "other.com"])

      assert {:ok, _, _removed} =
               Settings.remove_domain_from_recorded_list(t.id, "https://www.ms.com/", a)

      assert reload(t).recorded_hosts == ["forms.com", "other.com"]
    end
  end

  describe "pure helpers" do
    test "domain_entries/1" do
      assert Settings.domain_entries("example.com") == ["example.com", "*.example.com"]
      assert Settings.domain_entries("localhost") == ["localhost", "*.localhost"]
      assert Settings.domain_entries("10.0.0.1") == ["10.0.0.1"]
      assert Settings.domain_entries("localhost:9999") == ["localhost:9999"]
    end

    test "entries_for_domain/2 keeps unrelated entries out" do
      assert Settings.entries_for_domain(
               ["ms.com", "*.ms.com", "a.b.ms.com", "*.com", "forms.com", "notms.com"],
               "MS.com"
             ) == ["ms.com", "*.ms.com", "a.b.ms.com", "*.com"]
    end
  end
end
