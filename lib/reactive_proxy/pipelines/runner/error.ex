defmodule ReactiveProxy.Pipelines.Runner.Error do
  @moduledoc """
  An error raised while a pipeline's steps run, or an upstream failure
  handed to a pipeline's On error section.

    * `type` — a slug naming what went wrong. The runner's own types are
      `timeout`, `deadline`, `script_error`, `crashed` (a step raised,
      threw or exited), `invalid_result` (a step returned a shape the
      plugin contract does not allow), `write_refused`, `not_found`,
      `depth_exceeded` and `failed` (the Fail plugin's default); upstream
      failures are `connection`, `tls`, `timeout` and `unavailable`. A
      step may raise a type of its own (`{:error, type, message}`), so a
      pipeline can define its own vocabulary: any slug is a type.
    * `message` — what a person reads; never a body.
    * `step_id` — the step that failed, nil for an upstream failure.
    * `pipeline_id` — the pipeline the step belongs to.
    * `attempt` — 1 for a step's first (and in phase 1 only) attempt.
    * `status` — the status the error asks the answer to have (set by a
      Fail step, or the status the proxy itself would have answered an
      upstream failure with), or nil.

  Errors travel as plain data, so a compiled module and the recording can
  carry them.
  """

  @enforce_keys [:type, :message]
  defstruct type: nil,
            message: nil,
            step_id: nil,
            pipeline_id: nil,
            attempt: 1,
            status: nil

  @type t :: %__MODULE__{
          type: String.t(),
          message: String.t(),
          step_id: String.t() | nil,
          pipeline_id: String.t() | nil,
          attempt: pos_integer(),
          status: 100..599 | nil
        }

  @type_pattern ~r/^[a-z0-9][a-z0-9_-]{0,63}$/

  @doc "Builds an error; `type` may be an atom or a string."
  @spec new(atom() | String.t(), String.t(), keyword()) :: t()
  def new(type, message, opts \\ []) do
    %__MODULE__{
      type: to_type(type),
      message: to_string(message),
      step_id: Keyword.get(opts, :step_id),
      pipeline_id: Keyword.get(opts, :pipeline_id),
      attempt: Keyword.get(opts, :attempt, 1),
      status: Keyword.get(opts, :status)
    }
  end

  @doc """
  Whether `type` is a valid error type: a slug of lowercase letters,
  digits, `-` and `_`, starting with a letter or digit, at most 64
  characters.
  """
  @spec valid_type?(term()) :: boolean()
  def valid_type?(type) when is_binary(type), do: Regex.match?(@type_pattern, type)
  def valid_type?(_type), do: false

  @doc """
  The error as the `error` location and Lua see it: string keys, the
  values as they are.
  """
  @spec to_map(t()) :: %{String.t() => term()}
  def to_map(%__MODULE__{} = error) do
    %{
      "type" => error.type,
      "message" => error.message,
      "step_id" => error.step_id,
      "pipeline_id" => error.pipeline_id,
      "attempt" => error.attempt,
      "status" => error.status
    }
  end

  @doc "The error as recorded on an execution summary (atom keys, nils dropped)."
  @spec summary(t()) :: map()
  def summary(%__MODULE__{} = error) do
    error
    |> Map.from_struct()
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp to_type(type) when is_atom(type), do: Atom.to_string(type)
  defp to_type(type) when is_binary(type), do: type
end
