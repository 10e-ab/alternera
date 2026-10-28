defmodule AlterneraProxy.BodyEgress do
  @moduledoc """
  Prepares a recorded body for leaving the server whole: an MCP body read, a
  body saved to a file, a download from the monitor or the search.

  Masking is a display filter (`AlterneraProxy.DataMasker`), and a body that
  leaves whole has to pass it like one shown on screen. Two things stand in
  the way, and both are handled here so every exit applies the same rule:

    * A body may be stored compressed (the tenant disabled decompression, the
      bomb cap was exceeded, the encoding was unknown). Patterns match nothing
      in compressed bytes while the values stay recoverable, so the body is
      decompressed first, and refused when that fails and there are patterns
      to apply.
    * A binary body cannot be masked at all. It passes as stored.

  Every function takes a `t:AlterneraProxy.DataMasker.scope/0`; under
  `:unmasked` there are no patterns, so nothing is refused or substituted.
  """

  require Logger

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.Compression
  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.Proxy.HeaderUtils

  # Bomb-safe ceiling when decompressing stored bodies before masking (same
  # cap as the replay modal's display decompression)
  @max_decompressed_body_bytes 10_485_760

  @type body_fields :: %{
          text_body: String.t() | nil,
          binary_body: binary() | nil,
          storage_file_path: String.t() | nil,
          content_type: String.t() | nil,
          body_size: non_neg_integer() | nil,
          storage_type: atom(),
          is_truncated: boolean() | nil,
          headers: map() | nil,
          decompressed: boolean() | nil
        }

  @doc "The request or response body columns of an exchange, under one set of names."
  @spec body_fields(map(), :request | :response) :: body_fields()
  def body_fields(exchange, :request) do
    %{
      text_body: exchange.request_text_body,
      binary_body: exchange.request_binary_body,
      storage_file_path: exchange.request_body_file_path,
      content_type: exchange.request_content_type,
      body_size: exchange.request_body_size,
      storage_type: exchange.request_storage_type,
      is_truncated: exchange.request_is_truncated,
      headers: exchange.request_headers,
      decompressed: exchange.request_body_decompressed
    }
  end

  def body_fields(exchange, :response) do
    %{
      text_body: exchange.response_text_body,
      binary_body: exchange.response_binary_body,
      storage_file_path: exchange.response_body_file_path,
      content_type: exchange.response_content_type,
      body_size: exchange.response_body_size,
      storage_type: exchange.response_storage_type,
      is_truncated: exchange.response_is_truncated,
      headers: exchange.response_headers,
      decompressed: exchange.response_body_decompressed
    }
  end

  @doc """
  The stored bytes, decompressed when they are compressed at rest:
  `{:ok, content, decompressed?}`.

  When the bytes cannot be decompressed and `scope` has body patterns, the
  body is refused rather than leaked (`{:error, message}`); with no patterns
  there is nothing to mask and the stored bytes pass through.
  """
  @spec decompress(binary(), body_fields(), DataMasker.scope()) ::
          {:ok, binary(), boolean()} | {:error, String.t()}
  def decompress(body_content, body_fields, scope) do
    case stored_content_encoding(body_fields) do
      "identity" ->
        {:ok, body_content, false}

      encoding ->
        case Compression.decompress_capped(body_content, encoding, @max_decompressed_body_bytes) do
          {:ok, decompressed} ->
            {:ok, decompressed, true}

          {:error, reason} ->
            if DataMasker.body_patterns(scope) == [] do
              Logger.warning(
                "Cannot decompress #{encoding} body for egress (#{inspect(reason)}); " <>
                  "no mask patterns apply, passing the stored bytes through"
              )

              {:ok, body_content, false}
            else
              Logger.error(
                "Refusing body egress: #{encoding} body cannot be decompressed " <>
                  "(#{inspect(reason)}) so the tenant's mask_body_patterns cannot be applied"
              )

              {:error,
               "Body is stored #{encoding}-compressed and cannot be decompressed, " <>
                 "so masking cannot be applied"}
            end
        end
    end
  end

  @doc """
  `content` masked by the body patterns of `scope`: `{content, masked?}`,
  where `masked?` says the masking changed something. A binary body is
  returned as it is.
  """
  @spec mask_text(binary(), body_fields(), DataMasker.scope()) :: {binary(), boolean()}
  def mask_text(body_content, body_fields, scope) do
    if BodyStorage.is_binary_content?(body_content, body_fields.content_type || "") do
      {body_content, false}
    else
      masked = DataMasker.mask_body(body_content, scope)
      {masked, masked != body_content}
    end
  end

  # The stored bytes are compressed at rest only when the exchange carries a
  # non-identity content-encoding AND the recorder did not decompress before
  # storage (tenant disabled decompression, the bomb cap was exceeded, or the
  # encoding was unknown).
  defp stored_content_encoding(%{decompressed: true}), do: "identity"

  defp stored_content_encoding(%{headers: headers}) do
    headers
    |> HeaderUtils.get_header_case_insensitive("content-encoding")
    |> Compression.normalize_encoding()
  end
end
