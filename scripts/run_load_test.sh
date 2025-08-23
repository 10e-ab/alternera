#!/bin/bash
# Run load test comparison with warnings suppressed

echo "Running load test comparison..."
echo "================================"

# Run the Elixir script and filter out the deprecation warnings and stack traces
elixir scripts/load_test_comparison.exs 2>&1 | grep -v "warning: :protocol option is deprecated" | grep -v "nimble_options" | grep -v "lib/enum.ex" | grep -v "lib/elixir.ex" | grep -v "lib/nimble_options.ex"
