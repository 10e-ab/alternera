defmodule Alternera.Proxy.RecordingSpool.Segment do
  @moduledoc """
  The file format of the recording spool (`Alternera.Proxy.RecordingSpool`):
  one segment is one file, written once from start to end and read back by the
  replayer. Everything here is a function of bytes; who writes when is the
  spool's.

  ## The file

      header  magic "ALTSPOOL", method (1 byte), key id (8), salt (16),
              created at (unix µs, 8), run id (16)
      frame   length (4), sequence (8), tenant (16), rows (4),
              ciphertext (length), tag (16)
      frame   …

  The method names how the frames are protected, so that another can be added
  and older files still be read. Method 1: the entries are `term_to_binary`,
  zstd and AES-256-GCM. Each segment has a key of its own, HKDF-SHA256 of the
  installation's key and the file's random salt, so a frame's sequence number
  is its nonce: no number is used twice under one key. A frame's header is
  authenticated with it, and is in the clear so that a start can count what
  the files hold without decrypting them.

  The key id is derived from the installation's key and tells which key a file
  was written with. A file whose key this node does not have is left alone.

  ## Damage

  The tag is the frame's checksum. A frame that runs past the end of the
  file was cut off when the node or the machine stopped (`:torn`): nothing of
  it can be read, and nothing follows it. A frame of the right length that
  does not authenticate is passed over (`:bad_frame`). A length this module
  cannot have written leaves no way to find the next frame (`:damaged`).
  """

  @magic "ALTSPOOL"
  @method 1
  @header_bytes 8 + 1 + 8 + 16 + 8 + 16
  @frame_header_bytes 4 + 8 + 16 + 4
  @tag_bytes 16
  # A chunk of 500 rows with the start of their bodies is a few MB. A length
  # above this is not one this module wrote.
  @max_frame_bytes 512 * 1_048_576
  @compression_level 1

  @typedoc "A segment's own key and what its header says."
  @type t :: %{key: binary(), created_at: DateTime.t(), run_id: binary()}

  @typedoc "One frame: the entries of one tenant."
  @type frame :: %{tenant: binary(), rows: non_neg_integer(), entries: [term()]}

  @type summary :: %{
          tenant: binary(),
          rows: non_neg_integer(),
          bytes: pos_integer()
        }

  @spec header_bytes() :: pos_integer()
  def header_bytes, do: @header_bytes

  # -- writing -----------------------------------------------------------------

  @doc "A new segment under `master`, the installation's key: its header's bytes and its key."
  @spec new(binary(), binary()) :: {binary(), t()}
  def new(master, <<_::128>> = run_id) do
    salt = :crypto.strong_rand_bytes(16)
    created_at = DateTime.utc_now()

    header =
      <<@magic, @method, key_id(master)::binary, salt::binary,
        DateTime.to_unix(created_at, :microsecond)::64, run_id::binary>>

    {header, %{key: segment_key(master, salt), created_at: created_at, run_id: run_id}}
  end

  @doc """
  The bytes of a frame of `entries`, all of the tenant whose 16 raw bytes are
  `tenant`. `sequence` must not have been used in the segment before.
  """
  @spec encode(t(), non_neg_integer(), binary(), non_neg_integer(), [term()]) :: iodata()
  def encode(segment, sequence, <<_::128>> = tenant, rows, entries) do
    plain = entries |> :erlang.term_to_binary() |> :ezstd.compress(@compression_level)
    header = <<byte_size(plain)::32, sequence::64, tenant::binary, rows::32>>

    {cipher, tag} =
      :crypto.crypto_one_time_aead(
        :aes_256_gcm,
        segment.key,
        nonce(sequence),
        plain,
        header,
        @tag_bytes,
        true
      )

    [header, cipher, tag]
  end

  # -- reading -----------------------------------------------------------------

  @doc """
  Opens the segment at `path` with whichever of `masters` wrote it. The caller
  closes the device. `:unknown_key` when none did; `:not_a_segment` for
  another file, a method this code does not know, and a header cut short.
  """
  @spec open(Path.t(), [binary()]) ::
          {:ok, :file.fd(), t()} | {:error, :unknown_key | :not_a_segment | term()}
  def open(path, masters) do
    with {:ok, device} <- :file.open(path, [:read, :raw, :binary]) do
      with {:ok, header} <- read_header(device),
           {:ok, master} <- find_key(header.key_id, masters) do
        {:ok, device,
         %{
           key: segment_key(master, header.salt),
           created_at: header.created_at,
           run_id: header.run_id
         }}
      else
        {:error, _reason} = error ->
          :file.close(device)
          error
      end
    end
  end

  @doc """
  The frame at `offset` and the offset after it. `:eof` at the end;
  `{:torn, bytes}` when what is left is a part of a frame;
  `{:bad_frame, rows, next}` for a whole one that does not authenticate.
  """
  @spec read(:file.fd(), t(), non_neg_integer()) ::
          {:ok, frame(), non_neg_integer()}
          | :eof
          | {:torn, pos_integer()}
          | {:bad_frame, non_neg_integer(), non_neg_integer()}
          | {:error, :damaged | term()}
  def read(device, segment, offset) do
    with {:ok, header, length} <- read_frame_header(device, offset),
         body_at = offset + @frame_header_bytes,
         {:ok, body} when byte_size(body) == length + @tag_bytes <-
           :file.pread(device, body_at, length + @tag_bytes) do
      decode(segment, header, body, length, body_at + length + @tag_bytes)
    else
      :eof -> torn(device, offset)
      {:ok, short} when is_binary(short) -> torn(device, offset)
      other -> other
    end
  end

  @doc """
  What the file holds, from the frames' clear headers: each whole frame's
  tenant, rows and bytes. For the count at a start.
  """
  @spec summarize(Path.t()) :: {:ok, [summary()]} | {:error, term()}
  def summarize(path) do
    with {:ok, %{size: size}} <- File.stat(path),
         {:ok, device} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        with {:ok, _header} <- read_header(device),
             do: {:ok, summaries(device, @header_bytes, size, [])}
      after
        :file.close(device)
      end
    end
  end

  defp summaries(device, offset, size, acc) do
    with {:ok, <<_length::32, _sequence::64, tenant::binary-size(16), rows::32>>, length} <-
           read_frame_header(device, offset),
         bytes = @frame_header_bytes + length + @tag_bytes,
         true <- offset + bytes <= size do
      summaries(device, offset + bytes, size, [%{tenant: tenant, rows: rows, bytes: bytes} | acc])
    else
      _end_or_torn -> Enum.reverse(acc)
    end
  end

  # The next frame's header with its length, `:eof` at the exact end.
  defp read_frame_header(device, offset) do
    case :file.pread(device, offset, @frame_header_bytes) do
      {:ok, <<length::32, _rest::binary-size(@frame_header_bytes - 4)>> = header}
      when length > 0 and length <= @max_frame_bytes ->
        {:ok, header, length}

      {:ok, short} when byte_size(short) < @frame_header_bytes ->
        {:ok, short}

      # Space the file system had given the file but not yet filled when the
      # machine lost its power.
      {:ok, <<0::size(@frame_header_bytes)-unit(8)>>} ->
        {:ok, <<>>}

      {:ok, _impossible_length} ->
        {:error, :damaged}

      other ->
        other
    end
  end

  defp torn(device, offset) do
    case :file.position(device, :eof) do
      {:ok, ^offset} -> :eof
      {:ok, size} -> {:torn, size - offset}
      error -> error
    end
  end

  defp decode(segment, header, body, length, next) do
    <<_length::32, sequence::64, tenant::binary-size(16), rows::32>> = header
    <<cipher::binary-size(^length), tag::binary-size(@tag_bytes)>> = body

    case :crypto.crypto_one_time_aead(
           :aes_256_gcm,
           segment.key,
           nonce(sequence),
           cipher,
           header,
           tag,
           false
         ) do
      :error ->
        {:bad_frame, rows, next}

      plain ->
        # Authenticated above, so the term is one this installation wrote; the
        # atoms in it are the columns' names.
        entries = plain |> :ezstd.decompress() |> Plug.Crypto.non_executable_binary_to_term()
        {:ok, %{tenant: tenant, rows: rows, entries: entries}, next}
    end
  end

  defp read_header(device) do
    case :file.pread(device, 0, @header_bytes) do
      {:ok,
       <<@magic, @method, key_id::binary-size(8), salt::binary-size(16), created_at::64,
         run_id::binary-size(16)>>} ->
        {:ok,
         %{
           key_id: key_id,
           salt: salt,
           created_at: DateTime.from_unix!(created_at, :microsecond),
           run_id: run_id
         }}

      {:error, _reason} = error ->
        error

      _other ->
        {:error, :not_a_segment}
    end
  end

  # -- keys --------------------------------------------------------------------

  defp find_key(key_id, masters) do
    case Enum.find(masters, &(key_id(&1) == key_id)) do
      nil -> {:error, :unknown_key}
      master -> {:ok, master}
    end
  end

  defp key_id(master),
    do: binary_part(:crypto.mac(:hmac, :sha256, master, "alternera spool key id"), 0, 8)

  # HKDF-SHA256 (RFC 5869) for one block: extract with the salt, expand once.
  defp segment_key(master, salt) do
    prk = :crypto.mac(:hmac, :sha256, salt, master)
    :crypto.mac(:hmac, :sha256, prk, "alternera recording spool v1" <> <<1>>)
  end

  defp nonce(sequence), do: <<sequence::96>>
end
