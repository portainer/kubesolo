#!/bin/sh

set -e

# Put the standard system directories on PATH. iptables, nft, modprobe, semodule
# and apparmor_parser live in the sbin ones, which a root shell started with su
# rather than su - leaves off PATH; KubeSolo inherits this PATH when it is
# started as a daemon or in the foreground.
for _dir in /usr/local/sbin /usr/local/bin /usr/sbin /usr/bin /sbin /bin; do
    case ":$PATH:" in
        *":$_dir:"*) ;;
        *) PATH="${PATH:+$PATH:}$_dir" ;;
    esac
done
export PATH

# Function to handle errors
handle_error() {
    echo "❌ Error: $1"
    exit 1
}

# Function to detect init system
detect_init_system() {
    if command -v systemctl >/dev/null 2>&1 && [ -d /etc/systemd/system ]; then
        echo "systemd"
    elif [ -f /sbin/init ] && /sbin/init --version 2>/dev/null | grep -q upstart; then
        echo "upstart"
    elif command -v openrc >/dev/null 2>&1 || [ -f /sbin/openrc ]; then
        echo "openrc"
    elif [ -d /etc/s6 ] || command -v s6-svc >/dev/null 2>&1; then
        echo "s6"
    elif command -v runit >/dev/null 2>&1 || [ -d /etc/runit ]; then
        echo "runit"
    elif [ -d /etc/init.d ]; then
        echo "sysvinit"
    else
        echo "unknown"
    fi
}

# Function to detect if we're in a container or embedded environment
detect_environment() {
    if [ -f /.dockerenv ] || [ -f /run/.containerenv ]; then
        echo "container"
    elif [ -f /proc/device-tree/model ] && grep -qi "raspberry\|beagle\|odroid" /proc/device-tree/model 2>/dev/null; then
        echo "embedded"
    elif [ "$(uname -m)" = "armv7l" ] || [ "$(uname -m)" = "aarch64" ]; then
        echo "arm"
    else
        echo "standard"
    fi
}

# Function to check for Docker prerequisite
check_docker_prerequisite() {
    echo "🔍 Checking for Docker prerequisite conflicts..."

    # Check if Docker command exists
    if command -v docker >/dev/null 2>&1; then
        handle_error "Docker is installed on this system. Please remove Docker before installing KubeSolo as it can interfere with KubeSolo networking. See: https://docs.kubesolo.io/prerequisites"
    fi

    # Check if Docker daemon is running
    if [ -S /var/run/docker.sock ]; then
        handle_error "Docker daemon appears to be running (socket found at /var/run/docker.sock). Please stop and remove Docker before installing KubeSolo."
    fi

    # Check for Docker systemd service
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl is-active --quiet docker 2>/dev/null; then
            handle_error "Docker service is active. Please stop and remove Docker before installing KubeSolo."
        fi
    fi

    echo "✅ No Docker installation detected"
}

# Function to check hostname RFC 1123 compliance
check_hostname_compliance() {
    echo "🔍 Checking hostname RFC 1123 compliance..."

    # Get the hostname
    CURRENT_HOSTNAME=$(hostname 2>/dev/null || echo "")

    if [ -z "$CURRENT_HOSTNAME" ]; then
        handle_error "Could not determine hostname. Please ensure hostname is properly configured."
    fi

    # Check if hostname contains uppercase letters
    if echo "$CURRENT_HOSTNAME" | grep -q '[A-Z]'; then
        handle_error "Hostname '$CURRENT_HOSTNAME' contains uppercase letters. RFC 1123 requires lowercase only. Please change hostname to lowercase."
    fi

    # Check RFC 1123 subdomain compliance using grep
    # Pattern: must start and end with alphanumeric, contain only lowercase alphanumeric, '-', or '.'
    if ! echo "$CURRENT_HOSTNAME" | grep -qE '^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$'; then
        handle_error "Hostname '$CURRENT_HOSTNAME' is not RFC 1123 compliant. Must contain only lowercase letters, numbers, hyphens, and dots, and must start and end with an alphanumeric character."
    fi

    # Additional check for length (RFC 1123 limit is 63 characters per label)
    if [ ${#CURRENT_HOSTNAME} -gt 253 ]; then
        handle_error "Hostname '$CURRENT_HOSTNAME' is too long (${#CURRENT_HOSTNAME} characters). Maximum allowed is 253 characters."
    fi

    echo "✅ Hostname '$CURRENT_HOSTNAME' is RFC 1123 compliant"
}

# Function to detect Alpine Linux
is_alpine() {
    [ -f /etc/alpine-release ]
}

# Detect the host package manager and the command that installs packages
# non-interactively. Prints nothing when none is recognised.
package_install_command() {
    if command -v apk >/dev/null 2>&1; then
        echo "apk add --no-cache"
    elif command -v dnf >/dev/null 2>&1; then
        echo "dnf install -y"
    elif command -v yum >/dev/null 2>&1; then
        echo "yum install -y"
    elif command -v apt-get >/dev/null 2>&1; then
        echo "apt-get install -y"
    elif command -v zypper >/dev/null 2>&1; then
        echo "zypper --non-interactive install"
    fi
}

# Whether the kernel provides the legacy ip_tables tables. Loads the module
# first, as KubeSolo does on every start, so the answer matches the runtime's
# choice even where the module ships but cannot load (blacklisted, hardened).
# Without it KubeSolo runs kube-proxy in nftables mode.
has_iptables_kernel_support() {
    [ -e /proc/net/ip_tables_names ] && return 0
    modprobe ip_tables >/dev/null 2>&1 || true
    [ -e /proc/net/ip_tables_names ]
}

# Function to check and optionally install the netfilter tools KubeSolo needs.
# iptables is required everywhere (pod masquerade, kube-proxy, CNI portmap).
# nft is also required where kube-proxy runs in nftables mode: on Alpine, whose
# kernels lack the legacy ip_tables module, and wherever ip_tables cannot load.
# Minimal RHEL 10 / CentOS Stream 10 images ship neither tool.
check_netfilter_tools() {
    echo "🔍 Checking iptables and nftables tools..."

    missing=""
    command -v iptables >/dev/null 2>&1 || missing="iptables"
    if is_alpine || ! has_iptables_kernel_support; then
        command -v nft >/dev/null 2>&1 || missing="$missing nftables"
    fi
    missing=$(echo "$missing" | sed 's/^ *//')

    if [ -z "$missing" ]; then
        echo "✅ iptables and nftables tools are available"
        return
    fi

    install_cmd=$(package_install_command)
    if [ -n "$install_cmd" ]; then
        manual_hint="run: $install_cmd $missing"
    else
        manual_hint="install them with your distribution's package manager"
    fi

    if [ "$INSTALL_PREREQS" != "true" ]; then
        handle_error "Required networking packages not found: $missing. Run with --install-prereqs to install them automatically, or $manual_hint"
    fi
    if [ -z "$install_cmd" ]; then
        handle_error "Required networking packages not found: $missing, and no supported package manager (apk, dnf, yum, apt-get, zypper) was detected — $manual_hint"
    fi

    echo "📦 Installing $missing..."
    case "$install_cmd" in
        apt-get*) apt-get update >/dev/null 2>&1 || true ;;
    esac
    # shellcheck disable=SC2086 # word splitting of the command and package list is intended
    $install_cmd $missing || handle_error "Failed to install $missing. Please $manual_hint"
    echo "✅ $missing installed"
}

# Function to check for apparmor_parser where the kernel has AppArmor enabled.
# containerd needs it to load its default profile: without it every container
# runs unconfined, and pods that request an AppArmor profile fail with
# "apparmor is not supported". A warning rather than an error, since everything
# else works; --install-prereqs installs it.
check_apparmor() {
    if ! grep -q '^Y' /sys/module/apparmor/parameters/enabled 2>/dev/null || command -v apparmor_parser >/dev/null 2>&1; then
        return
    fi

    install_cmd=$(package_install_command)
    pkg="apparmor"
    case "$install_cmd" in
        zypper*) pkg="apparmor-parser" ;;
    esac

    if [ "$INSTALL_PREREQS" = "true" ] && [ -n "$install_cmd" ]; then
        echo "📦 Installing $pkg (AppArmor is enabled but apparmor_parser is missing)..."
        case "$install_cmd" in
            apt-get*) apt-get update >/dev/null 2>&1 || true ;;
        esac
        # shellcheck disable=SC2086 # word splitting of the command is intended
        if $install_cmd $pkg && command -v apparmor_parser >/dev/null 2>&1; then
            echo "✅ $pkg installed"
            return
        fi
        echo "⚠️  Could not install $pkg; continuing without it"
    fi

    if [ -n "$install_cmd" ]; then
        hint="run: $install_cmd $pkg"
    else
        hint="install the package that provides apparmor_parser"
    fi
    echo "⚠️  AppArmor is enabled but apparmor_parser is missing: containers will run unconfined, and pods that request an AppArmor profile will fail to start. Re-run with --install-prereqs to install it, or $hint"
}

# Function to check iptables xt_comment module support
check_iptables_comment_module() {
    echo "🔍 Checking iptables xt_comment module support..."

    # Check if iptables command exists (check_netfilter_tools installs it with --install-prereqs)
    if ! command -v iptables >/dev/null 2>&1; then
        handle_error "iptables command not found. Run with --install-prereqs to install it automatically, or install the iptables package."
    fi

    # Test the comment match with a rule in a chain of this run's own, which
    # nothing jumps to, so the rule never matches traffic. A built-in
    # xt_comment is not in /proc/modules and cannot be modprobed, so only a
    # rule shows it.
    _probe=0
    iptables_comment_probe || _probe=$?
    # The rule loads a modular xt_comment by itself; try once more by hand,
    # in case the kernel cannot load modules on demand.
    if [ "$_probe" = 1 ] && modprobe xt_comment 2>/dev/null; then
        _probe=0
        iptables_comment_probe || _probe=$?
    fi
    case "$_probe" in
        0) echo "✅ iptables with xt_comment module support verified" ;;
        1) handle_error "iptables xt_comment module is not available. This module is required for KubeSolo networking. Please ensure your kernel has xt_comment support or install iptables-mod-extra package." ;;
        *)
            # No chain could be created to test in.
            if ! iptables -t filter -L -n >/dev/null 2>&1; then
                handle_error "iptables does not appear to be working properly. Please check iptables installation and kernel module support."
            fi
            echo "⚠️  Could not verify xt_comment module support directly, but iptables appears functional"
            ;;
    esac
}

# iptables_comment_probe returns 0 when iptables can add a rule using the
# comment match, 1 when it cannot, and 2 when it cannot create the chain it
# tests in. It adds the rule to a chain of this run's own, which it removes.
iptables_comment_probe() {
    _probe_comment="kubesolo-xt-comment-probe"
    _now=$(date +%s)
    # Remove the probe chains of runs that died before removing theirs. A
    # chain's name holds when it was made, so only one made over ten minutes
    # ago, whose rules can be listed and are nothing but the probe rule, goes.
    for _stale in $(iptables -t filter -S 2>/dev/null | sed -n 's/^-N \(KS-XT-[0-9]\{10\}-[0-9a-f]\{8\}\)$/\1/p'); do
        _made=${_stale#KS-XT-}
        _made=${_made%%-*}
        [ $((_now - _made)) -gt 600 ] || continue
        _rules=$(iptables -t filter -S "$_stale" 2>/dev/null) || continue
        _other=$(printf '%s\n' "$_rules" | grep -v -x -e "-N $_stale" -e "-A $_stale -m comment --comment $_probe_comment -j RETURN") || true
        [ -z "$_other" ] || continue
        if iptables -t filter -F "$_stale" 2>/dev/null; then
            iptables -t filter -X "$_stale" 2>/dev/null || true
        fi
    done

    # A new random name for each attempt, in case one is taken.
    _chain=""
    for _try in 1 2 3; do
        _rand=$(od -An -N4 -tx4 /dev/urandom 2>/dev/null | tr -d ' \n')
        if iptables -t filter -N "KS-XT-$_now-$_rand" 2>/dev/null; then
            _chain="KS-XT-$_now-$_rand"
            break
        fi
    done
    [ -n "$_chain" ] || return 2
    _ok=1
    iptables -t filter -A "$_chain" -m comment --comment "$_probe_comment" -j RETURN 2>/dev/null && _ok=0
    iptables -t filter -F "$_chain" 2>/dev/null || true
    iptables -t filter -X "$_chain" 2>/dev/null || true
    return $_ok
}

# On Alpine (OpenRC), the cgroups service must be enabled and running so that
# the cgroupv2 controllers are available before kubesolo starts.
# Without it /sys/fs/cgroup/cgroup.controllers is empty after a fresh install.
ensure_alpine_cgroups_service() {
    if ! is_alpine; then
        return
    fi

    # Only relevant on OpenRC systems
    if ! command -v rc-update >/dev/null 2>&1; then
        return
    fi

    # Check if controllers are already available (service may already be running)
    local available
    available=$(cat /sys/fs/cgroup/cgroup.controllers 2>/dev/null || echo "")
    if [ -n "$available" ]; then
        return
    fi

    echo "🔍 cgroups controllers not available — cgroups service needs to be enabled (Alpine/OpenRC)..."

    if [ "$INSTALL_PREREQS" = "true" ]; then
        echo "📦 Enabling cgroups service at boot..."
        rc-update add cgroups boot 2>/dev/null || true
        echo "📦 Starting cgroups service..."
        rc-service cgroups start || handle_error "Failed to start cgroups service. Please run: rc-update add cgroups boot && rc-service cgroups start"
        echo "✅ cgroups service enabled and started"
    else
        handle_error "cgroups controllers are not available. On Alpine, run: rc-update add cgroups boot && rc-service cgroups start — or re-run this script with --install-prereqs"
    fi
}

# check_firewall runs the staged release's check that the host firewall lets
# pods reach the API server and each other. Releases from before the check do
# not have the flag, and are installed without it.
check_firewall() {
    echo "🔍 Checking that the host firewall lets pod traffic through..."
    if _out=$("$STAGED_BIN" --check-firewall 2>&1); then
        echo "✅ Host firewall lets pod traffic through"
        return
    fi
    if echo "$_out" | grep -q "unknown long flag"; then
        echo "⚠️  KubeSolo $STAGED_VERSION cannot check the host firewall; skipping"
        return
    fi
    echo "$_out"
    if echo "$_out" | grep -q "pods cannot reach"; then
        handle_error "The host firewall blocks pod traffic. Add the rules above and run the installer again."
    fi
    handle_error "The host firewall check could not run; see the error above."
}

# Function to check for required cgroups controllers
check_cgroups() {
    echo "🔍 Checking for required cgroups controllers..."

    # Required controllers: cpuset, cpu, io, memory, pids
    local required_controllers="cpuset cpu io memory pids"
    local missing_controllers=""

    # Check if cgroups v2 is mounted (unified hierarchy)
    if [ -f /sys/fs/cgroup/cgroup.controllers ]; then
        # cgroups v2 - check unified controllers
        local available_controllers
        available_controllers=$(cat /sys/fs/cgroup/cgroup.controllers 2>/dev/null || echo "")

        if [ -z "$available_controllers" ]; then
            handle_error "cgroups v2 is mounted but no controllers are available. Please ensure cgroups are properly configured."
        fi

        # Check each required controller
        for controller in $required_controllers; do
            if ! echo "$available_controllers" | grep -qw "$controller"; then
                missing_controllers="$missing_controllers $controller"
            fi
        done

        if [ -n "$missing_controllers" ]; then
            handle_error "Required cgroups v2 controllers are missing:$missing_controllers. Available controllers: $available_controllers. Please enable the required controllers in your kernel or boot parameters."
        fi

        echo "✅ All required cgroups v2 controllers are available: $available_controllers"
    elif [ -d /sys/fs/cgroup ]; then
        # cgroups v1 - check individual controller directories
        # Also handle hybrid mode (both v1 and v2)
        local found_controllers=""

        for controller in $required_controllers; do
            # Check if controller directory exists
            if [ -d "/sys/fs/cgroup/$controller" ]; then
                # Verify it's functional by checking for common files
                if [ -f "/sys/fs/cgroup/$controller/cgroup.procs" ] || [ -f "/sys/fs/cgroup/$controller/tasks" ] || [ -d "/sys/fs/cgroup/$controller/system.slice" ] 2>/dev/null; then
                    found_controllers="$found_controllers $controller"
                else
                    # Directory exists but might not be properly mounted
                    if mountpoint -q "/sys/fs/cgroup/$controller" 2>/dev/null || [ -f "/sys/fs/cgroup/$controller/cgroup.procs" ] 2>/dev/null; then
                        found_controllers="$found_controllers $controller"
                    else
                        missing_controllers="$missing_controllers $controller"
                    fi
                fi
            else
                missing_controllers="$missing_controllers $controller"
            fi
        done

        if [ -n "$missing_controllers" ]; then
            handle_error "Required cgroups v1 controllers are missing:$missing_controllers. Please ensure cgroups are mounted. You may need to add 'cgroup_enable=cpuset cgroup_enable=cpu cgroup_enable=io cgroup_memory=1 cgroup_enable=pids' to your kernel boot parameters."
        fi

        echo "✅ All required cgroups v1 controllers are available:$found_controllers"
    else
        handle_error "cgroups filesystem not found at /sys/fs/cgroup. Please ensure cgroups are enabled in your kernel and mounted. You may need to add 'cgroup_enable=cpuset cgroup_enable=cpu cgroup_enable=io cgroup_memory=1 cgroup_enable=pids' to your kernel boot parameters."
    fi
}

# Find PIDs of processes whose executable is the kubesolo binary.
# This matches on /proc/$pid/exe (the actual binary path) rather than the
# command-line string, so the install script itself is never matched even
# when its arguments contain the word "kubesolo" (e.g. --offline-install=/tmp/kubesolo).
find_kubesolo_binary_pids() {
    local kubesolo_binary="/usr/local/bin/kubesolo"
    local our_pid=$$
    local pids=""
    for piddir in /proc/[0-9]*/; do
        local pid
        pid=$(basename "$piddir")
        [ "$pid" = "$our_pid" ] && continue
        local exe
        exe=$(readlink "${piddir}exe" 2>/dev/null) || continue
        if [ "$exe" = "$kubesolo_binary" ]; then
            pids="$pids $pid"
        fi
    done
    echo "$pids"
}

# Function to stop running KubeSolo processes
stop_running_processes() {
    echo "🔍 Checking for running KubeSolo processes..."

    # Try to stop service first (graceful shutdown)
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl is-active --quiet kubesolo 2>/dev/null; then
            echo "🛑 Stopping KubeSolo service (systemd)..."
            systemctl stop kubesolo 2>/dev/null || true
            sleep 2
        fi
    elif [ -f "/etc/init.d/kubesolo" ]; then
        if command -v service >/dev/null 2>&1; then
            if service kubesolo status >/dev/null 2>&1; then
                echo "🛑 Stopping KubeSolo service (init.d)..."
                service kubesolo stop 2>/dev/null || true
                sleep 2
            fi
        fi
    fi

    # Find remaining kubesolo processes by executable path, not cmdline string.
    # This avoids the script killing itself when invoked with a path that
    # contains "kubesolo" (e.g. --offline-install=/tmp/kubesolo).
    local pids
    pids=$(find_kubesolo_binary_pids)

    if [ -n "$pids" ]; then
        echo "🛑 Stopping remaining KubeSolo processes..."
        for pid in $pids; do
            if kill -0 "$pid" 2>/dev/null; then
                if [ -f "/proc/$pid/cmdline" ]; then
                    local cmdline
                    cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || echo "unknown")
                    echo "   Stopping PID $pid: $cmdline"
                else
                    echo "   Stopping PID $pid"
                fi
                kill -TERM "$pid" 2>/dev/null || true
            fi
        done

        sleep 2

        # Force kill any that are still running
        pids=$(find_kubesolo_binary_pids)
        if [ -n "$pids" ]; then
            echo "🛑 Force stopping remaining processes..."
            for pid in $pids; do
                kill -KILL "$pid" 2>/dev/null || true
            done
            sleep 1
        fi

        local retries=5
        local wait_time=1
        while [ $retries -gt 0 ]; do
            pids=$(find_kubesolo_binary_pids)
            if [ -z "$pids" ]; then
                break
            fi
            echo "⏳ Waiting for processes to fully terminate (${retries} retries remaining)..."
            sleep $wait_time
            retries=$((retries - 1))
            wait_time=$((wait_time + 1))
        done

        # Final check
        pids=$(find_kubesolo_binary_pids)
        if [ -n "$pids" ]; then
            echo "⚠️  Some KubeSolo processes may still be running, but continuing..."
        else
            echo "✅ KubeSolo processes stopped"
        fi
    else
        echo "✅ No running KubeSolo processes found"
    fi
}

# Function to stop processes holding KubeSolo ports
stop_port_processes() {
    echo "🔍 Checking for processes holding KubeSolo ports..."

    # KubeSolo ports: 2379 (Kine), 6443 (API Server), 10443 (Webhook), 6060 (pprof)
    local ports="2379 6443 10443 6060"
    local found_kubesolo_processes=false
    local found_non_kubesolo_processes=false

    for port in $ports; do
        local pids=""
        local port_name=""

        case $port in
            2379) port_name="Kine (etcd replacement)" ;;
            6443) port_name="API Server" ;;
            10443) port_name="Webhook" ;;
            6060) port_name="pprof server" ;;
        esac

        # Try lsof first (more reliable)
        if command -v lsof >/dev/null 2>&1; then
            pids=$(lsof -ti ":$port" 2>/dev/null || true)
        # Fallback to ss
        elif command -v ss >/dev/null 2>&1; then
            pids=$(ss -lptn "sport = :$port" 2>/dev/null | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u || true)
        # Fallback to netstat
        elif command -v netstat >/dev/null 2>&1; then
            pids=$(netstat -tlnp 2>/dev/null | grep ":$port " | awk '{print $7}' | cut -d'/' -f1 | grep -E '^[0-9]+$' | sort -u || true)
        fi

        if [ -n "$pids" ]; then
            for pid in $pids; do
                # Check if it's actually a kubesolo process by executable path, not
                # cmdline string, to avoid false-positives when the install script
                # path contains "kubesolo" (e.g. --offline-install=/tmp/kubesolo).
                local is_kubesolo=false
                local exe
                exe=$(readlink "/proc/$pid/exe" 2>/dev/null || echo "")
                if [ "$exe" = "/usr/local/bin/kubesolo" ]; then
                    is_kubesolo=true
                fi

                # Only stop kubesolo-related processes
                if [ "$is_kubesolo" = "true" ]; then
                    if [ "$found_kubesolo_processes" = "false" ]; then
                        echo "🛑 Stopping KubeSolo processes holding ports..."
                        found_kubesolo_processes=true
                    fi
                    echo "   Stopping PID $pid on port $port ($port_name)"
                    kill -TERM "$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
                else
                    # Track non-kubesolo processes but don't list them individually
                    found_non_kubesolo_processes=true
                fi
            done
        fi
    done

    if [ "$found_kubesolo_processes" = "true" ]; then
        echo "⏳ Waiting for ports to be released..."
        sleep 2
        echo "✅ KubeSolo port processes stopped"
    else
        echo "✅ No KubeSolo processes found holding ports"
    fi

    if [ "$found_non_kubesolo_processes" = "true" ]; then
        echo "ℹ️  Some KubeSolo ports are in use by non-KubeSolo processes - continuing with the installation"
    fi
}

# Helper function to check if a PID is in our process tree (ancestor)
# Returns 0 (true) if PID is an ancestor, 1 (false) otherwise
# This walks up the actual process tree to verify ancestry
is_pid_in_process_tree() {
    local target_pid="$1"
    local current_pid=$$
    local parent_pid="${PPID:-}"

    # Validate target_pid is numeric
    if ! echo "$target_pid" | grep -qE '^[0-9]+$'; then
        return 1
    fi

    # Check if it's current or parent (direct relationship)
    if [ "$target_pid" = "$current_pid" ] || [ "$target_pid" = "$parent_pid" ]; then
        return 0
    fi

    local check_pid="$parent_pid"
    local depth=0
    local max_depth=15

    while [ -n "$check_pid" ] && [ "$check_pid" != "1" ] && [ "$check_pid" != "0" ] && [ "$depth" -lt "$max_depth" ]; do
        if [ "$check_pid" = "$target_pid" ]; then
            return 0
        fi

        if [ -f "/proc/$check_pid/status" ]; then
            local parent_from_status
            parent_from_status=$(grep "^PPid:" "/proc/$check_pid/status" 2>/dev/null | awk '{print $2}' || echo "")
            if [ -n "$parent_from_status" ] && echo "$parent_from_status" | grep -qE '^[0-9]+$'; then
                check_pid="$parent_from_status"
            else
                break
            fi
        else
            break
        fi
        depth=$((depth + 1))
    done

    return 1
}

# Helper function to check if we're running under kubesolo
# Only returns true if we're actually a direct child of a kubesolo process
should_skip_cleanup() {
    local current_pid=$$
    local parent_pid="${PPID:-}"

    if [ -n "$parent_pid" ] && [ -f "/proc/$parent_pid/exe" ]; then
        local parent_exe
        parent_exe=$(readlink -f "/proc/$parent_pid/exe" 2>/dev/null || echo "")
        if echo "$parent_exe" | grep -q "kubesolo"; then
            if [ -f "/proc/$parent_pid/cmdline" ]; then
                local parent_cmdline
                parent_cmdline=$(cat "/proc/$parent_pid/cmdline" 2>/dev/null | tr '\0' ' ' || echo "")
                if echo "$parent_cmdline" | grep -q "kubesolo"; then
                    return 0
                fi
            fi
        fi
    fi

    if [ -f "/proc/$current_pid/exe" ]; then
        local current_exe
        current_exe=$(readlink -f "/proc/$current_pid/exe" 2>/dev/null || echo "")
        if echo "$current_exe" | grep -q "kubesolo"; then
            return 0
        fi
    fi

    return 1
}

# Function to clean up file conflicts
cleanup_file_conflicts() {
    echo "🔍 Checking for file conflicts..."

    local install_path="/usr/local/bin/kubesolo"
    local config_path="$CONFIG_PATH"
    local cleanup_needed=false
    local current_pid=$$
    local parent_pid="${PPID:-}"

    # $$ and $PPID are constant for the lifetime of the script — compute once
    local running_under_kubesolo=false
    if should_skip_cleanup; then
        running_under_kubesolo=true
        echo "⚠️  Script appears to be running under kubesolo - being extra careful with cleanup"
    fi

    # Check if binary exists and is in use
    if [ -f "$install_path" ]; then
        if command -v lsof >/dev/null 2>&1; then
            local binary_pids
            binary_pids=$(lsof -t "$install_path" 2>/dev/null || true)
            if [ -n "$binary_pids" ]; then
                cleanup_needed=true
                echo "🛑 Stopping processes using binary $install_path..."

                local cleaned_any=false
                for pid in $binary_pids; do
                    # Never kill PID 0 (kernel) or PID 1 (init) — would take down the system
                    if [ "$pid" -le 1 ] 2>/dev/null; then
                        continue
                    fi

                    # Always skip if this PID is in our process tree (safety first)
                    if is_pid_in_process_tree "$pid"; then
                        if [ "$running_under_kubesolo" = "true" ]; then
                            echo "   Skipping PID $pid (in our process tree)"
                        fi
                        continue
                    fi

                    # Only kill if the executable is actually the kubesolo binary.
                    # Checking /proc/$pid/exe avoids false-positives from cmdline
                    # matching (e.g. lsof returning parent/init processes).
                    local exe
                    exe=$(readlink "/proc/$pid/exe" 2>/dev/null || echo "")
                    if [ "$exe" != "/usr/local/bin/kubesolo" ]; then
                        continue
                    fi

                    if kill -0 "$pid" 2>/dev/null; then
                        cleaned_any=true
                        echo "   Stopping PID $pid"
                        (kill -TERM "$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null) || true
                    fi
                done

                if [ "$cleaned_any" = "false" ] && [ "$running_under_kubesolo" = "true" ]; then
                    echo "   No safe processes to clean up (all are in our process tree)"
                fi
                if [ "$cleaned_any" = "true" ]; then
                    sleep 2
                    binary_pids=$(lsof -t "$install_path" 2>/dev/null || true)
                    local remaining_pids=""
                    for pid in $binary_pids; do
                        if [ "$pid" != "$current_pid" ] && [ "$pid" != "$parent_pid" ]; then
                            remaining_pids="$remaining_pids $pid"
                        fi
                    done
                    if [ -n "$remaining_pids" ]; then
                        echo "⚠️  Some processes may still be using the binary, but continuing..."
                    fi
                fi
            else
                echo "ℹ️  Binary $install_path exists (will be replaced during installation)"
            fi
        else
            echo "ℹ️  Binary $install_path exists (will be replaced during installation)"
        fi
    fi

    # Check for socket files that might be in use
    local socket_files="
        $config_path/containerd/containerd.sock
        $config_path/kine/socket
        /run/containerd/containerd.sock
    "

    for socket_file in $socket_files; do
        if [ -S "$socket_file" ]; then
            if command -v lsof >/dev/null 2>&1; then
                local socket_pids
                socket_pids=$(lsof -t "$socket_file" 2>/dev/null || true)
                if [ -n "$socket_pids" ]; then
                    cleanup_needed=true
                    echo "🛑 Stopping processes using socket $socket_file..."

                    local cleaned_any=false
                    for pid in $socket_pids; do
                        if is_pid_in_process_tree "$pid"; then
                            if [ "$running_under_kubesolo" = "true" ]; then
                                echo "   Skipping PID $pid (in our process tree)"
                            fi
                            continue
                        fi

                        if kill -0 "$pid" 2>/dev/null; then
                            local is_kubesolo=false
                            if [ -f "/proc/$pid/cmdline" ]; then
                                local cmdline
                                cmdline=$(cat "/proc/$pid/cmdline" 2>/dev/null | tr '\0' ' ' || echo "")
                                if echo "$cmdline" | grep -q "kubesolo"; then
                                    is_kubesolo=true
                                fi
                            fi

                            if [ "$is_kubesolo" = "true" ] || [ "$running_under_kubesolo" = "false" ]; then
                                cleaned_any=true
                                echo "   Stopping PID $pid"
                                (kill -TERM "$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null) || true
                            fi
                        fi
                    done

                    if [ "$cleaned_any" = "false" ] && [ "$running_under_kubesolo" = "true" ]; then
                        echo "   No safe processes to clean up (all are in our process tree)"
                    fi
                    if [ "$cleaned_any" = "true" ]; then
                        sleep 1
                    fi
                fi
            else
                echo "ℹ️  Socket file $socket_file exists (will be cleaned up)"
                rm -f "$socket_file" 2>/dev/null || true
            fi
        fi
    done

    # Clean up PID file
    local pidfile="/var/run/kubesolo.pid"
    if [ -f "$pidfile" ]; then
        local pid
        pid=$(cat "$pidfile" 2>/dev/null || echo "")
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            if is_pid_in_process_tree "$pid"; then
                echo "⚠️  PID file contains process in our process tree - skipping cleanup to avoid termination"
            else
                local is_kubesolo=false
                if [ -f "/proc/$pid/cmdline" ]; then
                    local cmdline
                    cmdline=$(cat "/proc/$pid/cmdline" 2>/dev/null | tr '\0' ' ' || echo "")
                    if echo "$cmdline" | grep -q "kubesolo"; then
                        is_kubesolo=true
                    fi
                fi

                if [ "$is_kubesolo" = "true" ] || [ "$running_under_kubesolo" = "false" ]; then
                    cleanup_needed=true
                    echo "🛑 Stopping process from PID file $pidfile (PID: $pid)..."
                    (kill -TERM "$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null) || true
                    sleep 1
                elif [ "$running_under_kubesolo" = "true" ]; then
                    echo "⚠️  PID file contains non-kubesolo process - skipping cleanup"
                fi
            fi
        fi
        if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null || ! is_pid_in_process_tree "$pid"; then
            rm -f "$pidfile" 2>/dev/null || true
            echo "ℹ️  Cleaned up PID file"
        fi
    fi

    if [ "$cleanup_needed" = "true" ]; then
        echo "⏳ Waiting for file handles to be released..."
        sleep 2
        echo "✅ File conflicts resolved"
    else
        echo "✅ No file conflicts detected"
    fi
}

# Function to generate proxy environment variables
generate_proxy_env() {
    if [ -n "$PROXY" ]; then
        echo "Environment=\"HTTP_PROXY=$PROXY\""
        echo "Environment=\"HTTPS_PROXY=$PROXY\""
        echo "Environment=\"NO_PROXY=localhost,127.0.0.1\""
    fi
}

# Function to generate proxy exports for shell scripts
generate_proxy_exports() {
    if [ -n "$PROXY" ]; then
        echo "export HTTP_PROXY=\"$PROXY\""
        echo "export HTTPS_PROXY=\"$PROXY\""
        echo "export NO_PROXY=\"localhost,127.0.0.1\""
    fi
}

# Function to generate proxy environment variables for upstart
generate_proxy_env_upstart() {
    if [ -n "$PROXY" ]; then
        echo "env HTTP_PROXY=\"$PROXY\""
        echo "env HTTPS_PROXY=\"$PROXY\""
        echo "env NO_PROXY=\"localhost,127.0.0.1\""
    fi
}

# Function to create systemd service
create_systemd_service() {
    SERVICE_PATH="/etc/systemd/system/$APP_NAME.service"
    cat <<EOF > "$SERVICE_PATH" || handle_error "Failed to create systemd service file"
[Unit]
Description=$APP_NAME Service
After=network.target

[Service]
ExecStart=$INSTALL_PATH $CMD_ARGS
Restart=always
RestartSec=3
# Shims start in this unit's cgroup but manage containers in kubepods.slice.
# The default KillMode=control-group kills them on stop, so the next start
# cannot reattach and kubelet duplicates every pod (issue #197). Matches the
# unit kubesoloctl writes and the one containerd ships upstream.
KillMode=process
Delegate=yes
OOMScoreAdjust=-500
LimitNOFILE=65535
StandardOutput=journal
StandardError=journal
$(generate_proxy_env)

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reexec || handle_error "Failed to reexecute systemd daemon"
    systemctl daemon-reload || handle_error "Failed to reload systemd daemon"
    systemctl enable "$APP_NAME" || handle_error "Failed to enable $APP_NAME service"
    systemctl restart "$APP_NAME" || handle_error "Failed to start $APP_NAME service"
    echo "✅ $APP_NAME service created and started with systemd"
}

# Function to create SysV init script
create_sysvinit_service() {
    SERVICE_PATH="/etc/init.d/$APP_NAME"
    cat <<EOF > "$SERVICE_PATH" || handle_error "Failed to create SysV init script"
#!/bin/sh
### BEGIN INIT INFO
# Provides:          $APP_NAME
# Required-Start:    \$network \$local_fs
# Required-Stop:     \$network \$local_fs
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: $APP_NAME service
# Description:       KubeSolo single-node Kubernetes distribution
### END INIT INFO

$(generate_proxy_exports)

DAEMON="$INSTALL_PATH"
DAEMON_ARGS="$CMD_ARGS"
PIDFILE="/var/run/$APP_NAME.pid"
USER="root"

. /lib/lsb/init-functions

case "\$1" in
    start)
        log_daemon_msg "Starting $APP_NAME"
        start-stop-daemon --start --quiet --pidfile \$PIDFILE --make-pidfile --background --chuid \$USER --exec \$DAEMON -- \$DAEMON_ARGS
        log_end_msg \$?
        ;;
    stop)
        log_daemon_msg "Stopping $APP_NAME"
        start-stop-daemon --stop --quiet --pidfile \$PIDFILE
        RETVAL=\$?
        [ \$RETVAL -eq 0 ] && rm -f \$PIDFILE
        log_end_msg \$RETVAL
        ;;
    restart)
        \$0 stop
        \$0 start
        ;;
    status)
        status_of_proc -p \$PIDFILE \$DAEMON "$APP_NAME" && exit 0 || exit \$?
        ;;
    *)
        echo "Usage: \$0 {start|stop|restart|status}"
        exit 1
        ;;
esac

exit 0
EOF

    chmod +x "$SERVICE_PATH" || handle_error "Failed to make SysV init script executable"

    # Enable service for different runlevels
    if command -v update-rc.d >/dev/null 2>&1; then
        update-rc.d "$APP_NAME" defaults || handle_error "Failed to enable $APP_NAME service"
    elif command -v chkconfig >/dev/null 2>&1; then
        chkconfig --add "$APP_NAME" || handle_error "Failed to add $APP_NAME service"
        chkconfig "$APP_NAME" on || handle_error "Failed to enable $APP_NAME service"
    fi

    # Start the service - try service command first, fall back to direct init script
    if command -v service >/dev/null 2>&1; then
        service "$APP_NAME" start || handle_error "Failed to start $APP_NAME service"
    else
        "/etc/init.d/$APP_NAME" start || handle_error "Failed to start $APP_NAME service"
    fi
    echo "✅ $APP_NAME service created and started with SysV init"
}

# openrc_start starts KubeSolo under OpenRC. A stop that timed out, or a crash,
# leaves the service marked started, and "start" then does nothing; with no
# KubeSolo running that mark is stale, so it is cleared first.
openrc_start() {
    if [ -z "$(find_kubesolo_binary_pids)" ]; then
        rc-service "$APP_NAME" zap >/dev/null 2>&1 || true
    fi
    rc-service "$APP_NAME" start
}

# Function to create OpenRC service
create_openrc_service() {
    SERVICE_PATH="/etc/init.d/$APP_NAME"
    cat <<EOF > "$SERVICE_PATH" || handle_error "Failed to create OpenRC service script"
#!/sbin/openrc-run

$(generate_proxy_exports)

name="$APP_NAME"
description="KubeSolo single-node Kubernetes distribution"
command="$INSTALL_PATH"
command_args="$CMD_ARGS"
command_background=true
pidfile="/var/run/\${RC_SVCNAME}.pid"
command_user="root"
# OpenRC gives up on a stop after a few seconds and leaves the service marked
# started; allow as long as systemd's default TimeoutStopSec.
retry="SIGTERM/90/SIGKILL/5"
# OpenRC discards a background service's output unless it is told where to send
# it. KubeSolo logs everything to stderr with the level in each line, so both
# streams go to syslog at one priority.
output_logger="logger -t kubesolo -p daemon.info"
error_logger="logger -t kubesolo -p daemon.info"

depend() {
    need net
    after firewall
}
EOF

    chmod +x "$SERVICE_PATH" || handle_error "Failed to make OpenRC service script executable"
    rc-update add "$APP_NAME" default || handle_error "Failed to enable $APP_NAME service"
    openrc_start || handle_error "Failed to start $APP_NAME service"
    echo "✅ $APP_NAME service created and started with OpenRC"
}

# Function to create s6 service
create_s6_service() {
    S6_SERVICE_DIR="/etc/s6/sv/$APP_NAME"
    mkdir -p "$S6_SERVICE_DIR" || handle_error "Failed to create s6 service directory"

    cat <<EOF > "$S6_SERVICE_DIR/run" || handle_error "Failed to create s6 run script"
#!/bin/sh
$(generate_proxy_exports)
exec $INSTALL_PATH $CMD_ARGS
EOF

    chmod +x "$S6_SERVICE_DIR/run" || handle_error "Failed to make s6 run script executable"

    # Create finish script for proper cleanup
    cat <<EOF > "$S6_SERVICE_DIR/finish"
#!/bin/sh
echo "$APP_NAME service finished"
EOF
    chmod +x "$S6_SERVICE_DIR/finish"

    # Enable and start service
    if [ -d /etc/s6/adminsv/default ]; then
        ln -sf "$S6_SERVICE_DIR" "/etc/s6/adminsv/default/$APP_NAME" 2>/dev/null || true
    fi

    if command -v s6-svc >/dev/null 2>&1; then
        s6-svc -u "$S6_SERVICE_DIR" || handle_error "Failed to start $APP_NAME with s6"
    fi
    echo "✅ $APP_NAME service created and started with s6"
}

# Function to create runit service
create_runit_service() {
    RUNIT_SERVICE_DIR="/etc/runit/sv/$APP_NAME"
    mkdir -p "$RUNIT_SERVICE_DIR" || handle_error "Failed to create runit service directory"

    cat <<EOF > "$RUNIT_SERVICE_DIR/run" || handle_error "Failed to create runit run script"
#!/bin/sh
$(generate_proxy_exports)
exec $INSTALL_PATH $CMD_ARGS
EOF

    chmod +x "$RUNIT_SERVICE_DIR/run" || handle_error "Failed to make runit run script executable"

    # Enable service
    if [ -d /var/service ]; then
        ln -sf "$RUNIT_SERVICE_DIR" "/var/service/$APP_NAME" || handle_error "Failed to enable $APP_NAME service"
    elif [ -d /etc/runit/runsvdir/default ]; then
        ln -sf "$RUNIT_SERVICE_DIR" "/etc/runit/runsvdir/default/$APP_NAME" || handle_error "Failed to enable $APP_NAME service"
    fi

    echo "✅ $APP_NAME service created and started with runit"
}

# Function to create upstart service
create_upstart_service() {
    SERVICE_PATH="/etc/init/$APP_NAME.conf"
    cat <<EOF > "$SERVICE_PATH" || handle_error "Failed to create upstart service file"
description "$APP_NAME service"
author "KubeSolo"

start on runlevel [2345]
stop on runlevel [!2345]

respawn
respawn limit 10 5

$(generate_proxy_env_upstart)

exec $INSTALL_PATH $CMD_ARGS
EOF

    initctl reload-configuration || handle_error "Failed to reload upstart configuration"
    initctl start "$APP_NAME" || handle_error "Failed to start $APP_NAME service"
    echo "✅ $APP_NAME service created and started with upstart"
}

# Function to run in foreground mode
run_foreground() {
    echo "🚀 Starting $APP_NAME in foreground mode..."
    echo "📝 Command: $INSTALL_PATH $CMD_ARGS"
    echo "⚠️  Press Ctrl+C to stop the service"
    echo "💡 To run in background, use: nohup $INSTALL_PATH $CMD_ARGS > /var/log/$APP_NAME.log 2>&1 &"

    # Set proxy environment variables if configured
    if [ -n "$PROXY" ]; then
        export HTTP_PROXY="$PROXY"
        export HTTPS_PROXY="$PROXY"
        export NO_PROXY="localhost,127.0.0.1"
    fi

    eval "exec \"$INSTALL_PATH\" $CMD_ARGS"
}

# Function to run as daemon
run_daemon() {
    PIDFILE="/var/run/$APP_NAME.pid"
    LOGFILE="/var/log/$APP_NAME.log"

    echo "🚀 Starting $APP_NAME as daemon..."

    # Create log directory if it doesn't exist
    mkdir -p "$(dirname "$LOGFILE")" || handle_error "Failed to create log directory"

    # Set proxy environment variables if configured
    if [ -n "$PROXY" ]; then
        export HTTP_PROXY="$PROXY"
        export HTTPS_PROXY="$PROXY"
        export NO_PROXY="localhost,127.0.0.1"
    fi

    # Start daemon - use eval to properly handle arguments
    eval "nohup \"$INSTALL_PATH\" $CMD_ARGS > \"$LOGFILE\" 2>&1 &"
    echo $! > "$PIDFILE" || handle_error "Failed to write PID file"

    echo "✅ $APP_NAME started as daemon (PID: $(cat "$PIDFILE"))"
    echo "📋 Logs: tail -f $LOGFILE"
    echo "🛑 Stop: kill \$(cat $PIDFILE)"
}

# Function to download the binary archive and install script for offline use.
# Performs its own minimal arch/libc detection — no root or install-path globals needed.
download_bundle() {
    local outdir="$1"
    local os arch libc_suffix archive bin_url script_url

    os=$(uname -s | tr '[:upper:]' '[:lower:]')
    arch=$(uname -m)
    case "$arch" in
        x86_64)  arch="amd64" ;;
        aarch64) arch="arm64" ;;
        armv7l)  arch="arm"   ;;
        riscv64) arch="riscv64" ;;
        *) handle_error "Unsupported architecture: $arch" ;;
    esac

    libc_suffix=""
    if [ -f /lib/ld-musl-*.so.1 ] || [ -f /usr/lib/ld-musl-*.so.1 ] || glibc_too_old; then
        libc_suffix="-musl"
    fi

    local offline_suffix=""
    if [ "$OFFLINE" = "true" ]; then
        offline_suffix="-offline"
    fi

    archive="kubesolo-${KUBESOLO_VERSION}-${os}-${arch}${libc_suffix}${offline_suffix}.tar.gz"
    bin_url="https://github.com/portainer/kubesolo/releases/download/${KUBESOLO_VERSION}/${archive}"
    script_url="https://get.kubesolo.io"

    mkdir -p "$outdir" || handle_error "Failed to create output directory: $outdir"

    echo "📥 Downloading kubesolo ${KUBESOLO_VERSION} (${os}/${arch}${libc_suffix})..."
    curl -sfL "$bin_url" -o "$outdir/$archive" || handle_error "Failed to download from $bin_url"
    local expected
    expected=$(release_checksum "$KUBESOLO_VERSION" "$archive")
    [ -n "$expected" ] || { rm -f "$outdir/$archive"; handle_error "No published checksum found for $archive"; }
    verify_checksum "$outdir/$archive" "$expected" "the published checksum"
    # The offline install checks the archive against this.
    echo "$expected  $archive" > "$outdir/SHA256SUMS"
    echo "✅ Binary archive saved to: $outdir/$archive (checksum in $outdir/SHA256SUMS)"

    echo "📥 Downloading install script..."
    curl -sfL "$script_url" -o "$outdir/install.sh" || handle_error "Failed to download install script"
    chmod +x "$outdir/install.sh"
    echo "✅ Install script saved to: $outdir/install.sh"

    echo ""
    echo "✅ Download complete! Files saved to: $outdir"
    echo "💡 To install offline, transfer these files (including SHA256SUMS) to the target machine and run:"
    echo "   sudo sh install.sh --offline-install=$archive"
}

# ── Release verification ──────────────────────────────────────────────────────
#
# Everything below runs before a running KubeSolo is stopped. A wrong version, a
# failed download or a corrupt archive must leave the cluster that was there
# running — the same order kubesoloctl and the upgrade API keep.

RELEASE_BASE_URL="https://github.com/portainer/kubesolo/releases/download"

# sha256_of FILE prints the file's SHA-256.
sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d' ' -f1
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$1" | sed 's/.*= *//'
    else
        handle_error "Neither sha256sum nor openssl is available to verify the download"
    fi
}

# sum_from_file SUMSFILE NAME prints NAME's checksum from a sha256sum-format file.
sum_from_file() {
    awk -v n="$2" '($2 == n || $2 == "*" n) && length($1) == 64 { print tolower($1); exit }' "$1" 2>/dev/null
}

# release_checksum VERSION ASSET prints the published checksum of a release
# asset: from the release's SHA256SUMS, or — for releases published before
# SHA256SUMS existed — the digest GitHub computes for every asset. Prints
# nothing when neither is available.
release_checksum() {
    local sums
    # || true: a release without SHA256SUMS is a 404, which set -e would turn
    # into an exit instead of the fallback below.
    sums=$(curl -sfL "$RELEASE_BASE_URL/$1/SHA256SUMS" 2>/dev/null) || true
    if [ -n "$sums" ]; then
        echo "$sums" | awk -v n="$2" '($2 == n || $2 == "*" n) && length($1) == 64 { print tolower($1); exit }'
        return
    fi
    # No jq: split the JSON into one token per line, find the asset by name,
    # and take the digest that follows it.
    curl -sfL "https://api.github.com/repos/portainer/kubesolo/releases/tags/$1" 2>/dev/null \
        | tr ',{}' '\n\n\n' \
        | awk -v n="$2" '
            index($0, "\"name\"") && index($0, "\"" n "\"") { f = 1; next }
            f && index($0, "\"name\"") { f = 0 }
            f && index($0, "\"digest\"") && index($0, "sha256:") { sub(/.*sha256:/, ""); gsub(/[^0-9a-fA-F]/, ""); print tolower($0); exit }'
}

# verify_checksum FILE EXPECTED SOURCE fails unless FILE's checksum is EXPECTED.
verify_checksum() {
    local got
    got=$(sha256_of "$1")
    if [ "$got" != "$2" ]; then
        handle_error "Checksum mismatch for $(basename "$1" | sed 's/^source-//'): expected $2 ($3), got $got. Nothing was changed."
    fi
    echo "🔐 Checksum verified against $3"
}

# reported_version BINARY prints the version a kubesolo binary reports.
reported_version() {
    "$1" --version 2>&1 | sed -n 's/.*"version":"\([^"]*\)".*/\1/p' | head -n1
}

# stage_release fetches the release into STAGE_DIR, verifies it, and sets
# STAGED_BIN to the extracted binary. Nothing outside STAGE_DIR is touched.
# Requires globals: KUBESOLO_OFFLINE_INSTALL, BIN_URL, ARCHIVE_NAME, KUBESOLO_VERSION
stage_release() {
    STAGE_DIR=$(mktemp -d -p "$HOME") || handle_error "Failed to create temporary directory"
    # Removed however the script ends, including a failed verification below.
    trap 'rm -rf "$STAGE_DIR"' EXIT
    STAGED_BIN="$STAGE_DIR/kubesolo"
    local fetched expected source

    if [ -n "$KUBESOLO_OFFLINE_INSTALL" ]; then
        [ -f "$KUBESOLO_OFFLINE_INSTALL" ] || handle_error "Specified offline-install path does not exist: $KUBESOLO_OFFLINE_INSTALL"
        # Copied into the staging directory, which only root can write, and
        # verified and extracted from there: the original may be writable by
        # someone who could replace it between the check and the extraction.
        # Its own name: a bare binary is usually called kubesolo, which is
        # where the staged binary goes.
        fetched="$STAGE_DIR/source-$(basename "$KUBESOLO_OFFLINE_INSTALL")"
        cp "$KUBESOLO_OFFLINE_INSTALL" "$fetched" || handle_error "Failed to copy $KUBESOLO_OFFLINE_INSTALL"
        local sums
        sums="$(dirname "$KUBESOLO_OFFLINE_INSTALL")/SHA256SUMS"
        if [ -n "$KUBESOLO_SHA256" ]; then
            verify_checksum "$fetched" "$KUBESOLO_SHA256" "KUBESOLO_SHA256"
        elif [ -f "$sums" ]; then
            expected=$(sum_from_file "$sums" "$(basename "$KUBESOLO_OFFLINE_INSTALL")")
            [ -n "$expected" ] || handle_error "$sums has no entry for $(basename "$KUBESOLO_OFFLINE_INSTALL"). Nothing was changed."
            verify_checksum "$fetched" "$expected" "$sums"
        else
            echo "⚠️  $(basename "$KUBESOLO_OFFLINE_INSTALL") has no SHA256SUMS beside it, so it cannot be verified"
            echo "   (sh install.sh --download-only writes one)"
        fi
    else
        fetched="$STAGE_DIR/$ARCHIVE_NAME"
        echo "📥 Downloading $APP_NAME $KUBESOLO_VERSION..."
        curl -sfL "$BIN_URL" -o "$fetched" || handle_error "Failed to download $APP_NAME from $BIN_URL. Nothing was changed."
        if [ -n "$KUBESOLO_SHA256" ]; then
            expected="$KUBESOLO_SHA256"; source="KUBESOLO_SHA256"
        else
            expected=$(release_checksum "$KUBESOLO_VERSION" "$ARCHIVE_NAME"); source="the published checksum"
        fi
        [ -n "$expected" ] || handle_error "No published checksum found for $ARCHIVE_NAME; refusing to install an unverified download. Set KUBESOLO_SHA256 to provide one."
        verify_checksum "$fetched" "$expected" "$source"
    fi

    case "$fetched" in
        *.tar.gz|*.tgz)
            echo "📦 Extracting $APP_NAME..."
            tar -xzf "$fetched" -C "$STAGE_DIR" || handle_error "Failed to extract $fetched. Nothing was changed."
            # Release archives keep the binary under dist/; take it from wherever it is.
            if [ ! -f "$STAGED_BIN" ]; then
                local found
                found=$(find "$STAGE_DIR" -type f -name kubesolo | head -n1)
                [ -n "$found" ] || handle_error "$fetched does not contain a kubesolo binary. Nothing was changed."
                mv "$found" "$STAGED_BIN"
            fi
            ;;
        *.zip)
            command -v unzip >/dev/null 2>&1 || handle_error "unzip is required to extract .zip archives but was not found"
            unzip -o "$fetched" -d "$STAGE_DIR" >/dev/null || handle_error "Failed to extract $fetched. Nothing was changed."
            ;;
        *)
            cp "$fetched" "$STAGED_BIN" || handle_error "Failed to copy $fetched"
            ;;
    esac
    chmod +x "$STAGED_BIN"

    # Running it proves it is an executable for this architecture and C library,
    # and that it is the version asked for.
    STAGED_VERSION=$(reported_version "$STAGED_BIN")
    [ -n "$STAGED_VERSION" ] || handle_error "The new kubesolo binary does not run on this host ($(uname -m)$LIBC_SUFFIX): $("$STAGED_BIN" --version 2>&1 | head -n1). Nothing was changed."
    if [ -n "$KUBESOLO_OFFLINE_INSTALL" ]; then
        # A local archive or binary says which version it is.
        KUBESOLO_VERSION="$STAGED_VERSION"
    elif [ "$STAGED_VERSION" != "$KUBESOLO_VERSION" ]; then
        handle_error "The downloaded binary reports itself as $STAGED_VERSION, not $KUBESOLO_VERSION. Nothing was changed."
    fi
    echo "✅ Verified kubesolo $STAGED_VERSION"
}

# place_binary installs STAGED_BIN at INSTALL_PATH atomically: a copy beside
# it, then a rename over it.
place_binary() {
    cp "$STAGED_BIN" "$INSTALL_PATH.new" || handle_error "Failed to copy binary to $INSTALL_PATH.new"
    chmod +x "$INSTALL_PATH.new"
    mv -f "$INSTALL_PATH.new" "$INSTALL_PATH" || handle_error "Failed to move binary to $INSTALL_PATH"
}

# ── Upgrading an existing install ─────────────────────────────────────────────
#
# On a host that already runs KubeSolo, a different version is an upgrade, and
# it is done by the same executor kubesoloctl and the upgrade API use: backup
# of the binary, datastore and configuration, a dry-run of the datastore
# migration, a health check, and automatic rollback if the new version does not
# come up. See docs/configuration/upgrade-api.md.

# existing_install prints the installed version when KubeSolo is installed.
existing_install() {
    [ -x "$INSTALL_PATH" ] || return 1
    if [ -f "/etc/systemd/system/$APP_NAME.service" ] || [ -f "/etc/init.d/$APP_NAME" ] \
        || [ -d "/etc/s6/sv/$APP_NAME" ] || [ -d "/etc/runit/sv/$APP_NAME" ] \
        || [ -f "/etc/init/$APP_NAME.conf" ] || [ -n "$(find_kubesolo_binary_pids)" ]; then
        reported_version "$INSTALL_PATH"
        return 0
    fi
    return 1
}

# installed_variant prints the build of the installed kubesolo, online or
# offline, and nothing when none is installed. A release before the build was
# reported prints none, so for those it is judged by the images the binary
# unpacks into its data directory: only the offline build has a
# local-path-provisioner image. An online build that replaced an offline one
# leaves that file behind, so the guess can only err towards offline, which
# starts without a registry.
installed_variant() {
    _bin="/usr/local/bin/$APP_NAME"
    [ -x "$_bin" ] || return 0
    _variant=$("$_bin" --version 2>&1 | sed -n 's/.*"variant":"\([^"]*\)".*/\1/p' | head -n1)
    if [ -n "$_variant" ]; then
        echo "$_variant"
        return 0
    fi
    _data="$CONFIG_PATH"
    if [ -f "$CONFIG_FILE" ]; then
        _p=$(sed -n 's/^path: *//p' "$CONFIG_FILE" | head -n1)
        [ -n "$_p" ] && _data="$_p"
    fi
    if [ -f "$_data/containerd/images/local-path-provisioner.tar.gz" ]; then
        echo offline
    else
        echo online
    fi
}

# version_lt A B succeeds when release version A sorts before B, pre-releases
# before their release.
version_lt() {
    # awk, not sort -V: BusyBox sort has no -V, and Alpine is a supported host.
    awk -v a="$1" -v b="$2" 'function split3(v, out,   core, pre, n, p) {
            sub(/^v/, "", v); pre = ""
            if ((p = index(v, "-")) > 0) { pre = substr(v, p + 1); v = substr(v, 1, p - 1) }
            n = split(v, out, "."); out[4] = pre
        }
        BEGIN {
            split3(a, x); split3(b, y)
            for (i = 1; i <= 3; i++) { if (x[i] + 0 < y[i] + 0) exit 0; if (x[i] + 0 > y[i] + 0) exit 1 }
            # Same release: a pre-release sorts before it.
            if (x[4] == y[4]) exit 1
            if (x[4] == "") exit 1
            if (y[4] == "") exit 0
            exit !(x[4] < y[4])
        }'
}

# glibc_too_old succeeds on a glibc older than 2.34, which the glibc build needs:
# on RHEL 8 (2.28) it fails with "GLIBC_2.34 not found". The musl build is static.
glibc_too_old() {
    local glibc
    glibc=$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{ print $2 }')
    [ -n "$glibc" ] && version_lt "$glibc" 2.34
}

# supports_executor BINARY succeeds when the binary can run the upgrade executor.
supports_executor() {
    ! "$1" --upgrade-executor=/nonexistent 2>&1 | grep -q "unknown long flag"
}

# upgrade_in_flight succeeds while an upgrade executor is running.
upgrade_in_flight() {
    for f in /proc/[0-9]*/cmdline; do
        { tr '\0' ' ' < "$f"; } 2>/dev/null | grep -q -- '--upgrade-executor=' && return 0
    done
    return 1
}

upgrade_existing() {
    local from="$1" data_dir executor id dir job_file log printed line result reason

    if version_lt "$STAGED_VERSION" "$from" && [ "$KUBESOLO_FORCE" != "true" ]; then
        handle_error "$STAGED_VERSION is older than the installed $from. A downgrade needs KUBESOLO_FORCE=true; to undo the last upgrade, run: kubesoloctl rollback. Nothing was changed."
    fi
    if [ "$SETTINGS_GIVEN" = "true" ]; then
        echo "⚠️  KubeSolo $from is already installed: this run upgrades it and keeps its configuration."
        echo "   Settings passed to this run are not applied. Change them with: kubesoloctl config set <setting> <value>"
    fi

    # The data directory the running install uses, from its configuration.
    data_dir="$CONFIG_PATH"
    if [ -f "$CONFIG_FILE" ]; then
        data_dir=$(sed -n 's/^path: *//p' "$CONFIG_FILE" | head -n1)
        [ -n "$data_dir" ] || data_dir="$CONFIG_PATH"
    fi

    if supports_executor "$STAGED_BIN"; then
        executor="new"
    elif supports_executor "$INSTALL_PATH"; then
        executor="installed"
    else
        # Both releases predate the upgrade executor: replace the binary in
        # place, as earlier installers did, keeping the configuration.
        echo "ℹ️  Neither $from nor $STAGED_VERSION has the upgrade executor; replacing the binary without a backup"
        ensure_process_killmode
        stop_running_processes
        place_binary
        restart_service
        echo "✅ $APP_NAME upgraded from $from to $STAGED_VERSION"
        migrate_to_config_file
        exit 0
    fi

    upgrade_in_flight && handle_error "Another upgrade or rollback is in progress. Check it with: kubesoloctl status"

    id=$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')
    dir="$data_dir/upgrade"
    mkdir -p "$dir/staging/sh-$id" && chmod 700 "$dir" || handle_error "Failed to create $dir"
    mv "$STAGED_BIN" "$dir/staging/sh-$id/kubesolo" || handle_error "Failed to stage the new binary"
    STAGED_BIN="$dir/staging/sh-$id/kubesolo"
    if [ "$executor" = "new" ]; then
        executor="$STAGED_BIN"
    else
        executor="$INSTALL_PATH"
    fi

    job_file="$dir/job-$id.json"
    cat > "$job_file" <<JOB || handle_error "Failed to write $job_file"
{
  "id": "$id",
  "operation": "upgrade",
  "request": {
    "version": "$STAGED_VERSION",
    "source": "$STAGED_BIN",
    "sha256": "$(sha256_of "$STAGED_BIN")",
    "force": ${KUBESOLO_FORCE:-false},
    "healthTimeoutSeconds": ${KUBESOLO_HEALTH_TIMEOUT:-0}
  },
  "dataDir": "$data_dir",
  "configFile": "$CONFIG_FILE",
  "from": "$from"
}
JOB
    chmod 600 "$job_file"

    echo "🔄 Upgrading $APP_NAME from $from to $STAGED_VERSION (run $id)..."
    # The executor must outlive the KubeSolo service it stops, so it runs
    # outside it: its own transient unit under systemd, its own session elsewhere.
    if [ "$INIT_SYSTEM" = "systemd" ] && command -v systemd-run >/dev/null 2>&1; then
        set -- --unit="kubesolo-upgrade-$id" --description="KubeSolo upgrade $id" --collect --quiet --property=KillMode=process
        for v in HTTP_PROXY HTTPS_PROXY NO_PROXY; do
            eval "val=\${$v:-}"
            [ -n "$val" ] && set -- "$@" --setenv="$v=$val"
        done
        systemd-run "$@" "$executor" --upgrade-executor="$job_file" || handle_error "Failed to start the upgrade"
    elif command -v setsid >/dev/null 2>&1; then
        setsid "$executor" --upgrade-executor="$job_file" </dev/null >/dev/null 2>&1 &
    else
        nohup "$executor" --upgrade-executor="$job_file" </dev/null >/dev/null 2>&1 &
    fi

    # Follow the run's log until it finishes. It survives the restart, and is
    # written by the executor whichever version that is.
    log="$dir/run-$id.log"
    printed=0
    i=0
    while [ ! -f "$log" ]; do
        i=$((i + 1))
        [ $i -gt 120 ] && handle_error "The upgrade did not start; check: kubesoloctl status"
        sleep 1
    done
    result=""
    while [ -z "$result" ]; do
        total=$(wc -l < "$log")
        if [ "$total" -gt "$printed" ]; then
            sed -n "$((printed + 1)),${total}p" "$log" | while IFS= read -r line; do echo "   $line"; done
            result=$(sed -n "$((printed + 1)),${total}p" "$log" | sed -n 's/^finished: //p' | tail -n1)
            printed=$total
        fi
        if [ -z "$result" ] && ! upgrade_in_flight; then
            sleep 2
            result=$(sed -n 's/^finished: //p' "$log" | tail -n1)
            [ -n "$result" ] || result="interrupted"
        fi
        [ -z "$result" ] && sleep 1
    done

    case "$result" in
        succeeded)
            echo "✅ $APP_NAME upgraded from $from to $STAGED_VERSION"
            migrate_to_config_file
            echo "💡 To undo it: kubesoloctl rollback"
            exit 0
            ;;
        aborted)
            echo "❌ Upgrade aborted before anything was changed: $APP_NAME $from kept running"
            ;;
        rolled-back)
            echo "❌ $STAGED_VERSION did not come up healthy; $from, its datastore and configuration were restored and are running"
            ;;
        *)
            echo "❌ Upgrade $result: KubeSolo needs attention. Check: kubesoloctl status, and the service logs"
            ;;
    esac
    reason=$(run_error "$dir/state.json" "$id")
    # printf, not echo: dash's echo would expand backslashes in the message.
    [ -n "$reason" ] && printf '   Reason: %s\n' "$reason"
    exit 1
}

# service_definition prints the file that holds KubeSolo's command line under
# INIT_SYSTEM, in the form the create_*_service functions write it.
service_definition() {
    case "$INIT_SYSTEM" in
        systemd) echo "/etc/systemd/system/$APP_NAME.service" ;;
        openrc|sysvinit) echo "/etc/init.d/$APP_NAME" ;;
        s6) echo "/etc/s6/sv/$APP_NAME/run" ;;
        runit) echo "/etc/runit/sv/$APP_NAME/run" ;;
        upstart) echo "/etc/init/$APP_NAME.conf" ;;
    esac
}

# migrate_to_config_file moves an upgraded install that still passes its
# settings as flags (installed before the configuration file existed) onto
# CONFIG_FILE, as kubesoloctl upgrade does. An upgrade skips the steps below
# that would otherwise write the file.
#
# The flags are read back from the service definition rather than taken from
# this run, whose settings an upgrade does not apply. Only the arguments are
# replaced, so everything else in the definition, such as proxy variables, is
# kept, and the previous definition is left beside it as .bak. KubeSolo is not
# restarted: the file holds what the running flags already resolve to, and the
# next start reads it.
migrate_to_config_file() {
    local definition args tmp
    [ -f "$CONFIG_FILE" ] && return 0
    definition=$(service_definition)
    [ -n "$definition" ] && [ -f "$definition" ] || return 0
    args=$(sed -n \
        -e "s|^ExecStart=$INSTALL_PATH \\(.*\\)\$|\\1|p" \
        -e 's|^DAEMON_ARGS="\(.*\)"$|\1|p' \
        -e 's|^command_args="\(.*\)"$|\1|p' \
        -e "s|^exec $INSTALL_PATH \\(.*\\)\$|\\1|p" "$definition" | head -n1)
    case " $args " in
        "  "|*" --config"*) return 0 ;;
    esac
    "$INSTALL_PATH" --help 2>&1 | grep -q -- 'print-config' || return 0

    mkdir -p "$(dirname "$CONFIG_FILE")" || return 0
    tmp="$CONFIG_FILE.tmp.$$"
    # Unquoted and not eval'd, as when the file is first written below.
    if ! ( set -f; "$INSTALL_PATH" $args --print-config ) > "$tmp" 2>/dev/null || [ ! -s "$tmp" ]; then
        rm -f "$tmp"
        echo "⚠️  Could not convert the service's flags into $CONFIG_FILE; leaving them in place"
        return 0
    fi
    chmod 600 "$tmp"

    # Both files are staged before either is put in place, and the configuration
    # is withdrawn if the definition cannot follow it: a file that nothing passes
    # --config for would make every later run skip the migration above. The
    # staged definition starts as a copy so it keeps the original's mode, which
    # the init.d, s6 and runit scripts need to stay executable.
    if ! cp -p "$definition" "$definition.new" || ! sed \
        -e "s|^ExecStart=$INSTALL_PATH .*\$|ExecStart=$INSTALL_PATH --config=$CONFIG_FILE|" \
        -e "s|^DAEMON_ARGS=\".*\"\$|DAEMON_ARGS=\"--config=$CONFIG_FILE\"|" \
        -e "s|^command_args=\".*\"\$|command_args=\"--config=$CONFIG_FILE\"|" \
        -e "s|^exec $INSTALL_PATH .*\$|exec $INSTALL_PATH --config=$CONFIG_FILE|" "$definition" > "$definition.new" \
        || ! cp "$definition" "$definition.bak" || ! mv "$tmp" "$CONFIG_FILE"; then
        rm -f "$tmp" "$definition.new"
        echo "⚠️  Could not move the service onto $CONFIG_FILE; leaving its flags in place"
        return 0
    fi
    if ! mv "$definition.new" "$definition"; then
        rm -f "$CONFIG_FILE" "$definition.new"
        echo "⚠️  Could not move the service onto $CONFIG_FILE; leaving its flags in place"
        return 0
    fi
    [ "$INIT_SYSTEM" = "systemd" ] && systemctl daemon-reload
    echo "✅ Settings moved to $CONFIG_FILE (previous service definition kept at $definition.bak)"
}

# run_error STATE_FILE ID prints the error the executor recorded for run ID, if
# any. The run log only has the phases; the reason is kept in the state file.
run_error() {
    grep -q "\"id\": \"$2\"" "$1" 2>/dev/null || return 0
    sed -n 's/^ *"error": "\(.*\)",\{0,1\}$/\1/p' "$1" | tail -n1 \
        | sed 's/\\"/"/g; s/\\u003c/</g; s/\\u003e/>/g; s/\\u0026/\&/g; s/\\\\/\\/g'
}

# ensure_process_killmode makes an existing systemd unit stop with
# KillMode=process. Units this script wrote before it set KillMode use systemd's
# default, control-group: stopping one kills the containerd shims but not the
# containers, which carry on where the new KubeSolo cannot reattach to them, and
# it starts a second copy of every pod. A drop-in fixes the running unit before
# the stop.
ensure_process_killmode() {
    if [ -f "/etc/systemd/system/$APP_NAME.service" ] && command -v systemctl >/dev/null 2>&1 \
        && [ "$(systemctl show "$APP_NAME" -p KillMode --value 2>/dev/null)" != "process" ]; then
        mkdir -p "/etc/systemd/system/$APP_NAME.service.d"
        printf '[Service]\nKillMode=process\nDelegate=yes\n' > "/etc/systemd/system/$APP_NAME.service.d/05-killmode.conf"
        systemctl daemon-reload
        echo "🔧 Set KillMode=process on the existing service so its containers survive the restart"
    fi
}

# restart_service starts KubeSolo again under the init system it is installed for.
restart_service() {
    case "$INIT_SYSTEM" in
        systemd) systemctl start "$APP_NAME" ;;
        openrc) openrc_start ;;
        sysvinit) "/etc/init.d/$APP_NAME" start ;;
        upstart) initctl start "$APP_NAME" ;;
        s6) s6-svc -u "/etc/s6/sv/$APP_NAME" ;;
        runit) sv up "/etc/runit/sv/$APP_NAME" ;;
        *) run_daemon ;;
    esac
}

# ── Script entry point ────────────────────────────────────────────────────────

# ── Recover env vars stripped by sudo env_reset ───────────────────────────────
# Some systems configure sudo with env_reset, causing '-E' to be silently
# ignored and stripping KUBESOLO_* vars before the script runs. Since we are
# invoked as root, we can read them back from the sudo process's own
# environment via /proc/$PPID/environ, which retains the pre-sudo shell env.
# Only triggers when running under sudo with PORTAINER_EDGE_KEY missing, and
# is a no-op on systems without procfs.
if [ -n "$SUDO_USER" ] && [ -z "$KUBESOLO_PORTAINER_EDGE_KEY" ] && [ -r "/proc/$PPID/environ" ]; then
    while IFS= read -r _kv; do
        [ -n "$_kv" ] && export "$_kv"
    done << _PENV
$(tr '\0' '\n' < "/proc/$PPID/environ" | grep '^KUBESOLO_[A-Z_]*=')
_PENV
    unset _kv
fi

# Whether this run was given any settings, as opposed to only a version or a
# source. On an existing install they are not applied, and the user is told.
SETTINGS_GIVEN=false
if env | grep -qE '^KUBESOLO_(PATH|APISERVER_EXTRA_SANS|APISERVER_AUTHENTICATION_CONFIG_FILE|PORTAINER_[A-Z_]+|LOAD_BALANCER(_IP)?|LOCAL_STORAGE[A-Z_]*|DB_WAL_REPAIR|DISABLE_IPV6|CPU_MANAGER_[A-Z_]+|RESERVED_CPUS|SYSTEM_RESERVED|STARTUP_TIMEOUT|D2K[A-Z_]*|DEBUG|PPROF_SERVER|RUN_MODE|PROXY)=.'; then
    SETTINGS_GIVEN=true
fi

# Default configuration from environment variables
KUBESOLO_VERSION="${KUBESOLO_VERSION:-v1.3.2}"
KUBESOLO_SHA256="${KUBESOLO_SHA256:-}"      # expected checksum of the archive or binary
KUBESOLO_FORCE="${KUBESOLO_FORCE:-false}"     # allow installing an older version over a newer one
KUBESOLO_HEALTH_TIMEOUT="${KUBESOLO_HEALTH_TIMEOUT:-0}"  # seconds an upgrade has to become healthy; 0 = 600
CONFIG_FILE="/etc/kubesolo/config.yaml"
CONFIG_PATH="${KUBESOLO_PATH:-/var/lib/kubesolo}"
APISERVER_EXTRA_SANS="${KUBESOLO_APISERVER_EXTRA_SANS:-}"
PORTAINER_EDGE_ID="${KUBESOLO_PORTAINER_EDGE_ID:-}"
PORTAINER_EDGE_KEY="${KUBESOLO_PORTAINER_EDGE_KEY:-}"
PORTAINER_EDGE_ASYNC="${KUBESOLO_PORTAINER_EDGE_ASYNC:-false}"
PORTAINER_EDGE_IMAGE="${KUBESOLO_PORTAINER_EDGE_IMAGE:-}"
LOAD_BALANCER="${KUBESOLO_LOAD_BALANCER:-true}"
LOAD_BALANCER_IP="${KUBESOLO_LOAD_BALANCER_IP:-}"
LOCAL_STORAGE="${KUBESOLO_LOCAL_STORAGE:-true}"
LOCAL_STORAGE_SHARED_PATH="${KUBESOLO_LOCAL_STORAGE_SHARED_PATH:-}"
DB_WAL_REPAIR="${KUBESOLO_DB_WAL_REPAIR:-false}"
DISABLE_IPV6="${KUBESOLO_DISABLE_IPV6:-false}"
CPU_MANAGER_POLICY="${KUBESOLO_CPU_MANAGER_POLICY:-none}"
CPU_MANAGER_POLICY_OPTIONS="${KUBESOLO_CPU_MANAGER_POLICY_OPTIONS:-}"
RESERVED_CPUS="${KUBESOLO_RESERVED_CPUS:-}"
SYSTEM_RESERVED="${KUBESOLO_SYSTEM_RESERVED:-}"
STARTUP_TIMEOUT="${KUBESOLO_STARTUP_TIMEOUT:-600}"
D2K="${KUBESOLO_D2K:-false}"
D2K_NAMESPACE="${KUBESOLO_D2K_NAMESPACE:-d2k}"
DEBUG="${KUBESOLO_DEBUG:-false}"
PPROF_SERVER="${KUBESOLO_PPROF_SERVER:-false}"
RUN_MODE="${KUBESOLO_RUN_MODE:-service}"  # service, foreground, or daemon
PROXY="${KUBESOLO_PROXY:-}"
KUBESOLO_OFFLINE_INSTALL="${KUBESOLO_OFFLINE_INSTALL:-}"
DOWNLOAD_ONLY_DIR="${KUBESOLO_DOWNLOAD_DIR:-}"
INSTALL_PREREQS="${KUBESOLO_INSTALL_PREREQS:-false}"
# Empty means the build that is installed, or the online build on a new host.
OFFLINE="${KUBESOLO_OFFLINE:-}"

# Parse command line arguments
for arg in "$@"; do
  case $arg in
    --version=*|--offline-install=*|--offline|--install-prereqs|--download-only|--download-only=*|--help) ;;
    --*) SETTINGS_GIVEN=true ;;
  esac
  case $arg in
    --version=*)
      KUBESOLO_VERSION="${arg#*=}"
      ;;
    --path=*)
      CONFIG_PATH="${arg#*=}"
      ;;
    --apiserver-extra-sans=*)
      APISERVER_EXTRA_SANS="${arg#*=}"
      ;;
    --portainer-edge-id=*)
      PORTAINER_EDGE_ID="${arg#*=}"
      ;;
    --portainer-edge-key=*)
      PORTAINER_EDGE_KEY="${arg#*=}"
      ;;
    --portainer-edge-async=*)
      PORTAINER_EDGE_ASYNC="${arg#*=}"
      ;;
    --portainer-edge-image=*)
      PORTAINER_EDGE_IMAGE="${arg#*=}"
      ;;
    --load-balancer=*)
      LOAD_BALANCER="${arg#*=}"
      ;;
    --load-balancer-ip=*)
      LOAD_BALANCER_IP="${arg#*=}"
      ;;
    --local-storage=*)
      LOCAL_STORAGE="${arg#*=}"
      ;;
    --d2k=*)
      D2K="${arg#*=}"
      ;;
    --d2k-namespace=*)
      D2K_NAMESPACE="${arg#*=}"
      ;;
    --debug=*)
      DEBUG="${arg#*=}"
      ;;
    --pprof-server=*)
      PPROF_SERVER="${arg#*=}"
      ;;
    --cpu-manager-policy=*)
      CPU_MANAGER_POLICY="${arg#*=}"
      ;;
    --cpu-manager-policy-options=*)
      CPU_MANAGER_POLICY_OPTIONS="${arg#*=}"
      ;;
    --reserved-cpus=*)
      RESERVED_CPUS="${arg#*=}"
      ;;
    --system-reserved=*)
      SYSTEM_RESERVED="${arg#*=}"
      ;;
    --run-mode=*)
      RUN_MODE="${arg#*=}"
      ;;
    --proxy=*)
      PROXY="${arg#*=}"
      ;;
    --offline-install=*)
      KUBESOLO_OFFLINE_INSTALL="${arg#*=}"
      ;;
    --offline)
      OFFLINE="true"
      ;;
    --install-prereqs)
      INSTALL_PREREQS="true"
      ;;
    --download-only)
      DOWNLOAD_ONLY_DIR="."
      ;;
    --download-only=*)
      DOWNLOAD_ONLY_DIR="${arg#*=}"
      ;;
    --help)
      echo "Usage: $0 [options]"
      echo "Options:"
      echo "  --version=VERSION            Set KubeSolo version (default: $KUBESOLO_VERSION)"
      echo "  --path=PATH                  Set configuration path (default: $CONFIG_PATH)"
      echo "  --apiserver-extra-sans=SANS  Set additional Subject Alternative Names for the API server"
      echo "  --portainer-edge-id=ID       Set Portainer Edge ID"
      echo "  --portainer-edge-key=KEY     Set Portainer Edge Key"
      echo "  --portainer-edge-async=true|false  Enable Portainer Edge Async (default: $PORTAINER_EDGE_ASYNC)"
      echo "  --portainer-edge-image=IMAGE        Set the Portainer Edge Agent image (default: docker.io/portainer/agent:lts)"
      echo "  --load-balancer=true|false   Enable load balancer (default: $LOAD_BALANCER)"
      echo "  --load-balancer-ip=IP        Override the IP published as the LoadBalancer EXTERNAL-IP"
      echo "  --local-storage=true|false   Enable local storage (default: $LOCAL_STORAGE)"
      echo "  --d2k=true|false             Embed d2k Docker-to-Kubernetes API translator (default: $D2K)"
      echo "  --d2k-namespace=NAMESPACE    Namespace into which d2k is deployed (default: $D2K_NAMESPACE)"
      echo "  --debug=true|false           Enable debug logging (default: $DEBUG)"
      echo "  --pprof-server=true|false    Enable pprof server (default: $PPROF_SERVER)"
      echo "  --cpu-manager-policy=POLICY  none or static; static gives Guaranteed pods exclusive cores (default: $CPU_MANAGER_POLICY)"
      echo "  --cpu-manager-policy-options=OPTS   Comma-separated key=value options for the static policy"
      echo "  --reserved-cpus=CPUSET       CPUs reserved for the host, e.g. 0 or 0-1 (default: 0 when the static policy is used)"
      echo "  --system-reserved=LIST       Resources withheld from allocatable, e.g. cpu=1,memory=500Mi"
      echo "  --run-mode=MODE              Run mode: service, foreground, or daemon (default: $RUN_MODE)"
      echo "  --proxy=URL                  Set proxy for HTTP/HTTPS requests"
      echo "  --offline                    Download the offline build (all images embedded, for air-gapped environments;
                               an existing offline install keeps it, KUBESOLO_OFFLINE=false switches to online)"
      echo "  --offline-install=PATH       Use a local binary or archive instead of downloading"
      echo "  --download-only[=DIR]        Download binary archive and install script for offline use (default dir: .)"
      echo "  --install-prereqs            Automatically install missing prerequisites (e.g. iptables/nftables)"
      echo ""
      echo "On a host where KubeSolo is already installed, a different version is installed as an"
      echo "upgrade: verified, backed up, health-checked, and rolled back automatically if it fails."
      echo "The existing configuration is kept. Environment:"
      echo "  KUBESOLO_SHA256=SUM          Expected SHA-256 of the archive (default: the published checksum)"
      echo "  KUBESOLO_FORCE=true          Allow installing an older version over a newer one"
      echo "  KUBESOLO_HEALTH_TIMEOUT=SECS How long an upgrade has to become healthy (default: 600, minimum: 60)"
      echo "  --help                       Show this help message"
      echo ""
      echo "Supported Init Systems: systemd, sysvinit, s6, runit, openrc, upstart"
      echo "Fallback modes: foreground (manual start), daemon (background process)"
      exit 0
      ;;
  esac
done

# ── Download-only path ────────────────────────────────────────────────────────
# Runs without root. No pre-flight checks, no installation.
if [ -n "$DOWNLOAD_ONLY_DIR" ]; then
    download_bundle "$DOWNLOAD_ONLY_DIR"
    exit 0
fi

# ── Installation path ─────────────────────────────────────────────────────────

# Root is required for installation
if [ "$(id -u)" -ne 0 ]; then
    echo "❌ Error: This script must be run as root or via sudo"
    echo "   Please run: sudo $0 $*"
    exit 1
fi

# Detect OS and architecture
OS=$(uname -s | tr '[:upper:]' '[:lower:]')
ARCH=$(uname -m)
case $ARCH in
    x86_64)
        ARCH="amd64"
        ;;
    aarch64)
        ARCH="arm64"
        ;;
    armv7l)
        ARCH="arm"
        ;;
    riscv64)
        ARCH="riscv64"
        ;;
    *)
        handle_error "Unsupported architecture: $ARCH"
        ;;
esac

# Detect libc type (glibc vs musl)
LIBC_SUFFIX=""
if [ -f /lib/ld-musl-*.so.1 ] || [ -f /usr/lib/ld-musl-*.so.1 ]; then
    LIBC_SUFFIX="-musl"
    echo "🔍 Detected musl libc system"
elif glibc_too_old; then
    LIBC_SUFFIX="-musl"
    echo "🔍 Detected glibc older than 2.34, using the musl build"
else
    echo "🔍 Detected glibc system"
fi

# Detect init system and environment
INIT_SYSTEM=$(detect_init_system)
ENVIRONMENT=$(detect_environment)

echo "🔍 Detected init system: $INIT_SYSTEM"
echo "🔍 Detected environment: $ENVIRONMENT"

# Binary configuration
APP_NAME="kubesolo"
# Reinstalling or upgrading keeps the build that is installed, so the offline
# build of an air-gapped node does not become the online build, which pulls
# images at every start. KUBESOLO_OFFLINE=true or false chooses one instead. A
# local binary or archive is installed as it is.
if [ -z "$OFFLINE" ] && [ -z "$KUBESOLO_OFFLINE_INSTALL" ] && [ "$(installed_variant)" = "offline" ]; then
    OFFLINE="true"
    echo "🔍 Keeping the offline build that is installed (set KUBESOLO_OFFLINE=false for the online build)"
fi
OFFLINE_SUFFIX=""
if [ "$OFFLINE" = "true" ]; then
    OFFLINE_SUFFIX="-offline"
    echo "🔍 Using offline build (air-gapped, all images embedded)"
fi
ARCHIVE_NAME="kubesolo-$KUBESOLO_VERSION-$OS-$ARCH$LIBC_SUFFIX$OFFLINE_SUFFIX.tar.gz"
BIN_URL="https://github.com/portainer/kubesolo/releases/download/$KUBESOLO_VERSION/$ARCHIVE_NAME"

# Pre-flight checks
check_docker_prerequisite
check_hostname_compliance

# Check and optionally install iptables/nftables (before the xt_comment check, which needs iptables)
check_netfilter_tools
check_apparmor
check_iptables_comment_module

# Ensure Alpine cgroups service is enabled (required for cgroupv2 controllers)
ensure_alpine_cgroups_service

# Function to check for required cgroups controllers
check_cgroups

# Service configuration
INSTALL_PATH="/usr/local/bin/$APP_NAME"

# Fetch and verify the release before anything that is running is touched.
stage_release

check_firewall

# An existing install at a different version is upgraded, not reinstalled.
INSTALLED_VERSION=""
if INSTALLED_VERSION=$(existing_install) && [ -n "$INSTALLED_VERSION" ] && [ "$INSTALLED_VERSION" != "$STAGED_VERSION" ]; then
    upgrade_existing "$INSTALLED_VERSION"
fi

# The same version again keeps the configuration it is running with, as an
# upgrade does. Rebuilding it from this run's settings would apply --path, which
# is always passed and defaults to /var/lib/kubesolo, over a node's custom data
# directory, and the cluster would appear to be gone.
KEEP_EXISTING_CONFIG=false
if [ -n "$INSTALLED_VERSION" ] && [ -f "$CONFIG_FILE" ]; then
    KEEP_EXISTING_CONFIG=true
    # The data directory is the one the kept configuration names.
    _path=$(sed -n 's/^path: *//p' "$CONFIG_FILE" | head -n1)
    [ -n "$_path" ] && CONFIG_PATH="$_path"
    echo "ℹ️  KubeSolo $INSTALLED_VERSION is already installed; reinstalling it with its existing configuration"
    if [ "$SETTINGS_GIVEN" = "true" ]; then
        echo "⚠️  Settings passed to this run are not applied. Change them with: kubesoloctl config set <setting> <value>"
    fi
fi

# Construct command arguments
CMD_ARGS="--path=$CONFIG_PATH"

if [ -n "$APISERVER_EXTRA_SANS" ]; then
  CMD_ARGS="$CMD_ARGS --apiserver-extra-sans=$APISERVER_EXTRA_SANS"
fi

if [ -n "$PORTAINER_EDGE_ID" ]; then
  CMD_ARGS="$CMD_ARGS --portainer-edge-id=$PORTAINER_EDGE_ID"
fi

if [ -n "$PORTAINER_EDGE_KEY" ]; then
  CMD_ARGS="$CMD_ARGS --portainer-edge-key=$PORTAINER_EDGE_KEY"
fi

if [ "$PORTAINER_EDGE_ASYNC" = "true" ]; then
  CMD_ARGS="$CMD_ARGS --portainer-edge-async"
fi

if [ -n "$PORTAINER_EDGE_IMAGE" ]; then
  CMD_ARGS="$CMD_ARGS --portainer-edge-image=$PORTAINER_EDGE_IMAGE"
fi

if [ "$LOAD_BALANCER" = "false" ]; then
  CMD_ARGS="$CMD_ARGS --no-load-balancer"
fi

if [ "$LOAD_BALANCER" != "false" ] && [ -n "$LOAD_BALANCER_IP" ]; then
  CMD_ARGS="$CMD_ARGS --load-balancer-ip=$LOAD_BALANCER_IP"
fi

if [ "$LOCAL_STORAGE" = "false" ]; then
  CMD_ARGS="$CMD_ARGS --no-local-storage"
fi

if [ -n "$LOCAL_STORAGE_SHARED_PATH" ]; then
  CMD_ARGS="$CMD_ARGS --local-storage-shared-path=$LOCAL_STORAGE_SHARED_PATH"
fi

if [ "$DB_WAL_REPAIR" = "true" ]; then
  CMD_ARGS="$CMD_ARGS --db-wal-repair"
fi

if [ "$DISABLE_IPV6" = "true" ]; then
  CMD_ARGS="$CMD_ARGS --disable-ipv6"
fi

if [ "$CPU_MANAGER_POLICY" != "none" ]; then
  CMD_ARGS="$CMD_ARGS --cpu-manager-policy=$CPU_MANAGER_POLICY"
fi

if [ -n "$CPU_MANAGER_POLICY_OPTIONS" ]; then
  CMD_ARGS="$CMD_ARGS --cpu-manager-policy-options=$CPU_MANAGER_POLICY_OPTIONS"
fi

if [ -n "$RESERVED_CPUS" ]; then
  CMD_ARGS="$CMD_ARGS --reserved-cpus=$RESERVED_CPUS"
fi

if [ -n "$SYSTEM_RESERVED" ]; then
  CMD_ARGS="$CMD_ARGS --system-reserved=$SYSTEM_RESERVED"
fi

if [ "$STARTUP_TIMEOUT" != "600" ]; then
  CMD_ARGS="$CMD_ARGS --startup-timeout=$STARTUP_TIMEOUT"
fi

if [ "$D2K" = "true" ]; then
  CMD_ARGS="$CMD_ARGS --d2k --d2k-namespace=$D2K_NAMESPACE"
fi

if [ "$DEBUG" = "true" ]; then
  CMD_ARGS="$CMD_ARGS --debug"
fi

if [ "$PPROF_SERVER" = "true" ]; then
  CMD_ARGS="$CMD_ARGS --pprof-server"
fi

# Write the configuration file, and reduce the command line to a single flag.
#
# The document is produced by the new binary itself, via --print-config,
# rather than assembled here. That guarantees it matches exactly what KubeSolo
# would have resolved from these flags — a hand-written heredoc would be a second
# implementation of the same mapping, free to drift from it.
#
# Support is detected from --help rather than compared against a version number,
# so this works for any release, including "latest" and locally built binaries.
#
# Generated with the new binary while the old one is still running, and only
# put in place after the stop: an invalid setting fails here, changing nothing.
CONFIG_TMP=""
if [ "$KEEP_EXISTING_CONFIG" = "true" ]; then
    CMD_ARGS="--config=$CONFIG_FILE"
elif "$STAGED_BIN" --help 2>&1 | grep -q -- 'print-config'; then
    mkdir -p "$(dirname "$CONFIG_FILE")"
    CONFIG_TMP="$CONFIG_FILE.tmp.$$"
    # $CMD_ARGS is deliberately unquoted so it splits into separate arguments,
    # and deliberately not eval'd: these values come from installer flags and the
    # environment, and eval would re-evaluate a command substitution inside one.
    # set -f runs in a subshell so a value such as a wildcard SAN is not globbed.
    if ( set -f; "$STAGED_BIN" $CMD_ARGS --print-config ) > "$CONFIG_TMP" 2>"$CONFIG_TMP.err" && [ -s "$CONFIG_TMP" ]; then
        chmod 600 "$CONFIG_TMP"
        rm -f "$CONFIG_TMP.err"
    else
        echo "❌ The configuration is invalid: $(tail -n1 "$CONFIG_TMP.err")"
        rm -f "$CONFIG_TMP" "$CONFIG_TMP.err"
        handle_error "Nothing was changed."
    fi
else
    echo "ℹ️  kubesolo $STAGED_VERSION predates the configuration file; using command-line flags"
fi

# ── Nothing above this line changed the host ──

ensure_process_killmode

# Stop any running KubeSolo processes and clean up conflicts
stop_running_processes
stop_port_processes
cleanup_file_conflicts

echo "🔄 Installing $APP_NAME $STAGED_VERSION for $INIT_SYSTEM init system..."
place_binary

# Handle SELinux file contexts if SELinux tools are available
if command -v restorecon >/dev/null 2>&1; then
    echo "🔒 Restoring SELinux contexts for installed binary..."
    restorecon -v "$INSTALL_PATH" || echo "⚠️  Could not restore SELinux context (this may be normal)"
fi

if [ -n "$CONFIG_TMP" ]; then
    mv "$CONFIG_TMP" "$CONFIG_FILE" || handle_error "Failed to write $CONFIG_FILE"
    CMD_ARGS="--config=$CONFIG_FILE"
    echo "✅ Configuration written to $CONFIG_FILE"
fi

# Main service creation logic
echo "📝 Setting up $APP_NAME service..."

case "$RUN_MODE" in
    "foreground")
        run_foreground
        ;;
    "daemon")
        run_daemon
        ;;
    "service"|*)
        case "$INIT_SYSTEM" in
            "systemd")
                create_systemd_service
                ;;
            "sysvinit")
                create_sysvinit_service
                ;;
            "openrc")
                create_openrc_service
                ;;
            "s6")
                create_s6_service
                ;;
            "runit")
                create_runit_service
                ;;
            "upstart")
                create_upstart_service
                ;;
            "unknown"|*)
                echo "⚠️  Unknown or unsupported init system: $INIT_SYSTEM"
                echo "🔄 Falling back to daemon mode..."
                run_daemon
                ;;
        esac
        ;;
esac

# Wait for kubesolo to start and generate kubeconfig
if [ "$RUN_MODE" != "foreground" ]; then
    echo "📋 Service status and logs:"
    case "$INIT_SYSTEM" in
        "systemd")
            echo "   Status: systemctl status $APP_NAME"
            echo "   Logs: journalctl -u $APP_NAME -f"
            ;;
        "sysvinit")
            if command -v service >/dev/null 2>&1; then
                echo "   Status: service $APP_NAME status"
            else
                echo "   Status: /etc/init.d/$APP_NAME status"
            fi
            echo "   Logs: tail -f /var/log/syslog | grep $APP_NAME"
            ;;
        "openrc")
            echo "   Status: rc-service $APP_NAME status"
            echo "   Logs: tail -f /var/log/messages | grep $APP_NAME"
            ;;
        *)
            echo "   Logs: tail -f /var/log/$APP_NAME.log"
            ;;
    esac
fi

# Check for kubectl and merge kubeconfig (same as original)
KUBECTL_PATH=""
if command -v kubectl >/dev/null 2>&1; then
    KUBECTL_PATH=$(command -v kubectl)
fi

if [ -n "$KUBECTL_PATH" ] && [ -x "$KUBECTL_PATH" ] && [ "$RUN_MODE" != "foreground" ]; then
    echo "🔍 Detected kubectl installation at $KUBECTL_PATH"

    # Detect real user when running under sudo
    REAL_USER="$USER"
    REAL_HOME="$HOME"
    REAL_UID=""
    REAL_GID=""

    if [ -n "$SUDO_USER" ] && [ "$SUDO_USER" != "root" ]; then
        REAL_USER="$SUDO_USER"
        REAL_UID="$SUDO_UID"
        REAL_GID="$SUDO_GID"
        # Get the real user's home directory
        REAL_HOME=$(getent passwd "$SUDO_USER" | cut -d: -f6)
        if [ -z "$REAL_HOME" ]; then
            REAL_HOME="/home/$SUDO_USER"
        fi
        echo "🔍 Detected sudo usage - using real user: $REAL_USER (home: $REAL_HOME)"
    fi

    # Wait for kubesolo to generate the kubeconfig. A first boot on a small device
    # can take well over 30s, so wait as long as kubesoloctl does (120s).
    echo "⏳ Waiting for kubesolo to generate kubeconfig..."
    i=0
    while [ $i -le 120 ]; do
        if [ -f "$CONFIG_PATH/pki/admin/admin.kubeconfig" ]; then
            break
        fi
        if [ $i -eq 120 ]; then
            echo "⚠️  Kubeconfig not found in $CONFIG_PATH/pki/admin/admin.kubeconfig after 120s, the cluster may still be starting"
            exit 0
        fi
        sleep 1
        i=$((i + 1))
    done

    if [ -f "$CONFIG_PATH/pki/admin/admin.kubeconfig" ]; then
        echo "🔄 Merging kubeconfig..."

        # Create backup of existing kubeconfig
        if [ -f "$REAL_HOME/.kube/config" ]; then
            cp "$REAL_HOME/.kube/config" "$REAL_HOME/.kube/config.backup-$(date +%Y%m%d%H%M%S)" || handle_error "Failed to backup existing kubeconfig"
        fi

        # Create .kube directory if it doesn't exist
        mkdir -p "$REAL_HOME/.kube" || handle_error "Failed to create .kube directory"

        # Merge the configs. The new admin kubeconfig comes first: in a merge
        # the first file wins for entries of the same name, and a reinstall
        # issues new certificates under the same names, which an earlier
        # install's entries would otherwise shadow.
        export KUBECONFIG="$CONFIG_PATH/pki/admin/admin.kubeconfig:$REAL_HOME/.kube/config"
        if "$KUBECTL_PATH" config view --flatten > "$REAL_HOME/.kube/config.tmp" 2>/dev/null; then
            mv "$REAL_HOME/.kube/config.tmp" "$REAL_HOME/.kube/config" || handle_error "Failed to update kubeconfig"
            echo "✅ Kubeconfig merged successfully"
            echo "📝 Your existing kubeconfig has been backed up with timestamp"
        else
            echo "⚠️  Failed to merge kubeconfig, copying KubeSolo config as default"
            cp "$CONFIG_PATH/pki/admin/admin.kubeconfig" "$REAL_HOME/.kube/config" || handle_error "Failed to copy kubeconfig"
        fi
        unset KUBECONFIG

        # Fix ownership if we're running under sudo
        if [ -n "$SUDO_USER" ] && [ "$SUDO_USER" != "root" ] && [ -n "$REAL_UID" ] && [ -n "$REAL_GID" ]; then
            echo "🔧 Fixing kubeconfig ownership for user $REAL_USER..."
            chown -R "$REAL_UID:$REAL_GID" "$REAL_HOME/.kube" || echo "⚠️  Could not fix kubeconfig ownership (this may be normal)"
        fi

        echo "📁 Kubeconfig location: $REAL_HOME/.kube/config"
    fi
else
    if [ "$RUN_MODE" != "foreground" ]; then
        echo "ℹ️  kubectl not found, skipping kubeconfig merge"
        echo "💡 To use kubectl, please install it first: https://kubernetes.io/docs/tasks/tools/install-kubectl/"
        echo "📁 Kubeconfig location: $CONFIG_PATH/pki/admin/admin.kubeconfig"
    fi
fi

echo "✅ $APP_NAME installation completed!"

# Exit with success code
exit 0
