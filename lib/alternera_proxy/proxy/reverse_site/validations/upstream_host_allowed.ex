defmodule AlterneraProxy.Proxy.ReverseSite.Validations.UpstreamHostAllowed do
  @moduledoc """
  Refuses a site whose `upstream_host` is an address the reverse door would
  refuse to dial: loopback, private or reserved space unless the operator
  allowlisted it (`SSRF_CONNECT_ALLOWLIST`, or Admin → Allowed addresses while the
  `:multi_user` gate is on), and link-local or the metadata
  address always. The dial enforces the same rule on every request; checking
  it here is so the admin learns it when saving, not from a failed request.

  Only an address written as an IP literal is checked. A DNS name passes,
  because what it resolves to can change after the save and is checked
  when it is dialed.

  Runs on `:create`, and on `:update` only when `upstream_host` or
  `upstream_port` is part of the change (an allowlist entry may name one
  port). A site whose stored upstream would now be refused stays editable
  in its other fields and can still be enabled and disabled.
  """
  use Ash.Resource.Validation

  require Logger

  alias AlterneraProxy.SsrfAllowlist
  alias AlterneraProxy.SsrfProtection

  @link_local "is a link-local or metadata address; a site cannot front it"

  @impl true
  def validate(changeset, _opts, _context) do
    host = Ash.Changeset.get_attribute(changeset, :upstream_host)

    if is_binary(host) and checked?(changeset) do
      allowlist = SsrfProtection.allowlist()

      # With the port, so an entry for one port of the address does not let a
      # site be saved on another, only to be refused at every dial.
      port = Ash.Changeset.get_attribute(changeset, :upstream_port)

      case SsrfProtection.check_reverse_upstream_literal(host, allowlist: allowlist, port: port) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "Refused reverse site upstream #{inspect(host)} for tenant " <>
              "#{inspect(changeset.tenant)}: #{reason}"
          )

          {:error, field: :upstream_host, message: message(reason)}
      end
    else
      :ok
    end
  end

  # Ash.Changeset.changing_attribute?/2 is true when the submitted value
  # differs from the stored one, so writing the same host back is not a change.
  defp checked?(%{action_type: :create}), do: true
  # The port too: an entry may allow one port of an address, and a site moved
  # to another would be saved only to be refused at every dial.
  defp checked?(changeset) do
    Ash.Changeset.changing_attribute?(changeset, :upstream_host) or
      Ash.Changeset.changing_attribute?(changeset, :upstream_port)
  end

  defp message(reason) when reason in [:metadata_service, :link_local], do: @link_local

  defp message(:reserved_upstream_name),
    do: "is a name a plugin of this installation claims; only that plugin's own calls reach it"

  defp message(_reason) do
    "is a loopback, private or reserved address; the operator of this installation has " <>
      "to allow it (#{SsrfAllowlist.where_to_allow()})"
  end
end
