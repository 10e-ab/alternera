defmodule AliveProxy.SSL.DebugHelper do
  @moduledoc """
  SSL debugging helpers for troubleshooting TLS issues
  """

  @doc """
  Enable SSL debug tracing at runtime
  """
  def enable_ssl_debug do
    # Set SSL application environment for debugging
    :application.set_env(:ssl, :debug, true)
    :application.set_env(:ssl, :log_level, :all)
    
    # Enable sys debug for SSL processes
    :sys.trace(:ssl_manager, true)
    
    # Enable debug for SSL application with dbg
    :dbg.tracer()
    :dbg.p(:all, :c)
    
    # Trace SSL internal functions
    :dbg.tpl(:ssl, :x)
    :dbg.tpl(:ssl_connection, :x)
    :dbg.tpl(:ssl_handshake, :x)
    :dbg.tpl(:tls_connection, :x)
    :dbg.tpl(:tls_handshake, :x)
    :dbg.tpl(:ssl_cipher, :x)
    :dbg.tpl(:ssl_record, :x)
    
    IO.puts("SSL debug tracing enabled - you will see VERY verbose output")
  end

  @doc """
  Disable SSL debug tracing
  """
  def disable_ssl_debug do
    :dbg.stop()
    IO.puts("SSL debug tracing disabled")
  end

  @doc """
  Trace specific SSL functions with return values
  """
  def trace_ssl_function(module \\ :ssl, function \\ :connect) do
    :dbg.tracer()
    :dbg.p(:all, :c)
    :dbg.tpl(module, function, [{:_, [], [{:return_trace}]}])
  end

  @doc """
  Get detailed SSL connection info
  """
  def get_connection_info(socket) do
    with {:ok, info} <- :ssl.connection_information(socket),
         {:ok, peername} <- :ssl.peername(socket),
         {:ok, sockname} <- :ssl.sockname(socket) do
      %{
        connection_info: info,
        peer: peername,
        sock: sockname,
        negotiated_protocol: info[:protocol],
        cipher_suite: info[:cipher_suite],
        sni_hostname: info[:sni_hostname]
      }
    else
      error -> {:error, error}
    end
  end

  @doc """
  Test SSL connection with debug output
  """
  def test_connection(host, port \\ 443) do
    IO.puts("Testing SSL connection to #{host}:#{port}")
    
    ssl_opts = [
      verify: :verify_none,
      versions: [:"tlsv1.3", :"tlsv1.2"],
      server_name_indication: String.to_charlist(host),
      log_level: :debug,
      log_alert: true
    ]
    
    case :ssl.connect(String.to_charlist(host), port, ssl_opts, 5000) do
      {:ok, socket} ->
        IO.puts("✓ Connection successful")
        info = get_connection_info(socket)
        IO.inspect(info, label: "Connection Details")
        :ssl.close(socket)
        {:ok, info}
        
      {:error, reason} ->
        IO.puts("✗ Connection failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Enable verbose logging for SSL module
  """
  def enable_verbose_logging do
    Logger.configure(level: :debug)
    
    # Add metadata to logger
    Logger.metadata(ssl_debug: true)
    
    IO.puts("Verbose SSL logging enabled")
  end

  @doc """
  Enable targeted SSL handshake debugging
  """
  def debug_handshake_only do
    # More targeted debugging - just handshake
    :dbg.tracer()
    :dbg.p(:all, :c)
    
    # Only trace handshake-related functions
    :dbg.tpl(:ssl, :handshake, :cx)
    :dbg.tpl(:ssl_handshake, :hello, :cx)
    :dbg.tpl(:tls_handshake, :hello, :cx)
    :dbg.tpl(:ssl_handshake, :certify, :cx)
    :dbg.tpl(:tls_handshake, :certify, :cx)
    
    IO.puts("SSL handshake debugging enabled")
  end

  @doc """
  Enable SSL alert debugging
  """
  def debug_alerts do
    :dbg.tracer()
    :dbg.p(:all, :c)
    
    # Trace alert handling
    :dbg.tpl(:ssl_alert, :x)
    :dbg.tpl(:tls_connection, :handle_alert, :cx)
    :dbg.tpl(:ssl_connection, :handle_alert, :cx)
    
    IO.puts("SSL alert debugging enabled")
  end

  @doc """
  Show current SSL application environment
  """
  def show_ssl_env do
    ssl_env = :application.get_all_env(:ssl)
    IO.inspect(ssl_env, label: "SSL Application Environment")
  end
end