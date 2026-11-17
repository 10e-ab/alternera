defmodule AlterneraProxy.Plugins.Fail do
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

  use AlterneraProxy.Plugin,
    id: "fail",
    docs: "fail/docs/user.md",
    name: "Fail",
    description:
      "Raises an error of a chosen type, with a message and optionally a status, for a try's catch or On error to handle.",
    feature: nil,
    any_phase: true,
    exchange: true

  @behaviour AlterneraProxy.Plugin.Provisional.Analysis

  # It answers with the error: in an Implementation of own steps, the response.
  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def produces_response?(_settings), do: true

  # Its answer is an error, which `raises/1` names with its status.
  @impl AlterneraProxy.Plugin
  def responses(_settings), do: []

  alias AlterneraProxy.Plugin.Error
  alias AlterneraProxy.Plugin.Inputs

  @keys ~w(type message status error_target)
  @max_message_bytes 2_000
  @max_target_bytes 256

  @impl true
  def init(settings) when is_map(settings) do
    with :ok <- known_keys(settings),
         {:ok, type} <- type(Map.get(settings, "type")),
         {:ok, message} <- message(Map.get(settings, "message")),
         {:ok, status} <- status(Map.get(settings, "status")),
         {:ok, target} <- error_target(Map.get(settings, "error_target")) do
      {:ok, %{type: type, message: message, status: status, target: target}}
    else
      {:error, message} -> {:error, [message]}
    end
  end

  def init(_settings), do: {:error, ["Fail settings must be an object"]}

  defp known_keys(settings) do
    case Enum.map(Map.keys(settings), &to_string/1) -- @keys do
      [] -> :ok
      unknown -> {:error, "unknown Fail setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp type(nil), do: {:ok, "failed"}
  defp type(""), do: {:ok, "failed"}

  defp type(type) when is_binary(type) do
    type = String.trim(type)

    if Error.valid_type?(type),
      do: {:ok, type},
      else:
        {:error,
         "type #{inspect(type)} must be lowercase letters, digits, - and _, starting with a letter or digit (at most 64)"}
  end

  defp type(other), do: {:error, "type #{inspect(other)} is not text"}

  defp message(nil), do: {:ok, "failed on purpose"}

  defp message(message) when is_binary(message) and byte_size(message) <= @max_message_bytes,
    do: {:ok, {:template, message}}

  defp message(message) when is_binary(message),
    do: {:error, "the message is over #{@max_message_bytes} bytes"}

  defp message(_other), do: {:error, "the message must be text"}

  defp error_target(nil), do: {:ok, nil}
  defp error_target(""), do: {:ok, nil}

  defp error_target(target) when is_binary(target) and byte_size(target) <= @max_target_bytes,
    do: {:ok, target}

  defp error_target(target) when is_binary(target),
    do: {:error, "the error target is over #{@max_target_bytes} bytes"}

  defp error_target(_other), do: {:error, "the error target must be text"}

  defp status(nil), do: {:ok, nil}
  defp status(""), do: {:ok, nil}
  defp status(status) when is_integer(status) and status in 100..599, do: {:ok, status}

  defp status(status) when is_binary(status) do
    case Integer.parse(String.trim(status)) do
      {number, ""} -> status(number)
      _ -> {:error, "status #{inspect(status)} is not a number"}
    end
  end

  defp status(status), do: {:error, "status #{inspect(status)} is not in 100..599"}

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
    case type(Map.get(settings, "type")) do
      {:ok, type} -> [type]
      {:error, _message} -> []
    end
  end

  def raises(_settings), do: ["failed"]
end
