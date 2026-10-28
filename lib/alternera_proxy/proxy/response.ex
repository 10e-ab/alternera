defmodule AlterneraProxy.Proxy.Response do
  @moduledoc """
  HTTP response struct for proxy operations.

  A lightweight replacement for Req.Response to eliminate the Req dependency
  from the proxy hot path.
  """

  defstruct [:status, :headers, :body, :trailers, :private]

  @type t :: %__MODULE__{
          status: non_neg_integer() | nil,
          headers: %{String.t() => [String.t()]},
          body: binary() | nil,
          trailers: [{String.t(), String.t()}] | nil,
          private: map()
        }

  @doc """
  Creates a new Response struct with sensible defaults.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    %__MODULE__{
      status: Keyword.get(opts, :status),
      headers: Keyword.get(opts, :headers, %{}),
      body: Keyword.get(opts, :body),
      private: Keyword.get(opts, :private, %{})
    }
  end

  @doc """
  Gets a value from the private metadata map.
  """
  @spec get_private(t(), atom(), term()) :: term()
  def get_private(%__MODULE__{private: private}, key, default \\ nil) when is_atom(key) do
    Map.get(private, key, default)
  end
end
