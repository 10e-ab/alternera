defmodule AlterneraProxy.Proxy.ReverseSite.Errors.HostnameTaken do
  @moduledoc """
  Raised when a `ReverseSite` create/update tries to claim a hostname that is
  already claimed by ANY tenant's `ReverseSiteHostname` row (the hostname
  uniqueness constraint is GLOBAL — see
  specs/026-reverse-proxy-support/data-model.md §2, FR-008).

  Rendered as JSON:API `409` with `code: "hostname_taken"`. The message
  names the hostname but MUST NEVER name the owning tenant (contract
  acceptance scenario 7 / `reverse_sites_api_test.exs`).
  """
  use Splode.Error, fields: [:hostname], class: :invalid

  def message(%{hostname: hostname}) do
    "hostname #{hostname} is already in use"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 409,
        code: "hostname_taken",
        title: "HostnameTaken",
        detail: Exception.message(error),
        meta: %{hostname: error.hostname}
      }
    end
  end
end
