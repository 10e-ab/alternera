defmodule AlterneraProxy.Assistant.Attachments do
  @moduledoc """
  Files a user's message to the assistant carries: pasted from the
  clipboard, dropped on the message box or picked with its attach button.

  ## Kinds

  * `:image` — PNG, JPEG, GIF or WebP, sent as the provider's image block.
  * `:pdf` — sent as the provider's document block (Anthropic, the coding
    agent) or file part (OpenAI-compatible).
  * `:text` — any other file that is UTF-8 text with no NUL byte (JSON,
    YAML, a HAR, a log, CSV, code). It goes into the message itself, after
    the user's text, inside `<attachment name="…">` tags, so every model
    reads it.

  The kind comes from the bytes, never from the name or the type the
  browser claimed: an image or a PDF by its signature, text by being valid
  UTF-8. Anything else is refused.

  Whether a model reads images and PDFs is the backend's setting, per
  model (`Backends.attachment_kinds/3`); text is read by every model.

  ## Limits

  At most 10 files a message; an image at most 5 MB (the browser scales
  a larger picture down to 1568 pixels on its long side before it uploads
  it), a PDF 10 MB, a text file 256 KB, and 20 MB in all.

  ## An API backend's history

  The history an API backend keeps (`Turn.Api`) holds no bytes: an image
  or a PDF is a reference block to its stored `Assistant.Attachment`
  (`history_content/2`). Each turn loads the ones its history refers to
  once, builds the provider's blocks once, and puts them in each request
  (`expand/2`). The history file, rewritten after every step, stays small.

  A provider counts an image or a PDF in tokens, not in the bytes of its
  base64. `measure/1` is the JSON size of messages with each image counted
  as 6,400 bytes (some 1,600 tokens, what a 1568-pixel picture costs) and each
  PDF page as 12,000 (some 3,000 tokens, its text and its picture; the pages
  are counted once, into the reference, from the `/Type /Page` objects in
  its raw bytes: a heuristic that counts a PDF keeping its page objects in
  compressed object streams as one page), so one screenshot does not set off
  `Turn.Compaction` or `Turn.ContextClearing`.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Assistant.Attachment
  alias AlterneraProxy.SystemActor

  @max_count 10
  @max_bytes %{image: 5 * 1024 * 1024, pdf: 10 * 1024 * 1024, text: 256 * 1024}
  @max_total 20 * 1024 * 1024
  @image_bytes 6_400
  @page_bytes 12_000
  @reference "alternera_attachment"

  @typedoc """
  An attachment on its way to a turn: `id` is the stored
  `Assistant.Attachment`'s once kept, nil before; `ref` is what an API
  backend's history refers to it by (`with_refs/1`).
  """
  @type t :: %{
          required(:kind) => :image | :pdf | :text,
          required(:media_type) => String.t(),
          required(:name) => String.t(),
          required(:data) => binary(),
          optional(:id) => String.t() | nil,
          optional(:ref) => String.t()
        }

  @doc "The most files one message may carry."
  @spec max_count() :: pos_integer()
  def max_count, do: @max_count

  @doc "The largest file of any kind, the browser upload's cap."
  @spec max_file_bytes() :: pos_integer()
  def max_file_bytes, do: @max_bytes |> Map.values() |> Enum.max()

  @doc "The largest file of `kind`."
  @spec max_bytes(:image | :pdf | :text) :: pos_integer()
  def max_bytes(kind), do: Map.fetch!(@max_bytes, kind)

  @doc """
  An attachment from the bytes the browser sent and the name it gave
  (`nil` or blank for a pasted screenshot, which is named by its kind):
  `{:error, :unsupported}` when the bytes are no image, PDF or text,
  `{:error, {:too_large, kind, max}}` past the kind's size.
  """
  @spec from_upload(binary(), String.t() | nil) :: {:ok, t()} | {:error, term()}
  def from_upload(data, name) when is_binary(data) do
    with {:ok, kind, media_type} <- sniff(data),
         :ok <- within_size(kind, byte_size(data)) do
      {:ok,
       %{
         kind: kind,
         media_type: media_type,
         name: clean_name(name, kind, media_type),
         data: data,
         id: nil
       }}
    end
  end

  @doc """
  `:ok` when `attachments` fit one message for a model that reads `kinds`
  (`Backends.attachment_kinds/3`); else `{:error, reason}` with a reason
  `error_text/1` words.
  """
  @spec check([t()], [atom()]) :: :ok | {:error, term()}
  def check([], _kinds), do: :ok

  def check(attachments, kinds) do
    cond do
      length(attachments) > @max_count ->
        {:error, {:too_many, @max_count}}

      Enum.sum(Enum.map(attachments, &byte_size(&1.data))) > @max_total ->
        {:error, {:too_large_in_all, @max_total}}

      unread = Enum.find(attachments, &(&1.kind not in kinds)) ->
        {:error, {:not_read, unread.kind}}

      true ->
        :ok
    end
  end

  @doc "What the sidebar says when an attachment is refused."
  @spec error_text(term()) :: String.t()
  def error_text(:unsupported),
    do: "Only images (PNG, JPEG, GIF, WebP), PDFs and text files can be attached."

  def error_text({:too_large, kind, max}),
    do: "#{kind_label(kind)} can be at most #{format_bytes(max)}."

  def error_text({:too_many, max}), do: "A message can carry at most #{max} files."

  def error_text({:too_large_in_all, max}),
    do: "The files of a message can be at most #{format_bytes(max)} in all."

  def error_text({:not_read, :image}), do: "This model does not read images."
  def error_text({:not_read, :pdf}), do: "This model does not read PDFs."
  def error_text(_other), do: "The file could not be attached."

  @doc "The metadata a `:user` row keeps of its attachments: never the bytes."
  @spec row_metadata([t()]) :: [map()] | nil
  def row_metadata([]), do: nil

  def row_metadata(attachments) do
    Enum.map(attachments, fn attachment ->
      %{
        "id" => attachment.id,
        "kind" => Atom.to_string(attachment.kind),
        "media_type" => attachment.media_type,
        "name" => attachment.name,
        "size" => byte_size(attachment.data)
      }
    end)
  end

  @doc """
  Keeps each attachment as an `Assistant.Attachment` of the conversation,
  as the system actor, and returns them with their ids. One that fails to
  be stored is logged and sent anyway, with no id: the transcript then
  names it but cannot open it.
  """
  @spec store([t()], String.t(), struct()) :: [t()]
  def store(attachments, conversation_id, actor) do
    Enum.map(attachments, fn attachment ->
      case Attachment.store(
             %{
               conversation_id: conversation_id,
               kind: attachment.kind,
               media_type: attachment.media_type,
               name: attachment.name,
               data: attachment.data
             },
             actor: actor
           ) do
        {:ok, row} ->
          %{attachment | id: row.id}

        {:error, error} ->
          Logger.error(
            "Assistant conversation #{conversation_id}: attachment #{attachment.name} not stored: " <>
              inspect(error)
          )

          attachment
      end
    end)
  end

  @doc """
  The message text with the text attachments put after it, each inside
  `<attachment name="…">` tags, a closing tag in a file's own text
  neutralised with a backslash after its `<`, as is an opening one.
  Images and PDFs are not in it.
  """
  @spec message_text(String.t(), [t()]) :: String.t()
  def message_text(text, attachments) do
    case Enum.filter(attachments, &(&1.kind == :text)) do
      [] ->
        text

      texts ->
        files =
          Enum.map_join(texts, "\n\n", fn attachment ->
            ~s(<attachment name="#{escape_name(attachment.name)}">\n) <>
              escape_body(attachment.data) <> "\n</attachment>"
          end)

        case text do
          "" -> files
          text -> text <> "\n\n" <> files
        end
    end
  end

  @doc """
  The content of a user message in the Anthropic shape, for the coding
  agent's stdin line: the text alone when no image or PDF goes with it,
  else their blocks first, then the text.
  """
  @spec anthropic_content(String.t(), [t()]) :: String.t() | [map()]
  def anthropic_content(text, attachments) do
    case files(attachments) do
      [] -> text
      blocks -> Enum.map(blocks, &anthropic_block/1) ++ text_block(text)
    end
  end

  @doc "An image or a PDF as a Messages API content block, its bytes in base64."
  @spec anthropic_block(t()) :: map()
  def anthropic_block(%{kind: :image} = attachment) do
    %{
      "type" => "image",
      "source" => %{
        "type" => "base64",
        "media_type" => attachment.media_type,
        "data" => Base.encode64(attachment.data)
      }
    }
  end

  def anthropic_block(%{kind: :pdf} = attachment) do
    %{
      "type" => "document",
      "title" => attachment.name,
      "source" => %{
        "type" => "base64",
        "media_type" => "application/pdf",
        "data" => Base.encode64(attachment.data)
      }
    }
  end

  @doc """
  An image or a PDF as an OpenAI Chat Completions content part: an
  `image_url` data URL, a `file` with `file_data`.
  """
  @spec openai_block(t()) :: map()
  def openai_block(%{kind: :image} = attachment) do
    %{
      "type" => "image_url",
      "image_url" => %{"url" => data_url(attachment.media_type, attachment.data)}
    }
  end

  def openai_block(%{kind: :pdf} = attachment) do
    %{
      "type" => "file",
      "file" => %{
        "filename" => attachment.name,
        "file_data" => data_url("application/pdf", attachment.data)
      }
    }
  end

  defp files(attachments), do: Enum.filter(attachments, &(&1.kind in [:image, :pdf]))

  defp text_block(""), do: []
  defp text_block(text), do: [%{"type" => "text", "text" => text}]

  defp data_url(media_type, data), do: "data:#{media_type};base64," <> Base.encode64(data)

  # ── the API backends' history ─────────────────────────────────────────

  @doc """
  The content of a user message as an API backend's history keeps it: the
  text alone when no image or PDF goes with it, else a reference block for
  each (`#{@reference}`: its `ref`, kind, name and, for a PDF, its pages)
  and then the text. The history file holds no bytes; `expand/2` puts the
  provider's blocks in place of the references for each request.

  Each attachment needs a `:ref` (`with_refs/1`).
  """
  @spec history_content(String.t(), [t()]) :: String.t() | [map()]
  def history_content(text, attachments) do
    case files(attachments) do
      [] -> text
      files -> Enum.map(files, &reference/1) ++ text_block(text)
    end
  end

  defp reference(attachment) do
    %{
      "type" => @reference,
      "ref" => attachment.ref,
      "kind" => Atom.to_string(attachment.kind),
      "name" => attachment.name
    }
    |> put_pages(attachment)
  end

  defp put_pages(block, %{kind: :pdf, data: data}),
    do: Map.put(block, "pages", max(length(Regex.scan(~r{/Type\s*/Page(?![a-zA-Z])}, data)), 1))

  defp put_pages(block, _attachment), do: block

  @doc """
  The attachments with a `:ref` each: the stored attachment's id, or for
  one that was not stored a ref no later turn can load (it then reads as
  no longer available).
  """
  @spec with_refs([t()]) :: [t()]
  def with_refs(attachments) do
    attachments
    |> Enum.with_index()
    |> Enum.map(fn {attachment, index} ->
      Map.put(attachment, :ref, attachment[:id] || "unstored-#{index}")
    end)
  end

  @doc "The refs of the attachments `messages` refer to."
  @spec refs([map()]) :: [String.t()]
  def refs(messages) do
    for %{"content" => content} when is_list(content) <- messages,
        %{"type" => @reference, "ref" => ref} <- content,
        uniq: true,
        do: ref
  end

  @doc """
  The stored attachments of conversation `conversation_id` among `refs`, as
  `t()` with their `:ref`, read as the system actor. A ref that is no
  stored id is skipped; a failed read is logged and loads none.
  """
  @spec load([String.t()], String.t()) :: [t()]
  def load([], _conversation_id), do: []

  def load(refs, conversation_id) do
    ids = Enum.filter(refs, &match?({:ok, _}, Ecto.UUID.cast(&1)))

    Attachment
    |> Ash.Query.filter(id in ^ids and conversation_id == ^conversation_id)
    |> Ash.read(actor: SystemActor.new())
    |> case do
      {:ok, rows} ->
        Enum.map(rows, fn row ->
          %{
            id: row.id,
            ref: row.id,
            kind: row.kind,
            media_type: row.media_type,
            name: row.name,
            data: row.data
          }
        end)

      {:error, error} ->
        Logger.error(
          "Assistant conversation #{conversation_id}: attachments not loaded: #{inspect(error)}"
        )

        []
    end
  end

  @doc """
  `messages` with each reference block (`history_content/2`) replaced by
  `blocks[ref]`, the provider's block built once a turn; a reference with
  no block (its attachment gone) becomes a text block that says so.
  """
  @spec expand([map()], %{String.t() => map()}) :: [map()]
  def expand(messages, blocks) do
    Enum.map(messages, fn
      %{"content" => content} = message when is_list(content) ->
        %{message | "content" => Enum.map(content, &expand_block(&1, blocks))}

      message ->
        message
    end)
  end

  defp expand_block(%{"type" => @reference, "ref" => ref} = reference, blocks) do
    case blocks do
      %{^ref => block} ->
        block

      _none ->
        %{
          "type" => "text",
          "text" => ~s[(The attached file "#{reference["name"]}" is no longer available.)]
        }
    end
  end

  defp expand_block(block, _blocks), do: block

  @doc """
  The size of `messages` (an API backend's history) as the history's size
  limits count it: their JSON, with each reference block counted by what
  its image or PDF costs the model; see the moduledoc.
  """
  @spec measure([map()]) :: non_neg_integer()
  def measure(messages) do
    {stripped, extra} =
      Enum.map_reduce(messages, 0, fn
        %{"content" => content} = message, acc when is_list(content) ->
          {content, acc} = Enum.map_reduce(content, acc, &measure_block/2)
          {%{message | "content" => content}, acc}

        message, acc ->
          {message, acc}
      end)

    byte_size(Jason.encode!(stripped)) + extra
  end

  defp measure_block(%{"type" => @reference, "kind" => "pdf"} = block, acc),
    do: {%{"type" => @reference}, acc + Map.get(block, "pages", 1) * @page_bytes}

  defp measure_block(%{"type" => @reference}, acc),
    do: {%{"type" => @reference}, acc + @image_bytes}

  defp measure_block(block, acc), do: {block, acc}

  # ── kind ──────────────────────────────────────────────────────────────

  @doc """
  The kind and media type the first bytes of a file declare by their
  signature, or `{:text, "text/plain"}` when they declare none: a text
  file is told only once all of it is in (`from_upload/2`).
  """
  @spec signature(binary()) :: {:image | :pdf | :text, String.t()}
  def signature(<<0x89, "PNG\r\n", 0x1A, "\n", _::binary>>), do: {:image, "image/png"}
  def signature(<<0xFF, 0xD8, 0xFF, _::binary>>), do: {:image, "image/jpeg"}
  def signature(<<"GIF87a", _::binary>>), do: {:image, "image/gif"}
  def signature(<<"GIF89a", _::binary>>), do: {:image, "image/gif"}
  def signature(<<"RIFF", _::binary-size(4), "WEBP", _::binary>>), do: {:image, "image/webp"}
  def signature(<<"%PDF-", _::binary>>), do: {:pdf, "application/pdf"}
  def signature(_data), do: {:text, "text/plain"}

  defp sniff(<<>>), do: {:error, :unsupported}

  defp sniff(data) do
    case signature(data) do
      {:text, media_type} ->
        if String.valid?(data) and not String.contains?(data, <<0>>),
          do: {:ok, :text, media_type},
          else: {:error, :unsupported}

      {kind, media_type} ->
        {:ok, kind, media_type}
    end
  end

  defp within_size(kind, size) do
    max = max_bytes(kind)
    if size <= max, do: :ok, else: {:error, {:too_large, kind, max}}
  end

  defp clean_name(name, kind, media_type) do
    name =
      (name || "")
      |> Path.basename()
      |> String.replace(~r/[\x00-\x1F\x7F"<>]/u, "")
      |> String.trim()
      |> String.slice(0, 200)

    if name == "", do: default_name(kind, media_type), else: name
  end

  defp default_name(:image, "image/" <> ext), do: "pasted-image.#{ext}"
  defp default_name(:pdf, _media_type), do: "document.pdf"
  defp default_name(:text, _media_type), do: "pasted.txt"

  defp escape_name(name), do: String.replace(name, ~s("), "'")

  # A tag inside the file would end its wrapper early, or open what reads
  # as another attachment: `</attachment` and `<attachment` get a
  # backslash after the `<`.
  defp escape_body(data), do: String.replace(data, ~r{<(/?attachment)}i, "<\\\\\\1")

  defp kind_label(:image), do: "An image"
  defp kind_label(:pdf), do: "A PDF"
  defp kind_label(:text), do: "A text file"
  defp kind_label(_any), do: "A file"

  defp format_bytes(bytes) when bytes >= 1024 * 1024, do: "#{div(bytes, 1024 * 1024)} MB"
  defp format_bytes(bytes), do: "#{div(bytes, 1024)} KB"
end
