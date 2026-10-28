defmodule AlterneraProxy.Proxy.ConnectionAdmissionSiteCapTest do
  @moduledoc """
  The per-site connection cap of the reverse door (REV-5 of
  `docs/PROXY_SECURITY_REVIEW.md`): a site with `max_concurrent_connections`
  holds at most that many client connections at once on a node, and a slot
  comes back when the connection's process ends.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.ConnectionAdmission

  # A live process standing in for a connection handler: a slot is owned by
  # a pid.
  defp connection_pid do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp site_id, do: Ash.UUID.generate()

  defp wait_for_count(site, expected, attempts \\ 100) do
    case ConnectionAdmission.get_site_connection_count(site) do
      ^expected ->
        :ok

      _ when attempts > 0 ->
        Process.sleep(10)
        wait_for_count(site, expected, attempts - 1)

      other ->
        flunk("site count stayed at #{other}, expected #{expected}")
    end
  end

  test "connections up to the cap are admitted and the next one is refused" do
    site = site_id()

    assert :ok = ConnectionAdmission.claim_site_slot(site, 2, connection_pid())
    assert :ok = ConnectionAdmission.claim_site_slot(site, 2, connection_pid())

    assert {:error, :site_quota_exceeded} =
             ConnectionAdmission.claim_site_slot(site, 2, connection_pid())

    assert ConnectionAdmission.get_site_connection_count(site) == 2
  end

  test "a site with no cap admits every connection and still counts them" do
    site = site_id()

    for _ <- 1..5,
        do: assert(:ok = ConnectionAdmission.claim_site_slot(site, nil, connection_pid()))

    assert ConnectionAdmission.get_site_connection_count(site) == 5
  end

  test "the same connection claiming twice holds one slot" do
    site = site_id()
    pid = connection_pid()

    assert :ok = ConnectionAdmission.claim_site_slot(site, 1, pid)
    assert :ok = ConnectionAdmission.claim_site_slot(site, 1, pid)
    assert ConnectionAdmission.get_site_connection_count(site) == 1
  end

  test "a slot comes back when the connection's process ends" do
    site = site_id()
    first = connection_pid()

    assert :ok = ConnectionAdmission.claim_site_slot(site, 1, first)

    assert {:error, :site_quota_exceeded} =
             ConnectionAdmission.claim_site_slot(site, 1, connection_pid())

    Process.exit(first, :kill)
    wait_for_count(site, 0)

    assert :ok = ConnectionAdmission.claim_site_slot(site, 1, connection_pid())
  end

  test "a slot can be given back while the process lives" do
    site = site_id()
    pid = connection_pid()

    assert :ok = ConnectionAdmission.claim_site_slot(site, 1, pid)
    assert :ok = ConnectionAdmission.release_site_slot(pid)
    assert ConnectionAdmission.get_site_connection_count(site) == 0

    # Releasing twice, or a process that holds nothing, changes nothing.
    assert :ok = ConnectionAdmission.release_site_slot(pid)
    assert ConnectionAdmission.get_site_connection_count(site) == 0
  end

  test "one site at its cap does not refuse another" do
    full = site_id()
    other = site_id()

    assert :ok = ConnectionAdmission.claim_site_slot(full, 1, connection_pid())

    assert {:error, :site_quota_exceeded} =
             ConnectionAdmission.claim_site_slot(full, 1, connection_pid())

    assert :ok = ConnectionAdmission.claim_site_slot(other, 1, connection_pid())
  end
end
