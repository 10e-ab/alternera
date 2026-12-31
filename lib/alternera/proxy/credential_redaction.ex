defmodule Alternera.Proxy.CredentialRedaction do
  @moduledoc """
  Redaction for an exchange the proxy itself makes while carrying credentials:
  the auth-profile token fetch (`Testing.AuthTokenFetcher`), an
  introspection issuer's call about a client's token
  (`Proxy.IntrospectionCache`), a Request step's call that carries a
  profile's token (`authorize`, through
  `Proxy.ForwardCall`'s `redact_credentials`), and a plugin's signed call
  through the same option (an SQS step's, whose `Authorization` header
  holds its signature and `X-Amz-Security-Token` its session token). A
  grant's request body
  holds the client secret, the resource-owner password or the refresh token,
  its `Authorization` header a Basic client credential, and its response the
  access, refresh and ID tokens.

  The tenant's own redaction settings are the wrong tool for this: they
  default to off and are written for the tenant's traffic, not for a request
  the proxy knows is a credential grant. So the fetch marks itself
  (`InternalHttpClient`'s `:redact_credentials`, carried on the internal token
  into the recording ctx) and `Streaming.Recording` applies this module before
  the row is stored, on top of whatever the tenant configured.

  A form or JSON body keeps its other fields, so a failed grant still shows the
  `grant_type` that was sent and the `error` the IdP answered. JSON is
  `application/json` and Amazon's `x-amz-json-1.0` and `-1.1`, so an SQS
  call is recorded readable; a JSON body with no credential field keeps its
  bytes as sent. A body this
  module cannot read in full — compressed, truncated, spilled to a staging file
  or of any other content type — is replaced whole: it fails closed.
  """

  require Logger

  alias Alternera.BodyStorage
  alias Alternera.DataRedactor
  alias Alternera.HeaderUtils

  # OAuth2 parameters that are credentials (RFC 6749 §2.3.1, §4.3.2, §5.1,
  # §6; OpenID Connect `id_token`; RFC 7521 client assertions; RFC 7662's
  # `token`, the client's token an introspection call asks about).
  @credential_fields ~w(access_token refresh_token id_token client_secret password
                        client_assertion assertion token)

  # `x-amz-security-token` is an AWS session token, which a signed SQS call
  # sends beside its signature.
  @credential_headers ~w(authorization proxy-authorization x-amz-security-token)

  # The JSON types read field by field: `application/json` and Amazon's
  # JSON protocols, which an SQS call speaks. Any other JSON type (a
  # vendor's `+json`) may name a credential differently from
  # `@credential_fields`, so it is replaced whole.
  @json_types ~w(application/json application/x-amz-json-1.0 application/x-amz-json-1.1)

  @doc """
  Replaces the value of every `Authorization`, `Proxy-Authorization` and
  `X-Amz-Security-Token` header (any case) in a header map with the
  redaction marker.
  """
  @spec redact_headers(map()) :: map()
  def redact_headers(headers) when is_map(headers) do
    Map.new(headers, fn {name, value} ->
      if HeaderUtils.lower_in?(to_string(name), @credential_headers),
        do: {name, DataRedactor.redacted_value()},
        else: {name, value}
    end)
  end

  @doc """
  Redacts one side's recording result, the
  `{body, original_size, storage, content_type, truncated?}` tuple
  `Streaming.Recording` builds before handing the exchange to the recorder.

  `headers` is that side's header map; its `content-encoding` decides whether
  the bytes are readable at all.
  """
  @spec redact_recorded_body(tuple(), map()) :: tuple()
  def redact_recorded_body({<<>>, size, nil, ct, truncated?}, _headers),
    do: {<<>>, size, nil, ct, truncated?}

  def redact_recorded_body({body, size, nil, ct, false}, headers) when is_binary(body) do
    case readable_redaction(body, ct, headers) do
      {:ok, redacted} -> {redacted, size, nil, ct, false}
      :error -> replaced(size, ct)
    end
  end

  # A staged file, a truncated prefix or a capture_failed marker: nothing this
  # module can parse in full. The staging file is removed so the bytes do not
  # outlive the row.
  def redact_recorded_body({_body, size, storage, ct, _truncated?}, _headers) do
    drop_staged_file(storage)
    replaced(size, ct)
  end

  defp readable_redaction(body, ct, headers) do
    if identity_encoded?(headers) do
      case media_type(ct) do
        "application/x-www-form-urlencoded" -> {:ok, redact_form(body)}
        type when type in @json_types -> redact_json(body)
        _other -> :error
      end
    else
      :error
    end
  end

  # A body with no credential field keeps its bytes as sent; one with a
  # field is re-encoded with it masked.
  defp redact_json(body) do
    case Jason.decode(body) do
      {:ok, decoded} ->
        if credential_field?(decoded),
          do: {:ok, decoded |> redact_term() |> Jason.encode!()},
          else: {:ok, body}

      {:error, _} ->
        :error
    end
  end

  defp credential_field?(map) when is_map(map),
    do:
      Enum.any?(map, fn {key, value} -> key in @credential_fields or credential_field?(value) end)

  defp credential_field?(list) when is_list(list), do: Enum.any?(list, &credential_field?/1)
  defp credential_field?(_other), do: false

  defp redact_term(map) when is_map(map) do
    Map.new(map, fn {key, value} ->
      if key in @credential_fields,
        do: {key, DataRedactor.redacted_value()},
        else: {key, redact_term(value)}
    end)
  end

  defp redact_term(list) when is_list(list), do: Enum.map(list, &redact_term/1)
  defp redact_term(other), do: other

  # Field by field, so the order and every other parameter survive as sent.
  defp redact_form(body) do
    body
    |> String.split("&")
    |> Enum.map_join("&", fn pair ->
      [raw_name | _] = String.split(pair, "=", parts: 2)

      if URI.decode_www_form(raw_name) in @credential_fields,
        do: raw_name <> "=" <> URI.encode_www_form(DataRedactor.redacted_value()),
        else: pair
    end)
  end

  defp identity_encoded?(headers) do
    case header(headers, "content-encoding") do
      nil -> true
      value -> HeaderUtils.lower_in?(HeaderUtils.trim(value), ["", "identity"])
    end
  end

  defp media_type(nil), do: nil

  defp media_type(ct) do
    ct |> String.split(";") |> hd() |> HeaderUtils.trim() |> HeaderUtils.lower_value()
  end

  defp header(headers, name) do
    Enum.find_value(headers, fn {key, value} ->
      if HeaderUtils.lower?(to_string(key), name), do: header_value(value)
    end)
  end

  defp header_value([value | _]), do: value
  defp header_value(value) when is_binary(value), do: value
  defp header_value(_), do: nil

  defp replaced(size, ct) do
    marker = DataRedactor.redacted_value()

    storage = %{
      storage_type: :inline_text,
      content: marker,
      file_path: nil,
      content_type: ct || "application/octet-stream",
      size: size,
      is_truncated: false,
      was_decompressed: false,
      content_encoding: nil
    }

    {marker, size, {:ok, storage}, ct, false}
  end

  defp drop_staged_file({:ok, %{storage_type: :file, file_path: path}}) when is_binary(path) do
    case BodyStorage.remove_counted(path) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[CredentialRedaction] failed to remove staged credential body #{path}: " <>
            inspect(reason)
        )
    end
  end

  defp drop_staged_file(_storage), do: :ok
end
