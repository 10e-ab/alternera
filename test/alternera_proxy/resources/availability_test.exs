defmodule AlterneraProxy.ResourcesAvailabilityTest do
  @moduledoc """
  `AlterneraProxy.Resources.availability/0`: the licence and a running
  resource repo. A licence gained after boot leaves the repo stopped; the
  test points this process at a repo that is not running to stand for it
  (`put_dynamic_repo/1` is per process).
  """
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Plugins.PluginHost
  alias AlterneraProxy.Resource.Repo, as: ResourceRepo
  alias AlterneraProxy.Resources
  alias AlterneraProxy.Resources.Host

  test "licensed with a running repo, resources are available" do
    assert Resources.availability() == :ok
    assert Resources.available?()
    assert Host.licensed?()
  end

  test "without the licence they are unlicensed" do
    Licensing.put_test_override(:features, %{resources: false})
    assert Resources.availability() == {:error, :unlicensed}
    refute Host.licensed?()
  end

  test "licensed but without a running repo, a restart is needed and lookups are refused" do
    previous = ResourceRepo.put_dynamic_repo(:alternera_resource_repo_not_started)

    try do
      assert Resources.availability() == {:error, :restart_needed}
      refute Host.licensed?()

      assert PluginHost.resource_get(Ecto.UUID.generate(), "finance.currency", "SEK") ==
               {:error, :unlicensed}
    after
      ResourceRepo.put_dynamic_repo(previous)
    end
  end
end
