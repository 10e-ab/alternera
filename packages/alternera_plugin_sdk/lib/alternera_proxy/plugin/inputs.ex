defmodule AlterneraProxy.Plugin.Inputs do
  @moduledoc """
  What a `call/3` step may read.

  It wraps the exchange's view (`Plugin.Location`) with the step's
  `Plugin.Signature`. `read/2` reads a location, `resolve/2` the template at
  a settings path (`resolve_each/2` each of its references on its own), and `with_write/3` gives back inputs whose later reads see
  a value the step writes, so a step whose rows build on each other (Set)
  sees its own earlier rows. That is the step's scratch, and a step may
  return it as its result (`{:ok, inputs}` or `{:ok, inputs, summary}`):
  its writes are then the ones `with_write/3` made, in order, and the
  runner takes the scratch's view as the exchange after the step instead
  of writing them again (`Plugin.CallAdapter`). A step that returns
  `{:ok, writes}` instead has the runner write those, and the scratch is
  thrown away.

  The runner trusts the scratch's view, so the scratch holds variables to
  the tenant's size cap itself: the host puts the cap in the view
  (`limits`), and `with_write/3` refuses a variable above it as the
  runner's own write does. Over a view that carries no cap (a plugin's own
  tests, a step that reads nothing and gets no view) the scratch holds no
  variable to a size, and the runner, which then writes the step's writes
  itself, does. The type is opaque: a plugin reads and writes its inputs
  through these functions only, never by changing the struct, since the
  runner adopts the view without checking it again.

  `resolve/2` takes the template's settings path (`at`), not its text: the
  signature holds the text and its `secrecy`, and a `:plain` template
  refuses a secret reference (`Plugin.Template`'s `allow_secret?: false`).
  An `at` the signature does not hold raises, in every mode: nothing
  resolves that the signature has not declared, so a secret cannot reach a
  template that was never marked.

  `check_writes/2` is the boundary for what `call/3` returns, run on every
  result in every mode (`Plugin.CallAdapter`): each write's kind must be
  one the signature writes, and its location a real one (a part entry,
  `%{in: :vars, name: :any}`, is a declaration, never a target). The
  recording's secret masking relies on the parts a step declares, so a
  write outside them fails the step.

  In strict mode (`config :alternera_plugin_sdk, :strict_inputs, true`, which
  the proxy's test suite sets) a read, a scratch write or a returned write
  the signature does not declare by its exact location (or within a part
  entry of its kind) raises: a plugin's own tests then show a signature that
  under-declares; a `reads_any` step's other reads go through, but not a
  body it neither names nor was handed as its phase's own. Outside it the exact check costs nothing, but a
  body is another matter in every mode: the host's view carries only the
  bodies the signature reads or writes, besides the phase's own
  (`Signature.bodies/1`, `Location.only_bodies/2`), so reading another
  finds nothing.
  """

  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugin.JsonDoc
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Signature
  alias AlterneraProxy.Plugin.Template

  # A `${…}` reference or a tenant variable (`{{NAME}}`, `{{secret.NAME}}`).
  @reference ~r/\$\{[^}]*\}|\{\{(?:secret\.)?[A-Z0-9_]+\}\}/
  @whole_reference ~r/\A(?:\$\{[^}]*\}|\{\{(?:secret\.)?[A-Z0-9_]+\}\})\z/

  # Above any real limit, for a view that carries none: the runner then
  # writes the step's writes itself, under the tenant's.
  @unchecked 1_152_921_504_606_846_976

  @enforce_keys [:view, :signature, :strict?]
  # `log`: each scratch write, newest first, as `{location, value,
  # view_before}`; `viewed?`: whether the host gave a view, without which
  # the scratch is not the exchange and is never adopted.
  defstruct [:view, :signature, :strict?, log: [], viewed?: false]

  @opaque t :: %__MODULE__{
            view: map(),
            signature: Signature.t(),
            strict?: boolean(),
            log: [{Location.t(), term(), map()}],
            viewed?: boolean()
          }

  @doc """
  Inputs over `view` (nil reads as an empty exchange). A view's `limits`
  (the tenant's variable cap, which the host puts there) hold the
  scratch's variables to it; without them the scratch holds none.
  """
  @spec new(map() | nil, Signature.t()) :: t()
  def new(view, %Signature{} = signature) do
    %__MODULE__{
      view: limited(view),
      signature: signature,
      strict?: strict?(),
      viewed?: view != nil
    }
  end

  defp limited(%{limits: %{var_bytes: _}} = view), do: view

  defp limited(view),
    do: Map.put(view || Location.empty_view(), :limits, %{var_bytes: @unchecked})

  @doc false
  # What a step that returned its inputs wrote: `{:adopt, view, log}` when
  # the host gave it a view, which the runner then takes as the exchange
  # after the step (the log, oldest first, is what it checks and records),
  # or `{:writes, writes}` for the runner to write.
  @spec scratch(t()) :: {:adopt, map(), [{Location.t(), term(), map()}]} | {:writes, list()}
  def scratch(%__MODULE__{viewed?: true, view: view, log: log}),
    do: {:adopt, view, Enum.reverse(log)}

  def scratch(%__MODULE__{log: log}),
    do:
      {:writes,
       log |> Enum.reverse() |> Enum.map(fn {location, value, _before} -> {location, value} end)}

  @doc false
  # Whether strict mode is on (`config :alternera_plugin_sdk, :strict_inputs`).
  def strict?, do: Application.get_env(:alternera_plugin_sdk, :strict_inputs, false) == true

  @doc "Reads `location` (`Location.read/2`)."
  @spec read(t(), Location.t()) ::
          {:ok, term()}
          | :missing
          | {:error, String.t() | {:claim_refused, :busy | :size, String.t()}}
  def read(%__MODULE__{} = inputs, location) do
    declared!(inputs, :reads, location)
    Location.read(location, inputs.view)
  end

  @doc """
  `fun` on the whole body at `location` as text, the read and `fun`
  claimed and bounded for a body the runner handed unread
  (`Location.with_text/3`): what a step that reads its body through its
  document (`json_doc:`) does where it needs the text after all.
  """
  @spec with_text(t(), Location.t(), (binary() -> result)) ::
          {:ok, result} | :missing | {:error, Location.held_error()}
        when result: term()
  def with_text(%__MODULE__{} = inputs, %{in: kind, path: nil} = location, fun)
      when kind in [:request_body, :response_body] do
    declared!(inputs, :reads, location)
    Location.with_text(location, inputs.view, fun)
  end

  @doc """
  `fun` run as work on `bytes` of the body at `location` that the runner
  does not account for, claimed and heap-bounded (`Location.held/4`): a
  `json_doc:` step's output built from a body it was handed unread.
  """
  @spec held(t(), Location.t(), non_neg_integer(), (-> result)) ::
          {:ok, result} | {:error, Location.held_error()}
        when result: term()
  def held(%__MODULE__{view: view}, %{in: kind, path: nil}, bytes, fun)
      when kind in [:request_body, :response_body],
      do: Location.held(bytes, kind, view, fun)

  @doc """
  The JSON document the view keeps for `value`, read from the whole body
  at `location`, its text in memory, or the verdict that the body is not
  JSON (`Location.kept_doc/3`); nil for any other location, or when the
  view keeps neither for these bytes. A step that edits the body through
  `JsonDoc` starts from it instead of scanning the body again, and notes
  what it leaves (`note_doc/3`).
  """
  @spec kept_doc(t(), Location.t(), term()) :: JsonDoc.verdict() | nil
  def kept_doc(%__MODULE__{view: view}, %{in: kind, path: nil}, value)
      when kind in [:request_body, :response_body] and is_binary(value),
      do: Location.kept_doc(view, kind, value)

  def kept_doc(%__MODULE__{}, _location, _value), do: nil

  @doc """
  Notes `doc` (or a not-JSON verdict) as the document of the whole body at
  `location` (`Location.note_doc/3`), for the steps after this one to
  read through when the body the step leaves is the one it was built
  over. Ignored for any other location.
  """
  @spec note_doc(t(), Location.t(), JsonDoc.verdict()) :: :ok
  def note_doc(%__MODULE__{view: view}, %{in: kind, path: nil}, doc)
      when kind in [:request_body, :response_body],
      do: Location.note_doc(view, kind, doc)

  def note_doc(%__MODULE__{}, _location, _doc), do: :ok

  @doc """
  The exchange's view as a whole, for a step whose signature `reads_any`
  (`Plugin.Signature`): a script whose text reaches the exchange as
  tables. Raises `ArgumentError` for any other step, in every mode: a step
  that names its reads reads them with `read/2`.
  """
  @spec view(t()) :: map()
  def view(%__MODULE__{signature: %Signature{reads_any: true}, view: view}),
    do: Map.drop(view, [:limits, :json_docs, :json_index])

  def view(%__MODULE__{}),
    do:
      raise(
        ArgumentError,
        "Inputs.view/1: only a step whose signature reads_any reads the whole exchange"
      )

  @doc """
  Resolves the template the step's settings hold at `at` (`["values", 0,
  "value"]`, as `Plugin.Signature` records it) against the exchange
  (`Template.resolve/3`), refusing a secret reference when the template is
  `:plain`. Raises `ArgumentError` for an `at` that holds no template.
  """
  @spec resolve(t(), [String.t() | non_neg_integer()]) :: String.t()
  def resolve(%__MODULE__{signature: signature} = inputs, at) when is_list(at) do
    case Enum.find(signature.templates, &(&1.at == at)) do
      %{text: text, secrecy: secrecy} ->
        Template.resolve(text, inputs.view, allow_secret?: secrecy != :plain)

      nil ->
        raise ArgumentError,
              "Inputs.resolve/2: the settings hold no template at #{inspect(at)} " <>
                "in the step's signature"
    end
  end

  @doc """
  The template at `at`, as `resolve/2` finds it, with each reference
  resolved on its own: a list of `{:text, text}` for the text around them
  and `{:reference, reference, value}` for each `${…}` and tenant variable
  (`{{NAME}}`, `{{secret.NAME}}`), in order. A step that writes the values
  into something with a grammar of its own encodes each one (Request's URL,
  whose values are percent-encoded so they stay data). Joining the texts
  and values gives what `resolve/2` gives when no value holds a reference
  of its own.
  """
  @spec resolve_each(t(), [String.t() | non_neg_integer()]) ::
          [{:text, String.t()} | {:reference, String.t(), String.t()}]
  def resolve_each(%__MODULE__{signature: signature} = inputs, at) when is_list(at) do
    case Enum.find(signature.templates, &(&1.at == at)) do
      %{text: text, secrecy: secrecy} ->
        @reference
        |> Regex.split(text, include_captures: true, trim: true)
        |> Enum.map(fn part ->
          if Regex.match?(@whole_reference, part),
            do:
              {:reference, part,
               Template.resolve(part, inputs.view, allow_secret?: secrecy != :plain)},
            else: {:text, part}
        end)

      nil ->
        raise ArgumentError,
              "Inputs.resolve_each/2: the settings hold no template at #{inspect(at)} " <>
                "in the step's signature"
    end
  end

  @doc """
  Inputs whose reads see `value` at `location`, the write logged as one of
  the step's (`scratch/1`); `{:error, reason}` when the view refuses the
  write, which is not logged. A `nil` value writes nothing and is not
  logged, as the runner skips a returned `{location, nil}` write.
  """
  @spec with_write(t(), Location.t(), term()) :: {:ok, t()} | {:error, term()}
  def with_write(_inputs, %{in: kind, name: :any}, _value),
    do: {:error, "#{kind} with name :any is a declaration, not a place to write"}

  def with_write(%__MODULE__{} = inputs, location, nil) do
    declared!(inputs, :writes, location)
    {:ok, inputs}
  end

  def with_write(%__MODULE__{} = inputs, location, value) do
    declared!(inputs, :writes, location)

    case Location.write(location, value, inputs.view) do
      {:ok, view} ->
        {:ok, %{inputs | view: view, log: [{location, value, inputs.view} | inputs.log]}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  The JSON document of the whole body at `location`, read as the step
  reads that body (the signature must read it): the one the steps before
  kept, or one built for it, over the body's file for a body held in one,
  never read whole (`Location.doc_to_edit/3`). `{:error, reason}` when the
  body is not there, is empty or is not JSON.
  """
  @spec json_doc(t(), Location.t()) :: {:ok, JsonDoc.t()} | {:error, String.t()}
  def json_doc(%__MODULE__{view: view} = inputs, %{in: kind, path: nil} = location)
      when kind in [:request_body, :response_body] do
    declared!(inputs, :reads, location)

    with {:ok, body} <- held_body(view, kind),
         :ok <- not_empty(body),
         do: Location.doc_to_edit(view, kind, body)
  end

  @doc """
  Edits the whole body at `location` through its JSON document, as a
  write of it (the signature must write it): `fun` gets the document
  (`Location.doc_to_edit/3`: the one the steps before kept, one over the
  body's file for a body held in one, never read whole) and answers
  `{doc, acc}`, the document it leaves and anything of its own. A
  document other than the one it got goes in the scratch as the body
  (`Location.edited/3`), logged as a write; the same one writes nothing.
  `{:ok, inputs, acc}`, or `{:error, reason}` when the body is not there,
  is empty or is not JSON, the inputs as they were. (A path write of
  `Location.write/3` takes an empty body as `{}`; an edit of the whole
  body does not.)
  """
  @spec edit_json(t(), Location.t(), (JsonDoc.t() -> {JsonDoc.t(), acc})) ::
          {:ok, t(), acc} | {:error, String.t()}
        when acc: term()
  def edit_json(%__MODULE__{view: view} = inputs, %{in: kind, path: nil} = location, fun)
      when kind in [:request_body, :response_body] do
    declared!(inputs, :writes, location)

    with {:ok, body} <- held_body(view, kind),
         :ok <- not_empty(body),
         {:ok, doc} <- Location.doc_to_edit(view, kind, body) do
      case fun.(doc) do
        {^doc, acc} ->
          {:ok, inputs, acc}

        {%JsonDoc{} = edited, acc} ->
          view = Location.edited(view, kind, edited)
          value = Map.fetch!(view, kind)
          {:ok, %{inputs | view: view, log: [{location, value, inputs.view} | inputs.log]}, acc}
      end
    end
  end

  defp not_empty(body) when body in ["", {:inline, ""}], do: {:error, "the body is not JSON"}
  defp not_empty({:file, _path, 0}), do: {:error, "the body is not JSON"}
  defp not_empty(_body), do: :ok

  defp held_body(view, kind) do
    case Map.get(view, kind) do
      nil -> {:error, "the #{kind |> to_string() |> String.replace("_", " ")} is not held"}
      body -> {:ok, body}
    end
  end

  @doc """
  Checks the writes a step returned against its signature, in every mode:
  `:ok`, or `{:error, message}` for a list that is not `{location, value}`
  pairs, a location that is not one (a part entry), or a write of a kind the
  signature does not write. Strict mode raises besides for a location the
  signature does not declare exactly or within a part entry.
  """
  @spec check_writes(t() | Signature.t(), term()) :: :ok | {:error, String.t()}
  def check_writes(%__MODULE__{signature: signature} = inputs, writes) do
    with :ok <- check_writes(signature, writes) do
      Enum.each(writes, fn {location, _value} -> declared!(inputs, :writes, location) end)
    end
  end

  def check_writes(%Signature{} = signature, writes) when is_list(writes) do
    kinds = for %{location: %{in: kind}} <- signature.writes, uniq: true, do: kind

    Enum.reduce_while(writes, :ok, fn write, :ok ->
      case write_error(write, kinds) do
        nil -> {:cont, :ok}
        message -> {:halt, {:error, message}}
      end
    end)
  end

  def check_writes(%Signature{}, writes),
    do: {:error, "writes are a list of {location, value} pairs, not #{CallAdapter.shape(writes)}"}

  defp write_error({%{in: kind, name: :any}, _value}, _kinds) when is_atom(kind),
    do: "a write names its place: #{kind} with name :any is a declaration, not a target"

  defp write_error({%{in: kind} = location, _value}, kinds) when is_atom(kind) do
    if kind in kinds,
      do: nil,
      else:
        "the step's signature writes no #{kind}, but it returned a write to the #{describe(location)}"
  end

  # The shape only, never the value: a value may hold a secret, and the
  # message is logged and recorded as the step's error.
  defp write_error(other, _kinds),
    do: "a write is a {location, value} pair, not #{CallAdapter.shape(other)}"

  defp describe(location) do
    Location.describe(location)
  rescue
    _error in [FunctionClauseError, KeyError] -> CallAdapter.shape(location)
  end

  defp declared!(%__MODULE__{strict?: false}, _kind, _location), do: :ok

  # A `reads_any` step reads anything of the exchange but a body it does
  # not name: the host hands it only those and its phase's own
  # (`Location.only_bodies/2`), so a body neither named nor in the view is
  # one the signature under-declares.
  defp declared!(
         %__MODULE__{signature: %Signature{reads_any: true} = signature} = inputs,
         :reads,
         location
       ) do
    case Location.body(location) do
      nil ->
        :ok

      body ->
        unless body in Signature.bodies(signature) or Map.get(inputs.view, body) != nil do
          raise ArgumentError,
                "Inputs: the #{describe(location)} is not in the step's signature (reads): " <>
                  "a reads_any step names each body it reads"
        end

        :ok
    end
  end

  defp declared!(%__MODULE__{signature: signature}, kind, location) do
    unless Enum.any?(Map.fetch!(signature, kind), &covers?(&1.location, location)) do
      raise ArgumentError,
            "Inputs: the #{describe(location)} is not in the step's signature (#{kind})"
    end

    :ok
  end

  # A part entry (`name: :any`) covers every location of its kind; a header
  # location is the same with or without its lower-case name
  # (`Location.same?/2`).
  defp covers?(%{in: kind, name: :any}, %{in: kind}), do: true
  defp covers?(declared, location), do: Location.same?(declared, location)
end
