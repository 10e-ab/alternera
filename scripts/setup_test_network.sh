#!/bin/bash

# Setup script for integration test network configuration
# This adds a loopback alias interface for testing with different client IPs

set -e

# Color output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Test IP address to use (different from 127.0.0.1)
TEST_IP="127.0.0.2"

echo -e "${GREEN}AliveProxy Integration Test Network Setup${NC}"
echo "=========================================="
echo ""

# Detect OS
OS="$(uname -s)"

# Check if the alias already exists
check_alias_exists() {
    case "$OS" in
        Darwin)
            ifconfig lo0 | grep -q "$TEST_IP" 2>/dev/null
            ;;
        Linux)
            ip addr show lo | grep -q "$TEST_IP" 2>/dev/null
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
            echo "Adding loopback alias $TEST_IP on macOS..."
            sudo ifconfig lo0 alias $TEST_IP up
            ;;
        Linux)
            echo "Adding loopback alias $TEST_IP on Linux..."
            sudo ip addr add $TEST_IP/32 dev lo
            ;;
    esac
}

# Remove the alias (for cleanup)
remove_alias() {
    case "$OS" in
        Darwin)
            echo "Removing loopback alias $TEST_IP on macOS..."
            sudo ifconfig lo0 -alias $TEST_IP 2>/dev/null || true
            ;;
        Linux)
            echo "Removing loopback alias $TEST_IP on Linux..."
            sudo ip addr del $TEST_IP/32 dev lo 2>/dev/null || true
            ;;
    esac
}

# Check if we're root or have sudo
check_sudo() {
    if [ "$EUID" -ne 0 ]; then
        # Try to run sudo -v to cache credentials
        if ! sudo -v 2>/dev/null; then
            echo -e "${YELLOW}This script requires sudo privileges to add network interfaces.${NC}"
            echo ""
            echo "Please run one of the following commands manually:"
            echo ""
            case "$OS" in
                Darwin)
                    echo "  sudo ifconfig lo0 alias $TEST_IP up"
                    ;;
                Linux)
                    echo "  sudo ip addr add $TEST_IP/32 dev lo"
                    ;;
            esac
            echo ""
            echo "Or run this script with sudo:"
            echo "  sudo $0"
            exit 1
        fi
    fi
}

# Test the alias
test_alias() {
    echo -n "Testing connectivity to $TEST_IP... "
    if ping -c 1 -W 1 $TEST_IP > /dev/null 2>&1; then
        echo -e "${GREEN}SUCCESS${NC}"
        return 0
    else
        echo -e "${RED}FAILED${NC}"
        return 1
    fi
}

# Main logic
main() {
    if check_alias_exists; then
        echo -e "${GREEN}✓${NC} Loopback alias $TEST_IP already exists"
        test_alias
    else
        echo -e "${YELLOW}⚠${NC}  Loopback alias $TEST_IP not found"
        check_sudo
        
        echo "Adding loopback alias..."
        add_alias
        
        if check_alias_exists; then
            echo -e "${GREEN}✓${NC} Successfully added loopback alias $TEST_IP"
            test_alias
        else
            echo -e "${RED}✗${NC} Failed to add loopback alias"
            exit 1
        fi
    fi
    
    echo ""
    echo -e "${GREEN}Setup complete!${NC}"
    echo ""
    echo "You can now run integration tests with:"
    echo "  elixir scripts/run_integration_tests.exs"
    echo ""
    echo "The tests will use $TEST_IP as the client IP address,"
    echo "which appears different from the default 127.0.0.1"
    echo ""
    echo "To remove the alias later, run:"
    case "$OS" in
        Darwin)
            echo "  sudo ifconfig lo0 -alias $TEST_IP"
            ;;
        Linux)
            echo "  sudo ip addr del $TEST_IP/32 dev lo"
            ;;
    esac
}

# Handle command line arguments
case "${1:-}" in
    remove|clean|cleanup)
        check_sudo
        remove_alias
        echo -e "${GREEN}✓${NC} Removed loopback alias $TEST_IP"
        ;;
    *)
        main
        ;;
esac