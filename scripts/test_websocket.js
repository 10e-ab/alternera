#!/usr/bin/env node

/**
 * WebSocket Proxy Test Script
 *
 * Usage:
 *   node test_websocket.js [target_url] [proxy_host] [proxy_port]
 *
 * Example:
 *   node test_websocket.js ws://echo.websocket.org localhost 8888
 */

const WebSocket = require('ws');
const readline = require('readline');

// Parse command line arguments
const targetUrl = process.argv[2] || 'ws://echo.websocket.org';
const proxyHost = process.argv[3] || 'localhost';
const proxyPort = process.argv[4] || '8888';

console.log('\n🔌 WebSocket Proxy Test Client');
console.log('================================');
console.log(`Target URL: ${targetUrl}`);
console.log(`Proxy: ${proxyHost}:${proxyPort}`);
console.log('================================\n');

// Parse target URL
const targetUrlParsed = new URL(targetUrl);

// Build proxy URL (replace host and port with proxy)
const proxyUrl = `${targetUrlParsed.protocol}//${proxyHost}:${proxyPort}${targetUrlParsed.pathname}${targetUrlParsed.search}`;

console.log(`📡 Connecting through proxy: ${proxyUrl}`);
console.log(`🎯 Target host header: ${targetUrlParsed.host}\n`);

// Create WebSocket connection through proxy
const ws = new WebSocket(proxyUrl, {
    headers: {
        'Host': targetUrlParsed.host
    }
});

// Set up readline for interactive input
const rl = readline.createInterface({
    input: process.stdin,
    output: process.stdout,
    prompt: '> '
});

// WebSocket event handlers
ws.on('open', function open() {
    console.log('✅ Connected to WebSocket!\n');
    console.log('Commands:');
    console.log('  Type any message and press Enter to send');
    console.log('  Type "ping" to send a ping frame');
    console.log('  Type "close" to disconnect');
    console.log('  Type "exit" or Ctrl+C to quit\n');
    rl.prompt();
});

ws.on('message', function message(data) {
    console.log(`\n📥 Received: ${data}`);
    rl.prompt();
});

ws.on('close', function close(code, reason) {
    console.log(`\n🔴 Connection closed (code: ${code}, reason: ${reason || 'none'})`);
    process.exit(0);
});

ws.on('error', function error(err) {
    console.error('\n❌ WebSocket error:', err.message);
    process.exit(1);
});

// Handle user input
rl.on('line', (input) => {
    const cmd = input.trim().toLowerCase();

    if (cmd === 'exit') {
        console.log('\n👋 Goodbye!');
        ws.close();
        rl.close();
        process.exit(0);
    } else if (cmd === 'close') {
        console.log('🔌 Closing connection...');
        ws.close();
    } else if (cmd === 'ping') {
        if (ws.readyState === WebSocket.OPEN) {
            ws.ping();
            console.log('📤 Sent: PING frame');
        } else {
            console.log('❌ Not connected');
        }
    } else if (input.trim()) {
        if (ws.readyState === WebSocket.OPEN) {
            ws.send(input);
            console.log(`📤 Sent: ${input}`);
        } else {
            console.log('❌ Not connected');
        }
    }
    rl.prompt();
});

// Handle Ctrl+C
rl.on('SIGINT', () => {
    console.log('\n\n👋 Goodbye!');
    ws.close();
    rl.close();
    process.exit(0);
});

// Handle WebSocket pong frames
ws.on('pong', () => {
    console.log('\n📥 Received: PONG frame');
    rl.prompt();
});