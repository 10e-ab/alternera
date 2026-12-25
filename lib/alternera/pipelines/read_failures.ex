defmodule Alternera.Pipelines.ReadFailures do
  @moduledoc """
  Whether a tenant's pipeline list was prepared on a read that failed.

  Preparing a list reads what its steps name: API definitions, their
  releases and examples, registry schemas. A step whose read fails is
  prepared as unavailable, exactly like one that names a definition that
  does not exist, and a list kept that way failed every request through
  the step until the next save, long after the database was back. The
  engine does not keep such a list (`Pipelines.Engine`): it answers as it
  does when the list itself cannot be read, and reads again.

  The reads are many calls below the preparation, and each returns a
  message or a bare `:error` that says nothing about why. So the read
  that fails says so here (`note/2`, in the branch that holds the
  database's error, never in one for a row that is not there), and the
  engine asks whether any did (`watch/1`).

  The note is kept in the process dictionary for the length of `watch/1`:
  the preparation and its reads run in the process that calls it, and the
  failure is context of that one call, not state anything else reads.
  `note/2` outside a `watch/1` does nothing, so the same reads from an
  editor, a preview or a tool are as they were.
  """

  @key {__MODULE__, :failures}

  @doc """
  `fun`'s result, and what the reads `fun` made noted as failed (`[]` for
  none), oldest first.
  """
  @spec watch((-> result)) :: {result, [String.t()]} when result: term()
  def watch(fun) when is_function(fun, 0) do
    outer = Process.put(@key, [])

    try do
      result = fun.()
      {result, Enum.reverse(Process.get(@key, []))}
    after
      case outer do
        nil -> Process.delete(@key)
        failures -> Process.put(@key, failures)
      end
    end
  end

  @doc """
  Says that a read failed with `error`, for the `watch/1` this process is
  in, if any. `what` names it for the log (the caller has logged the error
  itself).

  An `Ash.Error.Invalid` or `Ash.Error.Forbidden` is not noted: the read
  was refused for what it asked (a tenant id that is no UUID) or for who
  asked, and asked again it is refused again. Only a read that may succeed
  next time keeps a list from being kept.
  """
  @spec note(String.t(), term()) :: :ok
  def note(what, error) when is_binary(what) do
    case {error, Process.get(@key)} do
      {%Ash.Error.Invalid{}, _failures} -> :ok
      {%Ash.Error.Forbidden{}, _failures} -> :ok
      {_error, nil} -> :ok
      {_error, failures} -> Process.put(@key, [what | failures])
    end

    :ok
  end
end
