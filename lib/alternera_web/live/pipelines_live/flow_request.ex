defmodule AlterneraWeb.PipelinesLive.FlowRequest do
  @moduledoc """
  The request the flow's Preview runs on, as the Request end lets it be
  changed (`FlowRequestForm`): method, URL, headers and body typed over the
  recorded ones, for the dry run only; the response stays the recorded one.

  Two parts of the preview hold it:

    * `request_base`, read once with the exchange (`base/3`): the recorded
      head as it is, for the dry run, and what `user` may see of the
      request (`shown`), which is all the form ever draws. The body is
      editable when it could be read, is text and is at most 256 KiB;
      otherwise `body_note` says why and the recorded body runs.
    * `edit.request` (`FlowInputs`): what the form last posted (`new/0`),
      each field nil while untouched, `headers` then the rows in order.

  A value the viewer sees masked must not replace the raw one by accident,
  and the raw one must never reach the browser. So `values/2`, what the dry
  run gets, compares the posted text with the *shown* text: a URL or body
  left as shown is not sent, a header row left as shown keeps the raw value,
  and only text that differs is used. A header the viewer is not shown at
  all stays as recorded. Masked text typed over deliberately is the viewer's
  own text.

  The URL and the body are shown masked to every viewer, a permitted one
  too: each is one field, with no eye of its own.

  A header the tenant masks (`mask_headers`) is never drawn as its value,
  not even for a viewer who may see it unmasked: the form shows the mask
  token (`Components.MaskedValue`), with an eye that reveals the recorded
  value to a viewer `MaskingAccess` allows and a pencil that lets anyone
  else type a value over it. The rows are built masked for everyone
  (`shown`), the request keeps which rows are open (`open`, by lower-case
  name), and the token, an empty override or the recorded value posted
  back all keep the recorded value.

  `Preview.run/3` takes the result as `inputs: %{request: …}`.
  """

  require Logger

  alias Alternera.DataMasker
  alias Alternera.MaskingAccess
  alias Alternera.Pipelines.PreviewInputs
  alias Alternera.Proxy.OriginalRequest
  alias Alternera.Proxy.RecordedBody
  alias AlterneraWeb.Components.MaskedValue
  alias AlterneraWeb.PipelinesLive.Editor.PreviewFields

  # The largest body the form edits. A textarea holds its whole text in
  # the browser and posts it again on each change.
  @body_limit 256 * 1024

  @methods ~w(GET POST PUT PATCH DELETE HEAD OPTIONS)

  @type row :: %{String.t() => String.t()}

  @type base :: %{
          raw: %{
            method: String.t() | nil,
            headers: map(),
            url: String.t() | nil,
            body: String.t() | nil
          },
          shown: %{
            url: String.t(),
            headers: [row()],
            body: String.t() | nil
          },
          body_note: String.t() | nil,
          masking: MaskedValue.t()
        }

  @type t :: %{
          method: String.t() | nil,
          url: String.t() | nil,
          headers: [row()] | nil,
          body: String.t() | nil,
          open: MapSet.t(String.t())
        }

  @doc "Nothing changed: every field as recorded."
  @spec new() :: t()
  def new, do: %{method: nil, url: nil, headers: nil, body: nil, open: MapSet.new()}

  @doc """
  What the form works from for the preview's exchange (`PreviewSetup`'s
  `exchange`, an `exchange_state`), as `user` sees it in `tenant_id`; nil
  without a readable exchange. `memberships`: the mount's
  (`:mount_memberships`) while the flow mounts, none after.
  """
  @spec base(term(), String.t() | nil, term(), [struct()] | nil) :: base() | nil
  def base(exchange_state, tenant_id, user, memberships \\ nil)

  def base({:ok, exchange}, tenant_id, user, memberships) do
    scope = MaskingAccess.scope(user, tenant_id, memberships)
    head = OriginalRequest.head_of_exchange(exchange)
    headers = if is_map(head.headers), do: head.headers, else: %{}
    # The URL and the body are masked for every viewer: one field each, with
    # no eye of their own (Open exchange has it).
    {raw_body, body, note} = shown_body(exchange, tenant_id, tenant_id)

    %{
      raw: %{method: head.method, headers: headers, url: head.url, body: raw_body},
      shown: %{
        url: to_string(DataMasker.shown_url(head.url, tenant_id, tenant_id)),
        # Masked for every viewer: a permitted one reveals a row by name.
        headers: shown_rows(headers, tenant_id, tenant_id),
        body: body
      },
      body_note: note,
      masking: MaskedValue.new(scope == :unmasked, tenant_id)
    }
  end

  def base(_gone_or_error, _tenant_id, _user, _memberships), do: nil

  @doc "The method select's options: the usual ones and the recorded one."
  @spec methods(base()) :: [String.t()]
  def methods(%{raw: %{method: method}}) when is_binary(method),
    do: Enum.uniq(@methods ++ [String.upcase(method)])

  def methods(_base), do: @methods

  @doc """
  What the form shows: what was typed, else what the viewer may see of the
  recorded request. Never a raw value.
  """
  @spec fields(base(), t()) :: %{
          method: String.t(),
          url: String.t(),
          headers: [row()],
          body: String.t() | nil
        }
  def fields(base, request) do
    %{
      method: request.method || String.upcase(to_string(base.raw.method)),
      url: request.url || base.shown.url,
      headers: Enum.map(rows(base, request), &field_row(base, request, &1)),
      body: request.body || base.shown.body
    }
  end

  # A row as the form draws it: `"masked"` (`MaskedValue.state/5`) says
  # whether it shows the token, an input over the tenant's mask (`"open"`),
  # or an ordinary input; an open row of a permitted viewer still holding
  # the token shows the recorded value, of anyone else an empty override.
  defp field_row(base, request, row) do
    name = header_name(row)
    ref = header_ref(name)
    masking = masking(base, request)
    state = MaskedValue.state(masking, :header, name, row["value"], ref)

    value =
      cond do
        state != :open or not MaskedValue.token?(row["value"]) -> row["value"]
        masking.permitted -> raw_text(base, name) || ""
        true -> ""
      end

    row
    |> Map.put("value", value)
    |> Map.put("masked", Atom.to_string(state))
    |> Map.put("ref", ref)
  end

  @doc "The `MaskedValue` row ref of header `name`."
  @spec header_ref(term()) :: String.t()
  def header_ref(name), do: "request_header:" <> header_name(name)

  @doc """
  The masking state of the form (`MaskedValue`), with the rows `request`
  holds open.
  """
  @spec masking(base(), t()) :: MaskedValue.t()
  def masking(%{masking: masking} = base, request) do
    stored =
      for row <- base.shown.headers, MaskedValue.token?(row["value"]), into: MapSet.new() do
        header_ref(row)
      end

    %{masking | open: MapSet.new(open(request), &header_ref/1), stored: stored}
  end

  defp open(request), do: Map.get(request, :open) || MapSet.new()

  @doc """
  `request` with header `ref` (`header_ref/1`) open (`true`: revealed or
  overridden) or masked again (`false`), the row back on the token so the
  recorded value runs; :error for a ref the form does not mask.
  """
  @spec set_open(base(), t(), term(), boolean()) :: {:ok, t()} | :error
  def set_open(base, request, "request_header:" <> name, open?) do
    rows = rows(base, request)

    if Enum.any?(rows, &(header_name(&1) == name)) and
         MaskedValue.masked_key?(base.masking, :header, name) do
      opened =
        if open?, do: MapSet.put(open(request), name), else: MapSet.delete(open(request), name)

      rows =
        Enum.map(rows, fn row ->
          if header_name(row) == name, do: Map.put(row, "value", MaskedValue.token()), else: row
        end)

      {:ok, request |> Map.put(:open, opened) |> Map.put(:headers, rows)}
    else
      :error
    end
  end

  def set_open(_base, _request, _ref, _open?), do: :error

  defp raw_text(base, name) do
    Enum.find_value(base.raw.headers, fn {raw_name, value} ->
      if header_name(raw_name) == name, do: header_text(value)
    end)
  end

  @doc "The form as posted (`request[…]`): what it leaves out stays."
  @spec change(t(), map()) :: t()
  def change(request, params) do
    %{
      method: posted(params, "method", request.method),
      url: posted(params, "url", request.url),
      headers: posted_headers(params, request.headers),
      body: posted(params, "body", request.body),
      open: open(request)
    }
  end

  @doc "`request` with an empty header row after the rows shown."
  @spec add_header(base(), t()) :: t()
  def add_header(base, request),
    do: %{request | headers: rows(base, request) ++ [%{"name" => "", "value" => ""}]}

  @doc "`request` without the header row at `index` (as posted); :error for none."
  @spec remove_header(base(), t(), term()) :: {:ok, t()} | :error
  def remove_header(base, request, index) do
    rows = rows(base, request)

    case Integer.parse(to_string(index)) do
      {at, ""} when at >= 0 and at < length(rows) ->
        {:ok, %{request | headers: List.delete_at(rows, at)}}

      _other ->
        :error
    end
  end

  @doc """
  What the dry run takes (`Preview.run/3`'s `inputs` `request`): only what
  differs from the recorded request, so empty when nothing does.
  """
  @spec values(base() | nil, t()) :: map()
  def values(nil, _request), do: %{}

  def values(base, request) do
    %{}
    |> put_method(base, request.method)
    |> put_url(base, request.url)
    |> put_headers(base, request.headers)
    |> put_body(base, request.body)
  end

  @doc "Whether the preview's request differs from the recorded one."
  @spec edited?(map()) :: boolean()
  def edited?(%{request_base: %{} = base, edit: %{request: request}}),
    do: values(base, request) != %{}

  def edited?(_preview), do: false

  @doc "The method typed over the recorded one, nil when it is not changed."
  @spec method(map() | nil) :: String.t() | nil
  def method(%{request_base: %{} = base, edit: %{request: request}}),
    do: put_method(%{}, base, request.method)[:method]

  def method(_preview), do: nil

  @doc "The sentence under the URL when what is typed is not used, else nil."
  @spec url_note(base(), t()) :: String.t() | nil
  def url_note(base, %{url: url}) when is_binary(url) do
    if same_text?(url, base.shown.url) or full_url?(url),
      do: nil,
      else: "Not a full URL: the recorded URL runs."
  end

  def url_note(_base, _request), do: nil

  defp shown_rows(headers, tenant_id, scope) do
    headers
    |> DataMasker.shown_headers(tenant_id, scope)
    |> Enum.map(fn {name, value} ->
      %{"name" => to_string(name), "value" => header_text(value)}
    end)
    |> Enum.sort_by(&String.downcase(&1["name"]))
  end

  defp header_text(values) when is_list(values),
    do: Enum.map_join(values, ", ", &PreviewInputs.text/1)

  defp header_text(value), do: PreviewInputs.text(value)

  # The body as the viewer may see it and nil, or nil and why the form does
  # not offer it. A body that was not recorded is an empty one to type into.
  # And the recorded body, kept server-side to put back what an edit
  # leaves masked (`unmask/3`).
  defp shown_body(exchange, tenant_id, scope) do
    case RecordedBody.read(exchange, :request) do
      {:ok, body} when byte_size(body) > @body_limit ->
        {nil, nil, "The body is over #{div(@body_limit, 1024)} KiB, too large to edit here."}

      {:ok, body} ->
        if String.printable?(body),
          do: {body, DataMasker.shown_body(body, tenant_id, scope), nil},
          else: {nil, nil, "The body is not text."}

      {:error, :none} ->
        {"", "", nil}

      {:error, reason} ->
        Logger.warning(
          "Pipeline flow: the request body of exchange #{inspect(Map.get(exchange, :id))} " <>
            "not offered for editing: #{inspect(reason)}"
        )

        {nil, nil, "The body " <> RecordedBody.describe(reason) <> "."}
    end
  end

  defp posted(params, key, kept) do
    case Map.get(params, key) do
      value when is_binary(value) -> value
      _none -> kept
    end
  end

  # The rows come as the context's do: `<index> => name, value`.
  defp posted_headers(%{"headers" => %{} = submitted}, _kept),
    do: PreviewFields.posted_context(submitted)

  defp posted_headers(_params, kept), do: kept

  defp rows(_base, %{headers: rows}) when is_list(rows), do: rows
  defp rows(base, _request), do: base.shown.headers

  defp put_method(values, _base, nil), do: values

  defp put_method(values, base, typed) do
    method = typed |> String.trim() |> String.upcase()

    if method == "" or method == String.upcase(to_string(base.raw.method)),
      do: values,
      else: Map.put(values, :method, method)
  end

  defp put_url(values, _base, nil), do: values

  defp put_url(values, base, typed) do
    if not same_text?(typed, base.shown.url) and full_url?(typed),
      do:
        Map.put(values, :url, typed |> String.trim() |> unmask(base.shown.url, raw(base, :url))),
      else: values
  end

  defp full_url?(text) do
    case URI.parse(String.trim(text)) do
      %URI{scheme: scheme, host: host}
      when is_binary(scheme) and scheme != "" and is_binary(host) and host != "" ->
        true

      _other ->
        false
    end
  end

  defp put_headers(values, _base, nil), do: values

  defp put_headers(values, base, rows) do
    shown = Map.new(base.shown.headers, &{header_name(&1), &1["value"]})
    typed = for row <- rows, name = header_name(row), name != "", into: %{}, do: {name, row}
    raw = Map.new(base.raw.headers, fn {name, value} -> {header_name(name), value} end)

    permitted? = get_in(base, [:masking, :permitted]) == true

    if same_headers?(typed, shown, raw, permitted?) do
      values
    else
      # What the viewer is not shown stays, for it could not be meant to go.
      hidden = Map.drop(raw, Map.keys(shown))
      Map.put(values, :headers, Map.merge(hidden, run_headers(typed, shown, raw, permitted?)))
    end
  end

  defp same_headers?(typed, shown, raw, permitted?) do
    Map.keys(typed) == Map.keys(shown) and
      Enum.all?(typed, fn {name, row} -> recorded?(row["value"], name, shown, raw, permitted?) end)
  end

  defp run_headers(typed, shown, raw, permitted?) do
    Map.new(typed, fn {name, row} ->
      if Map.has_key?(shown, name) and recorded?(row["value"], name, shown, raw, permitted?),
        do: {name, Map.get(raw, name, row["value"])},
        else: {name, row["value"]}
    end)
  end

  # Whether `typed` keeps the recorded value of header `name`: the text
  # shown, or, over a masked value, an override still empty; and for a
  # viewer who may see it, the recorded text (a revealed row left as it
  # was). Never for anyone else: a guess that matched would then read as
  # no change, and say what the masked value is.
  defp recorded?(typed, name, shown, raw, permitted?) do
    case Map.fetch(shown, name) do
      {:ok, shown_text} ->
        same_text?(typed, shown_text) or
          (permitted? and Map.has_key?(raw, name) and
             same_text?(typed, header_text(Map.fetch!(raw, name)))) or
          (MaskedValue.token?(shown_text) and String.trim(typed) == "")

      :error ->
        false
    end
  end

  defp header_name(%{"name" => name}), do: header_name(name)
  defp header_name(name), do: name |> to_string() |> String.trim() |> String.downcase()

  defp put_body(values, _base, nil), do: values
  defp put_body(values, %{shown: %{body: nil}}, _typed), do: values

  defp put_body(values, base, typed) do
    if lines(typed) == lines(base.shown.body),
      do: values,
      else: Map.put(values, :body, unmask(typed, base.shown.body, raw(base, :body)))
  end

  defp raw(base, key), do: base |> Map.get(:raw, %{}) |> Map.get(key)

  # `typed` with each mask token put back to the recorded text it stands
  # for: the shown text is the recorded one with spans replaced by the
  # token, so the parts between the tokens find those spans in `raw`, in
  # order. An edit that keeps a masked query value or body field runs
  # with the recorded value, as a masked header left alone does; when the
  # tokens no longer line up (one removed, one typed), the text runs as
  # typed.
  defp unmask(typed, shown, raw) when is_binary(typed) and is_binary(shown) and is_binary(raw) do
    token = MaskedValue.token()

    with true <- String.contains?(typed, token),
         {:ok, spans} <- hidden_spans(String.split(shown, token), raw),
         [first | rest] = String.split(typed, token),
         true <- length(rest) == length(spans) do
      Enum.zip_reduce(spans, rest, first, fn span, part, acc -> acc <> span <> part end)
    else
      _no -> typed
    end
  end

  defp unmask(typed, _shown, _raw), do: typed

  # The recorded spans the tokens of the shown text replaced, or :error.
  defp hidden_spans([_only], _raw), do: {:ok, []}

  defp hidden_spans([first | parts], raw) do
    if String.starts_with?(raw, first),
      do: spans(parts, binary_part(raw, byte_size(first), byte_size(raw) - byte_size(first)), []),
      else: :error
  end

  defp spans([last], rest, acc) do
    if String.ends_with?(rest, last),
      do: {:ok, Enum.reverse([binary_part(rest, 0, byte_size(rest) - byte_size(last)) | acc])},
      else: :error
  end

  # Two tokens side by side split nowhere: which span is which is unknown.
  defp spans(["" | _parts], _rest, _acc), do: :error

  defp spans([part | parts], rest, acc) do
    case :binary.match(rest, part) do
      {at, len} ->
        span = binary_part(rest, 0, at)
        spans(parts, binary_part(rest, at + len, byte_size(rest) - at - len), [span | acc])

      :nomatch ->
        :error
    end
  end

  # A textarea gives its lines back with a bare LF, whatever the recording
  # held: not a change.
  defp lines(text), do: String.replace(text, "\r\n", "\n")

  defp same_text?(typed, shown), do: String.trim(typed) == String.trim(shown)
end
