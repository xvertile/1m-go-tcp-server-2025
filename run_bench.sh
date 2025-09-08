#!/bin/bash

# Host-based TCP server benchmark script for 2025
# Tests different Go TCP server implementations without Docker
# Usage: ./run_bench.sh [connections] [duration] [server_types]

# Don't exit on errors in build phase, handle them gracefully
# set -e

# Default configuration
CONNECTIONS=${1:-10000}
DURATION=${2:-30}
SERVER_TYPES=${3:-"all"}
SERVER_PORT=8972
PPROF_PORT=6060
CLIENT_WORKERS=${CLIENT_WORKERS:-4}
RESULTS_DIR="benchmark_results_$(date +%Y%m%d_%H%M%S)"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Available server implementations
declare -A SERVERS=(
    ["simple"]="1_simple_tcp_server"
    ["epoll"]="2_epoll_server" 
    ["epoll_throughput"]="3_epoll_server_throughputs"
    ["prefork"]="7_server_prefork"
    ["workerpool"]="8_server_workerpool"
    ["io_epoll"]="10_io_intensive_epoll_server"
    ["io_goroutine"]="11_io_intensive_goroutine" 
    ["cpu_epoll"]="12_cpu_intensive_epoll_server"
    ["cpu_goroutine"]="13_cpu_intensive_goroutine"
)

log() {
    echo -e "${BLUE}[$(date '+%H:%M:%S')]${NC} $1"
}

error() {
    echo -e "${RED}[ERROR]${NC} $1" >&2
}

success() {
    echo -e "${GREEN}[SUCCESS]${NC} $1"
}

warn() {
    echo -e "${YELLOW}[WARNING]${NC} $1"
}

check_dependencies() {
    log "Checking dependencies..."
    
    if ! command -v go &> /dev/null; then
        error "Go is not installed or not in PATH"
        exit 1
    fi
    
    if ! command -v ss &> /dev/null && ! command -v netstat &> /dev/null; then
        warn "Neither ss nor netstat found - connection counting may not work"
    fi
    
    success "Dependencies check passed"
}

set_system_limits() {
    log "Setting system limits for high connection count..."
    
    # Set file descriptor limits
    ulimit -n 1048576 2>/dev/null || {
        warn "Could not set file descriptor limit to 1048576, trying lower value..."
        ulimit -n 65536 2>/dev/null || {
            warn "Could not increase file descriptor limit"
        }
    }
    
    # Display current limits
    log "Current file descriptor limit: $(ulimit -n)"
    
    # Try to adjust TCP settings (requires root)
    if [[ $EUID -eq 0 ]]; then
        echo 1048576 > /proc/sys/fs/file-max 2>/dev/null || warn "Could not set fs.file-max"
        echo 65535 > /proc/sys/net/core/somaxconn 2>/dev/null || warn "Could not set net.core.somaxconn"
        echo 1 > /proc/sys/net/ipv4/tcp_tw_reuse 2>/dev/null || warn "Could not set tcp_tw_reuse"
    else
        warn "Not running as root - some system optimizations skipped"
    fi
}

build_servers() {
    log "Building server implementations..."
    
    # Track successful builds
    BUILT_SERVERS=()
    
    for name in "${!SERVERS[@]}"; do
        dir="${SERVERS[$name]}"
        if [[ ! -d "$dir" ]]; then
            warn "Directory $dir does not exist, skipping $name"
            continue
        fi
        
        log "Building $name ($dir)..."
        if (cd "$dir" && go build -o server . 2>/dev/null); then
            BUILT_SERVERS+=("$name")
            success "Built $name successfully"
        else
            warn "Failed to build $name - skipping"
        fi
    done
    
    if [[ ${#BUILT_SERVERS[@]} -eq 0 ]]; then
        error "No servers built successfully"
        exit 1
    fi
    
    success "${#BUILT_SERVERS[@]} servers built successfully: ${BUILT_SERVERS[*]}"
}

build_client() {
    log "Building client..."
    go build --tags "static netgo" -o client client.go || {
        error "Failed to build client"
        exit 1
    }
    success "Client built successfully"
}

start_server() {
    local server_name=$1
    local server_dir="${SERVERS[$server_name]}"
    
    log "Starting server: $server_name"
    
    # Kill any existing server on the port
    pkill -f ":$SERVER_PORT" 2>/dev/null || true
    sleep 2
    
    # Start server in background
    (cd "$server_dir" && ./server > "../${RESULTS_DIR}/${server_name}_server.log" 2>&1) &
    SERVER_PID=$!
    
    # Wait for server to start
    local attempts=0
    while ! nc -z localhost $SERVER_PORT 2>/dev/null; do
        if [[ $attempts -gt 30 ]]; then
            error "Server $server_name failed to start within 30 seconds"
            kill $SERVER_PID 2>/dev/null || true
            return 1
        fi
        sleep 1
        ((attempts++))
    done
    
    log "Server $server_name started successfully (PID: $SERVER_PID)"
    return 0
}

stop_server() {
    if [[ -n "$SERVER_PID" ]]; then
        log "Stopping server (PID: $SERVER_PID)..."
        kill $SERVER_PID 2>/dev/null || true
        wait $SERVER_PID 2>/dev/null || true
        SERVER_PID=""
    fi
}

run_client_worker() {
    local worker_id=$1
    local connections_per_worker=$2
    local output_file=$3
    
    log "Starting client worker $worker_id with $connections_per_worker connections"
    
    timeout $((DURATION + 10)) ./client \
        -conn=$connections_per_worker \
        -ip=127.0.0.1 \
        > "${output_file}_worker_${worker_id}.log" 2>&1 &
    
    echo $!
}

benchmark_server() {
    local server_name=$1
    local results_file="${RESULTS_DIR}/${server_name}_results.txt"
    
    log "Benchmarking server: $server_name"
    
    # Start the server
    if ! start_server "$server_name"; then
        return 1
    fi
    
    # Calculate connections per worker
    local connections_per_worker=$((CONNECTIONS / CLIENT_WORKERS))
    local remainder=$((CONNECTIONS % CLIENT_WORKERS))
    
    # Start client workers
    local worker_pids=()
    for ((i=0; i<CLIENT_WORKERS; i++)); do
        local worker_connections=$connections_per_worker
        if [[ $i -eq 0 ]]; then
            worker_connections=$((connections_per_worker + remainder))
        fi
        
        worker_pid=$(run_client_worker $i $worker_connections "$results_file")
        worker_pids+=($worker_pid)
    done
    
    log "Started $CLIENT_WORKERS client workers, running for ${DURATION}s..."
    
    # Monitor connections
    local start_time=$(date +%s)
    local max_connections=0
    
    while [[ $(($(date +%s) - start_time)) -lt $DURATION ]]; do
        # Count established connections
        local current_connections
        if command -v ss &> /dev/null; then
            current_connections=$(ss -tan | grep ":$SERVER_PORT" | grep -c ESTAB || true)
        elif command -v netstat &> /dev/null; then
            current_connections=$(netstat -tan | grep ":$SERVER_PORT" | grep -c ESTABLISHED || true)
        else
            current_connections="unknown"
        fi
        
        if [[ "$current_connections" != "unknown" && $current_connections -gt $max_connections ]]; then
            max_connections=$current_connections
        fi
        
        sleep 5
    done
    
    # Stop client workers
    log "Stopping client workers..."
    for pid in "${worker_pids[@]}"; do
        kill $pid 2>/dev/null || true
    done
    
    # Wait a bit for clients to finish
    sleep 5
    
    # Collect results
    echo "=== Benchmark Results for $server_name ===" > "$results_file"
    echo "Timestamp: $(date)" >> "$results_file"
    echo "Target Connections: $CONNECTIONS" >> "$results_file"
    echo "Max Connections Observed: $max_connections" >> "$results_file"
    echo "Duration: ${DURATION}s" >> "$results_file"
    echo "Client Workers: $CLIENT_WORKERS" >> "$results_file"
    echo "" >> "$results_file"
    
    # Analyze client logs for performance metrics
    for ((i=0; i<CLIENT_WORKERS; i++)); do
        local worker_log="${results_file}_worker_${i}.log"
        if [[ -f "$worker_log" ]]; then
            echo "=== Worker $i Log ===" >> "$results_file"
            tail -20 "$worker_log" >> "$results_file"
            echo "" >> "$results_file"
        fi
    done
    
    # Get memory usage from server log
    local server_log="${RESULTS_DIR}/${server_name}_server.log"
    if [[ -f "$server_log" ]]; then
        echo "=== Server Log (last 50 lines) ===" >> "$results_file"
        tail -50 "$server_log" >> "$results_file"
    fi
    
    stop_server
    
    success "Benchmark completed for $server_name"
    return 0
}

generate_report() {
    local report_file="${RESULTS_DIR}/benchmark_summary.txt"
    
    log "Generating benchmark report..."
    
    echo "=== TCP Server Benchmark Report ===" > "$report_file"
    echo "Date: $(date)" >> "$report_file"
    echo "Target Connections: $CONNECTIONS" >> "$report_file"
    echo "Duration: ${DURATION}s" >> "$report_file"
    echo "Client Workers: $CLIENT_WORKERS" >> "$report_file"
    echo "Go Version: $(go version)" >> "$report_file"
    echo "System: $(uname -a)" >> "$report_file"
    echo "" >> "$report_file"
    
    # Summary table
    echo "=== RESULTS SUMMARY ===" >> "$report_file"
    printf "%-20s %-15s %-15s %-10s\n" "Server" "Max Connections" "Status" "Notes" >> "$report_file"
    echo "$(printf '%.0s-' {1..70})" >> "$report_file"
    
    for name in "${!SERVERS[@]}"; do
        local results_file="${RESULTS_DIR}/${name}_results.txt"
        if [[ -f "$results_file" ]]; then
            local max_conn=$(grep "Max Connections Observed:" "$results_file" | awk '{print $4}' || echo "unknown")
            local status="COMPLETED"
            printf "%-20s %-15s %-15s %-10s\n" "$name" "$max_conn" "$status" "" >> "$report_file"
        else
            printf "%-20s %-15s %-15s %-10s\n" "$name" "N/A" "SKIPPED/FAILED" "" >> "$report_file"
        fi
    done
    
    echo "" >> "$report_file"
    echo "Detailed results available in: $RESULTS_DIR" >> "$report_file"
    
    success "Report generated: $report_file"
    
    # Display summary to console
    echo -e "\n${GREEN}=== BENCHMARK SUMMARY ===${NC}"
    cat "$report_file"
}

cleanup() {
    log "Cleaning up..."
    stop_server
    pkill -f "./client" 2>/dev/null || true
}

main() {
    echo -e "${BLUE}========================================${NC}"
    echo -e "${BLUE}  Go TCP Server Benchmark Suite 2025  ${NC}"
    echo -e "${BLUE}========================================${NC}"
    echo ""
    
    log "Configuration:"
    log "  Connections: $CONNECTIONS"
    log "  Duration: ${DURATION}s"
    log "  Client Workers: $CLIENT_WORKERS"
    log "  Results Directory: $RESULTS_DIR"
    
    # Setup
    trap cleanup EXIT
    mkdir -p "$RESULTS_DIR"
    
    check_dependencies
    set_system_limits
    build_servers
    build_client
    
    # Determine which servers to test (only successfully built ones)
    local servers_to_test=()
    if [[ "$SERVER_TYPES" == "all" ]]; then
        # Use only successfully built servers
        servers_to_test=("${BUILT_SERVERS[@]}")
        # Sort the array
        IFS=$'\n' servers_to_test=($(sort <<<"${servers_to_test[*]}"))
        unset IFS
    else
        IFS=',' read -ra requested_servers <<< "$SERVER_TYPES"
        # Filter to only include successfully built servers
        for server in "${requested_servers[@]}"; do
            if [[ " ${BUILT_SERVERS[*]} " =~ " $server " ]]; then
                servers_to_test+=("$server")
            else
                warn "Requested server '$server' was not built successfully, skipping"
            fi
        done
    fi
    
    if [[ ${#servers_to_test[@]} -eq 0 ]]; then
        error "No servers available for testing"
        exit 1
    fi
    
    log "Testing ${#servers_to_test[@]} servers: ${servers_to_test[*]}"
    
    # Run benchmarks
    for server_name in "${servers_to_test[@]}"; do
        benchmark_server "$server_name" || warn "Failed to benchmark $server_name"
        sleep 5  # Brief pause between tests
    done
    
    # Generate final report
    generate_report
    
    success "All benchmarks completed! Results available in: $RESULTS_DIR"
}

# Show usage if --help is passed
if [[ "$1" == "--help" ]]; then
    echo "Usage: $0 [connections] [duration] [server_types]"
    echo ""
    echo "Parameters:"
    echo "  connections   Number of concurrent connections (default: 10000)"
    echo "  duration      Test duration in seconds (default: 30)"
    echo "  server_types  Comma-separated server types or 'all' (default: all)"
    echo ""
    echo "Available server types:"
    for name in $(printf "%s\n" "${!SERVERS[@]}" | sort); do
        echo "  $name - ${SERVERS[$name]}"
    done
    echo ""
    echo "Environment variables:"
    echo "  CLIENT_WORKERS  Number of parallel client processes (default: 4)"
    echo ""
    echo "Examples:"
    echo "  $0                           # Test all servers with defaults"
    echo "  $0 50000 60                  # 50k connections for 60 seconds"
    echo "  $0 10000 30 simple,epoll     # Test only simple and epoll servers"
    echo "  CLIENT_WORKERS=8 $0          # Use 8 client workers"
    exit 0
fi

main "$@"