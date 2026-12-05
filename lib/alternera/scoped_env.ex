defmodule Alternera.ScopedEnv do
  @moduledoc """
  `Application.get_env(:alternera, key)` that a test can override for its
  own process tree.

  A test that `Application.put_env/3`s a key changes it for every test running
  at the same time, so it has to be `async: false`, and ExUnit runs those one
  at a time after all async modules have finished. Code reading a key through
  `get/2` instead lets such a test call `put_test_override/2`, which lives in
  the test process's dictionary: the test process and every process listing
  it in `$callers` (Tasks, LiveView processes, inline Oban jobs run by
  `perform_job`) see the override, and nothing else does. It dies with the
  test process, so no teardown is needed.

  Compile-time gated by `config :alternera, :scoped_env_test_overrides,
  true` (config/test.exs). Everywhere else `get/2` compiles to a plain
  `Application.get_env/3` and `put_test_override/2` raises. An override
  cannot be `:undefined`: a caller is asked for the one key
  (`Process.info(pid, {:dictionary, key})`), which reads `:undefined` when
  the key is absent.

  `Licensing.put_test_override/2` is the same mechanism for `:features` and
  `:pro`, which `Licensing` reads itself.

  ## Processes a test did not start

  `$callers` reaches a process only when whatever started it passes the chain
  on, as `Task` does. The proxy's long-lived upstream processes — the H1
  pool, the H2 acquire coordinator and connection holder, the H1→H2
  translator — are started by supervisors or a bare `spawn`, so without help
  neither an override nor a test's SQL sandbox connection reaches them, and
  the tests that drive them had to run `async: false` against a shared
  sandbox. `caller_chain/0`, `callers_of/1` and `adopt_callers/1` let those
  processes take on the chain of the process they are working for: at start
  from the process that asked for them, and again at each checkout or stream
  open, because a pool or holder outlives the request that created it. All
  three compile to no-ops outside the test build.
  """

  @test_overrides Application.compile_env(:alternera, :scoped_env_test_overrides, false)

  if @test_overrides do
    @doc "The value of `key`, overridden for the calling process tree if a test set one."
    @spec get(atom(), term()) :: term()
    def get(key, default \\ nil) when is_atom(key) do
      pdict_key = {__MODULE__, key}

      case Process.get(pdict_key, :__no_override__) do
        :__no_override__ ->
          case caller_override(pdict_key, Process.get(:"$callers", [])) do
            {:ok, value} -> value
            nil -> Application.get_env(:alternera, key, default)
          end

        value ->
          value
      end
    end

    @doc """
    Test-only. Overrides `key` for the calling process and every process that
    lists it in `$callers`.
    """
    @spec put_test_override(atom(), term()) :: :ok
    def put_test_override(key, value) when is_atom(key) do
      Process.put({__MODULE__, key}, value)
      :ok
    end

    @doc "The calling process's `$callers` chain, itself first."
    @spec caller_chain() :: [pid()]
    def caller_chain, do: [self() | Process.get(:"$callers", [])]

    @doc "`pid`'s `$callers` chain, `pid` first; `[]` if it has exited."
    @spec callers_of(pid()) :: [pid()]
    def callers_of(pid) when is_pid(pid) do
      case Process.info(pid, {:dictionary, :"$callers"}) do
        {_, callers} when is_list(callers) -> [pid | callers]
        {_, :undefined} -> [pid]
        nil -> []
      end
    end

    @doc """
    Makes `chain` the calling process's `$callers`. An empty chain leaves the
    current one alone.
    """
    @spec adopt_callers([pid()]) :: :ok
    def adopt_callers([]), do: :ok

    def adopt_callers(chain) when is_list(chain) do
      Process.put(:"$callers", chain)
      :ok
    end

    defp caller_override(_key, []), do: nil

    defp caller_override(key, [pid | rest]) do
      # Asks for the one key: `Process.info(pid, :dictionary)` copies the
      # whole dictionary, and this runs on every read, in every test. An
      # absent key reads `:undefined`, so an override cannot be that atom.
      case Process.info(pid, {:dictionary, key}) do
        {_, value} when value != :undefined -> {:ok, value}
        _ -> caller_override(key, rest)
      end
    end
  else
    @doc "The value of `key` in the `:alternera` application env."
    @spec get(atom(), term()) :: term()
    def get(key, default \\ nil) when is_atom(key),
      do: Application.get_env(:alternera, key, default)

    @spec put_test_override(atom(), term()) :: no_return()
    def put_test_override(_key, _value) do
      raise "ScopedEnv test overrides are only available when :scoped_env_test_overrides is set"
    end

    @spec caller_chain() :: []
    def caller_chain, do: []

    @spec callers_of(pid()) :: []
    def callers_of(_pid), do: []

    @spec adopt_callers([pid()]) :: :ok
    def adopt_callers(_chain), do: :ok
  end
end
