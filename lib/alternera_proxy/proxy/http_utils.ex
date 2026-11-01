defmodule AlterneraProxy.Proxy.HttpUtils do
  @moduledoc """
  What a stored compiled module calls by name. `Pipelines.Compiler` and
  `Testing.TestsCompiler` generate these calls under this name, and a module
  stays in use across a deploy for as long as `Matching.semantics_version/0`
  does not change, so the names and arities stay. Everything else calls
  `AlterneraProxy.HttpUtils`. The generators can move to that name, and this
  module can go, with the next version bump.
  """

  alias AlterneraProxy.HttpUtils

  defdelegate get_host_from_request(request), to: HttpUtils
  defdelegate host_inputs_equal?(request, previous), to: HttpUtils
  defdelegate extract_port_from_request(request), to: HttpUtils
  defdelegate port_inputs_equal?(request, previous), to: HttpUtils
  defdelegate normalize_headers(headers), to: HttpUtils
  defdelegate parse_query_string(query_string), to: HttpUtils
  defdelegate build_query_string(params), to: HttpUtils
end
