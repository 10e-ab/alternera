defmodule Alternera.Assistant.Recording do
  @moduledoc """
  Admin → Assistant, **Record the assistant's model calls**: an API
  backend's model calls for a conversation in the chosen tenant
  (`SystemSettings.assistant/0`'s `record_tenant_id`) go through the proxy's
  forward door and are recorded there as exchanges of that tenant
  (`Alternera.AssistantTraffic`). A conversation in any other tenant
  calls its model directly, as with the setting off.

  `route/2` marks a turn's `Agent.Api` config: its `:req_options` get
  `alternera_record: tenant_id`, which `Agent.Sse` reads to send the call
  through `Proxy.InternalHttpClient` instead of Req, on a token that marks it.
  A tenant's own model server is dialed at an address checked when its
  config was built (`Backends.api_config/2`); a recorded call goes to the
  name instead, and the forward door checks it against the same SSRF rules
  when it dials.

  An `https` call is routed only when the tenant verifies the model API's
  certificate (`SSL.CertificateVerifier`): the proxy's upstream leg follows
  the tenant's TLS settings, and a tenant that skips verification for that
  host would send the API key to whoever answers. Such a call goes direct,
  unrecorded, as with the setting off, and says so in the log. So is
  every call while the tenant's `assistant_data_access` is `:unmasked`:
  the request body carries the tool results the conversation read
  unmasked, and an exchange's masking applies to its own headers, query
  and body patterns, not to values quoted inside a model call, so a
  member who reads the tenant's traffic masked would read them plain.

  The coding agent CLI is not routed: it makes its own calls.
  """

  require Logger

  alias Alternera.Settings
  alias Alternera.SSL.CertificateVerifier
  alias Alternera.SystemSettings

  @doc """
  The tenant a call for a conversation in `tenant_id` is recorded into:
  `tenant_id` itself when it is the tenant the setting names, else nil.
  """
  @spec record_tenant_id(String.t() | nil) :: String.t() | nil
  def record_tenant_id(tenant_id) when is_binary(tenant_id) do
    case Map.get(SystemSettings.assistant(), :record_tenant_id) do
      record when is_binary(record) ->
        if String.downcase(record) == String.downcase(tenant_id), do: tenant_id

      _off ->
        nil
    end
  end

  def record_tenant_id(_tenant_id), do: nil

  @doc """
  `config` routed through the proxy when calls for a conversation in
  `tenant_id` are recorded and the tenant verifies the model API's
  certificate; as it is otherwise.
  """
  @spec route(map(), String.t() | nil) :: map()
  def route(config, tenant_id) do
    case record_tenant_id(tenant_id) do
      nil ->
        config

      record ->
        if Settings.get_assistant_data_access(record) == :unmasked do
          # The call's body holds the conversation's tool results, read
          # unmasked; recorded, it would be an ordinary exchange whose
          # body the tenant's masking (by header name, by body pattern)
          # does not reach, readable by a member who reads masked.
          Logger.warning(
            "[Assistant] not recording the model call: tenant #{record} lets the " <>
              "assistant read unmasked data, so it is called directly"
          )

          config
        else
          route_verified(config, record)
        end
    end
  end

  defp route_verified(config, record) do
    routed = through_proxy(config, record)
    if verified_upstream?(routed.base_url, record), do: routed, else: config
  end

  @doc "Whether `config` is routed through the proxy (`route/2`)."
  @spec routed?(map()) :: boolean()
  def routed?(config),
    do: is_binary(Keyword.get(Map.get(config, :req_options, []), :alternera_record))

  defp through_proxy(config, tenant_id) do
    req_options = Map.get(config, :req_options, [])
    connect = Keyword.get(req_options, :connect_options, [])

    base_url =
      case Keyword.get(connect, :hostname) do
        name when is_binary(name) -> with_host(config.base_url, name)
        _none -> config.base_url
      end

    req_options =
      req_options
      |> Keyword.delete(:connect_options)
      |> Keyword.put(:alternera_record, tenant_id)

    %{config | base_url: base_url}
    |> Map.put(:req_options, req_options)
  end

  defp verified_upstream?(base_url, tenant_id) do
    case URI.parse(base_url) do
      %URI{scheme: "https", host: host} when is_binary(host) ->
        case CertificateVerifier.get_ssl_options(tenant_id, host) do
          {:ok, ssl_options} ->
            verified? = Keyword.get(ssl_options, :verify) == :verify_peer

            if not verified? do
              Logger.warning(
                "[Assistant] not recording the model call to #{host}: tenant #{tenant_id} " <>
                  "does not verify that host's certificate, so it is called directly"
              )
            end

            verified?

          {:error, reason} ->
            Logger.error(
              "[Assistant] not recording the model call to #{host}: the TLS settings of " <>
                "tenant #{tenant_id} could not be read (#{inspect(reason)}), so it is called directly"
            )

            false
        end

      # Plain http: the key travels in the clear either way.
      _other ->
        true
    end
  end

  defp with_host(url, name) do
    url |> URI.parse() |> Map.put(:host, name) |> URI.to_string()
  end
end
