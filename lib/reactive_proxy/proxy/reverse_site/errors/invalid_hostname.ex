defmodule ReactiveProxy.Proxy.ReverseSite.Errors.InvalidHostname do
  @moduledoc """
  Raised when a hostname in the `hostnames` argument fails syntax
  validation: not a plain lowercase-normalized hostname, or a wildcard
  anywhere other than a single leading `*.` label (e.g. `api.*.acme.example`
  is rejected; `*.acme.example` is accepted).

  Rendered as JSON:API `422` with `code: "invalid_hostname"`.
  """
  use Splode.Error, fields: [:hostname], class: :invalid

  def message(%{hostname: hostname}) do
    "invalid hostname #{inspect(hostname)}: must be a plain hostname or a single leading `*.` wildcard"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "invalid_hostname",
        title: "InvalidHostname",
        detail: Exception.message(error),
        source_pointer: "/data/attributes/hostnames",
        meta: %{hostname: error.hostname}
      }
    end
  end
end
