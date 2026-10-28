defmodule AlterneraProxy.Proxy.ReverseSite.Validations.UpstreamAllOrNone do
  @moduledoc """
  Refuses a site whose upstream is only partly given. `upstream_scheme`,
  `upstream_host` and `upstream_port` are set together, or all left out
  for an answer-only site, whose pipelines answer every request and which
  answers the proxy's own 404 to a request nothing answered.

  Reads the attributes as they will be stored, so an update that clears
  the host has to clear the scheme and the port with it. The
  `reverse_sites_upstream_all_or_none` check constraint holds the same
  rule in the database.

  The error is reported on each field that is missing, so a form that
  fills in only the port marks the scheme and the host.
  """
  use Ash.Resource.Validation

  alias Ash.Error.Changes.InvalidAttribute

  @fields [:upstream_scheme, :upstream_host, :upstream_port]
  @message "give the upstream's scheme, host and port together, or none of them for a site whose pipelines answer every request"

  @impl true
  def validate(changeset, _opts, _context) do
    missing = Enum.filter(@fields, &is_nil(Ash.Changeset.get_attribute(changeset, &1)))

    case missing do
      [] ->
        :ok

      @fields ->
        :ok

      missing ->
        {:error, Enum.map(missing, &InvalidAttribute.exception(field: &1, message: @message))}
    end
  end
end
