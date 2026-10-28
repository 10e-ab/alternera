#!/bin/bash

# Setup script for integration test network configuration
# This adds a loopback alias interface for testing with different client IPs

set -e

# Color output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Test IP addresses to use (different from 127.0.0.1)
TEST_IP_LEGACY="127.0.0.2"      # Legacy integration tests
TEST_IP_SYSTEM_1="127.0.0.3"    # System Test tenant 1 (primary)
TEST_IP_LOAD_TEST="127.0.0.4"   # Load Test tenant
TEST_IP_SYSTEM_2="127.0.0.5"    # System Test tenant 2 (multitenancy tests)
TEST_IP_RELAY_CUSTOMER="127.0.0.97"   # Companion relay tls+ip mode - customer tenant
TEST_IP_RELAY_SYSTEM="127.0.0.98" # Companion relay tls+ip mode - System Test tenant
# NEVER map a proxy user to this one: it is the "unauthorized source" for the
# auth-rejection tests, which pass authentication (and assert 407 against an
# upstream 404) the moment it resolves to one. Relay fixtures use .97/.98.
TEST_IP_UNAUTHORIZED="127.0.0.99"  # Unauthorized IP (no tenant mapped)
TEST_IPS=("$TEST_IP_LEGACY" "$TEST_IP_SYSTEM_1" "$TEST_IP_LOAD_TEST" "$TEST_IP_SYSTEM_2" "$TEST_IP_RELAY_CUSTOMER" "$TEST_IP_RELAY_SYSTEM" "$TEST_IP_UNAUTHORIZED")

echo -e "${GREEN}AlterneraProxy Integration Test Network Setup${NC}"
echo "=========================================="
echo ""

# Detect OS
OS="$(uname -s)"

# Check if the alias already exists
check_alias_exists() {
    local ip=$1
    case "$OS" in
        Darwin)
            ifconfig lo0 | grep -q "$ip" 2>/dev/null
            ;;
        Linux)
            ip addr show lo | grep -q "$ip" 2>/dev/null
            ;;
        *)
            echo -e "${RED}Unsupported OS: $OS${NC}"
            exit 1
            ;;
    esac
}

# Add the alias
add_alias() {
    local ip=$1
    case "$OS" in
        Darwin)
            echo "Adding loopback alias $ip on macOS..."
            sudo ifconfig lo0 alias $ip up
            ;;
        Linux)
            echo "Adding loopback alias $ip on Linux..."
            sudo ip addr add $ip/32 dev lo
            ;;
    esac
}

# Remove the alias (for cleanup)
remove_alias() {
    local ip=$1
    case "$OS" in
        Darwin)
            echo "Removing loopback alias $ip on macOS..."
            sudo ifconfig lo0 -alias $ip 2>/dev/null || true
            ;;
        Linux)
            echo "Removing loopback alias $ip on Linux..."
            sudo ip addr del $ip/32 dev lo 2>/dev/null || true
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
            echo "Please run the following commands manually:"
            echo ""
            case "$OS" in
                Darwin)
                    for ip in "${TEST_IPS[@]}"; do
                        echo "  sudo ifconfig lo0 alias $ip up"
                    done
                    ;;
                Linux)
                    for ip in "${TEST_IPS[@]}"; do
                        echo "  sudo ip addr add $ip/32 dev lo"
                    done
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
    local ip=$1
    echo -n "Testing connectivity to $ip... "
    if ping -c 1 -W 1 $ip > /dev/null 2>&1; then
        echo -e "${GREEN}SUCCESS${NC}"
        return 0
    else
        echo -e "${RED}FAILED${NC}"
        return 1
    fi
}

# Main logic
main() {
    local all_exist=true
    local need_sudo=false
    
    echo "Checking loopback aliases..."
    for ip in "${TEST_IPS[@]}"; do
        if check_alias_exists "$ip"; then
            echo -e "  ${GREEN}✓${NC} $ip already exists"
        else
            echo -e "  ${YELLOW}⚠${NC} $ip not found"
            all_exist=false
            need_sudo=true
        fi
    done
    
    if $need_sudo; then
        check_sudo
    fi
    
    echo ""
    for ip in "${TEST_IPS[@]}"; do
        if ! check_alias_exists "$ip"; then
            add_alias "$ip"
            if check_alias_exists "$ip"; then
                echo -e "${GREEN}✓${NC} Successfully added $ip"
                test_alias "$ip"
            else
                echo -e "${RED}✗${NC} Failed to add $ip"
                exit 1
            fi
        else
            test_alias "$ip"
        fi
    done
    
    echo ""
    echo -e "${GREEN}Setup complete!${NC}"
    echo ""
    echo "Loopback aliases configured:"
    echo "  • 127.0.0.1 - Default (production/development)"
    echo "  • 127.0.0.2 - Legacy integration tests"
    echo "  • 127.0.0.3 - System Test tenant 1 (primary)"
    echo "  • 127.0.0.4 - Load Test tenant"
    echo "  • 127.0.0.5 - System Test tenant 2 (multitenancy tests)"
    echo "  • 127.0.0.97 - Companion relay tls+ip mode (customer tenant)"
    echo "  • 127.0.0.98 - Companion relay tls+ip mode (System Test tenant)"
    echo "  • 127.0.0.99 - Unauthorized IP (auth rejection tests, never mapped)"
    echo ""
    echo "You can now run system tests with:"
    echo "  ./system_test/run_system_test.sh"
    echo ""
    echo "To remove all aliases later, run:"
    echo "  $0 remove"
}

# Handle command line arguments
case "${1:-}" in
    remove|clean|cleanup)
        check_sudo
        echo "Removing loopback aliases..."
        for ip in "${TEST_IPS[@]}"; do
            remove_alias "$ip"
        done
        echo -e "${GREEN}✓${NC} Removed all test loopback aliases"
        ;;
    *)
        main
        ;;
esac