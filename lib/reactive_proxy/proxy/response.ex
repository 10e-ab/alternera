defmodule ReactiveProxy.Proxy.Response do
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
  Gets a header value from the response.
  Returns a list of values for the given header name (lowercase).
  """
  @spec get_header(t(), String.t()) :: [String.t()]
  def get_header(%__MODULE__{headers: headers}, name) when is_binary(name) do
    Map.get(headers, String.downcase(name), [])
  end

  @doc """
  Puts a header value in the response, replacing any existing values.
  """
  @spec put_header(t(), String.t(), String.t() | [String.t()]) :: t()
  def put_header(%__MODULE__{headers: headers} = response, name, value) when is_binary(name) do
    values = if is_list(value), do: value, else: [value]
    %{response | headers: Map.put(headers, String.downcase(name), values)}
  end

  @doc """
  Updates the private metadata map.
  """
  @spec put_private(t(), atom(), term()) :: t()
  def put_private(%__MODULE__{private: private} = response, key, value) when is_atom(key) do
    %{response | private: Map.put(private, key, value)}
  end

  @doc """
  Gets a value from the private metadata map.
  """
  @spec get_private(t(), atom(), term()) :: term()
  def get_private(%__MODULE__{private: private}, key, default \\ nil) when is_atom(key) do
    Map.get(private, key, default)
  end
end
