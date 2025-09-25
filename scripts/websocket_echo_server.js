#!/usr/bin/env node

/**
 * Simple WebSocket Echo Server for testing
 * Listens on port 9999 and echoes back any message received
 */

const WebSocket = require('ws');

const port = process.argv[2] || 9999;
const wss = new WebSocket.Server({ port: port });

console.log(`WebSocket echo server listening on port ${port}`);
console.log('Test with: ws://localhost:' + port);

wss.on('connection', function connection(ws, req) {
  const clientIp = req.socket.remoteAddress;
  console.log(`New connection from ${clientIp}`);

  ws.on('message', function message(data) {
    console.log(`Received: ${data}`);
    // Echo the message back
    ws.send(`Echo: ${data}`);
  });

  ws.on('close', function close(code, reason) {
    console.log(`Connection closed (code: ${code}, reason: ${reason || 'none'})`);
  });

  ws.on('error', function error(err) {
    console.error('WebSocket error:', err);
  });

  // Send a welcome message
  ws.send('Welcome to the echo server!');
});

console.log('Press Ctrl+C to stop the server');