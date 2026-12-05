defmodule Alternera.Test.MemoHashProvider do
  @moduledoc """
  The test suite's password hash provider for `Alternera.Accounts.User`
  (`config :alternera, :user_hash_provider`): bcrypt, as in production, but
  each distinct password is hashed once per BEAM and the hash reused.

  Nearly every test registers a user with the same password, and a bcrypt
  hash costs about 0.75 ms of CPU even at the lowest cost: 1.8% of a test
  partition's CPU went to hashing "password123" again. Checking a password
  still runs bcrypt against the stored hash, so a wrong password is refused
  as before; only the salt is shared between users with one password.
  """

  @behaviour AshAuthentication.HashProvider

  @table __MODULE__

  @doc "Creates the table of hashes; the test helper calls it once."
  @spec start() :: :ok
  def start do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    :ok
  end

  @impl true
  def hash(input) when is_binary(input) do
    # Outside a test run (a seed run in the test environment) there is no
    # table and every hash is new.
    case :ets.whereis(@table) != :undefined and :ets.lookup(@table, input) do
      false ->
        {:ok, Bcrypt.hash_pwd_salt(input)}

      [{_, hashed}] ->
        {:ok, hashed}

      [] ->
        hashed = Bcrypt.hash_pwd_salt(input)
        # Two tests hashing one password at once both insert; either hash
        # checks against the password.
        :ets.insert(@table, {input, hashed})
        {:ok, hashed}
    end
  end

  def hash(_input), do: :error

  @impl true
  defdelegate valid?(input, hash), to: AshAuthentication.BcryptProvider

  @impl true
  defdelegate simulate(), to: AshAuthentication.BcryptProvider
end
