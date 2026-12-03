#!/usr/bin/env bash
# ============================================================
# proxyctl - control proxy env vars in the current shell
#
# Quick start (put this in ~/.bashrc):
#   alias proxyctl='source ~/bin/proxyctl.sh'
#
# Then in a new terminal:
#   proxyctl on                 # enable (default http://localhost:9999)
#   proxyctl on http://127.0.0.1:7890
#   proxyctl off                # unset in CURRENT shell (the fix you need)
#   proxyctl status
#   proxyctl check              # TCP-check the proxy endpoint
#   proxyctl test [url]         # curl test a URL through current proxy
#   proxyctl save [url] [no]    # persist into ~/.bashrc (managed block)
#   proxyctl unsave             # remove from ~/.bashrc + unset current shell
#   proxyctl help
# ============================================================

PROXYCTL_DEFAULT_PROXY="${PROXYCTL_PROXY:-http://localhost:9999}"
PROXYCTL_DEFAULT_NOPROXY="${PROXYCTL_NOPROXY:-localhost,127.0.0.1,::1,*.huaweicloud.com,*.myhuaweicloud.com}"

_proxyctl_help() {
    cat <<'EOF'
proxyctl - control proxy environment variables in the current shell

Usage:
  source proxyctl.sh <command> [args]

Commands:
  on [url] [noproxy]    Enable proxy (lower+upper case vars + NO_PROXY)
  off                   Disable proxy: unset all related env vars in CURRENT shell
  status                Show current proxy settings
  check                 TCP-check the currently configured proxy endpoint
  test [url]            curl-test a URL using the current proxy
  save [url] [noproxy]  Persist settings into ~/.bashrc (managed block)
  unsave                Remove managed block from ~/.bashrc and unset current shell
  help                  Show this help

Env:
  PROXYCTL_PROXY      default proxy URL    (default: http://localhost:9999)
  PROXYCTL_NOPROXY    default NO_PROXY list (default: localhost,127.0.0.1,::1,
                                              *.huaweicloud.com,*.myhuaweicloud.com)
EOF
}

_proxyctl_on() {
    local url="${1:-$PROXYCTL_DEFAULT_PROXY}"
    local noproxy="${2:-$PROXYCTL_DEFAULT_NOPROXY}"
    export http_proxy="$url"  https_proxy="$url"  all_proxy="$url"
    export HTTP_PROXY="$url"  HTTPS_PROXY="$url"  ALL_PROXY="$url"
    export no_proxy="$noproxy" NO_PROXY="$noproxy"
    echo "[proxyctl] Proxy enabled : $url"
    echo "[proxyctl] NO_PROXY      : $noproxy"
}

_proxyctl_off_impl() {
    unset http_proxy https_proxy all_proxy
    unset HTTP_PROXY HTTPS_PROXY ALL_PROXY
    unset no_proxy NO_PROXY
}

_proxyctl_off() {
    _proxyctl_off_impl
    echo "[proxyctl] Proxy disabled (all proxy vars unset in the current shell)."
}

_proxyctl_status() {
    local var
    echo "=== proxyctl status ==="
    for var in http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY no_proxy NO_PROXY; do
        if [[ -n "${!var+x}" ]]; then
            printf "  %-12s = %s\n" "$var" "${!var}"
        else
            printf "  %-12s = <unset>\n" "$var"
        fi
    done
    echo "======================="
}

_proxyctl_parse_hostport() {
    local url="$1" rest host port
    rest="${url#*://}"; rest="${rest%%/*}"
    host="${rest%%:*}"
    if [[ "$rest" == *":"* ]]; then
        port="${rest##*:}"
    else
        case "$url" in https://*) port=443 ;; *) port=80 ;; esac
    fi
    printf '%s %s\n' "$host" "$port"
}

_proxyctl_check() {
    local url="${http_proxy:-${https_proxy:-$PROXYCTL_DEFAULT_PROXY}}"
    local hp host port
    hp="$(_proxyctl_parse_hostport "$url")"
    host="${hp% *}"; port="${hp#* }"
    echo "[proxyctl] Checking proxy endpoint $host:$port (from $url) ..."
    if command -v nc >/dev/null 2>&1; then
        if nc -z -w 2 "$host" "$port" >/dev/null 2>&1; then
            echo "  OK: port $port is open"; return 0
        fi
        echo "  FAIL: port $port is NOT reachable"; return 1
    fi
    if command -v timeout >/dev/null 2>&1; then
        if timeout 2 bash -c "exec 3<>/dev/tcp/$host/$port" 2>/dev/null; then
            echo "  OK: port $port is open"; return 0
        fi
        echo "  FAIL: port $port is NOT reachable"; return 1
    fi
    echo "  SKIP: neither nc nor timeout+/dev/tcp is available"
    return 2
}

_proxyctl_test() {
    local target="${1:-https://www.huaweicloud.com}"
    command -v curl >/dev/null 2>&1 || { echo "[proxyctl] curl not found" >&2; return 1; }
    echo "[proxyctl] Testing $target ..."
    local out
    if out=$(curl -sS -o /dev/null -w "%{http_code} in %{time_total}s" --max-time 15 "$target" 2>&1); then
        echo "  OK:   $out"
    else
        echo "  FAIL: $out"
    fi
}

_proxyctl_save() {
    local rcfile="$HOME/.bashrc"
    local url="${1:-${http_proxy:-$PROXYCTL_DEFAULT_PROXY}}"
    local noproxy="${2:-${no_proxy:-$PROXYCTL_DEFAULT_NOPROXY}}"
    local start="# >>> proxyctl managed block >>>"
    local end="# <<< proxyctl managed block <<<"
    local tmp; tmp="$(mktemp)" || { echo "[proxyctl] mktemp failed" >&2; return 1; }

    if [[ -f "$rcfile" ]]; then
        awk -v s="$start" -v e="$end" '
            $0==s {skip=1; next}
            $0==e {skip=0; next}
            !skip {print}
        ' "$rcfile" > "$tmp"
    fi

    {
        echo ""
        echo "$start"
        echo "export http_proxy=\"$url\""
        echo "export https_proxy=\"$url\""
        echo "export all_proxy=\"$url\""
        echo "export HTTP_PROXY=\"$url\""
        echo "export HTTPS_PROXY=\"$url\""
        echo "export ALL_PROXY=\"$url\""
        echo "export no_proxy=\"$noproxy\""
        echo "export NO_PROXY=\"$noproxy\""
        echo "$end"
    } >> "$tmp"

    mv "$tmp" "$rcfile"
    echo "[proxyctl] Persisted to $rcfile (proxy=$url, noproxy=$noproxy)."
    echo "[proxyctl] Open a new terminal, or run: source $rcfile"
}

_proxyctl_unsave() {
    local rcfile="$HOME/.bashrc"
    local start="# >>> proxyctl managed block >>>"
    local end="# <<< proxyctl managed block <<<"
    if [[ -f "$rcfile" ]]; then
        local tmp; tmp="$(mktemp)" || { echo "[proxyctl] mktemp failed" >&2; return 1; }
        awk -v s="$start" -v e="$end" '
            $0==s {skip=1; next}
            $0==e {skip=0; next}
            !skip {print}
        ' "$rcfile" > "$tmp"
        mv "$tmp" "$rcfile"
    fi
    _proxyctl_off_impl
    echo "[proxyctl] Removed managed block from $rcfile and unset current-shell proxy vars."
}

_proxyctl_main() {
    local cmd="${1:-status}"; shift || true
    case "$cmd" in
        on|enable)   _proxyctl_on "$@" ;;
        off|disable) _proxyctl_off ;;
        status|st)   _proxyctl_status ;;
        check|ck)    _proxyctl_check ;;
        test)        _proxyctl_test "$@" ;;
        save)        _proxyctl_save "$@" ;;
        unsave|remove) _proxyctl_unsave ;;
        help|-h|--help) _proxyctl_help ;;
        *) echo "[proxyctl] Unknown command: $cmd" >&2
           echo "Run 'source $0 help' for usage." >&2
           return 1 ;;
    esac
}

# --- source guard ---
if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then
    _proxyctl_main "$@"
else
    if [[ "${1:-}" == "help" || "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
        _proxyctl_help; exit 0
    fi
    echo "ERROR: proxyctl must be SOURCED to modify the current shell's env." >&2
    echo "" >&2
    echo "  source $0 on"  >&2
    echo "  source $0 off" >&2
    echo "" >&2
    echo "Tip: add to ~/.bashrc:" >&2
    echo "  alias proxyctl='source $(realpath "$0" 2>/dev/null || echo "$0")'" >&2
    exit 1
fi
