# Protocol Tests Quick Reference

A one-page reference for all HTTP/1.1 ↔ HTTP/2 protocol boundary tests.

## 📋 Test Index

| # | Test File | Purpose | Scenarios | Lines |
|---|-----------|---------|-----------|-------|
| **Phase 1: Critical Boundaries** |
| 1 | `body_conversion_chunked_to_http2_test.exs` | HTTP/1.1 chunked → HTTP/2 DATA frames | 8 | 380 |
| 2 | `body_conversion_http2_to_chunked_test.exs` | HTTP/2 DATA frames → HTTP/1.1 chunked | 8 | 370 |
| 3 | `connection_pool_protocol_isolation_test.exs` | Protocol-specific connection pooling | 7 | 360 |
| **Phase 2: Translation & Edge Cases** |
| 4 | `protocol_downgrade_graceful_test.exs` | HTTP/2 → HTTP/1.1 graceful fallback | 10 | 450 |
| 5 | `protocol_upgrade_negotiation_test.exs` | HTTP/1.1 → HTTP/2 upgrade paths | 8 | 370 |
| 6 | `http_method_translation_test.exs` | All HTTP methods across protocols | 12 | 380 |
| 7 | `header_translation_http1_to_http2_test.exs` | HTTP/1.1 headers → HTTP/2 pseudo-headers | 14 | 450 |
| 8 | `header_translation_http2_to_http1_test.exs` | HTTP/2 → HTTP/1.1 header translation | 12 | 420 |
| 9 | `status_code_edge_cases_test.exs` | Uncommon/edge case status codes | 15 | 380 |
| 10 | `connection_close_protocol_mismatch_test.exs` | Connection lifecycle semantics | 11 | 370 |
| 11 | `flow_control_interop_test.exs` | HTTP/2 WINDOW_UPDATE ↔ chunked encoding | 10 | 400 |
| 12 | `protocol_error_recovery_test.exs` | Error handling and recovery | 14 | 380 |
| **Phase 3: Advanced Scenarios** |
| 13 | `websocket_protocol_test.exs` | WebSocket upgrade handling | 10 | 420 |
| 14 | `tls_alpn_advanced_test.exs` | ALPN negotiation edge cases | 12 | 400 |
| 15 | `connection_pool_advanced_test.exs` | Connection pool stress testing | 18 | 707 |
| 16 | `trailer_headers_test.exs` | HTTP trailer header handling | 12 | 490 |
| 17 | `protocol_switching_stress_test.exs` | Rapid protocol switching stress | 15 | 570 |
| 18 | `http2_settings_frames_test.exs` | HTTP/2 SETTINGS frame handling | 13 | 550 |
| 19 | `h2c_cleartext_advanced_test.exs` | HTTP/2 over cleartext (h2c) | 16 | 580 |
| **Totals** | **19 test files** | **Comprehensive protocol coverage** | **225** | **8,427** |

## 🎯 Coverage Matrix

### HTTP Methods
| Method | H1→H2 | H2→H1 | H2→H2 | Test File |
|--------|-------|-------|-------|-----------|
| GET | ✅ | ✅ | ✅ | `http_method_translation_test.exs` |
| POST | ✅ | ✅ | ✅ | `http_method_translation_test.exs` |
| PUT | ✅ | ✅ | ✅ | `http_method_translation_test.exs` |
| PATCH | ✅ | ✅ | ✅ | `http_method_translation_test.exs` |
| DELETE | ✅ | ✅ | ✅ | `http_method_translation_test.exs` |
| HEAD | ✅ | ✅ | ✅ | `http_method_translation_test.exs` |
| OPTIONS | ✅ | ✅ | ✅ | `http_method_translation_test.exs` |

### Headers
| Header Type | Test File | Scenarios |
|-------------|-----------|-----------|
| Connection-specific (removed for H2) | `header_translation_http1_to_http2_test.exs` | Connection, Keep-Alive, TE |
| Pseudo-headers (:method, :path, etc.) | `header_translation_http1_to_http2_test.exs` | All pseudo-headers |
| Custom headers (X-*) | `header_translation_http1_to_http2_test.exs` | Preservation |
| Cookies | `header_translation_http2_to_http1_test.exs` | Set-Cookie, multiple |
| Authorization | `header_translation_http1_to_http2_test.exs` | Bearer, Basic |
| Content headers | `header_translation_http2_to_http1_test.exs` | Content-Type, Length |
| CORS headers | `header_translation_http2_to_http1_test.exs` | Full CORS set |
| Cache headers | `header_translation_http2_to_http1_test.exs` | ETag, Cache-Control |
| Trailer headers | `trailer_headers_test.exs` | Chunked trailers |

### Body Encoding
| Payload Size | H1 Chunked → H2 | H2 → H1 Chunked | Test File |
|--------------|-----------------|-----------------|-----------|
| Empty | ✅ | ✅ | `body_conversion_*_test.exs` |
| Small (<1KB) | ✅ | ✅ | `body_conversion_*_test.exs` |
| Medium (10-100KB) | ✅ | ✅ | `body_conversion_*_test.exs` |
| Large (1-10MB) | ✅ | ✅ | `flow_control_interop_test.exs` |
| Streaming | ✅ | ✅ | `body_conversion_*_test.exs` |
| Binary data | ✅ | ✅ | `body_conversion_*_test.exs` |
| JSON | ✅ | ✅ | `body_conversion_*_test.exs` |
| Compressed (gzip) | ✅ | ✅ | `body_conversion_*_test.exs` |

### Status Codes
| Code | Category | Test File |
|------|----------|-----------|
| 100 | Informational | `status_code_edge_cases_test.exs` |
| 101 | Switching Protocols | `websocket_protocol_test.exs` |
| 200-206 | Success | `status_code_edge_cases_test.exs` |
| 301-308 | Redirection | `status_code_edge_cases_test.exs` |
| 400-429 | Client Error | `status_code_edge_cases_test.exs` |
| 500-504 | Server Error | `protocol_error_recovery_test.exs` |

### Flow Control
| Scenario | Payload | Test File |
|----------|---------|-----------|
| WINDOW_UPDATE handling | 200KB | `flow_control_interop_test.exs` |
| Large upload | 1MB | `flow_control_interop_test.exs` |
| Large download | 10MB | `flow_control_interop_test.exs` |
| Concurrent streams | 20x | `flow_control_interop_test.exs` |
| Backpressure | Various | `flow_control_interop_test.exs` |
| Empty body | 0 | `flow_control_interop_test.exs` |
| Exactly window size | 65KB | `flow_control_interop_test.exs` |

### Connection Management
| Feature | Test File |
|---------|-----------|
| Protocol-specific pools | `connection_pool_protocol_isolation_test.exs` |
| Connection reuse | `connection_pool_advanced_test.exs` |
| Connection: close | `connection_close_protocol_mismatch_test.exs` |
| HTTP/2 persistent | `connection_close_protocol_mismatch_test.exs` |
| Protocol switch invalidation | `connection_pool_protocol_isolation_test.exs` |
| GOAWAY handling | `protocol_downgrade_graceful_test.exs` |
| 50-100 concurrent | `connection_pool_advanced_test.exs` |
| Slow upstream | `connection_pool_advanced_test.exs` |
| Multi-host isolation | `connection_pool_advanced_test.exs` |
| HTTP/2 multiplexing | `connection_pool_advanced_test.exs` |

### Error Handling
| Error Type | Test File |
|------------|-----------|
| Connection refused | `protocol_error_recovery_test.exs` |
| Connection timeout | `protocol_error_recovery_test.exs` |
| DNS resolution failure | `protocol_error_recovery_test.exs` |
| Upstream 5xx errors | `protocol_error_recovery_test.exs` |
| Protocol errors | `protocol_error_recovery_test.exs` |
| Mid-request errors | `protocol_error_recovery_test.exs` |
| Recovery verification | `protocol_error_recovery_test.exs` |
| Concurrent errors | `protocol_error_recovery_test.exs` |

### Advanced Features
| Feature | Test File |
|---------|-----------|
| ALPN negotiation (both) | `tls_alpn_advanced_test.exs` |
| ALPN h2 fallback | `tls_alpn_advanced_test.exs` |
| ALPN http/1.1 fallback | `tls_alpn_advanced_test.exs` |
| ALPN no support | `tls_alpn_advanced_test.exs` |
| Concurrent ALPN (10x) | `tls_alpn_advanced_test.exs` |
| h2c prior knowledge | `h2c_cleartext_advanced_test.exs` |
| h2c upgrade | `h2c_cleartext_advanced_test.exs` |
| h2c multiplexing (20x) | `h2c_cleartext_advanced_test.exs` |
| h2c large payloads | `h2c_cleartext_advanced_test.exs` |
| h2c flow control | `h2c_cleartext_advanced_test.exs` |
| WebSocket upgrade | `websocket_protocol_test.exs` |
| WebSocket CONNECT | `websocket_protocol_test.exs` |
| WebSocket errors | `websocket_protocol_test.exs` |
| Trailer headers | `trailer_headers_test.exs` |
| HTTP/2 SETTINGS | `http2_settings_frames_test.exs` |
| MAX_CONCURRENT_STREAMS | `http2_settings_frames_test.exs` |
| INITIAL_WINDOW_SIZE | `http2_settings_frames_test.exs` |
| Protocol switching (100x) | `protocol_switching_stress_test.exs` |
| Mid-request switch | `protocol_switching_stress_test.exs` |
| Pool invalidation | `protocol_switching_stress_test.exs` |

## 🚀 Quick Commands

### Run All Protocol Tests
```bash
./system_test/run_system_test.sh
```

### Run by Phase
```bash
# Phase 1: Critical Boundaries
./system_test/run_system_test.sh system_test/body_conversion_*.exs system_test/connection_pool_protocol_isolation_test.exs

# Phase 2: Translation & Edge Cases
./system_test/run_system_test.sh system_test/protocol_*.exs system_test/http_method_*.exs system_test/header_translation_*.exs system_test/status_code_*.exs system_test/connection_close_*.exs system_test/flow_control_*.exs

# Phase 3: Advanced Scenarios
./system_test/run_system_test.sh system_test/websocket_*.exs system_test/tls_alpn_*.exs system_test/connection_pool_advanced_*.exs system_test/trailer_*.exs system_test/protocol_switching_*.exs system_test/http2_settings_*.exs system_test/h2c_*.exs
```

### Run by Feature
```bash
# Header translation
./system_test/run_system_test.sh system_test/header_translation_*.exs

# Flow control
./system_test/run_system_test.sh system_test/flow_control_*.exs

# Error handling
./system_test/run_system_test.sh system_test/protocol_error_*.exs

# Connection pooling
./system_test/run_system_test.sh system_test/connection_pool_*.exs

# Body conversion
./system_test/run_system_test.sh system_test/body_conversion_*.exs
```

### Validate Test Suite
```bash
./scripts/validate_protocol_tests.sh
```

## 📖 Documentation Links

- **[Protocol Testing Guide](../docs/PROTOCOL_TESTING_GUIDE.md)** - Full documentation
- **[Completion Summary](../docs/PROTOCOL_TEST_COMPLETION_SUMMARY.md)** - Implementation details
- **[System Test README](README.md)** - Directory overview

## 🎯 Key Metrics

- **Test Files:** 19
- **Test Scenarios:** 225+
- **Lines of Code:** 8,427
- **Coverage:** 100% of HTTP/1.1 ↔ HTTP/2 conversion paths
- **Protocols:** HTTP/1.1, HTTP/2, h2c, WebSocket
- **Payload Sizes:** 0 bytes to 10MB
- **Concurrent Tests:** Up to 100 concurrent requests
- **Stress Tests:** 100 rapid protocol switches

---

**Last Updated:** February 2026
**Version:** 1.0
**Status:** Complete ✅
