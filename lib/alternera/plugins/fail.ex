defmodule Alternera.Plugins.Fail do
  @moduledoc """
  Raises an error on purpose: the step fails with a chosen type and
  message, and the pipeline's error handling takes it from there (the
  nearest `try` whose catch matches, else On error, else the exchange
  fails closed).

      %{"type" => "not_found", "message" => "no route for ${path}", "status" => 404}

  `type` is a slug (`Plugin.Error.valid_type?/1`), `failed` when
  left out; a pipeline may use its own vocabulary, and a catch matches any
  type. `message` is a template (`${var.<name>}`, `${error.<name>}`,
  `${path}`, …). `status` (100..599), when given, is the error's
  `error.status`, which On error can answer with (a Respond whose status
  is `${error.status}`). `error_target`, a template of at most 256 bytes,
  names what in the request the error is about (`q`, `${var.field}`): the
  error's `error.target` and the OData `target` of the answer the client
  gets when nothing answers it (`Pipelines.ErrorAnswer`). It resolves with
  plain variables only, like `message`, and an empty result is no target.

  It fails wherever the walk reaches it, in either phase of its section
  (`any_phase: true`). It is written as `call/3`: its schema's roles
  (`message` and `error_target` plain templates) give its
  `Plugin.Signature`, and it answers with the failure.
  """

  use Alternera.Plugin,
    id: "fail",
    docs: "fail/docs/user.md",
    name: "Fail",
    description:
      "Raises an error of a chosen type, with a message and optionally a status, for a try's catch or On error to handle.",
    any_phase: true,
    exchange: true,
    settings: :cast,
    inline: true

  @behaviour Alternera.Plugin.Provisional.Analysis

  # It answers with the error: in an Implementation of own steps, the response.
  @impl Alternera.Plugin.Provisional.Analysis
  def produces_response?(_settings), do: true

  # Its answer is an error, which `raises/1` names with its status.
  @impl Alternera.Plugin
  def responses(_settings), do: []

  alias Alternera.Plugin.Error
  alias Alternera.Plugin.Inputs

  @max_message_bytes 2_000
  @max_target_bytes 256
  # `Plugin.Error.valid_type?/1`'s slug, or empty for the default.
  @type_pattern "^(?:[a-z0-9][a-z0-9_-]{0,63})?$"

  @impl true
  # A stored message is a template even when empty, which the cast drops as
  # unset: whether there is one is the stored settings' (`raw`).
  def settings_opts(%{values: values, raw: raw}) do
    {:ok,
     %{
       type: type(values["type"]),
       message: message(values, raw),
       status: values["status"],
       target: values["error_target"]
     }}
  end

  defp message(values, %{"message" => ""}), do: {:template, Map.get(values, "message", "")}
  defp message(%{"message" => message}, _raw), do: {:template, message}
  defp message(_values, _raw), do: "failed on purpose"

  defp type(type) when type in [nil, ""], do: "failed"
  defp type(type), do: type

  # The message reaches the error, the logs and the client, and the target
  # the error answer: plain variables only, never a secret (`secrecy:
  # :plain`). On purpose: the error answer passes the message and status on
  # (`Pipelines.ErrorAnswer`).
  @impl true
  def call(inputs, opts, _context) do
    message = resolved(inputs, opts.message, ["message"])
    target = if opts.target, do: Inputs.resolve(inputs, ["error_target"])

    extra =
      %{target: target, on_purpose: true}
      |> then(&if(opts.status, do: Map.put(&1, :status, opts.status), else: &1))

    {:error, opts.type, message, extra}
  end

  # A message the settings hold is a template; the default is not.
  defp resolved(inputs, {:template, _text}, at), do: Inputs.resolve(inputs, at)
  defp resolved(_inputs, text, _at) when is_binary(text), do: text

  @impl true
  def editor, do: {:builtin, :fail}

  @impl true
  def settings_schema do
    [
      %{
        key: "type",
        configurable: false,
        type: :string,
        required: false,
        trim: true,
        pattern: @type_pattern,
        description:
          "The error type, a slug (lowercase letters, digits, `-` and `_`); `failed` when left out. A catch matches it in its error types."
      },
      %{
        key: "message",
        type: :string,
        role: :template,
        secrecy: :plain,
        template_label: "message",
        required: false,
        max_length: @max_message_bytes,
        description:
          "The error message, a template (`${var.<name>}`, `${var.<name>.<path>}`, `${error.<name>}`, `${path}`, a plain tenant variable `{{NAME}}`; never a secret), at most #{@max_message_bytes} bytes."
      },
      %{
        key: "status",
        type: :integer,
        required: false,
        range: {100, 599},
        description:
          "The status the error asks an answer to have: `error.status` in a catch or On error, and the status the client gets when nothing answers."
      },
      %{
        key: "error_target",
        type: :string,
        role: :template,
        secrecy: :plain,
        template_label: "error target",
        required: false,
        max_length: @max_target_bytes,
        description:
          "What in the request the error is about, a template (`q`, `${var.field}`; never a secret), at most #{@max_target_bytes} bytes: `error.target`, and the `target` of the error answer the client gets when nothing answers. Empty is none."
      }
    ]
  end

  @impl true
  def describe(settings) when is_map(settings) do
    type = Map.get(settings, "type") || "failed"

    case Map.get(settings, "status") do
      nil -> "Fails with #{type}"
      status -> "Fails with #{type} (#{status})"
    end
  end

  def describe(_settings), do: "Fails"

  @impl true
  def raises(settings) when is_map(settings) do
    case Map.get(settings, "type") do
      type when type in [nil, ""] ->
        ["failed"]

      type when is_binary(type) ->
        if Error.valid_type?(String.trim(type)),
          do: [String.trim(type)],
          else: []

      _other ->
        []
    end
  end

  def raises(_settings), do: ["failed"]
end
