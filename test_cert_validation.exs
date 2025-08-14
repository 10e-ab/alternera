#!/usr/bin/env elixir

# Test certificate validation and recovery functions

IO.puts("\n=== Certificate Validation Test ===\n")

# Initialize the certificate manager
IO.puts("1. Initializing certificate manager...")
AliveProxy.SSL.CertificateManager.init()
IO.puts("   ✓ Initialized\n")

# Test certificate validation
IO.puts("2. Validating all certificates...")

case AliveProxy.SSL.CertificateManager.validate_certificates() do
  {:ok, msg} ->
    IO.puts("   ✓ #{msg}")

  {:error, issues} ->
    IO.puts("   ✗ Issues found:")

    Enum.each(issues, fn issue ->
      IO.puts("     - #{issue}")
    end)
end

# Test serial file recovery
IO.puts("\n3. Testing serial file recovery...")
{:ok, serial} = AliveProxy.SSL.CertificateManager.recover_serial_file()
IO.puts("   ✓ Serial file recovered with next serial: #{serial}")

# Test cache operations
IO.puts("\n4. Testing cache operations...")
IO.puts("   Current cache stats: #{inspect(AliveProxy.SSL.CertificateManager.cache_stats())}")
AliveProxy.SSL.CertificateManager.clear_cache()
IO.puts("   ✓ Cache cleared")
IO.puts("   After clear: #{inspect(AliveProxy.SSL.CertificateManager.cache_stats())}")

# Test certificate generation (with GenServer)
IO.puts("\n5. Testing certificate generation with cache...")

# First, ensure GenServer is running
case GenServer.whereis(AliveProxy.SSL.CertificateManager) do
  nil ->
    IO.puts("   Starting CertificateManager GenServer...")
    {:ok, _pid} = AliveProxy.SSL.CertificateManager.start_link()

  _pid ->
    IO.puts("   CertificateManager GenServer already running")
end

# Generate a test certificate
test_domain = "test.example.com"
IO.puts("   Generating certificate for #{test_domain}...")

case AliveProxy.SSL.CertificateManager.get_certificate_for_domain(test_domain) do
  {:ok, _cert_data} ->
    IO.puts("   ✓ Certificate generated successfully")

    # Test cache hit
    IO.puts("   Testing cache hit...")

    case AliveProxy.SSL.CertificateManager.get_certificate_for_domain(test_domain) do
      {:ok, _} -> IO.puts("   ✓ Cache hit successful")
      {:error, reason} -> IO.puts("   ✗ Cache hit failed: #{reason}")
    end

  {:error, reason} ->
    IO.puts("   ✗ Certificate generation failed: #{inspect(reason)}")
end

# Check final cache stats
IO.puts("\n6. Final cache statistics:")
stats = AliveProxy.SSL.CertificateManager.cache_stats()
IO.puts("   Cache size: #{stats.size} entries")
IO.puts("   Memory usage: #{stats.memory_words} words")

# Test concurrent certificate generation
IO.puts("\n7. Testing concurrent certificate generation...")
domains = ["site1.example.com", "site2.example.com", "site3.example.com"]

tasks =
  Enum.map(domains, fn domain ->
    Task.async(fn ->
      start_time = System.monotonic_time(:millisecond)
      result = AliveProxy.SSL.CertificateManager.get_certificate_for_domain(domain)
      end_time = System.monotonic_time(:millisecond)
      {domain, result, end_time - start_time}
    end)
  end)

results = Task.await_many(tasks, 30_000)

Enum.each(results, fn {domain, result, duration} ->
  case result do
    {:ok, _} -> IO.puts("   ✓ #{domain}: Generated in #{duration}ms")
    {:error, reason} -> IO.puts("   ✗ #{domain}: Failed - #{inspect(reason)}")
  end
end)

IO.puts("\n=== Test Complete ===\n")
