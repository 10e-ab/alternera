#!/usr/bin/env elixir

# =============================================================================
# Unified Load Test Script
# =============================================================================
#
# Usage:
#   elixir load_test/load_test.exs --protocol http
#   elixir load_test/load_test.exs --protocol https
#   elixir load_test/load_test.exs --protocol http2
#
# Or via the shell wrapper:
#   ./load_test/run_load_test.sh http
#   ./load_test/run_load_test.sh https
#   ./load_test/run_load_test.sh http2
# =============================================================================

# Parse command line arguments
{opts, _, _} =
  OptionParser.parse(System.argv(),
    strict: [
      protocol: :string,
      scenario: :string,
      multiplier: :float,
      warmup: :integer,
      delay: :integer,
      payload: :string,
      methods: :string,
      cores: :integer,
      summary: :boolean,
      list: :boolean,
      help: :boolean,
      # 029: how this run reaches the proxy port — "none" (plaintext, the
      # default and what every pre-029 protocol does), "tls", or "mtls".
      # Set by run_load_test.sh from the protocol name; orthogonal to
      # --protocol, which describes the traffic being proxied.
      proxy_ingress: :string,
      # Report label: names the JSON report and its "protocol" field. The
      # Observatory finds a run's metrics by matching <label>_<timestamp>.json,
      # so ingress variants MUST carry distinct labels or their metrics land
      # on the wrong protocol. Defaults to --protocol.
      label: :string,
      # Run every scenario N times and report mean ± stddev; one run is not a
      # measurement (see support/replicates.exs).
      replicates: :integer,
      # Proxy-node sampling (support/proxy_sampler.exs): interval, opt-out, and
      # the ceilings that turn an observation into a pass/fail bound.
      sample_interval: :integer,
      no_sampler: :boolean,
      max_mem_growth_mb: :integer,
      max_binary_growth_mb: :integer,
      max_mailbox: :integer,
      max_process_mb: :integer,
      # Pipeline axes (spec 047): which door the traffic enters by, which
      # pipeline profile the Load Test tenant runs (PipelineProfiles, installed
      # over RPC for the run) and in which evaluation mode.
      door: :string,
      pipeline_profile: :string,
      mode: :string,
      # shared (default) or stress: the large table a pipeline run takes at
      # -P large (Scenarios.for_pipeline_large/0 or the profile's own).
      large_table: :string,
      # on (default) or off: whether the compiled profile writes a
      # pipeline_executions row per applied pipeline (compiled mode only).
      record_execution: :string,
      # Settled ceilings: what the pipelines may still hold once the run is
      # over. Exceeding one fails the run (exit 1).
      max_held_bytes_settled: :integer,
      max_spool_files_settled: :integer,
      # Large-body profiles (L-3, L-4): the held-bytes budget for the run, in
      # MiB, and the share of large uploads the client aborts halfway.
      held_budget_mb: :integer,
      abort_ratio: :float,
      # L-5: large downloads through the proxy read this many ms apart.
      slow_reader_ms: :integer
    ],
    aliases: [
      p: :protocol,
      s: :scenario,
      m: :multiplier,
      w: :warmup,
      d: :delay,
      P: :payload,
      M: :methods,
      c: :cores,
      S: :summary,
      l: :list,
      h: :help,
      r: :replicates
    ]
  )

# The label names the report file (<label>_<timestamp>.json in the reports
# folder): a path separator or `..` would put it anywhere.
if (opts[:label] && not Regex.match?(~r/\A[A-Za-z0-9_.-]+\z/, opts[:label])) ||
     opts[:label] in [".", ".."] do
  IO.puts(
    :stderr,
    "Error: --label may hold only letters, digits, _ . and -: #{inspect(opts[:label])}"
  )

  System.halt(1)
end

if opts[:help] do
  IO.puts("""
  Load Test Script - Compare direct vs proxy performance

  Usage:
    elixir load_test/load_test.exs --protocol <protocol> [options]

  Options:
    -p, --protocol     Protocol to test: http, https, http2, http1_http2, http2_http1,
                       https1_https2, https2_https1, websocket (required)
    -s, --scenario     Run specific scenario(s): 1-5, "light", "medium", "heavy",
                       "peak", "overload", or comma-separated like "1,3,5"
    -m, --multiplier   Multiply request count (e.g., 2.0 doubles requests)
    -w, --warmup <n>   Run n warmup rounds before recording metrics (default: 0)
    -r, --replicates <n>  Run every scenario n times, direct and proxy alternating, and
                       report mean ± stddev plus the paired overhead (default: 1).
                       One run is not a measurement: use 3 or more to compare builds.
    -d, --delay <ms>   Add delay between requests in milliseconds (default: 0 = stress test)
                       Use -d 1 or higher for realistic load simulation
    -P, --payload      Payload size: "small" (default), "medium" (~73KB), or "large" (MB files)
                       - small: Fast endpoints with small responses (~100 bytes)
                       - medium: Medium payloads (~73KB request/response bodies)
                       - large: Large file transfers (1-100MB), tests throughput (MB/s)
    -M, --methods      HTTP methods to test: get, post, put, patch, delete, or "all"
                       Comma-separated for multiple: "get,post,put" (default: get)
    -c, --cores        Override detected CPU core count for auto-scaling.
                       Scenarios are tuned for 10 cores and scale down proportionally.
                       Env: LOAD_TEST_CORES
    -S, --summary      Show summary/tips at end of test (default: false)
    -l, --list         List available scenarios and exit
    --door <d>         forward (default) or reverse: through the reverse listener and a
                       load-reverse.test site on the first mock port (http, https, http2 only)
    --pipeline-profile <p>  Run with a pipeline profile installed on the Load Test tenant:
                       none (default), headers, transform:stream, transform:full,
                       script:stream, script:full, script:trivial, javascript:trivial,
                       javascript:full, lua54:trivial, lua54:full, wasm:full (the guest ones
                       also with @wasmex: on wasmex), branching,
                       request_step, secrets, secrets:body, large_body:request, upstream, response_cache,
                       json_index:auto, json_index:off, json_index:always, json_write:auto,
                       json_write:off, validate:split, validate:whole, script_json:decode,
                       script_json:json
    --mode <m>         interpreted (default) or compiled; profile none is always interpreted
                       With any of the three, the report label is pl-<profile>-<door>-<mode>-<protocol>
    --record-execution on|off  off compiles the profile without execution recording, so the
                       run writes no pipeline_executions rows (compiled mode only; the label
                       gains -noexec)
    --large-table shared|stress  The table a pipeline run takes at -P large: shared (default),
                       one table for every profile, none included, so they compare row for
                       row; stress, each body profile's own (the audit's L cases; the label
                       gains -stress)
    --held-budget-mb <n>  Run with the proxy's held-bytes budget cut to n MiB (put back after)
    --abort-ratio <r>  -P large with POST/PUT: abort this share (0.0-1.0) of uploads halfway
    --slow-reader-ms <n>  -P large: through the proxy, pause n ms after each read of a download
    --max-held-bytes-settled <n>   FAIL if the held-bytes budget still holds n+ bytes after cleanup
    --max-spool-files-settled <n>  FAIL if more than n spool files are left after cleanup
    -h, --help         Show this help message

  Protocols:
    http      - HTTP/1.1 cleartext (both directions)
    https     - HTTPS with HTTP/1.1 (both directions)
    http2     - HTTP/2 (both directions)
    http1_http2       - HTTP/1 inbound → HTTP/2 outbound (proxy upgrades to HTTP/2 upstream)
    http2_http1       - HTTP/2 inbound → HTTP/1 outbound (proxy downgrades to HTTP/1 upstream)
    https1_https2     - HTTPS/1 inbound → HTTP/2 outbound (TLS both sides)
    https2_https1     - HTTPS/2 inbound → HTTP/1 outbound (TLS both sides)
    websocket - WebSocket over CONNECT tunnels
    http_passthrough  - HTTP/1.1 with passthrough (no recording to database)
    https_passthrough - HTTPS with passthrough (no recording to database)

  HTTP Methods (use -M to select):
    get      - /fast, /json, /list (small JSON arrays), /medium (~73KB response with -P medium)
    post     - /small (~150B body), /medium (~73KB body with -P medium)
    put      - /small/:id, /medium/:id (with -P medium)
    patch    - /small/:id, /medium/:id (with -P medium)
    delete   - /small/:id (delete operations)
    all      - All of the above

  Scenarios (1-5) for small/medium payload mode:
    1. Light load       - Low concurrency baseline
    2. Medium load      - Moderate traffic
    3. Heavy load       - High concurrency
    4. Peak load        - At capacity limit
    5. Overload         - Beyond normal capacity

  Scenarios (1-5) for large payload mode (-P large):
    1. 1MB files        - Small file baseline
    2. 10MB files       - Medium file transfers
    3. 50MB files       - Large file downloads
    4. 100MB single     - Very large single file
    5. 10MB concurrent  - Multiple concurrent large downloads

  Proxy-node sampling (needs distribution, i.e. the shell wrapper or --name):
    While a scenario's proxy phase runs, the proxy's memory, deepest mailbox,
    largest process and recording-queue depth are sampled and reported under
    the result table, with the reading after socket cleanup beside the peak.
    --sample-interval <ms>      Sampling interval (default: 250)
    --no-sampler                Do not sample
    Ceilings turn the observation into a verdict; exceeding one fails the run:
    --max-mem-growth-mb <n>     Peak total memory growth over the pre-scenario baseline
    --max-binary-growth-mb <n>  Same, binary allocator only (bodies in flight)
    --max-mailbox <n>           Deepest mailbox of any process on the node
    --max-process-mb <n>        Largest single process (per-connection memory)

  Examples:
    elixir load_test/load_test.exs -p http                    # Run all scenarios (stress test)
    elixir load_test/load_test.exs -p https -s 3 -w 1 -r 3    # Warmed, 3 replicates: comparable numbers
    elixir load_test/load_test.exs -p https -s 3              # Run only heavy load
    elixir load_test/load_test.exs -p http2 -s 1,2,3          # Run first 3 scenarios
    elixir load_test/load_test.exs -p https1_https2 -s 2      # Test HTTP/2 outbound
    elixir load_test/load_test.exs -p http -s overload        # Run overload test only
    elixir load_test/load_test.exs -p https -m 2.0            # Double all request counts
    elixir load_test/load_test.exs -p http2 -s 5 -m 3.0       # Overload with 3x requests
    elixir load_test/load_test.exs -p websocket -s 1          # WebSocket light load
    elixir load_test/load_test.exs -p http -d 5               # Realistic load with 5ms delay
    elixir load_test/load_test.exs -p websocket --delay 1     # WebSocket with 1ms between messages

  Payload size examples:
    elixir load_test/load_test.exs -p http -P small           # Small payloads (~100B) - default
    elixir load_test/load_test.exs -p http -P medium          # Medium payloads (~73KB)
    elixir load_test/load_test.exs -p https -P large          # Large file throughput (MB)
    elixir load_test/load_test.exs -p http2 -P large -s 3     # Test 50MB files over HTTP/2

  HTTP method examples:
    elixir load_test/load_test.exs -p http -M get             # GET only (default)
    elixir load_test/load_test.exs -p http -M post            # POST only
    elixir load_test/load_test.exs -p http -M get,post        # GET and POST
    elixir load_test/load_test.exs -p http -M all             # All methods (GET, POST, PUT, PATCH, DELETE)
    elixir load_test/load_test.exs -p https -M put,patch,delete  # Write operations only
  """)

  System.halt(0)
end

# Store options for later use
scenario_filter = opts[:scenario]
request_multiplier = opts[:multiplier] || 1.0
warmup_rounds = opts[:warmup] || 0
delay_ms = opts[:delay] || 0

cores_override =
  opts[:cores] ||
    case System.get_env("LOAD_TEST_CORES") do
      nil -> nil
      val -> String.to_integer(val)
    end

payload_mode =
  case opts[:payload] do
    "large" ->
      :large

    "medium" ->
      :medium

    "small" ->
      :small

    nil ->
      :small

    other ->
      IO.puts("Warning: Unknown payload mode '#{other}', using 'small'")
      :small
  end

# Parse HTTP methods option
http_methods =
  case opts[:methods] do
    # Default to GET only for backwards compatibility
    nil ->
      [:get]

    "all" ->
      [:get, :post, :put, :patch, :delete]

    methods_str ->
      methods_str
      |> String.downcase()
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.map(fn
        "get" ->
          :get

        "post" ->
          :post

        "put" ->
          :put

        "patch" ->
          :patch

        "delete" ->
          :delete

        other ->
          IO.puts("Warning: Unknown HTTP method '#{other}', ignoring")
          nil
      end)
      |> Enum.reject(&is_nil/1)
      |> case do
        [] ->
          IO.puts("Warning: No valid methods specified, using 'get'")
          [:get]

        methods ->
          methods
      end
  end

protocol =
  case opts[:protocol] do
    "http" ->
      :http

    "https" ->
      :https

    "http2" ->
      :http2

    "http2c" ->
      :http2c

    "https1_https2" ->
      :https1_https2

    "http1_http2" ->
      :http1_http2

    "http2_http1" ->
      :http2_http1

    "https2_https1" ->
      :https2_https1

    "websocket" ->
      :websocket

    "ws" ->
      :websocket

    "websocket_tls" ->
      :websocket_tls

    "wss" ->
      :websocket_tls

    "http_passthrough" ->
      :http_passthrough

    "https_passthrough" ->
      :https_passthrough

    nil ->
      if opts[:list] do
        # Allow --list without protocol to show generic info
        :http
      else
        IO.puts("Error: --protocol is required. Use --help for usage.")
        System.halt(1)
      end

    other ->
      IO.puts(
        "Error: Invalid protocol '#{other}'. Must be http, https, http2, http2c, http1_http2, http2_http1, https1_https2, https2_https1, websocket, websocket_tls (alias: wss), http_passthrough, or https_passthrough."
      )

      System.halt(1)
  end

# Install all dependencies (union of all protocols)
# Using Mint directly for all HTTP clients (no Req/Finch to avoid pool leaks)
# Dep list lives in mix_install_deps.exs so the Dockerfile runner stage can
# pre-warm the Mix.install cache with the IDENTICAL list (cache key = list).
{mix_install_deps, _} =
  Code.eval_file(Path.join(Path.dirname(__ENV__.file), "mix_install_deps.exs"))

Mix.install(mix_install_deps)

# Suppress Bandit transport errors during load testing
# These are expected when connections close under high load
:logger.add_primary_filter(
  :bandit_transport_errors,
  {fn
     %{msg: msg}, _opts ->
       msg_str = inspect(msg)

       if String.contains?(msg_str, "Bandit.TransportError") do
         :stop
       else
         :ignore
       end

     _log_event, _opts ->
       :ignore
   end, []}
)

# Load shared modules
script_dir = Path.dirname(__ENV__.file)
Code.require_file("support/setup.exs", script_dir)
Code.require_file("support/common.exs", script_dir)
Code.require_file("support/format.exs", script_dir)
Code.require_file("support/replicates.exs", script_dir)
Code.require_file("support/proxy_sampler.exs", script_dir)
Code.require_file("support/json_payload.exs", script_dir)
Code.require_file("support/mock_server.exs", script_dir)
Code.require_file("support/websocket_mock_server.exs", script_dir)
Code.require_file("support/connection_tracker.exs", script_dir)
# Nested-TLS transport (029 phase 2) — required BEFORE the clients, which dial
# through it under TLS/mTLS ingress. Order matters: the callback module, then
# the proxy process that answers it, then the tunnel client that drives both.
Code.require_file("support/nested_tls_cb.exs", script_dir)
Code.require_file("support/nested_tls.exs", script_dir)
Code.require_file("support/secure_tunnel_client.exs", script_dir)
Code.require_file("support/http1_client.exs", script_dir)
Code.require_file("support/http2_client.exs", script_dir)
Code.require_file("support/websocket_client.exs", script_dir)
Code.require_file("support/large_file_client.exs", script_dir)

# Eagerly realise the run id from the main process before any worker Tasks
# spawn, so all workers observe the same `x-load-test-run-id` value. This
# closes the lazy-init race in `LoadTest.Common.run_id/0` and makes the
# guarantee independent of when `set_scenario_context/1` is called.
_ = LoadTest.Common.run_id()

# Proxy ingress mode (029) — plaintext, TLS, or TLS + client certificate to
# the proxy port. Must be configured BEFORE provisioning: cert-mode
# provisioning is what mints the certificate the :mtls ingress presents.
proxy_ingress =
  case opts[:proxy_ingress] do
    nil ->
      :none

    "none" ->
      :none

    "tls" ->
      :tls

    "mtls" ->
      :mtls

    other ->
      IO.puts("Error: Invalid --proxy-ingress '#{other}'. Must be none, tls, or mtls.")
      System.halt(1)
  end

LoadTest.Setup.configure_proxy_ingress(proxy_ingress)

# What the proxy should do with a CONNECT tunnel's inner TLS on this run.
# `https_passthrough` forces passthrough via the tenant's ignored_hosts; the
# other tunnel protocols expect interception, which silently degrades to
# passthrough when the tenant has no ACTIVE CA — SecureTunnelClient checks the
# first tunnel against this and says so loudly.
# Claimed atomically by the first tunnel to report its mode (see
# SecureTunnelClient) — created here, in the single startup process, so the
# table itself is never raced into existence.
:ets.new(:load_test_tunnel_mode, [:public, :named_table, :set])

LoadTest.Setup.configure_expected_tunnel_mode(
  case {proxy_ingress, protocol} do
    {:none, _protocol} -> nil
    {_tls, :https_passthrough} -> :passthrough
    {_tls, :https} -> :intercepted
    {_tls, :http2} -> :intercepted
    {_tls, _other} -> nil
  end
)

# Protocols whose client leg can run over a TLS/mTLS proxy leg. `:http` goes
# through Mint's own proxy support; the CONNECT-based ones go through
# LoadTest.SecureTunnelClient, which drives the nested TLS by hand. Everything
# else (h2c prior-knowledge, WebSocket) has no TLS-ingress path yet — fail
# here rather than deep inside a client.
secure_ingress_capable = [:http, :https, :https_passthrough, :http2]

if proxy_ingress != :none and protocol not in secure_ingress_capable do
  IO.puts(
    "Error: --proxy-ingress #{proxy_ingress} does not support the #{protocol} protocol. " <>
      "Supported: #{Enum.map_join(secure_ingress_capable, ", ", &to_string/1)}."
  )

  System.halt(1)
end

# Pipeline axes (spec 047). A run that names none of them is today's run.
pipeline_axes? = opts[:door] != nil or opts[:pipeline_profile] != nil or opts[:mode] != nil

door =
  case opts[:door] do
    nil ->
      :forward

    "forward" ->
      :forward

    "reverse" ->
      :reverse

    other ->
      IO.puts("Error: Invalid --door '#{other}'. Must be forward or reverse.") && System.halt(2)
  end

pipeline_profile = opts[:pipeline_profile] || "none"

pipeline_mode =
  case {pipeline_profile, opts[:mode]} do
    # Without pipelines the mode changes nothing: the baseline is interpreted.
    {"none", _mode} ->
      "interpreted"

    {_profile, nil} ->
      "interpreted"

    {_profile, mode} when mode in ["interpreted", "compiled"] ->
      mode

    {_profile, other} ->
      IO.puts("Error: Invalid --mode '#{other}'. Must be interpreted or compiled.") &&
        System.halt(2)
  end

large_table =
  case opts[:large_table] do
    nil ->
      :shared

    "shared" ->
      :shared

    "stress" ->
      :stress

    other ->
      IO.puts("Error: Invalid --large-table '#{other}'. Must be shared or stress.") &&
        System.halt(2)
  end

record_execution? =
  case {opts[:record_execution], pipeline_profile, pipeline_mode} do
    {nil, _profile, _mode} ->
      true

    {"on", _profile, _mode} ->
      true

    {"off", "none", _mode} ->
      IO.puts("Error: --record-execution off needs a --pipeline-profile.") && System.halt(2)

    {"off", _profile, "interpreted"} ->
      IO.puts("Error: --record-execution off needs --mode compiled; interpreted always records.") &&
        System.halt(2)

    {"off", _profile, "compiled"} ->
      false

    {other, _profile, _mode} ->
      IO.puts("Error: Invalid --record-execution '#{other}'. Must be on or off.") &&
        System.halt(2)
  end

# The reverse listener takes plain HTTP/1.1 and TLS (HTTP/1.1 or h2); a
# CONNECT, h2c or a bridge chosen by the client's protocol has no meaning there.
if door == :reverse and protocol not in [:http, :https, :http2] do
  IO.puts("Error: --door reverse supports the http, https and http2 protocols, not #{protocol}.")
  System.halt(2)
end

if door == :reverse and proxy_ingress != :none do
  IO.puts("Error: --door reverse does not go through the forward port; drop --proxy-ingress.")
  System.halt(2)
end

LoadTest.Setup.configure_pipeline_profile(pipeline_profile)
LoadTest.Setup.configure_abort_ratio(opts[:abort_ratio] || 0.0)
LoadTest.Setup.configure_slow_reader_ms(opts[:slow_reader_ms] || 0)

pipeline_label =
  if pipeline_axes?,
    do:
      "pl-#{String.replace(pipeline_profile, [":", "@"], "_")}-#{door}-#{pipeline_mode}" <>
        "#{if record_execution?, do: "", else: "-noexec"}" <>
        "#{if large_table == :stress, do: "-stress", else: ""}-#{opts[:protocol]}"

# Identity-mode startup (FR-051/FR-054):
#   :ip    — verify the 127.0.0.4 loopback alias exists (source-IP identity)
#   :basic — no source binding at all; mint basic-auth credentials via the
#            test-mode API instead (direct h2c carries them in its first
#            HEADERS frame per 029 §8 — no protocol is skipped)
#   :cert  — no source binding either; generate a keypair and register the
#            public certificate as this run's proxy identity (029)
#   :none  — nothing to set up: no binding, no credentials, no registration.
#            Something in front of the proxy authenticates for us — the
#            companion relay's client certificate and/or its rpsr/1 channel
#            credential (030), delivered before the first relayed byte — so
#            even h2c is fine: the identity does not ride on the inner
#            protocol at all.
case LoadTest.Setup.auth_mode() do
  :ip ->
    # Check if load test IP interface is configured (can we bind to 127.0.0.4?)
    load_test_ip = LoadTest.Setup.load_test_ip()

    case :gen_tcp.listen(0, ip: {127, 0, 0, 4}) do
      {:ok, socket} ->
        :gen_tcp.close(socket)

      {:error, :eaddrnotavail} ->
        IO.puts("""

        #{IO.ANSI.red()}Error: Load test IP #{load_test_ip} is not configured#{IO.ANSI.reset()}

        Please run the setup script first:
          ./load_test/setup_load_test.sh

        This creates the loopback alias and load test tenant.
        """)

        System.halt(1)

      {:error, reason} ->
        IO.puts("""

        #{IO.ANSI.yellow()}Warning: Could not verify load test IP #{load_test_ip}: #{inspect(reason)}#{IO.ANSI.reset()}
        """)

        :ok
    end

  :cert ->
    # Certificate identity only makes sense on a TLS leg — the certificate is
    # presented during the handshake, so a plaintext run would authenticate as
    # nobody and every request would be refused.
    if proxy_ingress != :mtls do
      IO.puts(
        "#{IO.ANSI.red()}Error: TEST_AUTH_MODE=cert requires --proxy-ingress mtls " <>
          "(got #{proxy_ingress}) — a client certificate can only be presented on a " <>
          "TLS handshake.#{IO.ANSI.reset()}"
      )

      System.halt(1)
    end

    # Generate the keypair and register the public certificate (raises with a
    # clear message on failure).
    LoadTest.Setup.provision!()

  :basic ->
    # Mint the basic-auth proxy identity (raises with a clear message on
    # failure). Every protocol is fair game: direct h2c carries the
    # credential in its first HEADERS frame (029 §8), and behind the relay
    # the rpsr/1 channel preamble carries it before the first relayed byte
    # (030) — the former "h2c has no credential path" skip is obsolete.
    LoadTest.Setup.provision!()

  :none ->
    # No identity of our own — nothing to verify, mint or register.
    :ok
end

# =============================================================================
# Protocol-specific scenarios
# =============================================================================

defmodule LoadTest.Scenarios do
  @moduledoc """
  Protocol-specific test scenarios.
  Small payload: {name, concurrency, total_requests, num_ports}
  Large payload: {name, file_size_mb, concurrency, num_requests, num_ports}
  """

  # =============================================================================
  # Small Payload Scenarios (throughput testing - requests/s)
  # =============================================================================

  # The HTTP tables are set so that Peak is the proxy's highest throughput, with
  # recording on, and Overload is just past it: throughput stands still or falls
  # and response times grow. Measured on 4 cores (devbox) and 18 (Mac), 2026-12-31.
  #
  # A connection waits for the mock (0 to 50 ms, 24 ms on average), so N requests
  # in flight cannot pass N / 0.024 req/s: the number of connections decides how
  # busy the proxy gets.

  # HTTP/1.1 inbound. Every connection sends 100 requests, one at a time.
  def for_protocol(protocol) when protocol in [:http, :http1_http2] do
    [
      {"Light load", 40, 4000, 40},
      {"Medium load", 100, 10_000, 100},
      {"Heavy load", 240, 24_000, 100},
      {"Peak load", 550, 55_000, 100},
      {"Overload", 880, 88_000, 100}
    ]
  end

  # The same with TLS towards the client, which costs the proxy more.
  def for_protocol(protocol) when protocol in [:https, :https1_https2] do
    [
      {"Light load", 40, 4000, 40},
      {"Medium load", 100, 10_000, 100},
      {"Heavy load", 240, 24_000, 100},
      {"Peak load", 500, 50_000, 100},
      {"Overload", 800, 80_000, 100}
    ]
  end

  # TLS on both sides fills the proxy with fewer.
  def for_protocol(:https2_https1) do
    [
      {"Light load", 3, 3000, 3},
      {"Medium load", 6, 6000, 6},
      {"Heavy load", 12, 12_000, 12},
      {"Peak load", 22, 22_000, 22},
      {"Overload", 40, 40_000, 40}
    ]
  end

  # HTTP/2 inbound, whatever the upstream speaks. A connection carries 16 requests
  # at a time (`configure_http2_streams/2`), so it loads the proxy like 16
  # HTTP/1.1 ones and a few are enough.
  def for_protocol(protocol) when protocol in [:http2, :http2c, :http2_http1] do
    [
      {"Light load", 3, 3000, 3},
      {"Medium load", 8, 8000, 8},
      {"Heavy load", 20, 20_000, 20},
      {"Peak load", 40, 40_000, 40},
      {"Overload", 70, 70_000, 70}
    ]
  end

  def for_protocol(:websocket) do
    # WebSocket scenarios: {name, concurrency, total_messages, num_ports}
    # The third element is the scenario-wide TOTAL (the client sends
    # total/concurrency messages over each worker's single connection —
    # websocket_client.exs divides). Throughput here is messages/sec;
    # concurrency = concurrent conns.
    #
    # The mock echoes at once, so a single connection already keeps the proxy
    # busy: 5 connections use 2 of 18 cores, 20 use 8, 160 use 15. Light to
    # Heavy are on that slope; they were 40 to 120 connections, all near the top.
    #
    # Each message is two recorded rows. Up to Peak they fit in the recorder's
    # buffer (200,000 rows, `WebSocketMessageBuffer`), so those scenarios read
    # the relay. Overload does not fit: the proxy holds the senders while the
    # database catches up, and its throughput is the database's.
    [
      {"Light load", 4, 20_000, 4},
      {"Medium load", 8, 40_000, 8},
      {"Heavy load", 20, 60_000, 20},
      {"Peak load", 160, 80_000, 100},
      {"Overload", 400, 200_000, 100}
    ]
  end

  def for_protocol(:websocket_tls) do
    # Same shape as :websocket. The cost shape is different (TLS
    # handshake on each leg, no plaintext) so the same scenarios
    # exercise different per-connection-setup overhead.
    for_protocol(:websocket)
  end

  # Passthrough scenarios test traffic that bypasses recording
  #
  # Every connection sends 100 requests, one at a time. It was 5 to 50, and 10
  # at Peak and Overload, which then ended in 0.3 to 1 s, much of it opening
  # the 1000 connections: 22k req/s, against 32-36k with 100 requests each
  # (http_passthrough, 18-core Mac, 2026-12-30). A client waits for each
  # answer, and the mock sleeps about 24 ms per request on average, so N
  # connections cannot pass N / 0.024 req/s: Light, Medium and Heavy read
  # that ceiling (about 410, 1000 and 4000), with and without the proxy.
  # Compare latency there, and throughput at Peak.
  #
  # Overload is 1000, not more: every load-test client connects from the one
  # address that identifies the Load Test tenant, and the proxy refuses a
  # source address's connection past `max_connections_per_ip` (1000 by
  # default) with a 503 and a close. At 1200 the extra 200 clients scored as
  # proxy errors (HTTP 503 and :closed) that measured the limit, not
  # passthrough. That stayed hidden while macOS capped the listen queue at
  # kern.ipc.somaxconn = 128 (scripts/setup_somaxconn.sh raises it): the
  # queue overflow throttled the burst to ~200 connections at a time, below
  # the limit. Overload now repeats Peak (1000 concurrent, 100,000 requests);
  # it stays as the scenario the OL% column reads, the same top step the HTTP
  # scenarios use.
  def for_protocol(:http_passthrough) do
    [
      {"Light load", 10, 1000, 10},
      {"Medium load", 25, 2500, 10},
      {"Heavy load", 100, 10_000, 50},
      {"Peak load", 1000, 100_000, 100},
      {"Overload", 1000, 100_000, 100}
    ]
  end

  def for_protocol(:https_passthrough) do
    [
      {"Light load", 10, 1000, 10},
      {"Medium load", 25, 2500, 25},
      {"Heavy load", 100, 10_000, 50},
      {"Peak load", 1000, 100_000, 100},
      {"Overload", 1000, 100_000, 100}
    ]
  end

  # =============================================================================
  # Medium Payload Scenarios (~73KB request/response bodies)
  # Same tuple shape as small: {name, concurrency, total_requests, num_ports}
  # =============================================================================
  #
  # At 73KB the proxy hits a ~47-70 MB/s per-object copy/record ceiling (measured
  # on the 4-core box, 0.4x scale). Throughput is therefore BANDWIDTH-bound, not
  # concurrency-bound: it plateaus from a low knee (~c=24) and stays flat across a
  # wide concurrency range while LATENCY climbs roughly linearly. So unlike the
  # small ramp (where req/s drops past the knee), here Peak vs Overload is
  # distinguished by latency, not throughput.
  #
  #   * H2-INBOUND (http2/http2c, and H2->H1 http2_http1/https2_https1) reach the
  #     ceiling at ~c=60 (0.4x) with ~2s latency; Overload (~c=200-240) roughly
  #     doubles latency (p95 ~5-7s) and sits at the stream-budget / H1-pool failure
  #     threshold — it tips into refusals only under heavier *sustained* load, so
  #     the request totals here stay modest. These get dedicated (lower) tables.
  #
  #   * H1-INBOUND (http/https/*_http2), passthrough and websocket degrade
  #     gracefully at 73KB — a broad throughput plateau at 100% success, bounded
  #     by latency rather than refusals, i.e. the same shape as the small ramp.
  #     Passthrough and websocket reuse the small table (the fallback clause below).
  #
  # The H1 tables here are not the small ones: those send 100 requests per
  # connection, and 73 KB each would make a run of several gigabytes.
  def for_protocol_medium(protocol) when protocol in [:http, :http1_http2] do
    [
      {"Light load", 10, 100, 10},
      {"Medium load", 25, 500, 10},
      {"Heavy load", 100, 5000, 50},
      {"Peak load", 300, 10_000, 100},
      {"Overload", 1000, 10_000, 100}
    ]
  end

  def for_protocol_medium(:https) do
    [
      {"Light load", 10, 100, 10},
      {"Medium load", 25, 500, 25},
      {"Heavy load", 100, 5000, 50},
      {"Peak load", 250, 10_000, 100},
      {"Overload", 600, 10_000, 100}
    ]
  end

  def for_protocol_medium(:https1_https2) do
    [
      {"Light load", 10, 100, 10},
      {"Medium load", 25, 500, 25},
      {"Heavy load", 60, 3000, 50},
      {"Peak load", 250, 10_000, 100},
      {"Overload", 600, 10_000, 100}
    ]
  end

  def for_protocol_medium(:http2) do
    [
      {"Light load", 25, 2500, 25},
      {"Medium load", 60, 6000, 60},
      {"Heavy load", 100, 8000, 100},
      {"Peak load", 150, 12_000, 100},
      # c=240 at 0.4x: throughput still at the ceiling but latency ~doubles
      # (p95 ~7s) — the H2 stream cliff, tips into refusals under sustained load.
      {"Overload", 600, 24_000, 100}
    ]
  end

  # h2c medium payload — own table (see for_protocol(:http2c)), tunable apart
  # from the TLS :http2 path.
  def for_protocol_medium(:http2c) do
    [
      {"Light load", 25, 2500, 25},
      {"Medium load", 60, 6000, 60},
      {"Heavy load", 100, 8000, 100},
      {"Peak load", 150, 12_000, 100},
      {"Overload", 600, 24_000, 100}
    ]
  end

  # H2 inbound -> H1 outbound (pool size 20). Same low knee, slightly lower
  # per-connection concurrency before the H1 pool refuses.
  def for_protocol_medium(:http2_http1) do
    [
      {"Light load", 25, 2500, 25},
      {"Medium load", 50, 5000, 50},
      {"Heavy load", 100, 8000, 100},
      {"Peak load", 150, 12_000, 100},
      # c=200 at 0.4x: at the H1-pool (size 20) saturation threshold — latency
      # ~doubles (p95 ~5-6s); refuses under sustained load.
      {"Overload", 500, 20_000, 100}
    ]
  end

  def for_protocol_medium(:https2_https1), do: for_protocol_medium(:http2_http1)

  # Everything else (passthrough, websocket) reuses the small ramp.
  def for_protocol_medium(protocol), do: for_protocol(protocol)

  # =============================================================================
  # Large Payload Scenarios (throughput testing - MB/s)
  # Format: {name, file_size_mb, concurrency, num_requests, num_ports}
  # =============================================================================

  def for_protocol_large(:http) do
    [
      {"1MB files", 1, 5, 20, 5},
      {"10MB files", 10, 3, 10, 3},
      {"50MB files", 50, 2, 5, 2},
      {"100MB single", 100, 1, 3, 1},
      # Concurrency raised 10->40 (0.4x = c=16): the large-object MB/s knee sits
      # at low concurrency (H1 ~c=20 @ ~1 GB/s, H2 ~c=8 @ ~220 MB/s); beyond it
      # throughput plateaus and only latency climbs. c=16 captures near-max MB/s.
      {"10MB concurrent", 10, 40, 80, 40}
    ]
  end

  def for_protocol_large(:https) do
    [
      {"1MB files", 1, 5, 20, 5},
      {"10MB files", 10, 3, 10, 3},
      {"50MB files", 50, 2, 5, 2},
      {"100MB single", 100, 1, 3, 1},
      {"10MB concurrent", 10, 40, 80, 40}
    ]
  end

  def for_protocol_large(:http2) do
    [
      {"1MB files", 1, 5, 20, 5},
      {"10MB files", 10, 3, 10, 3},
      {"50MB files", 50, 2, 5, 2},
      {"100MB single", 100, 1, 3, 1},
      # See :http note. H2 large is flow-control bound (~220 MB/s), flat from c=8.
      {"10MB concurrent", 10, 40, 80, 40}
    ]
  end

  # h2c large payload — own table (see for_protocol(:http2c)), tunable apart
  # from the TLS :http2 path.
  def for_protocol_large(:http2c) do
    [
      {"1MB files", 1, 5, 20, 5},
      {"10MB files", 10, 3, 10, 3},
      {"50MB files", 50, 2, 5, 2},
      {"100MB single", 100, 1, 3, 1},
      {"10MB concurrent", 10, 40, 80, 40}
    ]
  end

  def for_protocol_large(:https1_https2) do
    [
      {"1MB files", 1, 5, 20, 5},
      {"10MB files", 10, 3, 10, 3},
      {"50MB files", 50, 2, 5, 2},
      {"100MB single", 100, 1, 3, 1},
      {"10MB concurrent", 10, 40, 80, 40}
    ]
  end

  def for_protocol_large(:http1_http2) do
    [
      {"1MB files", 1, 5, 20, 5},
      {"10MB files", 10, 3, 10, 3},
      {"50MB files", 50, 2, 5, 2},
      {"100MB single", 100, 1, 3, 1},
      {"10MB concurrent", 10, 40, 80, 40}
    ]
  end

  def for_protocol_large(:http2_http1) do
    [
      {"1MB files", 1, 5, 20, 5},
      {"10MB files", 10, 3, 10, 3},
      {"50MB files", 50, 2, 5, 2},
      {"100MB single", 100, 1, 3, 1},
      {"10MB concurrent", 10, 40, 80, 40}
    ]
  end

  def for_protocol_large(:https2_https1) do
    [
      {"1MB files", 1, 5, 20, 5},
      {"10MB files", 10, 3, 10, 3},
      {"50MB files", 50, 2, 5, 2},
      {"100MB single", 100, 1, 3, 1},
      {"10MB concurrent", 10, 40, 80, 40}
    ]
  end

  # WebSocket large payload - send large messages
  def for_protocol_large(:websocket) do
    [
      {"1MB messages", 1, 5, 20, 5},
      {"10MB messages", 10, 3, 10, 3},
      {"50MB messages", 50, 2, 5, 2},
      {"100MB single", 100, 1, 3, 1},
      {"10MB concurrent", 10, 40, 80, 40}
    ]
  end

  def for_protocol_large(:websocket_tls), do: for_protocol_large(:websocket)

  # Passthrough large payload scenarios
  def for_protocol_large(:http_passthrough) do
    [
      {"1MB files", 1, 5, 20, 5},
      {"10MB files", 10, 3, 10, 3},
      {"50MB files", 50, 2, 5, 2},
      {"100MB single", 100, 1, 3, 1},
      {"10MB concurrent", 10, 40, 80, 40}
    ]
  end

  def for_protocol_large(:https_passthrough) do
    [
      {"1MB files", 1, 5, 20, 5},
      {"10MB files", 10, 3, 10, 3},
      {"50MB files", 50, 2, 5, 2},
      {"100MB single", 100, 1, 3, 1},
      {"10MB concurrent", 10, 40, 80, 40}
    ]
  end

  @doc "List all scenarios for a protocol"
  def list(protocol, payload_mode \\ :small, cores_override \\ nil) do
    scenarios =
      get_scenarios(protocol, payload_mode)
      |> scale_for_cores(protocol, cores_override, payload_mode)

    mode_label =
      case payload_mode do
        :large -> " (large payload)"
        :medium -> " (medium ~73KB payload)"
        :small -> " (small payload)"
      end

    IO.puts("\nAvailable scenarios for #{protocol}#{mode_label}:")
    IO.puts(String.duplicate("-", 60))

    scenarios
    |> Enum.with_index(1)
    |> Enum.each(fn {scenario, index} ->
      case scenario do
        # Small payload format: {name, concurrency, total_requests, num_ports}
        {name, concurrency, total, ports} ->
          IO.puts("  #{index}. #{name}")
          IO.puts("     Concurrency: #{concurrency}, Requests: #{total}, Ports: #{ports}")

        # Large payload format: {name, file_size_mb, concurrency, num_requests, num_ports}
        {name, file_size_mb, concurrency, num_requests, _ports} ->
          total_mb = file_size_mb * num_requests
          IO.puts("  #{index}. #{name}")

          IO.puts(
            "     File size: #{file_size_mb}MB, Concurrency: #{concurrency}, Requests: #{num_requests}, Total: #{total_mb}MB"
          )
      end
    end)

    IO.puts(String.duplicate("-", 60))
    IO.puts("\nUse -s <number> or -s <name> to run specific scenarios")
    IO.puts("Examples: -s 1  |  -s 3,4,5  |  -s heavy  |  -s peak")

    IO.puts("\nByte-faithful scenarios (separate scripts, not run via this harness):")
    IO.puts("  6. Connection burst         load_test/scenarios/06_connection_burst.exs")
    IO.puts("  7. Slow-client backpressure load_test/scenarios/07_slow_client_backpressure.exs")
    IO.puts("  8. Slow-upstream backpr.    load_test/scenarios/08_slow_upstream_backpressure.exs")
    IO.puts("  9. Mixed mock+forwarded     load_test/scenarios/09_mixed_mock_keepalive.exs")
    IO.puts("  See load_test/scenarios/README.md for invocation.")
  end

  @doc """
  The one table every pipeline profile runs at -P large, `none` included,
  so two profiles' rows carry the same bodies at the same concurrency and
  compare row for row. Sized so every profile fits: a JavaScript step
  holds about ten times the body in a guest of at most 128 MiB a call, so
  8 MiB is the top row. {name, file MB, concurrency, requests, ports}.
  """
  def for_pipeline_large do
    [
      {"Light load", 1, 16, 64, 16},
      {"Medium load", 4, 16, 64, 16},
      {"Heavy load", 8, 16, 32, 16},
      {"Peak load", 4, 32, 128, 32},
      {"Overload", 8, 32, 64, 32}
    ]
  end

  # The stress tables (`--large-table stress`): each body profile's own
  # table at -P large (spec 047, audit L table), in the Light… Overload
  # names so a scenario's number stays the same in every report (FR-068).
  # They differ per profile, so their rows compare only within a profile;
  # a profile with none runs the protocol's large table.
  # {name, file MB, concurrency, requests, ports}.
  #   transform:full, script:full — L-1: 2/10/50 MiB at c=16 and c=64, held
  #                       and spooled; Peak is L-3's row (run it with
  #                       --held-budget-mb 32).
  #   transform:stream, script:stream — L-2: up to 100 MiB at c=8, streamed.
  #   javascript:full, lua54:full, wasm:full (and @wasmex) — the shared table:
  #                       a guest has 128 MiB a call, and JavaScript holds
  #                       about ten times the body.
  #   large_body:request — L-7: a Request step sends each held upload (POST)
  #                       on to the mock; 10 MiB at c=16 is the Heavy row.
  # L-5 is a full profile's Heavy row over http2 with --slow-reader-ms.
  #   json_index:auto, json_index:off, json_index:always — four Set steps
  #                       read paths from each held (spooled) body: 1-50 MiB,
  #                       held whole for each step, so lower concurrency.
  #   json_write:auto, json_write:off — the same reads after a Set step
  #                       that writes two fields into the body.
  #   validate:split, validate:whole — a Validate JSON step on each side,
  #                       on the same table as the JSON path ones.
  #   script_json:decode, script_json:json — a Script editing one record
  #                       per side, on the same table as the JSON path ones.
  def for_profile_large(_protocol, profile) when profile in ["transform:full", "script:full"] do
    [
      {"Light load", 2, 16, 64, 16},
      {"Medium load", 10, 16, 64, 16},
      {"Heavy load", 50, 16, 32, 16},
      {"Peak load", 10, 64, 128, 64},
      {"Overload", 50, 64, 64, 64}
    ]
  end

  def for_profile_large(_protocol, profile)
      when profile in ~w(javascript:full lua54:full wasm:full javascript:full@port
                         lua54:full@port wasm:full@port),
      do: for_pipeline_large()

  def for_profile_large(_protocol, profile)
      when profile in ["transform:stream", "script:stream"] do
    [
      {"Light load", 10, 8, 32, 8},
      {"Medium load", 50, 8, 16, 8},
      {"Heavy load", 100, 8, 16, 8},
      {"Peak load", 100, 16, 16, 16},
      {"Overload", 100, 32, 32, 32}
    ]
  end

  def for_profile_large(_protocol, "large_body:request") do
    [
      {"Light load", 2, 4, 16, 4},
      {"Medium load", 10, 4, 16, 4},
      {"Heavy load", 10, 16, 32, 16},
      {"Peak load", 10, 32, 64, 32},
      {"Overload", 50, 16, 32, 16}
    ]
  end

  def for_profile_large(protocol, "validate:" <> _kind),
    do: for_profile_large(protocol, "json_index:auto")

  def for_profile_large(protocol, "script_json:" <> _way),
    do: for_profile_large(protocol, "json_index:auto")

  def for_profile_large(_protocol, "json_" <> _profile) do
    [
      {"Light load", 1, 8, 64, 8},
      {"Medium load", 10, 8, 32, 8},
      {"Heavy load", 10, 16, 64, 16},
      {"Peak load", 50, 4, 16, 4},
      {"Overload", 50, 16, 32, 16}
    ]
  end

  def get_scenarios(protocol, :small), do: for_protocol(protocol)
  def get_scenarios(protocol, :medium), do: for_protocol_medium(protocol)
  def get_scenarios(protocol, :large), do: for_protocol_large(protocol)

  @doc "Filter scenarios based on user input"
  def filter(scenarios, nil), do: scenarios

  def filter(scenarios, filter_string) do
    indices = parse_filter(filter_string, length(scenarios))

    scenarios
    |> Enum.with_index(1)
    |> Enum.filter(fn {_, index} -> index in indices end)
    |> Enum.map(fn {scenario, _} -> scenario end)
  end

  defp parse_filter(filter_string, max_index) do
    filter_string
    |> String.split(",")
    |> Enum.flat_map(&parse_single_filter(&1, max_index))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp parse_single_filter(filter, max_index) do
    trimmed = String.trim(filter) |> String.downcase()

    cond do
      match = Regex.run(~r/^(\d+)$/, trimmed) ->
        parse_numeric_index(match, max_index)

      match = Regex.run(~r/^(\d+)-(\d+)$/, trimmed) ->
        parse_index_range(match, max_index)

      true ->
        match_named_scenario(trimmed, filter)
    end
  end

  defp parse_numeric_index(match, max_index) do
    index = String.to_integer(Enum.at(match, 1))
    if index >= 1 and index <= max_index, do: [index], else: []
  end

  defp parse_index_range(match, max_index) do
    start_idx = String.to_integer(Enum.at(match, 1))
    end_idx = String.to_integer(Enum.at(match, 2))
    Enum.to_list(max(1, start_idx)..min(max_index, end_idx))
  end

  defp match_named_scenario(trimmed, raw_filter) do
    cond do
      String.contains?(trimmed, "light") ->
        [1]

      String.contains?(trimmed, "medium") ->
        [2]

      trimmed == "heavy" ->
        [3]

      String.contains?(trimmed, "peak") ->
        [4]

      String.contains?(trimmed, "overload") ->
        [5]

      true ->
        IO.puts("Warning: Unknown scenario filter '#{raw_filter}', ignoring")
        []
    end
  end

  @doc """
  Auto-scale scenarios based on available CPU cores.
  Scenarios are tuned for 10 cores. Machines with fewer cores get scaled-down scenarios;
  machines with more get the table as it is. The small tables in `@peak_tuned` scale both
  ways, and the small WebSocket ones neither: 160 connections give the highest throughput
  on 4 cores and on 18.
  cores_override replaces System.schedulers_online() detection when set.
  """
  @reference_cores 10

  # Every connection of a run comes from one source address. The run raises what
  # the proxy accepts from one (`max_connections_per_ip`, 1,000) to this.
  @max_concurrency 2500
  @default_connections_per_ip 1000

  def max_concurrency, do: @max_concurrency

  @doc """
  Caps the scenarios at the connections the proxy accepts from one address by
  default, for a run that could not raise that limit: the rest would be refused
  and read as the proxy's failures. The requests per connection stay.
  """
  def cap_at_default_connections(scenarios) do
    capped =
      Enum.map(scenarios, fn
        {name, concurrency, total, ports} when concurrency > @default_connections_per_ip ->
          {name, @default_connections_per_ip,
           @default_connections_per_ip * div(total, concurrency), ports}

        scenario ->
          scenario
      end)

    if capped != scenarios do
      IO.puts(
        "⚠️  The proxy's limit of connections per address could not be raised: " <>
          "scenarios are capped at #{@default_connections_per_ip} connections"
      )
    end

    capped
  end

  # Mock servers started per protocol.
  @mock_ports 100

  # The small tables with Peak at the proxy's highest throughput. The load that
  # takes grows faster than the number of cores: about 11 HTTP/2 connections on
  # 4 cores and 90 on 18, the two machines measured. The 4 cores also run the
  # clients and the database, and each does about half the work of the 18's.
  @peak_tuned [
    :http,
    :https,
    :http1_http2,
    :https1_https2,
    :http2,
    :http2c,
    :http2_http1,
    :https2_https1
  ]
  @peak_tuned_exponent 1.4

  def scale_for_cores(scenarios, protocol, cores_override, payload_mode) do
    current_cores = cores_override || System.schedulers_online()
    scale = current_cores / @reference_cores

    cond do
      current_cores == @reference_cores ->
        scenarios

      payload_mode == :small and protocol in @peak_tuned ->
        scale = :math.pow(scale, @peak_tuned_exponent)
        announce_scaling(current_cores, scale)
        Enum.map(scenarios, &scale_peak_tuned(&1, scale))

      scale > 1.0 or (payload_mode == :small and protocol in [:websocket, :websocket_tls]) ->
        scenarios

      true ->
        announce_scaling(current_cores, scale)
        Enum.map(scenarios, &scale_scenario(&1, scale, payload_mode))
    end
  end

  defp announce_scaling(cores, scale) do
    IO.puts(
      "\n\u2699\uFE0F  Auto-scaling for #{cores} cores (reference: #{@reference_cores}, factor: #{Float.round(scale, 2)}x)"
    )
  end

  # The requests per connection stay as they are, also when the connections
  # reach the limit. The ports go with the connections, up to the 100 mock
  # servers there are: two HTTP/2 connections on one HTTP/1.1 origin have more
  # requests in flight than its pool has connections (16), and would measure the
  # wait for one.
  defp scale_peak_tuned({name, concurrency, total, ports}, scale) do
    scaled_concurrency = (concurrency * scale) |> round() |> max(1) |> min(@max_concurrency)
    scaled_ports = (ports * scale) |> round() |> max(1) |> min(@mock_ports)
    {name, scaled_concurrency, scaled_concurrency * div(total, concurrency), scaled_ports}
  end

  defp scale_scenario({name, concurrency, total, ports}, scale, mode)
       when mode in [:small, :medium] do
    scaled_concurrency = max(round(concurrency * scale), 1)
    scaled_total = max(round(total * scale), scaled_concurrency)
    scaled_ports = max(round(ports * scale), 1)
    {name, scaled_concurrency, scaled_total, scaled_ports}
  end

  defp scale_scenario({name, file_size_mb, concurrency, num_requests, ports}, scale, :large) do
    scaled_concurrency = max(round(concurrency * scale), 1)
    scaled_requests = max(round(num_requests * scale), scaled_concurrency)
    scaled_ports = max(round(ports * scale), 1)

    # Keep file_size_mb unchanged - we want to test same file sizes, just fewer concurrent transfers
    {name, file_size_mb, scaled_concurrency, scaled_requests, scaled_ports}
  end

  @doc "Apply multiplier - adds iteration count to scenarios instead of inflating totals"
  def apply_multiplier(scenarios, multiplier, payload_mode \\ :small)

  def apply_multiplier(scenarios, multiplier, mode)
      when mode in [:small, :medium] and multiplier == 1.0 do
    # Add iterations=1 to each scenario tuple
    Enum.map(scenarios, fn {name, concurrency, total, ports} ->
      {name, concurrency, total, ports, 1}
    end)
  end

  def apply_multiplier(scenarios, multiplier, mode) when mode in [:small, :medium] do
    iterations = max(round(multiplier), 1)

    Enum.map(scenarios, fn {name, concurrency, total, ports} ->
      {name, concurrency, total, ports, iterations}
    end)
  end

  # Large payload scenarios - keep the file_size_mb in the tuple
  def apply_multiplier(scenarios, multiplier, :large) when multiplier == 1.0 do
    Enum.map(scenarios, fn {name, file_size_mb, concurrency, num_requests, ports} ->
      {name, file_size_mb, concurrency, num_requests, ports, 1}
    end)
  end

  def apply_multiplier(scenarios, multiplier, :large) do
    # At least one pass: `round(0.25)` is 0, and `1..0` counts down, so a
    # small multiplier ran two passes and reported against a total of 0.
    iterations = max(round(multiplier), 1)

    Enum.map(scenarios, fn {name, file_size_mb, concurrency, num_requests, ports} ->
      {name, file_size_mb, concurrency, num_requests, ports, iterations}
    end)
  end
end

# Handle --list option
if opts[:list] do
  LoadTest.Scenarios.list(protocol, payload_mode, cores_override)
  System.halt(0)
end

# =============================================================================
# Main Load Test Runner
# =============================================================================

defmodule LoadTest.Runner do
  alias LoadTest.Common
  alias LoadTest.ConnectionTracker.Http1, as: Http1Tracker
  alias LoadTest.ConnectionTracker.Http2, as: Http2Tracker
  alias LoadTest.ConnectionTracker.WebSocket, as: WebSocketTracker
  alias LoadTest.Http1Client
  alias LoadTest.Http2Client
  alias LoadTest.LargeFileClient
  alias LoadTest.MockServer
  alias LoadTest.ProxySampler
  alias LoadTest.Replicates
  alias LoadTest.Scenarios
  alias LoadTest.WebSocketClient
  alias LoadTest.WebSocketMockServer

  @doc """
  Runs one protocol's scenarios end to end.

  Returns `:passed` or `:failed` — `:failed` when the nominal (non-overload)
  pass rate is below 100%. The caller turns that into the process exit code, so
  a run where the traffic never succeeded cannot be read as a clean run by
  CI or by the Observatory.
  """
  def run(protocol, opts \\ []) do
    cfg = build_run_config(protocol, opts)
    print_run_intro(cfg)

    {ports, mock_servers, base_port} = start_mock_servers_for(protocol)
    IO.puts("Target: localhost ports #{base_port}-#{base_port + length(ports) - 1}")

    Process.sleep(500)
    start_tracker(protocol)

    {proxy_available, connections_raised?} =
      check_and_configure_proxy(protocol, cfg.payload_mode)

    cfg = Map.put(cfg, :cap_connections?, proxy_available and not connections_raised?)
    pipeline = if proxy_available, do: setup_pipeline_axes(cfg, ports), else: %{}
    cfg = Map.put(cfg, :compiled_version, pipeline[:compiled_version])
    scenarios = build_scenarios(cfg)

    show_scenario_summary(scenarios, cfg)

    if cfg.warmup_rounds > 0 do
      run_warmup_phase(protocol, cfg, ports, proxy_available)
    end

    results =
      run_scenarios(
        scenarios,
        protocol,
        cfg.title,
        proxy_available,
        ports,
        cfg.delay_ms,
        cfg.http_methods,
        cfg.payload_mode,
        cfg
      )

    pass_status =
      display_results(
        protocol,
        results,
        proxy_available,
        base_port,
        length(ports),
        cfg.show_summary,
        cfg.payload_mode
      )

    save_json_results(cfg.report_label, results, cfg.payload_mode, report_axes(cfg))

    if mock_servers, do: MockServer.stop(mock_servers)
    teardown_pipeline_axes(pipeline)
    if proxy_available, do: reset_tenant_settings()

    pass_status =
      if proxy_available and check_ceilings(results, cfg.ceilings) == :exceeded,
        do: :failed,
        else: pass_status

    case pass_status do
      :passed ->
        IO.puts("\n✅ #{cfg.title} Load test completed")

      :failed ->
        IO.puts(
          "\n❌ #{cfg.title} Load test FAILED — nominal pass rate below 100% or a proxy-node ceiling exceeded"
        )
    end

    pass_status
  end

  # A ceiling is judged on the worst replicate of each scenario: a bound that
  # holds on average is not a bound.
  defp check_ceilings(results, ceilings) do
    violations =
      for {name, _concurrency, _total, _ports, _direct, proxy} <- results,
          violation <- ProxySampler.violations(proxy && proxy[:proxy_node], ceilings) do
        {name, violation}
      end

    if violations == [] do
      :ok
    else
      IO.puts("\n#{IO.ANSI.red()}Proxy-node ceilings exceeded:#{IO.ANSI.reset()}")
      Enum.each(violations, fn {name, violation} -> IO.puts("  ✗ #{name}: #{violation}") end)
      :exceeded
    end
  end

  defp build_run_config(protocol, opts) do
    %{
      protocol: protocol,
      scenario_filter: Keyword.get(opts, :scenario_filter),
      request_multiplier: Keyword.get(opts, :request_multiplier, 1.0),
      warmup_rounds: Keyword.get(opts, :warmup_rounds, 0),
      delay_ms: Keyword.get(opts, :delay_ms, 0),
      payload_mode: Keyword.get(opts, :payload_mode, :small),
      http_methods: Keyword.get(opts, :http_methods, [:get]),
      show_summary: Keyword.get(opts, :show_summary, false),
      cores_override: Keyword.get(opts, :cores_override),
      replicates: max(Keyword.get(opts, :replicates, 1), 1),
      sampler_enabled: Keyword.get(opts, :sampler_enabled, true),
      sample_interval_ms: Keyword.get(opts, :sample_interval_ms, 250),
      ceilings: Keyword.get(opts, :ceilings, []),
      is_passthrough: protocol in [:http_passthrough, :https_passthrough],
      # Names the JSON report and its "protocol" field. Ingress variants share
      # a protocol but MUST NOT share a label — the Observatory attributes
      # metrics by matching <label>_<timestamp>.json.
      report_label: Keyword.get(opts, :report_label) || to_string(protocol),
      title: protocol_title(protocol) <> ingress_suffix(),
      pipeline_axes?: Keyword.get(opts, :pipeline_axes?, false),
      door: Keyword.get(opts, :door, :forward),
      pipeline_profile: Keyword.get(opts, :pipeline_profile, "none"),
      large_table: Keyword.get(opts, :large_table, :shared),
      pipeline_mode: Keyword.get(opts, :pipeline_mode, "interpreted"),
      record_execution: Keyword.get(opts, :record_execution, true),
      held_budget_mb: Keyword.get(opts, :held_budget_mb)
    }
  end

  # A pipeline run at -P large takes the shared table, whatever its
  # profile, so profiles compare with each other and with `none`. With
  # `--large-table stress` a body profile takes its own table instead
  # (L-1, L-2, L-7, the JSON path ones) and any other profile the
  # protocol's. A run with no pipeline axes keeps the protocol's.
  defp profile_scenarios(_protocol, :large, %{pipeline_axes?: true, large_table: :shared}),
    do: Scenarios.for_pipeline_large()

  defp profile_scenarios(protocol, :large, %{pipeline_axes?: true, pipeline_profile: profile})
       when profile in ~w(transform:stream transform:full script:stream script:full
                          javascript:full lua54:full wasm:full javascript:full@port
                          lua54:full@port wasm:full@port large_body:request json_index:auto
                          json_index:off json_index:always json_write:auto json_write:off
                          validate:split validate:whole script_json:decode script_json:json),
       do: Scenarios.for_profile_large(protocol, profile)

  defp profile_scenarios(protocol, payload_mode, _cfg),
    do: Scenarios.get_scenarios(protocol, payload_mode)

  # A proxy built from code older than the pipeline axes answers the install
  # with a bare `:undef`; say which node it was and how to pick another
  # before the tenant is touched.
  defp ensure_pipeline_profiles!(node) do
    case :rpc.call(node, Code, :ensure_loaded?, [Alternera.Testing.PipelineProfiles]) do
      true ->
        :ok

      false ->
        abort!(
          "the proxy on #{node} has no pipeline profiles (Alternera.Testing.PipelineProfiles " <>
            "is not in its code); it runs a build without them, or PROXY_NODE names the wrong " <>
            "proxy (set PROXY_NODE, PROXY_PORT and PHOENIX_PORT to the one you mean)"
        )

      other ->
        abort!("cannot check the proxy on #{node} for pipeline profiles: #{inspect(other)}")
    end
  end

  # The reverse site has one fixed upstream, the first mock port.
  defp one_port_at_the_reverse_door(scenarios, :forward), do: scenarios

  defp one_port_at_the_reverse_door(scenarios, :reverse) do
    Enum.map(scenarios, fn
      {name, concurrency, total, _ports, iterations} ->
        {name, concurrency, total, 1, iterations}

      {name, size_mb, concurrency, total, _ports, iterations} ->
        {name, size_mb, concurrency, total, 1, iterations}
    end)
  end

  ## ── pipeline axes (spec 047) ───────────────────────────────────────────

  # The reverse site, then the pipeline profile, over RPC. Either failing
  # aborts the run: numbers taken without the setup they are labelled with
  # would be filed under the wrong name.
  defp setup_pipeline_axes(%{pipeline_axes?: false, held_budget_mb: nil}, _ports), do: %{}

  defp setup_pipeline_axes(cfg, ports) do
    node = LoadTest.Common.proxy_node()
    true = LoadTest.Common.connect_proxy(node) || abort!("cannot reach the proxy node #{node}")
    ensure_pipeline_profiles!(node)
    mock = mock_upstream(cfg.protocol, hd(ports))

    site = if cfg.door == :reverse, do: put_up_reverse_site(node, mock)

    tenant_id =
      case :rpc.call(node, Alternera.Testing.LoadTestSetup, :get_tenant, []) do
        {:ok, %{id: id}} -> id
        other -> abort!("no Load Test tenant: #{inspect(other)}")
      end

    service_url = "#{mock.scheme}://#{mock.host}:#{mock.port}/health"
    # The profile pipelines match the host the traffic names, as a real
    # pipeline names its API's host: the site's at the reverse door.
    host = if site, do: site.host, else: LoadTest.Common.target_host()

    case :rpc.call(
           node,
           Alternera.Testing.PipelineProfiles,
           :install,
           [
             tenant_id,
             cfg.pipeline_profile,
             cfg.pipeline_mode,
             [service_url: service_url, host: host, record_execution: cfg.record_execution]
           ],
           120_000
         ) do
      {:ok, %{pipeline_ids: ids, compiled_version: version}} ->
        IO.puts(
          "✅ Pipeline profile #{cfg.pipeline_profile} (#{cfg.pipeline_mode}): " <>
            "#{length(ids)} pipeline(s)#{if version, do: ", compiled version #{version}", else: ""}"
        )

        %{
          site: site,
          compiled_version: version,
          budget: put_held_budget(node, cfg.held_budget_mb)
        }

      other ->
        if site,
          do: :rpc.call(node, Alternera.Testing.LoadTestSetup, :restore_reverse, [site], 60_000)

        abort!("could not install pipeline profile #{cfg.pipeline_profile}: #{inspect(other)}")
    end
  end

  defp put_up_reverse_site(node, mock) do
    case :rpc.call(
           node,
           Alternera.Testing.LoadTestSetup,
           :enable_reverse_for_run,
           [mock, self()],
           60_000
         ) do
      {:ok, site} ->
        LoadTest.Setup.configure_reverse_site(site)
        IO.puts("✅ Reverse door: #{site.host} → #{mock.scheme}://#{mock.host}:#{mock.port}")
        site

      other ->
        abort!("could not put up the reverse site: #{inspect(other)}")
    end
  end

  defp teardown_pipeline_axes(pipeline) do
    node = LoadTest.Common.proxy_node()

    if site = pipeline[:site] do
      LoadTest.Setup.configure_reverse_site(nil)

      case :rpc.call(node, Alternera.Testing.LoadTestSetup, :restore_reverse, [site], 60_000) do
        :ok -> IO.puts("✅ Reverse site removed")
        other -> IO.puts("⚠️  Reverse site teardown: #{inspect(other)} — the next run reclaims it")
      end
    end

    if before = pipeline[:budget] do
      :rpc.call(node, Alternera.Testing.PipelineProbe, :set_budget_limit, [before])
      IO.puts("✅ Held-bytes budget put back to #{div(before, 1_048_576)} MiB")
    end
  end

  # L-3: a smaller held-bytes budget for the run. The limit before is what
  # the teardown puts back; the tenant reset puts the configured one back
  # if the run dies first.
  defp put_held_budget(_node, nil), do: nil

  defp put_held_budget(node, mb) do
    case :rpc.call(node, Alternera.Testing.PipelineProbe, :set_budget_limit, [mb * 1_048_576]) do
      {:ok, before} ->
        IO.puts("✅ Held-bytes budget cut to #{mb} MiB for the run")
        before

      other ->
        abort!("could not set the held-bytes budget: #{inspect(other)}")
    end
  end

  # Where the run's first mock server answers: the reverse site's upstream
  # and the request_step profile's service.
  defp mock_upstream(protocol, port) do
    scheme = if mock_server_protocol(protocol) in [:http, :h2c], do: "http", else: "https"
    %{scheme: scheme, host: "localhost", port: port}
  end

  defp abort!(message) do
    IO.puts("\n#{IO.ANSI.red()}Error: #{message}#{IO.ANSI.reset()}")
    reset_tenant_settings()
    System.halt(1)
  end

  defp report_axes(%{pipeline_axes?: false}), do: %{}

  defp report_axes(cfg) do
    %{
      door: to_string(cfg.door),
      pipeline_profile: cfg.pipeline_profile,
      mode: cfg.pipeline_mode,
      record_execution: cfg.record_execution,
      compiled_version: cfg[:compiled_version]
    }
  end

  defp print_run_intro(cfg) do
    mode_suffix =
      case cfg.payload_mode do
        :large -> " (Large File)"
        :medium -> " (Medium ~73KB)"
        :small -> ""
      end

    methods_str = Enum.map_join(cfg.http_methods, ", ", &String.upcase(to_string(&1)))
    IO.puts("\n🚀 Alternera #{cfg.title} Load Test#{mode_suffix}")
    IO.puts(String.duplicate("=", 60))
    IO.puts("HTTP Methods: #{methods_str}")

    if cfg.is_passthrough do
      IO.puts("Mode: PASSTHROUGH (traffic not recorded to database)")
    end

    if cfg.delay_ms > 0 do
      IO.puts("Delay: #{cfg.delay_ms}ms between requests (realistic load simulation)")
    else
      IO.puts("Delay: disabled (stress test mode)")
    end

    if cfg.replicates > 1 do
      IO.puts("Replicates: #{cfg.replicates} per scenario (mean ± stddev reported)")
    end

    if cfg.protocol == :http2 do
      IO.puts("Testing HTTP/2 client → proxy connections using Mint")
    end

    if cfg.protocol == :http2c do
      IO.puts("Testing HTTP/2 cleartext (h2c) client → proxy connections using Mint")
    end
  end

  defp start_mock_servers_for(protocol) do
    mock_protocol = mock_server_protocol(protocol)

    {ports, mock_servers} =
      cond do
        mock_protocol == :websocket ->
          {:ok, ports} = WebSocketMockServer.start()
          {ports, nil}

        mock_protocol == :websocket_tls ->
          {:ok, ports} = WebSocketMockServer.start(tls: true)
          {ports, nil}

        true ->
          {:ok, ports, servers} = MockServer.start(mock_protocol)
          {ports, servers}
      end

    base_port =
      if mock_protocol in [:websocket, :websocket_tls] do
        WebSocketMockServer.default_base_port()
      else
        MockServer.default_base_port(mock_protocol)
      end

    {ports, mock_servers, base_port}
  end

  # Requests in flight on each HTTP/2 connection of a small-payload run, the
  # size of the proxy's HTTP/1.1 pool per origin.
  @h2_requests_in_flight 16

  @h2_inbound_protocols [:http2, :http2c, :http2_http1, :https2_https1]

  # Left alone, a connection starts at 10 streams and the proxy raises it to
  # 128 after about four seconds when there are few: the load would change in
  # the middle of a scenario.
  defp configure_http2_streams(protocol, :small) when protocol in @h2_inbound_protocols,
    do: rpc_proxy_limit(:hold_http2_streams, @h2_requests_in_flight)

  # The larger payloads have many connections and their tables were tuned with
  # the proxy's own limit; the bridge starts them at the tenant's pool size.
  defp configure_http2_streams(protocol, _payload_mode)
       when protocol in [:http2_http1, :https2_https1] do
    pool_size = get_tenant_http1_pool_size()
    if pool_size, do: rpc_proxy_limit(:configure_http2_initial_max_streams, pool_size)
  end

  defp configure_http2_streams(_protocol, _payload_mode), do: :ok

  defp check_and_configure_proxy(protocol, payload_mode) do
    proxy_available = Common.check_proxy()

    if not proxy_available do
      IO.puts("⚠️  Warning: Proxy server not running on port #{Common.proxy_port()}")
      IO.puts("   Only direct tests will be run")
    end

    if proxy_available do
      configure_tenant_for_protocol(protocol)
      configure_http2_streams(protocol, payload_mode)
      {true, rpc_proxy_limit(:raise_connections_per_ip, Scenarios.max_concurrency())}
    else
      {false, false}
    end
  end

  defp build_scenarios(cfg) do
    scenarios =
      cfg.protocol
      |> profile_scenarios(cfg.payload_mode, cfg)
      |> Scenarios.filter(cfg.scenario_filter)
      |> Scenarios.scale_for_cores(cfg.protocol, cfg.cores_override, cfg.payload_mode)
      |> then(&if(cfg.cap_connections?, do: Scenarios.cap_at_default_connections(&1), else: &1))
      |> Scenarios.apply_multiplier(cfg.request_multiplier, cfg.payload_mode)
      |> one_port_at_the_reverse_door(cfg.door)

    if scenarios == [] do
      IO.puts(
        "\n#{IO.ANSI.red()}Error: No scenarios matched the filter '#{cfg.scenario_filter}'#{IO.ANSI.reset()}"
      )

      IO.puts("Use --list to see available scenarios")

      if cfg.scenario_filter && Regex.match?(~r/\b[6-9]\b/, cfg.scenario_filter) do
        IO.puts("")

        IO.puts(
          "Note: byte-faithful scenarios 6–9 are standalone scripts, not run via this harness."
        )

        IO.puts("See load_test/scenarios/README.md for invocation.")
      end

      System.halt(1)
    end

    scenarios
  end

  defp show_scenario_summary(scenarios, cfg) do
    total_label = total_request_label(scenarios, cfg.payload_mode)
    IO.puts("\n📊 Running #{length(scenarios)} scenario(s), #{total_label}...")

    if cfg.request_multiplier != 1.0 do
      IO.puts(
        "   (Multiplier: #{cfg.request_multiplier}x = #{round(cfg.request_multiplier)} iterations per scenario)"
      )
    end

    IO.puts(String.duplicate("-", 60))
  end

  defp total_request_label(scenarios, :large) do
    total_mb =
      Enum.reduce(scenarios, 0, fn {_, file_size_mb, _concurrency, num_requests, _ports,
                                    iterations},
                                   acc ->
        acc + file_size_mb * num_requests * iterations
      end)

    "#{total_mb}MB to transfer"
  end

  defp total_request_label(scenarios, _mode) do
    total_requests =
      Enum.reduce(scenarios, 0, fn {_, _, total, _, iterations}, acc ->
        acc + total * iterations
      end)

    "#{total_requests} total requests"
  end

  defp run_warmup_phase(protocol, cfg, ports, proxy_available) do
    all_scenarios = Scenarios.for_protocol(protocol)

    warmup_scenario =
      if cfg.scenario_filter do
        Scenarios.filter(all_scenarios, cfg.scenario_filter) |> List.last()
      else
        Enum.at(all_scenarios, -2) || List.last(all_scenarios)
      end

    {warmup_name, warmup_concurrency, warmup_total, warmup_num_ports} = warmup_scenario
    total_warmup_requests = warmup_total * cfg.warmup_rounds

    IO.puts("\n🔥 Warming up: #{cfg.warmup_rounds} round(s) using #{warmup_name} settings")

    IO.puts(
      "   #{total_warmup_requests} requests (#{warmup_total}/round), concurrency: #{warmup_concurrency}, ports: #{warmup_num_ports}"
    )

    if proxy_available do
      IO.puts("   └─ Warming up proxy...")

      # Warmup traffic carries the run's axes like any scenario, under the
      # scenario name "warmup", so Search can find it (`load_test_scenario
      # eq warmup`) or exclude it, and pipeline runs can tell it apart by
      # profile. `size` is the run's, not the warmup's: warmup always sends
      # small GETs, which `methods` says.
      set_scenario_context("warmup", warmup_concurrency, %{
        protocol: protocol,
        payload_mode: cfg.payload_mode,
        http_methods: [:get],
        pipeline_tags: pipeline_tags(cfg)
      })

      run_scenario(
        protocol,
        warmup_concurrency,
        warmup_total,
        warmup_num_ports,
        cfg.warmup_rounds,
        :proxy,
        ports,
        0,
        [:get],
        :small
      )

      Common.set_scenario_context(nil)
    else
      IO.puts("   └─ Skipping warmup (proxy not available)")
    end

    reset_tracker(protocol)
    reset_server_metrics(protocol)
    :erlang.garbage_collect()

    cleanup_delay = if warmup_concurrency >= 500, do: 3000, else: 1000
    IO.puts("   └─ Waiting #{cleanup_delay}ms for socket cleanup...")
    Process.sleep(cleanup_delay)

    IO.puts("   ✓ Warmup complete, starting measured tests...")
    IO.puts(String.duplicate("-", 60))
  end

  defp configure_tenant_for_protocol(protocol) do
    if Node.alive?() do
      server_node = LoadTest.Common.proxy_node()

      case LoadTest.Common.connect_proxy(server_node) do
        true ->
          result =
            :rpc.call(
              server_node,
              Alternera.Testing.LoadTestSetup,
              :configure_for_protocol,
              [protocol]
            )

          case result do
            {:ok, _tenant} ->
              IO.puts("✅ Tenant configured for #{protocol}")

            {:error, reason} ->
              IO.puts("⚠️  Failed to configure tenant: #{inspect(reason)}")

            {:badrpc, reason} ->
              IO.puts("⚠️  RPC error configuring tenant: #{inspect(reason)}")
          end

        _ ->
          IO.puts("⚠️  Could not connect to server to configure tenant")
      end
    else
      IO.puts("⚠️  Distribution not started - cannot configure tenant")
    end
  rescue
    e ->
      IO.puts("⚠️  Error configuring tenant: #{inspect(e)}")
  end

  defp get_tenant_http1_pool_size do
    if Node.alive?() do
      server_node = LoadTest.Common.proxy_node()

      case LoadTest.Common.connect_proxy(server_node) do
        true ->
          case :rpc.call(
                 server_node,
                 Alternera.Testing.LoadTestSetup,
                 :get_tenant,
                 []
               ) do
            {:ok, tenant} when not is_nil(tenant) ->
              fetch_streaming_h1_pool_size(server_node, tenant.id)

            _ ->
              nil
          end

        _ ->
          nil
      end
    end
  rescue
    e ->
      IO.puts("⚠️  Error getting tenant pool size: #{inspect(e)}")
      nil
  end

  # The streaming H2->H1 bridge sizes its per-origin pools from
  # streaming_h1_pool_size (H1ConnectionPool default 16), NOT the legacy
  # http1_pool_size. Reading the legacy setting here (=100 for the Load Test
  # tenant) made the client advertise 6x the bridge's real per-origin capacity
  # from the first request.
  defp fetch_streaming_h1_pool_size(server_node, tenant_id) do
    case :rpc.call(server_node, Alternera.SettingsCache, :get_settings, [tenant_id]) do
      {:badrpc, _} -> nil
      %{streaming_h1_pool_size: size} when is_integer(size) and size > 0 -> size
      %{} -> 16
      _ -> nil
    end
  end

  # Returns whether the proxy took the limit.
  defp rpc_proxy_limit(function, limit) do
    if Node.alive?() do
      server_node = LoadTest.Common.proxy_node()

      case LoadTest.Common.connect_proxy(server_node) do
        true ->
          result =
            :rpc.call(
              server_node,
              Alternera.Testing.LoadTestSetup,
              function,
              [limit]
            )

          case result do
            :ok ->
              IO.puts("✅ Proxy limit for the run: #{limit} (#{function})")
              true

            {:error, reason} ->
              IO.puts("⚠️  Failed to set a proxy limit: #{inspect(reason)}")
              false

            {:badrpc, reason} ->
              IO.puts("⚠️  RPC error setting a proxy limit: #{inspect(reason)}")
              false
          end

        _ ->
          IO.puts("⚠️  Could not connect to server to set a proxy limit")
          false
      end
    else
      false
    end
  rescue
    e ->
      IO.puts("⚠️  Error setting a proxy limit: #{inspect(e)}")
      false
  end

  defp reset_tenant_settings do
    if Node.alive?() do
      server_node = LoadTest.Common.proxy_node()

      case LoadTest.Common.connect_proxy(server_node) do
        true ->
          result =
            :rpc.call(
              server_node,
              Alternera.Testing.LoadTestSetup,
              :reset_tenant_settings,
              []
            )

          case result do
            {:ok, _tenant} ->
              IO.puts("✅ Tenant settings reset to defaults")

            {:error, reason} ->
              IO.puts("⚠️  Failed to reset tenant settings: #{inspect(reason)}")

            {:badrpc, reason} ->
              IO.puts("⚠️  RPC error resetting tenant: #{inspect(reason)}")
          end

        _ ->
          :ok
      end
    end
  rescue
    _ -> :ok
  end

  # Ingress mode is not part of the protocol name, so the title has to say it
  # — otherwise two runs whose only difference is the proxy leg print
  # identical headers.
  defp ingress_suffix do
    case LoadTest.Setup.proxy_ingress() do
      :none -> ""
      :tls -> " over TLS to proxy"
      :mtls -> " over mTLS to proxy"
    end
  end

  defp protocol_title(:http), do: "HTTP"
  defp protocol_title(:https), do: "HTTPS"
  defp protocol_title(:http2), do: "HTTP/2 Inbound"
  defp protocol_title(:http2c), do: "HTTP/2 Cleartext (h2c)"
  defp protocol_title(:http1_http2), do: "HTTP/1 → HTTP/2 Outbound"
  defp protocol_title(:http2_http1), do: "HTTP/2 → HTTP/1 Outbound"
  defp protocol_title(:https1_https2), do: "HTTPS/1 → HTTP/2 Outbound"
  defp protocol_title(:https2_https1), do: "HTTPS/2 → HTTP/1 Outbound"
  defp protocol_title(:websocket), do: "WebSocket"
  defp protocol_title(:websocket_tls), do: "WebSocket TLS (wss)"
  defp protocol_title(:http_passthrough), do: "HTTP Passthrough"
  defp protocol_title(:https_passthrough), do: "HTTPS Passthrough"

  # Maps protocols to the mock server protocol they need
  # http1_http2: h2c (HTTP/2 cleartext) outbound → h2c mock servers
  # http2_http1: Plain HTTP/1.1 outbound → HTTP mock servers
  # https2_https1: HTTPS/1.1 outbound → HTTPS mock servers
  defp mock_server_protocol(:http_passthrough), do: :http
  defp mock_server_protocol(:https_passthrough), do: :https
  # h2c (HTTP/2 cleartext) outbound
  defp mock_server_protocol(:http1_http2), do: :h2c
  # Plain HTTP/1.1 outbound (no TLS)
  defp mock_server_protocol(:http2_http1), do: :http
  # HTTPS/1.1 outbound
  defp mock_server_protocol(:https2_https1), do: :https
  # HTTP/2 cleartext: h2c mock servers (no TLS)
  defp mock_server_protocol(:http2c), do: :h2c
  defp mock_server_protocol(protocol), do: protocol

  defp start_tracker(:http) do
    Http1Tracker.start_link()
    Http1Tracker.attach_telemetry()
  end

  defp start_tracker(:https) do
    Http1Tracker.start_link()
    Http1Tracker.attach_telemetry()
  end

  defp start_tracker(:https1_https2) do
    Http1Tracker.start_link()
    Http1Tracker.attach_telemetry()
  end

  defp start_tracker(:http1_http2) do
    Http1Tracker.start_link()
    Http1Tracker.attach_telemetry()
  end

  defp start_tracker(:http2_http1) do
    # Direct test uses Http1Client, proxy test uses Http2Client
    Http1Tracker.start_link()
    Http1Tracker.attach_telemetry()
    Http2Tracker.start_link()
    Http2Tracker.attach_telemetry()
  end

  defp start_tracker(:https2_https1) do
    # Direct test uses Http1Client (HTTPS/1.1 baseline), proxy test uses Http2Client
    Http1Tracker.start_link()
    Http1Tracker.attach_telemetry()
    Http2Tracker.start_link()
    Http2Tracker.attach_telemetry()
  end

  defp start_tracker(:http2) do
    Http2Tracker.start_link()
    Http2Tracker.attach_telemetry()
  end

  defp start_tracker(:http2c) do
    Http2Tracker.start_link()
    Http2Tracker.attach_telemetry()
  end

  defp start_tracker(:websocket) do
    WebSocketTracker.start_link()
    WebSocketTracker.attach_telemetry()
  end

  defp start_tracker(:websocket_tls) do
    WebSocketTracker.start_link()
    WebSocketTracker.attach_telemetry()
  end

  defp start_tracker(:http_passthrough) do
    Http1Tracker.start_link()
    Http1Tracker.attach_telemetry()
  end

  defp start_tracker(:https_passthrough) do
    Http1Tracker.start_link()
    Http1Tracker.attach_telemetry()
  end

  defp reset_tracker(:http), do: Http1Tracker.reset()
  defp reset_tracker(:https), do: Http1Tracker.reset()
  defp reset_tracker(:https1_https2), do: Http1Tracker.reset()
  defp reset_tracker(:http1_http2), do: Http1Tracker.reset()

  defp reset_tracker(:http2_http1) do
    Http1Tracker.reset()
    Http2Tracker.reset()
  end

  defp reset_tracker(:https2_https1), do: Http2Tracker.reset()
  defp reset_tracker(:http2), do: Http2Tracker.reset()
  defp reset_tracker(:http2c), do: Http2Tracker.reset()
  defp reset_tracker(:websocket), do: WebSocketTracker.reset()
  defp reset_tracker(:websocket_tls), do: WebSocketTracker.reset()
  defp reset_tracker(:http_passthrough), do: Http1Tracker.reset()
  defp reset_tracker(:https_passthrough), do: Http1Tracker.reset()

  defp reset_server_metrics(protocol) do
    # Reset PerformanceMetrics on the Phoenix server via RPC
    # Distribution should already be started by the shell script
    if Node.alive?() do
      server_node = LoadTest.Common.proxy_node()

      case LoadTest.Common.connect_proxy(server_node) do
        true ->
          # Configure protocol settings (including HTTP/2 max_concurrent_streams)
          :rpc.call(
            server_node,
            Alternera.Testing.LoadTestSetup,
            :configure_for_protocol,
            [protocol]
          )

          :rpc.call(server_node, Alternera.Telemetry.PerformanceMetrics, :disable, [])
          :rpc.call(server_node, Alternera.Telemetry.PerformanceMetrics, :enable, [])
          # Hold metrics to accumulate across periodic flushes (load tests can take > 60s)
          :rpc.call(server_node, Alternera.Telemetry.PerformanceMetrics, :hold_metrics, [])
          IO.puts("   └─ Server metrics reset (holding across flushes)")

        _ ->
          :ok
      end
    end
  rescue
    _ -> :ok
  end

  # =============================================================================
  # Scenario Runners
  # =============================================================================

  defp run_scenarios(
         scenarios,
         protocol,
         title,
         proxy_available,
         ports,
         delay_ms,
         http_methods,
         payload_mode,
         cfg
       ) do
    ctx = %{
      protocol: protocol,
      title: title,
      proxy_available: proxy_available,
      ports: ports,
      delay_ms: delay_ms,
      http_methods: http_methods,
      payload_mode: payload_mode,
      replicates: cfg.replicates,
      sampler_opts: [enabled: cfg.sampler_enabled, interval_ms: cfg.sample_interval_ms],
      pipeline_tags: pipeline_tags(cfg)
    }

    Enum.map(scenarios, &run_one_scenario(&1, ctx))
  end

  defp run_one_scenario(scenario, ctx) do
    {name, file_size_mb, concurrency, total, num_ports, iterations} =
      unpack_scenario(scenario, ctx.payload_mode)

    effective_total = total * iterations

    print_scenario_header(
      name,
      file_size_mb,
      concurrency,
      total,
      num_ports,
      iterations,
      ctx.payload_mode
    )

    # Direct and proxy alternate INSIDE each replicate, so whatever drifts
    # between replicates hits both sides of a pair (Replicates.paired_overhead/4).
    runs =
      for replicate <- 1..ctx.replicates do
        if ctx.replicates > 1, do: IO.puts("   ── replicate #{replicate}/#{ctx.replicates}")
        run_one_replicate(name, file_size_mb, concurrency, total, num_ports, iterations, ctx)
      end

    direct_results = runs |> Enum.map(&elem(&1, 0)) |> Replicates.aggregate()

    proxy_results =
      if ctx.proxy_available do
        runs
        |> Enum.map(&elem(&1, 1))
        |> Replicates.aggregate()
        |> Map.put(:proxy_node, aggregate_node_summaries(Enum.map(runs, &elem(&1, 2))))
      end

    {name, concurrency, effective_total, num_ports, direct_results, proxy_results}
  end

  # Ceilings judge the worst replicate; the CPU figures are compared, so they
  # carry the mean and its spread instead.
  defp aggregate_node_summaries(summaries) do
    case ProxySampler.worst(summaries) do
      nil ->
        nil

      worst ->
        spread = ProxySampler.cpu_spread(summaries)

        spread
        |> Enum.reduce(worst, fn {field, %{mean: mean}}, acc -> Map.put(acc, field, mean) end)
        |> Map.put(:cpu_spread, spread)
    end
  end

  defp run_one_replicate(name, file_size_mb, concurrency, total, num_ports, iterations, ctx) do
    set_scenario_context(name, concurrency, ctx)

    direct_results =
      run_scenario_mode(:direct, file_size_mb, concurrency, total, num_ports, iterations, ctx)

    {proxy_results, node_summary} =
      if ctx.proxy_available do
        IO.puts("   └─ #{proxy_label(ctx.protocol)}")
        set_scenario_context(name, concurrency, ctx)

        ProxySampler.measure(
          fn ->
            run_scenario_mode(
              :proxy,
              file_size_mb,
              concurrency,
              total,
              num_ports,
              iterations,
              ctx
            )
          end,
          ctx.sampler_opts
        )
      else
        {nil, nil}
      end

    Common.set_scenario_context(nil)

    show_error_summary(direct_results, proxy_results)
    if iterations > 1, do: Common.print_over_time(proxy_results)
    cleanup_after_scenario(concurrency, ctx.payload_mode)

    # Read again once the sockets are gone: growth that outlives the cleanup
    # window is retention, not a peak. The same reading closes the CPU account,
    # so work the proxy deferred past the traffic is charged to these requests.
    node_summary =
      node_summary
      |> ProxySampler.settle()
      |> ProxySampler.per_request(served_requests(proxy_results, total * iterations))

    if ctx.replicates > 1, do: ProxySampler.print(node_summary)

    {direct_results, proxy_results, node_summary}
  end

  # Requests the proxy actually served: what the CPU is divided by.
  defp served_requests(%{success_rate: rate}, attempted) when is_number(rate),
    do: round(attempted * rate / 100)

  defp served_requests(_results, _attempted), do: nil

  defp print_scenario_header(
         name,
         file_size_mb,
         concurrency,
         total,
         num_ports,
         iterations,
         :large
       ) do
    iter_info = if iterations > 1, do: " x#{iterations} iterations", else: ""
    total_mb = file_size_mb * total * iterations

    IO.puts(
      "\n🔄 Testing: #{name} (#{file_size_mb}MB files, #{concurrency} concurrent, #{total} req#{iter_info} = #{total_mb}MB total, #{num_ports} ports)"
    )
  end

  defp print_scenario_header(
         name,
         _file_size_mb,
         concurrency,
         total,
         num_ports,
         iterations,
         _mode
       ) do
    iter_info = if iterations > 1, do: " x#{iterations} iterations", else: ""

    IO.puts(
      "\n🔄 Testing: #{name} (#{concurrency} concurrent, #{total} req/iter#{iter_info} = #{total * iterations} total, #{num_ports} ports)"
    )
  end

  # The key names become `x-load-test-<key>` request headers, and the Search
  # page matches seven of them as first-class fields (`load_test_run_id`,
  # `load_test_protocol`, `load_test_size`, `load_test_scenario`,
  # `load_test_door`, `load_test_pipeline_profile`, `load_test_pipeline_mode`
  # in `Alternera.Search.Fields.HttpExchange`). `size` is spelled the way the
  # Observatory labels the column; it was `payload` until 2026-09-20, and the
  # search field still matches the old key so older runs stay findable.
  defp set_scenario_context(name, concurrency, ctx) do
    %{
      protocol: ctx.protocol,
      scenario: name,
      size: ctx.payload_mode,
      concurrency: concurrency,
      methods: Enum.map_join(ctx.http_methods, ",", &to_string/1)
    }
    |> Map.merge(ctx.pipeline_tags)
    |> Common.set_scenario_context()
  end

  # A pipeline run's axes, as scenario-context keys: every request then
  # carries `x-load-test-door`, `x-load-test-pipeline-profile` and
  # `x-load-test-pipeline-mode`, which the Search page matches as the
  # `load_test_door`, `load_test_pipeline_profile` and
  # `load_test_pipeline_mode` fields. A run without pipeline axes sends
  # none of them, as before.
  defp pipeline_tags(%{pipeline_axes?: false}), do: %{}

  defp pipeline_tags(cfg) do
    %{
      "door" => cfg.door,
      "pipeline-profile" => cfg.pipeline_profile,
      "pipeline-mode" => cfg.pipeline_mode
    }
  end

  defp run_scenario_mode(:direct, file_size_mb, concurrency, total, num_ports, iterations, ctx) do
    IO.puts("   └─ #{direct_label(ctx.protocol, ctx.title)} connection...")
    invoke_scenario(file_size_mb, concurrency, total, num_ports, iterations, :direct, ctx)
  end

  defp run_scenario_mode(:proxy, file_size_mb, concurrency, total, num_ports, iterations, ctx) do
    invoke_scenario(file_size_mb, concurrency, total, num_ports, iterations, :proxy, ctx)
  end

  defp invoke_scenario(file_size_mb, concurrency, total, num_ports, iterations, mode, ctx) do
    if ctx.payload_mode == :large do
      run_large_scenario(
        ctx.protocol,
        file_size_mb,
        concurrency,
        total,
        num_ports,
        iterations,
        mode,
        ctx.ports,
        ctx.delay_ms,
        ctx.http_methods
      )
    else
      run_scenario(
        ctx.protocol,
        concurrency,
        total,
        num_ports,
        iterations,
        mode,
        ctx.ports,
        ctx.delay_ms,
        ctx.http_methods,
        ctx.payload_mode
      )
    end
  end

  defp direct_label(:http2, _title), do: "Direct HTTP/2"
  defp direct_label(:http2c, _title), do: "Direct HTTP/2 cleartext"
  defp direct_label(:http2_http1, _title), do: "Direct HTTP/1.1"
  defp direct_label(:https2_https1, _title), do: "Direct HTTPS/1.1"
  defp direct_label(:websocket, _title), do: "Direct WebSocket"
  defp direct_label(:websocket_tls, _title), do: "Direct WebSocket (TLS)"
  defp direct_label(_protocol, title), do: "Direct #{title}"

  defp proxy_label(:http), do: "Through proxy..."
  defp proxy_label(:https), do: "Through proxy (CONNECT tunnel)..."
  defp proxy_label(:https1_https2), do: "Through proxy (HTTPS/1 → HTTP/2 outbound)..."
  defp proxy_label(:http1_http2), do: "Through proxy (HTTP/1 → HTTP/2 outbound)..."
  defp proxy_label(:http2_http1), do: "HTTP/2 through proxy (→ HTTP/1 outbound)..."
  defp proxy_label(:https2_https1), do: "HTTP/2 through proxy (HTTPS → HTTP/1 outbound)..."
  defp proxy_label(:http2), do: "HTTP/2 through proxy to mock servers..."
  defp proxy_label(:http2c), do: "HTTP/2 cleartext (h2c) through proxy to h2c mock servers..."
  defp proxy_label(:websocket), do: "WebSocket through proxy (CONNECT tunnel)..."

  defp proxy_label(:websocket_tls),
    do: "WebSocket TLS through proxy (CONNECT-MITM + inner TLS handshake)..."

  defp proxy_label(:http_passthrough), do: "Through proxy (passthrough, no recording)..."
  defp proxy_label(:https_passthrough), do: "Through proxy (CONNECT tunnel, passthrough)..."

  defp cleanup_after_scenario(concurrency, :large) do
    cleanup_ms = max(3000, concurrency * 20)
    IO.puts("      Waiting #{div(cleanup_ms, 1000)}s for socket cleanup...")
    :erlang.garbage_collect()
    Process.sleep(cleanup_ms)
  end

  defp cleanup_after_scenario(concurrency, _mode), do: cleanup_between_scenarios(concurrency)

  # Unpack scenario tuples which differ between small/medium and large payload modes
  defp unpack_scenario({name, concurrency, total, num_ports, iterations}, mode)
       when mode in [:small, :medium] do
    {name, nil, concurrency, total, num_ports, iterations}
  end

  defp unpack_scenario(
         {name, file_size_mb, concurrency, num_requests, num_ports, iterations},
         :large
       ) do
    {name, file_size_mb, concurrency, num_requests, num_ports, iterations}
  end

  defp show_error_summary(direct_results, proxy_results) do
    show_errors = fn label, results ->
      if results && results.error_count > 0 do
        IO.puts(
          "      ⚠️  #{label}: #{results.error_count} errors (#{results.success_rate}% success)"
        )

        Enum.take(results.error_breakdown, 3)
        |> Enum.each(fn e ->
          msg = e.message |> to_string() |> String.slice(0, 60)
          IO.puts("         - #{e.type}: #{msg} (#{e.count}x)")
        end)
      end
    end

    show_errors.("Direct", direct_results)
    show_errors.("Proxy", proxy_results)
  end

  defp cleanup_between_scenarios(concurrency) do
    :erlang.garbage_collect()
    # Scale delay based on concurrency - higher concurrency needs more cleanup time
    # Scale cleanup time with concurrency - need enough time for TIME_WAIT sockets
    # macOS TIME_WAIT is ~60s, but we don't need full cleanup between scenarios
    # Just enough to free up ephemeral ports for next scenario
    cleanup_ms = max(2000, concurrency * 10)
    IO.puts("      Waiting #{div(cleanup_ms, 1000)}s for socket cleanup...")
    Process.sleep(cleanup_ms)
  end

  # =============================================================================
  # Small Payload Scenario Dispatch
  # =============================================================================

  defp run_scenario(
         :http,
         concurrency,
         total,
         num_ports,
         iterations,
         mode,
         ports,
         delay_ms,
         http_methods,
         payload_mode
       ) do
    Http1Client.run_scenario(
      :http,
      concurrency,
      total,
      num_ports,
      iterations,
      mode,
      ports,
      delay_ms,
      http_methods,
      payload_mode
    )
  end

  defp run_scenario(
         :https,
         concurrency,
         total,
         num_ports,
         iterations,
         mode,
         ports,
         delay_ms,
         http_methods,
         payload_mode
       ) do
    Http1Client.run_scenario(
      :https,
      concurrency,
      total,
      num_ports,
      iterations,
      mode,
      ports,
      delay_ms,
      http_methods,
      payload_mode
    )
  end

  # HTTPS1_HTTPS2 uses HTTPS client (HTTP/1.1) but proxy uses HTTP/2 outbound
  defp run_scenario(
         :https1_https2,
         concurrency,
         total,
         num_ports,
         iterations,
         mode,
         ports,
         delay_ms,
         http_methods,
         payload_mode
       ) do
    Http1Client.run_scenario(
      :https,
      concurrency,
      total,
      num_ports,
      iterations,
      mode,
      ports,
      delay_ms,
      http_methods,
      payload_mode
    )
  end

  # HTTP1_HTTP2: HTTP/1.1 client, proxy uses HTTP/2 to upstream plain HTTP servers
  # Uses plain HTTP mock servers, proxy uses h2c (HTTP/2 cleartext) for outbound
  defp run_scenario(
         :http1_http2,
         concurrency,
         total,
         num_ports,
         iterations,
         mode,
         ports,
         delay_ms,
         http_methods,
         payload_mode
       ) do
    # Plain HTTP for both direct and proxy tests
    Http1Client.run_scenario(
      :http,
      concurrency,
      total,
      num_ports,
      iterations,
      mode,
      ports,
      delay_ms,
      http_methods,
      payload_mode
    )
  end

  # HTTP2_HTTP1: HTTP/2 client to proxy, proxy uses HTTP/1.1 to upstream HTTP servers
  # Direct baseline uses HTTP/1.1 (what a user would get without the proxy)
  # Proxy test uses HTTP/2 client via h2c to proxy → HTTP/1.1 to upstream
  defp run_scenario(
         :http2_http1,
         concurrency,
         total,
         num_ports,
         iterations,
         mode,
         ports,
         delay_ms,
         http_methods,
         payload_mode
       ) do
    case mode do
      :direct ->
        # Baseline: HTTP/1.1 to HTTP upstream (what user gets without proxy)
        Http1Client.run_scenario(
          :http,
          direct_h1_concurrency(concurrency, payload_mode),
          total,
          num_ports,
          iterations,
          mode,
          ports,
          delay_ms,
          http_methods,
          payload_mode
        )

      :proxy ->
        active_ports = Enum.take(ports, num_ports)

        Http2Client.run_scenario(
          concurrency,
          total,
          iterations,
          mode,
          active_ports,
          delay_ms,
          http_methods,
          payload_mode,
          :http
        )
    end
  end

  # The proxy run of an HTTP/2 client has 16 requests in flight on each
  # connection; the direct HTTP/1.1 run needs as many connections for the two
  # to be the same load. With one each it read a sixteenth of it, and the
  # proxy came out as "faster". Medium payloads keep one: their
  # tables have hundreds of connections.
  defp direct_h1_concurrency(concurrency, :small), do: concurrency * @h2_requests_in_flight

  defp direct_h1_concurrency(concurrency, _payload_mode), do: concurrency

  # HTTPS2_HTTPS1: HTTP/2 client (over TLS) to proxy, proxy uses HTTP/1.1 to upstream HTTPS servers
  # Direct baseline uses HTTP/1.1 (what a user would get without the proxy, since upstream is HTTP/1)
  # Proxy test uses HTTP/2 client → proxy → HTTP/1.1 to upstream
  defp run_scenario(
         :https2_https1,
         concurrency,
         total,
         num_ports,
         iterations,
         mode,
         ports,
         delay_ms,
         http_methods,
         payload_mode
       ) do
    case mode do
      :direct ->
        # Baseline: HTTP/1.1 to HTTPS upstream (what user gets without proxy)
        Http1Client.run_scenario(
          :https,
          direct_h1_concurrency(concurrency, payload_mode),
          total,
          num_ports,
          iterations,
          mode,
          ports,
          delay_ms,
          http_methods,
          payload_mode
        )

      :proxy ->
        active_ports = Enum.take(ports, num_ports)

        Http2Client.run_scenario(
          concurrency,
          total,
          iterations,
          mode,
          active_ports,
          delay_ms,
          http_methods,
          payload_mode
        )
    end
  end

  defp run_scenario(
         :http2,
         concurrency,
         total,
         num_ports,
         iterations,
         mode,
         ports,
         delay_ms,
         http_methods,
         payload_mode
       ) do
    active_ports = Enum.take(ports, num_ports)

    Http2Client.run_scenario(
      concurrency,
      total,
      iterations,
      mode,
      active_ports,
      delay_ms,
      http_methods,
      payload_mode
    )
  end

  # HTTP/2 cleartext (h2c). No TLS in either direction. Direct path connects
  # to the h2c mock servers via Mint.HTTP2 over plain TCP; proxy path connects
  # to the proxy via h2c-with-prior-knowledge (already supported in
  # Http2Client.connect/3 — see :proxy + :http branch).
  defp run_scenario(
         :http2c,
         concurrency,
         total,
         num_ports,
         iterations,
         mode,
         ports,
         delay_ms,
         http_methods,
         payload_mode
       ) do
    active_ports = Enum.take(ports, num_ports)

    Http2Client.run_scenario(
      concurrency,
      total,
      iterations,
      mode,
      active_ports,
      delay_ms,
      http_methods,
      payload_mode,
      :http
    )
  end

  defp run_scenario(
         :websocket,
         concurrency,
         total,
         num_ports,
         iterations,
         mode,
         ports,
         delay_ms,
         _http_methods,
         _payload_mode
       ) do
    # WebSocket doesn't use HTTP methods in the same way
    WebSocketClient.run_scenario(concurrency, total, num_ports, iterations, mode, ports, delay_ms)
  end

  defp run_scenario(
         :websocket_tls,
         concurrency,
         total,
         num_ports,
         iterations,
         mode,
         ports,
         delay_ms,
         _http_methods,
         _payload_mode
       ) do
    tls_mode =
      case mode do
        :direct -> :direct_tls
        :proxy -> :proxy_tls
        other -> other
      end

    WebSocketClient.run_scenario(
      concurrency,
      total,
      num_ports,
      iterations,
      tls_mode,
      ports,
      delay_ms
    )
  end

  # Passthrough protocols use the underlying HTTP/HTTPS clients
  defp run_scenario(
         :http_passthrough,
         concurrency,
         total,
         num_ports,
         iterations,
         mode,
         ports,
         delay_ms,
         http_methods,
         payload_mode
       ) do
    Http1Client.run_scenario(
      :http,
      concurrency,
      total,
      num_ports,
      iterations,
      mode,
      ports,
      delay_ms,
      http_methods,
      payload_mode
    )
  end

  defp run_scenario(
         :https_passthrough,
         concurrency,
         total,
         num_ports,
         iterations,
         mode,
         ports,
         delay_ms,
         http_methods,
         payload_mode
       ) do
    Http1Client.run_scenario(
      :https,
      concurrency,
      total,
      num_ports,
      iterations,
      mode,
      ports,
      delay_ms,
      http_methods,
      payload_mode
    )
  end

  # =============================================================================
  # Large Payload Scenario Dispatch
  # =============================================================================

  defp run_large_scenario(
         protocol,
         file_size_mb,
         concurrency,
         num_requests,
         num_ports,
         iterations,
         mode,
         ports,
         delay_ms,
         http_methods
       )
       when protocol in [
              :http,
              :https,
              :http2,
              :http2c,
              :https1_https2,
              :http1_http2,
              :http2_http1,
              :https2_https1,
              :http_passthrough,
              :https_passthrough
            ] do
    # Map protocols to their underlying client protocol. NOTE: `:http2c` is
    # NOT collapsed to `:http` here — h2c is HTTP/2-over-cleartext, so it
    # needs LargeFileClient's HTTP/2 connect path (and HTTP/2 tracker), not
    # the HTTP/1.1 client. Mapping it to `:http` made the client open an
    # HTTP/1.1 socket and call Http1Tracker, which is never started for h2c.
    client_protocol =
      case protocol do
        :https1_https2 -> :https
        :http1_http2 -> :http
        :http2_http1 -> :http
        :https2_https1 -> :https
        :http_passthrough -> :http
        :https_passthrough -> :https
        other -> other
      end

    # GET downloads; POST and PUT upload (spec 047), some of them aborted
    # halfway when --abort-ratio says so.
    {all_results, duration, total_requests, extra_stats} =
      LargeFileClient.run_scenario(
        client_protocol,
        file_size_mb,
        concurrency,
        num_requests,
        num_ports,
        iterations,
        mode,
        ports,
        delay_ms,
        methods: http_methods,
        abort_ratio: if(mode == :proxy, do: LoadTest.Setup.abort_ratio(), else: 0.0)
      )

    Common.analyze_results(all_results, duration, total_requests, extra_stats)
  end

  defp run_large_scenario(
         protocol,
         file_size_mb,
         concurrency,
         num_requests,
         num_ports,
         iterations,
         mode,
         ports,
         delay_ms,
         _http_methods
       )
       when protocol in [:websocket, :websocket_tls] do
    # The non-large `:websocket_tls` runner translates :direct → :direct_tls and
    # :proxy → :proxy_tls; the WebSocketClient.connect/2 path needs the _tls
    # variants to wrap the socket in :ssl. Without this translation,
    # `:websocket_tls` falls through to plain ws:// and either fails the
    # handshake against the wss mock or silently downgrades the proxy mode.
    effective_mode =
      case {protocol, mode} do
        {:websocket_tls, :direct} -> :direct_tls
        {:websocket_tls, :proxy} -> :proxy_tls
        {_, other} -> other
      end

    {all_results, duration, total_requests, extra_stats} =
      WebSocketClient.run_large_scenario(
        file_size_mb,
        concurrency,
        num_requests,
        num_ports,
        iterations,
        effective_mode,
        ports,
        delay_ms
      )

    Common.analyze_results(all_results, duration, total_requests, extra_stats)
  end

  # =============================================================================
  # JSON Results Output
  # =============================================================================

  defp save_json_results(protocol, results, _payload_mode, axes) do
    scenarios =
      Enum.map(results, fn {name, concurrency, total, _num_ports, direct, proxy} ->
        base = %{
          name: name,
          concurrency: concurrency,
          total_requests: total,
          direct: result_to_map(direct),
          proxy: result_to_map(proxy)
        }

        # Add file_size_mb if present (from large payload extra_stats)
        file_size_mb = (direct && direct[:file_size_mb]) || (proxy && proxy[:file_size_mb])
        if file_size_mb, do: Map.put(base, :file_size_mb, file_size_mb), else: base
      end)

    json_data =
      Map.merge(
        %{
          protocol: to_string(protocol),
          timestamp: DateTime.to_iso8601(DateTime.utc_now()),
          scenarios: scenarios
        },
        axes
      )

    reports_dir = Path.join([File.cwd!(), "load_test", "reports"])
    File.mkdir_p!(reports_dir)

    timestamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%d_%H%M%S")
    json_path = Path.join(reports_dir, "#{protocol}_#{timestamp}.json")

    case Jason.encode(json_data, pretty: true) do
      {:ok, json} ->
        File.write!(json_path, json)
        IO.puts("\n📋 JSON results saved to: #{json_path}")

      {:error, reason} ->
        IO.puts("\n⚠️  Failed to encode JSON results: #{inspect(reason)}")
    end
  end

  defp result_to_map(nil), do: nil

  @result_to_map_fields [
    {:duration, :duration_ms, 0},
    {:requests_per_sec, :requests_per_sec, 0.0},
    {:success_rate, :success_rate, 0.0},
    {:avg_response, :avg_response_ms, 0.0},
    {:median_response, :median_response_ms, 0},
    {:p95_response, :p95_response_ms, 0},
    {:min_response, :min_response_ms, 0},
    {:max_response, :max_response_ms, 0},
    {:error_count, :error_count, 0},
    {:bytes_transferred, :bytes_transferred, 0},
    {:mb_per_sec, :mb_per_sec, 0.0}
  ]

  defp result_to_map(result) when is_map(result) do
    base =
      Map.new(@result_to_map_fields, fn {src, dst, default} ->
        {dst, result[src] || default}
      end)

    base
    |> Map.merge(ttfb_metrics(result))
    |> Map.merge(replicate_fields(result))
    |> Map.merge(proxy_node_fields(result))
  end

  # Extra keys only: the Observatory's MetricsParser reads the headline keys
  # above, which for a replicate set hold the mean.
  defp replicate_fields(%{replicates: replicates, spread: spread}) do
    %{
      replicate_count: length(replicates),
      spread: spread,
      replicates: Enum.map(replicates, &result_to_map/1)
    }
  end

  defp replicate_fields(_result), do: %{}

  defp proxy_node_fields(%{proxy_node: %{} = summary}),
    do: %{proxy_node: Map.drop(summary, [:baseline_total_bytes, :baseline_cpu, :baseline_at_ms])}

  defp proxy_node_fields(_result), do: %{}

  defp ttfb_metrics(result) do
    [
      {:ttfb_avg, :ttfb_avg_ms},
      {:ttfb_p95, :ttfb_p95_ms},
      {:ttfb_min, :ttfb_min_ms},
      {:ttfb_max, :ttfb_max_ms}
    ]
    |> Enum.reduce(%{}, fn {src, dst}, acc ->
      if result[src], do: Map.put(acc, dst, result[src]), else: acc
    end)
  end

  # =============================================================================
  # Small Payload Display
  # =============================================================================

  # Returns :passed | :failed. Without proxy results there is no pass rate to
  # judge, so the run stands on whether it completed at all.
  defp display_results(
         protocol,
         results,
         proxy_available,
         base_port,
         num_ports,
         show_summary,
         payload_mode
       ) do
    print_results_header(protocol, results, payload_mode)

    Enum.each(results, fn result ->
      display_one_scenario_result(result, protocol, proxy_available, payload_mode)
    end)

    pass_status = if proxy_available, do: print_pass_rate_summary(results), else: :passed

    IO.puts("\n" <> String.duplicate("=", 100))

    if proxy_available and show_summary do
      maybe_display_summary(protocol, base_port, num_ports, payload_mode)
    end

    pass_status
  end

  defp print_results_header(protocol, results, :large) do
    IO.puts("\n" <> String.duplicate("=", 100))
    title = protocol_title(protocol)
    IO.puts("  #{title} LARGE FILE TRANSFER RESULTS (#{length(results)} scenarios)")
    IO.puts(String.duplicate("=", 100))
  end

  defp print_results_header(protocol, _results, _mode) do
    Common.display_header(protocol)
  end

  defp display_one_scenario_result(
         {name, concurrency, total, scenario_num_ports, direct, proxy},
         protocol,
         proxy_available,
         payload_mode
       ) do
    print_scenario_result_header(
      name,
      concurrency,
      total,
      scenario_num_ports,
      direct,
      proxy,
      protocol,
      payload_mode
    )

    display_metrics(direct, proxy, protocol, proxy_available, payload_mode)
    display_scenario_errors(direct, proxy, protocol, proxy_available)
    Replicates.print_spread(direct, proxy)
    ProxySampler.print(proxy && proxy[:proxy_node])
  end

  defp print_scenario_result_header(
         name,
         concurrency,
         total,
         scenario_num_ports,
         direct,
         proxy,
         _protocol,
         :large
       ) do
    file_size_mb = direct[:file_size_mb] || (proxy && proxy[:file_size_mb]) || 0
    total_mb = file_size_mb * total

    IO.puts(
      "\n📁 #{name} (#{file_size_mb}MB files × #{total} = #{total_mb}MB, #{concurrency} concurrent, #{scenario_num_ports} ports)"
    )

    IO.puts(String.duplicate("-", 80))
    IO.puts(Common.format_row(["Metric", "Direct", "Proxy", "Overhead"]))
    IO.puts(String.duplicate("-", 80))
  end

  defp print_scenario_result_header(
         name,
         concurrency,
         total,
         scenario_num_ports,
         _direct,
         _proxy,
         protocol,
         _mode
       ) do
    Common.display_scenario_header(name, concurrency, total, scenario_num_ports)
    Common.display_table_header(protocol)
  end

  defp display_metrics(direct, proxy, protocol, true, payload_mode) when not is_nil(proxy) do
    Common.display_basic_metrics(direct, proxy)

    if payload_mode != :large do
      display_protocol_specific_stats(protocol, direct, proxy)
    end
  end

  defp display_metrics(direct, _proxy, protocol, _proxy_available, payload_mode) do
    Common.display_no_proxy_metrics(direct)

    if payload_mode != :large do
      display_no_proxy_protocol_stats(protocol, direct)
    end
  end

  defp display_scenario_errors(direct, proxy, protocol, proxy_available) do
    Common.display_errors(direct_results_label(protocol), direct)

    if proxy_available and proxy != nil do
      Common.display_errors(proxy_results_label(protocol), proxy)
    end
  end

  defp direct_results_label(:http), do: "Direct HTTP"
  defp direct_results_label(:https), do: "Direct HTTPS"
  defp direct_results_label(:https1_https2), do: "Direct HTTPS"
  defp direct_results_label(:http1_http2), do: "Direct HTTP"
  defp direct_results_label(:http2_http1), do: "Direct HTTP/2"
  defp direct_results_label(:https2_https1), do: "Direct HTTP/2"
  defp direct_results_label(:http2), do: "Direct HTTP/2"
  defp direct_results_label(:http2c), do: "Direct HTTP/2 cleartext"
  defp direct_results_label(:websocket), do: "Direct WebSocket"
  defp direct_results_label(:websocket_tls), do: "Direct WebSocket (TLS)"
  defp direct_results_label(:http_passthrough), do: "Direct HTTP"
  defp direct_results_label(:https_passthrough), do: "Direct HTTPS"

  defp proxy_results_label(p) when p in [:http_passthrough, :https_passthrough],
    do: "Proxy (Passthrough)"

  defp proxy_results_label(_), do: "Proxy"

  # Pass rate summary — shown whenever proxy results are available.
  # Nom%: min pass rate across all non-overload scenarios (must be 100%).
  # OL%:  min pass rate across overload scenarios (informational).
  # Returns :passed | :failed — the run's exit code is driven by this.
  defp print_pass_rate_summary(results) do
    proxy_results =
      results
      |> Enum.filter(fn {_name, _c, _t, _p, _direct, proxy} -> proxy != nil end)
      |> Enum.map(fn {name, _c, _t, _p, _direct, proxy} -> {name, proxy.success_rate} end)

    # Classify by scenario number (1-indexed). Must stay in sync with
    # @overload_scenario_threshold in ObservatoryLive (also 5).
    overload_threshold = 5

    {nominal_rates, overload_rates} =
      proxy_results
      |> Enum.with_index(1)
      |> Enum.reduce({[], []}, fn {{_name, rate}, idx}, {nom, ol} ->
        if idx < overload_threshold, do: {[rate | nom], ol}, else: {nom, [rate | ol]}
      end)

    nom_pct = if nominal_rates == [], do: nil, else: Enum.min(nominal_rates)
    ol_pct = if overload_rates == [], do: nil, else: Enum.min(overload_rates)

    passed = nom_pct == nil or nom_pct == 100.0

    IO.puts("\n" <> String.duplicate("=", 100))
    IO.puts("  PASS RATE   Nom%: #{format_nom_rate(nom_pct)}    OL%: #{format_ol_rate(ol_pct)}")

    unless passed do
      IO.puts("  ✗ FAILED — nominal pass rate below 100%")
    end

    if passed, do: :passed, else: :failed
  end

  defp format_nom_rate(nil), do: "n/a"
  defp format_nom_rate(100.0), do: "100.0% ✓"
  defp format_nom_rate(rate), do: "#{rate}% ✗"

  defp format_ol_rate(nil), do: "n/a"
  defp format_ol_rate(rate), do: "#{rate}%"

  defp maybe_display_summary(protocol, _base_port, _num_ports, :large) do
    Common.display_large_summary(protocol)
  end

  defp maybe_display_summary(protocol, base_port, num_ports, _mode) do
    display_summary(protocol, base_port, num_ports)
  end

  defp display_protocol_specific_stats(:http, direct, proxy) do
    Http1Client.display_connection_stats(direct, proxy)
  end

  defp display_protocol_specific_stats(:https, direct, proxy) do
    Http1Client.display_connection_stats(direct, proxy)
  end

  defp display_protocol_specific_stats(:https1_https2, direct, proxy) do
    Http1Client.display_connection_stats(direct, proxy)
  end

  defp display_protocol_specific_stats(:http1_http2, direct, proxy) do
    Http1Client.display_connection_stats(direct, proxy)
  end

  defp display_protocol_specific_stats(:http2_http1, direct, proxy) do
    Http2Client.display_h2_stats(direct, proxy)
  end

  defp display_protocol_specific_stats(:https2_https1, direct, proxy) do
    Http2Client.display_h2_stats(direct, proxy)
  end

  defp display_protocol_specific_stats(:http2, direct, proxy) do
    Http2Client.display_h2_stats(direct, proxy)
  end

  defp display_protocol_specific_stats(:http2c, direct, proxy) do
    Http2Client.display_h2_stats(direct, proxy)
  end

  defp display_protocol_specific_stats(:websocket, direct, proxy) do
    WebSocketClient.display_websocket_stats(direct, proxy)
  end

  defp display_protocol_specific_stats(:websocket_tls, direct, proxy) do
    WebSocketClient.display_websocket_stats(direct, proxy)
  end

  defp display_protocol_specific_stats(:http_passthrough, direct, proxy) do
    Http1Client.display_connection_stats(direct, proxy)
  end

  defp display_protocol_specific_stats(:https_passthrough, direct, proxy) do
    Http1Client.display_connection_stats(direct, proxy)
  end

  defp display_no_proxy_protocol_stats(:http, direct) do
    Http1Client.display_no_proxy_connection_stats(direct)
  end

  defp display_no_proxy_protocol_stats(:https, direct) do
    Http1Client.display_no_proxy_connection_stats(direct)
  end

  defp display_no_proxy_protocol_stats(:https1_https2, direct) do
    Http1Client.display_no_proxy_connection_stats(direct)
  end

  defp display_no_proxy_protocol_stats(:http1_http2, direct) do
    Http1Client.display_no_proxy_connection_stats(direct)
  end

  defp display_no_proxy_protocol_stats(:http2_http1, direct) do
    Http2Client.display_no_proxy_h2_stats(direct)
  end

  defp display_no_proxy_protocol_stats(:https2_https1, direct) do
    Http2Client.display_no_proxy_h2_stats(direct)
  end

  defp display_no_proxy_protocol_stats(:http2, direct) do
    Http2Client.display_no_proxy_h2_stats(direct)
  end

  defp display_no_proxy_protocol_stats(:http2c, direct) do
    Http2Client.display_no_proxy_h2_stats(direct)
  end

  defp display_no_proxy_protocol_stats(:websocket, direct) do
    WebSocketClient.display_no_proxy_websocket_stats(direct)
  end

  defp display_no_proxy_protocol_stats(:websocket_tls, direct) do
    WebSocketClient.display_no_proxy_websocket_stats(direct)
  end

  defp display_no_proxy_protocol_stats(:http_passthrough, direct) do
    Http1Client.display_no_proxy_connection_stats(direct)
  end

  defp display_no_proxy_protocol_stats(:https_passthrough, direct) do
    Http1Client.display_no_proxy_connection_stats(direct)
  end

  defp display_summary(:http, _base_port, _num_ports) do
    Http1Client.display_summary(:http)
  end

  defp display_summary(:https, _base_port, _num_ports) do
    Http1Client.display_summary(:https)
  end

  defp display_summary(:https1_https2, _base_port, _num_ports) do
    Http1Client.display_summary(:https)
  end

  defp display_summary(:http1_http2, _base_port, _num_ports) do
    Http1Client.display_summary(:http)
  end

  defp display_summary(:http2_http1, base_port, num_ports) do
    Http2Client.display_summary(base_port, num_ports)
  end

  defp display_summary(:https2_https1, base_port, num_ports) do
    Http2Client.display_summary(base_port, num_ports)
  end

  defp display_summary(:http2, base_port, num_ports) do
    Http2Client.display_summary(base_port, num_ports)
  end

  defp display_summary(:http2c, base_port, num_ports) do
    Http2Client.display_summary(base_port, num_ports)
  end

  defp display_summary(:websocket, base_port, num_ports) do
    WebSocketClient.display_summary(base_port, num_ports)
  end

  defp display_summary(:websocket_tls, base_port, num_ports) do
    WebSocketClient.display_summary(base_port, num_ports)
  end

  defp display_summary(:http_passthrough, _base_port, _num_ports) do
    Http1Client.display_summary(:http)
  end

  defp display_summary(:https_passthrough, _base_port, _num_ports) do
    Http1Client.display_summary(:https)
  end
end

# Parse summary option (default: false)
show_summary = opts[:summary] == true

# Run the test with the specified protocol and options
run_status =
  LoadTest.Runner.run(protocol,
    scenario_filter: scenario_filter,
    request_multiplier: request_multiplier,
    warmup_rounds: warmup_rounds,
    delay_ms: delay_ms,
    payload_mode: payload_mode,
    http_methods: http_methods,
    show_summary: show_summary,
    cores_override: cores_override,
    report_label: opts[:label] || pipeline_label,
    pipeline_axes?: pipeline_axes?,
    door: door,
    pipeline_profile: pipeline_profile,
    large_table: large_table,
    pipeline_mode: pipeline_mode,
    record_execution: record_execution?,
    held_budget_mb: opts[:held_budget_mb],
    replicates: opts[:replicates] || 1,
    sampler_enabled: opts[:no_sampler] != true,
    sample_interval_ms: opts[:sample_interval] || 250,
    ceilings: [
      max_mem_growth_mb: opts[:max_mem_growth_mb],
      max_binary_growth_mb: opts[:max_binary_growth_mb],
      max_mailbox: opts[:max_mailbox],
      max_process_mb: opts[:max_process_mb],
      max_held_bytes_settled: opts[:max_held_bytes_settled],
      max_spool_files_settled: opts[:max_spool_files_settled]
    ]
  )

# A run that expected tunnels but opened none reached the proxy by some other
# path — the failure that hides an ingress-mode mislabel. Silence is exactly
# what an un-wired client looks like, so say so explicitly rather than letting
# a missing "Tunnel mode:" line pass for a clean run.
tunnel_status =
  if LoadTest.Setup.expected_tunnel_mode() != nil and
       :ets.lookup(:load_test_tunnel_mode, :reported) == [] do
    IO.puts(
      "\n#{IO.ANSI.red()}⚠️  NO TUNNEL WAS OPENED, yet this protocol expects " <>
        "#{LoadTest.Setup.expected_tunnel_mode()} tunnels.\n" <>
        "    The client leg reached the proxy WITHOUT the secure tunnel — these " <>
        "numbers are not\n    measuring the TLS ingress at all.#{IO.ANSI.reset()}\n"
    )

    :failed
  else
    :passed
  end

# Print server-side performance report
defmodule LoadTest.ServerReport do
  def print do
    IO.puts("\n" <> String.duplicate("=", 42))
    IO.puts("  Performance Report")
    IO.puts(String.duplicate("=", 42))

    if Node.alive?() do
      server_node = LoadTest.Common.proxy_node()

      case LoadTest.Common.connect_proxy(server_node) do
        true ->
          # Release held metrics and call report on the server
          :rpc.call(server_node, Alternera.Telemetry.PerformanceMetrics, :release_metrics, [])
          :rpc.call(server_node, Alternera.Telemetry.PerformanceMetrics, :report, [])

        _ ->
          IO.puts("Could not connect to server")
          IO.puts("Run manually: Alternera.Telemetry.PerformanceMetrics.report()")
      end
    else
      IO.puts("Distribution not started - run with --name flag")
      IO.puts("Run manually: Alternera.Telemetry.PerformanceMetrics.report()")
    end
  rescue
    e ->
      IO.puts("Error getting report: #{inspect(e)}")
  end
end

# Check if we should print server metrics (passed from shell script via env var)
if System.get_env("LOAD_TEST_METRICS") != "false" do
  LoadTest.ServerReport.print()
end

# Exit code is the machine-readable verdict: 0 only when the traffic actually
# succeeded (nominal pass rate 100%) and, for secure-ingress protocols, actually
# went through the tunnel it claims to measure. Everything above has already
# printed and the reports are written, so halting here loses nothing.
if run_status == :failed or tunnel_status == :failed do
  System.halt(1)
end
