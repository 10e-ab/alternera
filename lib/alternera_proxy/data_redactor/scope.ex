defmodule AlterneraProxy.DataRedactor.Scope do
  @moduledoc """
  What `AlterneraProxy.DataRedactor` redacts for one exchange: the tenant's
  lists when its redaction is on, plus the lists the exchange's matched
  Configuration steps add (`Plugins.Configuration`), which apply whether
  the tenant's redaction is on or not.

  The tenant has one list of body patterns for both directions; a step
  adds patterns to one side, so the scope keeps the two sides apart.

  Built once per exchange where it is recorded (`Streaming.Recording`) and
  handed to everything that stores a copy of it, so every copy is
  redacted alike. A caller that passes a tenant id to `DataRedactor`
  instead gets the tenant-only scope (`build/2` with no directives).

  A tenant under release control has its preview token redacted whatever
  its lists say: the token is a secret that opens unreleased pipelines, and
  the recorded head and URL are the client's, from before it is stripped
  (`Pipelines.Releases`).
  """

  alias AlterneraProxy.DataRedactor
  alias AlterneraProxy.SettingsCache

  @release_token_header "alternera-proxy-release-token"
  @release_token_query_param "alternera_release_token"

  @enforce_keys [:tenant_id]
  defstruct tenant_id: nil, headers: [], query_params: [], request_body: [], response_body: []

  @type t :: %__MODULE__{
          tenant_id: String.t() | nil,
          headers: [String.t()],
          query_params: [String.t()],
          request_body: [String.t()],
          response_body: [String.t()]
        }

  @doc "The header a release preview token comes in."
  @spec release_token_header() :: String.t()
  def release_token_header, do: @release_token_header

  @doc "The query parameter a release preview token comes in."
  @spec release_token_query_param() :: String.t()
  def release_token_query_param, do: @release_token_query_param

  @doc """
  The scope of `tenant_id` with `directives` (an exchange's merged
  directives, `%{}` when none) added. Reads the tenant's settings only when
  its redaction is on.
  """
  @spec build(String.t() | nil, map()) :: t()
  def build(tenant_id, directives) when is_map(directives) do
    tenant =
      if DataRedactor.redaction_enabled?(tenant_id) do
        DataRedactor.get_settings(tenant_id)
      else
        %{}
      end

    body_patterns = list(tenant, :redact_body_patterns)

    add_release_token(tenant_id, %__MODULE__{
      tenant_id: tenant_id,
      headers: add(list(tenant, :redact_headers), directives, :redact_headers),
      query_params: add(list(tenant, :redact_query_params), directives, :redact_query_params),
      request_body: add(body_patterns, directives, :redact_request_body),
      response_body: add(body_patterns, directives, :redact_response_body)
    })
  end

  @doc "Whether the scope redacts nothing at all."
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{} = scope),
    do:
      scope.headers == [] and scope.query_params == [] and scope.request_body == [] and
        scope.response_body == []

  @doc "Whether a body side has any pattern to apply."
  @spec active?(t(), :request | :response) :: boolean()
  def active?(%__MODULE__{request_body: patterns}, :request), do: patterns != []
  def active?(%__MODULE__{response_body: patterns}, :response), do: patterns != []

  @doc "The patterns of one body side, or of both when the side is not known."
  @spec body_patterns(t(), :request | :response | :both) :: [String.t()]
  def body_patterns(%__MODULE__{request_body: patterns}, :request), do: patterns
  def body_patterns(%__MODULE__{response_body: patterns}, :response), do: patterns

  def body_patterns(%__MODULE__{} = scope, :both),
    do: Enum.uniq(scope.request_body ++ scope.response_body)

  defp add_release_token(tenant_id, scope) when is_binary(tenant_id) do
    if SettingsCache.get_setting(tenant_id, :release_control, false) == true do
      %{
        scope
        | headers: Enum.uniq([@release_token_header | scope.headers]),
          query_params: Enum.uniq([@release_token_query_param | scope.query_params])
      }
    else
      scope
    end
  end

  defp add_release_token(_tenant_id, scope), do: scope

  defp list(settings, key), do: Map.get(settings, key) || []

  defp add(tenant_list, directives, key) do
    case Map.get(directives, key) do
      [_ | _] = added -> Enum.uniq(tenant_list ++ added)
      _ -> tenant_list
    end
  end
end
