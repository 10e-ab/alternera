defmodule AlterneraProxy.Proxy.ReverseSite.Errors.InvalidHostname do
  @moduledoc """
  Raised when a hostname in the `hostnames` argument fails syntax
  validation: not a plain lowercase-normalized hostname, or a wildcard
  anywhere other than a single leading `*.` label (e.g. `api.*.acme.example`
  is rejected; `*.acme.example` is accepted), or a wildcard with fewer than
  two labels after the `*.` (`*.com`), or an address, or the hostname the
  application itself is served on. `reason` says which: `:syntax` (the
  default), `:wildcard_too_broad`, `:address` or `:reserved`.

  Rendered as JSON:API `422` with `code: "invalid_hostname"`.
  """
  use Splode.Error, fields: [:hostname, reason: :syntax], class: :invalid

  def message(%{hostname: hostname, reason: :wildcard_too_broad}) do
    "invalid hostname #{inspect(hostname)}: a wildcard needs at least two labels after `*.` " <>
      "(`*.example.com`, not `*.com`), because a hostname claim is exclusive across the installation"
  end

  def message(%{hostname: hostname, reason: :address}) do
    "invalid hostname #{inspect(hostname)}: an address is not a hostname, " <>
      "a site is claimed by name"
  end

  def message(%{hostname: hostname, reason: :reserved}) do
    "invalid hostname #{inspect(hostname)}: reserved, it is or covers the hostname " <>
      "this application is served on"
  end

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
        meta: %{hostname: error.hostname, reason: error.reason}
      }
    end
  end
end
