defmodule Alternera.Proxy.SealedTerm do
  @moduledoc """
  A term encrypted with the installation's key (`Alternera.Vault`), for what
  goes to another node or to a file while the database is away: the connection
  between nodes may not be encrypted, and a disk may be read by others.
  """

  require Logger

  alias Alternera.Proxy.RecordingSpool
  alias Alternera.Vault

  @spec seal(term()) :: binary()
  def seal(term), do: term |> :erlang.term_to_binary() |> Vault.encrypt!()

  @doc "What `seal/1` was given. Creates no atom and no function."
  @spec unseal(binary()) :: {:ok, term()} | {:error, term()}
  def unseal(sealed) do
    with {:ok, binary} <- Vault.safe_decrypt(sealed),
         do: {:ok, Plug.Crypto.non_executable_binary_to_term(binary, [:safe])}
  rescue
    error -> {:error, Exception.message(error)}
  end

  @directory "offline"

  @doc "The directory of these files, beside those of the nodes' recordings."
  @spec directory() :: String.t()
  def directory, do: @directory

  @doc "The path of this node's file `name`, kept with the recordings on disk."
  @spec path(String.t(), String.t()) :: Path.t()
  def path(instance_id, name) do
    instance = String.replace(instance_id, ~r/[^A-Za-z0-9_@-]/, "_")
    Path.join([RecordingSpool.root_dir(), @directory, instance <> "." <> name])
  end

  @doc """
  Writes `term` to `path`, or removes the file when it is nil. It is written
  beside it and renamed, so that a stop half-way leaves the old one. A failure
  is logged as of `what`.
  """
  @spec save(Path.t(), term() | nil, String.t()) :: :ok | {:error, File.posix()}
  def save(path, term, what) do
    with {:error, reason} <- write(path, term) do
      Logger.error("Could not save #{what} in #{path}: #{inspect(reason)}")
      {:error, reason}
    end
  end

  defp write(path, nil) do
    with {:error, :enoent} <- File.rm(path), do: :ok
  end

  defp write(path, term) do
    new = path <> ".new"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(new, seal(term), [:sync]),
         :ok <- File.chmod(new, 0o600),
         do: File.rename(new, path)
  end

  @doc "What `save/3` wrote, or nil when there is no file or it cannot be read, which is logged."
  @spec read(Path.t(), String.t()) :: term() | nil
  def read(path, what) do
    with {:ok, sealed} <- File.read(path),
         {:ok, term} <- unseal(sealed) do
      term
    else
      {:error, :enoent} ->
        nil

      {:error, reason} ->
        Logger.error("Could not read #{what} in #{path}: #{inspect(reason)}")
        nil
    end
  end
end
