defmodule Mix.Tasks.Test.Changed.Worker do
  @moduledoc false
  # One partition of a `mix test.changed` run split by
  # `Mix.Tasks.Test.Changed.Partitions`: runs `mix test` on the files listed
  # in FILES_FILE under the reference tracer and writes what each file
  # referenced, and how long each took, to RECORD_FILE, for the parent to merge into the store.
  #
  #     mix test.changed.worker FILES_FILE RECORD_FILE [mix test args...]

  use Boundary, classify_to: AlterneraWeb

  use Mix.Task

  alias Mix.Tasks.Test.Changed

  @impl Mix.Task
  def run([files_file, record_file | passthrough]) do
    files = files_file |> File.read!() |> String.split("\n", trim: true)
    # {references, times}
    File.write!(record_file, :erlang.term_to_binary(Changed.record_run(files, passthrough)))
  end
end
