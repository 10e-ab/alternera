defmodule AlterneraProxyWeb.Components.HttpExchangeDetailsGroups do
  @moduledoc """
  The collapsible field groups in an expanded HTTP exchange's details, as
  rendered by the `details_subsection` calls in
  `AlterneraProxyWeb.Components.HttpExchangeComponents.http_exchange_details/1`.

  The one list behind the `details_collapsed` URL parameter and the
  `toggle_details_group` event guards in `AlterneraProxyWeb.ProxyMonitorLive`
  and `AlterneraProxyWeb.SearchLive`. The colocated `<style>` block in
  `http_exchange_details/1` enumerates the same names (macro components
  forbid interpolation, so the selectors cannot be generated from this list)
  and must be kept in step by hand.

  A module of its own, with no dependencies, because the pages read it at
  compile time for their guards: read from `HttpExchangeComponents`, which
  reaches the router and through it every LiveView and the proxy core, it
  recompiled both pages on every core edit.
  """

  @groups ~w(request response client transport test_execution req_content timing pipelines called_by resp_content)

  @doc "Group keys accepted by the `details_collapsed` URL param / group toggle events."
  @spec all() :: [String.t()]
  def all, do: @groups
end
