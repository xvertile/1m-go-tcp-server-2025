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

# Store benchmark results for final report
declare -A BENCHMARK_RESULTS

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

count_connections() {
    if command -v ss &> /dev/null; then
        ss -tan | grep ":$SERVER_PORT" | grep -c ESTAB 2>/dev/null || echo 0
    elif command -v netstat &> /dev/null; then
        netstat -tan | grep ":$SERVER_PORT" | grep -c ESTABLISHED 2>/dev/null || echo 0
    else
        echo 0
    fi
}

benchmark_server() {
    local server_name=$1
    local results_file="${RESULTS_DIR}/${server_name}_results.txt"
    local metrics_file="${RESULTS_DIR}/${server_name}_metrics.csv"
    
    log "=========================================="
    log "BENCHMARKING: $server_name"
    log "Target Connections: $CONNECTIONS"
    log "Duration: ${DURATION}s"
    log "=========================================="
    
    # Start the server
    if ! start_server "$server_name"; then
        error "Failed to start $server_name"
        return 1
    fi
    
    # Calculate connections per worker
    local connections_per_worker=$((CONNECTIONS / CLIENT_WORKERS))
    local remainder=$((CONNECTIONS % CLIENT_WORKERS))
    
    # Initialize metrics tracking
    echo "timestamp,elapsed_time,connections,memory_mb,throughput_tps" > "$metrics_file"
    local start_time=$(date +%s)
    local start_ns=$(date +%s%N)
    local max_connections=0
    local total_messages=0
    local connection_established_time=0
    
    # Start client workers
    local worker_pids=()
    log "Starting $CLIENT_WORKERS client workers..."
    for ((i=0; i<CLIENT_WORKERS; i++)); do
        local worker_connections=$connections_per_worker
        if [[ $i -eq 0 ]]; then
            worker_connections=$((connections_per_worker + remainder))
        fi
        
        worker_pid=$(run_client_worker $i $worker_connections "$results_file")
        worker_pids+=($worker_pid)
        log "  Worker $i: $worker_connections connections (PID: $worker_pid)"
    done
    
    # Wait for connections to establish
    log "Waiting for connections to establish..."
    local connection_start=$(date +%s)
    local connections_established=false
    
    while [[ $(($(date +%s) - start_time)) -lt $DURATION ]]; do
        local current_time=$(date +%s)
        local elapsed=$((current_time - start_time))
        local current_connections=$(count_connections)
        
        # Check if connections are fully established
        if [[ $connections_established == false && $current_connections -ge $((CONNECTIONS * 90 / 100)) ]]; then
            connection_established_time=$((current_time - connection_start))
            connections_established=true
            success "Connections established in ${connection_established_time}s (${current_connections}/${CONNECTIONS})"
        fi
        
        # Track max connections
        if [[ $current_connections -gt $max_connections ]]; then
            max_connections=$current_connections
        fi
        
        # Get memory usage (RSS in KB, convert to MB)
        local memory_mb=0
        if [[ -n "$SERVER_PID" ]]; then
            memory_mb=$(ps -o rss= -p "$SERVER_PID" 2>/dev/null | awk '{print int($1/1024)}' || echo 0)
        fi
        
        # Calculate throughput from server logs (if available)
        local throughput=0
        local server_log="${RESULTS_DIR}/${server_name}_server.log"
        if [[ -f "$server_log" ]] && command -v grep &> /dev/null; then
            # Look for throughput indicators in recent log entries
            local recent_messages=$(tail -10 "$server_log" 2>/dev/null | grep -o "ops.*rate.*[0-9]\+" | tail -1 | grep -o "[0-9]\+" || echo 0)
            throughput=$recent_messages
        fi
        
        # Log metrics every 5 seconds
        if [[ $((elapsed % 5)) -eq 0 ]]; then
            echo "$(date '+%Y-%m-%d %H:%M:%S'),$elapsed,$current_connections,$memory_mb,$throughput" >> "$metrics_file"
            
            # Real-time status
            printf "\r${BLUE}[%02d:%02d]${NC} Connections: ${GREEN}%d${NC}/%d | Memory: ${YELLOW}%dMB${NC} | TPS: ${CYAN}%d${NC}" \
                $((elapsed/60)) $((elapsed%60)) "$current_connections" "$CONNECTIONS" "$memory_mb" "$throughput"
        fi
        
        sleep 1
    done
    
    echo ""  # New line after progress
    
    # Final measurements
    local end_time=$(date +%s)
    local end_ns=$(date +%s%N)
    local total_time=$((end_time - start_time))
    local final_connections=$(count_connections)
    local final_memory=$(ps -o rss= -p "$SERVER_PID" 2>/dev/null | awk '{print int($1/1024)}' || echo 0)
    
    # Stop client workers
    log "Stopping client workers..."
    for pid in "${worker_pids[@]}"; do
        kill $pid 2>/dev/null || true
    done
    
    # Wait for clean shutdown and get final throughput metrics
    sleep 3
    
    # Calculate average throughput from metrics
    local avg_throughput=0
    if [[ -f "$metrics_file" ]]; then
        avg_throughput=$(awk -F',' 'NR>1 && $5>0 {sum+=$5; count++} END {if(count>0) print int(sum/count); else print 0}' "$metrics_file")
    fi
    
    # Calculate latency (connection establishment time)
    local latency="${connection_established_time}s"
    if [[ $connection_established_time -eq 0 ]]; then
        latency="N/A"
    fi
    
    # Collect detailed results
    {
        echo "=== BENCHMARK RESULTS: $server_name ==="
        echo "Date: $(date)"
        echo ""
        echo "=== Configuration ==="
        echo "Target Connections: $CONNECTIONS"
        echo "Duration: ${DURATION}s"
        echo "Client Workers: $CLIENT_WORKERS"
        echo ""
        echo "=== Performance Results ==="
        echo "Max Connections: $max_connections"
        echo "Final Connections: $final_connections"
        echo "Connection Establishment: $latency"
        echo "Average Throughput: ${avg_throughput} TPS"
        echo "Peak Memory Usage: ${final_memory} MB"
        echo "Total Test Time: ${total_time}s"
        echo ""
        echo "=== Summary ==="
        printf "%-25s %10s %10s\n" "Server Type" "Throughput" "Latency"
        printf "%-25s %10s %10s\n" "$server_name" "${avg_throughput}" "$latency"
        echo ""
    } > "$results_file"
    
    # Append detailed logs
    echo "=== Client Worker Logs ===" >> "$results_file"
    for ((i=0; i<CLIENT_WORKERS; i++)); do
        local worker_log="${results_file}_worker_${i}.log"
        if [[ -f "$worker_log" ]]; then
            echo "--- Worker $i ---" >> "$results_file"
            tail -20 "$worker_log" >> "$results_file"
            echo "" >> "$results_file"
        fi
    done
    
    # Append server logs
    local server_log="${RESULTS_DIR}/${server_name}_server.log"
    if [[ -f "$server_log" ]]; then
        echo "=== Server Log (last 50 lines) ===" >> "$results_file"
        tail -50 "$server_log" >> "$results_file"
    fi
    
    stop_server
    
    # Display summary
    success "Benchmark completed for $server_name:"
    success "  Max Connections: $max_connections/$CONNECTIONS"
    success "  Throughput: ${avg_throughput} TPS"
    success "  Latency: $latency"
    success "  Memory: ${final_memory} MB"
    
    # Store results for final report
    BENCHMARK_RESULTS["$server_name"]="${avg_throughput}:${latency}:${max_connections}:${final_memory}"
    
    return 0
}

generate_report() {
    local report_file="${RESULTS_DIR}/benchmark_summary.txt"
    
    log "Generating comprehensive benchmark report..."
    
    # Create detailed report file
    {
        echo "=== Go TCP Server Benchmark Report 2025 ==="
        echo "Date: $(date)"
        echo "Target Connections: $CONNECTIONS"
        echo "Duration: ${DURATION}s" 
        echo "Client Workers: $CLIENT_WORKERS"
        echo "Go Version: $(go version)"
        echo "System: $(uname -a)"
        echo ""
        
        # Performance Summary Table (like original format)
        echo "=== PERFORMANCE RESULTS ==="
        printf "%-30s %15s %10s\n" "Implementation" "Throughput(TPS)" "Latency"
        echo "$(printf '%.0s-' {1..60})"
        
        # Sort results by throughput (descending)
        local sorted_results=()
        for server_name in "${!BENCHMARK_RESULTS[@]}"; do
            local result="${BENCHMARK_RESULTS[$server_name]}"
            local throughput=$(echo "$result" | cut -d':' -f1)
            sorted_results+=("$throughput:$server_name")
        done
        
        # Sort and display
        if [[ ${#sorted_results[@]} -gt 0 ]]; then
            IFS=$'\n' sorted=($(sort -rn -t: -k1 <<<"${sorted_results[*]}"))
            unset IFS
            
            for entry in "${sorted[@]}"; do
                local server_name=$(echo "$entry" | cut -d':' -f2)
                local result="${BENCHMARK_RESULTS[$server_name]}"
                local throughput=$(echo "$result" | cut -d':' -f1)
                local latency=$(echo "$result" | cut -d':' -f2)
                local max_conn=$(echo "$result" | cut -d':' -f3)
                local memory=$(echo "$result" | cut -d':' -f4)
                
                # Map internal names to display names
                local display_name="$server_name"
                case "$server_name" in
                    "simple") display_name="goroutine-per-conn" ;;
                    "epoll") display_name="single epoll" ;;
                    "epoll_throughput") display_name="epoll with metrics" ;;
                    "prefork") display_name="prefork" ;;
                    "workerpool") display_name="workerpool" ;;
                    "io_epoll") display_name="io intensive epoll" ;;
                    "io_goroutine") display_name="io intensive goroutine" ;;
                    "cpu_epoll") display_name="cpu intensive epoll" ;;
                    "cpu_goroutine") display_name="cpu intensive goroutine" ;;
                esac
                
                printf "%-30s %15s %10s\n" "$display_name" "$throughput" "$latency"
            done
        else
            echo "No benchmark results available"
        fi
        
        echo ""
        echo "=== DETAILED RESULTS ==="
        for server_name in "${!BENCHMARK_RESULTS[@]}"; do
            local result="${BENCHMARK_RESULTS[$server_name]}"
            local throughput=$(echo "$result" | cut -d':' -f1)
            local latency=$(echo "$result" | cut -d':' -f2)
            local max_conn=$(echo "$result" | cut -d':' -f3)
            local memory=$(echo "$result" | cut -d':' -f4)
            
            echo "--- $server_name ---"
            echo "  Throughput: $throughput TPS"
            echo "  Latency: $latency"
            echo "  Max Connections: $max_conn"
            echo "  Peak Memory: $memory MB"
            echo ""
        done
        
        echo "Detailed logs and metrics available in: $RESULTS_DIR"
    } > "$report_file"
    
    success "Report generated: $report_file"
    
    # Display formatted summary to console
    echo ""
    echo -e "${GREEN}╔════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${GREEN}║              TCP SERVER BENCHMARK RESULTS 2025            ║${NC}"
    echo -e "${GREEN}╚════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    echo -e "${BLUE}Configuration:${NC}"
    echo -e "  Target Connections: ${YELLOW}$CONNECTIONS${NC}"
    echo -e "  Test Duration: ${YELLOW}${DURATION}s${NC}"
    echo -e "  Client Workers: ${YELLOW}$CLIENT_WORKERS${NC}"
    echo ""
    echo -e "${BLUE}Performance Results:${NC}"
    printf "${CYAN}%-30s %15s %10s${NC}\n" "Implementation" "Throughput(TPS)" "Latency"
    echo "$(printf "${CYAN}%.0s─${NC}" {1..60})"
    
    # Display sorted results in console
    if [[ ${#sorted_results[@]} -gt 0 ]]; then
        IFS=$'\n' sorted=($(sort -rn -t: -k1 <<<"${sorted_results[*]}"))
        unset IFS
        
        for entry in "${sorted[@]}"; do
            local server_name=$(echo "$entry" | cut -d':' -f2)
            local result="${BENCHMARK_RESULTS[$server_name]}"
            local throughput=$(echo "$result" | cut -d':' -f1)
            local latency=$(echo "$result" | cut -d':' -f2)
            
            # Color code by performance
            local color="$NC"
            if [[ $throughput -gt 300000 ]]; then
                color="$GREEN"  # High performance
            elif [[ $throughput -gt 100000 ]]; then
                color="$YELLOW" # Medium performance
            else
                color="$RED"    # Lower performance
            fi
            
            # Map to display name
            local display_name="$server_name"
            case "$server_name" in
                "simple") display_name="goroutine-per-conn" ;;
                "epoll") display_name="single epoll" ;;
                "epoll_throughput") display_name="epoll with metrics" ;;
                "prefork") display_name="prefork" ;;
                "workerpool") display_name="workerpool" ;;
                "io_epoll") display_name="io intensive epoll" ;;
                "io_goroutine") display_name="io intensive goroutine" ;;
                "cpu_epoll") display_name="cpu intensive epoll" ;;
                "cpu_goroutine") display_name="cpu intensive goroutine" ;;
            esac
            
            printf "${color}%-30s %15s %10s${NC}\n" "$display_name" "$throughput" "$latency"
        done
    fi
    
    echo ""
    echo -e "${GREEN}Full report available at:${NC} $report_file"
    echo ""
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