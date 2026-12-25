#!/bin/bash
# =============================================================================
# Load Test Setup Script
# =============================================================================
#
# This script sets up the environment for load testing:
# 1. Creates loopback alias for 127.0.0.4 (load test client IP)
# 2. Creates the "Load Test" tenant and client via RPC
#
# Usage:
#   ./load_test/setup_load_test.sh          # Full setup
#   ./load_test/setup_load_test.sh network  # Network setup only
#   ./load_test/setup_load_test.sh tenant   # Tenant setup only (requires running server)
#   ./load_test/setup_load_test.sh remove   # Remove loopback alias
# =============================================================================

set -e

# Color output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

LOAD_TEST_IP="127.0.0.4"

echo -e "${GREEN}Load Test Setup${NC}"
echo "=========================================="
echo ""

# Detect OS
OS="$(uname -s)"

# Check if the alias exists
check_alias_exists() {
    case "$OS" in
        Darwin)
            ifconfig lo0 | grep -q "$LOAD_TEST_IP" 2>/dev/null
            ;;
        Linux)
            ip addr show lo | grep -q "$LOAD_TEST_IP" 2>/dev/null
            ;;
        *)
            echo -e "${RED}Unsupported OS: $OS${NC}"
            exit 1
            ;;
    esac
}

# Add the alias
add_alias() {
    case "$OS" in
        Darwin)
            echo "Adding loopback alias $LOAD_TEST_IP on macOS..."
            sudo ifconfig lo0 alias $LOAD_TEST_IP up
            ;;
        Linux)
            echo "Adding loopback alias $LOAD_TEST_IP on Linux..."
            sudo ip addr add $LOAD_TEST_IP/32 dev lo
            ;;
    esac
}

# Remove the alias
remove_alias() {
    case "$OS" in
        Darwin)
            echo "Removing loopback alias $LOAD_TEST_IP on macOS..."
            sudo ifconfig lo0 -alias $LOAD_TEST_IP 2>/dev/null || true
            ;;
        Linux)
            echo "Removing loopback alias $LOAD_TEST_IP on Linux..."
            sudo ip addr del $LOAD_TEST_IP/32 dev lo 2>/dev/null || true
            ;;
    esac
}

# Check if we have sudo access
check_sudo() {
    if [ "$EUID" -ne 0 ]; then
        if ! sudo -v 2>/dev/null; then
            echo -e "${YELLOW}This script requires sudo privileges to add network interfaces.${NC}"
            echo ""
            echo "Please run manually:"
            case "$OS" in
                Darwin)
                    echo "  sudo ifconfig lo0 alias $LOAD_TEST_IP up"
                    ;;
                Linux)
                    echo "  sudo ip addr add $LOAD_TEST_IP/32 dev lo"
                    ;;
            esac
            exit 1
        fi
    fi
}

# Test the alias
test_alias() {
    echo -n "Testing connectivity to $LOAD_TEST_IP... "
    if ping -c 1 -W 1 $LOAD_TEST_IP > /dev/null 2>&1; then
        echo -e "${GREEN}OK${NC}"
        return 0
    else
        echo -e "${RED}FAILED${NC}"
        return 1
    fi
}

# Setup network (loopback alias)
setup_network() {
    echo "Checking loopback alias for $LOAD_TEST_IP..."

    if check_alias_exists; then
        echo -e "  ${GREEN}✓${NC} $LOAD_TEST_IP already exists"
        test_alias
    else
        echo -e "  ${YELLOW}⚠${NC} $LOAD_TEST_IP not found, creating..."
        check_sudo
        add_alias

        if check_alias_exists; then
            echo -e "  ${GREEN}✓${NC} Successfully added $LOAD_TEST_IP"
            test_alias
        else
            echo -e "  ${RED}✗${NC} Failed to add $LOAD_TEST_IP"
            exit 1
        fi
    fi
}

# Setup tenant via RPC
setup_tenant() {
    echo ""
    echo "Setting up Load Test tenant and client..."

    # Check if server is running
    if ! (command -v nc &>/dev/null && nc -z -w 3 127.0.0.1 8888 2>/dev/null) && ! timeout 3 bash -c "echo > /dev/tcp/127.0.0.1/8888" 2>/dev/null; then
        echo -e "${RED}Error: Phoenix server not running on port 8888${NC}"
        echo "Please start the server with: ./scripts/start_server.sh"
        exit 1
    fi

    elixir --name "loadtest_setup_$$@127.0.0.1" --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" -e '
      case Node.connect(:"alternera@127.0.0.1") do
        true ->
          IO.puts("Connected to Phoenix server")

          case :rpc.call(:"alternera@127.0.0.1", Alternera.Testing.LoadTestSetup, :ensure_setup, []) do
            {:ok, tenant_id} ->
              IO.puts("✓ Load Test tenant ready (#{String.slice(tenant_id, 0, 8)}...)")

            {:error, reason} ->
              IO.puts("✗ Failed to setup tenant: #{inspect(reason)}")
              System.halt(1)
          end

        false ->
          IO.puts("ERROR: Could not connect to alternera@127.0.0.1")
          IO.puts("Make sure the server is running with --name alternera@127.0.0.1")
          System.halt(1)
      end
    ' || { echo -e "${RED}Failed to setup tenant${NC}"; exit 1; }
}

# Main logic
case "${1:-}" in
    remove|clean|cleanup)
        check_sudo
        remove_alias
        echo -e "${GREEN}✓${NC} Removed load test loopback alias"
        ;;
    network)
        setup_network
        ;;
    tenant)
        setup_tenant
        ;;
    *)
        # Full setup
        setup_network
        setup_tenant

        echo ""
        echo -e "${GREEN}Setup complete!${NC}"
        echo ""
        echo "Load test configuration:"
        echo "  • Client IP: $LOAD_TEST_IP"
        echo "  • Tenant: Load Test"
        echo ""
        echo -e "${YELLOW}Note:${NC} To view load test traffic in the monitor UI,"
        echo "add yourself as a member of the 'Load Test' tenant at:"
        echo "  http://localhost:4000/admin/tenants"
        echo ""
        echo "You can now run load tests with:"
        echo "  ./load_test/run_load_test.sh http"
        echo "  ./load_test/run_load_test.sh https"
        echo "  ./load_test/run_load_test.sh http2"
        ;;
esac
