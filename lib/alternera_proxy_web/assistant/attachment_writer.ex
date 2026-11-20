defmodule AlterneraProxyWeb.Assistant.AttachmentWriter do
  @moduledoc """
  The `Phoenix.LiveView.UploadWriter` of the assistant sidebar's attachments
  (`AlterneraProxyWeb.Components.AssistantSidebar`): it keeps the file's
  bytes in memory and, once they are all in, makes them an attachment with
  `AlterneraProxy.Assistant.Attachments.from_upload/2`, which settles the
  kind from the bytes and checks the kind's size.

  The first chunk already tells an image or a PDF from anything else, so a
  file past its kind's size is stopped while it uploads rather than at the
  end; one past a text file's size that is not text is refused as
  unsupported. A refusal is the entry's `{:writer_failure, reason}` error, which the
  sidebar words with `Attachments.error_text/1`; `meta/1` hands the
  attachment to `consume_uploaded_entries/3` when the message is sent.
  """

  @behaviour Phoenix.LiveView.UploadWriter

  require Logger

  alias AlterneraProxy.Assistant.Attachments

  @impl true
  def init(opts),
    do: {:ok, %{name: opts[:name], chunks: [], size: 0, kind: nil, attachment: nil}}

  @impl true
  def meta(state), do: %{attachment: state.attachment}

  @impl true
  def write_chunk(data, state) do
    state = %{state | chunks: [data | state.chunks], size: state.size + byte_size(data)}
    state = if state.kind, do: state, else: put_kind(state, data)

    if state.size > Attachments.max_bytes(state.kind) do
      {:error, too_large(state), state}
    else
      {:ok, state}
    end
  end

  # A file guessed as text that is not text after all (a ZIP, an Office
  # file) is refused as unsupported, not as a text file that is too large.
  defp too_large(%{kind: :text} = state) do
    data = state.chunks |> Enum.reverse() |> IO.iodata_to_binary()
    if text?(data), do: {:too_large, :text, Attachments.max_bytes(:text)}, else: :unsupported
  end

  defp too_large(state), do: {:too_large, state.kind, Attachments.max_bytes(state.kind)}

  # UTF-8 with no NUL, allowing for a character the chunk cut in two.
  defp text?(data) do
    not String.contains?(data, <<0>>) and
      Enum.any?(0..min(3, byte_size(data)), fn cut ->
        String.valid?(binary_part(data, 0, byte_size(data) - cut))
      end)
  end

  @impl true
  def close(state, :done) do
    data = state.chunks |> Enum.reverse() |> IO.iodata_to_binary()

    case Attachments.from_upload(data, state.name) do
      {:ok, attachment} ->
        {:ok, %{state | chunks: [], attachment: attachment}}

      {:error, reason} ->
        Logger.warning(
          "[Assistant] attachment #{inspect(state.name)} refused: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  def close(state, _reason), do: {:ok, %{state | chunks: []}}

  # The kind's size limit applies from the first chunk's signature: an
  # image or a PDF by its own, anything else by a text file's.
  defp put_kind(state, first_chunk) do
    {kind, _media_type} = Attachments.signature(first_chunk)
    %{state | kind: kind}
  end
end
