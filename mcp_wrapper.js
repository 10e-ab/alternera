#!/usr/bin/env node

const http = require('http');
const readline = require('readline');

const MCP_URL = 'http://localhost:4000/ash_ai/mcp';

// Create readline interface for stdin/stdout
const rl = readline.createInterface({
  input: process.stdin,
  output: process.stdout,
  terminal: false
});

// Handle incoming JSON-RPC messages from Claude CLI
rl.on('line', (input) => {
  try {
    const message = JSON.parse(input);
    
    // Forward the message to the ash_ai MCP server
    const postData = JSON.stringify(message);
    
    const options = {
      hostname: 'localhost',
      port: 4000,
      path: '/ash_ai/mcp',
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'Accept': 'application/json',
        'Content-Length': Buffer.byteLength(postData)
      }
    };
    
    const req = http.request(options, (res) => {
      let data = '';
      
      res.on('data', (chunk) => {
        data += chunk;
      });
      
      res.on('end', () => {
        try {
          // Forward the response back to Claude CLI
          console.log(data);
        } catch (e) {
          console.error('Failed to parse response:', e);
        }
      });
    });
    
    req.on('error', (err) => {
      console.error('HTTP request error:', err);
    });
    
    req.write(postData);
    req.end();
    
  } catch (e) {
    console.error('Failed to parse JSON:', e);
  }
});

rl.on('close', () => {
  process.exit(0);
});