defmodule AlterneraProxy.SystemTest.DbVerifier do
  @moduledoc """
  Database verification helpers for system tests.

  Provides functions to wait for and verify data recorded in the database
  during system tests.
  """

  require Ash.Query

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.SystemTest.TrafficBound

  @default_timeout 2000
  @default_interval 100

  @doc """
  Wait for an HTTP exchange to be recorded in the database.

  Polls the database until an exchange matching the filter is found or timeout.

  ## Options
    - `:timeout` - Maximum time to wait in ms (default: 2000)
    - `:interval` - Polling interval in ms (default: 100)

  ## Examples

      # Wait for any exchange for tenant
      exchange = wait_for_exchange(tenant_id)

      # Wait for exchange matching filter
      exchange = wait_for_exchange(tenant_id, fn ex -> ex.method == "POST" end)

      # Wait with custom timeout
      exchange = wait_for_exchange(tenant_id, fn _ -> true end, timeout: 5000)
  """
  def wait_for_exchange(tenant_id, filter_fn \\ fn _ -> true end, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    interval = Keyword.get(opts, :interval, @default_interval)
    deadline = System.monotonic_time(:millisecond) + timeout

    do_wait_for_exchange(tenant_id, filter_fn, interval, deadline)
  end

  defp do_wait_for_exchange(tenant_id, filter_fn, interval, deadline) do
    case get_latest_exchange(tenant_id, filter_fn) do
      nil ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(interval)
          do_wait_for_exchange(tenant_id, filter_fn, interval, deadline)
        else
          raise "Timeout waiting for exchange to be recorded"
        end

      exchange ->
        exchange
    end
  end

  @doc """
  Get the latest exchange for a tenant, optionally filtered.
  """
  def get_latest_exchange(tenant_id, filter_fn \\ fn _ -> true end) do
    HttpExchange
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.filter(id >= ^TrafficBound.id_floor())
    |> Ash.Query.sort(requested_at: :desc)
    |> Ash.Query.limit(10)
    |> Ash.read(authorize?: false, tenant: tenant_id)
    |> read_result!("latest exchange for tenant #{tenant_id}")
    |> Enum.find(filter_fn)
  end

  @doc """
  Get all exchanges for a tenant.
  """
  def get_tenant_exchanges(tenant_id, opts \\ []) do
    limit = Keyword.get(opts, :limit, 100)

    HttpExchange
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.filter(id >= ^TrafficBound.id_floor())
    |> Ash.Query.sort(requested_at: :desc)
    |> Ash.Query.limit(limit)
    |> Ash.read(authorize?: false, tenant: tenant_id)
    |> read_result!("exchanges for tenant #{tenant_id}")
  end

  # A failed read here is always a harness bug — most often a query the
  # partitioned traffic tables refuse because it carries no id bound
  # (`RequireTimeRange`). Returning [] for it makes every caller report
  # "the proxy never recorded it", which is a different defect entirely
  # and costs an investigation to tell apart.
  defp read_result!({:ok, records}, _context), do: records

  defp read_result!({:error, error}, context) do
    raise "Traffic read failed (#{context}): #{Exception.message(error)}"
  end

  @doc """
  Verify that an exchange has the expected field values.

  Raises an assertion error if any field doesn't match.

  ## Examples

      verify_exchange_fields(exchange, %{
        method: "POST",
        status_code: 201,
        auth_method: "basic"
      })
  """
  def verify_exchange_fields(exchange, expected) do
    Enum.each(expected, fn {field, expected_value} ->
      actual_value = Map.get(exchange, field)

      unless matches?(actual_value, expected_value) do
        raise ExUnit.AssertionError,
          message: """
          Exchange field mismatch

          Field: #{inspect(field)}
          Expected: #{inspect(expected_value)}
          Actual: #{inspect(actual_value)}
          """
      end
    end)

    exchange
  end

  defp matches?(actual, expected) when is_function(expected, 1) do
    expected.(actual)
  end

  defp matches?(actual, %Regex{} = expected) do
    is_binary(actual) and Regex.match?(expected, actual)
  end

  defp matches?(actual, expected) do
    actual == expected
  end

  @doc """
  Verify that an exchange was recorded with specific request details.
  """
  def verify_request_recorded(tenant_id, expected, opts \\ []) do
    exchange = wait_for_exchange(tenant_id, fn _ -> true end, opts)
    verify_exchange_fields(exchange, expected)
  end

  @doc """
  Verify that a header exists in the exchange request headers.
  """
  def verify_request_header(exchange, header_name, expected_value) do
    # Headers are stored lowercase
    normalized_name = String.downcase(header_name)
    actual_value = Map.get(exchange.request_headers || %{}, normalized_name)

    unless matches?(actual_value, expected_value) do
      raise ExUnit.AssertionError,
        message: """
        Request header mismatch

        Header: #{header_name}
        Expected: #{inspect(expected_value)}
        Actual: #{inspect(actual_value)}
        All headers: #{inspect(exchange.request_headers)}
        """
    end

    exchange
  end

  @doc """
  Verify that a header exists in the exchange response headers.
  """
  def verify_response_header(exchange, header_name, expected_value) do
    normalized_name = String.downcase(header_name)
    actual_value = Map.get(exchange.response_headers || %{}, normalized_name)

    unless matches?(actual_value, expected_value) do
      raise ExUnit.AssertionError,
        message: """
        Response header mismatch

        Header: #{header_name}
        Expected: #{inspect(expected_value)}
        Actual: #{inspect(actual_value)}
        All headers: #{inspect(exchange.response_headers)}
        """
    end

    exchange
  end

  @doc """
  Verify the request body contains expected content.
  """
  def verify_request_body_contains(exchange, expected_content) do
    body = get_request_body(exchange)

    unless body && String.contains?(body, expected_content) do
      raise ExUnit.AssertionError,
        message: """
        Request body does not contain expected content

        Expected to contain: #{inspect(expected_content)}
        Actual body: #{inspect(body)}
        """
    end

    exchange
  end

  @doc """
  Verify the response body contains expected content.
  """
  def verify_response_body_contains(exchange, expected_content) do
    body = get_response_body(exchange)

    unless body && String.contains?(body, expected_content) do
      raise ExUnit.AssertionError,
        message: """
        Response body does not contain expected content

        Expected to contain: #{inspect(expected_content)}
        Actual body: #{inspect(body)}
        """
    end

    exchange
  end

  @doc """
  Get the request body from an exchange, handling different storage types.
  """
  def get_request_body(exchange) do
    case exchange.request_storage_type do
      "file" -> File.read!(exchange.request_body_file_path)
      "inline_binary" -> exchange.request_binary_body
      _ -> exchange.request_text_body
    end
  end

  @doc """
  Get the response body from an exchange, handling different storage types.
  """
  def get_response_body(exchange) do
    case exchange.response_storage_type do
      "file" -> File.read!(exchange.response_body_file_path)
      "inline_binary" -> exchange.response_binary_body
      _ -> exchange.response_text_body
    end
  end

  @doc """
  Verify response time is within acceptable range.
  """
  def verify_response_time(exchange, max_ms) do
    actual_us = exchange.response_time_us
    actual_ms = if actual_us, do: div(actual_us, 1000)

    if is_nil(actual_ms) do
      raise ExUnit.AssertionError,
        message: "response_time_us is nil — exchange may not be fully recorded yet"
    end

    unless actual_ms <= max_ms do
      raise ExUnit.AssertionError,
        message: """
        Response time exceeds maximum

        Maximum: #{max_ms}ms
        Actual: #{actual_ms}ms
        """
    end

    exchange
  end
end
