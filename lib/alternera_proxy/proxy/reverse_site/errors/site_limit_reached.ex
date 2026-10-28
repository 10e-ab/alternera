defmodule AlterneraProxy.Proxy.ReverseSite.Errors.SiteLimitReached do
  @moduledoc """
  Raised when creating a `ReverseSite` would exceed the tenant's
  `max_reverse_sites` limit (FR-020).

  Rendered as JSON:API `422` with `code: "site_limit_reached"`; the
  configured limit is included in `meta.limit` (and interpolated into
  `detail`) per the contract's "limit included" requirement.
  """
  use Splode.Error, fields: [:limit], class: :invalid

  def message(%{limit: limit}) do
    "reverse site limit reached (max_reverse_sites: #{limit})"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "site_limit_reached",
        title: "SiteLimitReached",
        detail: Exception.message(error),
        meta: %{limit: error.limit}
      }
    end
  end
end
