defmodule AlterneraProxy.Testing.StubStaleness do
  @moduledoc """
  A pipeline test's `staleness` setting: how the staleness check compares
  the test's stubs with newer traffic (`Testing.StubDiff`).

      %{"compare" => "structure" | "full",
        "headers" => %{"<answer key>" => ["etag", …]}}

    * `"compare"` — `"structure"` (the default, also when the key is
      absent) compares an answer's shape only: a status class, a content
      type family, the JSON key paths, the presence of the watched headers.
      A stub's answer is a database row or the result of an upsert more
      often than a document, and its values change with every call.
      `"full"` compares values too, as a mock is compared
      (`ResponseDiffer.generate_diff/3`).
    * `"headers"` — the response headers a person watches, per answer, on
      top of the ones the pipelines are found to read
      (`Testing.StubHeaderReads`). Under `"structure"` a watched header
      appearing or disappearing is a change, its value never is.

  An answer's key (`answer_key/1`) is `"upstream"` for the upstream's
  answer and `"<pipeline_id>/<step_id>"` for a call: the pipeline holding
  the Request step (the test's own or one it calls) and the step's id, as
  the stub stores them (`PipelineTestStub.pipeline_id`). The test's own
  pipeline may be written `"owner"`, as an exported test or the test text
  names it; a saved test stores it under the pipeline's id (`stored/2`),
  and `user_headers/3` reads both. Header names are kept lower-case
  (`normalize/1`).
  """

  @compares ~w(structure full)
  @keys ~w(compare headers)

  @type t :: %{optional(String.t()) => term()}

  @doc "The comparisons a test may choose."
  @spec compares() :: [String.t()]
  def compares, do: @compares

  @doc """
  Why `setting` is not a staleness setting, or `:ok`: a key other than
  `compare` and `headers`, a comparison other than `structure` or `full`,
  `headers` not a map of answer keys to lists of header names.
  """
  @spec validate(term()) :: :ok | {:error, String.t()}
  def validate(nil), do: :ok

  def validate(%{} = setting) do
    setting = string_keys(setting)

    cond do
      key = Enum.find(Map.keys(setting), &(&1 not in @keys)) ->
        {:error, "unknown key #{inspect(to_string(key))}; the keys are compare and headers"}

      Map.has_key?(setting, "compare") and setting["compare"] not in @compares ->
        {:error, "compare is \"structure\" or \"full\", not #{inspect(setting["compare"])}"}

      true ->
        validate_headers(Map.get(setting, "headers"))
    end
  end

  def validate(other),
    do: {:error, "staleness must be a map (compare, headers), not #{inspect(other)}"}

  defp string_keys(setting), do: Map.new(setting, fn {key, value} -> {to_string(key), value} end)

  defp validate_headers(nil), do: :ok

  defp validate_headers(%{} = headers) do
    Enum.find_value(headers, :ok, fn {key, names} ->
      cond do
        not answer_key?(key) ->
          {:error,
           "headers: #{inspect(key)} is no answer; write \"upstream\" or " <>
             "\"<pipeline id or owner>/<step id>\""}

        not (is_list(names) and Enum.all?(names, &header_name?/1)) ->
          {:error, "headers: #{key} is a list of header names"}

        true ->
          nil
      end
    end)
  end

  defp validate_headers(_other),
    do: {:error, "headers is a map of answers to lists of header names"}

  defp answer_key?("upstream"), do: true

  defp answer_key?(key) when is_binary(key) do
    case String.split(key, "/", parts: 2) do
      [pipeline, step] -> pipeline != "" and step != "" and not String.contains?(step, "/")
      _other -> false
    end
  end

  defp answer_key?(_key), do: false

  defp header_name?(name) when is_binary(name),
    do: Regex.match?(~r/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/, String.trim(name))

  defp header_name?(_name), do: false

  @doc """
  `setting` as stored: header names trimmed, lower-case and once each, an
  answer without names and an empty `headers` left out. Anything
  `validate/1` refuses is returned as it is, for the validation to say why.
  """
  @spec normalize(term()) :: term()
  def normalize(%{} = setting) do
    setting = string_keys(setting)

    case validate(setting) do
      :ok ->
        headers =
          for {key, names} <- Map.get(setting, "headers") || %{},
              names =
                names |> Enum.map(&(&1 |> String.trim() |> String.downcase())) |> Enum.uniq(),
              names != [],
              into: %{},
              do: {key, names}

        setting
        |> Map.delete("headers")
        |> then(&if(headers == %{}, do: &1, else: Map.put(&1, "headers", headers)))

      {:error, _reason} ->
        setting
    end
  end

  def normalize(nil), do: %{}
  def normalize(other), do: other

  @doc """
  `setting` as a test stores it (`normalize/1`), an answer key written
  `"owner/<step>"` keyed by `owner_id`, the test's own pipeline, as its
  stubs store it: one key for one answer. An exported test writes it
  `"owner"` again (`PipelineTests`).
  """
  @spec stored(term(), String.t() | nil) :: term()
  def stored(setting, owner_id) do
    setting = normalize(setting)

    if owner_id != nil and validate(setting) == :ok do
      owner_id = to_string(owner_id)
      map_pipeline_ids(setting, &if(&1 == "owner", do: owner_id, else: &1))
    else
      setting
    end
  end

  @doc ~s[How `setting` (or a test holding one) compares: "structure" unless it says "full".]
  @spec compare(map() | nil) :: String.t()
  def compare(%{staleness: setting}), do: compare(setting)
  def compare(%{"compare" => "full"}), do: "full"
  def compare(_setting), do: "structure"

  @doc """
  The key of an answer: `"upstream"`, or `"<pipeline_id>/<step_id>"` for a
  call (a stub, a `StubView`, or `{kind, pipeline_id, step_id}`).
  """
  @spec answer_key(map() | tuple()) :: String.t()
  def answer_key({:upstream, _pipeline_id, _step_id}), do: "upstream"
  def answer_key({"upstream", _pipeline_id, _step_id}), do: "upstream"
  def answer_key({_call, pipeline_id, step_id}), do: "#{pipeline_id}/#{step_id}"

  def answer_key(%{kind: kind, step_id: step_id} = stub),
    do: answer_key({kind, Map.get(stub, :stub_pipeline_id) || stub.pipeline_id, step_id})

  @doc """
  The header names a person watches on the answer of `stub` (as
  `answer_key/1` takes it) in `setting`; `owner_id` is the test's own
  pipeline, which the setting may write `"owner"`.
  """
  @spec user_headers(map() | nil, map() | tuple(), String.t() | nil) :: [String.t()]
  def user_headers(setting, stub, owner_id) do
    headers = (is_map(setting) && Map.get(setting, "headers")) || %{}
    key = answer_key(stub)
    owner = to_string(owner_id)

    owner_key =
      case String.split(key, "/", parts: 2) do
        [^owner, step] -> "owner/" <> step
        _other -> nil
      end

    [key, owner_key]
    |> Enum.flat_map(&List.wrap(Map.get(headers, &1)))
    |> Enum.map(&String.downcase/1)
    |> Enum.uniq()
  end

  @doc """
  `setting` with each answer key's pipeline id passed through `fun` (an
  export writes the test's own as `"owner"`, an import maps an exported id
  to the one it landed as). `"upstream"` stays.
  """
  @spec map_pipeline_ids(term(), (String.t() -> String.t())) :: term()
  def map_pipeline_ids(%{"headers" => %{} = headers} = setting, fun) do
    # Two keys can land on one (`"owner/step"` and `"<owner id>/step"`):
    # their names are merged, not one list dropped.
    moved =
      Enum.reduce(headers, %{}, fn {key, names}, acc ->
        Map.update(acc, moved_key(key, fun), names, &merge_names(&1, names))
      end)

    Map.put(setting, "headers", moved)
  end

  def map_pipeline_ids(setting, _fun), do: setting

  defp moved_key("upstream", _fun), do: "upstream"

  defp moved_key(key, fun) do
    case String.split(key, "/", parts: 2) do
      [pipeline, step] -> "#{fun.(pipeline)}/#{step}"
      _other -> key
    end
  end

  defp merge_names(kept, names) when is_list(kept) and is_list(names),
    do: Enum.uniq(kept ++ names)

  defp merge_names(_kept, names), do: names
end
