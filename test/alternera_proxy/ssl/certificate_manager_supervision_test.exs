defmodule AlterneraProxy.SSL.CertificateManagerSupervisionTest do
  @moduledoc """
  The certificate manager mints every intercepted `CONNECT`'s leaf, for every
  tenant, so losing it stops interception node-wide. It used to be started
  with a bare `start_link` from `Application.start/2` and to own the leaf
  cache table: a crash was never restarted (the application master ignores
  that exit) and took the table with it, after which every lookup raised.

  These assertions only read the running application — nothing here stops or
  kills the singleton, so the file is safe beside the rest of the suite.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.SSL.CertificateManager

  @cache_table :ssl_cert_path_cache

  test "the manager runs under the application supervisor" do
    manager = Process.whereis(CertificateManager)
    assert is_pid(manager)

    supervised =
      for {_id, pid, _type, _modules} <- Supervisor.which_children(AlterneraProxy.Supervisor),
          do: pid

    assert manager in supervised,
           "CertificateManager is not a child of AlterneraProxy.Supervisor, so a crash is never restarted"
  end

  test "the leaf cache table is not owned by the manager, so it survives a restart" do
    manager = Process.whereis(CertificateManager)
    owner = :ets.info(@cache_table, :owner)

    assert is_pid(owner)

    refute owner == manager,
           "#{inspect(@cache_table)} dies with the manager; lookups would raise until it is back"
  end
end
