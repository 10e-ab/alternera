#!/usr/bin/env python3
"""
Simple WebSocket Echo Server for testing
"""
import asyncio
import websockets
import sys
import logging

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

async def echo(websocket, path):
    client_addr = websocket.remote_address
    logger.info(f"New connection from {client_addr} on path {path}")

    try:
        # Send welcome message
        await websocket.send("Welcome to the echo server!")

        # Echo messages back
        async for message in websocket:
            logger.info(f"Received: {message}")
            response = f"Echo: {message}"
            await websocket.send(response)
            logger.info(f"Sent: {response}")
    except websockets.exceptions.ConnectionClosed as e:
        logger.info(f"Connection closed: {e}")
    except Exception as e:
        logger.error(f"Error: {e}")
    finally:
        logger.info(f"Connection from {client_addr} closed")

async def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 9999
    logger.info(f"WebSocket echo server listening on port {port}")
    logger.info(f"Test with: ws://localhost:{port}")

    async with websockets.serve(echo, "localhost", port):
        await asyncio.Future()  # run forever

if __name__ == "__main__":
    asyncio.run(main())