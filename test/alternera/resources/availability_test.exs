defmodule Alternera.ResourcesAvailabilityTest do
  @moduledoc """
  `Alternera.Resources.availability/0`: the licence and a running
  resource repo. A licence gained after boot leaves the repo stopped; the
  test points this process at a repo that is not running to stand for it
  (`put_dynamic_repo/1` is per process).
  """
  use Alternera.DataCase, async: true

  alias Alternera.Licensing
  alias Alternera.Plugins.PluginHost
  alias Alternera.Resource.Repo, as: ResourceRepo
  alias Alternera.Resources
  alias Alternera.Resources.Host

  test "licensed with a running repo, resources are available" do
    assert Resources.availability() == :ok
    assert Resources.available?()
    assert Host.available?()
  end

  test "without the licence they are unlicensed" do
    Licensing.put_test_override(:features, %{resources: false})
    assert Resources.availability() == {:error, :unlicensed}
    refute Host.available?()
  end

  test "licensed but without a running repo, a restart is needed and lookups are refused" do
    previous = ResourceRepo.put_dynamic_repo(:alternera_resource_repo_not_started)

    try do
      assert Resources.availability() == {:error, :restart_needed}
      refute Host.available?()

      assert PluginHost.resource_get(Ecto.UUID.generate(), "finance.currency", "SEK") ==
               {:error, :unlicensed}
    after
      ResourceRepo.put_dynamic_repo(previous)
    end
  end
end
