#!/bin/bash

# Script to run Livebook in attached mode with AlterneraProxy

set -e

echo "AlterneraProxy Livebook Setup"
echo "============================"
echo ""

# Set node configuration
NODE_NAME="${NODE_NAME:-alternera_proxy@127.0.0.1}"
COOKIE="${COOKIE:-alternera_proxy_secret}"

echo "Prerequisites:"
echo "  Start your Phoenix app with a node name in another terminal:"
echo ""
echo "  iex --name ${NODE_NAME} --cookie ${COOKIE} -S mix phx.server"
echo ""
read -p "Press Enter once your Phoenix app is running..."

# Determine the escripts path based on Elixir installation
if command -v asdf &> /dev/null && asdf which elixir &> /dev/null; then
    ELIXIR_PATH=$(asdf which elixir)
    ESCRIPTS_PATH=$(dirname "$ELIXIR_PATH")/../.mix/escripts
else
    ESCRIPTS_PATH="$HOME/.mix/escripts"
fi

# Ensure Livebook is installed
if [ ! -f "$ESCRIPTS_PATH/livebook" ]; then
    echo "Installing Livebook..."
    yes | mix escript.install hex livebook
    chmod +x "$ESCRIPTS_PATH/livebook"
fi

# Set environment variables for Livebook
export LIVEBOOK_PORT="${LIVEBOOK_PORT:-8090}"
export LIVEBOOK_IP="${LIVEBOOK_IP:-127.0.0.1}"
export LIVEBOOK_DEFAULT_RUNTIME="attached:${NODE_NAME}:${COOKIE}"
export LIVEBOOK_HOME="${LIVEBOOK_HOME:-./notebooks}"
export MIX_ENV="dev"

# Create notebooks directory if it doesn't exist
mkdir -p notebooks

echo ""
echo "Starting Livebook..."
echo "Connecting to: ${NODE_NAME}"
echo "Opening at: http://${LIVEBOOK_IP}:${LIVEBOOK_PORT}"
echo ""

# Run Livebook
cd "$(dirname "$0")/.." && "$ESCRIPTS_PATH/livebook" server