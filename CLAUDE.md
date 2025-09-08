# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

This is a Go TCP server benchmark project that tests different approaches to handling 1 million concurrent connections. The project contains 13 different server implementations comparing goroutine-per-connection vs epoll-based approaches, along with various optimization techniques.

## Architecture

The project is organized into numbered directories, each containing a specific server implementation:

- **1_simple_tcp_server**: Basic goroutine-per-connection approach
- **2_epoll_server**: Single epoll-based server 
- **3_epoll_server_throughputs**: Epoll server with throughput/latency testing
- **4_epoll_client**: Epoll-based client implementation
- **5_multiple_client**: Multiple epoll client connections
- **6_multiple_server**: Multiple epoll server implementation
- **7_server_prefork**: Apache prefork-style server
- **8_server_workerpool**: Reactor pattern with multiple event loops
- **9_few_clients_high_throughputs**: Simple server for throughput testing
- **10_io_intensive_epoll_server**: I/O-bound epoll server
- **11_io_intensive_goroutine**: I/O-bound goroutine server
- **12_cpu_intensive_epoll_server**: CPU-bound epoll server
- **13_cpu_intensive_goroutine**: CPU-bound goroutine server

### Key Components

- **Epoll implementations**: Linux-specific (`epoll_linux.go`) and cross-platform fallback (`epoll_other.go`) files using build tags
- **Client**: Both standalone `client.go` and epoll-based clients for testing
- **Performance profiling**: Built-in pprof server on port 6060

## Development Commands

### Building

Build individual servers:
```bash
cd <server_directory>
go build -o server .
```

Build clients with static linking:
```bash
go build --tags "static netgo" -o client .
```

### Running Tests

Run unit tests (where available):
```bash
go test .
```

Example in `12_cpu_intensive_epoll_server`:
```bash
cd 12_cpu_intensive_epoll_server
go test .
```

### Performance Analysis

Start pprof for heap analysis:
```bash
./pprof_heap.sh
# or manually:
go tool pprof http://localhost:6060/debug/pprof/heap
```

Start pprof for goroutine analysis:
```bash
./pprof_goroutine.sh
# or manually:
go tool pprof http://localhost:6060/debug/pprof/goroutine
```

### Docker-based Testing

Setup multiple client instances for million-connection testing:
```bash
./setup.sh <connections> <replicas> <server_ip>
```

Generate performance reports:
```bash
./report.sh <number_of_replicas>
```

Clean up Docker containers:
```bash
./destroy.sh
```

## Code Patterns

### Build Tags
The project uses Go build tags to provide Linux-specific epoll implementations:
- `epoll_linux.go` - Contains actual epoll syscall implementations
- `epoll_other.go` - Contains stub implementations for non-Linux platforms

### Server Structure
Most servers follow this pattern:
1. Set resource limits with `setLimit()`
2. Start HTTP pprof server on port 6060
3. Listen on TCP port 8972
4. Handle connections based on the specific approach (goroutines vs epoll)

### Client Structure
Clients typically:
1. Parse command-line flags for connection count and server IP
2. Set resource limits
3. Establish connections to server port 8972
4. Send periodic messages and measure performance

## Dependencies

Key external dependencies:
- `github.com/libp2p/go-reuseport` - For socket reuse
- `github.com/rcrowley/go-metrics` - For performance metrics
- `golang.org/x/sys/unix` - For Linux syscall access

## Performance Notes

The project is designed to test extreme connection loads (1 million connections). System tuning is required:
- Increase file descriptor limits
- Tune TCP connection parameters
- Use Docker networking namespaces to avoid port exhaustion

Default test server runs on port 8972, pprof on 6060.